//! Real loopback `std.Io.net` HTTP server E2E tests for `StdHttpTransport` + `HttpState`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const http = @import("mod.zig");
const StdHttpTransport = http.StdHttpTransport;
const HttpState = http.HttpState;

const LoopbackServer = struct {
    io: Io,
    listener: Io.net.Server,
    port: u16,
    max_requests: usize,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(io: Io, max_requests: usize) !LoopbackServer {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const listener = try addr.listen(io, .{ .mode = .stream, .protocol = .tcp });
        return .{
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .max_requests = max_requests,
        };
    }

    fn spawn(self: *LoopbackServer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn stop(self: *LoopbackServer) void {
        self.stopping.store(true, .release);
        const wake_addr: Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (wake_addr.connect(self.io, .{ .mode = .stream, .protocol = .tcp })) |s| {
            var stream = s;
            stream.close(self.io);
        } else |_| {}
        if (self.thread) |t| t.join();
        self.listener.deinit(self.io);
    }

    fn run(self: *LoopbackServer) void {
        var served: usize = 0;
        while (served < self.max_requests and !self.stopping.load(.acquire)) : (served += 1) {
            var stream = self.listener.accept(self.io) catch break;
            defer stream.close(self.io);
            if (self.stopping.load(.acquire)) break;
            handleConn(self.io, &stream, self.port);
        }
    }

    fn handleConn(io: Io, stream: *Io.net.Stream, port: u16) void {
        var rbuf: [4096]u8 = undefined;
        var wbuf: [4096]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        var srv = std.http.Server.init(&reader.interface, &writer.interface);
        var req = srv.receiveHead() catch return;

        const target = req.head.target;
        const close_hdr = [_]std.http.Header{.{ .name = "connection", .value = "close" }};

        if (std.mem.eql(u8, target, "/echo")) {
            var custom: []const u8 = "missing";
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "x-test-token")) custom = h.value;
            }
            var body_buf: [512]u8 = undefined;
            var transfer: [256]u8 = undefined;
            const br = req.readerExpectNone(&transfer);
            const n = br.readSliceShort(&body_buf) catch 0;
            var out_buf: [1024]u8 = undefined;
            const resp = std.fmt.bufPrint(&out_buf, "{s}|{s}|{s}", .{ @tagName(req.head.method), custom, body_buf[0..n] }) catch return;
            req.respond(resp, .{ .status = .ok, .keep_alive = false, .extra_headers = &close_hdr }) catch {};
        } else if (std.mem.eql(u8, target, "/redir-ok")) {
            var loc_buf: [128]u8 = undefined;
            const loc = std.fmt.bufPrint(&loc_buf, "http://127.0.0.1:{d}/final", .{port}) catch return;
            const hdrs = [_]std.http.Header{
                .{ .name = "location", .value = loc },
                .{ .name = "connection", .value = "close" },
            };
            req.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &hdrs }) catch {};
        } else if (std.mem.eql(u8, target, "/redir-blocked")) {
            const hdrs = [_]std.http.Header{
                .{ .name = "location", .value = "http://127.0.0.1/forbidden" },
                .{ .name = "connection", .value = "close" },
            };
            req.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &hdrs }) catch {};
        } else if (std.mem.eql(u8, target, "/final")) {
            req.respond("arrived-safely", .{ .status = .ok, .keep_alive = false, .extra_headers = &close_hdr }) catch {};
        } else if (std.mem.eql(u8, target, "/big")) {
            var big: [4096]u8 = undefined;
            @memset(&big, 'Z');
            req.respond(&big, .{ .status = .ok, .keep_alive = false, .extra_headers = &close_hdr }) catch {};
        } else {
            req.respond("not-found", .{ .status = .not_found, .keep_alive = false, .extra_headers = &close_hdr }) catch {};
        }
    }
};

test "StdHttpTransport: live loopback GET, POST echo, scope-checked redirect, size cap, and early close" {
    var server = try LoopbackServer.start(testing.io, 5);
    try server.spawn();
    defer server.stop();

    var transport = StdHttpTransport.init(testing.allocator, testing.io);
    defer transport.deinit();

    var allow_ok_buf: [64]u8 = undefined;
    var allow_final_buf: [64]u8 = undefined;
    var allow_big_buf: [64]u8 = undefined;
    const allow_echo = try std.fmt.bufPrint(&allow_ok_buf, "http://127.0.0.1:{d}/echo", .{server.port});
    const allow_redir = try std.fmt.bufPrint(&allow_final_buf, "http://127.0.0.1:{d}/redir-*", .{server.port});
    const allow_final = try std.fmt.bufPrint(&allow_big_buf, "http://127.0.0.1:{d}/final", .{server.port});
    var allow_big2_buf: [64]u8 = undefined;
    const allow_big = try std.fmt.bufPrint(&allow_big2_buf, "http://127.0.0.1:{d}/big", .{server.port});

    var state = HttpState.init(testing.allocator, testing.io, transport.transport(), .{
        .allow = &.{ allow_echo, allow_redir, allow_final, allow_big },
        .block_private_hosts = false,
        .max_response_bytes = 2048,
    });
    defer state.deinit();

    // 1. Live POST with custom header and body echo.
    {
        const hdrs = [_][]const []const u8{&.{ "X-Test-Token", "zig017" }};
        const rid = try state.createRequest(.{
            .url = allow_echo,
            .method = "POST",
            .headers = &hdrs,
            .data = "hello-socket",
        });
        var final_url: []u8 = &.{};
        const resp = try state.send(rid, &final_url);
        defer testing.allocator.free(final_url);
        try testing.expectEqual(@as(u16, 200), resp.status);
        const body_rid = try state.storeBody(resp);
        var buf: [256]u8 = undefined;
        const n = try state.readBody(body_rid, &buf);
        try testing.expectEqualStrings("POST|zig017|hello-socket", buf[0..n]);
        try testing.expectEqual(@as(usize, 0), try state.readBody(body_rid, &buf));
    }

    // 2. Allowed 302 redirect followed by HttpState (StdHttpTransport never follows on its own).
    {
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/redir-ok", .{server.port});
        const rid = try state.createRequest(.{ .url = url });
        var final_url: []u8 = &.{};
        const resp = try state.send(rid, &final_url);
        defer testing.allocator.free(final_url);
        try testing.expectEqual(@as(u16, 200), resp.status);
        try testing.expectEqualStrings(allow_final, final_url);
        const body_rid = try state.storeBody(resp);
        var buf: [64]u8 = undefined;
        const n = try state.readBody(body_rid, &buf);
        try testing.expectEqualStrings("arrived-safely", buf[0..n]);
        try testing.expectEqual(@as(usize, 0), try state.readBody(body_rid, &buf));
    }

    // 3. Disallowed 302 redirect rejected by HttpScope before hitting the forbidden target.
    {
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/redir-blocked", .{server.port});
        const rid = try state.createRequest(.{ .url = url });
        var final_url: []u8 = &.{};
        try testing.expectError(error.UrlNotAllowed, state.send(rid, &final_url));
    }

    // 4. Oversized response rejected by storeBody without leaking the open socket/body.
    {
        const rid = try state.createRequest(.{ .url = allow_big });
        var final_url: []u8 = &.{};
        const resp = try state.send(rid, &final_url);
        defer testing.allocator.free(final_url);
        try testing.expectError(error.ResponseTooLarge, state.storeBody(resp));
    }

    try testing.expectEqual(@as(u32, 0), state.openHandles());
}
