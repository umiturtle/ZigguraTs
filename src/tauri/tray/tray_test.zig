//! Tray RPC contracts, owned-option lifecycle, error handling, and scoped menu refresh tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const ResourceTable = @import("../resources.zig").ResourceTable;
const menu = @import("../menu/mod.zig");
const tray = @import("mod.zig");
const Commands = tray.Commands;
const TrayState = tray.TrayState;
const TrayEvent = tray.TrayEvent;
const Mock = tray.Mock;

const TestSchema = rpc.Schema(.{
    .menu = menu.Commands,
    .tray = Commands,
    .resources = @import("../resources.zig").Commands,
});

const Fixture = struct {
    resources: ResourceTable,
    menu_mock: menu.Mock,
    menu_state: menu.MenuState,
    mock: Mock,
    state: TrayState,
    host: core.RecordingHost,
    window: core.WindowId,
    arena: std.heap.ArenaAllocator,

    fn create() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.resources = ResourceTable.init(testing.allocator, testing.io);
        self.menu_mock = menu.Mock.init(testing.allocator);
        self.menu_state = menu.MenuState.init(testing.allocator, testing.io, &self.resources)
            .withBackend(self.menu_mock.backend());
        self.mock = Mock.init(testing.allocator);
        self.state = TrayState.init(testing.allocator, testing.io, &self.resources, &self.menu_state)
            .withBackend(self.mock.backend());
        self.host = core.RecordingHost.init(testing.allocator);
        self.window = try self.host.host().createWindow(.{ .title = "tray" });
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.resources.deinit();
        self.state.deinit();
        self.mock.deinit();
        self.menu_state.deinit();
        self.menu_mock.deinit();
        self.host.deinit();
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    fn invoke(self: *Fixture, command: []const u8, payload: []const u8) !core.OutgoingResponse {
        _ = self.arena.reset(.retain_capacity);
        var router = TestSchema.bind(.{
            .menu = &self.menu_state,
            .tray = &self.state,
            .resources = &self.resources,
        });
        var handler = router.handler();
        var call_ctx = core.CallContext{ .host = self.host.host(), .window_id = self.window };
        var ctx = rpc.Ctx.init(testing.io, self.arena.allocator()).withEnv(&call_ctx);
        return handler.dispatch(testing.allocator, &ctx, command, payload);
    }

    fn body(self: *Fixture, command: []const u8, payload: []const u8) ![]u8 {
        var resp = try self.invoke(command, payload);
        defer resp.deinit();
        if (resp.status != .ok) std.debug.print("\n[tray] {d} {s}\n", .{ resp.http_code, resp.body.slice() });
        try testing.expectEqual(core.IpcStatus.ok, resp.status);
        return testing.allocator.dupe(u8, resp.body.slice());
    }

    fn createMenu(self: *Fixture, payload: []const u8) !u53 {
        const menu_body = try self.body("plugin:menu|new", payload);
        defer testing.allocator.free(menu_body);
        var parsed = try std.json.parseFromSlice([2]std.json.Value, testing.allocator, menu_body, .{});
        defer parsed.deinit();
        return @intCast(parsed.value[0].integer);
    }

    fn createTray(self: *Fixture, payload: []const u8) !u53 {
        const created = try self.body("plugin:tray|new", payload);
        defer testing.allocator.free(created);
        var parsed = try std.json.parseFromSlice([2]std.json.Value, testing.allocator, created, .{});
        defer parsed.deinit();
        return @intCast(parsed.value[0].integer);
    }
};

fn allocJson(comptime fmt: []const u8, args: anytype) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, fmt, args);
}

