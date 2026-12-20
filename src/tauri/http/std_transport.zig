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
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const plugin = @import("mod.zig");
const scope = @import("scope.zig");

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
    /// Rejects loopback, private, link-local, and reserved literal or DNS-resolved IPs (SSRF guard).
    block_private_hosts: bool = true,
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
        // Requests not minted by `HttpState.sendChecked` carry no proof of authorization.
        const target = req.target orelse return error.ProtocolError;
        return self.sendAuthorized(target, req);
    }

    /// Performs exactly one HTTP exchange (following no redirect) and returns the response head
    /// with an open, streaming body.
    ///
    /// `target` must be a sealed `AuthorizedHttpTarget` for exactly `req.url`; anything else fails
    /// with `ProtocolError` before any socket work. Resolves DNS hostnames up front and pins
    /// validated public IPv4 peers (trying up to `max_candidates` in order) before any socket
    /// connection is opened, blocking private/loopback/link-local targets when either
    /// `block_private_hosts` or the target demands it. Only the response status text and headers are
    /// retained in the `Body` arena; request URLs and headers are borrowed only through `receiveHead`.
    pub fn sendAuthorized(
        self: *StdHttpTransport,
        target: plugin.AuthorizedHttpTarget,
        req: *const plugin.Request,
    ) plugin.TransportError!plugin.Response {
        if (!target.verifySeal() or !std.mem.eql(u8, target.url.url, req.url)) return error.ProtocolError;
        const block_private = self.block_private_hosts or target.block_private_hosts;
        const method = std.meta.stringToEnum(std_http.Method, req.method) orelse return error.ProtocolError;
        const uri = std.Uri.parse(req.url) catch return error.ProtocolError;
        const protocol: std_http.Client.Protocol = if (std.ascii.eqlIgnoreCase(uri.scheme, "http"))
            .plain
        else if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
            .tls
        else
            return error.ProtocolError;

        const host_comp = uri.host orelse return error.ProtocolError;
        var raw_host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const raw_host = host_comp.toRaw(&raw_host_buf) catch return error.ProtocolError;
        if (raw_host.len == 0) return error.ProtocolError;
        const is_bracketed = raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']';
        const host_slice = if (is_bracketed) raw_host[1 .. raw_host.len - 1] else raw_host;
        if (host_slice.len == 0) return error.ProtocolError;
        const port: u16 = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        };

        var hdr_stack: [32]std_http.Header = undefined;
        var hdr_heap: ?[]std_http.Header = null;
        defer if (hdr_heap) |h| self.allocator.free(h);
        const headers: []std_http.Header = if (req.headers.len <= hdr_stack.len)
            hdr_stack[0..req.headers.len]
        else blk: {
            const h = try self.allocator.alloc(std_http.Header, req.headers.len);
            hdr_heap = h;
            break :blk h;
        };
        for (req.headers, headers) |h, *out| {
            scope.validateHeader(h.name, h.value) catch return error.ProtocolError;
            if (std.ascii.eqlIgnoreCase(h.name, "host") or
                std.ascii.eqlIgnoreCase(h.name, "content-length") or
                std.ascii.eqlIgnoreCase(h.name, "transfer-encoding"))
            {
                return error.ProtocolError;
            }
            out.* = .{ .name = h.name, .value = h.value };
        }

        if (block_private and scope.isPrivateHost(raw_host)) {
            return error.PrivateAddressBlocked;
        }

        var conn_opt: ?*std_http.Client.Connection = null;
        errdefer if (conn_opt) |c| {
            c.closing = true;
            self.client.connection_pool.release(c, self.io);
        };

        if (Io.net.IpAddress.parse(host_slice, port)) |addr| {
            if (block_private and scope.isPrivateIp(addr)) {
                return error.PrivateAddressBlocked;
            }
        } else |_| {
            if (is_bracketed) return error.ProtocolError;
            conn_opt = try connectPinnedHost(&self.client, host_slice, port, protocol, block_private);
        }

        const state = self.openBody() catch return error.OutOfMemory;
        errdefer state.release();

        state.request = self.client.request(method, uri, .{
            .redirect_behavior = redirect_behavior,
            .extra_headers = headers,
            .connection = conn_opt,
        }) catch |err| return mapError(err);
        conn_opt = null;
        state.request_open = true;

        sendRequestBody(&state.request, req.body) catch |err| {
            if (state.request.connection) |c| c.closing = true;
            return err;
        };
        var resp = state.request.receiveHead(&.{}) catch |err| return mapError(err);
        state.request.extra_headers = &.{};
        state.request.uri = .{ .scheme = "" };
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

