//! Tauri v2 Custom Protocol (`tauri://`, `ipc://`, `asset://`, `isolation://`) & `postMessage` Router (`src/tauri/protocol.zig`).
//!
//! Pure Zig (`link_libc = false`) protocol engine connecting any `zts_core.Host` implementation
//! (`HeadlessMock`, `LinuxGtkBackend`, macOS `WKWebView`, Windows `WebView2`) to:
//! 1. `tauri://localhost/*` (`http://tauri.localhost/*`):
//!    - Serves embedded/custom `zts_web.Assets` with SPA routing, lazy HTML-only inline `<head>`
//!      bootstrap script injection, CSP headers, and RFC 9110 `206 Partial Content` byte ranges.
//! 2. `asset://localhost/<encoded_path>` (`http://asset.localhost/<encoded_path>`):
//!    - Percent-decodes the path, canonicalizes symlinks against root & allowlist scopes, and
//!      serves byte ranges via positional `pread` without loading the full file into memory.
//! 3. `ipc://localhost/<encoded_cmd>` (`http://ipc.localhost/<encoded_cmd>`):
//!    - Enforces constant-time `Tauri-Invoke-Key` verification (`std.crypto.timing_safe.eql`),
//!      Origin allowlist check, ACL authorization, and isolation AES-GCM decryption with bound
//!      `(cmd, window_id, seq)` AAD and replay protection before dispatching to `zts_rpc.Handler`.
//! 4. `handlePostMessage`:
//!    - Routes fallback native bridge messages through the exact same Invoke-Key, Origin, ACL,
//!      and Isolation decryption pipeline as `handleIpc`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const foundation = @import("zts_foundation");
const html_escape = foundation.html_escape;
const web = @import("zts_web");
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const isolation = @import("isolation.zig");
const acl = @import("acl.zig");
const asset_scope = @import("asset_scope.zig");
const protocol_asset = @import("protocol_asset.zig");

/// A request/response header. Values are borrowed slices, never NUL terminated. Identical to
/// `rpc.HeaderView`, so incoming IPC headers flow into `rpc.Ctx.raw_headers` without copying.
pub const HeaderPair = rpc.HeaderView;

/// One `tauri://` / `ipc://` / `asset://` / `isolation://` hit, decoded from the WebView callback. A
/// `WindowId` of `0` means "no window" (a request that arrived before the first window existed).
pub const IncomingSchemeRequest = struct {
    /// Window the request came from (`0` = no window yet).
    window_id: core.WindowId,
    /// HTTP method (`GET`, `POST`, …).
    method: []const u8,
    /// Full request URI, still percent-encoded.
    uri: []const u8,
    /// Request headers, borrowed for the duration of the call.
    headers: []const HeaderPair = &.{},
    /// Request body bytes (empty for `GET`).
    body: []const u8 = "",

    /// Case-insensitive header lookup, or `null`.
    pub fn header(self: IncomingSchemeRequest, wanted_name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, wanted_name)) return h.value;
        }
        return null;
    }
};

/// What the router hands back to the WebView. `body` is owned by the response (see
/// `core.OwnedBytes`), and `content_range_buf` avoids an allocation for the 206 case by formatting
/// `bytes 0-1023/4096` into a fixed buffer.
pub const RoutedResponse = struct {
    /// HTTP status to report.
    status_code: u16 = 200,
    /// `Content-Type` to report.
    content_type: []const u8 = "application/json",
    /// `Tauri-Response: ok` / `error`, when the request came over `ipc://`.
    tauri_response: ?[]const u8 = null,
    /// Whether the route supports `Range` requests.
    accept_ranges: bool = false,
    /// Fixed buffer holding the formatted `bytes a-b/total` value.
    content_range_buf: [64]u8 = undefined,
    /// How many bytes of `content_range_buf` are valid (0 = no `Content-Range`).
    content_range_len: usize = 0,
    /// `Content-Security-Policy` to send, when the response is HTML.
    csp_header: ?[]const u8 = null,
    /// `Content-Encoding: gzip` when a pre-compressed twin was selected.
    content_encoding: ?[]const u8 = null,
    /// Emit `Vary: Accept-Encoding` for assets with both representations.
    vary_accept_encoding: bool = false,
    /// Response bytes, owned by the response.
    body: core.OwnedBytes = .empty,

    /// Formats the optional headers into a slice allocated from `scratch`.
    pub fn intoHeaderSlice(self: *const RoutedResponse, scratch: Allocator) Allocator.Error![]HeaderPair {
        var list: std.ArrayList(HeaderPair) = .empty;
        if (self.tauri_response) |tr| {
            try list.append(scratch, .{ .name = "Tauri-Response", .value = tr });
        }
        if (self.accept_ranges) {
            try list.append(scratch, .{ .name = "Accept-Ranges", .value = "bytes" });
        }
        if (self.content_range_len > 0) {
            try list.append(scratch, .{
                .name = "Content-Range",
                .value = self.content_range_buf[0..self.content_range_len],
            });
        }
        if (self.csp_header) |csp_val| {
            try list.append(scratch, .{ .name = "Content-Security-Policy", .value = csp_val });
        }
        if (self.content_encoding) |encoding| {
            try list.append(scratch, .{ .name = "Content-Encoding", .value = encoding });
        }
        if (self.vary_accept_encoding) {
            try list.append(scratch, .{ .name = "Vary", .value = "Accept-Encoding" });
        }
        return list.toOwnedSlice(scratch);
    }
};

