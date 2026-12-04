//! Real, PureZig (`link_libc = false`) HTTP(S) transport for `plugin:http`.
//!
//! Backed by Zig 0.17.1 `std.http.Client`, which speaks HTTP/1.1 over `std.Io.net` and adds a
//! PureZig (certificate-verified) TLS stack for `https://`, so neither OpenSSL nor libc is linked.
//!
//! **This transport never follows a redirect.** `HttpState.send()` is the only place allowed to
//! follow a hop, because every hop has to pass `HttpScope.checkRedirect()` (allow/deny globs and
//! the SSRF guard) first. Requests are therefore opened with `.redirect_behavior = .unhandled`:
//! the only `std.http.Client` setting that both refuses to follow *and* returns the `3xx` head.
//! (`.not_allowed` instead raises `error.TooManyHttpRedirects` *after discarding* the `Location`
//! header, which would make scope-checked following impossible.)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const plugin = @import("mod.zig");

const std_http = std.http;

/// `RedirectBehavior` forced on every request: hand `3xx` responses back to `HttpState`.
pub const redirect_behavior: std_http.Client.Request.RedirectBehavior = .unhandled;

/// Size of the per-response transfer buffer used to stream body bytes out of the socket.
pub const body_buffer_size = 8192;

/// Size of the scratch buffer `std.http.Client` frames request bodies through.
pub const request_buffer_size = 1024;

/// Live transport owning one `std.http.Client` (connection pool + TLS session cache).
///
/// A single instance serves every request of an `HttpState`. `Client.request` is thread-safe, but
/// the exchange it returns is not, so one `Body` must stay on the thread that opened it.
pub const StdHttpTransport = struct {
    /// Thread-safe allocator handed to `std.http.Client` for connections, TLS and head buffers.
    allocator: Allocator,
    /// Reactor every socket, lock and TLS source goes through.
    io: Io,
    /// The bundled client; released by `deinit`.
    client: std_http.Client,

    /// Creates a transport with a fresh, empty connection pool and certificate bundle.
    pub fn init(allocator: Allocator, io: Io) StdHttpTransport {
        return .{ .allocator = allocator, .io = io, .client = .{ .allocator = allocator, .io = io } };
    }

    /// Releases the client, its pooled sockets and its TLS / certificate memory.
    ///
    /// Every `Body` obtained from this transport must be closed first.
    pub fn deinit(self: *StdHttpTransport) void {
        self.client.deinit();
        self.* = undefined;
    }

    /// Type-erases the transport for `HttpState.transport`.
    pub fn transport(self: *StdHttpTransport) plugin.Transport {
        return .{ .ctx = self, .vtable = &.{ .send = sendThunk } };
    }

    fn sendThunk(ctx: ?*anyopaque, req: *const plugin.Request) plugin.TransportError!plugin.Response {
        const self: *StdHttpTransport = @ptrCast(@alignCast(ctx.?));
        return self.send(req);
    }

    /// Performs exactly one HTTP exchange (following no redirect) and returns the response head
    /// with an open, streaming body.
    ///
    /// The status text and the response headers are copied into an arena owned by the returned
    /// `Body`, so they stay valid until `Body.close()`; the socket, the `std.http.Client.Request`,
    /// the transfer buffer and the arena are all released by `close()`, even on an early close.
    ///
    /// `req.timeout_ms` (when non-zero) becomes a streaming deadline checked before every body
    /// read: `std.http` has no interruptible connect/read, so a blocking read can only report the
    /// OS-level `error.Timeout`, which is mapped to `TransportError.Timeout` as well.
    pub fn send(self: *StdHttpTransport, req: *const plugin.Request) plugin.TransportError!plugin.Response {
        const method = std.meta.stringToEnum(std_http.Method, req.method) orelse return error.ProtocolError;
        const state = self.openBody() catch return error.OutOfMemory;
        errdefer state.release();
        const a = state.arena.allocator();

        // Copy everything the request only borrows: `HttpState.send` frees `req.url`, its headers
        // and its body as soon as this call returns, while the `Body` stays open afterwards.
        const url = try a.dupe(u8, req.url);
        const uri = std.Uri.parse(url) catch return error.ProtocolError;
        if (uri.host == null) return error.ProtocolError;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https"))
            return error.ProtocolError;
        const headers = try a.alloc(std_http.Header, req.headers.len);
        for (req.headers, headers) |h, *out| {
            if (std.ascii.eqlIgnoreCase(h.name, "host") or
                std.ascii.eqlIgnoreCase(h.name, "content-length") or
                std.ascii.eqlIgnoreCase(h.name, "transfer-encoding"))
            {
                return error.ProtocolError;
            }
            out.* = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        }

        state.request = self.client.request(method, uri, .{
            .redirect_behavior = redirect_behavior,
            .extra_headers = headers,
        }) catch |err| return mapError(err);
        state.request_open = true;

        try sendRequestBody(&state.request, req.body);
        var resp = state.request.receiveHead(&.{}) catch |err| return mapError(err);
        return state.adoptHead(&resp, req.timeout_ms);
    }

    /// Allocates the response state with its arena up front, so every later failure can simply
    /// call `OpenBody.release`.
    fn openBody(self: *StdHttpTransport) Allocator.Error!*OpenBody {
        const state = try self.allocator.create(OpenBody);
        state.* = .{ .allocator = self.allocator, .io = self.io, .arena = .init(self.allocator) };
        return state;
    }
};

