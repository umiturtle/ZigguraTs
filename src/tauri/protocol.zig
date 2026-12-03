//! Tauri v2 Custom Protocol (`tauri://`, `ipc://`, `asset://`) & `postMessage` Router (`src/tauri/protocol.zig`).
//!
//! Pure Zig (`link_libc = false`) protocol engine connecting any `zts_core.Host` implementation
//! (`HeadlessMock`, `LinuxGtkBackend`, future `macOS WKWebView` / `Windows WebView2`) to:
//! 1. `tauri://localhost/*` (`http://tauri.localhost/*`):
//!    - Serves embedded/custom `zts_web.Assets` with SPA routing, optional inline `<head>` bootstrap
//!      script injection, CSP headers, and RFC 9110 `206 Partial Content` byte ranges.
//! 2. `asset://localhost/<encoded_path>` (`http://asset.localhost/<encoded_path>`):
//!    - Percent-decodes file path, blocks NUL bytes & `..` traversal, validates against explicit
//!      `zts_foundation.glob` allowlist scopes (`403 Forbidden` by default), and streams ranges (`200`/`206`).
//! 3. `ipc://localhost/<encoded_cmd>` (`http://ipc.localhost/<encoded_cmd>`):
//!    - Enforces **constant-time `Tauri-Invoke-Key` verification** AND **Origin allowlist check**
//!      (`403 Forbidden` before touching command logic), percent-decodes `<cmd>` (`plugin%3Awindow%7C...`),
//!      dispatches to `zts_rpc.Handler`, and attaches `Tauri-Response: ok|error`.
//! 4. `handlePostMessage`:
//!    - Full fallback handler when JS sends `{ cmd, callback, error, payload, __TAURI_INVOKE_KEY__ }`
//!      over `window.webkit.messageHandlers` / `window.chrome.webview.postMessage`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const html_escape = foundation.html_escape;
const glob = foundation.glob;
const web = @import("zts_web");
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const js_bootstrap = @import("js_bootstrap.zig");
const isolation = @import("isolation.zig");
const acl = @import("acl.zig");
const asset_scope = @import("asset_scope.zig");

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
    /// `Content-Encoding: gzip` when a pre-compressed twin was selected (P0-4).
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
///
/// * `invoke_key` — per-run CSRF token; `ipc://` requests must echo it, and the comparison is
///   constant-time.
/// * `assets` — the embedded `dist/` bundle served from `tauri://localhost/`.
/// * `inject_bootstrap_into_html` — inject `window.__TAURI_INTERNALS__` into every HTML response.
/// * `default_window_label` — label used when a command omits `window` (Tauri v2 semantics).
/// * `csp` — `Content-Security-Policy` header value; `null` disables the header.
/// * `asset_root_dir` / `asset_allow_globs` — dev-mode serving from disk, restricted to the globs.
/// * `extra_allowed_origins` — additional origins accepted for `ipc://` (dev servers).
pub const ProtocolConfig = struct {
    /// Secret every `ipc://` request must present, so a page cannot forge IPC.
    invoke_key: []const u8,
    /// Embedded frontend the `asset://` route serves, if any.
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
    /// `app.security.pattern: "isolation"` — when set, every `ipc://` body MUST be an
    /// AES-256-GCM envelope produced by `js_bootstrap.zig`. Plaintext bodies are rejected.
    isolation_key: ?isolation.Key = null,
    /// Asset path prefix that backs `isolation://localhost/` (the encrypted iframe).
    isolation_asset_prefix: []const u8 = "/isolation/",
    /// Optional fail-closed Tauri capability policy for incoming IPC commands.
    acl_policy: ?*const acl.Policy = null,
    /// Resolves a native window id to the registered Tauri window label.
    acl_window_label: ?*const fn (?*anyopaque, Allocator, core.WindowId) Allocator.Error!?[]const u8 = null,
    /// Context passed to `acl_window_label`.
    acl_window_label_ctx: ?*anyopaque = null,
    /// P1 #12 — mutable grants added at runtime (e.g. after a file dialog). Checked in addition
    /// to the immutable `asset_allow_globs`.
    asset_scope: ?*asset_scope.AssetScope = null,
};

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |ca, cb| {
        diff |= ca ^ cb;
    }
    return diff == 0;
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
pub const SchemeKind = enum { tauri, ipc, asset, isolation, unknown };

const ParsedSchemeTarget = struct {
    kind: SchemeKind,
    path: []const u8,
};

