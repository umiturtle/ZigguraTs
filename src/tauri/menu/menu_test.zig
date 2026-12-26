//! Menu RPC contracts exercised against the recording and stub backends on every OS.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const ResourceTable = @import("../resources.zig").ResourceTable;
const menu = @import("mod.zig");
const Commands = menu.Commands;
const MenuState = menu.MenuState;
const Mock = menu.Mock;
const Entry = menu.Entry;
const EntryKind = menu.EntryKind;

const TestSchema = rpc.Schema(.{ .menu = Commands, .resources = @import("../resources.zig").Commands });

const Fixture = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    resources: ResourceTable,
    mock: Mock,
    state: MenuState,
    host: core.RecordingHost,
    window: core.WindowId,

    /// `[rid, id]` as returned by `plugin:menu|new`.
    const Created = struct { rid: u53, id: []const u8 };

    fn create() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.allocator = testing.allocator;
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.resources = ResourceTable.init(testing.allocator, testing.io);
        self.mock = Mock.init(testing.allocator);
        self.state = MenuState.init(testing.allocator, testing.io, &self.resources).withBackend(self.mock.backend());
        self.host = core.RecordingHost.init(testing.allocator);
        self.window = try self.host.host().createWindow(.{ .title = "menu" });
        return self;
    }

    fn destroy(self: *Fixture) void {
        // Nodes live in the resource table, so the table must be released first.
        self.resources.deinit();
        self.state.deinit();
        self.mock.deinit();
        self.host.deinit();
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    const Response = struct {
        resp: core.OutgoingResponse,

        fn deinit(self: *Response) void {
            self.resp.deinit();
        }
        fn body(self: *const Response) []const u8 {
            return self.resp.body.slice();
        }
        fn expectOk(self: *const Response) !void {
            if (self.resp.status != .ok) std.debug.print("\n[menu] {d} {s}\n", .{ self.resp.http_code, self.body() });
            try testing.expectEqual(core.IpcStatus.ok, self.resp.status);
        }
    };

    fn invoke(self: *Fixture, command: []const u8, payload: []const u8) !Response {
        _ = self.arena.reset(.retain_capacity);
        var router = TestSchema.bind(.{ .menu = &self.state, .resources = &self.resources });
        var handler = router.handler();
        var call_ctx = core.CallContext{ .host = self.host.host(), .window_id = self.window };
        var ctx = rpc.Ctx.init(testing.io, self.arena.allocator()).withEnv(&call_ctx);
        return .{ .resp = handler.dispatch(testing.allocator, &ctx, command, payload) };
    }

    /// Invokes and copies the body into `testing.allocator` (caller frees).
    fn invokeOk(self: *Fixture, command: []const u8, payload: []const u8) ![]u8 {
        var r = try self.invoke(command, payload);
        defer r.deinit();
        try r.expectOk();
        return testing.allocator.dupe(u8, r.body());
    }

    /// `plugin:menu|new` + parse the returned `[rid, id]` (the id is copied into `testing.allocator`).
    fn create_(self: *Fixture, payload: []const u8) !Created {
        const body = try self.invokeOk("plugin:menu|new", payload);
        defer testing.allocator.free(body);
        var parsed = try std.json.parseFromSlice([2]std.json.Value, testing.allocator, body, .{});
        defer parsed.deinit();
        const id = try testing.allocator.dupe(u8, parsed.value[1].string);
        return .{ .rid = @intCast(parsed.value[0].integer), .id = id };
    }

    fn ok(self: *Fixture, command: []const u8, payload: []const u8) !void {
        var r = try self.invoke(command, payload);
        defer r.deinit();
        try r.expectOk();
    }
};

fn json(comptime fmt: []const u8, args: anytype) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, fmt, args);
}

