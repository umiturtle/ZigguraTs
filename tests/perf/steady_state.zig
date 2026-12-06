//! Steady-state memory growth guardrails (`M6-31`, Issue #88).
//!
//! Uses `agora_core.ZeroAllocGuard` and `TrackingAllocator` to detect unbounded heap growth
//! over 500–1,000 steady-state iterations (invisible to post-`deinit()` leak checks alone):
//!   1. `ZeroAllocGuard` control check (`deny_alloc = true` steady-state reuse)
//!   2. `BridgeHost.evalJs` (1,000 iterations)
//!   3. `tauri.tray.Commands.set_tooltip` (1,000 iterations)
//!   4. `BridgeServer` Keep-Alive arena pinning (1x 256 KiB burst + 500 small requests)
//!   5. `WasmHost.evalJs` (1,000 iterations)
//!   6. `FileSqlDriver` connection slot reuse (500 open/close) & DML steady-state (500 cycles)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const zts = @import("zts");
const core = @import("zts_core");
const web = @import("zts_web");
const rpc = @import("zts_rpc");
const bridge = @import("zts_bridge");
const tauri = @import("zts_tauri");
const wasm = @import("zts_wasm");

const perf = @import("perf_alloc.zig");
const ZeroAllocGuard = perf.ZeroAllocGuard;
const TrackingAllocator = perf.TrackingAllocator;

test "M6-31 perf: ZeroAllocGuard steady-state control (1000 iterations)" {
    var guard: ZeroAllocGuard = .init(testing.allocator);
    const a = guard.allocator();

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(a);
    try scratch.ensureTotalCapacityPrecise(a, 128);

    const before_allocs = guard.alloc_count;
    guard.deny_alloc = true;
    for (0..1000) |i| {
        scratch.clearRetainingCapacity();
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "steady-frame-{d}", .{i}) catch unreachable;
        try scratch.appendSlice(a, msg);
    }
    const delta_allocs = guard.alloc_count - before_allocs;
    try perf.reportBudget(
        "steady-zero-alloc-guard-control",
        delta_allocs == 0,
        "alloc_count",
        delta_allocs,
        0,
        "agora_core.ZeroAllocGuard deny_alloc=true over 1000 frames",
    );
    try testing.expectEqual(@as(usize, 0), delta_allocs);
}

test "M6-31 perf: BridgeHost.evalJs steady-state memory growth (1000 iterations)" {
    var tracker = TrackingAllocator.init(testing.allocator);
    const a = tracker.allocator();

    const srv = try bridge.BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .rpc_handler = null,
    });
    defer srv.stopAndDeinit();

    var bh = zts.BridgeHost.init(a, testing.io, srv);
    defer bh.deinit();

    const host = bh.host();
    const wid = try host.createWindow(.{ .title = "perf-bridge" });

    for (0..10) |_| {
        try host.evalJs(wid, "window.__zts_perf_warmup = 1;");
    }
    const before_live = tracker.liveBytes();

    for (0..1000) |_| {
        try host.evalJs(wid, "window.__zts_perf_tick = 1;");
    }
    const delta_bytes = tracker.liveBytes() -| before_live;
    const limit_bytes: u64 = 4096;

    try perf.reportBudget(
        "steady-eval-js-bridge-host",
        delta_bytes <= limit_bytes,
        "live_delta_bytes",
        delta_bytes,
        limit_bytes,
        "1000 BridgeHost.evalJs calls (Issue #91)",
    );
}

const NoopTrayBackend = struct {
    pub const vtable = tauri.tray.Backend.VTable{
        .create = noopCreate,
        .update = noopUpdate,
        .remove = noopRemove,
        .set_visible = noopVisible,
        .set_emitter = noopEmitter,
    };
    fn noopCreate(_: ?*anyopaque, _: []const u8, _: tauri.tray.TrayIconOptions, _: ?tauri.menu.Snapshot) tauri.tray.TrayError!void {}
    fn noopUpdate(_: ?*anyopaque, _: []const u8, _: tauri.tray.TrayIconOptions, _: ?tauri.menu.Snapshot) tauri.tray.TrayError!void {}
    fn noopRemove(_: ?*anyopaque, _: []const u8) tauri.tray.TrayError!void {}
    fn noopVisible(_: ?*anyopaque, _: []const u8, _: bool) tauri.tray.TrayError!void {}
    fn noopEmitter(_: ?*anyopaque, _: tauri.tray.Emitter) void {}
};