/// Maps a request URI to the scheme it belongs to (`tauri` / `ipc` / `asset` / `unknown`) plus the
/// path without query or fragment. Both the custom scheme (`tauri://localhost/x`) and the HTTP form
/// (`http://tauri.localhost/x`) are recognised, because Windows resolves custom schemes through
/// `http://<scheme>.localhost`.
pub fn classifyUri(uri: []const u8) ParsedSchemeTarget {
    const scheme_sep = std.mem.indexOf(u8, uri, "://") orelse return .{ .kind = .unknown, .path = "/" };
    const raw_scheme = uri[0..scheme_sep];
    const rest = uri[scheme_sep + 3 ..];

    const slash_idx = std.mem.indexOfScalar(u8, rest, '/');
    const host_part = if (slash_idx) |i| rest[0..i] else rest;
    const raw_path_with_q = if (slash_idx) |i| rest[i..] else "/";
    const q_idx = std.mem.indexOfAny(u8, raw_path_with_q, "?#");
    const clean_path = if (q_idx) |qi| raw_path_with_q[0..qi] else raw_path_with_q;

    if (std.ascii.eqlIgnoreCase(raw_scheme, "tauri")) return .{ .kind = .tauri, .path = clean_path };
    if (std.ascii.eqlIgnoreCase(raw_scheme, "ipc")) return .{ .kind = .ipc, .path = clean_path };
    if (std.ascii.eqlIgnoreCase(raw_scheme, "asset")) return .{ .kind = .asset, .path = clean_path };
    if (std.ascii.eqlIgnoreCase(raw_scheme, "isolation")) return .{ .kind = .isolation, .path = clean_path };

    if (std.ascii.eqlIgnoreCase(raw_scheme, "http") or std.ascii.eqlIgnoreCase(raw_scheme, "https")) {
        if (std.ascii.eqlIgnoreCase(host_part, "tauri.localhost")) return .{ .kind = .tauri, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(host_part, "ipc.localhost")) return .{ .kind = .ipc, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(host_part, "asset.localhost")) return .{ .kind = .asset, .path = clean_path };
        if (std.ascii.eqlIgnoreCase(host_part, "isolation.localhost")) return .{ .kind = .isolation, .path = clean_path };
    }
    return .{ .kind = .unknown, .path = clean_path };
}