test "plugin:menu|new flattens nested submenus in pre-order with depth and accelerator" {
    var f = try Fixture.create();
    defer f.destroy();

    const created = try f.create_(
        \\{"kind":"Menu","options":{"items":[
        \\  {"text":"File","items":[
        \\    {"text":"Quit","accelerator":"CmdOrCtrl+Q","id":"quit"},
        \\    {"item":"Separator"}
        \\  ]},
        \\  {"text":"Edit","items":[{"text":"Copy","item":"Copy"}]}
        \\]}}
    );
    defer testing.allocator.free(created.id);
    try testing.expect(created.rid > 0);

    const set_as = try json("{{\"rid\":{d}}}", .{created.rid});
    defer testing.allocator.free(set_as);
    try f.ok("plugin:menu|set_as_app_menu", set_as);

    const entries = f.mock.app_menu.?;
    try testing.expectEqual(@as(usize, 5), entries.len);
    try testing.expectEqual(EntryKind.submenu, entries[0].kind);
    try testing.expectEqualStrings("File", entries[0].text);
    try testing.expectEqual(@as(u16, 0), entries[0].depth);
    try testing.expectEqualStrings("Quit", entries[1].text);
    try testing.expectEqual(@as(u16, 1), entries[1].depth);
    try testing.expectEqual(EntryKind.separator, entries[2].kind);
    try testing.expectEqualStrings("", entries[2].text);
    try testing.expectEqual(EntryKind.submenu, entries[3].kind);
    try testing.expectEqualStrings("Copy", entries[4].text);
    try testing.expectEqual(@as(u16, 1), entries[4].depth);

    const acc = entries[1].accelerator.?;
    try testing.expect(acc.mods.cmd_or_ctrl);
    try testing.expectEqual(@as(u8, 'Q'), acc.key.char);

    // `muda` ids: user-supplied ones verbatim, otherwise `"1"`, `"2"`, …
    try testing.expectEqualStrings("quit", entries[1].id);
    try testing.expectEqualStrings("2", entries[0].id);
}

test "plugin:menu|append accepts [rid, kind] tuples and re-pushes every attached menu" {
    var f = try Fixture.create();
    defer f.destroy();

    const root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(root.id);
    const open = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"Open\"}}");
    defer testing.allocator.free(open.id);
    const more = try f.create_("{\"kind\":\"Submenu\",\"options\":{\"text\":\"More\"}}");
    defer testing.allocator.free(more.id);

    const append_open = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[[{d},\"MenuItem\"]]}}", .{ root.rid, open.rid });
    defer testing.allocator.free(append_open);
    try f.ok("plugin:menu|append", append_open);

    const append_nested = try json("{{\"rid\":{d},\"kind\":\"Submenu\",\"items\":[{{\"text\":\"Nested\"}}]}}", .{more.rid});
    defer testing.allocator.free(append_nested);
    try f.ok("plugin:menu|append", append_nested);

    const append_more = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[[{d},\"Submenu\"]]}}", .{ root.rid, more.rid });
    defer testing.allocator.free(append_more);
    try f.ok("plugin:menu|append", append_more);

    const set_as = try json("{{\"rid\":{d}}}", .{root.rid});
    defer testing.allocator.free(set_as);
    try f.ok("plugin:menu|set_as_app_menu", set_as);

    const entries = f.mock.app_menu.?;
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("Open", entries[0].text);
    try testing.expectEqual(EntryKind.submenu, entries[1].kind);
    try testing.expectEqualStrings("More", entries[1].text);
    try testing.expectEqualStrings("Nested", entries[2].text);
    try testing.expectEqual(@as(u16, 1), entries[2].depth);

    // Any later mutation rebuilds the snapshot (declarative backends re-render it).
    const before = f.mock.apply_count;
    const set_text = try json("{{\"rid\":{d},\"kind\":\"MenuItem\",\"text\":\"Open…\"}}", .{open.rid});
    defer testing.allocator.free(set_text);
    try f.ok("plugin:menu|set_text", set_text);
    try testing.expect(f.mock.apply_count > before);
    try testing.expectEqualStrings("Open…", f.mock.app_menu.?[0].text);
}

test "plugin:menu|items, get, remove_at and remove round-trip [rid, id, kind] triples" {
    var f = try Fixture.create();
    defer f.destroy();

    const root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(root.id);
    const add = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[{{\"text\":\"A\",\"id\":\"a\"}},{{\"text\":\"B\",\"id\":\"b\"}}]}}", .{root.rid});
    defer testing.allocator.free(add);
    try f.ok("plugin:menu|append", add);

    const list = try json("{{\"rid\":{d},\"kind\":\"Menu\"}}", .{root.rid});
    defer testing.allocator.free(list);
    const by_id = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"id\":\"b\"}}", .{root.rid});
    defer testing.allocator.free(by_id);
    const missing = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"id\":\"missing\"}}", .{root.rid});
    defer testing.allocator.free(missing);

    const items_body = try f.invokeOk("plugin:menu|items", list);
    defer testing.allocator.free(items_body);
    // `[[rid, "a", "MenuItem"], [rid, "b", "MenuItem"]]` — rids come from a generational pool.
    var parsed_items = try std.json.parseFromSlice([]const [3]std.json.Value, testing.allocator, items_body, .{});
    defer parsed_items.deinit();
    try testing.expectEqual(@as(usize, 2), parsed_items.value.len);
    try testing.expectEqualStrings("a", parsed_items.value[0][1].string);
    try testing.expectEqualStrings("MenuItem", parsed_items.value[0][2].string);
    try testing.expectEqualStrings("b", parsed_items.value[1][1].string);
    const a_rid: u53 = @intCast(parsed_items.value[0][0].integer);
    const b_rid: u53 = @intCast(parsed_items.value[1][0].integer);

    const get_body = try f.invokeOk("plugin:menu|get", by_id);
    defer testing.allocator.free(get_body);
    try testing.expect(std.mem.indexOf(u8, get_body, "\"b\",\"MenuItem\"") != null);

    const missing_body = try f.invokeOk("plugin:menu|get", missing);
    defer testing.allocator.free(missing_body);
    try testing.expectEqualStrings("null", missing_body);

    const remove_at = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"position\":0}}", .{root.rid});
    defer testing.allocator.free(remove_at);
    const removed_body = try f.invokeOk("plugin:menu|remove_at", remove_at);
    defer testing.allocator.free(removed_body);
    var parsed_removed = try std.json.parseFromSlice([3]std.json.Value, testing.allocator, removed_body, .{});
    defer parsed_removed.deinit();
    try testing.expectEqual(a_rid, @as(u53, @intCast(parsed_removed.value[0].integer)));

    const remove = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"item\":[{d},\"MenuItem\"]}}", .{ root.rid, b_rid });
    defer testing.allocator.free(remove);
    try f.ok("plugin:menu|remove", remove);

    const empty = try f.invokeOk("plugin:menu|items", list);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("[]", empty);
}