test "plugin:tray|new records the tray, resolves its rid by id and forwards the menu snapshot" {
    var f = try Fixture.create();
    defer f.destroy();

    const menu_rid = try f.createMenu(
        "{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"Show\",\"id\":\"show\"},{\"text\":\"Quit\",\"id\":\"quit\"}]}}",
    );

    const new_payload = try allocJson("{{\"options\":{{\"id\":\"main\",\"tooltip\":\"Z-Ts\",\"menu\":[{d},\"Menu\"]}},\"handler\":\"__CHANNEL__:77\"}}", .{menu_rid});
    defer testing.allocator.free(new_payload);
    const created = try f.body("plugin:tray|new", new_payload);
    defer testing.allocator.free(created);

    const call = f.mock.lastCall().?;
    try testing.expectEqualStrings("main", call.id);
    try testing.expectEqualStrings("Z-Ts", call.tooltip.?);
    try testing.expectEqual(@as(usize, 2), call.menu_ids.len);
    try testing.expectEqualStrings("show", call.menu_ids[0]);

    const rid_body = try f.body("plugin:tray|get_by_id", "{\"id\":\"main\"}");
    defer testing.allocator.free(rid_body);
    var created_parsed = try std.json.parseFromSlice([2]std.json.Value, testing.allocator, created, .{});
    defer created_parsed.deinit();
    const created_rid = try allocJson("{d}", .{created_parsed.value[0].integer});
    defer testing.allocator.free(created_rid);
    try testing.expectEqualStrings(created_rid, rid_body);

    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    f.state.emit(scratch.allocator(), TrayEvent.click("main", 10, 20, "Left", "Up"));
    try testing.expectEqual(@as(usize, 1), f.host.eval_log.items.len);
    try testing.expect(std.mem.indexOf(u8, f.host.eval_log.items[0], "\"type\":\"Click\"") != null);
    try testing.expect(std.mem.indexOf(u8, f.host.eval_log.items[0], "\"position\":{\"x\":10") != null);
    try testing.expect(std.mem.indexOf(u8, f.host.eval_log.items[0], "\"buttonState\":\"Up\"") != null);

    const removed = try f.body("plugin:tray|remove_by_id", "{\"id\":\"main\"}");
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings("null", removed);
    try testing.expectEqual(Mock.CallKind.remove, f.mock.lastCall().?.kind);

    const gone = try f.body("plugin:tray|get_by_id", "{\"id\":\"main\"}");
    defer testing.allocator.free(gone);
    try testing.expectEqualStrings("null", gone);
}

test "plugin:tray setters update owned options and re-push scoped UpdateMask" {
    var f = try Fixture.create();
    defer f.destroy();

    const rid = try f.createTray("{\"options\":{\"id\":\"t\"}}");

    const set_tooltip = try allocJson("{{\"rid\":{d},\"tooltip\":\"Hello\"}}", .{rid});
    defer testing.allocator.free(set_tooltip);
    const tooltip_body = try f.body("plugin:tray|set_tooltip", set_tooltip);
    defer testing.allocator.free(tooltip_body);
    try testing.expectEqualStrings("Hello", f.mock.lastCall().?.tooltip.?);
    try testing.expect(f.mock.lastCall().?.update_mask.tooltip);
    try testing.expect(!f.mock.lastCall().?.update_mask.menu);
    try testing.expect(!f.mock.lastCall().?.update_mask.icon);

    const set_visible = try allocJson("{{\"rid\":{d},\"visible\":false}}", .{rid});
    defer testing.allocator.free(set_visible);
    const visible_body = try f.body("plugin:tray|set_visible", set_visible);
    defer testing.allocator.free(visible_body);
    try testing.expectEqual(Mock.CallKind.set_visible, f.mock.lastCall().?.kind);
    try testing.expectEqual(false, f.mock.lastCall().?.visible.?);

    var resp = try f.invoke("plugin:tray|set_title", "{\"rid\":999999,\"title\":\"x\"}");
    defer resp.deinit();
    try testing.expectEqual(core.IpcStatus.err, resp.status);
}

test "plugin:tray forwards native interactions into the tray's Channel<TrayEvent>" {
    var f = try Fixture.create();
    defer f.destroy();

    _ = try f.createTray("{\"options\":{\"id\":\"main\",\"tooltip\":\"Z-Ts\"},\"handler\":\"__CHANNEL__:7777\"}");
    try testing.expect(f.mock.emitter != null);
    f.mock.interact(TrayEvent.click("main", 10, 20, "Left", "Up"));

    try testing.expectEqual(@as(usize, 1), f.host.eval_log.items.len);
    const script = f.host.eval_log.items[0];
    try testing.expect(std.mem.indexOf(u8, script, "runCallback(7777,") != null);
    try testing.expect(std.mem.indexOf(u8, script, "\"type\":\"Click\"") != null);
    try testing.expect(std.mem.indexOf(u8, script, "\"position\":{\"x\":10") != null);
}