/// Routes one WebView request: static asset, `ipc://` command, or a 404. Holds no mutable state —
/// the only per-engine value is the CSRF `invoke_key` inside the config — so the same router serves
/// every window.
pub const ProtocolRouter = struct {
    /// Allocator for per-request scratch (paths, bodies).
    allocator: Allocator,
    /// IO reactor used for disk reads of dev-mode assets.
    io: Io,
    /// CSRF key, asset bundle and CSP for this run.
    config: ProtocolConfig,
    /// Command table consulted for every `ipc://` request.
    rpc_handler: rpc.Handler,

    /// Builds a router for one app: copies `config` and seeds its scratch arena.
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

    /// Whether `Origin` may call `ipc://`; `null` (no origin) is allowed.
    pub fn isAllowedOrigin(self: *const ProtocolRouter, origin_opt: ?[]const u8) bool {
        const origin = origin_opt orelse return true;
        if (origin.len == 0 or std.ascii.eqlIgnoreCase(origin, "null")) return false;
        if (foundation.url.isBuiltInLocalWebViewOrigin(origin)) return true;
        for (self.config.extra_allowed_origins) |extra| {
            if (std.ascii.eqlIgnoreCase(origin, extra)) return true;
        }
        return false;
    }

    /// Creates the 32-byte invoke key as 64 lowercase hex characters.
    pub fn generateInvokeKeyHex(io: Io) [64]u8 {
        var bytes: [32]u8 = undefined;
        io.randomSecure(&bytes) catch io.random(&bytes);
        return std.fmt.bytesToHex(bytes, .lower);
    }

    /// Routes one `tauri://` / `ipc://` / `asset://` request and returns the response.
    pub fn handleRequest(
        self: *const ProtocolRouter,
        host: core.Host,
        req: IncomingSchemeRequest,
    ) RoutedResponse {
        const target = classifyUri(req.uri);
        return switch (target.kind) {
            .ipc => self.handleIpc(host, req, target.path),
            .tauri => self.handleTauriAsset(req, target.path),
            .asset => self.handleFilesystemAsset(req, target.path),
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
            return .{
                .status_code = 403,
                .content_type = "application/json",
                .tauri_response = "error",
                .body = core.OwnedBytes.static("{\"code\":\"ForbiddenMissingInvokeKey\"}"),
            };
        };
        if (!constantTimeEql(provided_key, self.config.invoke_key)) {
            return .{
                .status_code = 403,
                .content_type = "application/json",
                .tauri_response = "error",
                .body = core.OwnedBytes.static("{\"code\":\"ForbiddenInvalidInvokeKey\"}"),
            };
        }
        if (!self.isAllowedOrigin(req.header("Origin"))) {
            return .{
                .status_code = 403,
                .content_type = "application/json",
                .tauri_response = "error",
                .body = core.OwnedBytes.static("{\"code\":\"ForbiddenOrigin\"}"),
            };
        }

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

        var call_ctx: core.CallContext = .{
            .host = host,
            .window_id = req.window_id,
        };
        var rpc_ctx = rpc.Ctx.init(self.io, scratch)
            .withEnv(&call_ctx)
            .withRawRequest(req.body, req.headers);
        if (req.header("Origin")) |orig| rpc_ctx.origin = orig;

        if (self.config.acl_policy) |policy| {
            const resolver = self.config.acl_window_label orelse return .{
                .status_code = 403,
                .content_type = "application/json",
                .tauri_response = "error",
                .body = core.OwnedBytes.static("{\"code\":\"ForbiddenAclWindow\"}"),
            };
            const label_opt = resolver(self.config.acl_window_label_ctx, scratch, req.window_id) catch {
                return .{
                    .status_code = 403,
                    .content_type = "application/json",
                    .tauri_response = "error",
                    .body = core.OwnedBytes.static("{\"code\":\"ForbiddenAclWindow\"}"),
                };
            };
            const label = label_opt orelse return .{
                .status_code = 403,
                .content_type = "application/json",
                .tauri_response = "error",
                .body = core.OwnedBytes.static("{\"code\":\"ForbiddenAclWindow\"}"),
            };
            if (!policy.authorizeCall(&rpc_ctx, cmd_name, label)) return .{
                .status_code = 403,
                .content_type = "application/json",
                .tauri_response = "error",
                .body = core.OwnedBytes.static("{\"code\":\"Forbidden\"}"),
            };
        }

        // P0-3: in isolation mode the custom-protocol body is an AES-GCM envelope. Open it with
        // the Pure-Zig key before the command table ever sees the plaintext. A missing / tampered
        // envelope is a hard 403 — there is no silent fallback to plaintext.
        const dispatch_body: []const u8 = if (self.config.isolation_key) |key| blk: {
            break :blk isolation.open(scratch, key, req.body) catch {
                return .{
                    .status_code = 403,
                    .content_type = "application/json",
                    .tauri_response = "error",
                    .body = core.OwnedBytes.static("{\"code\":\"ForbiddenIsolationEnvelope\"}"),
                };
            };
        } else req.body;

        var out = self.rpc_handler.dispatch(self.allocator, &rpc_ctx, cmd_name, dispatch_body);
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

    fn handleTauriAsset(self: *const ProtocolRouter, req: IncomingSchemeRequest, raw_path: []const u8) RoutedResponse {
        return self.handleTauriAssetWithInjection(req, raw_path, null);
    }

    fn handleTauriAssetWithInjection(self: *const ProtocolRouter, req: IncomingSchemeRequest, raw_path: []const u8, explicit_injection: ?[]const u8) RoutedResponse {
        const catalog = self.config.assets orelse {
            return .{
                .status_code = 404,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Not Found"),
            };
        };

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const isolation_hex: []const u8 = if (self.config.isolation_key) |key| blk: {
            const hex = isolation.keyHex(key);
            break :blk scratch.dupe(u8, &hex) catch "";
        } else "";
        const head_inject: ?[]const u8 = explicit_injection orelse if (self.config.inject_bootstrap_into_html)
            js_bootstrap.renderInlineHtmlTagAlloc(scratch, .{
                .label = self.config.default_window_label,
                .invoke_key = self.config.invoke_key,
                .isolation_key_hex = isolation_hex,
                .freeze_prototype = self.config.freeze_prototype,
            }) catch null
        else
            null;

        var resolved = catalog.resolve(self.allocator, raw_path, .{
            .range_header = req.header("Range"),
            .spa_fallback = true,
            .html_head_injection = head_inject,
            .accept_encoding = req.header("Accept-Encoding"),
        }) catch {
            return .{
                .status_code = 500,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Asset Read Error"),
            };
        };
        defer resolved.deinit();

        var resp: RoutedResponse = .{
            .status_code = @backingInt(resolved.status),
            .content_type = resolved.mime_type,
            .accept_ranges = true,
            .csp_header = if (web.mime.isHtml(resolved.mime_type)) self.config.csp else null,
            .content_encoding = resolved.content_encoding,
            .vary_accept_encoding = resolved.vary_accept_encoding,
            .body = resolved.body.move(),
        };
        var cr_buf: [64]u8 = undefined;
        if (resolved.contentRangeHeader(&cr_buf)) |cr| {
            @memcpy(resp.content_range_buf[0..cr.len], cr);
            resp.content_range_len = cr.len;
        }
        return resp;
    }

    fn renderIsolationInlineScript(scratch: Allocator, key: isolation.Key) ?[]u8 {
        const hex = isolation.keyHex(key);
        var aw: std.Io.Writer.Allocating = .init(scratch);
        defer aw.deinit();
        aw.writer.writeAll("<script>const __TAURI_ISOLATION_KEY__=") catch return null;
        html_escape.writeJsonString(&aw.writer, &hex, true) catch return null;
        aw.writer.writeAll(";const __tauriIsolationBytes=Uint8Array.from(__TAURI_ISOLATION_KEY__.match(/../g),h=>parseInt(h,16));const __tauriIsolationB64=b=>{let s='';for(let i=0;i<b.length;i+=8192)s+=String.fromCharCode(...b.subarray(i,i+8192));return btoa(s)};window.addEventListener('message',async e=>{if(e.source!==parent||!e.ports||!e.ports[0])return;const port=e.ports[0];try{const key=await crypto.subtle.importKey('raw',__tauriIsolationBytes,{name:'AES-GCM'},false,['encrypt']);const nonce=crypto.getRandomValues(new Uint8Array(12));const value=e.data.data;const bytes=typeof value==='string'?new TextEncoder().encode(value):value instanceof ArrayBuffer?new Uint8Array(value):new Uint8Array(value.buffer,value.byteOffset,value.byteLength);const ct=new Uint8Array(await crypto.subtle.encrypt({name:'AES-GCM',iv:nonce,tagLength:128,additionalData:new TextEncoder().encode('ziggurats-isolation-v1')},key,bytes));port.postMessage({payload:JSON.stringify({nonce:__tauriIsolationB64(nonce),ct:__tauriIsolationB64(ct)})})}catch(_){port.postMessage({error:'IsolationEncryptionFailed'})}});</script>") catch return null;
        return aw.toOwnedSlice() catch null;
    }

    /// Serves the encrypted iframe. `isolation://localhost/index.html` resolves to
    /// `/isolation/index.html` inside the embedded `Assets` catalog, so the same deterministic
    /// bundle carries both the app and its isolation frame on all three OSes.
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
        const trimmed = std.mem.trimStart(u8, raw_path, "/");
        const mapped = std.fmt.allocPrint(scratch, "{s}{s}", .{
            std.mem.trimEnd(u8, self.config.isolation_asset_prefix, "/"),
            if (trimmed.len == 0) "/index.html" else std.fmt.allocPrint(scratch, "/{s}", .{trimmed}) catch return .{
                .status_code = 500,
                .content_type = "text/plain",
                .body = core.OwnedBytes.static("Isolation Asset Error"),
            },
        }) catch return .{
            .status_code = 500,
            .content_type = "text/plain",
            .body = core.OwnedBytes.static("Isolation Asset Error"),
        };
        const key = self.config.isolation_key.?;
        const injection = renderIsolationInlineScript(scratch, key) orelse return .{
            .status_code = 500,
            .content_type = "text/plain",
            .body = core.OwnedBytes.static("Isolation Script Error"),
        };
        return self.handleTauriAssetWithInjection(req, mapped, injection);
    }

    fn handleFilesystemAsset(self: *const ProtocolRouter, req: IncomingSchemeRequest, raw_path: []const u8) RoutedResponse {
        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const trimmed = if (raw_path.len > 1 and raw_path[0] == '/' and raw_path[1] != '/')
            raw_path[1..]
        else
            raw_path;

        const decoded = percentDecodeRawAlloc(scratch, trimmed) catch {
            return .{ .status_code = 400, .content_type = "text/plain", .body = core.OwnedBytes.static("Bad URI") };
        };

        if (decoded.len == 0 or std.mem.indexOfScalar(u8, decoded, 0) != null or containsDotDotSegment(decoded)) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Path Traversal"),
            };
        }

        var allowed = false;
        for (self.config.asset_allow_globs) |pattern| {
            if (glob.match(pattern, decoded)) {
                allowed = true;
                break;
            }
        }
        // P1 #12: a grant picked at runtime (dialog) is honoured on the very next request.
        if (!allowed) {
            if (self.config.asset_scope) |scope| {
                if (scope.allows(decoded)) allowed = true;
            }
        }
        if (!allowed) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Asset Scope"),
            };
        }

        const fs_path = if (!std.fs.path.isAbsolute(decoded) and self.config.asset_root_dir != null)
            (std.fs.path.join(scratch, &.{ self.config.asset_root_dir.?, decoded }) catch {
                return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
            })
        else
            decoded;

        const file_bytes = Io.Dir.cwd().readFileAlloc(self.io, fs_path, self.allocator, .limited(256 * 1024 * 1024)) catch {
            return .{
                .status_code = 404,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Asset Not Found"),
            };
        };
        const mime_type = web.mime.detect(decoded, file_bytes);

        if (req.header("Range")) |range_hdr| {
            switch (web.http_range.evaluate(range_hdr, file_bytes.len)) {
                .partial => |r| {
                    defer self.allocator.free(file_bytes);
                    const sub = self.allocator.dupe(u8, r.slice(file_bytes)) catch {
                        return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
                    };
                    var resp: RoutedResponse = .{
                        .status_code = 206,
                        .content_type = mime_type,
                        .accept_ranges = true,
                        .body = core.OwnedBytes.fromOwnedSlice(self.allocator, sub),
                    };
                    var cr_buf: [64]u8 = undefined;
                    const cr = r.formatContentRange(&cr_buf, file_bytes.len);
                    @memcpy(resp.content_range_buf[0..cr.len], cr);
                    resp.content_range_len = cr.len;
                    return resp;
                },
                .unsatisfiable => {
                    defer self.allocator.free(file_bytes);
                    var resp: RoutedResponse = .{
                        .status_code = 416,
                        .content_type = "text/plain; charset=utf-8",
                        .accept_ranges = true,
                        .body = .empty,
                    };
                    var cr_buf: [48]u8 = undefined;
                    const cr = web.http_range.formatUnsatisfiableContentRange(&cr_buf, file_bytes.len);
                    @memcpy(resp.content_range_buf[0..cr.len], cr);
                    resp.content_range_len = cr.len;
                    return resp;
                },
                .ignore => {},
            }
        }

        return .{
            .status_code = 200,
            .content_type = mime_type,
            .accept_ranges = true,
            .body = core.OwnedBytes.fromOwnedSlice(self.allocator, file_bytes),
        };
    }

    /// Handles `window.__zts.postMessage(...)` from the page.
    pub fn handlePostMessage(
        self: *const ProtocolRouter,
        host: core.Host,
        window_id: core.WindowId,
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
        if (!constantTimeEql(env.__TAURI_INVOKE_KEY__, self.config.invoke_key)) {
            const err_js = std.fmt.allocPrint(
                scratch,
                "window.__TAURI_INTERNALS__.runCallback({d},{{\"code\":\"ForbiddenInvalidInvokeKey\"}});",
                .{env.@"error"},
            ) catch return;
            host.evalJs(window_id, err_js) catch {};
            return;
        }

        const payload_json = extractFieldRawJson(raw_message, "payload") orelse "{}";
        var call_ctx: core.CallContext = .{ .host = host, .window_id = window_id };
        var rpc_ctx = rpc.Ctx.init(self.io, scratch).withEnv(&call_ctx);

        var out = self.rpc_handler.dispatch(scratch, &rpc_ctx, env.cmd, payload_json);
        defer out.deinit();

        const target_cb = if (out.status == .ok) env.callback else env.@"error";
        var aw: std.Io.Writer.Allocating = .init(scratch);
        defer aw.deinit();
        aw.writer.print("window.__TAURI_INTERNALS__.runCallback({d},", .{target_cb}) catch return;
        if (std.mem.startsWith(u8, out.content_type, "application/json")) {
            aw.writer.writeAll(if (out.body.slice().len > 0) out.body.slice() else "null") catch return;
        } else {
            html_escape.writeJsonString(&aw.writer, out.body.slice(), true) catch return;
        }
        aw.writer.writeAll(");") catch return;
        host.evalJs(window_id, aw.written()) catch {};
    }
};