test "plugin:menu rejects unknown rids, mismatched kinds and invalid input" {
    var f = try Fixture.create();
    defer f.destroy();

    const item = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"x\"}}");
    defer testing.allocator.free(item.id);

    const wrong_kind = try json("{{\"rid\":{d},\"kind\":\"Menu\"}}", .{item.rid});
    defer testing.allocator.free(wrong_kind);
    const bad_accel = try json("{{\"rid\":{d},\"kind\":\"MenuItem\",\"accelerator\":\"Nope+K\"}}", .{item.rid});
    defer testing.allocator.free(bad_accel);

    const cases = [_][2][]const u8{
        .{ "plugin:menu|text", "{\"rid\":999999,\"kind\":\"MenuItem\"}" },
        .{ "plugin:menu|text", wrong_kind },
        .{ "plugin:menu|is_checked", "{\"rid\":999999}" },
        .{ "plugin:menu|new", "{\"kind\":\"Predefined\"}" },
        .{ "plugin:menu|set_accelerator", bad_accel },
        .{ "plugin:menu|new", "{\"kind\":\"Nope\"}" },
        .{ "plugin:menu|append", "{\"rid\":999999,\"kind\":\"Menu\",\"items\":[]}" },
    };
    for (cases) |case| {
        var r = try f.invoke(case[0], case[1]);
        defer r.deinit();
        try testing.expectEqual(core.IpcStatus.err, r.resp.status);
    }

    // `plugin:resources|close` detaches the node so the parent no longer lists it.
    const root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(root.id);
    const add = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[{{\"text\":\"gone\",\"id\":\"gone\"}}]}}", .{root.rid});
    defer testing.allocator.free(add);
    try f.ok("plugin:menu|append", add);

    const list = try json("{{\"rid\":{d},\"kind\":\"Menu\"}}", .{root.rid});
    defer testing.allocator.free(list);
    const listed = try f.invokeOk("plugin:menu|items", list);
    defer testing.allocator.free(listed);
    var parsed = try std.json.parseFromSlice([]const [3]std.json.Value, testing.allocator, listed, .{});
    defer parsed.deinit();
    const child_rid: u53 = @intCast(parsed.value[0][0].integer);

    const close = try json("{{\"rid\":{d}}}", .{child_rid});
    defer testing.allocator.free(close);
    try f.ok("plugin:resources|close", close);

    const after = try f.invokeOk("plugin:menu|items", list);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("[]", after);
}

test "plugin:menu activation is delivered through Channel<string>, popup records window and position" {
    var f = try Fixture.create();
    defer f.destroy();

    const item = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"Reset\",\"id\":\"reset\"},\"handler\":\"__CHANNEL__:4242\"}");
    defer testing.allocator.free(item.id);

    const root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(root.id);
    const add = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[[{d},\"MenuItem\"]]}}", .{ root.rid, item.rid });
    defer testing.allocator.free(add);
    try f.ok("plugin:menu|append", add);

    const set_as = try json("{{\"rid\":{d}}}", .{root.rid});
    defer testing.allocator.free(set_as);
    try f.ok("plugin:menu|set_as_app_menu", set_as);

    // `MenuState` installed itself as the activation receiver before applying, so a backend that
    // reports a click (here via `Mock.click`) lands in the item's `Channel<string>`.
    try testing.expect(f.mock.activator != null);
    f.mock.click("reset");
    try testing.expectEqual(@as(usize, 1), f.host.eval_log.items.len);
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(4242,{\"index\":0,\"message\":\"reset\"});",
        f.host.eval_log.items[0],
    );

    const popup_payload = try json(
        "{{\"rid\":{d},\"kind\":\"Menu\",\"window\":\"main\",\"at\":{{\"Logical\":{{\"x\":12.5,\"y\":-3}}}}}}",
        .{root.rid},
    );
    defer testing.allocator.free(popup_payload);
    try f.ok("plugin:menu|popup", popup_payload);

    const popup_call = f.mock.popups.items[0];
    try testing.expectEqualStrings("main", popup_call.window.?);
    try testing.expectEqual(@as(f64, 12.5), popup_call.at.?.x);
    try testing.expectEqual(@as(f64, -3), popup_call.at.?.y);
    try testing.expect(popup_call.at.?.logical);
}

test "menu stub backend fails closed when no native toolkit is compiled in" {
    var resources = ResourceTable.init(testing.allocator, testing.io);
    defer resources.deinit();
    var state = MenuState.init(testing.allocator, testing.io, &resources);
    defer state.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const entries = try arena.allocator().alloc(Entry, 0);
    try testing.expectError(error.Unavailable, state.backend.applyAppMenu(.{ .entries = entries }));
    try testing.expectError(error.Unavailable, state.backend.popup(null, .{ .entries = entries }, null));
}

test "repeated set_text and set_icon replace owned buffers without leaking or dangling on scratch reset" {
    var f = try Fixture.create();
    defer f.destroy();

    const item = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"initial\",\"icon\":\"/tmp/a.png\"}}");
    defer testing.allocator.free(item.id);
    const node = f.state.lookup(item.rid, .MenuItem).?;

    // Reset the RPC arena after every call and verify the node kept independent heap copies.
    const labels = [_][]const u8{ "first", "second", "third", "final-label" };
    const icons = [_][]const u8{ "/tmp/1.png", "/tmp/2.png", "/tmp/3.png", "/tmp/final.png" };
    for (labels, icons) |label, icon_path| {
        const text_payload = try json("{{\"rid\":{d},\"kind\":\"MenuItem\",\"text\":\"{s}\"}}", .{ item.rid, label });
        defer testing.allocator.free(text_payload);
        try f.ok("plugin:menu|set_text", text_payload);

        const icon_payload = try json("{{\"rid\":{d},\"kind\":\"MenuItem\",\"icon\":\"{s}\"}}", .{ item.rid, icon_path });
        defer testing.allocator.free(icon_payload);
        try f.ok("plugin:menu|set_icon", icon_payload);

        _ = f.arena.reset(.free_all);
        try testing.expectEqualStrings(label, node.text);
        try testing.expectEqualStrings(icon_path, node.icon.?.image.path);
    }

    // Clearing the icon frees its buffer cleanly.
    const clear_payload = try json("{{\"rid\":{d},\"kind\":\"MenuItem\",\"icon\":null}}", .{item.rid});
    defer testing.allocator.free(clear_payload);
    try f.ok("plugin:menu|set_icon", clear_payload);
    try testing.expect(node.icon == null);
    try testing.expect(node.icon_buf == null);
}

test "duplicate explicit menu id replaces channel key without leaking" {
    var f = try Fixture.create();
    defer f.destroy();

    const first = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"One\",\"id\":\"dup\"},\"handler\":\"__CHANNEL__:101\"}");
    defer testing.allocator.free(first.id);
    const second = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"Two\",\"id\":\"dup\"},\"handler\":\"__CHANNEL__:202\"}");
    defer testing.allocator.free(second.id);

    const root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(root.id);
    const set_as = try json("{{\"rid\":{d}}}", .{root.rid});
    defer testing.allocator.free(set_as);
    try f.ok("plugin:menu|set_as_app_menu", set_as);

    f.mock.click("dup");
    try testing.expectEqual(@as(usize, 1), f.host.eval_log.items.len);
    try testing.expect(std.mem.indexOf(u8, f.host.eval_log.items[0], "runCallback(202,") != null);
}

