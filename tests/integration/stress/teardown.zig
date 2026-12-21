//! M6-32 teardown stress: closing/deinitializing while asynchronous work is still pending.
//!
//! Covers the webview `Engine` (pending captures across windows) and `BridgeServer`/`BridgeHost`
//! shutdown while clients sit mid-way through a partial `POST /__zts_ipc__/…` body or on an open
//! SSE stream. Every wait is an atomic spin or a blocking socket read (no sleeps); every test is
//! leak-checked with `std.testing.allocator`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const bridge = @import("zts_bridge");
const webview = @import("zts_webview");
const z_ts = @import("z_ts");
const concurrency = @import("concurrency.zig");

const Atomic = std.atomic.Value(u32);
const spinUntil = concurrency.spinUntil;

// ---------------------------------------------------------------------------------------------
// Webview Engine: closeWindow / deinit with pending captures
// ---------------------------------------------------------------------------------------------

test "teardown: Engine.closeWindow with pending captures across windows drops them without leaks" {
    var eng = try webview.Engine.init(testing.allocator, testing.io, .headless_mock);
    defer eng.deinit();

    var wins: [6]webview.WindowId = undefined;
    for (&wins, 0..) |*w, i| {
        w.* = try eng.createWindow(.{ .title = "cap", .size = .wh(64 + @as(f64, @floatFromInt(i)), 48) });
        try eng.captureWindow(w.*);
    }
    // Re-requesting before collection replaces the pending image (no leak).
    try eng.captureWindow(wins[5]);

    // Close half of them mid-flight; their pending images must be freed, handles invalidated.
    for (wins[0..3]) |w| try eng.closeWindow(w);
    _ = eng.step(.poll);
    for (wins[0..3]) |w| {
        try testing.expectError(error.WindowNotFound, eng.takeCapture(w));
        try testing.expectError(error.WindowNotFound, eng.captureWindow(w));
        try testing.expectError(error.WindowNotFound, eng.closeWindow(w));
    }
    // One survivor is collected; the other two stay pending and are released by `deinit`.
    var shot = (try eng.takeCapture(wins[3])) orelse return error.CaptureMissing;
    shot.deinit();
    try testing.expect((try eng.takeCapture(wins[3])) == null);
}

test "teardown: Engine.deinit with every window still holding a pending capture does not leak" {
    var eng = try webview.Engine.init(testing.allocator, testing.io, .headless_mock);
    for (0..8) |i| {
        const w = try eng.createWindow(.{ .title = "pending", .size = .wh(32 + @as(f64, @floatFromInt(i)), 32) });
        try eng.captureWindow(w);
    }
    eng.deinit();
}

// ---------------------------------------------------------------------------------------------
// BridgeServer shutdown with stalled clients
// ---------------------------------------------------------------------------------------------

const Cmds = struct {
    pub fn ping(_: *rpc.Ctx) error{}!u32 {
        return 1;
    }
};
const Api = rpc.Schema(.{ .stress = Cmds });

const ClientKind = enum { sse, partial_post };

