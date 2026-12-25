//! C ABI round-trip and error-path ownership tests.

const std = @import("std");
const testing = std.testing;
const root = @import("mod.zig");
const types = @import("types.zig");
const c_api = @import("c_api.zig");

test "C ABI (`zts_webview_*`) executes full engine, window, scheme & zero-copy destructor callback roundtrip" {
    var eng: ?*c_api.CEngineHandle = null;
    try testing.expectEqual(c_api.ZTS_WEBVIEW_OK, c_api.zts_webview_engine_create(1, &eng));
    defer c_api.zts_webview_engine_destroy(eng);

    const CState = struct {
        eng: *c_api.CEngineHandle,
        released_bytes: usize = 0,

        fn onRelease(ctx_ptr: ?*anyopaque, _: [*]const u8, len: usize) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            st.released_bytes += len;
        }

        fn onScheme(ud: ?*anyopaque, view: *const c_api.CSchemeRequestView) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            const reply = "C-ABI-PONG";
            _ = c_api.zts_webview_complete_request(
                st.eng,
                view.request_id,
                200,
                "text/plain",
                null,
                0,
                reply.ptr,
                reply.len,
                onRelease,
                st,
            );
        }
    };

    var st: CState = .{ .eng = eng.? };
    try testing.expectEqual(c_api.ZTS_WEBVIEW_OK, c_api.zts_webview_register_scheme(eng, "asset", CState.onScheme, &st));

    var win_id: u64 = 0;
    const desc: c_api.CWindowDesc = .{ .title = "C Host Window", .width = 1024, .height = 768 };
    try testing.expectEqual(c_api.ZTS_WEBVIEW_OK, c_api.zts_webview_window_create(eng, &desc, &win_id));
    try testing.expect(win_id != 0);

    try testing.expectEqual(c_api.ZTS_WEBVIEW_OK, c_api.zts_webview_window_set_title(eng, win_id, "Renamed C Window"));
    try testing.expectEqual(c_api.ZTS_WEBVIEW_OK, c_api.zts_webview_eval_js(eng, win_id, "window.ok = 1;"));

    _ = try eng.?.engine.headless_mock.simulateSchemeRequest(
        try types.WindowId.fromU53(@intCast(win_id)),
        "GET",
        "asset://localhost/logo.bin",
        &.{},
        "",
    );
    try testing.expect(c_api.zts_webview_step(eng, 1));
    try testing.expectEqual(@as(usize, 10), st.released_bytes);

    c_api.zts_webview_request_quit(eng);
    try testing.expect(!c_api.zts_webview_step(eng, 0));
}

test "P1 regression: zts_webview_complete_request releases body exactly once on every OOM error path" {
    const ReleaseTracker = struct {
        calls: usize = 0,
        fn onRelease(ctx: ?*anyopaque, _: [*]const u8, _: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
        }
    };

    const req_id = try types.RequestId.fromU53((1 << 24) | 0);
    const hdr = c_api.CHeader{
        .name = "x-a",
        .name_len = 3,
        .value = "1",
        .value_len = 1,
    };
    const payload = "oom-body";

    // Sweep `step` so every allocation inside `zts_webview_complete_request` (`hdr_buf.append`,
    // `cloneFrom`, AND `CompletionQueue.push`) is forced to fail with OOM.
    var step: usize = 0;
    while (step < 12) : (step += 1) {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        var handle = c_api.CEngineHandle{
            .allocator = fa.allocator(),
            .io_threaded = std.Io.Threaded.init(testing.allocator, .{}),
            .engine = undefined,
        };
        defer handle.io_threaded.deinit();
        handle.engine = try root.Engine.init(fa.allocator(), handle.io_threaded.io(), .headless_mock);
        defer {
            fa.fail_index = std.math.maxInt(usize);
            handle.engine.deinit();
        }

        // Arm OOM starting from the first allocation performed inside `zts_webview_complete_request`.
        fa.fail_index = fa.alloc_index + step;

        var tracker = ReleaseTracker{};
        const rc = c_api.zts_webview_complete_request(
            &handle,
            req_id.toU53(),
            200,
            "text/plain",
            @ptrCast(&hdr),
            1,
            payload.ptr,
            payload.len,
            ReleaseTracker.onRelease,
            &tracker,
        );
        fa.fail_index = std.math.maxInt(usize);

        if (rc == c_api.ZTS_WEBVIEW_OK) {
            try testing.expectEqual(@as(usize, 0), tracker.calls);
            handle.engine.deinit();
            // Re-init empty engine so defer handle.engine.deinit() is safe.
            handle.engine = try root.Engine.init(testing.allocator, handle.io_threaded.io(), .headless_mock);
            try testing.expectEqual(@as(usize, 1), tracker.calls);
            break;
        } else {
            try testing.expectEqual(c_api.ZTS_WEBVIEW_ERR_OUT_OF_MEMORY, rc);
            // Body MUST have been released exactly once on error (neither leaked nor double-freed).
            try testing.expectEqual(@as(usize, 1), tracker.calls);
        }
    }
    try testing.expect(step > 0 and step < 12);
}