test "scoped refresh skips detached menus, unrelated windows, and notifies tray observer with root_rid" {
    var f = try Fixture.create();
    defer f.destroy();

    const Observer = struct {
        count: usize = 0,
        last_rid: u53 = 0,

        fn onMutate(ctx: ?*anyopaque, _: Allocator, root_rid: u53) menu.MenuError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
            self.last_rid = root_rid;
        }
    };
    var obs: Observer = .{};
    f.state.setTrayObserver(.{ .ctx = &obs, .call = Observer.onMutate });
    defer f.state.clearTrayObserver(&obs);

    const app_item = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"App\"}}");
    defer testing.allocator.free(app_item.id);
    const app_root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(app_root.id);
    const add_app = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[[{d},\"MenuItem\"]]}}", .{ app_root.rid, app_item.rid });
    defer testing.allocator.free(add_app);
    try f.ok("plugin:menu|append", add_app);
    const set_app = try json("{{\"rid\":{d}}}", .{app_root.rid});
    defer testing.allocator.free(set_app);
    try f.ok("plugin:menu|set_as_app_menu", set_app);

    const win_a_item = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"A\"}}");
    defer testing.allocator.free(win_a_item.id);
    const win_a_root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(win_a_root.id);
    const add_a = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[[{d},\"MenuItem\"]]}}", .{ win_a_root.rid, win_a_item.rid });
    defer testing.allocator.free(add_a);
    try f.ok("plugin:menu|append", add_a);
    const set_a = try json("{{\"rid\":{d},\"window\":\"win-a\"}}", .{win_a_root.rid});
    defer testing.allocator.free(set_a);
    try f.ok("plugin:menu|set_as_window_menu", set_a);

    const win_b_item = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"B\"}}");
    defer testing.allocator.free(win_b_item.id);
    const win_b_root = try f.create_("{\"kind\":\"Menu\"}");
    defer testing.allocator.free(win_b_root.id);
    const add_b = try json("{{\"rid\":{d},\"kind\":\"Menu\",\"items\":[[{d},\"MenuItem\"]]}}", .{ win_b_root.rid, win_b_item.rid });
    defer testing.allocator.free(add_b);
    try f.ok("plugin:menu|append", add_b);
    const set_b = try json("{{\"rid\":{d},\"window\":\"win-b\"}}", .{win_b_root.rid});
    defer testing.allocator.free(set_b);
    try f.ok("plugin:menu|set_as_window_menu", set_b);

    const detached = try f.create_("{\"kind\":\"MenuItem\",\"options\":{\"text\":\"Detached\"}}");
    defer testing.allocator.free(detached.id);

    // Detached mutation triggers zero backend applies.
    const before_detached = f.mock.apply_count;
    const set_detached = try json("{{\"rid\":{d},\"kind\":\"MenuItem\",\"text\":\"StillDetached\"}}", .{detached.rid});
    defer testing.allocator.free(set_detached);
    try f.ok("plugin:menu|set_text", set_detached);
    try testing.expectEqual(before_detached, f.mock.apply_count);
    try testing.expectEqual(detached.rid, obs.last_rid);

    // Mutating win-b applies exactly once (win-b only; not app_menu or win-a).
    const before_b = f.mock.apply_count;
    const obs_before_b = obs.count;
    const set_b_text = try json("{{\"rid\":{d},\"kind\":\"MenuItem\",\"text\":\"B2\"}}", .{win_b_item.rid});
    defer testing.allocator.free(set_b_text);
    try f.ok("plugin:menu|set_text", set_b_text);
    try testing.expectEqual(before_b + 1, f.mock.apply_count);
    try testing.expectEqualStrings("B2", f.mock.window_menus.get("win-b").?[0].text);
    try testing.expectEqualStrings("A", f.mock.window_menus.get("win-a").?[0].text);
    try testing.expectEqualStrings("App", f.mock.app_menu.?[0].text);
    try testing.expectEqual(obs_before_b + 1, obs.count);
    try testing.expectEqual(win_b_root.rid, obs.last_rid);
}