fn containsDotDotSegment(p: []const u8) bool {
    var i: usize = 0;
    while (i < p.len) {
        while (i < p.len and (p[i] == '/' or p[i] == '\\')) : (i += 1) {}
        const start = i;
        while (i < p.len and p[i] != '/' and p[i] != '\\') : (i += 1) {}
        if (std.mem.eql(u8, p[start..i], "..")) return true;
    }
    return false;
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

test "ProtocolRouter freezes prototypes in the inline HTML bootstrap when enabled" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const assets: web.Assets = .{
        .entries = &.{.{
            .path = "/index.html",
            .bytes = "<html><head><script>appStart()</script></head><body></body></html>",
        }},
    };

    for ([_]bool{ false, true }) |freeze_prototype| {
        const router = ProtocolRouter.init(testing.allocator, testing.io, .{
            .invoke_key = "k",
            .assets = &assets,
            .inject_bootstrap_into_html = true,
            .freeze_prototype = freeze_prototype,
        }, bound.handler());

        var response = router.handleRequest(rec.host(), .{
            .window_id = win,
            .method = "GET",
            .uri = "tauri://localhost/index.html",
        });
        defer response.body.deinit();
        try testing.expectEqual(@as(u16, 200), response.status_code);
        const html = response.body.slice();
        try testing.expect(std.mem.indexOf(u8, html, "__TAURI_INTERNALS__") != null);
        const freeze_at = std.mem.indexOf(u8, html, "Object.freeze(Object.prototype)");
        try testing.expectEqual(freeze_prototype, freeze_at != null);
        if (freeze_at) |at| {
            const app_at = std.mem.indexOf(u8, html, "<script>appStart()</script>").?;
            try testing.expect(at < app_at);
        }
    }
}

