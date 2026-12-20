//! Real, PureZig (`link_libc = false`) download transport for `plugin:updater`.
//!
//! Fetches manifests and artefacts through Zig 0.17.1 `std.http.Client` (`std.Io.net` sockets plus
//! a PureZig TLS stack), so the updater works on real endpoints without pulling in libcurl or
//! libc. Two invariants keep a hostile endpoint harmless:
//! - the body is streamed chunk by chunk and `error.TooLarge` is raised *before* a single byte
//!   beyond `max_bytes` is allocated, and
//! - only a `2xx` answer is handed back; anything else is `error.HttpStatus`.
//!
//! Authenticity is still decided by `updater.verify` (SHA-256 + Ed25519) *after* the download, so
//! following redirects here cannot weaken the trust boundary of the artefact itself.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const updater = @import("mod.zig");
const http = @import("../http/mod.zig");
const scope = http.scope;

const std_http = std.http;

/// Size of the transfer buffer used to read the response body off the socket.
pub const chunk_size = 16 * 1024;

/// Default number of redirects `std.http.Client` may follow on its own for a manifest URL.
pub const default_max_redirects: u16 = 5;

/// Live `updater.Transport`: downloads manifests and artefacts over real sockets.
///
/// Redirects are followed by this transport itself (never by `std.http.Client`), at most
/// `max_redirects` hops; release hosting (GitHub `releases/latest`, S3) depends on it. Every hop is
/// re-validated (`ValidatedUrl`, SSRF guard on literals *and* resolved addresses) so a public
/// endpoint cannot bounce the updater onto an internal service.
pub const StdUpdaterTransport = struct {
    /// Thread-safe allocator handed to `std.http.Client` for connections, TLS and head buffers.
    allocator: Allocator,
    /// Reactor every socket, lock and TLS source goes through.
    io: Io,
    /// The bundled client; released by `deinit`.
    client: std_http.Client,
    /// Redirects followed (`0` refuses every redirect, `5` matches `reqwest`).
    max_redirects: u16 = default_max_redirects,
    /// Rejects loopback, private, link-local and reserved literal or DNS-resolved peers on every hop.
    block_private_hosts: bool = true,
    /// Hard deadline for one whole `get` / `getStream` (connect, TLS, headers, redirects, body). The
    /// exchange runs as a concurrent task raced against a timer; on expiry the task is cancelled
    /// (interrupting a blocked connect / read), its socket is closed and `error.Timeout` is returned.
    /// `0` disables it. If the `Io` cannot spawn a concurrent task to enforce a non-zero
    /// `timeout_ms`, the call fails closed with `error.Timeout` instead of running unbounded.
    timeout_ms: u32 = 30_000,

    /// Creates a transport with a fresh connection pool and certificate bundle.
    pub fn init(allocator: Allocator, io: Io) StdUpdaterTransport {
        return .{ .allocator = allocator, .io = io, .client = .{ .allocator = allocator, .io = io } };
    }

    /// Releases the client, its pooled sockets and its TLS / certificate memory.
    pub fn deinit(self: *StdUpdaterTransport) void {
        self.client.deinit();
        self.* = undefined;
    }

    /// Type-erases the transport for `updater.Options.transport`.
    pub fn transport(self: *StdUpdaterTransport) updater.Transport {
        return .{ .ctx = self, .vtable = &.{ .get = getThunk, .get_stream = getStreamThunk } };
    }

    fn getThunk(ctx: ?*anyopaque, allocator: Allocator, url: []const u8, max_bytes: usize) updater.TransportError![]u8 {
        const self: *StdUpdaterTransport = @ptrCast(@alignCast(ctx.?));
        return self.get(allocator, url, max_bytes);
    }

    fn getStreamThunk(ctx: ?*anyopaque, url: []const u8, max_bytes: usize, sink: updater.ChunkSink) updater.UpdaterError!void {
        const self: *StdUpdaterTransport = @ptrCast(@alignCast(ctx.?));
        return self.getStream(url, max_bytes, sink);
    }

    /// Downloads `url` into a freshly allocated slice owned by `allocator`.
    ///
    /// Fails with `error.TooLarge` (checked against both `Content-Length` and the streamed byte
    /// count) before allocating past `max_bytes`, with `error.HttpStatus` for any non-`2xx`
    /// answer, with `error.ConnectionFailed` for a blocked private target, and with
    /// `error.Network` / `error.Timeout` for transport failures. Nothing is left open on any path.
    pub fn get(self: *StdUpdaterTransport, allocator: Allocator, url: []const u8, max_bytes: usize) updater.TransportError![]u8 {
        return self.raced(allocator, getExchange, .{ self, allocator, url, max_bytes });
    }

    fn getExchange(self: *StdUpdaterTransport, allocator: Allocator, url: []const u8, max_bytes: usize) updater.TransportError![]u8 {
        var ex: Exchange = .{};
        defer ex.deinit();
        try self.begin(&ex, url, max_bytes);
        var transfer: [chunk_size]u8 = undefined;
        const reader = ex.response.reader(&transfer);
        var out = try Buffer.init(allocator, max_bytes);
        errdefer out.deinit();
        var chunk: [chunk_size]u8 = undefined;
        while (true) {
            try ex.checkDeadline(self.io);
            const n = reader.readSliceShort(&chunk) catch |err| return mapReadError(err, &ex.response);
            if (n == 0) break;
            try out.append(chunk[0..n]);
        }
        ex.ok = true;
        return out.finish();
    }

    /// Streams `url` directly into `sink` using stack buffers with zero full-payload RAM allocation.
    ///
    /// Enforces both `Content-Length <= max_bytes` and streamed `total <= max_bytes` before forwarding
    /// bytes to `sink`, rejects non-`2xx` statuses with `error.HttpStatus`, and leaves no socket open.
    pub fn getStream(
        self: *StdUpdaterTransport,
        url: []const u8,
        max_bytes: usize,
        sink: updater.ChunkSink,
    ) updater.UpdaterError!void {
        return self.raced(null, streamExchange, .{ self, url, max_bytes, sink });
    }

    fn streamExchange(
        self: *StdUpdaterTransport,
        url: []const u8,
        max_bytes: usize,
        sink: updater.ChunkSink,
    ) updater.UpdaterError!void {
        var ex: Exchange = .{};
        defer ex.deinit();
        try self.begin(&ex, url, max_bytes);
        var transfer: [chunk_size]u8 = undefined;
        const reader = ex.response.reader(&transfer);
        var chunk: [chunk_size]u8 = undefined;
        var total: usize = 0;
        while (true) {
            try ex.checkDeadline(self.io);
            const n = reader.readSliceShort(&chunk) catch |err| return mapReadError(err, &ex.response);
            if (n == 0) break;
            if (n > max_bytes - total) return error.TooLarge;
            total += n;
            try sink.write(sink.ctx, chunk[0..n]);
        }
        ex.ok = true;
    }

    /// Runs `function(args)` concurrently and races it against `timeout_ms`. On expiry (or if the
    /// `Io` cannot spawn both tasks to enforce a requested deadline), any started task is cancelled
    /// and joined (its `Exchange` closes the socket on the error path, so no descriptor, pooled
    /// connection or buffer outlives this call) and `error.Timeout` is returned; a result that
    /// completes during the race is freed via `allocator` (when non-null) and discarded.
    fn raced(self: *StdUpdaterTransport, allocator: ?Allocator, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        if (self.timeout_ms == 0) return @call(.auto, function, args);
        const R = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        const Event = union(enum) { exchange: R, timer: void };
        var buf: [2]Event = undefined;
        var sel = Io.Select(Event).init(self.io, &buf);
        // Fail closed when the runtime cannot enforce the requested hard deadline.
        sel.concurrent(.exchange, function, args) catch return error.Timeout;
        sel.concurrent(.timer, sleepFor, .{ self.io, self.timeout_ms }) catch {
            discardAll(&sel, allocator);
            return error.Timeout;
        };
        const first = sel.await() catch {
            discardAll(&sel, allocator);
            return error.Network;
        };
        switch (first) {
            .exchange => |result| {
                sel.cancelDiscard();
                return result;
            },
            .timer => {
                discardAll(&sel, allocator);
                return error.Timeout;
            },
        }
    }

    fn discardAll(sel: anytype, allocator: ?Allocator) void {
        while (sel.cancel()) |ev| {
            switch (ev) {
                .exchange => |r| if (r) |v| {
                    if (comptime @TypeOf(v) == []u8) allocator.?.free(v);
                } else |_| {},
                .timer => {},
            }
        }
    }

    /// Opens `url`, follows redirects manually (each hop re-validated and re-pinned) and leaves
    /// `ex.response` at a `2xx` head whose `Content-Length` (if any) fits `max_bytes`.
    fn begin(self: *StdUpdaterTransport, ex: *Exchange, url: []const u8, max_bytes: usize) updater.TransportError!void {
        if (self.timeout_ms != 0) {
            ex.deadline = Io.Timestamp.now(self.io, .awake).addDuration(Io.Duration.fromMilliseconds(self.timeout_ms));
        }
        if (url.len > ex.url_buf[0].len) return error.Network;
        @memcpy(ex.url_buf[0][0..url.len], url);
        var len = url.len;
        var idx: usize = 0;
        var hops: u16 = 0;
        while (true) {
            try ex.checkDeadline(self.io);
            const cur = ex.url_buf[idx][0..len];
            try self.open(ex, cur);
            const status: u16 = @intCast(@backingInt(ex.response.head.status));
            const location = ex.response.head.location;
            if (!isRedirect(status) or location == null) {
                if (!isSuccess(status)) return error.HttpStatus;
                if (ex.response.head.content_length) |declared| {
                    if (declared > max_bytes) return error.TooLarge;
                }
                return;
            }
            if (hops >= self.max_redirects) return error.Network;
            hops += 1;
            var scratch: [scope.max_url_len]u8 = undefined;
            const next = try self.nextHop(&scratch, cur, location.?);
            const other = 1 - idx;
            @memcpy(ex.url_buf[other][0..next.len], next);
            len = next.len;
            idx = other;
            ex.closeRequest();
        }
    }

    /// Resolves `location` against `cur` and applies the SSRF / scheme guard to the next hop.
    pub fn nextHop(self: *const StdUpdaterTransport, buf: []u8, cur: []const u8, location: []const u8) updater.TransportError![]const u8 {
        const next = scope.resolveLocation(buf, cur, location) catch return error.Network;
        _ = http.ValidatedUrl.parse(next, .{ .block_private_hosts = self.block_private_hosts }) catch |err| return switch (err) {
            error.PrivateAddressBlocked => error.ConnectionFailed,
            else => error.Network,
        };
        return next;
    }

    /// Validates `url`, pins its peer and sends one bodiless `GET`, storing the head in `ex`.
    fn open(self: *StdUpdaterTransport, ex: *Exchange, url: []const u8) updater.TransportError!void {
        const validated = http.ValidatedUrl.parse(url, .{ .block_private_hosts = self.block_private_hosts }) catch |err| return switch (err) {
            error.PrivateAddressBlocked => error.ConnectionFailed,
            else => error.Network,
        };
        const uri = std.Uri.parse(url) catch return error.Network;
        const protocol: std_http.Client.Protocol = if (validated.tls) .tls else .plain;
        const bracketed = validated.host[0] == '[';
        const host_slice = if (bracketed) validated.host[1 .. validated.host.len - 1] else validated.host;

        var conn_opt: ?*std_http.Client.Connection = null;
        errdefer if (conn_opt) |c| {
            c.closing = true;
            self.client.connection_pool.release(c, self.io);
        };
        if (Io.net.IpAddress.parse(host_slice, validated.port)) |addr| {
            if (self.block_private_hosts and http.scope.isPrivateIp(addr)) return error.ConnectionFailed;
        } else |_| {
            if (bracketed) return error.Network;
            conn_opt = http.std_transport.connectPinnedHost(
                &self.client,
                host_slice,
                validated.port,
                protocol,
                self.block_private_hosts,
            ) catch |err| return mapHttpError(err);
        }

        ex.request = self.client.request(.GET, uri, .{
            // `.unhandled` hands the 3xx head (with `Location`) back; `.not_allowed` would discard it.
            .redirect_behavior = .unhandled,
            .connection = conn_opt,
            // Identity only: no gzip/deflate bomb, and `Content-Length` stays the real payload size.
            .headers = .{ .accept_encoding = .omit },
        }) catch |err| return mapError(err);
        conn_opt = null;
        ex.open = true;
        ex.request.accept_encoding = @splat(false);
        ex.request.accept_encoding[@backingInt(std_http.ContentEncoding.identity)] = true;
        ex.request.sendBodiless() catch |err| return mapError(err);
        ex.response = ex.request.receiveHead(&.{}) catch |err| return mapError(err);
        // The URL buffer may be rewritten on the next hop; nothing reads `uri` after the head.
        ex.request.uri = .{ .scheme = "" };
    }
};