/// Resolves `host_slice` once, validates every answer (see `Candidates`) and opens a connection to
/// a pinned public IPv4 peer (failing over across candidates without re-resolving DNS) with TLS
/// SNI / certificate checks on the original name. Shared with `plugin:updater`.
///
/// Rejects the whole lookup with `PrivateAddressBlocked` if ANY answer is private while
/// `block_private` is set. IPv6 peers fall back to a by-name connect with a post-connect peer check
/// (see the stdlib limitation noted inline).
pub fn connectPinnedHost(
    client: *std_http.Client,
    host_slice: []const u8,
    port: u16,
    protocol: std_http.Client.Protocol,
    block_private: bool,
) plugin.TransportError!*std_http.Client.Connection {
    const orig_host = Io.net.HostName.init(host_slice) catch return error.ProtocolError;
    var lookup_buf: [32]Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&lookup_buf);
    var lookup_future = client.io.async(Io.net.HostName.lookup, .{
        orig_host,
        client.io,
        &queue,
        .{ .port = port, .canonical_name_buffer = null },
    });
    defer {
        lookup_future.cancel(client.io) catch {};
        while (queue.getOneUncancelable(client.io)) |_| {} else |err| switch (err) {
            error.Closed => {},
        }
    }

    const resolved = consumeLookupQueue(client.io, &queue, block_private);
    lookup_future.await(client.io) catch |err| return mapError(err);
    // One private record poisons the whole answer: a rebinding-style mix must not be tried.
    if (resolved.saw_private) return error.PrivateAddressBlocked;
    if (resolved.len == 0) return error.ConnectionFailed;

    if (protocol == .tls) {
        try ensureTlsCaBundle(client);
    }

    const PinCtx = struct {
        client: *std_http.Client,
        host: Io.net.HostName,
        port: u16,
        protocol: std_http.Client.Protocol,

        fn tryIp4(c: @This(), ip4: Io.net.Ip4Address) plugin.TransportError!*std_http.Client.Connection {
            var ip4_buf: [16]u8 = undefined;
            const ip4_str = std.fmt.bufPrint(&ip4_buf, "{d}.{d}.{d}.{d}", .{
                ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3],
            }) catch unreachable;
            const ip_host = Io.net.HostName.init(ip4_str) catch return error.ProtocolError;
            // `proxied_host` keeps TLS SNI / certificate verification on the original name.
            return c.client.connectTcpOptions(.{
                .host = ip_host,
                .port = c.port,
                .protocol = c.protocol,
                .proxied_host = c.host,
                .proxied_port = c.port,
            }) catch |err| return mapError(err);
        }
    };
    const pin_ctx: PinCtx = .{ .client = client, .host = orig_host, .port = port, .protocol = protocol };
    if (try connectWithFailover(*std_http.Client.Connection, pin_ctx, resolved.slice(), PinCtx.tryIp4)) |conn| return conn;

    // No IPv4 peer is available (IPv6-only answer, or IPv6 candidates remain after IPv4 failed).
    // Zig 0.17.1 limitation: `Io.net.HostName.validate` rejects `:` so an IPv6 literal cannot go
    // through `connectTcpOptions`, and `Client.Connection.{Plain,Tls}.create` are file-private, so
    // a pre-connected IPv6 `Io.net.Stream` cannot be wrapped without patching stdlib internals.
    // Safe fallback: connect by name (a re-resolution) and verify the *actual peer* address; the
    // TCP/TLS handshake may reach that peer, but no HTTP byte is written before the check.
    const conn = client.connect(orig_host, port, protocol) catch |err| return mapError(err);
    if (block_private and scope.isPrivateIp(conn.stream_reader.stream.socket.address)) {
        conn.closing = true;
        client.connection_pool.release(conn, client.io);
        return error.PrivateAddressBlocked;
    }
    return conn;
}