test "ProtocolRouter enforces Invoke-Key & Origin, percent-decodes plugin commands, and blocks asset traversal" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const AppCmds = struct {
        pub fn greet(args: struct { who: []const u8 }) []const u8 {
            return args.who;
        }
    };
    const S = rpc.Schema(.{ .root = AppCmds });
    var bound = S.bind(.{});

    const assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/index.html", .bytes = "<html><head></head><body>Hi</body></html>" },
            .{ .path = "/voice.bin", .bytes = "0123456789ABCDEF" },
        },
    };

    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "super-secret-invoke-key",
        .assets = &assets,
        .inject_bootstrap_into_html = true,
        .asset_allow_globs = &.{"allowed/**"},
    }, bound.handler());

    // 1. Wrong Invoke-Key -> 403 Forbidden!
    var bad_key = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &.{.{ .name = "Tauri-Invoke-Key", .value = "wrong-key" }},
        .body = "{\"who\":\"attacker\"}",
    });
    defer bad_key.body.deinit();
    try testing.expectEqual(@as(u16, 403), bad_key.status_code);
    try testing.expectEqualStrings("error", bad_key.tauri_response.?);

    // 2. Evil Origin -> 403 Forbidden even if Invoke-Key somehow leaked!
    var bad_origin = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &.{
            .{ .name = "Tauri-Invoke-Key", .value = "super-secret-invoke-key" },
            .{ .name = "Origin", .value = "https://evil.example" },
        },
        .body = "{\"who\":\"attacker\"}",
    });
    defer bad_origin.body.deinit();
    try testing.expectEqual(@as(u16, 403), bad_origin.status_code);

    // 3. Valid IPC call (Windows sub-origin URL style also works!) -> 200 OK!
    var ok_ipc = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "http://ipc.localhost/greet",
        .headers = &.{
            .{ .name = "Tauri-Invoke-Key", .value = "super-secret-invoke-key" },
            .{ .name = "Origin", .value = "http://tauri.localhost" },
        },
        .body = "{\"who\":\"Z-Ts\"}",
    });
    defer ok_ipc.body.deinit();
    try testing.expectEqual(@as(u16, 200), ok_ipc.status_code);
    try testing.expectEqualStrings("ok", ok_ipc.tauri_response.?);
    try testing.expectEqualStrings("\"Z-Ts\"", ok_ipc.body.slice());

    // 4. `tauri://localhost/deep/route` SPA fallback + inline bootstrap `<script>` + HTTP 206 Range!
    var html_res = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/deep/route",
    });
    defer html_res.body.deinit();
    try testing.expectEqual(@as(u16, 200), html_res.status_code);
    try testing.expect(std.mem.indexOf(u8, html_res.body.slice(), "__TAURI_INTERNALS__") != null);

    var range_res = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/voice.bin",
        .headers = &.{.{ .name = "Range", .value = "bytes=4-9" }},
    });
    defer range_res.body.deinit();
    try testing.expectEqual(@as(u16, 206), range_res.status_code);
    try testing.expectEqualStrings("456789", range_res.body.slice());

    // 5. `asset://localhost/allowed/../../etc/passwd` path traversal -> 403 Forbidden!
    var trav = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed%2F..%2F..%2Fetc%2Fpasswd",
    });
    defer trav.body.deinit();
    try testing.expectEqual(@as(u16, 403), trav.status_code);
}