test "CSchemeThunk.invoke stack-buffers <=32 headers with zero allocs and spills >32 headers to heap" {
    const CaptureCtx = struct {
        seen_count: usize = 0,
        last_name_ok: bool = false,
        first_name_ok: bool = false,

        fn onScheme(ud: ?*anyopaque, view: *const c_api.CSchemeRequestView) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.seen_count = view.headers_len;
            self.first_name_ok = false;
            self.last_name_ok = false;
            if (view.headers) |ptr| {
                if (view.headers_len > 0) {
                    const first = ptr[0];
                    if (first.name) |n| {
                        self.first_name_ok = std.mem.eql(u8, n[0..first.name_len], "x-hdr-0");
                    }
                    const last = ptr[view.headers_len - 1];
                    if (last.name) |n| {
                        self.last_name_ok = (view.headers_len == 32 and std.mem.eql(u8, n[0..last.name_len], "x-hdr-31")) or
                            (view.headers_len == 40 and std.mem.eql(u8, n[0..last.name_len], "x-hdr-39"));
                    }
                }
            }
        }
    };

    var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var handle = c_api.CEngineHandle{
        .allocator = fa.allocator(),
        .io_threaded = std.Io.Threaded.init(testing.allocator, .{}),
        .engine = undefined,
    };
    defer handle.io_threaded.deinit();
    defer {
        fa.fail_index = std.math.maxInt(usize);
        for (handle.scheme_thunks.items) |t| fa.allocator().destroy(t);
        handle.scheme_thunks.deinit(fa.allocator());
    }
    handle.engine = try root.Engine.init(testing.allocator, handle.io_threaded.io(), .headless_mock);
    defer handle.engine.deinit();

    var ctx: CaptureCtx = .{};
    try testing.expectEqual(c_api.ZTS_WEBVIEW_OK, c_api.zts_webview_register_scheme(&handle, "asset", CaptureCtx.onScheme, &ctx));
    const win_id = try handle.engine.createWindow(.{});

    var name_bufs: [40][16]u8 = undefined;
    var hdrs: [40]types.HeaderPair = undefined;
    for (&hdrs, 0..) |*h, i| {
        const name = try std.fmt.bufPrint(&name_bufs[i], "x-hdr-{d}", .{i});
        h.* = .{ .name = name, .value = "v" };
    }

    // 1. Exactly 32 headers: strictly zero allocations inside CSchemeThunk.invoke.
    const allocs_before_32 = fa.alloc_index;
    fa.fail_index = allocs_before_32;
    _ = try handle.engine.headless_mock.simulateSchemeRequest(win_id, "GET", "asset://localhost/s32", hdrs[0..32], "");
    try testing.expect(handle.engine.step(.poll));
    try testing.expectEqual(allocs_before_32, fa.alloc_index);
    try testing.expectEqual(@as(usize, 32), ctx.seen_count);
    try testing.expect(ctx.first_name_ok);
    try testing.expect(ctx.last_name_ok);

    // 2. 40 headers with OOM: gracefully falls back to first 32 stack-buffered headers.
    _ = try handle.engine.headless_mock.simulateSchemeRequest(win_id, "GET", "asset://localhost/s40oom", &hdrs, "");
    try testing.expect(handle.engine.step(.poll));
    try testing.expectEqual(@as(usize, 32), ctx.seen_count);
    try testing.expect(ctx.first_name_ok);
    try testing.expect(ctx.last_name_ok);

    // 3. 40 headers with allocator available: spills to heap, forwards all 40, frees cleanly.
    fa.fail_index = std.math.maxInt(usize);
    const allocs_before_40 = fa.alloc_index;
    _ = try handle.engine.headless_mock.simulateSchemeRequest(win_id, "GET", "asset://localhost/s40", &hdrs, "");
    try testing.expect(handle.engine.step(.poll));
    try testing.expect(fa.alloc_index > allocs_before_40);
    try testing.expectEqual(@as(usize, 40), ctx.seen_count);
    try testing.expect(ctx.first_name_ok);
    try testing.expect(ctx.last_name_ok);
}