fn ensureTlsCaBundle(client: *std_http.Client) plugin.TransportError!void {
    if (std_http.Client.disable_tls) return error.ConnectionFailed;
    {
        client.ca_bundle_lock.lockShared(client.io) catch |err| return mapError(err);
        defer client.ca_bundle_lock.unlockShared(client.io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = Io.Clock.real.now(client.io);
    bundle.rescan(client.allocator, client.io, now) catch |err| switch (err) {
        error.Canceled => return error.Cancelled,
        else => return error.ConnectionFailed,
    };
    client.ca_bundle_lock.lock(client.io) catch |err| return mapError(err);
    defer client.ca_bundle_lock.unlock(client.io);
    if (client.now == null) {
        client.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
    }
}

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
    /// Set by `bodyCancel` to abort any in-flight or future read.
    cancelled: std.atomic.Value(bool) = .init(false),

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
            // A partially read or cancelled body must not be drained/reused: force close so `close()` stays O(1).
            if (self.request.connection) |conn| {
                if (self.request.reader.state != .ready or self.cancelled.load(.acquire)) conn.closing = true;
            }
            self.request.deinit();
        }
        self.arena.deinit();
        a.destroy(self);
    }
};

const body_vtable: plugin.Body.VTable = .{ .read = bodyRead, .close = bodyClose, .cancel = bodyCancel };

fn bodyRead(ctx: ?*anyopaque, buf: []u8) plugin.TransportError!usize {
    const self: *OpenBody = @ptrCast(@alignCast(ctx.?));
    if (self.closed) return 0;
    if (self.cancelled.load(.acquire)) return error.Cancelled;
    if (self.deadline) |deadline| {
        if (Io.Timestamp.now(self.io, .awake).compare(.gte, deadline)) return error.Timeout;
    }
    // `readSliceShort` only fails with `ReadFailed`; the precise cause is on the request reader.
    const n = self.reader.readSliceShort(buf) catch {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        return if (self.request.reader.body_err != null) error.ProtocolError else error.ConnectionFailed;
    };
    if (n == 0 and self.cancelled.load(.acquire)) return error.Cancelled;
    return n;
}

fn bodyCancel(ctx: ?*anyopaque) void {
    const self: *OpenBody = @ptrCast(@alignCast(ctx.?));
    self.cancelled.store(true, .release);
    if (!self.request_open) return;
    const conn = self.request.connection orelse return;
    abortiveDisconnect(self.io, conn.stream_reader.stream);
}

fn abortiveDisconnect(io: Io, stream: Io.net.Stream) void {
    if (comptime builtin.os.tag == .windows) {
        const info: std.os.windows.AFD.PARTIAL_DISCONNECT_INFO = .{
            .DisconnectMode = .{ .SEND = true, .RECEIVE = true, .ABORTIVE = true },
            .Timeout = -1,
        };
        _ = io.operate(.{ .device_io_control = .{
            .file = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } },
            .code = std.os.windows.IOCTL.AFD.PARTIAL_DISCONNECT,
            .in = std.mem.asBytes(&info),
        } }) catch {
            stream.shutdown(io, .both) catch {};
        };
    } else {
        stream.shutdown(io, .both) catch {};
    }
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
        error.UnknownHostName,
        error.NoAddressReturned,
        error.NameServerFailure,
        error.ResolvConfParseFailed,
        error.DetectingNetworkConfigurationFailed,
        error.InvalidDnsARecord,
        error.InvalidDnsAAAARecord,
        error.InvalidDnsCnameRecord,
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
    try testing.expectEqual(plugin.TransportError.ConnectionFailed, mapError(error.UnknownHostName));
    try testing.expectEqual(plugin.TransportError.ProtocolError, mapError(error.HttpHeadersInvalid));
    try testing.expectEqual(plugin.TransportError.ProtocolError, mapError(error.SomeUnknownFailure));
    // `.unhandled` is the only behavior that refuses to follow *and* keeps the `3xx` head.
    try testing.expect(redirect_behavior != .not_allowed);
}

