//! `plugin:menu` RPC handlers; the argument shapes match the upstream Tauri v2 API.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const Channel = @import("../channel.zig").Channel;
const Accelerator = @import("accelerator.zig").Accelerator;
const Entry = @import("backend.zig").Entry;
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
            state.mu.lockUncancelable(state.io);
            root.children.append(state.allocator, child) catch {
                state.mu.unlock(state.io);
                return error.OutOfMemory;
            };
            child.parent = root;
            state.mu.unlock(state.io);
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

        state.mu.lockUncancelable(state.io);
        var at = start orelse parent.children.items.len;
        const out_of_bounds = (at > parent.children.items.len);
        state.mu.unlock(state.io);
        if (out_of_bounds) return error.NotFound;

        for (specs) |spec| {
            const child = try tree.createChild(state, ctx.scratch, spec, callCtx(ctx));
            state.mu.lockUncancelable(state.io);
            if (child.parent != null) {
                state.mu.unlock(state.io);
                return error.UnexpectedMenuKind;
            }
            const pos = @min(at, parent.children.items.len);
            parent.children.insert(state.allocator, pos, child) catch {
                state.mu.unlock(state.io);
                return error.OutOfMemory;
            };
            child.parent = parent;
            state.mu.unlock(state.io);
            at = pos + 1;
        }
        try state.refreshNode(ctx.scratch, parent);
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

        state.mu.lockUncancelable(state.io);
        var removed = false;
        for (parent.children.items, 0..) |child, i| {
            if (child == target) {
                _ = parent.children.orderedRemove(i);
                target.parent = null;
                removed = true;
                break;
            }
        }
        state.mu.unlock(state.io);
        if (!removed) return error.NotFound;
        return state.refreshNode(ctx.scratch, parent);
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

        state.mu.lockUncancelable(state.io);
        if (at >= parent.children.items.len) {
            state.mu.unlock(state.io);
            return null;
        }
        const child = parent.children.orderedRemove(at);
        child.parent = null;
        const created: Created = .{ child.rid, child.id, child.kind };
        state.mu.unlock(state.io);

        try state.refreshNode(ctx.scratch, parent);
        return created;
    }

    /// `items` — lists the direct children as `[rid, id, kind]` triples.
    pub fn items(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
    }) MenuError![]const Created {
        const parent = try nodeOf(state, args.rid, args.kind);
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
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
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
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
        const entries = try state.snapshotNode(ctx.scratch, node);
        tree.syncActivator(state);
        return state.backend.popup(args.window, .{ .entries = entries }, at);
    }

    fn cloneEntriesLocked(allocator: Allocator, root: *const Node) Allocator.Error![]Entry {
        const entries = try tree.flatten(allocator, root);
        var cloned: usize = 0;
        errdefer {
            for (entries[0..cloned]) |e| {
                if (e.id.len > 0) allocator.free(e.id);
                if (e.text.len > 0) allocator.free(e.text);
            }
            allocator.free(entries);
        }
        for (entries) |*entry| {
            const id_copy: []const u8 = if (entry.id.len > 0) try allocator.dupe(u8, entry.id) else "";
            const text_copy: []const u8 = if (entry.text.len > 0) allocator.dupe(u8, entry.text) catch |err| {
                if (id_copy.len > 0) allocator.free(id_copy);
                return err;
            } else "";
            entry.id = id_copy;
            entry.text = text_copy;
            cloned += 1;
        }
        return entries;
    }

    fn freeClonedEntries(allocator: Allocator, entries: []Entry) void {
        for (entries) |entry| {
            if (entry.id.len > 0) allocator.free(entry.id);
            if (entry.text.len > 0) allocator.free(entry.text);
        }
        allocator.free(entries);
    }

    /// `set_as_app_menu` — installs the menu as the app menu; returns the menu it replaced.
    pub fn set_as_app_menu(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53 }) MenuError!?struct { u53, []const u8 } {
        const node = state.lookup(args.rid, .Menu) orelse return error.BadResourceId;
        const entries = try state.snapshotNode(ctx.scratch, node);
        tree.syncActivator(state);
        try state.backend.applyAppMenu(.{ .entries = entries });

        state.mu.lockUncancelable(state.io);
        if (state.app_menu) |prev| {
            const prev_rid = prev.rid;
            const id_copy = ctx.scratch.dupe(u8, prev.id) catch {
                const restore = cloneEntriesLocked(state.allocator, prev) catch null;
                state.mu.unlock(state.io);
                if (restore) |r| {
                    defer freeClonedEntries(state.allocator, r);
                    state.backend.applyAppMenu(.{ .entries = r }) catch {};
                }
                return error.OutOfMemory;
            };
            state.app_menu = node;
            state.mu.unlock(state.io);
            return .{ prev_rid, id_copy };
        }
        state.app_menu = node;
        state.mu.unlock(state.io);
        return null;
    }

    /// `set_as_window_menu` — installs the menu as `window`'s menu bar; returns the menu it replaced.
    pub fn set_as_window_menu(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        window: ?[]const u8 = null,
    }) MenuError!?struct { u53, []const u8 } {
        const node = state.lookup(args.rid, .Menu) orelse return error.BadResourceId;
        const label = args.window orelse "";
        const key = state.allocator.dupe(u8, label) catch return error.OutOfMemory;
        var key_owned = true;
        errdefer if (key_owned) state.allocator.free(key);

        const entries = try state.snapshotNode(ctx.scratch, node);
        state.mu.lockUncancelable(state.io);
        state.window_menus.ensureUnusedCapacity(state.allocator, 1) catch {
            state.mu.unlock(state.io);
            return error.OutOfMemory;
        };
        state.mu.unlock(state.io);
        tree.syncActivator(state);
        try state.backend.applyWindowMenu(args.window, .{ .entries = entries });

        state.mu.lockUncancelable(state.io);
        if (state.window_menus.getPtr(label)) |slot| {
            const prev = slot.*;
            const prev_rid = prev.rid;
            const id_copy = ctx.scratch.dupe(u8, prev.id) catch {
                const restore = cloneEntriesLocked(state.allocator, prev) catch null;
                state.mu.unlock(state.io);
                if (restore) |r| {
                    defer freeClonedEntries(state.allocator, r);
                    state.backend.applyWindowMenu(args.window, .{ .entries = r }) catch {};
                }
                return error.OutOfMemory;
            };
            slot.* = node;
            state.mu.unlock(state.io);
            key_owned = false;
            state.allocator.free(key);
            return .{ prev_rid, id_copy };
        }
        state.window_menus.put(state.allocator, key, node) catch {
            state.mu.unlock(state.io);
            return error.OutOfMemory;
        };
        key_owned = false;
        state.mu.unlock(state.io);
        return null;
    }

    /// `text` — the item's current label.
    pub fn text(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, kind: ItemKind }) MenuError![]const u8 {
        const node = try nodeOf(state, args.rid, args.kind);
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        return ctx.scratch.dupe(u8, node.text) catch return error.OutOfMemory;
    }

    /// `set_text` — replaces the label and re-applies menus referencing this node's tree.
    pub fn set_text(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        text: []const u8,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        node.setText(args.text) catch return error.OutOfMemory;
        try state.refreshNode(ctx.scratch, node);
    }

    /// `is_enabled` — whether the item can currently be activated.
    pub fn is_enabled(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, kind: ItemKind }) MenuError!bool {
        _ = ctx;
        const node = try nodeOf(state, args.rid, args.kind);
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        return node.enabled;
    }

    /// `set_enabled` — greys the item out (or re-enables it).
    pub fn set_enabled(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        enabled: bool,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        state.mu.lockUncancelable(state.io);
        node.enabled = args.enabled;
        state.mu.unlock(state.io);
        try state.refreshNode(ctx.scratch, node);
    }

    /// `set_accelerator` — parses and installs a shortcut, or clears it with `null`.
    pub fn set_accelerator(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        accelerator: ?[]const u8 = null,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        const parsed: ?Accelerator = if (args.accelerator) |raw| (Accelerator.parse(raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAccelerator => return error.InvalidAccelerator,
        }) else null;
        state.mu.lockUncancelable(state.io);
        node.accelerator = parsed;
        state.mu.unlock(state.io);
        try state.refreshNode(ctx.scratch, node);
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
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        return node.checked;
    }

    /// `set_checked` — ticks or unticks a check item.
    pub fn set_checked(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, checked: bool }) MenuError!void {
        const node = state.resources.getPtr(Node, args.rid) catch return error.BadResourceId;
        if (node.state != state) return error.BadResourceId;
        state.mu.lockUncancelable(state.io);
        node.checked = args.checked;
        state.mu.unlock(state.io);
        try state.refreshNode(ctx.scratch, node);
    }

    /// `set_icon` — replaces the item's icon, or clears it.
    pub fn set_icon(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        icon: JsonArg = .{},
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        const next_icon = if (args.icon.value) |value| Icon.fromValue(value) else null;
        node.setIcon(next_icon) catch return error.OutOfMemory;
        try state.refreshNode(ctx.scratch, node);
    }
};