test "P0-3: isolation mode decrypts envelopes, rejects plaintext, and serves the encrypted iframe" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const AppCmds = struct {
        pub fn greet(args: struct { who: []const u8 }) []const u8 {
            return args.who;
        }
    };
    const S = rpc.Schema(.{ .root = AppCmds });
    var bound = S.bind(.{});
    const key = isolation.keyFor("com.example.isolated", "");
    const nonce: isolation.Nonce = .{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 42, 43 };

    const assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/index.html", .bytes = "<html><head></head><body>app</body></html>" },
            .{ .path = "/isolation/index.html", .bytes = "<html><head></head><body>isolated</body></html>" },
        },
    };
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "iso-key",
        .assets = &assets,
        .inject_bootstrap_into_html = true,
        .isolation_key = key,
    }, bound.handler());

    const headers = [_]HeaderPair{.{ .name = "Tauri-Invoke-Key", .value = "iso-key" }};
    const envelope = try isolation.seal(testing.allocator, key, nonce, "{\"who\":\"from the iframe\"}");
    defer testing.allocator.free(envelope);

    // 1. Encrypted body reaches the command as the original plaintext payload.
    var ok = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = envelope,
    });
    defer ok.body.deinit();
    try testing.expectEqual(@as(u16, 200), ok.status_code);
    try testing.expectEqualStrings("\"from the iframe\"", ok.body.slice());
    try testing.expect(std.mem.indexOf(u8, envelope, "from the iframe") == null);

    // 2. Plaintext is rejected even with a valid CSRF key: the isolation iframe is mandatory.
    var plain = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = "{\"who\":\"plaintext\"}",
    });
    defer plain.body.deinit();
    try testing.expectEqual(@as(u16, 403), plain.status_code);
    try testing.expectEqualStrings("{\"code\":\"ForbiddenIsolationEnvelope\"}", plain.body.slice());

    // 3. A valid envelope sealed with a different key fails authentication.
    const wrong = try isolation.seal(testing.allocator, isolation.deriveKey("other-app"), nonce, "{\"who\":\"x\"}");
    defer testing.allocator.free(wrong);
    var forged = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = wrong,
    });
    defer forged.body.deinit();
    try testing.expectEqual(@as(u16, 403), forged.status_code);

    // 4. `isolation://localhost/` serves the iframe from the same deterministic bundle, with
    //    the AES key injected into its bootstrap (not into the outer app's page).
    var iframe = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "isolation://localhost/index.html",
    });
    defer iframe.body.deinit();
    try testing.expectEqual(@as(u16, 200), iframe.status_code);
    try testing.expect(std.mem.indexOf(u8, iframe.body.slice(), "isolated") != null);
    const hex = isolation.keyHex(key);
    try testing.expect(std.mem.indexOf(u8, iframe.body.slice(), &hex) != null);

    // 5. Windows-style sub-origin URL for the same scheme.
    try testing.expectEqual(SchemeKind.isolation, classifyUri("http://isolation.localhost/index.html").kind);
}