/// One in-flight request/response pair, constructed in place (the response points at the request).
const Exchange = struct {
    request: std_http.Client.Request = undefined,
    response: std_http.Client.Response = undefined,
    open: bool = false,
    /// Set once the body was fully consumed; otherwise the socket is closed, never drained.
    ok: bool = false,
    deadline: ?Io.Timestamp = null,
    /// Current and next hop URL (a hop's `Location` is copied here before the head is released).
    url_buf: [2][scope.max_url_len]u8 = undefined,

    fn closeRequest(self: *Exchange) void {
        if (!self.open) return;
        self.open = false;
        // The redirect body is never read: close the socket so `deinit` cannot block draining it.
        if (self.request.connection) |conn| conn.closing = true;
        self.request.deinit();
    }

    fn deinit(self: *Exchange) void {
        if (!self.ok) {
            if (self.open) {
                // A partially consumed body must never be drained after an error: that could block
                // until the peer finished a multi-hundred-megabyte upload.
                if (self.request.connection) |conn| conn.closing = true;
            }
        }
        if (self.open) self.request.deinit();
        self.open = false;
    }

    fn checkDeadline(self: *const Exchange, io: Io) updater.TransportError!void {
        const d = self.deadline orelse return;
        if (Io.Timestamp.now(io, .awake).compare(.gte, d)) return error.Timeout;
    }
};