test "set_as_app_menu and set_as_window_menu preserve previous menu when backend apply fails" {
    const FailingBackend = struct {
        fail_app: bool = false,
        fail_window: bool = false,

        const vtable = menu.Backend.VTable{
            .apply_app_menu = applyApp,
            .apply_window_menu = applyWindow,
            .popup = popup,
            .set_activator = setActivator,
        };

        fn backend(self: *@This()) menu.Backend {
            return .{ .ctx = self, .vtable = &vtable };
        }
        fn applyApp(ctx: ?*anyopaque, _: menu.Snapshot) menu.MenuError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail_app) return error.Failed;
        }
        fn applyWindow(ctx: ?*anyopaque, _: ?[]const u8, _: menu.Snapshot) menu.MenuError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail_window) return error.Failed;
        }
        fn popup(_: ?*anyopaque, _: ?[]const u8, _: menu.Snapshot, _: ?menu.Position) menu.MenuError!void {}
        fn setActivator(_: ?*anyopaque, _: menu.Activator) void {}
    };

    var f = try Fixture.create();
    defer f.destroy();
    var failing = FailingBackend{};
    f.state.backend = failing.backend();

    const app_a = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"app-a\"}}");
    defer testing.allocator.free(app_a.id);
    const app_b = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"app-b\"}}");
    defer testing.allocator.free(app_b.id);
    const win_a = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"win-a\"}}");
    defer testing.allocator.free(win_a.id);
    const win_b = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"win-b\"}}");
    defer testing.allocator.free(win_b.id);

    var ctx = rpc.Ctx.init(testing.io, f.arena.allocator());
    try testing.expect((try Commands.set_as_app_menu(&ctx, &f.state, .{ .rid = app_a.rid })) == null);
    try testing.expect((try Commands.set_as_window_menu(&ctx, &f.state, .{ .rid = win_a.rid, .window = "main" })) == null);
    try testing.expectEqual(app_a.rid, f.state.app_menu.?.rid);
    try testing.expectEqual(win_a.rid, f.state.window_menus.get("main").?.rid);

    failing.fail_app = true;
    failing.fail_window = true;
    try testing.expectError(error.Failed, Commands.set_as_app_menu(&ctx, &f.state, .{ .rid = app_b.rid }));
    try testing.expectEqual(app_a.rid, f.state.app_menu.?.rid);
    try testing.expectEqualStrings("app-a", f.state.app_menu.?.id);

    try testing.expectError(error.Failed, Commands.set_as_window_menu(&ctx, &f.state, .{ .rid = win_b.rid, .window = "main" }));
    try testing.expectEqual(win_a.rid, f.state.window_menus.get("main").?.rid);
    try testing.expectEqualStrings("win-a", f.state.window_menus.get("main").?.id);

    try testing.expectError(error.Failed, Commands.set_as_window_menu(&ctx, &f.state, .{ .rid = win_b.rid, .window = "other" }));
    try testing.expect(f.state.window_menus.get("other") == null);
}

