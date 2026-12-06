//! Boundary-size & idle-wakeup guardrails (`M6-31`, Issue #88).
//!
//! 1. 64B `Range` on a 1 MiB `asset://` file must read/allocate `< 4 KiB` (not the whole 1 MiB).
//! 2. 128 KiB `check_server` protocol payload must succeed (exceeds legacy 64 KiB fixed `in_buf`).
//! 3. 1,000-row `FileSqlDriver` `UPDATE` (with `INTEGER PRIMARY KEY`) meets `<= 25 ms` latency budget.
//! 4. `cli.incremental.Graph.build` ignores `@import(...)` inside string literals.
//! 5. Idle window `step(.blocking)` wakes `<= 1` time over 2 s (`HeadlessMock` live check;
//!    3-OS native backend idle timers are verified by `tests/perf/run.py`).

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const tauri = @import("zts_tauri");
const webview = @import("zts_webview");
const cli = @import("zts_cli");

const perf = @import("perf_alloc.zig");
const TrackingAllocator = perf.TrackingAllocator;

test "M6-31 perf: 64B Range on 1 MiB asset:// file reads < 4 KiB" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const one_mib = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(one_mib);
    for (one_mib, 0..) |*b, idx| b.* = @intCast(idx & 0xff);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "blob.bin", .data = one_mib });

    const root_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_dir);

    const Dummy = struct {
        pub fn noop() void {}
    };
    const S = rpc.Schema(.{ .root = Dummy });
    var rpc_router = S.bind(.{});

    var tracker = TrackingAllocator.init(testing.allocator);
    const router = tauri.ProtocolRouter.init(
        tracker.allocator(),
        testing.io,
        .{
            .invoke_key = "perf-key",
            .asset_root_dir = root_dir,
            .asset_allow_globs = &.{"*"},
        },
        rpc_router.handler(),
    );

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const wid = try rec.host().createWindow(.{ .title = "range" });

    tracker.resetWindow();
    const headers = [_]tauri.HeaderPair{
        .{ .name = "Range", .value = "bytes=0-63" },
    };
    var resp = router.handleRequest(rec.host(), .{
        .window_id = wid,
        .method = "GET",
        .uri = "asset://localhost/blob.bin",
        .headers = &headers,
    });
    defer resp.body.deinit();

    try testing.expectEqual(@as(u16, 206), resp.status_code);
    try testing.expectEqual(@as(usize, 64), resp.body.slice().len);

    const peak = tracker.peakBytes();
    const limit_bytes: u64 = 4096;
    try perf.reportBudget(
        "boundary-range-read-amplification",
        peak < limit_bytes,
        "peak_alloc_bytes",
        peak,
        limit_bytes,
        "64B Range on 1 MiB file via ProtocolRouter (Issue #90)",
    );
}

test "M6-31 perf: 128 KiB check_server payload succeeds" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    const res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{
            perf.perf_options.check_server_probe_path,
            dir_path,
            perf.perf_options.fake_zig_path,
        },
    });
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);

    const succeeded = res.term == .exited and res.term.exited == 0;

    try perf.reportBudget(
        "boundary-check-server-128k",
        succeeded,
        "succeeded",
        @intFromBool(succeeded),
        1,
        "128 KiB file_system_inputs message through check_server.Server (Issue #98)",
    );
}

