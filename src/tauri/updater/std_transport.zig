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

const std_http = std.http;

/// Size of the transfer buffer used to read the response body off the socket.
pub const chunk_size = 16 * 1024;

/// Default number of redirects `std.http.Client` may follow on its own for a manifest URL.
pub const default_max_redirects: u16 = 5;

/// Live `updater.Transport`: downloads manifests and artefacts over real sockets.
///
/// The manifest URL is application configuration (not attacker controlled), so — unlike
/// `plugin:http` — a bounded number of redirects is followed by the client itself; release
/// hosting (GitHub `releases/latest`, S3) depends on it.
pub const StdUpdaterTransport = struct {
    /// Thread-safe allocator handed to `std.http.Client` for connections, TLS and head buffers.
    allocator: Allocator,
    /// Reactor every socket, lock and TLS source goes through.
    io: Io,
    /// The bundled client; released by `deinit`.
    client: std_http.Client,
    /// Redirects the client may follow on its own (`0` disables following, `5` matches `reqwest`).
    max_redirects: u16 = default_max_redirects,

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
    /// answer, and with `error.Network` / `error.Timeout` for transport failures. Nothing is left
    /// open on any path.
    pub fn get(self: *StdUpdaterTransport, allocator: Allocator, url: []const u8, max_bytes: usize) updater.TransportError![]u8 {
        const uri = parseUrl(url) orelse return error.Network;
        var redirect_buf: [8192]u8 = undefined;
        var request = self.client.request(.GET, uri, .{
            .redirect_behavior = redirectBehavior(self.max_redirects),
        }) catch |err| return mapError(err);
        defer request.deinit();
        // A partially consumed body must never be drained after an error: that could block until
        // the peer finished a multi-hundred-megabyte upload. Close the socket instead.
        errdefer if (request.connection) |conn| {
            conn.closing = true;
        };
        request.sendBodiless() catch |err| return mapError(err);
        var response = request.receiveHead(&redirect_buf) catch |err| return mapError(err);
        if (!isSuccess(@intCast(@backingInt(response.head.status)))) return error.HttpStatus;
        if (response.head.content_length) |declared| {
            if (declared > max_bytes) return error.TooLarge;
        }
        var transfer: [chunk_size]u8 = undefined;
        const reader = response.reader(&transfer);
        var out = try Buffer.init(allocator, max_bytes);
        errdefer out.deinit();
        var chunk: [chunk_size]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&chunk) catch |err| return mapReadError(err, &response);
            if (n == 0) break;
            try out.append(chunk[0..n]);
        }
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
        const uri = parseUrl(url) orelse return error.Network;
        var redirect_buf: [8192]u8 = undefined;
        var request = self.client.request(.GET, uri, .{
            .redirect_behavior = redirectBehavior(self.max_redirects),
        }) catch |err| return mapError(err);
        defer request.deinit();
        errdefer if (request.connection) |conn| {
            conn.closing = true;
        };
        request.sendBodiless() catch |err| return mapError(err);
        var response = request.receiveHead(&redirect_buf) catch |err| return mapError(err);
        if (!isSuccess(@intCast(@backingInt(response.head.status)))) return error.HttpStatus;
        if (response.head.content_length) |declared| {
            if (declared > max_bytes) return error.TooLarge;
        }
        var transfer: [chunk_size]u8 = undefined;
        const reader = response.reader(&transfer);
        var chunk: [chunk_size]u8 = undefined;
        var total: usize = 0;
        while (true) {
            const n = reader.readSliceShort(&chunk) catch |err| return mapReadError(err, &response);
            if (n == 0) break;
            if (n > max_bytes - total) return error.TooLarge;
            total += n;
            try sink.write(sink.ctx, chunk[0..n]);
        }
    }
};

/// Redirect policy handed to `std.http.Client` for `max` allowed hops.
fn redirectBehavior(max: u16) std_http.Client.Request.RedirectBehavior {
    if (max == 0) return .not_allowed;
    return .init(max);
}

/// Parses an absolute `http(s)` URL, refusing anything else.
fn parseUrl(url: []const u8) ?std.Uri {
    const uri = std.Uri.parse(url) catch return null;
    if (uri.host == null) return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    return uri;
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
    transport.max_redirects = 0;
    try testing.expectEqual(std_http.Client.Request.RedirectBehavior.not_allowed, redirectBehavior(transport.max_redirects));
    try testing.expectEqual(@as(u16, 3), redirectBehavior(3).remaining());
}