test "repeated tray option setters free old buffers and deep-copy icons from scratch" {
    var f = try Fixture.create();
    defer f.destroy();

    const rid = try f.createTray("{\"options\":{\"id\":\"t\",\"tooltip\":\"init\",\"title\":\"t0\",\"tempDirPath\":\"/tmp/0\",\"icon\":\"/tmp/i0.png\"}}");

    const seq = [_]struct { tip: []const u8, title: []const u8, dir: []const u8, icon: []const u8 }{
        .{ .tip = "tip-1", .title = "title-1", .dir = "/tmp/1", .icon = "/tmp/i1.png" },
        .{ .tip = "tip-2", .title = "title-2", .dir = "/tmp/2", .icon = "/tmp/i2.png" },
        .{ .tip = "tip-3", .title = "title-3", .dir = "/tmp/3", .icon = "/tmp/i3.png" },
    };
    for (seq) |s| {
        const p1 = try allocJson("{{\"rid\":{d},\"tooltip\":\"{s}\"}}", .{ rid, s.tip });
        defer testing.allocator.free(p1);
        testing.allocator.free(try f.body("plugin:tray|set_tooltip", p1));

        const p2 = try allocJson("{{\"rid\":{d},\"title\":\"{s}\"}}", .{ rid, s.title });
        defer testing.allocator.free(p2);
        testing.allocator.free(try f.body("plugin:tray|set_title", p2));

        const p3 = try allocJson("{{\"rid\":{d},\"path\":\"{s}\"}}", .{ rid, s.dir });
        defer testing.allocator.free(p3);
        testing.allocator.free(try f.body("plugin:tray|set_temp_dir_path", p3));

        const p4 = try allocJson("{{\"rid\":{d},\"icon\":\"{s}\"}}", .{ rid, s.icon });
        defer testing.allocator.free(p4);
        testing.allocator.free(try f.body("plugin:tray|set_icon", p4));

        _ = f.arena.reset(.free_all);
        const rec = f.state.trays.getPtr("t").?;
        try testing.expectEqualStrings(s.tip, rec.options.tooltip.?);
        try testing.expectEqualStrings(s.title, rec.options.title.?);
        try testing.expectEqualStrings(s.dir, rec.options.temp_dir_path.?);
        try testing.expectEqualStrings(s.icon, rec.options.icon.?.image.path);
    }

    const clear_icon = try allocJson("{{\"rid\":{d},\"icon\":null}}", .{rid});
    defer testing.allocator.free(clear_icon);
    testing.allocator.free(try f.body("plugin:tray|set_icon", clear_icon));
    try testing.expect(f.mock.lastCall().?.clear_icon);
    try testing.expect(f.mock.lastCall().?.update_mask.icon);
    try testing.expect(!f.mock.lastCall().?.update_mask.tooltip);
    try testing.expect(f.state.trays.getPtr("t").?.options.icon_buf == null);
}

test "duplicate tray id replaces channel and clears it when handler is omitted" {
    var f = try Fixture.create();
    defer f.destroy();

    _ = try f.createTray("{\"options\":{\"id\":\"dup\"},\"handler\":\"__CHANNEL__:111\"}");
    _ = try f.createTray("{\"options\":{\"id\":\"dup\"},\"handler\":\"__CHANNEL__:222\"}");

    f.mock.interact(TrayEvent.click("dup", 1, 2, "Left", "Down"));
    try testing.expectEqual(@as(usize, 1), f.host.eval_log.items.len);
    try testing.expect(std.mem.indexOf(u8, f.host.eval_log.items[0], "runCallback(222,") != null);

    _ = try f.createTray("{\"options\":{\"id\":\"dup\"}}");
    f.mock.interact(TrayEvent.click("dup", 3, 4, "Left", "Up"));
    try testing.expectEqual(@as(usize, 1), f.host.eval_log.items.len);
}