/// Everything the protocol layer needs that is not per-request.
pub const ProtocolConfig = struct {
    /// Secret every `ipc://` and `postMessage` request must present, verified in constant time.
    invoke_key: []const u8,
    /// Embedded frontend the `tauri://` route serves, if any.
    assets: ?*const web.Assets = null,
    /// Whether to inject the IPC bootstrap into served HTML.
    inject_bootstrap_into_html: bool = false,
    /// Whether the inline bootstrap freezes built-in JavaScript prototypes.
    freeze_prototype: bool = false,
    /// Label assumed when a request arrives without a window.
    default_window_label: []const u8 = "main",
    /// CSP applied to HTML responses.
    csp: ?[]const u8 = null,
    /// Directory the `asset://` route reads from (native, dev mode).
    asset_root_dir: ?[]const u8 = null,
    /// Globs the `asset://` route may serve.
    asset_allow_globs: []const []const u8 = &.{},
    /// Additional origins allowed to call IPC.
    extra_allowed_origins: []const []const u8 = &.{},
    /// `app.security.pattern: "isolation"` — when set, every IPC body MUST be an AES-256-GCM
    /// envelope bound to `(cmd, window_id, seq)`. Plaintext bodies are rejected.
    isolation_key: ?isolation.Key = null,
    /// Optional explicit replay guard for isolation envelopes. When `null`, a built-in
    /// zero-allocation per-`(key, window_id)` replay guard is used automatically.
    isolation_replay: ?*isolation.ReplayGuard = null,
    /// Asset path prefix that backs `isolation://localhost/` (the encrypted iframe).
    isolation_asset_prefix: []const u8 = "/isolation/",
    /// Optional fail-closed Tauri capability policy for incoming IPC commands.
    acl_policy: ?*const acl.Policy = null,
    /// Resolves a native window id to the registered Tauri window label.
    acl_window_label: ?*const fn (?*anyopaque, Allocator, core.WindowId) Allocator.Error!?[]const u8 = null,
    /// Context passed to `acl_window_label`.
    acl_window_label_ctx: ?*anyopaque = null,
    /// Mutable runtime grants added after a file dialog, checked alongside `asset_allow_globs`.
    asset_scope: ?*asset_scope.AssetScope = null,
};

var default_isolation_replay: isolation.ReplayGuard = .{};

/// Constant-time secret equality backed by `std.crypto.timing_safe.eql` (optimizer-opaque).
fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len <= 128 and b.len <= 128) {
        var buf_a: [128]u8 = @splat(0);
        var buf_b: [128]u8 = @splat(0);
        @memcpy(buf_a[0..a.len], a);
        @memcpy(buf_b[0..b.len], b);
        return std.crypto.timing_safe.eql([128]u8, buf_a, buf_b) and a.len == b.len;
    }
    var ha: [32]u8 = undefined;
    var hb: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(a, &ha, .{});
    std.crypto.hash.sha2.Sha256.hash(b, &hb, .{});
    return std.crypto.timing_safe.eql([32]u8, ha, hb) and a.len == b.len;
}