test "StdHttpTransport refuses unknown methods, unsealed targets and private hosts without leaking" {
    const testing = std.testing;
    var transport = StdHttpTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    const open: scope.HttpScope = .{ .allow = &.{"http://**"}, .block_private_hosts = false };
    const T = plugin.AuthorizedHttpTarget;
    const url = "http://127.0.0.1:1/";
    const tgt = try T.authorize(&open, null, url);
    const lower: plugin.Request = .{ .method = "get", .url = url, .headers = &.{}, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.sendAuthorized(tgt, &lower));
    // Non-http(s) schemes and missing hosts never reach the transport: authorization fails first.
    try testing.expectError(error.InvalidUrl, T.authorize(&open, null, "ftp://example.com/x"));
    try testing.expectError(error.InvalidUrl, T.authorize(&open, null, "http:///x"));
    const host_hdr = [_]plugin.Header{.{ .name = "Host", .value = "evil.example" }};
    const bad_hdr: plugin.Request = .{ .method = "GET", .url = url, .headers = &host_hdr, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.sendAuthorized(tgt, &bad_hdr));
    // Target for another URL, or no target through the vtable, is refused before any socket work.
    const other: plugin.Request = .{ .method = "GET", .url = "http://127.0.0.1:2/", .headers = &.{}, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.sendAuthorized(tgt, &other));
    const bare: plugin.Request = .{ .method = "GET", .url = url, .headers = &.{}, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.ProtocolError, transport.transport().vtable.send(transport.transport().ctx, &bare));
    // The transport's own SSRF guard (default `true`) still applies when the scope is open.
    const private_v4: plugin.Request = .{ .method = "GET", .url = url, .headers = &.{}, .body = "", .timeout_ms = 0 };
    try testing.expectError(error.PrivateAddressBlocked, transport.sendAuthorized(tgt, &private_v4));
    for ([_][]const u8{ "http://[::1]:1/", "http://localhost:1/" }) |u| {
        const t2 = try T.authorize(&open, null, u);
        const r: plugin.Request = .{ .method = "GET", .url = u, .headers = &.{}, .body = "", .timeout_ms = 0 };
        try testing.expectError(error.PrivateAddressBlocked, transport.sendAuthorized(t2, &r));
    }
}

/// Most validated resolved addresses retained per lookup (extra answers are drained and ignored).
pub const max_candidates = 16;

/// Validated, ordered resolved peers of one DNS lookup.
pub const Candidates = struct {
    /// Retained candidate addresses (valid for `[0..len]`), in resolver order.
    addrs: [max_candidates]Io.net.IpAddress = undefined,
    /// Number of retained candidates.
    len: usize = 0,
    /// Whether any resolved address was private while the guard was on (poisons the lookup).
    saw_private: bool = false,
    /// Total addresses the resolver returned, retained or not.
    addr_count: usize = 0,

    /// Records `addr`; private addresses set `saw_private` when `block_private` is on.
    pub fn add(self: *Candidates, addr: Io.net.IpAddress, block_private: bool) void {
        self.addr_count += 1;
        if (block_private and scope.isPrivateIp(addr)) {
            self.saw_private = true;
        } else if (self.len < max_candidates) {
            self.addrs[self.len] = addr;
            self.len += 1;
        }
    }

    /// The retained candidates.
    pub fn slice(self: *const Candidates) []const Io.net.IpAddress {
        return self.addrs[0..self.len];
    }
};

