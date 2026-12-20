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
    stall_release: std.atomic.Value(bool) = .init(false),
    accepted_count: std.atomic.Value(usize) = .init(0),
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
        self.stall_release.store(true, .release);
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
            _ = self.accepted_count.fetchAdd(1, .acq_rel);
            handleConn(self.io, &stream, self.port, &self.stall_release);
        }
    }

    fn handleConn(io: Io, stream: *Io.net.Stream, port: u16, stall_release: *std.atomic.Value(bool)) void {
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
        } else if (std.mem.eql(u8, target, "/stall")) {
            writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n") catch return;
            writer.interface.flush() catch return;
            while (!stall_release.load(.acquire)) {
                io.sleep(.fromMilliseconds(1), .awake) catch break;
            }
        } else {
            req.respond("not-found", .{ .status = .not_found, .keep_alive = false, .extra_headers = &close_hdr }) catch {};
        }
    }
};

test "StdHttpTransport: live loopback GET, POST echo, scope-checked redirect, size cap, and early close" {
    var server = try LoopbackServer.start(testing.io, 6);
    try server.spawn();
    defer server.stop();

    var transport = StdHttpTransport.init(testing.allocator, testing.io);
    transport.block_private_hosts = false;
    defer transport.deinit();

    var allow_ok_buf: [64]u8 = undefined;
    var allow_local_buf: [64]u8 = undefined;
    var allow_final_buf: [64]u8 = undefined;
    var allow_big_buf: [64]u8 = undefined;
    const allow_echo = try std.fmt.bufPrint(&allow_ok_buf, "http://127.0.0.1:{d}/echo", .{server.port});
    const allow_local = try std.fmt.bufPrint(&allow_local_buf, "http://localhost:{d}/echo", .{server.port});
    const allow_redir = try std.fmt.bufPrint(&allow_final_buf, "http://127.0.0.1:{d}/redir-*", .{server.port});
    const allow_final = try std.fmt.bufPrint(&allow_big_buf, "http://127.0.0.1:{d}/final", .{server.port});
    var allow_big2_buf: [64]u8 = undefined;
    const allow_big = try std.fmt.bufPrint(&allow_big2_buf, "http://127.0.0.1:{d}/big", .{server.port});

    var state = HttpState.init(testing.allocator, testing.io, transport.transport(), .{
        .allow = &.{ allow_echo, allow_local, allow_redir, allow_final, allow_big },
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

    // 5. DNS-resolved localhost with >32 headers exercises IP pinning and heap header scratch path.
    {
        var many_hdrs: [36][]const []const u8 = undefined;
        const extra_pair = [_][]const u8{ "X-Extra", "val" };
        for (0..35) |i| many_hdrs[i] = &extra_pair;
        const token_pair = [_][]const u8{ "X-Test-Token", "pinned" };
        many_hdrs[35] = &token_pair;
        const rid = try state.createRequest(.{
            .url = allow_local,
            .method = "POST",
            .headers = &many_hdrs,
            .data = "dns-pin",
        });
        var final_url: []u8 = &.{};
        const resp = try state.send(rid, &final_url);
        defer testing.allocator.free(final_url);
        try testing.expectEqual(@as(u16, 200), resp.status);
        const body_rid = try state.storeBody(resp);
        var buf: [256]u8 = undefined;
        const n = try state.readBody(body_rid, &buf);
        try testing.expectEqualStrings("POST|pinned|dns-pin", buf[0..n]);
        try testing.expectEqual(@as(usize, 0), try state.readBody(body_rid, &buf));
    }

    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

test "M6-37: default StdHttpTransport blocks 127.0.0.1 and localhost before server accepts connection" {
    var server = try LoopbackServer.start(testing.io, 1);
    try server.spawn();
    defer server.stop();

    var transport = StdHttpTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    try testing.expect(transport.block_private_hosts);

    var url_v4_buf: [64]u8 = undefined;
    var url_local_buf: [64]u8 = undefined;
    var url_v6_buf: [64]u8 = undefined;
    var url_dec_buf: [64]u8 = undefined;
    var url_hex_buf: [64]u8 = undefined;
    const url_v4 = try std.fmt.bufPrint(&url_v4_buf, "http://127.0.0.1:{d}/echo", .{server.port});
    const url_local = try std.fmt.bufPrint(&url_local_buf, "http://localhost:{d}/echo", .{server.port});
    const url_v6 = try std.fmt.bufPrint(&url_v6_buf, "http://[::1]:{d}/echo", .{server.port});
    const url_dec = try std.fmt.bufPrint(&url_dec_buf, "http://2130706433:{d}/echo", .{server.port});
    const url_hex = try std.fmt.bufPrint(&url_hex_buf, "http://0x7f.0.0.1:{d}/echo", .{server.port});

    for ([_][]const u8{ url_v4, url_local, url_v6, url_dec, url_hex }) |target| {
        const open: http.HttpScope = .{ .allow = &.{"http://**"}, .block_private_hosts = false };
        const tgt = try http.AuthorizedHttpTarget.authorize(&open, null, target);
        const req: http.Request = .{ .method = "GET", .url = target, .headers = &.{}, .body = "", .timeout_ms = 0 };
        try testing.expectError(error.PrivateAddressBlocked, transport.sendAuthorized(tgt, &req));
    }

    // Even if HttpScope disables block_private_hosts, StdHttpTransport still blocks before accept().
    var state = HttpState.init(testing.allocator, testing.io, transport.transport(), .{
        .allow = &.{"http://**"},
        .block_private_hosts = false,
    });
    defer state.deinit();
    for ([_][]const u8{ url_v4, url_local }) |target| {
        const rid = try state.createRequest(.{ .url = target });
        var final_url: []u8 = &.{};
        try testing.expectError(error.PrivateAddressBlocked, state.send(rid, &final_url));
    }

    try testing.expectEqual(@as(usize, 0), server.accepted_count.load(.acquire));
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

test "M6-37: StdHttpTransport OpenBody.cancel unblocks live stalled socket readBody" {
    var server = try LoopbackServer.start(testing.io, 1);
    try server.spawn();
    defer server.stop();

    var transport = StdHttpTransport.init(testing.allocator, testing.io);
    transport.block_private_hosts = false;
    defer transport.deinit();

    var url_buf: [64]u8 = undefined;
    const stall_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/stall", .{server.port});
    var state = HttpState.init(testing.allocator, testing.io, transport.transport(), .{
        .allow = &.{stall_url},
        .block_private_hosts = false,
    });
    defer state.deinit();

    const rid = try state.createRequest(.{ .url = stall_url });
    var final_url: []u8 = &.{};
    const resp = try state.send(rid, &final_url);
    testing.allocator.free(final_url);
    const body_rid = try state.storeBody(resp);

    const ReaderCtx = struct {
        state: *HttpState,
        rid: u53,
        result: http.HttpError!usize = 0,

        fn run(c: *@This()) void {
            var buf: [64]u8 = undefined;
            c.result = c.state.readBody(c.rid, &buf);
        }
    };
    var rctx: ReaderCtx = .{ .state = &state, .rid = body_rid };
    const thread = try std.Thread.spawn(.{}, ReaderCtx.run, .{&rctx});
    testing.io.sleep(.fromMilliseconds(5), .awake) catch {};

    try state.closeBody(body_rid);
    thread.join();
    server.stall_release.store(true, .release);

    if (rctx.result) |_| {
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.Cancelled, error.BadResourceId => {},
        else => return err,
    }
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

const std_transport = http.std_transport;

fn ip4(a: u8, b: u8, c: u8, d: u8) Io.net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ a, b, c, d }, .port = 443 } };
}

fn ip6(text: []const u8) Io.net.IpAddress {
    return .{ .ip6 = Io.net.Ip6Address.parse(text, 443) catch unreachable };
}

test "Candidates keeps order, caps at max_candidates and drops nothing silently when public" {
    var c: std_transport.Candidates = .{};
    c.add(ip4(93, 184, 216, 34), true);
    c.add(ip6("2606:2800:220:1::1"), true);
    try testing.expectEqual(@as(usize, 2), c.len);
    try testing.expect(c.slice()[0] == .ip4 and c.slice()[1] == .ip6);
    try testing.expect(!c.saw_private);
    for (0..40) |i| c.add(ip4(93, 184, 216, @intCast(i)), true);
    try testing.expectEqual(@as(usize, std_transport.max_candidates), c.len);
    try testing.expectEqual(@as(usize, 42), c.addr_count);
}

test "Candidates IPv6 private/public classification honours block_private" {
    const private = [_][]const u8{ "::1", "fe80::1", "fc00::1", "fd12::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "2002::1", "64:ff9b::7f00:1" };
    for (private) |p| {
        var blocked: std_transport.Candidates = .{};
        blocked.add(ip6(p), true);
        try testing.expect(blocked.saw_private and blocked.len == 0);
        var allowed: std_transport.Candidates = .{};
        allowed.add(ip6(p), false);
        try testing.expect(!allowed.saw_private and allowed.len == 1);
    }
    const public = [_][]const u8{ "2606:2800:220:1::1", "2001:4860:4860::8888", "::ffff:8.8.8.8" };
    for (public) |p| {
        var c: std_transport.Candidates = .{};
        c.add(ip6(p), true);
        try testing.expect(!c.saw_private and c.len == 1);
    }
    // One private record among public ones poisons the whole lookup.
    var mixed: std_transport.Candidates = .{};
    mixed.add(ip4(93, 184, 216, 34), true);
    mixed.add(ip6("::1"), true);
    try testing.expect(mixed.saw_private and mixed.len == 1);
}

const FailoverCtx = struct {
    fail_first: u8,
    err: http.TransportError = error.ConnectionFailed,
    calls: u8 = 0,
    last: [4]u8 = undefined,

    fn tryIp4(self: *FailoverCtx, a: Io.net.Ip4Address) http.TransportError!u8 {
        self.calls += 1;
        self.last = a.bytes;
        if (self.calls <= self.fail_first) return self.err;
        return a.bytes[3];
    }
};

test "connectWithFailover tries candidates in order and stops at the first success" {
    const cands = [_]Io.net.IpAddress{ ip4(1, 1, 1, 1), ip4(2, 2, 2, 2), ip4(3, 3, 3, 3) };
    var ctx: FailoverCtx = .{ .fail_first = 2 };
    const got = try std_transport.connectWithFailover(u8, &ctx, &cands, FailoverCtx.tryIp4);
    try testing.expectEqual(@as(?u8, 3), got);
    try testing.expectEqual(@as(u8, 3), ctx.calls);

    var all_fail: FailoverCtx = .{ .fail_first = 9, .err = error.Timeout };
    try testing.expectError(error.Timeout, std_transport.connectWithFailover(u8, &all_fail, &cands, FailoverCtx.tryIp4));
    try testing.expectEqual(@as(u8, 3), all_fail.calls);

    var fatal: FailoverCtx = .{ .fail_first = 9, .err = error.Cancelled };
    try testing.expectError(error.Cancelled, std_transport.connectWithFailover(u8, &fatal, &cands, FailoverCtx.tryIp4));
    try testing.expectEqual(@as(u8, 1), fatal.calls);

    var none: FailoverCtx = .{ .fail_first = 0 };
    try testing.expectError(error.ConnectionFailed, std_transport.connectWithFailover(u8, &none, &.{}, FailoverCtx.tryIp4));
}

test "connectWithFailover defers IPv6 to the by-name fallback after IPv4 candidates fail" {
    const mixed = [_]Io.net.IpAddress{ ip6("2606:2800:220:1::1"), ip4(1, 1, 1, 1) };
    var ctx: FailoverCtx = .{ .fail_first = 1 };
    try testing.expectEqual(@as(?u8, null), try std_transport.connectWithFailover(u8, &ctx, &mixed, FailoverCtx.tryIp4));
    try testing.expectEqual(@as(u8, 1), ctx.calls);
    const v6_only = [_]Io.net.IpAddress{ip6("2001:4860:4860::8888")};
    var untouched: FailoverCtx = .{ .fail_first = 0 };
    try testing.expectEqual(@as(?u8, null), try std_transport.connectWithFailover(u8, &untouched, &v6_only, FailoverCtx.tryIp4));
    try testing.expectEqual(@as(u8, 0), untouched.calls);
}