fn hexNibble(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

/// Percent-decodes `input` into a new buffer, failing with `InvalidPercentEncoding` on a truncated
/// `%`-escape. Unlike `decodeURIComponent` it also decodes `%2F`, because the router needs the
/// *real* separators before it can apply a path scope.
pub fn percentDecodeRawAlloc(allocator: Allocator, input: []const u8) error{ OutOfMemory, InvalidPercentEncoding }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%') {
            if (i + 2 >= input.len) return error.InvalidPercentEncoding;
            const hi = hexNibble(input[i + 1]) orelse return error.InvalidPercentEncoding;
            const lo = hexNibble(input[i + 2]) orelse return error.InvalidPercentEncoding;
            out.appendAssumeCapacity((@as(u8, hi) << 4) | @as(u8, lo));
            i += 3;
        } else {
            out.appendAssumeCapacity(input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Which custom scheme a request URI belongs to.
pub const SchemeKind = enum {
    /// Embedded frontend (`tauri://localhost/...` or `http(s)://tauri.localhost/...`).
    tauri,
    /// Command invocation (`ipc://localhost/...` or `http(s)://ipc.localhost/...`).
    ipc,
    /// Scoped filesystem asset (`asset://localhost/...` or `http(s)://asset.localhost/...`).
    asset,
    /// Isolation iframe (`isolation://localhost/...` or `http(s)://isolation.localhost/...`).
    isolation,
    /// Unrecognized scheme or non-localhost authority.
    unknown,
};

const ParsedSchemeTarget = struct {
    kind: SchemeKind,
    path: []const u8,
};

/// Maps a request URI to its scheme (`tauri` / `ipc` / `asset` / `isolation` / `unknown`) plus the
/// path without query or fragment. Custom schemes MUST target exact host `localhost` (rejecting
/// foreign hosts, ports, userinfo `@`, and suffixes), and HTTP forms require `<scheme>.localhost`.
pub fn classifyUri(uri: []const u8) ParsedSchemeTarget {
    const scheme_sep = std.mem.indexOf(u8, uri, "://") orelse return .{ .kind = .unknown, .path = "/" };
    const raw_scheme = uri[0..scheme_sep];
    const rest = uri[scheme_sep + 3 ..];

    const slash_idx = std.mem.indexOfScalar(u8, rest, '/');
    const raw_authority = if (slash_idx) |i| rest[0..i] else rest;
    const auth_end = std.mem.indexOfAny(u8, raw_authority, "?#") orelse raw_authority.len;
    const host_part = raw_authority[0..auth_end];

    const raw_path_with_q = if (slash_idx) |i| rest[i..] else "/";
    const q_idx = std.mem.indexOfAny(u8, raw_path_with_q, "?#");
    const clean_path = if (q_idx) |qi| raw_path_with_q[0..qi] else raw_path_with_q;

    if (std.ascii.eqlIgnoreCase(host_part, "localhost")) {
        if (std.ascii.eqlIgnoreCase(raw_scheme, "tauri")) return .{ .kind = .tauri, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(raw_scheme, "ipc")) return .{ .kind = .ipc, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(raw_scheme, "asset")) return .{ .kind = .asset, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(raw_scheme, "isolation")) return .{ .kind = .isolation, .path = clean_path };
    }

    if (std.ascii.eqlIgnoreCase(raw_scheme, "http") or std.ascii.eqlIgnoreCase(raw_scheme, "https")) {
        if (std.ascii.eqlIgnoreCase(host_part, "tauri.localhost")) return .{ .kind = .tauri, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(host_part, "ipc.localhost")) return .{ .kind = .ipc, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(host_part, "asset.localhost")) return .{ .kind = .asset, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(host_part, "isolation.localhost")) return .{ .kind = .isolation, .path = clean_path };
    }
    return .{ .kind = .unknown, .path = clean_path };
}

const IpcDispatchInput = struct {
    window_id: core.WindowId,
    invoke_key: []const u8,
    origin: ?[]const u8,
    cmd_name: []const u8,
    body: []const u8,
    headers: []const HeaderPair = &.{},
};

/// Routes WebView custom-protocol and `postMessage` requests. Holds no heap-owned state of its
/// own so the same router value serves every window.
pub const ProtocolRouter = struct {
    /// Allocator for per-request scratch (paths, bodies).
    allocator: Allocator,
    /// IO reactor used for disk reads of dev-mode assets.
    io: Io,
    /// CSRF key, asset bundle, ACL policy, isolation key, and CSP for this run.
    config: ProtocolConfig,
    /// Command table consulted for every `ipc://` and `postMessage` request.
    rpc_handler: rpc.Handler,

    /// Builds a router for one app.
    pub fn init(
        allocator: Allocator,
        io: Io,
        config: ProtocolConfig,
        rpc_handler: rpc.Handler,
    ) ProtocolRouter {
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .rpc_handler = rpc_handler,
        };
    }

    /// Whether `Origin` may call IPC; missing (`null`), empty, `"null"`, `file://`, `about:`,
    /// and unlisted remote origins are rejected (fail closed).
    pub fn isAllowedOrigin(self: *const ProtocolRouter, origin_opt: ?[]const u8) bool {
        const origin = origin_opt orelse return false;
        if (origin.len == 0 or std.ascii.eqlIgnoreCase(origin, "null")) return false;
        if (foundation.url.isBuiltInLocalWebViewOrigin(origin)) return true;
        for (self.config.extra_allowed_origins) |extra| {
            if (std.ascii.eqlIgnoreCase(origin, extra)) return true;
        }
        return false;
    }

    /// Creates a 32-byte invoke key as 64 lowercase hex characters using the host CSPRNG, failing
    /// closed with an error if secure entropy is unavailable.
    pub fn tryGenerateInvokeKeyHex(io: Io) Io.RandomSecureError![64]u8 {
        var bytes: [32]u8 = undefined;
        try io.randomSecure(&bytes);
        return std.fmt.bytesToHex(bytes, .lower);
    }

    /// Creates a 32-byte invoke key as 64 lowercase hex characters using the host CSPRNG.
    /// Fails closed (aborts rather than falling back to non-cryptographic PRNG) if `randomSecure`
    /// fails. Call [`tryGenerateInvokeKeyHex`] to handle the error directly.
    pub fn generateInvokeKeyHex(io: Io) [64]u8 {
        return tryGenerateInvokeKeyHex(io) catch
            @panic("OS CSPRNG unavailable while generating Tauri invoke key");
    }

    /// Routes one `tauri://` / `ipc://` / `asset://` / `isolation://` request and returns the response.
    pub fn handleRequest(
        self: *const ProtocolRouter,
        host: core.Host,
        req: IncomingSchemeRequest,
    ) RoutedResponse {
        const target = classifyUri(req.uri);
        return switch (target.kind) {
            .ipc => self.handleIpc(host, req, target.path),
            .tauri => protocol_asset.handleTauriAssetWithInjection(self, req, target.path, null, true),
            .asset => protocol_asset.handleFilesystemAsset(self, req, target.path),
            .isolation => self.handleIsolationAsset(req, target.path),
            .unknown => .{
                .status_code = 404,
                .content_type = "application/json",
                .body = core.OwnedBytes.static("{\"code\":\"UnknownScheme\"}"),
            },
        };
    }

    fn handleIpc(
        self: *const ProtocolRouter,
        host: core.Host,
        req: IncomingSchemeRequest,
        raw_path: []const u8,
    ) RoutedResponse {
        const provided_key = req.header("Tauri-Invoke-Key") orelse {
            return ipcForbidden("{\"code\":\"ForbiddenMissingInvokeKey\"}");
        };

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const encoded_cmd = std.mem.trimStart(u8, raw_path, "/");
        const cmd_name = percentDecodeRawAlloc(scratch, encoded_cmd) catch {
            return .{
                .status_code = 400,
                .content_type = "application/json",
                .tauri_response = "error",
                .body = core.OwnedBytes.static("{\"code\":\"BadCommandEncoding\"}"),
            };
        };

        return self.dispatchAuthorizedIpc(host, .{
            .window_id = req.window_id,
            .invoke_key = provided_key,
            .origin = req.header("Origin"),
            .cmd_name = cmd_name,
            .body = req.body,
            .headers = req.headers,
        });
    }

    fn dispatchAuthorizedIpc(
        self: *const ProtocolRouter,
        host: core.Host,
        input: IpcDispatchInput,
    ) RoutedResponse {
        if (!constantTimeEql(input.invoke_key, self.config.invoke_key)) {
            return ipcForbidden("{\"code\":\"ForbiddenInvalidInvokeKey\"}");
        }
        const origin = input.origin orelse return ipcForbidden("{\"code\":\"ForbiddenOrigin\"}");
        if (!self.isAllowedOrigin(origin)) {
            return ipcForbidden("{\"code\":\"ForbiddenOrigin\"}");
        }

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        var call_ctx: core.CallContext = .{
            .host = host,
            .window_id = input.window_id,
        };
        var rpc_ctx = rpc.Ctx.init(self.io, scratch)
            .withEnv(&call_ctx)
            .withRawRequest(input.body, input.headers);
        rpc_ctx.origin = origin;

        if (self.config.acl_policy) |policy| {
            const resolver = self.config.acl_window_label orelse
                return ipcForbidden("{\"code\":\"ForbiddenAclWindow\"}");
            const label_opt = resolver(self.config.acl_window_label_ctx, scratch, input.window_id) catch
                return ipcForbidden("{\"code\":\"ForbiddenAclWindow\"}");
            const label = label_opt orelse
                return ipcForbidden("{\"code\":\"ForbiddenAclWindow\"}");
            if (!policy.authorizeCall(&rpc_ctx, input.cmd_name, label)) {
                return ipcForbidden("{\"code\":\"Forbidden\"}");
            }
        }

        const dispatch_body: []const u8 = if (self.config.isolation_key) |key| blk: {
            const replay_guard = self.config.isolation_replay orelse &default_isolation_replay;
            const plain = isolation.open(
                scratch,
                key,
                input.cmd_name,
                input.window_id.toU53(),
                input.body,
                replay_guard,
            ) catch {
                return ipcForbidden("{\"code\":\"ForbiddenIsolationEnvelope\"}");
            };
            rpc_ctx.raw_body = plain;
            break :blk plain;
        } else input.body;

        var out = self.rpc_handler.dispatch(self.allocator, &rpc_ctx, input.cmd_name, dispatch_body);
        defer out.deinit();

        const out_slice = out.body.slice();
        const safe_body: core.OwnedBytes = if (out.body.release_fn != null)
            out.body.move()
        else if (out_slice.len == 0)
            .empty
        else
            core.OwnedBytes.static(out_slice);

        return switch (out.status) {
            .ok => .{
                .status_code = 200,
                .content_type = out.content_type,
                .tauri_response = "ok",
                .body = safe_body,
            },
            .err => .{
                .status_code = 400,
                .content_type = out.content_type,
                .tauri_response = "error",
                .body = safe_body,
            },
        };
    }

    fn renderIsolationInlineScript(
        self: *const ProtocolRouter,
        scratch: Allocator,
        key: isolation.Key,
        window_id: core.WindowId,
    ) ?[]u8 {
        const hex = isolation.keyHex(key);
        var aw: std.Io.Writer.Allocating = .init(scratch);
        defer aw.deinit();

        aw.writer.writeAll("<script>(function(){const __TAURI_ISOLATION_KEY__=") catch return null;
        html_escape.writeJsonString(&aw.writer, &hex, true) catch return null;
        aw.writer.print(";const __tauriWinId=\"{d}\";const __tauriAllowedOrigins=new Set([\"tauri://localhost\",\"http://tauri.localhost\",\"https://tauri.localhost\"", .{window_id.toU53()}) catch return null;
        for (self.config.extra_allowed_origins) |orig| {
            aw.writer.writeByte(',') catch return null;
            html_escape.writeJsonString(&aw.writer, orig, true) catch return null;
        }
        aw.writer.writeAll(
            \\]);const __tauriTe=new TextEncoder();
            \\const __tauriKeyBytes=Uint8Array.from(__TAURI_ISOLATION_KEY__.match(/../g),h=>parseInt(h,16));
            \\const __tauriKeyPromise=crypto.subtle.importKey('raw',__tauriKeyBytes,{name:'AES-GCM'},false,['encrypt']);
            \\const __tauriB64=b=>{let s='';for(let i=0;i<b.length;i+=8192)s+=String.fromCharCode(...b.subarray(i,i+8192));return btoa(s)};
            \\let __tauriSeq=0,__tauriPort=null;
            \\async function __tauriHandle(ev){const msg=ev.data;if(!msg||typeof msg.id!=='number'||typeof msg.cmd!=='string')return;try{
            \\let payload=msg.data;
            \\if(typeof window.__TAURI_ISOLATION_HOOK__==='function'){
            \\const hooked=window.__TAURI_ISOLATION_HOOK__({cmd:msg.cmd,payload});
            \\if(!hooked||hooked.reject){__tauriPort.postMessage({id:msg.id,error:'IsolationHookRejected'});return;}
            \\if('payload' in hooked)payload=hooked.payload;}
            \\const bytes=typeof payload==='string'?__tauriTe.encode(payload):payload instanceof ArrayBuffer?new Uint8Array(payload):ArrayBuffer.isView(payload)?new Uint8Array(payload.buffer,payload.byteOffset,payload.byteLength):__tauriTe.encode(JSON.stringify(payload??{}));
            \\const seq=++__tauriSeq;
            \\const aad=__tauriTe.encode('ziggurats-isolation-v2|'+__tauriWinId+'|'+seq+'|'+msg.cmd);
            \\const key=await __tauriKeyPromise;
            \\const nonce=crypto.getRandomValues(new Uint8Array(12));
            \\const ct=new Uint8Array(await crypto.subtle.encrypt({name:'AES-GCM',iv:nonce,tagLength:128,additionalData:aad},key,bytes));
            \\__tauriPort.postMessage({id:msg.id,payload:JSON.stringify({seq,nonce:__tauriB64(nonce),ct:__tauriB64(ct)})});
            \\}catch(_){__tauriPort.postMessage({id:msg.id,error:'IsolationEncryptionFailed'});}}
            \\window.addEventListener('message',e=>{
            \\if(__tauriPort!==null)return;
            \\if(e.source!==parent||!__tauriAllowedOrigins.has(e.origin)||!e.data||e.data.type!=='init'||!e.ports||!e.ports[0])return;
            \\__tauriPort=e.ports[0];__tauriPort.onmessage=__tauriHandle;__tauriPort.postMessage({type:'ready'});});
            \\})();</script>
        ) catch return null;
        return aw.toOwnedSlice() catch null;
    }

    /// Serves the encrypted iframe. `isolation://localhost/index.html` resolves strictly inside
    /// `isolation_asset_prefix` with `.`/`..` traversal blocked and `spa_fallback = false` so
    /// missing or traversing paths can never fall back to the app's `/index.html`.
    fn handleIsolationAsset(self: *const ProtocolRouter, req: IncomingSchemeRequest, raw_path: []const u8) RoutedResponse {
        if (self.config.isolation_key == null) {
            return .{
                .status_code = 404,
                .content_type = "application/json",
                .body = core.OwnedBytes.static("{\"code\":\"IsolationDisabled\"}"),
            };
        }
        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        if (hasDisallowedIsolationPathChars(raw_path) or hasDotSegment(raw_path)) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Isolation Path"),
            };
        }

        // Decode and normalize ONCE; reject any remaining `%` so `Assets.resolve`'s own
        // `decodeAndNormalizeUrlPath` is strictly idempotent (blocks double/triple encoding).
        var rel_buf: [2048]u8 = undefined;
        const rel_norm = foundation.url.decodeAndNormalizeUrlPath(&rel_buf, raw_path) catch |err| switch (err) {
            error.InvalidPercentEncoding => return .{
                .status_code = 400,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Bad Isolation URI"),
            },
            else => return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Isolation Path"),
            },
        };
        if (std.mem.indexOfScalar(u8, rel_norm, '%') != null) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Isolation Path"),
            };
        }

        const prefix = std.mem.trimEnd(u8, self.config.isolation_asset_prefix, "/");
        if (std.mem.indexOfScalar(u8, prefix, '%') != null or hasDotSegment(prefix)) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Isolation Path"),
            };
        }

        const mapped = if (std.mem.eql(u8, rel_norm, "/"))
            std.fmt.allocPrint(scratch, "{s}/index.html", .{prefix}) catch return .{
                .status_code = 500,
                .content_type = "text/plain",
                .body = core.OwnedBytes.static("Isolation Asset Error"),
            }
        else
            std.fmt.allocPrint(scratch, "{s}{s}", .{ prefix, rel_norm }) catch return .{
                .status_code = 500,
                .content_type = "text/plain",
                .body = core.OwnedBytes.static("Isolation Asset Error"),
            };

        if (!isUnderIsolationPrefix(prefix, mapped) or std.mem.indexOfScalar(u8, mapped, '%') != null) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Isolation Path"),
            };
        }

        const key = self.config.isolation_key.?;
        const injection = if (protocol_asset.mayResolveToHtml(mapped))
            (self.renderIsolationInlineScript(scratch, key, req.window_id) orelse return .{
                .status_code = 500,
                .content_type = "text/plain",
                .body = core.OwnedBytes.static("Isolation Script Error"),
            })
        else
            null;
        return protocol_asset.handleTauriAssetWithInjection(self, req, mapped, injection, false);
    }

    /// Handles `window.__zts.postMessage(...)` from the page using the same Invoke-Key, Origin,
    /// ACL, and Isolation decryption pipeline as `handleIpc`.
    pub fn handlePostMessage(
        self: *const ProtocolRouter,
        host: core.Host,
        window_id: core.WindowId,
        raw_message: []const u8,
    ) void {
        self.handlePostMessageWithOrigin(host, window_id, null, raw_message);
    }

    /// Like [`handlePostMessage`], with an explicit WebView-reported `origin` (when available from
    /// the native bridge). Never trusts page-controlled JSON `origin` fields.
    pub fn handlePostMessageWithOrigin(
        self: *const ProtocolRouter,
        host: core.Host,
        window_id: core.WindowId,
        origin_override: ?[]const u8,
        raw_message: []const u8,
    ) void {
        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const Envelope = struct {
            cmd: []const u8,
            callback: u32,
            @"error": u32,
            __TAURI_INVOKE_KEY__: []const u8 = "",
        };

        var parsed = std.json.parseFromSlice(Envelope, scratch, raw_message, .{
            .ignore_unknown_fields = true,
        }) catch return;
        defer parsed.deinit();

        const env = parsed.value;
        const payload_json = extractFieldRawJson(raw_message, "payload") orelse "{}";

        var res = self.dispatchAuthorizedIpc(host, .{
            .window_id = window_id,
            .invoke_key = env.__TAURI_INVOKE_KEY__,
            .origin = origin_override,
            .cmd_name = env.cmd,
            .body = payload_json,
        });
        defer res.body.deinit();

        const is_ok = res.status_code < 400 and
            (res.tauri_response == null or std.mem.eql(u8, res.tauri_response.?, "ok"));
        const target_cb = if (is_ok) env.callback else env.@"error";

        var aw: std.Io.Writer.Allocating = .init(scratch);
        defer aw.deinit();
        aw.writer.print("window.__TAURI_INTERNALS__.runCallback({d},", .{target_cb}) catch return;
        if (std.mem.startsWith(u8, res.content_type, "application/json")) {
            aw.writer.writeAll(if (res.body.slice().len > 0) res.body.slice() else "null") catch return;
        } else {
            html_escape.writeJsonString(&aw.writer, res.body.slice(), true) catch return;
        }
        aw.writer.writeAll(");") catch return;
        host.evalJs(window_id, aw.written()) catch {};
    }
};

