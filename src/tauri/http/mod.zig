//! `plugin:http|*` — opt-in, scope-checked HTTP client over a pluggable `Transport`.
//!
//! The plugin itself opens no sockets and has no TLS stack: the application installs a
//! `Transport` (a native client, a proxy through the host, or a mock in tests). What lives here
//! is the security boundary shared by every transport: the URL scope (allow/deny globs, SSRF
//! guard, re-checked on every redirect hop), method/header validation, a response size cap,
//! and generational handles for pending requests and body streams.
//!
//! Not part of `CorePluginsSchema`: merge `.http = HttpCommands` only when needed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const acl = @import("../acl.zig");

/// URL scope, SSRF guard and method/header validation.
pub const scope = @import("scope.zig");
/// URL allow/deny rules and limits (see `scope.HttpScope`).
pub const HttpScope = scope.HttpScope;
/// Real PureZig transport: `std.http.Client` over `std.Io.net` (HTTP/1.1 and HTTPS, `link_libc = false`).
pub const std_transport = @import("std_transport.zig");
/// Live `Transport` implementation backed by `std.http.Client`; never follows redirects itself.
pub const StdHttpTransport = std_transport.StdHttpTransport;
/// Sealed `ValidatedUrl` / `AuthorizedHttpTarget` shared with `plugin:updater`.
pub const target = @import("target.zig");
/// Scheme/host/port-validated URL (see `target.ValidatedUrl`).
pub const ValidatedUrl = target.ValidatedUrl;
/// URL proven to pass the HTTP scope and ACL URL scope (see `target.AuthorizedHttpTarget`).
pub const AuthorizedHttpTarget = target.AuthorizedHttpTarget;
/// Redirect handling policy (see `scope.RedirectPolicy`).
pub const RedirectPolicy = scope.RedirectPolicy;

/// Bytes returned by a single `fetch_read_body` call at most.
pub const read_chunk_size = 64 * 1024;

/// One request or response header.
pub const Header = struct {
    /// Header name.
    name: []const u8,
    /// Header value.
    value: []const u8,
};

/// Errors a `Transport` may return.
pub const TransportError = error{
    OutOfMemory,
    /// The deadline passed before the operation finished.
    Timeout,
    /// The connection could not be established or was reset.
    ConnectionFailed,
    /// The transport aborted the operation.
    Cancelled,
    /// The peer sent something that is not valid HTTP.
    ProtocolError,
    /// The resolved target IP is loopback, private, link-local, or otherwise reserved.
    PrivateAddressBlocked,
};

/// Every error `plugin:http` commands return.
pub const HttpError = scope.ScopeError || TransportError || error{
    /// The `rid` does not name a live request or body (closed, forged or stale).
    BadResourceId,
    /// More redirect hops than `HttpScope.max_redirects`.
    TooManyRedirects,
    /// The body exceeded `HttpScope.max_response_bytes`.
    ResponseTooLarge,
    /// No transport is installed.
    Unsupported,
};

/// One outgoing request as handed to a `Transport`. All slices are borrowed for the call.
pub const Request = struct {
    /// Upper-case HTTP method.
    method: []const u8,
    /// Absolute URL already checked against the scope.
    url: []const u8,
    /// Request headers, already validated.
    headers: []const Header,
    /// Request body (empty for none).
    body: []const u8,
    /// Deadline for the whole exchange in milliseconds; `0` means the transport default.
    timeout_ms: u32,
    /// Authorization proof minted by `HttpState.sendChecked`; `null` only for hand-built requests,
    /// which `StdHttpTransport` refuses.
    target: ?AuthorizedHttpTarget = null,
};

/// A streaming response body. `close` must be called exactly once.
pub const Body = struct {
    /// Opaque transport state.
    ctx: ?*anyopaque,
    /// Read/close callbacks.
    vtable: *const VTable,

    /// Callbacks backing a `Body`.
    pub const VTable = struct {
        /// Reads up to `buf.len` bytes; `0` means end of body.
        read: *const fn (ctx: ?*anyopaque, buf: []u8) TransportError!usize,
        /// Releases the body and everything it owns (status text and headers included).
        close: *const fn (ctx: ?*anyopaque) void,
        /// Best-effort non-blocking cancellation hook invoked while a read is in flight.
        cancel: ?*const fn (ctx: ?*anyopaque) void = null,
    };

    /// Reads the next chunk into `buf`.
    pub fn read(self: Body, buf: []u8) TransportError!usize {
        return self.vtable.read(self.ctx, buf);
    }

    /// Releases the body.
    pub fn close(self: Body) void {
        self.vtable.close(self.ctx);
    }

    /// Best-effort cancellation of an in-flight read; no-op when unsupported.
    pub fn cancel(self: Body) void {
        if (self.vtable.cancel) |cancel_fn| cancel_fn(self.ctx);
    }
};