/// Sends the request body (or a bare head) and flushes it to the socket.
fn sendRequestBody(request: *std_http.Client.Request, body: []const u8) plugin.TransportError!void {
    if (body.len == 0) {
        request.sendBodiless() catch |err| return mapError(err);
        return;
    }
    // `sendBodyComplete` wants a mutable buffer because it reuses it as the writer's payload.
    request.transfer_encoding = .{ .content_length = body.len };
    var buf: [request_buffer_size]u8 = undefined;
    var writer = request.sendBody(&buf) catch |err| return mapError(err);
    writer.writer.writeAll(body) catch |err| return mapError(err);
    writer.end() catch |err| return mapError(err);
}

/// One open response: the socket request, its arena and the streaming reader.
const OpenBody = struct {
    allocator: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    /// Owns the connection until `release`.
    request: std_http.Client.Request = undefined,
    /// Body reader returned by `std.http.Response.reader`.
    reader: *Io.Reader = undefined,
    /// Transfer buffer backing `reader`.
    transfer: [body_buffer_size]u8 = undefined,
    /// Streaming deadline derived from `Request.timeout_ms`, if any.
    deadline: ?Io.Timestamp = null,
    /// Whether `request` holds a connection that must be handed back.
    request_open: bool = false,
    /// Guards against a double `Body.close()`.
    closed: bool = false,

    /// Copies the head into the arena and turns the response into a streaming `Body`.
    fn adoptHead(self: *OpenBody, resp: *std_http.Client.Response, timeout_ms: u32) plugin.TransportError!plugin.Response {
        const a = self.arena.allocator();
        const status: u16 = @intCast(@backingInt(resp.head.status));
        // Head strings are invalidated by `reader()`, so copy them first.
        const status_text = try a.dupe(u8, resp.head.reason);
        var count: usize = 0;
        var counter = resp.head.iterateHeaders();
        while (counter.next()) |_| count += 1;
        const headers = try a.alloc(plugin.Header, count);
        var it = resp.head.iterateHeaders();
        var i: usize = 0;
        while (it.next()) |h| : (i += 1) {
            headers[i] = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        }
        if (timeout_ms != 0) self.deadline = Io.Timestamp.now(self.io, .awake).addDuration(Io.Duration.fromMilliseconds(timeout_ms));
        self.reader = resp.reader(&self.transfer);
        return .{ .status = status, .status_text = status_text, .headers = headers, .body = .{ .ctx = self, .vtable = &body_vtable } };
    }

    /// Releases the request, the arena and this state exactly once.
    fn release(self: *OpenBody) void {
        const a = self.allocator;
        if (self.request_open) {
            self.request_open = false;
            // A partially read body must not be drained here: `std.http` would block until the
            // whole response arrived. Forcing a close keeps early `Body.close()` O(1).
            if (self.request.connection) |conn| {
                if (self.request.reader.state != .ready) conn.closing = true;
            }
            self.request.deinit();
        }
        self.arena.deinit();
        a.destroy(self);
    }
};