test "M6-31 perf: tray.set_tooltip steady-state memory growth (1000 iterations)" {
    var tracker = TrackingAllocator.init(testing.allocator);
    const a = tracker.allocator();

    var resources = tauri.ResourceTable.init(testing.allocator, testing.io);
    defer resources.deinit();
    var menu_state = tauri.menu.MenuState.init(testing.allocator, testing.io, &resources);
    defer menu_state.deinit();

    var state = tauri.tray.TrayState.init(a, testing.io, &resources, &menu_state)
        .withBackend(.{ .vtable = &NoopTrayBackend.vtable });
    defer state.deinit();

    var scratch_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch_arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, scratch_arena.allocator());

    const created = try tauri.tray.Commands.new(&ctx, &state, .{
        .options = .{ .id = "perf-tray", .tooltip = "init" },
    });
    const rid = created[0];

    for (0..10) |_| {
        _ = scratch_arena.reset(.retain_capacity);
        ctx = rpc.Ctx.init(testing.io, scratch_arena.allocator());
        try tauri.tray.Commands.set_tooltip(&ctx, &state, .{
            .rid = rid,
            .tooltip = "warmup tooltip text 0123456789",
        });
    }
    const before_live = tracker.liveBytes();

    for (0..1000) |_| {
        _ = scratch_arena.reset(.retain_capacity);
        ctx = rpc.Ctx.init(testing.io, scratch_arena.allocator());
        try tauri.tray.Commands.set_tooltip(&ctx, &state, .{
            .rid = rid,
            .tooltip = "steady tooltip text 0123456789abcdef",
        });
    }
    const delta_bytes = tracker.liveBytes() -| before_live;
    const limit_bytes: u64 = 1024;

    try perf.reportBudget(
        "steady-tray-set-tooltip",
        delta_bytes <= limit_bytes,
        "live_delta_bytes",
        delta_bytes,
        limit_bytes,
        "1000 plugin:tray|set_tooltip calls (Issue #95)",
    );
}

fn readHttpResponse(reader: *Io.Reader) !u16 {
    var status_code: u16 = 0;
    var content_length: usize = 0;
    var line_idx: usize = 0;
    while (true) {
        const line_raw = try reader.takeDelimiterInclusive('\n');
        const line = std.mem.trimEnd(u8, line_raw, "\r\n");
        if (line.len == 0) break;
        if (line_idx == 0) {
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            _ = it.next();
            const code_str = it.next() orelse return error.InvalidHttpStatus;
            status_code = try std.fmt.parseInt(u16, code_str, 10);
        } else if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                content_length = try std.fmt.parseInt(usize, val, 10);
            }
        }
        line_idx += 1;
    }
    if (content_length > 0) {
        try reader.discardAll(content_length);
    }
    return status_code;
}

test "M6-31 perf: BridgeServer Keep-Alive arena pinning (256 KiB burst + 500 small requests)" {
    const PingCmds = struct {
        pub fn ping(ctx: *rpc.Ctx) u53 {
            return if (ctx.raw_body) |b| @intCast(b.len) else 0;
        }
    };
    const S = rpc.Schema(.{ .root = PingCmds });
    var router = S.bind(.{});

    const embedded = [_]web.StaticAsset{
        .{ .path = "/ping.txt", .bytes = "pong", .mime_type = "text/plain; charset=utf-8" },
    };
    const assets: web.Assets = .{ .entries = &embedded };

    var tracker = TrackingAllocator.init(testing.allocator);
    const srv = try bridge.BridgeServer.start(tracker.allocator(), testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .assets = assets,
        .rpc_handler = router.handler(),
    });
    defer srv.stopAndDeinit();

    const base_live = tracker.liveBytes();

    const port = srv.port();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(testing.io);

    var write_buf: [8192]u8 = undefined;
    var read_buf: [8192]u8 = undefined;
    var writer = stream.writer(testing.io, &write_buf);
    var reader = stream.reader(testing.io, &read_buf);

    // 1. One large 256 KiB POST on the Keep-Alive socket to spike the per-connection scratch arena.
    const burst_len: usize = 256 * 1024;
    const burst_body = try testing.allocator.alloc(u8, burst_len);
    defer testing.allocator.free(burst_body);
    @memset(burst_body, 'x');

    try writer.interface.print(
        "POST /__zts_ipc__/ping HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Origin: http://127.0.0.1:{d}\r\n" ++
            "Cookie: {s}={s}\r\n" ++
            "Tauri-Invoke-Key: {s}\r\n" ++
            "Connection: keep-alive\r\n" ++
            "Content-Type: application/octet-stream\r\n" ++
            "Content-Length: {d}\r\n\r\n",
        .{
            port,
            port,
            bridge.auth.cookie_name,
            srv.sessionToken(),
            srv.invokeKey(),
            burst_body.len,
        },
    );
    try writer.interface.writeAll(burst_body);
    try writer.interface.flush();
    const burst_status = try readHttpResponse(&reader.interface);
    try testing.expectEqual(@as(u16, 200), burst_status);

    // 2. 500 small Keep-Alive GET requests on the same socket.
    for (0..500) |_| {
        try writer.interface.print(
            "GET /ping.txt HTTP/1.1\r\n" ++
                "Host: 127.0.0.1:{d}\r\n" ++
                "Connection: keep-alive\r\n\r\n",
            .{port},
        );
        try writer.interface.flush();
        const st = try readHttpResponse(&reader.interface);
        try testing.expectEqual(@as(u16, 200), st);
    }

    // Measure live bytes while the Keep-Alive connection is STILL open.
    const retained_bytes = tracker.liveBytes() -| base_live;
    const limit_bytes: u64 = 64 * 1024;

    try perf.reportBudget(
        "steady-bridge-keepalive",
        retained_bytes <= limit_bytes,
        "retained_bytes",
        retained_bytes,
        limit_bytes,
        "256 KiB burst + 500 small Keep-Alive requests on open conn (Issue #91)",
    );
}