fn sleepFor(io: Io, ms: u32) void {
    io.sleep(Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn isRedirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

/// Maps a `plugin:http` transport failure raised while pinning a host.
fn mapHttpError(err: http.TransportError) updater.TransportError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => error.Timeout,
        error.PrivateAddressBlocked => error.ConnectionFailed,
        else => error.Network,
    };
}

/// Whether `status` is a `2xx` success.
fn isSuccess(status: u16) bool {
    return status >= 200 and status <= 299;
}

/// Maps a `std.http.Client` / `std.Io.net` failure into the updater's `TransportError`.
fn mapError(err: anyerror) updater.TransportError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => error.Timeout,
        else => error.Network,
    };
}

/// Maps a body read failure, preferring the detailed `http.Reader` cause.
fn mapReadError(err: std.Io.Reader.ShortError, response: *std_http.Client.Response) updater.TransportError {
    _ = response;
    return switch (err) {
        error.ReadFailed => error.Network,
    };
}

/// Growable `max_bytes`-bounded byte buffer: capacity never exceeds the limit.
const Buffer = struct {
    allocator: Allocator,
    data: []u8,
    len: usize = 0,
    max: usize,

    /// Allocates room for the first `chunk_size` bytes (never more than `max`).
    fn init(allocator: Allocator, max: usize) Allocator.Error!Buffer {
        const capacity = @min(max, chunk_size);
        return .{ .allocator = allocator, .data = try allocator.alloc(u8, capacity), .max = max };
    }

    /// Appends `bytes`, failing with `TooLarge` before growing past `max`.
    fn append(self: *Buffer, bytes: []const u8) error{ TooLarge, OutOfMemory }!void {
        if (bytes.len > self.max - self.len) return error.TooLarge;
        const needed = self.len + bytes.len;
        if (needed > self.data.len) {
            self.data = try self.allocator.realloc(self.data, @min(self.max, @max(self.data.len * 2, needed)));
        }
        @memcpy(self.data[self.len..][0..bytes.len], bytes);
        self.len = needed;
    }

    /// Shrinks the buffer to the bytes actually received and hands it to the caller.
    fn finish(self: *Buffer) Allocator.Error![]u8 {
        const out = try self.allocator.realloc(self.data, self.len);
        self.data = &.{};
        return out;
    }

    /// Releases the buffer after a failure.
    fn deinit(self: *Buffer) void {
        self.allocator.free(self.data);
        self.data = &.{};
    }
};