test "ACL policy gates IPC commands by window label and fails closed without a resolver" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const AppCmds = struct {
        pub fn greet(args: struct { who: []const u8 }) []const u8 {
            return args.who;
        }
    };
    const S = rpc.Schema(.{ .root = AppCmds });
    var bound = S.bind(.{});

    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "acl.json", .json = "{\"identifier\":\"main\",\"windows\":[\"main\"],\"permissions\":[\"allow-greet\"]}" }},
    });
    defer policy.deinit();

    const Resolver = struct {
        fn resolve(ud: ?*anyopaque, allocator: Allocator, _: core.WindowId) Allocator.Error!?[]const u8 {
            const label: *const []const u8 = @ptrCast(@alignCast(ud.?));
            return try allocator.dupe(u8, label.*);
        }
    };
    var label: []const u8 = "main";
    const headers = [_]HeaderPair{.{ .name = "Tauri-Invoke-Key", .value = "k" }};
    const req: IncomingSchemeRequest = .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = "{\"who\":\"acl\"}",
    };

    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .acl_policy = &policy,
        .acl_window_label = Resolver.resolve,
        .acl_window_label_ctx = @ptrCast(&label),
    }, bound.handler());

    var ok = router.handleRequest(rec.host(), req);
    defer ok.body.deinit();
    try testing.expectEqual(@as(u16, 200), ok.status_code);

    label = "settings";
    var denied = router.handleRequest(rec.host(), req);
    defer denied.body.deinit();
    try testing.expectEqual(@as(u16, 403), denied.status_code);
    try testing.expectEqualStrings("{\"code\":\"Forbidden\"}", denied.body.slice());

    const no_resolver = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .acl_policy = &policy,
    }, bound.handler());
    var nr = no_resolver.handleRequest(rec.host(), req);
    defer nr.body.deinit();
    try testing.expectEqual(@as(u16, 403), nr.status_code);
    try testing.expectEqualStrings("{\"code\":\"ForbiddenAclWindow\"}", nr.body.slice());
}