test "set_as_app_menu and set_as_window_menu copy replaced menu id into scratch before close" {
    var f = try Fixture.create();
    defer f.destroy();

    const app_a = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"prev-app-menu\"}}");
    defer testing.allocator.free(app_a.id);
    const app_b = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"next-app-menu\"}}");
    defer testing.allocator.free(app_b.id);
    const win_a = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"prev-win-menu\"}}");
    defer testing.allocator.free(win_a.id);
    const win_b = try f.create_("{\"kind\":\"Menu\",\"options\":{\"id\":\"next-win-menu\"}}");
    defer testing.allocator.free(win_b.id);

    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var ctx = rpc.Ctx.init(testing.io, scratch.allocator());

    try testing.expect((try Commands.set_as_app_menu(&ctx, &f.state, .{ .rid = app_a.rid })) == null);
    try testing.expect((try Commands.set_as_window_menu(&ctx, &f.state, .{ .rid = win_a.rid, .window = "main" })) == null);

    const prev_app = (try Commands.set_as_app_menu(&ctx, &f.state, .{ .rid = app_b.rid })).?;
    try f.resources.closeRid(prev_app[0]);
    try testing.expectEqual(app_a.rid, prev_app[0]);
    try testing.expectEqualStrings("prev-app-menu", prev_app[1]);

    const prev_win = (try Commands.set_as_window_menu(&ctx, &f.state, .{ .rid = win_b.rid, .window = "main" })).?;
    try f.resources.closeRid(prev_win[0]);
    try testing.expectEqual(win_a.rid, prev_win[0]);
    try testing.expectEqualStrings("prev-win-menu", prev_win[1]);
}