test "Buffer enforces max_bytes before growing and hands back an exact slice" {
    const testing = std.testing;
    var buf = try Buffer.init(testing.allocator, 8);
    defer buf.deinit();
    try buf.append("1234");
    try buf.append("5678");
    try testing.expectError(error.TooLarge, buf.append("9"));
    try testing.expect(buf.data.len <= buf.max);
    const out = try buf.finish();
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("12345678", out);

    var empty = try Buffer.init(testing.allocator, 0);
    defer empty.deinit();
    try testing.expectError(error.TooLarge, empty.append("x"));
    const none = try empty.finish();
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "StdUpdaterTransport rejects bad URLs, non-2xx statuses and redirect policy mapping" {
    const testing = std.testing;
    var transport = StdUpdaterTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    try testing.expectError(error.Network, transport.get(testing.allocator, "ftp://example.com/x", 1024));
    try testing.expectError(error.Network, transport.get(testing.allocator, "file:///etc/passwd", 1024));

    const DummySink = struct {
        called: bool = false,
        fn write(ctx: ?*anyopaque, _: []const u8) updater.UpdaterError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.called = true;
        }
    };
    var sink_state: DummySink = .{};
    const sink: updater.ChunkSink = .{ .ctx = &sink_state, .write = DummySink.write };
    try testing.expect(transport.transport().vtable.get_stream != null);
    try testing.expectEqual(@as(usize, 16 * 1024), chunk_size);
    try testing.expectError(error.Network, transport.getStream("ftp://example.com/x", 1024, sink));
    try testing.expectError(error.Network, transport.getStream("file:///etc/passwd", 1024, sink));
    try testing.expect(!sink_state.called);

    try testing.expect(!isSuccess(199));
    try testing.expect(isSuccess(200) and isSuccess(204) and isSuccess(299));
    try testing.expect(!isSuccess(300) and !isSuccess(404) and !isSuccess(500));
    try testing.expectEqual(updater.TransportError.OutOfMemory, mapError(error.OutOfMemory));
    try testing.expectEqual(updater.TransportError.Timeout, mapError(error.Timeout));
    try testing.expectEqual(updater.TransportError.Network, mapError(error.ConnectionRefused));
    try testing.expect(isRedirect(301) and isRedirect(303) and isRedirect(308));
    try testing.expect(!isRedirect(200) and !isRedirect(304) and !isRedirect(300));
    try testing.expectEqual(updater.TransportError.ConnectionFailed, mapHttpError(error.PrivateAddressBlocked));
    try testing.expectEqual(updater.TransportError.Network, mapHttpError(error.ProtocolError));
    try testing.expect(transport.block_private_hosts and transport.timeout_ms == 30_000);
}