test "failed backend.create under StubBackend does not double-free or commit tray state" {
    var resources = ResourceTable.init(testing.allocator, testing.io);
    defer resources.deinit();
    var menu_state = menu.MenuState.init(testing.allocator, testing.io, &resources);
    defer menu_state.deinit();
    var tray_state = TrayState.init(testing.allocator, testing.io, &resources, &menu_state);
    defer tray_state.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());

    const err = Commands.new(&ctx, &tray_state, .{ .options = .{ .id = "fail", .tooltip = "boom" } });
    try testing.expectError(error.Unavailable, err);
    try testing.expectEqual(@as(usize, 0), tray_state.trays.count());
}

test "menu mutations trigger scoped tray refresh via observer and clear_menu sets flag" {
    var f = try Fixture.create();
    defer f.destroy();

    const menu_a = try f.createMenu("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"A1\",\"id\":\"a1\"}]}}");
    const menu_b = try f.createMenu("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"B1\",\"id\":\"b1\"}]}}");
    const items_a_body = try allocJson("{{\"rid\":{d},\"kind\":\"Menu\"}}", .{menu_a});
    defer testing.allocator.free(items_a_body);
    const listed_a = try f.body("plugin:menu|items", items_a_body);
    defer testing.allocator.free(listed_a);
    var parsed_a = try std.json.parseFromSlice([]const [3]std.json.Value, testing.allocator, listed_a, .{});
    defer parsed_a.deinit();
    const item_a_rid: u53 = @intCast(parsed_a.value[0][0].integer);

    const new_a = try allocJson("{{\"options\":{{\"id\":\"tray-a\",\"menu\":[{d},\"Menu\"]}}}}", .{menu_a});
    defer testing.allocator.free(new_a);
    const tray_a_rid = try f.createTray(new_a);

    const new_b = try allocJson("{{\"options\":{{\"id\":\"tray-b\",\"menu\":[{d},\"Menu\"]}}}}", .{menu_b});
    defer testing.allocator.free(new_b);
    _ = try f.createTray(new_b);

    const calls_before = f.mock.calls.items.len;
    const mutate_a = try allocJson("{{\"rid\":{d},\"kind\":\"MenuItem\",\"text\":\"A2\"}}", .{item_a_rid});
    defer testing.allocator.free(mutate_a);
    testing.allocator.free(try f.body("plugin:menu|set_text", mutate_a));

    try testing.expectEqual(calls_before + 1, f.mock.calls.items.len);
    const call = f.mock.lastCall().?;
    try testing.expectEqual(Mock.CallKind.update, call.kind);
    try testing.expectEqualStrings("tray-a", call.id);
    try testing.expect(call.update_mask.menu);
    try testing.expect(!call.update_mask.tooltip);

    const detach_a = try allocJson("{{\"rid\":{d},\"menu\":null}}", .{tray_a_rid});
    defer testing.allocator.free(detach_a);
    testing.allocator.free(try f.body("plugin:tray|set_menu", detach_a));
    try testing.expect(f.mock.lastCall().?.clear_menu);
    try testing.expect(f.mock.lastCall().?.update_mask.menu);
}