test "mid-apply resource close rejects commit, frees cleanly, and restores previous menu" {
    const ClosingBackend = struct {
        resources: *ResourceTable,
        close_rid: u53 = 0,
        last_app_id: [32]u8 = undefined,
        last_app_len: usize = 0,
        last_win_id: [32]u8 = undefined,
        last_win_len: usize = 0,

        const vtable = menu.Backend.VTable{
            .apply_app_menu = applyApp,
            .apply_window_menu = applyWindow,
            .popup = popup,
            .set_activator = setActivator,
        };
        fn record(buf: *[32]u8, len: *usize, snap: menu.Snapshot) void {
            const id = if (snap.entries.len > 0) snap.entries[0].id else "";
            @memcpy(buf[0..id.len], id);
            len.* = id.len;
        }
        fn applyApp(ctx: ?*anyopaque, snap: menu.Snapshot) menu.MenuError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            record(&self.last_app_id, &self.last_app_len, snap);
            if (self.close_rid != 0) {
                const rid = self.close_rid;
                self.close_rid = 0;
                self.resources.closeRid(rid) catch {};
            }
        }
        fn applyWindow(ctx: ?*anyopaque, _: ?[]const u8, snap: menu.Snapshot) menu.MenuError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            record(&self.last_win_id, &self.last_win_len, snap);
            if (self.close_rid != 0) {
                const rid = self.close_rid;
                self.close_rid = 0;
                self.resources.closeRid(rid) catch {};
            }
        }
        fn popup(_: ?*anyopaque, _: ?[]const u8, _: menu.Snapshot, _: ?menu.Position) menu.MenuError!void {}
        fn setActivator(_: ?*anyopaque, _: menu.Activator) void {}
    };

    var f = try Fixture.create();
    defer f.destroy();
    var cb = ClosingBackend{ .resources = &f.resources };
    f.state.backend = .{ .ctx = &cb, .vtable = &ClosingBackend.vtable };

    const app_a = try f.create_("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"A\",\"id\":\"a\"}]}}");
    defer testing.allocator.free(app_a.id);
    const app_b = try f.create_("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"B\",\"id\":\"b\"}]}}");
    defer testing.allocator.free(app_b.id);
    const app_c = try f.create_("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"C\",\"id\":\"c\"}]}}");
    defer testing.allocator.free(app_c.id);
    const win_a = try f.create_("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"WA\",\"id\":\"wa\"}]}}");
    defer testing.allocator.free(win_a.id);
    const win_b = try f.create_("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"WB\",\"id\":\"wb\"}]}}");
    defer testing.allocator.free(win_b.id);

    var ctx = rpc.Ctx.init(testing.io, f.arena.allocator());
    cb.close_rid = app_c.rid;
    try testing.expectError(error.BadResourceId, Commands.set_as_app_menu(&ctx, &f.state, .{ .rid = app_c.rid }));
    try testing.expect(f.state.app_menu == null);
    try testing.expectEqualStrings("", cb.last_app_id[0..cb.last_app_len]);

    try testing.expect((try Commands.set_as_app_menu(&ctx, &f.state, .{ .rid = app_a.rid })) == null);
    cb.close_rid = app_b.rid;
    try testing.expectError(error.BadResourceId, Commands.set_as_app_menu(&ctx, &f.state, .{ .rid = app_b.rid }));
    try testing.expectEqual(app_a.rid, f.state.app_menu.?.rid);
    try testing.expectEqualStrings("a", cb.last_app_id[0..cb.last_app_len]);

    try testing.expect((try Commands.set_as_window_menu(&ctx, &f.state, .{ .rid = win_a.rid, .window = "main" })) == null);
    cb.close_rid = win_b.rid;
    try testing.expectError(error.BadResourceId, Commands.set_as_window_menu(&ctx, &f.state, .{ .rid = win_b.rid, .window = "main" }));
    try testing.expectEqual(win_a.rid, f.state.window_menus.get("main").?.rid);
    try testing.expectEqualStrings("wa", cb.last_win_id[0..cb.last_win_len]);
}