fn ipcForbidden(body: []const u8) RoutedResponse {
    return .{
        .status_code = 403,
        .content_type = "application/json",
        .tauri_response = "error",
        .body = core.OwnedBytes.static(body),
    };
}

fn extractFieldRawJson(doc: []const u8, field_name: []const u8) ?[]const u8 {
    var cursor: rpc.scanner.Cursor = .{ .input = doc };
    var iter = cursor.beginObject(64) catch return null;
    defer cursor.leaveContainer();

    while (true) {
        var scratch_buf: [128]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&scratch_buf);
        const key_opt = iter.nextKey(fba.allocator()) catch return null;
        const key = key_opt orelse return null;

        cursor.skipWhitespace();
        const val_start = cursor.pos;
        cursor.skipValue(64) catch return null;
        if (std.mem.eql(u8, key.slice, field_name)) {
            return cursor.input[val_start..cursor.pos];
        }
    }
}

fn hasDisallowedIsolationPathChars(p: []const u8) bool {
    for (p) |b| {
        if (b < 0x20 or b == 0x7F or b == '\\') return true;
    }
    return false;
}

fn hasDotSegment(p: []const u8) bool {
    var i: usize = 0;
    while (i < p.len) {
        while (i < p.len and (p[i] == '/' or p[i] == '\\')) : (i += 1) {}
        const start = i;
        while (i < p.len and p[i] != '/' and p[i] != '\\') : (i += 1) {}
        const seg = p[start..i];
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return true;
    }
    return false;
}

fn isUnderIsolationPrefix(prefix: []const u8, canon: []const u8) bool {
    if (prefix.len == 0) return canon.len > 0 and canon[0] == '/';
    if (canon.len <= prefix.len) return false;
    return std.mem.startsWith(u8, canon, prefix) and canon[prefix.len] == '/';
}

test {
    _ = @import("protocol_test.zig");
}
