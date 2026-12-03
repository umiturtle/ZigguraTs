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