test "P0-4: Accept-Encoding gzip is served from the embedded twin with Vary and Range coexistence" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const raw = "export const bundle = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';\n";
    const twin = "\x1f\x8bGZIP-TWIN";
    const entries = [_]web.StaticAsset{.{ .path = "/app.js", .bytes = raw }};
    const twins = [_]?[]const u8{twin};
    const assets: web.Assets = .{ .entries = &entries, .gzip_entries = &twins };
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .assets = &assets,
    }, bound.handler());

    // 1. Negotiated -> twin, Content-Encoding + Vary headers.
    var zipped = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
        .headers = &.{.{ .name = "Accept-Encoding", .value = "gzip, deflate" }},
    });
    defer zipped.body.deinit();
    try testing.expectEqual(@as(u16, 200), zipped.status_code);
    try testing.expectEqualStrings(twin, zipped.body.slice());
    try testing.expectEqualStrings("gzip", zipped.content_encoding.?);
    try testing.expect(zipped.vary_accept_encoding);
    {
        const hdrs = try zipped.intoHeaderSlice(testing.allocator);
        defer testing.allocator.free(hdrs);
        try testing.expect(hasHeader(hdrs, "Content-Encoding", "gzip"));
        try testing.expect(hasHeader(hdrs, "Vary", "Accept-Encoding"));
    }

    // 2. No negotiation -> raw bytes, no Content-Encoding.
    var plain = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
    });
    defer plain.body.deinit();
    try testing.expectEqualStrings(raw, plain.body.slice());
    try testing.expect(plain.content_encoding == null);

    // 3. Range wins over compression: 206 over the *uncompressed* representation.
    var ranged = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
        .headers = &.{
            .{ .name = "Accept-Encoding", .value = "gzip" },
            .{ .name = "Range", .value = "bytes=0-5" },
        },
    });
    defer ranged.body.deinit();
    try testing.expectEqual(@as(u16, 206), ranged.status_code);
    try testing.expectEqualStrings("export", ranged.body.slice());
    try testing.expect(ranged.content_encoding == null);

    // 4. `gzip;q=0` is an explicit refusal.
    var refused = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
        .headers = &.{.{ .name = "Accept-Encoding", .value = "gzip;q=0" }},
    });
    defer refused.body.deinit();
    try testing.expectEqualStrings(raw, refused.body.slice());
}

fn hasHeader(hdrs: []const HeaderPair, name: []const u8, value: []const u8) bool {
    for (hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name) and std.mem.eql(u8, h.value, value)) return true;
    }
    return false;
}

test "P1 #12: a runtime asset:// grant is honoured on the very next request" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];
    try tmp.dir.createDirPath(testing.io, "allowed");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "allowed/pic.png", .data = "PNGDATA" });

    var scope = try asset_scope.AssetScope.init(testing.allocator, testing.io, &.{}, null);
    defer scope.deinit();

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .asset_root_dir = root,
        .asset_allow_globs = &.{},
        .asset_scope = &scope,
    }, bound.handler());

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    // 1. No grant yet -> 403, even though the file exists on disk.
    var denied = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/pic.png",
    });
    defer denied.body.deinit();
    try testing.expectEqual(@as(u16, 403), denied.status_code);

    // 2. Add the grant at runtime -> 200 with the file bytes.
    try testing.expect(try scope.add("allowed/**"));
    var granted = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/pic.png",
    });
    defer granted.body.deinit();
    try testing.expectEqual(@as(u16, 200), granted.status_code);
    try testing.expectEqualStrings("PNGDATA", granted.body.slice());

    // 3. Removing the grant immediately re-locks the path.
    try testing.expect(try scope.remove("allowed/**"));
    var revoked = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/pic.png",
    });
    defer revoked.body.deinit();
    try testing.expectEqual(@as(u16, 403), revoked.status_code);
}

test "M6-17: ipc:// exposes raw body and case-insensitive request headers on rpc.Ctx" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const RawCmds = struct {
        pub fn upload(ctx: *rpc.Ctx) error{MissingHeader}![]const u8 {
            const trace = ctx.header("x-trace-id") orelse return error.MissingHeader;
            const ctype = ctx.header("CONTENT-TYPE") orelse return error.MissingHeader;
            return std.fmt.allocPrint(ctx.scratch, "{s}|{s}|{d}|{x}", .{
                trace,
                ctype,
                ctx.raw_body.?.len,
                ctx.raw_body.?,
            }) catch return error.MissingHeader;
        }
    };
    const S = rpc.Schema(.{ .root = RawCmds });
    var bound = S.bind(.{});
    const assets: web.Assets = .{ .entries = &.{} };
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .assets = &assets,
    }, bound.handler());

    var res = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/upload",
        .headers = &.{
            .{ .name = "Tauri-Invoke-Key", .value = "k" },
            .{ .name = "Content-Type", .value = "application/octet-stream" },
            .{ .name = "X-Trace-ID", .value = "t-42" },
        },
        .body = "\x00\xff\x10",
    });
    defer res.body.deinit();
    try testing.expectEqual(@as(u16, 200), res.status_code);
    try testing.expectEqualStrings("\"t-42|application/octet-stream|3|00ff10\"", res.body.slice());

    var missing = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/upload",
        .headers = &.{.{ .name = "Tauri-Invoke-Key", .value = "k" }},
        .body = "",
    });
    defer missing.body.deinit();
    try testing.expectEqual(@as(u16, 400), missing.status_code);
    try testing.expectEqualStrings("{\"code\":\"MissingHeader\"}", missing.body.slice());
}