/// Tries each IPv4 candidate in order with `tryIp4(ctx, ip4)` without re-resolving DNS.
///
/// Only `ConnectionFailed` / `Timeout` fall through to the next candidate. Returns `null` when no
/// IPv4 peer connected but IPv6 candidates exist (the caller must fall back to a by-name connect);
/// otherwise the last failure, or `ConnectionFailed` for an empty list.
pub fn connectWithFailover(
    comptime T: type,
    ctx: anytype,
    candidates: []const Io.net.IpAddress,
    comptime tryIp4: anytype,
) plugin.TransportError!?T {
    var last: plugin.TransportError = error.ConnectionFailed;
    var saw_ip6 = false;
    for (candidates) |cand| switch (cand) {
        .ip4 => |ip4| {
            if (tryIp4(ctx, ip4)) |conn| return conn else |err| switch (err) {
                error.ConnectionFailed, error.Timeout => last = err,
                else => return err,
            }
        },
        .ip6 => saw_ip6 = true,
    };
    if (saw_ip6) return null;
    return last;
}

fn consumeLookupQueue(
    io: Io,
    queue: *Io.Queue(Io.net.HostName.LookupResult),
    block_private_hosts: bool,
) Candidates {
    var summary: Candidates = .{};
    while (queue.getOneUncancelable(io)) |item| {
        switch (item) {
            .address => |addr| summary.add(addr, block_private_hosts),
            .canonical_name => {},
        }
    } else |err| switch (err) {
        error.Closed => {},
    }
    return summary;
}

test "M6-37: consumeLookupQueue drains >32 async DNS results without deadlock" {
    const testing = std.testing;
    const Producer = struct {
        fn pushMany(io: Io, queue: *Io.Queue(Io.net.HostName.LookupResult), count: u8, private_idx: ?u8) void {
            defer queue.close(io);
            var i: u8 = 1;
            while (i <= count) : (i += 1) {
                const is_priv = if (private_idx) |idx| i == idx else false;
                const b0: u8 = if (is_priv) 127 else 93;
                const b1: u8 = if (is_priv) 0 else 184;
                const b2: u8 = if (is_priv) 0 else 216;
                const octet: u8 = if (is_priv) 1 else i;
                queue.putOneUncancelable(io, .{ .address = .{ .ip4 = .{ .bytes = .{ b0, b1, b2, octet }, .port = 443 } } }) catch return;
            }
        }
    };

    // 40 public results pushed asynchronously into a 32-slot queue must not deadlock.
    {
        var buf: [32]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
        var fut = testing.io.async(Producer.pushMany, .{ testing.io, &queue, 40, null });
        defer _ = fut.cancel(testing.io);
        const summary = consumeLookupQueue(testing.io, &queue, true);
        fut.await(testing.io);
        try testing.expect(!summary.saw_private);
        try testing.expectEqual(@as(usize, 40), summary.addr_count);
        try testing.expectEqual(@as(usize, max_candidates), summary.len);
        try testing.expectEqual([4]u8{ 93, 184, 216, 1 }, summary.addrs[0].ip4.bytes);
    }

    // Private record at index 1 or index 36 triggers saw_private while draining all 40 items without deadlock.
    for ([_]u8{ 1, 36 }) |priv_idx| {
        var buf: [32]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
        var fut = testing.io.async(Producer.pushMany, .{ testing.io, &queue, 40, priv_idx });
        defer _ = fut.cancel(testing.io);
        const summary = consumeLookupQueue(testing.io, &queue, true);
        fut.await(testing.io);
        try testing.expect(summary.saw_private);
        try testing.expectEqual(@as(usize, 40), summary.addr_count);
    }
}