/// Response head plus its body stream. `status_text` and `headers` stay valid until `body.close()`.
pub const Response = struct {
    /// HTTP status code.
    status: u16,
    /// Reason phrase.
    status_text: []const u8 = "",
    /// Response headers.
    headers: []const Header = &.{},
    /// Streaming body; always closed by the plugin.
    body: Body,

    /// First header named `name` (case-insensitive).
    pub fn header(self: Response, name: []const u8) ?[]const u8 {
        for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

/// Pluggable HTTP transport. Redirects must NOT be followed by the transport itself: the plugin
/// follows them so every hop is checked against the scope.
pub const Transport = struct {
    /// Opaque transport state.
    ctx: ?*anyopaque,
    /// Transport callbacks.
    vtable: *const VTable,

    /// Callbacks backing a `Transport`.
    pub const VTable = struct {
        /// Performs one HTTP exchange and returns the response head with an open body.
        send: *const fn (ctx: ?*anyopaque, req: *const Request) TransportError!Response,
    };
};

const PendingRequest = struct {
    method: []u8,
    url: []u8,
    headers: []Header,
    body: []u8,
    timeout_ms: u32,

    fn deinit(self: *PendingRequest, a: Allocator) void {
        for (self.headers) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(self.headers);
        a.free(self.method);
        a.free(self.url);
        a.free(self.body);
    }
};

const BodyEntry = struct {
    body: Body,
    read_total: usize = 0,
    in_flight: bool = false,
    closing: bool = false,
    active_ops: u32 = 0,
};

const RequestHandle = core.Handle(.http_request);
const BodyHandle = core.Handle(.http_body);

/// Runtime state for `plugin:http`.
pub const HttpState = struct {
    /// Allocator owning pending requests and pool storage.
    allocator: Allocator,
    /// IO token used by `mu`.
    io: Io,
    /// Guards both pools.
    mu: Io.Mutex = .init,
    /// Wakes waiters when an in-flight body read finishes or closes.
    cond: Io.Condition = .init,
    /// Installed transport; `null` makes every send fail with `Unsupported`.
    transport: ?Transport,
    /// URL rules and limits.
    scope: HttpScope,
    /// Requests created by `fetch` and not yet sent or cancelled.
    requests: core.HandlePool(PendingRequest, .http_request) = .empty,
    /// Open response bodies created by `fetch_send`.
    bodies: core.HandlePool(BodyEntry, .http_body) = .empty,

    /// Creates a state with `transport` and `http_scope`.
    pub fn init(allocator: Allocator, io: Io, transport: ?Transport, http_scope: HttpScope) HttpState {
        return .{ .allocator = allocator, .io = io, .transport = transport, .scope = http_scope };
    }

    /// Frees pending requests and closes every open body.
    pub fn deinit(self: *HttpState) void {
        var it = self.requests.iterator();
        while (it.next()) |e| e.value_ptr.deinit(self.allocator);
        self.requests.deinit(self.allocator);
        var bit = self.bodies.iterator();
        while (bit.next()) |e| e.value_ptr.body.close();
        self.bodies.deinit(self.allocator);
        self.* = undefined;
    }

    /// Number of requests and bodies currently held (for leak checks and diagnostics).
    pub fn openHandles(self: *HttpState) u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.requests.count() + self.bodies.count();
    }

    /// Validates and stores a request; returns its `rid`.
    pub fn createRequest(self: *HttpState, cfg: ClientConfig) HttpError!u53 {
        try scope.validateMethod(cfg.method);
        try self.scope.checkUrl(cfg.url);
        for (cfg.headers) |pair| {
            if (pair.len != 2) return error.InvalidHeader;
            try scope.validateHeader(pair[0], pair[1]);
        }
        const a = self.allocator;
        var req: PendingRequest = .{
            .method = try a.dupe(u8, cfg.method),
            .url = &.{},
            .headers = &.{},
            .body = &.{},
            .timeout_ms = cfg.connect_timeout orelse 0,
        };
        errdefer req.deinit(a);
        req.url = try a.dupe(u8, cfg.url);
        req.body = try a.dupe(u8, cfg.data orelse "");
        const headers = try a.alloc(Header, cfg.headers.len);
        for (headers) |*h| h.* = .{ .name = &.{}, .value = &.{} };
        req.headers = headers;
        for (cfg.headers, headers) |pair, *h| {
            h.name = try a.dupe(u8, pair[0]);
            h.value = try a.dupe(u8, pair[1]);
        }
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const handle = self.requests.acquire(a, req) catch |e| return mapPool(e);
        return handle.toU53();
    }

    fn takeRequest(self: *HttpState, rid: u53) HttpError!PendingRequest {
        const h = RequestHandle.fromU53(rid) catch return error.BadResourceId;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.requests.release(h) catch error.BadResourceId;
    }

    /// Drops a pending request without sending it.
    pub fn cancelRequest(self: *HttpState, rid: u53) HttpError!void {
        var req = try self.takeRequest(rid);
        req.deinit(self.allocator);
    }

    /// Sends the request `rid`, following redirects under the scope's policy. The caller owns
    /// `out_url` (allocated with `self.allocator`) and must close the returned body via `storeBody`
    /// or `Body.close`.
    pub fn send(self: *HttpState, rid: u53, out_url: *[]u8) HttpError!Response {
        return self.sendChecked(rid, out_url, null);
    }

    /// Like `send`, additionally enforcing `acl.scopeAllowsUrl(ctx, ...)` on the initial URL and
    /// every redirect hop, and stripping `Authorization`, `Proxy-Authorization`, and `Cookie`
    /// headers when a redirect crosses origins.
    pub fn sendChecked(self: *HttpState, rid: u53, out_url: *[]u8, ctx: ?*const rpc.Ctx) HttpError!Response {
        const transport = self.transport orelse return error.Unsupported;
        var req = try self.takeRequest(rid);
        defer req.deinit(self.allocator);
        var url = try self.allocator.dupe(u8, req.url);
        errdefer self.allocator.free(url);
        var target_url = try AuthorizedHttpTarget.authorize(&self.scope, ctx, url);
        var current_headers: []const Header = req.headers;
        var owned_headers: ?[]Header = null;
        defer if (owned_headers) |oh| self.allocator.free(oh);
        var method: []const u8 = req.method;
        var body: []const u8 = req.body;
        var hops: u8 = 0;
        while (true) {
            const wire: Request = .{
                .method = method,
                .url = url,
                .headers = current_headers,
                .body = body,
                .timeout_ms = req.timeout_ms,
                .target = target_url,
            };
            if (!target_url.verifySeal() or !std.mem.eql(u8, target_url.url.url, url)) return error.InvalidUrl;
            const resp = try transport.vtable.send(transport.ctx, &wire);
            const is_redirect = switch (resp.status) {
                301, 302, 303, 307, 308 => true,
                else => false,
            };
            const location = if (is_redirect) resp.header("location") else null;
            if (location == null) {
                out_url.* = url;
                return resp;
            }
            defer resp.body.close();
            if (hops >= self.scope.max_redirects) return error.TooManyRedirects;
            hops += 1;
            var buf: [scope.max_url_len]u8 = undefined;
            const next = try scope.resolveLocation(&buf, url, location.?);
            try self.scope.checkRedirect(url, next);
            _ = try AuthorizedHttpTarget.authorize(&self.scope, ctx, next);
            if (!scope.isSameOrigin(url, next)) {
                try stripSensitiveHeaders(self.allocator, &current_headers, &owned_headers);
            }
            const next_owned = try self.allocator.dupe(u8, next);
            self.allocator.free(url);
            url = next_owned;
            // Re-mint against the owned `url`: the pre-check above borrowed the transient `buf`.
            target_url = try AuthorizedHttpTarget.authorize(&self.scope, ctx, url);
            const keeps_method = std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD");
            if (resp.status == 303) {
                // RFC 9110 §15.4.4: 303 rewrites everything except GET/HEAD to GET and drops the body.
                if (!keeps_method) method = "GET";
                body = "";
            } else if ((resp.status == 301 or resp.status == 302) and std.mem.eql(u8, method, "POST")) {
                method = "GET";
                body = "";
            }
        }
    }

    /// Registers an open body and returns its `rid`; closes it on failure.
    pub fn storeBody(self: *HttpState, resp: Response) HttpError!u53 {
        if (resp.header("content-length")) |len_text| {
            const len = std.fmt.parseInt(u64, len_text, 10) catch std.math.maxInt(u64);
            if (len > self.scope.max_response_bytes) {
                resp.body.close();
                return error.ResponseTooLarge;
            }
        }
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const h = self.bodies.acquire(self.allocator, .{ .body = resp.body }) catch |e| {
            resp.body.close();
            return mapPool(e);
        };
        return h.toU53();
    }

    /// Reads the next chunk of body `rid` into `buf`. Returns `0` at the end, at which point the
    /// body is closed and its `rid` released. Any error also closes and releases it.
    pub fn readBody(self: *HttpState, rid: u53, buf: []u8) HttpError!usize {
        const h = BodyHandle.fromU53(rid) catch return error.BadResourceId;
        const b = blk: {
            self.mu.lockUncancelable(self.io);
            while (true) {
                const entry = self.bodies.getPtr(h) orelse {
                    self.mu.unlock(self.io);
                    return error.BadResourceId;
                };
                if (entry.closing) {
                    self.mu.unlock(self.io);
                    return error.BadResourceId;
                }
                if (!entry.in_flight) {
                    entry.in_flight = true;
                    entry.active_ops += 1;
                    const body = entry.body;
                    self.mu.unlock(self.io);
                    break :blk body;
                }
                self.cond.waitUncancelable(self.io, &self.mu);
            }
        };

        const read_res = b.read(buf);

        self.mu.lockUncancelable(self.io);
        const entry = self.bodies.getPtr(h).?;
        entry.in_flight = false;
        entry.active_ops -= 1;

        var result: HttpError!usize = undefined;
        var finish = false;
        if (read_res) |n| {
            if (entry.closing) {
                result = error.BadResourceId;
                finish = true;
            } else {
                entry.read_total = std.math.add(usize, entry.read_total, n) catch std.math.maxInt(usize);
                if (entry.read_total > self.scope.max_response_bytes) {
                    result = error.ResponseTooLarge;
                    finish = true;
                } else {
                    result = n;
                    finish = (n == 0);
                }
            }
        } else |err| {
            result = err;
            finish = true;
        }

        if (finish) entry.closing = true;
        const should_close = entry.closing and entry.active_ops == 0;
        if (should_close) _ = self.bodies.release(h) catch {};
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        if (should_close) b.close();
        return result;
    }

    /// Closes body `rid` and releases its handle.
    pub fn closeBody(self: *HttpState, rid: u53) HttpError!void {
        const h = BodyHandle.fromU53(rid) catch return error.BadResourceId;
        self.mu.lockUncancelable(self.io);
        const entry = self.bodies.getPtr(h) orelse {
            self.mu.unlock(self.io);
            return error.BadResourceId;
        };
        if (entry.closing) {
            self.mu.unlock(self.io);
            return error.BadResourceId;
        }
        entry.closing = true;
        const b = entry.body;
        if (entry.active_ops == 0) {
            _ = self.bodies.release(h) catch {};
            self.cond.broadcast(self.io);
            self.mu.unlock(self.io);
            b.close();
            return;
        }
        if (b.vtable.cancel == null) {
            self.cond.broadcast(self.io);
            self.mu.unlock(self.io);
            return;
        }
        entry.active_ops += 1;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        b.cancel();

        self.mu.lockUncancelable(self.io);
        const post = self.bodies.getPtr(h).?;
        post.active_ops -= 1;
        const should_close = post.active_ops == 0;
        if (should_close) _ = self.bodies.release(h) catch {};
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
        if (should_close) b.close();
    }
};

fn isSensitiveRedirectHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "authorization") or
        std.ascii.eqlIgnoreCase(name, "proxy-authorization") or
        std.ascii.eqlIgnoreCase(name, "cookie");
}