test "M6-31 perf: 1000-row FileSqlDriver UPDATE meets latency budget" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var engine = tauri.sql.FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer engine.deinit();
    const drv = engine.driver();

    const conn = try drv.vtable.open(drv.ctx, ":memory:");
    defer drv.vtable.close(drv.ctx, conn);

    _ = try drv.vtable.execute(drv.ctx, conn, "CREATE TABLE items (id INTEGER PRIMARY KEY, val INTEGER)", &.{});

    // Seed 1,000 rows in 10 batches of 100 so setup stays fast.
    var sql_buf: std.ArrayList(u8) = .empty;
    defer sql_buf.deinit(testing.allocator);
    for (0..10) |batch| {
        sql_buf.clearRetainingCapacity();
        try sql_buf.appendSlice(testing.allocator, "INSERT INTO items (id, val) VALUES ");
        for (0..100) |off| {
            if (off > 0) try sql_buf.appendSlice(testing.allocator, ",");
            const id = batch * 100 + off + 1;
            var row_buf: [32]u8 = undefined;
            const frag = std.fmt.bufPrint(&row_buf, "({d},0)", .{id}) catch unreachable;
            try sql_buf.appendSlice(testing.allocator, frag);
        }
        _ = try drv.vtable.execute(drv.ctx, conn, sql_buf.items, &.{});
    }

    const start = Io.Clock.Timestamp.now(testing.io, .awake);
    const res = try drv.vtable.execute(drv.ctx, conn, "UPDATE items SET val = 42", &.{});
    const elapsed_ns = start.untilNow(testing.io).raw.nanoseconds;
    const elapsed_ms: u64 = @intCast(@divTrunc(@max(elapsed_ns, 0), std.time.ns_per_ms));

    try testing.expectEqual(@as(i53, 1000), res.rows_affected);

    const budget_ms: u64 = 25;
    try perf.reportBudget(
        "boundary-file-sql-1000-row-update",
        elapsed_ms <= budget_ms,
        "elapsed_ms",
        elapsed_ms,
        budget_ms,
        "1000-row UPDATE on INTEGER PRIMARY KEY table (Issue #94)",
    );
}

test "M6-31 perf: incremental Graph ignores @import inside string literals" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/main.zig",
        .data =
        \\pub fn main() void {
        \\    const example = "see @import(\"nonexistent_ghost.zig\")";
        \\    const multiline =
        \\        \\@import("also_ghost.zig")
        \\    ;
        \\    _ = example;
        \\    _ = multiline;
        \\}
        \\
        ,
    });

    const project_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(project_dir);

    var graph = try cli.incremental.Graph.build(testing.allocator, testing.io, project_dir, "src/main.zig");
    defer graph.deinit();

    const ok = graph.complete and graph.files.count() == 1;
    try perf.reportBudget(
        "boundary-incremental-string-import",
        ok,
        "complete",
        @intFromBool(ok),
        1,
        "ImportScanner must ignore @import in string literals (Issue #98)",
    );
}

test "M6-31 perf: idle window wakes <= 1 time over 2 s (HeadlessMock)" {
    var mock = webview.HeadlessMock.init(testing.allocator, testing.io);
    defer mock.deinit();

    _ = try mock.createWindow(.{ .title = "idle-perf" });

    const idle_ms: u64 = perf.perf_options.idle_window_ms;
    const Sleeper = struct {
        fn run(m: *webview.HeadlessMock, io: Io, ms: u64) void {
            io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
            m.requestQuit();
        }
    };

    const start = Io.Clock.Timestamp.now(testing.io, .awake);
    const thread = try std.Thread.spawn(.{}, Sleeper.run, .{ &mock, testing.io, idle_ms });
    var wakeups: u64 = 0;
    while (mock.step(.blocking)) {
        wakeups += 1;
        if (wakeups > 100) {
            mock.requestQuit();
            break;
        }
    }
    thread.join();

    const elapsed_ns = start.untilNow(testing.io).raw.nanoseconds;
    const elapsed_ms: u64 = @intCast(@divTrunc(@max(elapsed_ns, 0), std.time.ns_per_ms));
    const min_expected_ms = (idle_ms * 8) / 10;
    const ok = wakeups <= 1 and elapsed_ms >= min_expected_ms;

    try perf.reportBudget(
        "idle-wakeup-headless-mock",
        ok,
        "wakeups",
        wakeups,
        1,
        "HeadlessMock blocking step over 2 s idle window",
    );
    try testing.expect(ok);
}