test "concurrent set_as_app_menu and set_as_window_menu keep backend and state consistent" {
    const YieldBackend = struct {
        mu: std.Io.Mutex = .init,
        app_id: [32]u8 = undefined,
        app_len: usize = 0,
        win_id: [32]u8 = undefined,
        win_len: usize = 0,

        const vtable = menu.Backend.VTable{
            .apply_app_menu = applyApp,
            .apply_window_menu = applyWindow,
            .popup = popup,
            .set_activator = setActivator,
        };
        fn record(self: *@This(), buf: *[32]u8, len: *usize, snap: menu.Snapshot) void {
            std.Thread.yield() catch {};
            const id = if (snap.entries.len > 0) snap.entries[0].id else "";
            self.mu.lockUncancelable(testing.io);
            @memcpy(buf[0..id.len], id);
            len.* = id.len;
            self.mu.unlock(testing.io);
        }
        fn applyApp(ctx: ?*anyopaque, snap: menu.Snapshot) menu.MenuError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.record(&self.app_id, &self.app_len, snap);
        }
        fn applyWindow(ctx: ?*anyopaque, _: ?[]const u8, snap: menu.Snapshot) menu.MenuError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.record(&self.win_id, &self.win_len, snap);
        }
        fn popup(_: ?*anyopaque, _: ?[]const u8, _: menu.Snapshot, _: ?menu.Position) menu.MenuError!void {}
        fn setActivator(_: ?*anyopaque, _: menu.Activator) void {}
    };

    var f = try Fixture.create();
    defer f.destroy();
    var yb = YieldBackend{};
    f.state.backend = .{ .ctx = &yb, .vtable = &YieldBackend.vtable };

    const m1 = try f.create_("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"1\",\"id\":\"m1\"}]}}");
    defer testing.allocator.free(m1.id);
    const m2 = try f.create_("{\"kind\":\"Menu\",\"options\":{\"items\":[{\"text\":\"2\",\"id\":\"m2\"}]}}");
    defer testing.allocator.free(m2.id);

    const Worker = struct {
        fn run(state: *MenuState, rid: u53) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            for (0..40) |_| {
                _ = arena.reset(.retain_capacity);
                var ctx = rpc.Ctx.init(testing.io, arena.allocator());
                _ = Commands.set_as_app_menu(&ctx, state, .{ .rid = rid }) catch unreachable;
                _ = Commands.set_as_window_menu(&ctx, state, .{ .rid = rid, .window = "main" }) catch unreachable;
            }
        }
    };

    const t1 = try std.Thread.spawn(.{}, Worker.run, .{ &f.state, m1.rid });
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{ &f.state, m2.rid });
    t1.join();
    t2.join();

    const app_child_id = f.state.app_menu.?.children.items[0].id;
    const win_child_id = f.state.window_menus.get("main").?.children.items[0].id;
    try testing.expectEqualStrings(app_child_id, yb.app_id[0..yb.app_len]);
    try testing.expectEqualStrings(win_child_id, yb.win_id[0..yb.win_len]);
}

test "MenuState and ResourceTable tear down safely in either order with unclosed nested nodes" {
    inline for ([_]bool{ false, true }) |state_first| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var resources = ResourceTable.init(testing.allocator, testing.io);
        var state = MenuState.init(testing.allocator, testing.io, &resources);
        var ctx = rpc.Ctx.init(testing.io, arena.allocator());

        const root = try Commands.new(&ctx, &state, .{ .kind = .Menu, .options = .{ .id = "r" } });
        const child = try Commands.new(&ctx, &state, .{ .kind = .MenuItem, .options = .{ .id = "c", .text = "hi" } });
        const spec = [_]menu.Spec{.{ .resource = .{ .rid = child[0], .kind = .MenuItem } }};
        try Commands.append(&ctx, &state, .{ .rid = root[0], .kind = .Menu, .items = &spec });

        if (state_first) {
            state.deinit();
            resources.deinit();
        } else {
            resources.deinit();
            state.deinit();
        }
    }
}
