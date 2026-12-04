//! `plugin:menu` RPC handlers; the argument shapes match the upstream Tauri v2 API.

const std = @import("std");
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const Channel = @import("../channel.zig").Channel;
const Accelerator = @import("accelerator.zig").Accelerator;
const item = @import("item.zig");
const ItemKind = item.ItemKind;
const Options = item.Options;
const Predefined = item.Predefined;
const Spec = item.Spec;
const JsonArg = item.JsonArg;
const Position = item.Position;
const Icon = item.Icon;
const MenuError = item.MenuError;
const tree = @import("state.zig");
const MenuState = tree.MenuState;
const Node = tree.Node;

/// `plugin:menu|*` command namespace (`Schema` key: `.menu`).
pub const Commands = struct {
    /// Every command in this namespace starts with this prefix.
    pub const rpc_prefix = "plugin:menu|";
    /// The state type `zts_rpc` resolves per app; identical to `MenuState` here.
    pub const RpcState = MenuState;

    const Created = struct { u53, []const u8, ItemKind };

    fn callCtx(ctx: *rpc.Ctx) ?core.CallContext {
        const ptr = ctx.getEnv(core.CallContext) orelse return null;
        return ptr.*;
    }

    fn nodeOf(state: *MenuState, rid: u53, kind: ItemKind) MenuError!*Node {
        return state.lookup(rid, kind) orelse error.BadResourceId;
    }

    /// `Menu.new` / `Submenu.new` / `MenuItem.new` / … — returns `[rid, id]`.
    pub fn new(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        kind: ItemKind,
        options: ?Options = null,
        handler: ?Channel([]const u8) = null,
    }) MenuError!struct { u53, []const u8 } {
        var options = args.options orelse Options{};
        if (args.handler) |h| options.handler = options.handler orelse h.callback_id;

        const node = try tree.createNode(state, ctx.scratch, args.kind, options, callCtx(ctx));
        return .{ node.rid, node.id };
    }

    /// `create_default()` — macOS-style app menu (About / Quit …) as a tree we own.
    pub fn create_default(ctx: *rpc.Ctx, state: *MenuState) MenuError!struct { u53, []const u8 } {
        const root = try tree.createNode(state, ctx.scratch, .Menu, .{ .id = "__default__" }, callCtx(ctx));

        const defaults = [_]Predefined{ .{ .Quit = {} }, .{ .About = null }, .{ .CloseWindow = {} } };
        for (defaults) |pre| {
            const child = try tree.createNode(state, ctx.scratch, .Predefined, .{ .item = pre }, callCtx(ctx));
            child.parent = root;
            try root.children.append(state.allocator, child);
        }
        return .{ root.rid, root.id };
    }

    /// `append` — adds `items` to the end of a menu or submenu.
    pub fn append(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        items: []const Spec,
    }) MenuError!void {
        return insertMany(ctx, state, args.rid, args.kind, args.items, null);
    }

    /// `prepend` — adds `items` at the front.
    pub fn prepend(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        items: []const Spec,
    }) MenuError!void {
        return insertMany(ctx, state, args.rid, args.kind, args.items, 0);
    }

    /// `insert` — adds `items` at `position` (0-based).
    pub fn insert(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        items: []const Spec,
        position: u53,
    }) MenuError!void {
        return insertMany(ctx, state, args.rid, args.kind, args.items, @intCast(args.position));
    }

    fn insertMany(
        ctx: *rpc.Ctx,
        state: *MenuState,
        rid: u53,
        kind: ItemKind,
        specs: []const Spec,
        start: ?usize,
    ) MenuError!void {
        const parent = try nodeOf(state, rid, kind);
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;

        var at = start orelse parent.children.items.len;
        if (at > parent.children.items.len) return error.NotFound;
        for (specs) |spec| {
            const child = try tree.createChild(state, ctx.scratch, spec, callCtx(ctx));
            if (child.parent != null) return error.UnexpectedMenuKind;
            child.parent = parent;
            parent.children.insert(state.allocator, at, child) catch return error.OutOfMemory;
            at += 1;
        }
        try state.refresh(ctx.scratch);
    }

    /// `remove` — detaches one child item, by rid.
    pub fn remove(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        item: struct { u53, ItemKind },
    }) MenuError!void {
        const parent = try nodeOf(state, args.rid, args.kind);
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        const target = state.lookup(args.item[0], args.item[1]) orelse return error.BadResourceId;
        for (parent.children.items, 0..) |child, i| {
            if (child == target) {
                _ = parent.children.orderedRemove(i);
                target.parent = null;
                return state.refresh(ctx.scratch);
            }
        }
        return error.NotFound;
    }

    /// `remove_at` — detaches the child at `position`; `null` when out of range.
    pub fn remove_at(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        position: u53,
    }) MenuError!?Created {
        const parent = try nodeOf(state, args.rid, args.kind);
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        const at: usize = @intCast(args.position);
        if (at >= parent.children.items.len) return null;
        const child = parent.children.orderedRemove(at);
        child.parent = null;
        try state.refresh(ctx.scratch);
        return .{ child.rid, child.id, child.kind };
    }

    /// `items` — lists the direct children as `[rid, id, kind]` triples.
    pub fn items(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
    }) MenuError![]const Created {
        const parent = try nodeOf(state, args.rid, args.kind);
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        const out = ctx.scratch.alloc(Created, parent.children.items.len) catch return error.OutOfMemory;
        for (parent.children.items, 0..) |child, i| out[i] = .{ child.rid, child.id, child.kind };
        return out;
    }

    /// `get` — finds one direct child by wire id, or `null`.
    pub fn get(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        id: []const u8,
    }) MenuError!?Created {
        _ = ctx;
        const parent = try nodeOf(state, args.rid, args.kind);
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        for (parent.children.items) |child| {
            if (std.mem.eql(u8, child.id, args.id)) return .{ child.rid, child.id, child.kind };
        }
        return null;
    }

    /// `popup` — shows the menu as a context menu on `window`, at `at` when given.
    pub fn popup(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        window: ?[]const u8 = null,
        at: JsonArg = .{},
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        const at = if (args.at.value) |value| Position.fromJsonValue(value) else null;
        const entries = try tree.snapshotOf(ctx.scratch, node);
        tree.syncActivator(state);
        return state.backend.popup(args.window, .{ .entries = entries }, at);
    }

    /// `set_as_app_menu` — installs the menu as the app menu; returns the menu it replaced.
    pub fn set_as_app_menu(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53 }) MenuError!?struct { u53, []const u8 } {
        const node = state.lookup(args.rid, .Menu) orelse return error.BadResourceId;
        // Upstream returns the menu that was replaced (`Option<(ResourceId, MenuId)>`), not the new
        // one, so the frontend can restore it.
        const previous = state.app_menu;
        state.app_menu = node;
        tree.syncActivator(state);
        try state.backend.applyAppMenu(.{ .entries = try tree.snapshotOf(ctx.scratch, node) });
        if (previous) |prev| return .{ prev.rid, prev.id };
        return null;
    }

    /// `set_as_window_menu` — installs the menu as `window`'s menu bar; returns the menu it replaced.
    pub fn set_as_window_menu(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        window: ?[]const u8 = null,
    }) MenuError!?struct { u53, []const u8 } {
        const node = state.lookup(args.rid, .Menu) orelse return error.BadResourceId;
        const label = args.window orelse "";
        const previous = state.window_menus.get(label);
        const key = state.allocator.dupe(u8, label) catch return error.OutOfMemory;
        errdefer state.allocator.free(key);
        if (try state.window_menus.fetchPut(state.allocator, key, node)) |old| state.allocator.free(old.key);
        tree.syncActivator(state);
        try state.backend.applyWindowMenu(args.window, .{ .entries = try tree.snapshotOf(ctx.scratch, node) });
        if (previous) |prev| return .{ prev.rid, prev.id };
        return null;
    }

    /// `text` — the item's current label.
    pub fn text(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, kind: ItemKind }) MenuError![]const u8 {
        _ = ctx;
        return (try nodeOf(state, args.rid, args.kind)).text;
    }

    /// `set_text` — replaces the label and re-applies the menus.
    pub fn set_text(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        text: []const u8,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        node.text = tree.adopt(node, args.text) catch return error.OutOfMemory;
        try state.refresh(ctx.scratch);
    }

    /// `is_enabled` — whether the item can currently be activated.
    pub fn is_enabled(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, kind: ItemKind }) MenuError!bool {
        _ = ctx;
        return (try nodeOf(state, args.rid, args.kind)).enabled;
    }

    /// `set_enabled` — greys the item out (or re-enables it).
    pub fn set_enabled(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        enabled: bool,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        node.enabled = args.enabled;
        try state.refresh(ctx.scratch);
    }

    /// `set_accelerator` — parses and installs a shortcut, or clears it with `null`.
    pub fn set_accelerator(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        accelerator: ?[]const u8 = null,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        node.accelerator = if (args.accelerator) |raw| (Accelerator.parse(raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAccelerator => return error.InvalidAccelerator,
        }) else null;
        try state.refresh(ctx.scratch);
    }

    /// macOS-only upstream; a documented no-op everywhere else (returns success like upstream does).
    pub fn set_as_windows_menu_for_nsapp(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53 }) MenuError!void {
        _ = ctx;
        _ = state;
        _ = args;
    }

    /// `set_as_help_menu_for_nsapp` — macOS-only upstream; a no-op that still succeeds here.
    pub fn set_as_help_menu_for_nsapp(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53 }) MenuError!void {
        _ = ctx;
        _ = state;
        _ = args;
    }

    /// `is_checked` — the check state of a check item.
    pub fn is_checked(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53 }) MenuError!bool {
        _ = ctx;
        const node = state.resources.getPtr(Node, args.rid) catch return error.BadResourceId;
        if (node.state != state) return error.BadResourceId;
        return node.checked;
    }

    /// `set_checked` — ticks or unticks a check item.
    pub fn set_checked(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, checked: bool }) MenuError!void {
        const node = state.resources.getPtr(Node, args.rid) catch return error.BadResourceId;
        if (node.state != state) return error.BadResourceId;
        node.checked = args.checked;
        try state.refresh(ctx.scratch);
    }

    /// `set_icon` — replaces the item's icon, or clears it.
    pub fn set_icon(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        icon: JsonArg = .{},
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        node.icon = if (args.icon.value) |value| Icon.fromValue(value) else null;
        try state.refresh(ctx.scratch);
    }
};