const Client = struct {
    io: Io,
    port: u16,
    kind: ClientKind,
    session: [bridge.auth.token_hex_len]u8,
    key: [bridge.auth.token_hex_len]u8,
    ready: *Atomic,
    stopping: *Atomic,
    unblocked: *Atomic,
    failed: *Atomic,

    fn run(c: *Client) void {
        var marked = false;
        c.body(&marked) catch {
            _ = c.failed.fetchAdd(1, .acq_rel);
            if (!marked) _ = c.ready.fetchAdd(1, .acq_rel);
            return;
        };
        if (!marked) _ = c.ready.fetchAdd(1, .acq_rel);
        _ = c.unblocked.fetchAdd(1, .acq_rel);
    }

    fn body(c: *Client, marked: *bool) !void {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(c.port) };
        var stream = try addr.connect(c.io, .{ .mode = .stream, .protocol = .tcp });
        defer stream.close(c.io);
        var rbuf: [512]u8 = undefined;
        var wbuf: [1024]u8 = undefined;
        var reader = stream.reader(c.io, &rbuf);
        var writer = stream.writer(c.io, &wbuf);

        var req_buf: [768]u8 = undefined;
        const origin = try std.fmt.bufPrint(req_buf[0..64], "http://127.0.0.1:{d}", .{c.port});
        var head: []const u8 = undefined;
        var head_buf: [704]u8 = undefined;
        switch (c.kind) {
            .sse => head = try std.fmt.bufPrint(&head_buf, "GET /__zts_events__?key={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: {s}\r\nCookie: __zts_session={s}\r\n\r\n", .{ c.key, c.port, origin, c.session }),
            .partial_post => head = try std.fmt.bufPrint(&head_buf, "POST /__zts_ipc__/plugin%3Astress%7Cping HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: {s}\r\nCookie: __zts_session={s}\r\nTauri-Invoke-Key: {s}\r\nContent-Type: application/json\r\nContent-Length: 4096\r\n\r\n", .{ c.port, origin, c.session, c.key }),
        }
        try writer.interface.writeAll(head);
        if (c.kind == .partial_post) {
            const part: [128]u8 = @splat(' ');
            try writer.interface.writeAll(&part);
        }
        try writer.interface.flush();

        if (c.kind == .sse) {
            // Wait for the complete response head so the stream is demonstrably live.
            var tail: u32 = 0;
            var status_buf: [12]u8 = undefined;
            var n_read: usize = 0;
            while (tail != 0x0d0a0d0a) {
                const b = try reader.interface.takeByte();
                if (n_read < status_buf.len) {
                    status_buf[n_read] = b;
                    n_read += 1;
                }
                tail = (tail << 8) | b;
            }
            if (n_read < 12 or !std.mem.eql(u8, &status_buf, "HTTP/1.1 200")) return error.UnexpectedSseStatus;
        }
        marked.* = true;
        _ = c.ready.fetchAdd(1, .acq_rel);

        // A stalled POST must not be answered (403/400) before shutdown: the first read only
        // returns once the server tears the socket down.
        if (c.kind == .partial_post) {
            if (reader.interface.takeByte()) |_| {
                return error.UnexpectedEarlyResponse;
            } else |_| {
                if (c.stopping.load(.acquire) == 0) return error.PrematureDisconnect;
                return;
            }
        }
        // Block until the server shuts the socket down (EOF or reset).
        while (true) {
            _ = reader.interface.takeByte() catch {
                if (c.stopping.load(.acquire) == 0) return error.PrematureDisconnect;
                return;
            };
        }
    }
};

test "teardown: stopAndDeinit unblocks partial-POST and SSE clients, joins workers, no leaks" {
    var router = Api.bind(.{});
    const srv = try bridge.BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .rpc_handler = router.handler(),
    });
    var stopped = false;
    defer if (!stopped) srv.stopAndDeinit();

    var bh = z_ts.BridgeHost.init(testing.allocator, testing.io, srv);
    defer bh.deinit();
    const h = bh.host();
    var wins: [3]core.WindowId = undefined;
    var lbl: [16]u8 = undefined;
    for (&wins, 0..) |*w, i| {
        w.* = try h.createWindow(.{ .label = try std.fmt.bufPrint(&lbl, "t{d}", .{i}), .title = "teardown" });
    }

    var ready: Atomic = .init(0);
    var stopping: Atomic = .init(0);
    var unblocked: Atomic = .init(0);
    var failed: Atomic = .init(0);
    var clients: [8]Client = undefined;
    var threads: [8]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        stopping.store(1, .release);
        srv.stopAndDeinit();
        stopped = true;
        for (threads[0..spawned]) |t| t.join();
    }
    for (&clients, &threads, 0..) |*c, *t, i| {
        c.* = .{
            .io = testing.io,
            .port = srv.port(),
            .kind = if (i % 2 == 0) .sse else .partial_post,
            .session = srv.sessionToken().*,
            .key = srv.invokeKey().*,
            .ready = &ready,
            .stopping = &stopping,
            .unblocked = &unblocked,
            .failed = &failed,
        };
        t.* = try std.Thread.spawn(.{}, Client.run, .{c});
        spawned += 1;
    }
    spinUntil(&ready, 8);

    // Host-side mutations while the clients are mid-flight.
    try testing.expect((try bh.emitEvent("teardown", "{}")) <= 4);
    try h.closeWindow(wins[0]);
    try h.setWindowTitle(wins[1], "still alive");
    try h.closeWindow(wins[1]);

    // Shut the server down with 4 SSE streams and 4 stalled 4096-byte POSTs (128 bytes sent).
    stopping.store(1, .release);
    srv.stopAndDeinit();
    stopped = true;
    for (&threads) |*t| t.join();

    try testing.expectEqual(@as(u32, 0), failed.load(.acquire));
    try testing.expectEqual(@as(u32, 8), unblocked.load(.acquire));
    // The window store is independent of the server and still consistent after shutdown.
    try h.closeWindow(wins[2]);
    try testing.expectError(error.WindowNotFound, h.closeWindow(wins[2]));
    try testing.expectEqual(@as(u32, 0), bh.backing.windows.count());
}