fn noopEvalHook(_: ?*anyopaque, _: []const u8) void {}

test "M6-31 perf: WasmHost.evalJs steady-state memory growth (1000 iterations)" {
    var tracker = TrackingAllocator.init(testing.allocator);
    var wh = wasm.WasmHost.init(tracker.allocator());
    defer wh.deinit();
    wh.eval_hook = .{ .callFn = noopEvalHook };

    const host = wh.host();
    const wid = try host.createWindow(.{ .title = "perf-wasm" });

    for (0..10) |_| {
        try host.evalJs(wid, "window.__wasm_warmup = 1;");
    }
    const before_live = tracker.liveBytes();

    for (0..1000) |_| {
        try host.evalJs(wid, "window.__wasm_tick = 1;");
    }
    const delta_bytes = tracker.liveBytes() -| before_live;
    const limit_bytes: u64 = 1024;

    try perf.reportBudget(
        "steady-wasm-host-eval-js",
        delta_bytes <= limit_bytes,
        "live_delta_bytes",
        delta_bytes,
        limit_bytes,
        "1000 WasmHost.evalJs calls (Issue #97)",
    );
}

test "M6-31 perf: FileSqlDriver steady-state memory growth (500 open/close + 500 DML)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var tracker = TrackingAllocator.init(testing.allocator);
    var engine = tauri.sql.FileSqlDriver.init(tracker.allocator(), testing.io, tmp.dir);
    defer engine.deinit();
    const drv = engine.driver();

    // Part A: 500 open/close cycles — connection slot table must reuse closed slots.
    for (0..10) |_| {
        const cid = try drv.vtable.open(drv.ctx, ":memory:");
        drv.vtable.close(drv.ctx, cid);
    }
    const before_conn_live = tracker.liveBytes();
    for (0..500) |_| {
        const cid = try drv.vtable.open(drv.ctx, ":memory:");
        drv.vtable.close(drv.ctx, cid);
    }
    const conn_delta = tracker.liveBytes() -| before_conn_live;
    const conn_limit: u64 = 1024;
    try perf.reportBudget(
        "steady-file-sql-conn-reuse",
        conn_delta <= conn_limit,
        "live_delta_bytes",
        conn_delta,
        conn_limit,
        "500 FileSqlDriver open/close cycles (Issue #94)",
    );

    // Part B: 500 steady-state UPDATE + SELECT cycles on a live connection.
    const conn = try drv.vtable.open(drv.ctx, ":memory:");
    defer drv.vtable.close(drv.ctx, conn);
    _ = try drv.vtable.execute(drv.ctx, conn, "CREATE TABLE kv (k INTEGER PRIMARY KEY, v TEXT)", &.{});
    _ = try drv.vtable.execute(drv.ctx, conn, "INSERT INTO kv (k, v) VALUES (1, 'init')", &.{});

    for (0..10) |_| {
        _ = try drv.vtable.execute(drv.ctx, conn, "UPDATE kv SET v = ? WHERE k = 1", &.{.{ .text = "warm" }});
        const rs = try drv.vtable.select(drv.ctx, conn, testing.allocator, "SELECT v FROM kv WHERE k = 1", &.{});
        rs.deinit(testing.allocator);
    }
    const before_dml_live = tracker.liveBytes();
    for (0..500) |_| {
        _ = try drv.vtable.execute(drv.ctx, conn, "UPDATE kv SET v = ? WHERE k = 1", &.{.{ .text = "steady" }});
        const rs = try drv.vtable.select(drv.ctx, conn, testing.allocator, "SELECT v FROM kv WHERE k = 1", &.{});
        rs.deinit(testing.allocator);
    }
    const dml_delta = tracker.liveBytes() -| before_dml_live;
    const dml_limit: u64 = 1024;
    try perf.reportBudget(
        "steady-file-sql-dml",
        dml_delta <= dml_limit,
        "live_delta_bytes",
        dml_delta,
        dml_limit,
        "500 FileSqlDriver UPDATE+SELECT cycles",
    );
}