const body_vtable: plugin.Body.VTable = .{ .read = bodyRead, .close = bodyClose };

fn bodyRead(ctx: ?*anyopaque, buf: []u8) plugin.TransportError!usize {
    const self: *OpenBody = @ptrCast(@alignCast(ctx.?));
    if (self.closed) return 0;
    if (self.deadline) |deadline| {
        if (Io.Timestamp.now(self.io, .awake).compare(.gte, deadline)) return error.Timeout;
    }
    // `readSliceShort` only fails with `ReadFailed`; the precise cause is on the request reader.
    const n = self.reader.readSliceShort(buf) catch
        return if (self.request.reader.body_err != null) error.ProtocolError else error.ConnectionFailed;
    return n;
}

fn bodyClose(ctx: ?*anyopaque) void {
    const self: *OpenBody = @ptrCast(@alignCast(ctx.?));
    if (self.closed) return;
    self.closed = true;
    self.release();
}

/// Maps any `std.http.Client` / `std.Io.net` failure into the plugin's `TransportError`.
pub fn mapError(err: anyerror) plugin.TransportError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => error.Timeout,
        error.Canceled => error.Cancelled,
        error.ReadFailed,
        error.WriteFailed,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionPending,
        error.ConnectionAborted,
        error.HostUnreachable,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.AddressUnavailable,
        error.AddressFamilyUnsupported,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.WouldBlock,
        error.BlockedByFirewall,
        error.AccessDenied,
        error.TlsInitializationFailed,
        error.CertificateBundleLoadFailure,
        error.InvalidHostName,
        error.UriMissingHost,
        error.UnsupportedUriScheme,
        => error.ConnectionFailed,
        else => error.ProtocolError,
    };
}

test "StdHttpTransport maps every error class and documents the redirect invariant" {
    const testing = std.testing;
    try testing.expectEqual(plugin.TransportError.OutOfMemory, mapError(error.OutOfMemory));
    try testing.expectEqual(plugin.TransportError.Timeout, mapError(error.Timeout));
    try testing.expectEqual(plugin.TransportError.Cancelled, mapError(error.Canceled));
    try testing.expectEqual(plugin.TransportError.ConnectionFailed, mapError(error.ConnectionRefused));
    try testing.expectEqual(plugin.TransportError.ConnectionFailed, mapError(error.ConnectionResetByPeer));
    try testing.expectEqual(plugin.TransportError.ConnectionFailed, mapError(error.TlsInitializationFailed));
    try testing.expectEqual(plugin.TransportError.ProtocolError, mapError(error.HttpHeadersInvalid));
    try testing.expectEqual(plugin.TransportError.ProtocolError, mapError(error.SomeUnknownFailure));
    // `.unhandled` is the only behavior that refuses to follow *and* keeps the `3xx` head.
    try testing.expect(redirect_behavior != .not_allowed);
}

test "StdHttpTransport refuses unknown methods, schemes and hosts without leaking" {
    const testing = std.testing;
    var transport = StdHttpTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    const lower: plugin.Request = .{ .method = "get", .url = "http://127.0.0.1:1/", .headers = &.{}, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.send(&lower));
    const ftp: plugin.Request = .{ .method = "GET", .url = "ftp://example.com/x", .headers = &.{}, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.send(&ftp));
    const no_host: plugin.Request = .{ .method = "GET", .url = "http:///x", .headers = &.{}, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.send(&no_host));
    const host_hdr = [_]plugin.Header{.{ .name = "Host", .value = "evil.example" }};
    const bad_hdr: plugin.Request = .{ .method = "GET", .url = "http://127.0.0.1:1/", .headers = &host_hdr, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.send(&bad_hdr));
}
