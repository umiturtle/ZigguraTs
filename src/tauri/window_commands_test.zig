//! Behaviour tests of `plugin:window|*` through `zts_rpc.Schema` and `core.RecordingHost`.

const std = @import("std");
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const monitor = @import("monitor.zig");
const window = @import("window.zig");

const Commands = window.Commands;
const WindowRegistry = window.WindowRegistry;
const constraintBounds = window.constraintBounds;
const Theme = window.Theme;

test "plugin:window handles Tauri Size external tagging, HiDPI scaling, drag & double-click maximize" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win_id = try rec.host().createWindow(.{ .label = "main", .title = "Init", .size = .wh(800, 600) });

    var reg = WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    try reg.registerWindow(win_id, .{ .label = "main", .title = "Init", .size = .wh(800, 600) });
    reg.entries.items[0].scale_factor = 2.0; // Simulate 2x Retina / 200% HiDPI display!

    const S = rpc.Schema(.{ .window = Commands });
    var router = S.bind(.{ .window = &reg });
    const h = router.handler();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var call_ctx: core.CallContext = .{ .host = rec.host(), .window_id = win_id };
    var ctx = rpc.Ctx.init(testing.io, arena.allocator()).withEnv(&call_ctx);

    // Physical 2560x1440 at 2.0x scale -> 1280x720 LogicalSize on Host!
    var r1 = h.dispatch(
        arena.allocator(),
        &ctx,
        "plugin:window|set_size",
        "{\"label\":\"main\",\"value\":{\"Physical\":{\"width\":2560,\"height\":1440}}}",
    );
    defer r1.deinit();
    try testing.expectEqual(core.IpcStatus.ok, r1.status);
    try testing.expectEqual(@as(f64, 1280.0), reg.entries.items[0].size.width.v);
    try testing.expectEqual(@as(f64, 720.0), reg.entries.items[0].size.height.v);

    // Drag & double-click internal_toggle_maximize
    var r2 = h.dispatch(arena.allocator(), &ctx, "plugin:window|start_dragging", "{}");
    defer r2.deinit();
    var r3 = h.dispatch(arena.allocator(), &ctx, "plugin:window|internal_toggle_maximize", "{}");
    defer r3.deinit();
    try testing.expect(reg.entries.items[0].maximized);
}

test "M6-14: get_all_windows answers [] with zero windows instead of a fabricated main" {
    var reg = WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    const labels = try Commands.get_all_windows(&ctx, &reg);
    try testing.expectEqual(@as(usize, 0), labels.len);
}

test "M6-14: available_monitors without a MonitorRegistry is MonitorsUnavailable, not OOM" {
    var reg = WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    try testing.expectError(error.MonitorsUnavailable, Commands.available_monitors(&ctx, &reg));
}