fn stripSensitiveHeaders(
    allocator: Allocator,
    current_headers: *[]const Header,
    owned_headers: *?[]Header,
) Allocator.Error!void {
    if (owned_headers.* != null or current_headers.*.len == 0) return;
    var keep_count: usize = 0;
    for (current_headers.*) |h| {
        if (!isSensitiveRedirectHeader(h.name)) keep_count += 1;
    }
    if (keep_count == current_headers.*.len) return;
    if (keep_count == 0) {
        current_headers.* = &.{};
        return;
    }
    const filtered = try allocator.alloc(Header, keep_count);
    var idx: usize = 0;
    for (current_headers.*) |h| {
        if (!isSensitiveRedirectHeader(h.name)) {
            filtered[idx] = h;
            idx += 1;
        }
    }
    owned_headers.* = filtered;
    current_headers.* = filtered;
}

fn mapPool(err: anyerror) HttpError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.BadResourceId;
}

/// `clientConfig` of `@tauri-apps/plugin-http` `fetch`.
pub const ClientConfig = struct {
    /// Upper-case HTTP method.
    method: []const u8 = "GET",
    /// Absolute `http(s)` URL.
    url: []const u8,
    /// `[name, value]` pairs.
    headers: []const []const []const u8 = &.{},
    /// Request body as a string (`null` for none).
    data: ?[]const u8 = null,
    /// Timeout in milliseconds.
    connect_timeout: ?u32 = null,
};

