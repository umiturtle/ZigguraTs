//! Deterministic, offline tests for `plugin:http` over an in-memory mock transport.

const std = @import("std");
const testing = std.testing;
const rpc = @import("zts_rpc");
const http = @import("mod.zig");

const Route = struct {
    url: []const u8,
    status: u16 = 200,
    headers: []const http.Header = &.{},
    chunks: []const []const u8 = &.{},
    send_error: ?http.TransportError = null,
    read_error: ?http.TransportError = null,
};

/// Mock transport: answers from a fixed route table, one chunk per read, and counts open bodies.
const Mock = struct {
    routes: []const Route,
    open_bodies: usize = 0,
    sent: usize = 0,
    last_method: [8]u8 = undefined,
    last_method_len: usize = 0,
    streams: [8]Stream = undefined,

    const Stream = struct { mock: *Mock, route: *const Route, next: usize = 0 };

    fn transport(self: *Mock) http.Transport {
        return .{ .ctx = self, .vtable = &.{ .send = send } };
    }

    fn send(ctx: ?*anyopaque, req: *const http.Request) http.TransportError!http.Response {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        self.sent += 1;
        self.last_method_len = req.method.len;
        @memcpy(self.last_method[0..req.method.len], req.method);
        for (self.routes) |*r| {
            if (!std.mem.eql(u8, r.url, req.url)) continue;
            if (r.send_error) |e| return e;
            const slot = &self.streams[self.open_bodies];
            slot.* = .{ .mock = self, .route = r };
            self.open_bodies += 1;
            return .{ .status = r.status, .status_text = "OK", .headers = r.headers, .body = .{ .ctx = slot, .vtable = &body_vtable } };
        }
        return error.ConnectionFailed;
    }

    const body_vtable: http.Body.VTable = .{ .read = read, .close = close };

    fn read(ctx: ?*anyopaque, buf: []u8) http.TransportError!usize {
        const s: *Stream = @ptrCast(@alignCast(ctx.?));
        if (s.route.read_error) |e| return e;
        if (s.next >= s.route.chunks.len) return 0;
        const c = s.route.chunks[s.next];
        s.next += 1;
        @memcpy(buf[0..c.len], c);
        return c.len;
    }

    fn close(ctx: ?*anyopaque) void {
        const s: *Stream = @ptrCast(@alignCast(ctx.?));
        s.mock.open_bodies -= 1;
    }
};

const allow_all: http.HttpScope = .{ .allow = &.{"https://**"}, .deny = &.{"https://api.example.com/secret/**"} };

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    ctx: rpc.Ctx,

    fn init(self: *Fixture) void {
        self.arena = .init(testing.allocator);
        self.ctx = rpc.Ctx.init(testing.io, self.arena.allocator());
    }
};

fn cfg(url: []const u8) http.ClientConfig {
    return .{ .url = url };
}