test "M6-14: set_size_constraints clears sides passed as null" {
    const Rec = struct {
        min: ?core.LogicalSize = .wh(1, 1),
        max: ?core.LogicalSize = .wh(2, 2),
        min_calls: usize = 0,
        max_calls: usize = 0,
        fn setMin(ud: ?*anyopaque, _: core.WindowId, size: ?core.LogicalSize) core.HostError!void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.min = size;
            self.min_calls += 1;
        }
        fn setMax(ud: ?*anyopaque, _: core.WindowId, size: ?core.LogicalSize) core.HostError!void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.max = size;
            self.max_calls += 1;
        }
        const vtable: core.Host.VTable = .{ .setWindowMinSize = setMin, .setWindowMaxSize = setMax };
    };
    var rec: Rec = .{};
    const host: core.Host = .{ .userdata = &rec, .vtable = &Rec.vtable };

    var reg = WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    var minter = core.RecordingHost.init(testing.allocator);
    defer minter.deinit();
    const win_id = try minter.host().createWindow(.{ .label = "main" });
    try reg.registerWindow(win_id, .{ .label = "main" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var call_ctx: core.CallContext = .{ .host = host, .window_id = win_id };
    var ctx = rpc.Ctx.init(testing.io, arena.allocator()).withEnv(&call_ctx);

    try Commands.set_size_constraints(&ctx, &reg, .{ .value = .{ .min_width = 300, .max_height = 900 } });
    try testing.expectEqual(@as(f64, 300), rec.min.?.width.v);
    try testing.expectEqual(@as(f64, 0), rec.min.?.height.v);
    try testing.expectEqual(@as(f64, 16384), rec.max.?.width.v);
    try testing.expectEqual(@as(f64, 900), rec.max.?.height.v);

    // Explicit nulls clear both sides on the host.
    try Commands.set_size_constraints(&ctx, &reg, .{ .value = .{} });
    try testing.expect(rec.min == null);
    try testing.expect(rec.max == null);
    try testing.expectEqual(@as(usize, 2), rec.min_calls);
    try testing.expectEqual(@as(usize, 2), rec.max_calls);

    const bounds = constraintBounds(.{ .max_width = 500 });
    try testing.expect(bounds.min == null);
    try testing.expectEqual(@as(f64, 500), bounds.max.?.width.v);
}

test "M5-22 ②: all 19 applyExtras setters push a complete snapshot through core.Host" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win_id = try rec.host().createWindow(.{ .label = "main" });

    var reg = WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    try reg.registerWindow(win_id, .{ .label = "main" });

    const S = rpc.Schema(.{ .window = Commands });
    var router = S.bind(.{ .window = &reg });
    const h = router.handler();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var call_ctx: core.CallContext = .{ .host = rec.host(), .window_id = win_id };
    var ctx = rpc.Ctx.init(testing.io, arena.allocator()).withEnv(&call_ctx);

    const calls = [_][2][]const u8{
        .{ "plugin:window|set_theme", "{\"label\":\"main\",\"value\":\"dark\"}" },
        .{ "plugin:window|set_skip_taskbar", "{\"label\":\"main\",\"value\":true}" },
        .{ "plugin:window|set_progress_bar", "{\"label\":\"main\",\"status\":\"normal\",\"progress\":42}" },
        .{ "plugin:window|set_badge_count", "{\"label\":\"main\",\"value\":7}" },
        .{ "plugin:window|set_cursor_icon", "{\"label\":\"main\",\"value\":\"hand\"}" },
        .{ "plugin:window|set_cursor_position", "{\"label\":\"main\",\"x\":11,\"y\":22}" },
        .{ "plugin:window|set_cursor_grab", "{\"label\":\"main\",\"value\":true}" },
        .{ "plugin:window|set_cursor_visible", "{\"label\":\"main\",\"value\":false}" },
        .{ "plugin:window|set_ignore_cursor_events", "{\"label\":\"main\",\"value\":true}" },
        .{ "plugin:window|center", "{\"label\":\"main\"}" },
        .{ "plugin:window|request_user_attention", "{\"label\":\"main\",\"value\":\"critical\"}" },
        .{ "plugin:window|set_content_protected", "{\"label\":\"main\",\"value\":true}" },
        .{ "plugin:window|set_visible_on_all_workspaces", "{\"label\":\"main\",\"value\":true}" },
        .{ "plugin:window|set_shadow", "{\"label\":\"main\",\"value\":false}" },
        .{ "plugin:window|set_effects", "{\"label\":\"main\",\"value\":\"mica\"}" },
        .{ "plugin:window|set_background_color", "{\"label\":\"main\",\"r\":10,\"g\":20,\"b\":30,\"a\":255}" },
        .{ "plugin:window|set_icon", "{\"label\":\"main\",\"value\":\"icon.png\"}" },
        .{ "plugin:window|set_always_on_bottom", "{\"label\":\"main\",\"value\":true}" },
        .{ "plugin:window|set_enabled", "{\"label\":\"main\",\"value\":false}" },
    };

    for (calls, 0..) |c, i| {
        var r = h.dispatch(arena.allocator(), &ctx, c[0], c[1]);
        defer r.deinit();
        try testing.expectEqual(core.IpcStatus.ok, r.status);
        // EVERY setter reaches the host exactly once — previously this was a registry-only write.
        try testing.expectEqual(@as(usize, i + 1), rec.extras_log.items.len);
        try testing.expectEqual(win_id, rec.extras_log.items[i].win);
    }

    const last = rec.extras_log.items[calls.len - 1].extras;
    try testing.expectEqual(Theme.dark, last.theme);
    try testing.expectEqual(true, last.skip_taskbar);
    try testing.expectEqual(@as(?u8, 42), last.progress_value);
    try testing.expectEqual(@as(?u32, 7), last.badge_count);
    try testing.expectEqual(@as(i32, 11), last.cursor_x);
    try testing.expectEqual(@as(i32, 22), last.cursor_y);
    try testing.expectEqual(true, last.centered);
    try testing.expectEqual(true, last.content_protected);
    try testing.expectEqual(true, last.visible_on_all_workspaces);
    try testing.expectEqual(false, last.shadow);
    try testing.expectEqual(@as(u8, 10), last.bg_r);
    try testing.expectEqual(true, last.bg_set);
    try testing.expectEqual(true, last.always_on_bottom);
    try testing.expectEqual(false, last.enabled);
}