/// Result of `fetch_send`.
pub const FetchSendResponse = struct {
    /// HTTP status code.
    status: u16,
    /// Reason phrase.
    status_text: []const u8,
    /// `[name, value]` response header pairs.
    headers: []const []const []const u8,
    /// Final URL after redirects.
    url: []const u8,
    /// Body stream handle for `fetch_read_body` / `fetch_cancel_body`.
    rid: u53,
};

/// One chunk returned by `fetch_read_body`.
pub const BodyChunk = struct {
    /// Standard base64 of the chunk bytes (JSON cannot carry raw binary).
    data: []const u8,
    /// `true` once the body is exhausted; the `rid` is then released.
    done: bool,
};

/// `plugin:http|*` command namespace.
pub const HttpCommands = struct {
    /// Wire prefix shared by every command in this namespace.
    pub const rpc_prefix = "plugin:http|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = HttpState;

    /// Validates the request against the scope and returns a request `rid`.
    pub fn fetch(ctx: *rpc.Ctx, state: *HttpState, args: struct { client_config: ClientConfig }) HttpError!u53 {
        if (!acl.scopeAllowsUrl(ctx, args.client_config.url)) return error.UrlNotAllowed;
        return state.createRequest(args.client_config);
    }

    /// Sends request `rid` and returns the response head plus a body `rid`.
    pub fn fetch_send(ctx: *rpc.Ctx, state: *HttpState, args: struct { rid: u53 }) HttpError!FetchSendResponse {
        var url: []u8 = &.{};
        const resp = try state.sendChecked(args.rid, &url, ctx);
        defer state.allocator.free(url);
        const copy = copyHead(ctx.scratch, resp, url) catch {
            resp.body.close();
            return error.OutOfMemory;
        };
        var out = copy;
        out.rid = try state.storeBody(resp);
        return out;
    }

    /// Cancels a request that has not been sent yet.
    pub fn fetch_cancel(_: *rpc.Ctx, state: *HttpState, args: struct { rid: u53 }) HttpError!void {
        try state.cancelRequest(args.rid);
    }

    /// Reads the next chunk (at most `read_chunk_size` bytes) of body `rid`.
    pub fn fetch_read_body(ctx: *rpc.Ctx, state: *HttpState, args: struct { rid: u53 }) HttpError!BodyChunk {
        const buf = try ctx.scratch.alloc(u8, read_chunk_size);
        const n = try state.readBody(args.rid, buf);
        const enc = std.base64.standard.Encoder;
        const out = try ctx.scratch.alloc(u8, enc.calcSize(n));
        return .{ .data = enc.encode(out, buf[0..n]), .done = n == 0 };
    }

    /// Closes body `rid` without reading the rest.
    pub fn fetch_cancel_body(_: *rpc.Ctx, state: *HttpState, args: struct { rid: u53 }) HttpError!void {
        try state.closeBody(args.rid);
    }
};

fn copyHead(a: Allocator, resp: Response, url: []const u8) Allocator.Error!FetchSendResponse {
    const pairs = try a.alloc([]const []const u8, resp.headers.len);
    for (resp.headers, pairs) |h, *p| {
        const two = try a.alloc([]const u8, 2);
        two[0] = try a.dupe(u8, h.name);
        two[1] = try a.dupe(u8, h.value);
        p.* = two;
    }
    return .{
        .status = resp.status,
        .status_text = try a.dupe(u8, resp.status_text),
        .headers = pairs,
        .url = try a.dupe(u8, url),
        .rid = 0,
    };
}

test {
    _ = scope;
    _ = std_transport;
    _ = @import("tests.zig");
    _ = @import("std_transport_test.zig");
}