test "Commands.new OOM sweep leaves no leaks or orphaned mock trays" {
    const Channel = @import("../channel.zig").Channel;
    for ([_]bool{ false, true }) |with_handler| {
        const handler: ?Channel(TrayEvent) = if (with_handler) Channel(TrayEvent).init(99) else null;
        var fail_index: usize = 0;
        var saw_ok = false;
        while (fail_index < 64) : (fail_index += 1) {
            var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            const alloc = fa.allocator();

            var resources = ResourceTable.init(alloc, testing.io);
            var menu_state = menu.MenuState.init(alloc, testing.io, &resources);
            var mock = Mock.init(testing.allocator);
            var tray_state = TrayState.init(alloc, testing.io, &resources, &menu_state).withBackend(mock.backend());
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer {
                resources.deinit();
                tray_state.deinit();
                mock.deinit();
                menu_state.deinit();
                arena.deinit();
            }
            var ctx = rpc.Ctx.init(testing.io, arena.allocator());

            const res = Commands.new(&ctx, &tray_state, .{
                .options = .{
                    .id = "oom-tray",
                    .tooltip = "tip",
                    .title = "title",
                    .temp_dir_path = "/tmp/oom",
                    .icon = .{ .image = .{ .path = "/tmp/i.png" } },
                },
                .handler = handler,
            });
            if (res) |_| {
                saw_ok = true;
                try testing.expectEqual(@as(usize, 1), tray_state.trays.count());
                try testing.expectEqual(@as(usize, if (with_handler) 1 else 0), tray_state.channels.count());
                try testing.expectEqual(@as(usize, 1), mock.calls.items.len);
                try testing.expectEqual(Mock.CallKind.create, mock.calls.items[0].kind);
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqual(@as(usize, 0), tray_state.trays.count());
                try testing.expectEqual(@as(usize, 0), tray_state.channels.count());
                var created: usize = 0;
                var removed: usize = 0;
                for (mock.calls.items) |call| {
                    if (call.kind == .create) created += 1;
                    if (call.kind == .remove) removed += 1;
                }
                try testing.expectEqual(created, removed);
            }
        }
        try testing.expect(saw_ok);
    }
}

test "concurrent set_tooltip and set_visible keep backend and TrayState consistent" {
    const YieldBackend = struct {
        mu: std.Io.Mutex = .init,
        tip_buf: [32]u8 = undefined,
        tip_len: usize = 0,
        visible: bool = true,

        const vtable = tray.Backend.VTable{
            .create = create,
            .update = update,
            .remove = remove,
            .set_visible = setVisible,
            .set_emitter = setEmitter,
        };
        fn create(_: ?*anyopaque, _: []const u8, _: tray.TrayIconOptions, _: ?menu.Snapshot) tray.TrayError!void {}
        fn remove(_: ?*anyopaque, _: []const u8) tray.TrayError!void {}
        fn setEmitter(_: ?*anyopaque, _: tray.Emitter) void {}
        fn update(ctx: ?*anyopaque, _: []const u8, opts: tray.TrayIconOptions, _: ?menu.Snapshot) tray.TrayError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.Thread.yield() catch {};
            const tip = opts.tooltip orelse "";
            self.mu.lockUncancelable(testing.io);
            @memcpy(self.tip_buf[0..tip.len], tip);
            self.tip_len = tip.len;
            self.mu.unlock(testing.io);
        }
        fn setVisible(ctx: ?*anyopaque, _: []const u8, vis: bool) tray.TrayError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.Thread.yield() catch {};
            self.mu.lockUncancelable(testing.io);
            self.visible = vis;
            self.mu.unlock(testing.io);
        }
    };

    var f = try Fixture.create();
    defer f.destroy();
    var yb = YieldBackend{};
    f.state.backend = .{ .ctx = &yb, .vtable = &YieldBackend.vtable };

    const rid = try f.createTray("{\"options\":{\"id\":\"t\",\"tooltip\":\"init\"}}");

    const Worker = struct {
        fn run(state: *TrayState, tray_rid: u53, tip: []const u8, vis: bool) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            for (0..40) |_| {
                _ = arena.reset(.retain_capacity);
                var ctx = rpc.Ctx.init(testing.io, arena.allocator());
                Commands.set_tooltip(&ctx, state, .{ .rid = tray_rid, .tooltip = tip }) catch unreachable;
                Commands.set_visible(&ctx, state, .{ .rid = tray_rid, .visible = vis }) catch unreachable;
            }
        }
    };

    const t1 = try std.Thread.spawn(.{}, Worker.run, .{ &f.state, rid, "alpha", false });
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{ &f.state, rid, "beta", true });
    t1.join();
    t2.join();

    const rec = f.state.trays.getPtr("t").?;
    try testing.expectEqualStrings(rec.options.tooltip.?, yb.tip_buf[0..yb.tip_len]);
    try testing.expectEqual(rec.visible, yb.visible);
}