test "creation-time extras survive the full-snapshot applyExtras path" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win_id = try rec.host().createWindow(.{ .label = "main" });

    var reg = WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    try reg.registerWindow(win_id, .{
        .label = "main",
        .theme = .dark,
        .skip_taskbar = true,
        .content_protected = true,
        .visible_on_all_workspaces = true,
        .always_on_bottom = true,
    });

    const S = rpc.Schema(.{ .window = Commands });
    var router = S.bind(.{ .window = &reg });
    const h = router.handler();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var call_ctx: core.CallContext = .{ .host = rec.host(), .window_id = win_id };
    var ctx = rpc.Ctx.init(testing.io, arena.allocator()).withEnv(&call_ctx);

    var r = h.dispatch(arena.allocator(), &ctx, "plugin:window|set_ignore_cursor_events", "{\"label\":\"main\",\"value\":true}");
    defer r.deinit();
    try testing.expectEqual(core.IpcStatus.ok, r.status);
    try testing.expectEqual(@as(usize, 1), rec.extras_log.items.len);

    const sent = rec.extras_log.items[0].extras;
    try testing.expectEqual(Theme.dark, sent.theme);
    try testing.expectEqual(true, sent.skip_taskbar);
    try testing.expectEqual(true, sent.content_protected);
    try testing.expectEqual(true, sent.visible_on_all_workspaces);
    try testing.expectEqual(true, sent.always_on_bottom);
    try testing.expectEqual(true, sent.ignore_cursor_events);
}

test "P0/P1 regression: unknown label rejects without mutating main; theme, is_enabled and current_monitor stay in sync" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const main_id = try rec.host().createWindow(.{ .label = "main", .title = "Main Window" });

    var reg = WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    try reg.registerWindow(main_id, .{ .label = "main", .title = "Main Window", .theme = .system });

    var monitors = try monitor.MonitorRegistry.init(testing.allocator, testing.io);
    defer monitors.deinit();
    reg.monitors = &monitors;

    const S = rpc.Schema(.{ .window = Commands });
    var router = S.bind(.{ .window = &reg });
    const h = router.handler();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var call_ctx: core.CallContext = .{ .host = rec.host(), .window_id = main_id };
    var ctx = rpc.Ctx.init(testing.io, arena.allocator()).withEnv(&call_ctx);

    // 1. Unknown explicit label MUST fail with UnknownWindowLabel and NEVER mutate or close "main"!
    {
        var r_title = h.dispatch(testing.allocator, &ctx, "plugin:window|set_title", "{\"label\":\"ghost\",\"value\":\"Hacked\"}");
        defer r_title.deinit();
        try testing.expectEqual(core.IpcStatus.err, r_title.status);
        try testing.expect(std.mem.indexOf(u8, r_title.body.slice(), "UnknownWindowLabel") != null);
        try testing.expectEqualStrings("Main Window", reg.entries.items[0].title);
        try testing.expectEqualStrings("Main Window", rec.windows.get(main_id).?.title);
    }
    {
        var r_close = h.dispatch(testing.allocator, &ctx, "plugin:window|close", "{\"label\":\"ghost\"}");
        defer r_close.deinit();
        try testing.expectEqual(core.IpcStatus.err, r_close.status);
        try testing.expect(std.mem.indexOf(u8, r_close.body.slice(), "UnknownWindowLabel") != null);
        // "main" must still be open in the host!
        try testing.expect(rec.windows.get(main_id) != null);
    }

    // 2. Omitting `label` (`label == null`) still targets the caller's window ("main").
    {
        var r_ok = h.dispatch(testing.allocator, &ctx, "plugin:window|set_title", "{\"value\":\"Updated Main\"}");
        defer r_ok.deinit();
        try testing.expectEqual(core.IpcStatus.ok, r_ok.status);
        try testing.expectEqualStrings("Updated Main", reg.entries.items[0].title);
    }

    // 3. `set_theme` -> `theme` and `set_enabled` -> `is_enabled` reflect updated extras state.
    {
        var r_set = h.dispatch(testing.allocator, &ctx, "plugin:window|set_theme", "{\"label\":\"main\",\"value\":\"light\"}");
        defer r_set.deinit();
        try testing.expectEqual(core.IpcStatus.ok, r_set.status);

        var r_get = h.dispatch(testing.allocator, &ctx, "plugin:window|theme", "{\"label\":\"main\"}");
        defer r_get.deinit();
        try testing.expectEqual(core.IpcStatus.ok, r_get.status);
        try testing.expectEqualStrings("\"light\"", r_get.body.slice());
    }
    {
        var r_set = h.dispatch(testing.allocator, &ctx, "plugin:window|set_enabled", "{\"label\":\"main\",\"value\":false}");
        defer r_set.deinit();
        try testing.expectEqual(core.IpcStatus.ok, r_set.status);

        var r_get = h.dispatch(testing.allocator, &ctx, "plugin:window|is_enabled", "{\"label\":\"main\"}");
        defer r_get.deinit();
        try testing.expectEqual(core.IpcStatus.ok, r_get.status);
        try testing.expectEqualStrings("false", r_get.body.slice());
    }

    // 4. `current_monitor` runs cleanly under mutex lock.
    {
        var r_mon = h.dispatch(testing.allocator, &ctx, "plugin:window|current_monitor", "{\"label\":\"main\"}");
        defer r_mon.deinit();
        try testing.expectEqual(core.IpcStatus.ok, r_mon.status);
        try testing.expect(std.mem.indexOf(u8, r_mon.body.slice(), "default") != null);
    }
}