test "http fetch/send/read happy path with chunked body and 0 leaks" {
    const routes = [_]Route{.{
        .url = "https://api.example.com/data",
        .headers = &.{.{ .name = "Content-Type", .value = "text/plain" }},
        .chunks = &.{ "hel", "lo" },
    }};
    var mock: Mock = .{ .routes = &routes };
    var state = http.HttpState.init(testing.allocator, testing.io, mock.transport(), allow_all);
    defer state.deinit();
    var f: Fixture = undefined;
    f.init();
    defer f.arena.deinit();

    const C = http.HttpCommands;
    const rid = try C.fetch(&f.ctx, &state, .{ .client_config = .{
        .url = "https://api.example.com/data",
        .headers = &.{&.{ "X-A", "1" }},
    } });
    const head = try C.fetch_send(&f.ctx, &state, .{ .rid = rid });
    try testing.expectEqual(@as(u16, 200), head.status);
    try testing.expectEqualStrings("text/plain", head.headers[0][1]);
    try testing.expectEqualStrings("https://api.example.com/data", head.url);
    // The request rid is consumed by fetch_send.
    try testing.expectError(error.BadResourceId, C.fetch_send(&f.ctx, &state, .{ .rid = rid }));

    const c1 = try C.fetch_read_body(&f.ctx, &state, .{ .rid = head.rid });
    try testing.expectEqualStrings("aGVs", c1.data);
    const c2 = try C.fetch_read_body(&f.ctx, &state, .{ .rid = head.rid });
    try testing.expectEqualStrings("bG8=", c2.data);
    const c3 = try C.fetch_read_body(&f.ctx, &state, .{ .rid = head.rid });
    try testing.expect(c3.done);
    try testing.expectError(error.BadResourceId, C.fetch_read_body(&f.ctx, &state, .{ .rid = head.rid }));
    try testing.expectEqual(@as(usize, 0), mock.open_bodies);
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

test "http scope deny/allow, SSRF, method and header validation fail before any send" {
    var mock: Mock = .{ .routes = &.{} };
    var state = http.HttpState.init(testing.allocator, testing.io, mock.transport(), allow_all);
    defer state.deinit();
    var f: Fixture = undefined;
    f.init();
    defer f.arena.deinit();
    const C = http.HttpCommands;
    try testing.expectError(error.UrlNotAllowed, C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://api.example.com/secret/x") }));
    try testing.expectError(error.UrlNotAllowed, C.fetch(&f.ctx, &state, .{ .client_config = cfg("http://api.example.com/") }));
    try testing.expectError(error.PrivateAddressBlocked, C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://169.254.169.254/latest") }));
    try testing.expectError(error.InvalidMethod, C.fetch(&f.ctx, &state, .{ .client_config = .{ .url = "https://a.com/", .method = "TRACE" } }));
    try testing.expectError(error.InvalidHeader, C.fetch(&f.ctx, &state, .{ .client_config = .{ .url = "https://a.com/", .headers = &.{&.{ "X", "a\r\nB: c" }} } }));
    try testing.expectError(error.InvalidHeader, C.fetch(&f.ctx, &state, .{ .client_config = .{ .url = "https://a.com/", .headers = &.{&.{"X"}} } }));
    try testing.expectEqual(@as(usize, 0), mock.sent);
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

test "http redirects: in-scope follow, SSRF hop blocked, 303 becomes GET, hop limit" {
    const routes = [_]Route{
        .{ .url = "https://a.com/start", .status = 302, .headers = &.{.{ .name = "Location", .value = "/next" }} },
        .{ .url = "https://a.com/next", .chunks = &.{"ok"} },
        .{ .url = "https://a.com/ssrf", .status = 307, .headers = &.{.{ .name = "location", .value = "https://127.0.0.1/admin" }} },
        .{ .url = "https://a.com/see", .status = 303, .headers = &.{.{ .name = "location", .value = "https://a.com/next" }} },
        .{ .url = "https://a.com/loop", .status = 301, .headers = &.{.{ .name = "location", .value = "https://a.com/loop" }} },
        .{ .url = "https://a.com/cross", .status = 302, .headers = &.{.{ .name = "location", .value = "https://b.com/" }} },
    };
    var mock: Mock = .{ .routes = &routes };
    var state = http.HttpState.init(testing.allocator, testing.io, mock.transport(), allow_all);
    defer state.deinit();
    var f: Fixture = undefined;
    f.init();
    defer f.arena.deinit();
    const C = http.HttpCommands;

    const head = try C.fetch_send(&f.ctx, &state, .{ .rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/start") }) });
    try testing.expectEqualStrings("https://a.com/next", head.url);
    try C.fetch_cancel_body(&f.ctx, &state, .{ .rid = head.rid });
    try testing.expectError(error.BadResourceId, C.fetch_cancel_body(&f.ctx, &state, .{ .rid = head.rid }));

    var rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/ssrf") });
    try testing.expectError(error.PrivateAddressBlocked, C.fetch_send(&f.ctx, &state, .{ .rid = rid }));

    rid = try C.fetch(&f.ctx, &state, .{ .client_config = .{ .url = "https://a.com/see", .method = "POST", .data = "x" } });
    const see = try C.fetch_send(&f.ctx, &state, .{ .rid = rid });
    try testing.expectEqualStrings("GET", mock.last_method[0..mock.last_method_len]);
    try C.fetch_cancel_body(&f.ctx, &state, .{ .rid = see.rid });

    rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/loop") });
    try testing.expectError(error.TooManyRedirects, C.fetch_send(&f.ctx, &state, .{ .rid = rid }));

    state.scope.redirect_policy = .same_origin;
    rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/cross") });
    try testing.expectError(error.RedirectNotAllowed, C.fetch_send(&f.ctx, &state, .{ .rid = rid }));

    try testing.expectEqual(@as(usize, 0), mock.open_bodies);
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

test "http cancel, timeout, size cap, missing transport and forged rids" {
    const routes = [_]Route{
        .{ .url = "https://a.com/slow", .send_error = error.Timeout },
        .{ .url = "https://a.com/stall", .read_error = error.Timeout },
        .{ .url = "https://a.com/big", .chunks = &.{ "12345", "67890" } },
        .{ .url = "https://a.com/declared", .headers = &.{.{ .name = "Content-Length", .value = "999" }} },
    };
    var mock: Mock = .{ .routes = &routes };
    var s = allow_all;
    s.max_response_bytes = 8;
    var state = http.HttpState.init(testing.allocator, testing.io, mock.transport(), s);
    defer state.deinit();
    var f: Fixture = undefined;
    f.init();
    defer f.arena.deinit();
    const C = http.HttpCommands;

    var rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/slow") });
    try C.fetch_cancel(&f.ctx, &state, .{ .rid = rid });
    try testing.expectError(error.BadResourceId, C.fetch_send(&f.ctx, &state, .{ .rid = rid }));
    try testing.expectError(error.BadResourceId, C.fetch_cancel(&f.ctx, &state, .{ .rid = rid }));

    rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/slow") });
    try testing.expectError(error.Timeout, C.fetch_send(&f.ctx, &state, .{ .rid = rid }));

    var head = try C.fetch_send(&f.ctx, &state, .{ .rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/stall") }) });
    try testing.expectError(error.Timeout, C.fetch_read_body(&f.ctx, &state, .{ .rid = head.rid }));

    head = try C.fetch_send(&f.ctx, &state, .{ .rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/big") }) });
    _ = try C.fetch_read_body(&f.ctx, &state, .{ .rid = head.rid });
    try testing.expectError(error.ResponseTooLarge, C.fetch_read_body(&f.ctx, &state, .{ .rid = head.rid }));

    rid = try C.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/declared") });
    try testing.expectError(error.ResponseTooLarge, C.fetch_send(&f.ctx, &state, .{ .rid = rid }));

    try testing.expectError(error.BadResourceId, C.fetch_read_body(&f.ctx, &state, .{ .rid = 12345 }));
    try testing.expectError(error.BadResourceId, C.fetch_cancel(&f.ctx, &state, .{ .rid = 0 }));

    var bare = http.HttpState.init(testing.allocator, testing.io, null, allow_all);
    defer bare.deinit();
    rid = try C.fetch(&f.ctx, &bare, .{ .client_config = cfg("https://a.com/x") });
    try testing.expectError(error.Unsupported, C.fetch_send(&f.ctx, &bare, .{ .rid = rid }));

    try testing.expectEqual(@as(usize, 0), mock.open_bodies);
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

test "http deinit closes open bodies and frees unsent requests" {
    const routes = [_]Route{.{ .url = "https://a.com/x", .chunks = &.{"abc"} }};
    var mock: Mock = .{ .routes = &routes };
    var f: Fixture = undefined;
    f.init();
    defer f.arena.deinit();
    {
        var state = http.HttpState.init(testing.allocator, testing.io, mock.transport(), allow_all);
        defer state.deinit();
        _ = try http.HttpCommands.fetch(&f.ctx, &state, .{ .client_config = .{ .url = "https://a.com/x", .data = "body", .headers = &.{&.{ "A", "b" }} } });
        _ = try http.HttpCommands.fetch_send(&f.ctx, &state, .{ .rid = try http.HttpCommands.fetch(&f.ctx, &state, .{ .client_config = cfg("https://a.com/x") }) });
        try testing.expectEqual(@as(usize, 1), mock.open_bodies);
    }
    try testing.expectEqual(@as(usize, 0), mock.open_bodies);
}

fn oomScenario(alloc: std.mem.Allocator, mock: *Mock) !void {
    var state = http.HttpState.init(alloc, testing.io, mock.transport(), allow_all);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    const C = http.HttpCommands;
    const rid = try C.fetch(&ctx, &state, .{ .client_config = .{ .url = "https://a.com/r", .headers = &.{&.{ "A", "b" }}, .data = "d" } });
    const head = try C.fetch_send(&ctx, &state, .{ .rid = rid });
    while (!(try C.fetch_read_body(&ctx, &state, .{ .rid = head.rid })).done) {}
}

test "http survives every allocation failure without leaks" {
    const routes = [_]Route{
        .{ .url = "https://a.com/r", .status = 302, .headers = &.{.{ .name = "location", .value = "https://a.com/x" }} },
        .{ .url = "https://a.com/x", .headers = &.{.{ .name = "A", .value = "b" }}, .chunks = &.{"abc"} },
    };
    var mock: Mock = .{ .routes = &routes };
    try testing.checkAllAllocationFailures(testing.allocator, oomScenario, .{&mock});
    try testing.expectEqual(@as(usize, 0), mock.open_bodies);
}

test "http dispatches through rpc.Schema with camelCase clientConfig" {
    const routes = [_]Route{.{ .url = "https://a.com/x", .chunks = &.{"hi"} }};
    var mock: Mock = .{ .routes = &routes };
    var state = http.HttpState.init(testing.allocator, testing.io, mock.transport(), allow_all);
    defer state.deinit();
    const S = rpc.Schema(.{ .http = http.HttpCommands });
    var router = S.bind(.{ .http = &state });
    var h = router.handler();
    var f: Fixture = undefined;
    f.init();
    defer f.arena.deinit();
    var r1 = h.dispatch(testing.allocator, &f.ctx, "plugin:http|fetch", "{\"clientConfig\":{\"method\":\"GET\",\"url\":\"https://a.com/x\",\"headers\":[[\"A\",\"b\"]],\"connectTimeout\":5}}");
    defer r1.deinit();
    try testing.expectEqual(@as(u16, 200), r1.http_code);
    var buf: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(&buf, "{{\"rid\":{s}}}", .{r1.body.slice()});
    var r2 = h.dispatch(testing.allocator, &f.ctx, "plugin:http|fetch_send", body);
    defer r2.deinit();
    try testing.expect(std.mem.indexOf(u8, r2.body.slice(), "\"status\":200") != null);
    var r3 = h.dispatch(testing.allocator, &f.ctx, "plugin:http|fetch", "{\"clientConfig\":{\"url\":\"https://localhost/\"}}");
    defer r3.deinit();
    try testing.expect(std.mem.indexOf(u8, r3.body.slice(), "PrivateAddressBlocked") != null);
    // r2 left a body open; deinit closes it.
}

test "M6-44: closeBody during in-flight readBody defers close until read finishes without UAF" {
    const BarrierBody = struct {
        allocator: std.mem.Allocator,
        entered: *std.atomic.Value(bool),
        release: *std.atomic.Value(bool),
        close_count: *std.atomic.Value(usize),
        magic: u64 = 0xCAFE_BABE_1234_5678,
        payload: [5]u8 = "hello".*,

        const vtable: http.Body.VTable = .{ .read = read, .close = close };

        fn asBody(self: *@This()) http.Body {
            return .{ .ctx = self, .vtable = &vtable };
        }

        fn read(ctx: ?*anyopaque, buf: []u8) http.TransportError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.entered.store(true, .release);
            while (!self.release.load(.acquire)) {
                std.Thread.yield() catch {};
            }
            if (self.magic != 0xCAFE_BABE_1234_5678) @panic("UAF detected in BarrierBody.read");
            const n = @min(buf.len, self.payload.len);
            @memcpy(buf[0..n], self.payload[0..n]);
            return n;
        }

        fn close(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.magic != 0xCAFE_BABE_1234_5678) @panic("double-free or UAF in BarrierBody.close");
            self.magic = 0;
            _ = self.close_count.fetchAdd(1, .acq_rel);
            const a = self.allocator;
            a.destroy(self);
        }
    };

    var entered: std.atomic.Value(bool) = .init(false);
    var release: std.atomic.Value(bool) = .init(false);
    var close_count: std.atomic.Value(usize) = .init(0);

    var state = http.HttpState.init(testing.allocator, testing.io, null, allow_all);
    defer state.deinit();

    const body_state = try testing.allocator.create(BarrierBody);
    body_state.* = .{
        .allocator = testing.allocator,
        .entered = &entered,
        .release = &release,
        .close_count = &close_count,
    };
    const rid = try state.storeBody(.{ .status = 200, .body = body_state.asBody() });

    const ReaderCtx = struct {
        state: *http.HttpState,
        rid: u53,
        result: http.HttpError!usize = 0,

        fn run(c: *@This()) void {
            var buf: [16]u8 = undefined;
            c.result = c.state.readBody(c.rid, &buf);
        }
    };
    var rctx = ReaderCtx{ .state = &state, .rid = rid };
    const thread = try std.Thread.spawn(.{}, ReaderCtx.run, .{&rctx});

    while (!entered.load(.acquire)) {
        std.Thread.yield() catch {};
    }

    try state.closeBody(rid);
    try testing.expectEqual(@as(usize, 0), close_count.load(.acquire));
    try testing.expectError(error.BadResourceId, state.closeBody(rid));

    var buf2: [16]u8 = undefined;
    try testing.expectError(error.BadResourceId, state.readBody(rid, &buf2));

    release.store(true, .release);
    thread.join();

    try testing.expectError(error.BadResourceId, rctx.result);
    try testing.expectEqual(@as(usize, 1), close_count.load(.acquire));
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}

test "M6-44: concurrent readBody and closeBody serialize body access and close exactly once" {
    const body_count = 50;
    const RaceBody = struct {
        allocator: std.mem.Allocator,
        close_count: *std.atomic.Value(usize),
        active_readers: usize = 0,
        chunks_left: usize = 6,
        magic: u64 = 0x1122_3344_5566_7788,

        const vtable: http.Body.VTable = .{ .read = read, .close = close };

        fn asBody(self: *@This()) http.Body {
            return .{ .ctx = self, .vtable = &vtable };
        }

        fn read(ctx: ?*anyopaque, buf: []u8) http.TransportError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.magic != 0x1122_3344_5566_7788) @panic("UAF detected in RaceBody.read");
            const active = @atomicRmw(usize, &self.active_readers, .Add, 1, .acq_rel) + 1;
            if (active > 1) @panic("concurrent readBody calls were not serialized");
            defer {
                const remaining = @atomicRmw(usize, &self.active_readers, .Sub, 1, .acq_rel) - 1;
                if (remaining != 0) @panic("unexpected active_readers count after read");
            }
            std.Thread.yield() catch {};
            if (self.chunks_left == 0) return 0;
            self.chunks_left -= 1;
            if (buf.len > 0) buf[0] = 'x';
            return if (buf.len > 0) 1 else 0;
        }

        fn close(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.magic != 0x1122_3344_5566_7788) @panic("double-free or UAF detected in RaceBody.close");
            if (@atomicLoad(usize, &self.active_readers, .acquire) != 0) @panic("close called during active read");
            self.magic = 0;
            _ = self.close_count.fetchAdd(1, .acq_rel);
            const a = self.allocator;
            a.destroy(self);
        }
    };

    var close_counts: [body_count]std.atomic.Value(usize) = undefined;
    for (&close_counts) |*c| c.* = .init(0);

    var state = http.HttpState.init(testing.allocator, testing.io, null, allow_all);
    defer state.deinit();

    var rids: [body_count]u53 = undefined;
    for (0..body_count) |i| {
        const body_state = try testing.allocator.create(RaceBody);
        body_state.* = .{
            .allocator = testing.allocator,
            .close_count = &close_counts[i],
        };
        rids[i] = try state.storeBody(.{ .status = 200, .body = body_state.asBody() });
    }

    var start: std.atomic.Value(bool) = .init(false);

    const ReaderWorker = struct {
        state: *http.HttpState,
        rids: []const u53,
        start: *std.atomic.Value(bool),
        reverse: bool,

        fn run(self: @This()) void {
            while (!self.start.load(.acquire)) std.Thread.yield() catch {};
            var closed: [body_count]bool = @splat(false);
            var open_left: usize = body_count;
            var buf: [8]u8 = undefined;
            while (open_left > 0) {
                var step: usize = 0;
                while (step < body_count) : (step += 1) {
                    const idx = if (self.reverse) (body_count - 1 - step) else step;
                    if (closed[idx]) continue;
                    const n = self.state.readBody(self.rids[idx], &buf) catch |err| switch (err) {
                        error.BadResourceId => {
                            closed[idx] = true;
                            open_left -= 1;
                            continue;
                        },
                        else => @panic("unexpected readBody error in race test"),
                    };
                    if (n == 0) {
                        closed[idx] = true;
                        open_left -= 1;
                    }
                }
            }
        }
    };

    const CloserWorker = struct {
        state: *http.HttpState,
        rids: []const u53,
        start: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            while (!self.start.load(.acquire)) std.Thread.yield() catch {};
            var step: usize = 0;
            while (step < body_count) : (step += 1) {
                if ((step % 3) == 0) std.Thread.yield() catch {};
                const idx = (step * 17) % body_count;
                self.state.closeBody(self.rids[idx]) catch |err| switch (err) {
                    error.BadResourceId => {},
                    else => @panic("unexpected closeBody error in race test"),
                };
            }
        }
    };

    const r1 = try std.Thread.spawn(.{}, ReaderWorker.run, .{ReaderWorker{ .state = &state, .rids = &rids, .start = &start, .reverse = false }});
    const r2 = std.Thread.spawn(.{}, ReaderWorker.run, .{ReaderWorker{ .state = &state, .rids = &rids, .start = &start, .reverse = true }}) catch |err| {
        start.store(true, .release);
        r1.join();
        return err;
    };
    const closer = std.Thread.spawn(.{}, CloserWorker.run, .{CloserWorker{ .state = &state, .rids = &rids, .start = &start }}) catch |err| {
        start.store(true, .release);
        r1.join();
        r2.join();
        return err;
    };

    start.store(true, .release);
    r1.join();
    r2.join();
    closer.join();

    for (&close_counts) |*c| {
        try testing.expectEqual(@as(usize, 1), c.load(.acquire));
    }
    try testing.expectEqual(@as(u32, 0), state.openHandles());
}
