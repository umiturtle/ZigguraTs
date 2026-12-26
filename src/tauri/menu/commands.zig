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
        return state.acquire(rid, kind) orelse error.BadResourceId;
    }

    fn dupeIdLocked(state: *MenuState, scratch: Allocator, node: *const Node) MenuError![]const u8 {
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        return scratch.dupe(u8, node.id) catch error.OutOfMemory;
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
        defer node.release();
        return .{ node.rid, try dupeIdLocked(state, ctx.scratch, node) };
    }

    /// `create_default()` — macOS-style app menu (About / Quit …) as a tree we own.
    pub fn create_default(ctx: *rpc.Ctx, state: *MenuState) MenuError!struct { u53, []const u8 } {
        const root = try tree.createNode(state, ctx.scratch, .Menu, .{ .id = "__default__" }, callCtx(ctx));
        defer root.release();

        const defaults = [_]Predefined{ .{ .Quit = {} }, .{ .About = null }, .{ .CloseWindow = {} } };
        for (defaults) |pre| {
            const child = try tree.createNode(state, ctx.scratch, .Predefined, .{ .item = pre }, callCtx(ctx));
            defer child.release();
            state.mu.lockUncancelable(state.io);
            if (root.closed or child.closed) {
                state.mu.unlock(state.io);
                return error.BadResourceId;
            }
            root.children.append(state.allocator, child) catch {
                state.mu.unlock(state.io);
                return error.OutOfMemory;
            };
            child.parent = root;
            state.mu.unlock(state.io);
        }
        return .{ root.rid, try dupeIdLocked(state, ctx.scratch, root) };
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
        defer parent.release();
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;

        state.mu.lockUncancelable(state.io);
        if (parent.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
        var at = start orelse parent.children.items.len;
        const out_of_bounds = (at > parent.children.items.len);
        state.mu.unlock(state.io);
        if (out_of_bounds) return error.NotFound;

        for (specs) |spec| {
            const child = try tree.createChild(state, ctx.scratch, spec, callCtx(ctx));
            defer child.release();
            state.mu.lockUncancelable(state.io);
            if (parent.closed or child.closed) {
                state.mu.unlock(state.io);
                return error.BadResourceId;
            }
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
        defer parent.release();
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        const target = try nodeOf(state, args.item[0], args.item[1]);
        defer target.release();

        state.mu.lockUncancelable(state.io);
        if (parent.closed or target.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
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
        defer parent.release();
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        const at: usize = @intCast(args.position);

        state.mu.lockUncancelable(state.io);
        if (parent.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
        if (at >= parent.children.items.len) {
            state.mu.unlock(state.io);
            return null;
        }
        const child = parent.children.items[at];
        const id_copy = ctx.scratch.dupe(u8, child.id) catch {
            state.mu.unlock(state.io);
            return error.OutOfMemory;
        };
        _ = parent.children.orderedRemove(at);
        child.parent = null;
        const created: Created = .{ child.rid, id_copy, child.kind };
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
        defer parent.release();
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        if (parent.closed) return error.BadResourceId;
        const out = ctx.scratch.alloc(Created, parent.children.items.len) catch return error.OutOfMemory;
        for (parent.children.items, 0..) |child, i| {
            const id_copy = ctx.scratch.dupe(u8, child.id) catch return error.OutOfMemory;
            out[i] = .{ child.rid, id_copy, child.kind };
        }
        return out;
    }

    /// `get` — finds one direct child by wire id, or `null`.
    pub fn get(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        id: []const u8,
    }) MenuError!?Created {
        const parent = try nodeOf(state, args.rid, args.kind);
        defer parent.release();
        if (!parent.kind.isContainer()) return error.UnexpectedMenuKind;
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        if (parent.closed) return error.BadResourceId;
        for (parent.children.items) |child| {
            if (std.mem.eql(u8, child.id, args.id)) {
                const id_copy = ctx.scratch.dupe(u8, child.id) catch return error.OutOfMemory;
                return .{ child.rid, id_copy, child.kind };
            }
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
        defer node.release();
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
        const node = try nodeOf(state, args.rid, .Menu);
        defer node.release();

        state.apply_gate.lockUncancelable(state.io);
        defer state.apply_gate.unlock(state.io);

        const entries = try state.snapshotNode(ctx.scratch, node);
        var had_prev = false;
        var prev_tuple: struct { u53, []const u8 } = undefined;
        state.mu.lockUncancelable(state.io);
        if (node.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
        if (state.app_menu) |prev| {
            if (!prev.closed) {
                const id_copy = ctx.scratch.dupe(u8, prev.id) catch {
                    state.mu.unlock(state.io);
                    return error.OutOfMemory;
                };
                prev_tuple = .{ prev.rid, id_copy };
                had_prev = true;
            }
        }
        state.mu.unlock(state.io);

        tree.syncActivator(state);
        try state.backend.applyAppMenu(.{ .entries = entries });

        state.mu.lockUncancelable(state.io);
        if (node.closed) {
            const restore: ?[]Entry = if (state.app_menu) |prev|
                (if (!prev.closed) cloneEntriesLocked(state.allocator, prev) catch null else null)
            else
                null;
            state.mu.unlock(state.io);
            if (restore) |r| {
                defer freeClonedEntries(state.allocator, r);
                state.backend.applyAppMenu(.{ .entries = r }) catch {};
            } else {
                state.backend.applyAppMenu(.{ .entries = &.{} }) catch {};
            }
            return error.BadResourceId;
        }
        const had_live_prev = had_prev and (if (state.app_menu) |p| !p.closed and p.rid == prev_tuple[0] else false);
        state.app_menu = node;
        state.mu.unlock(state.io);
        return if (had_live_prev) prev_tuple else null;
    }

    /// `set_as_window_menu` — installs the menu as `window`'s menu bar; returns the menu it replaced.
    pub fn set_as_window_menu(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        window: ?[]const u8 = null,
    }) MenuError!?struct { u53, []const u8 } {
        const node = try nodeOf(state, args.rid, .Menu);
        defer node.release();
        const label = args.window orelse "";
        const key = state.allocator.dupe(u8, label) catch return error.OutOfMemory;
        var key_owned = true;
        errdefer if (key_owned) state.allocator.free(key);

        state.apply_gate.lockUncancelable(state.io);
        defer state.apply_gate.unlock(state.io);

        const entries = try state.snapshotNode(ctx.scratch, node);
        var had_prev = false;
        var prev_tuple: struct { u53, []const u8 } = undefined;
        state.mu.lockUncancelable(state.io);
        if (node.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
        state.window_menus.ensureUnusedCapacity(state.allocator, 1) catch {
            state.mu.unlock(state.io);
            return error.OutOfMemory;
        };
        if (state.window_menus.get(label)) |prev| {
            if (!prev.closed) {
                const id_copy = ctx.scratch.dupe(u8, prev.id) catch {
                    state.mu.unlock(state.io);
                    return error.OutOfMemory;
                };
                prev_tuple = .{ prev.rid, id_copy };
                had_prev = true;
            }
        }
        state.mu.unlock(state.io);

        tree.syncActivator(state);
        try state.backend.applyWindowMenu(args.window, .{ .entries = entries });

        state.mu.lockUncancelable(state.io);
        if (node.closed) {
            const restore: ?[]Entry = if (state.window_menus.get(label)) |prev|
                (if (!prev.closed) cloneEntriesLocked(state.allocator, prev) catch null else null)
            else
                null;
            state.mu.unlock(state.io);
            if (restore) |r| {
                defer freeClonedEntries(state.allocator, r);
                state.backend.applyWindowMenu(args.window, .{ .entries = r }) catch {};
            } else {
                state.backend.applyWindowMenu(args.window, .{ .entries = &.{} }) catch {};
            }
            return error.BadResourceId;
        }
        const gop = state.window_menus.getOrPutAssumeCapacity(key);
        const had_live_prev = had_prev and gop.found_existing and !gop.value_ptr.*.closed and gop.value_ptr.*.rid == prev_tuple[0];
        const free_key = gop.found_existing;
        key_owned = false;
        gop.value_ptr.* = node;
        state.mu.unlock(state.io);
        if (free_key) state.allocator.free(key);
        return if (had_live_prev) prev_tuple else null;
    }

    /// `text` — the item's current label.
    pub fn text(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, kind: ItemKind }) MenuError![]const u8 {
        const node = try nodeOf(state, args.rid, args.kind);
        defer node.release();
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        if (node.closed) return error.BadResourceId;
        return ctx.scratch.dupe(u8, node.text) catch return error.OutOfMemory;
    }

    /// `set_text` — replaces the label and re-applies menus referencing this node's tree.
    pub fn set_text(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        text: []const u8,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        defer node.release();
        node.setText(args.text) catch return error.OutOfMemory;
        try state.refreshNode(ctx.scratch, node);
    }

    /// `is_enabled` — whether the item can currently be activated.
    pub fn is_enabled(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, kind: ItemKind }) MenuError!bool {
        _ = ctx;
        const node = try nodeOf(state, args.rid, args.kind);
        defer node.release();
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        if (node.closed) return error.BadResourceId;
        return node.enabled;
    }

    /// `set_enabled` — greys the item out (or re-enables it).
    pub fn set_enabled(ctx: *rpc.Ctx, state: *MenuState, args: struct {
        rid: u53,
        kind: ItemKind,
        enabled: bool,
    }) MenuError!void {
        const node = try nodeOf(state, args.rid, args.kind);
        defer node.release();
        state.mu.lockUncancelable(state.io);
        if (node.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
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
        defer node.release();
        const parsed: ?Accelerator = if (args.accelerator) |raw| (Accelerator.parse(raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAccelerator => return error.InvalidAccelerator,
        }) else null;
        state.mu.lockUncancelable(state.io);
        if (node.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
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
        const node = try nodeOf(state, args.rid, .Check);
        defer node.release();
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        if (node.closed) return error.BadResourceId;
        return node.checked;
    }

    /// `set_checked` — ticks or unticks a check item.
    pub fn set_checked(ctx: *rpc.Ctx, state: *MenuState, args: struct { rid: u53, checked: bool }) MenuError!void {
        const node = try nodeOf(state, args.rid, .Check);
        defer node.release();
        state.mu.lockUncancelable(state.io);
        if (node.closed) {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        }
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
        defer node.release();
        const next_icon = if (args.icon.value) |value| Icon.fromValue(value) else null;
        node.setIcon(next_icon) catch return error.OutOfMemory;
        try state.refreshNode(ctx.scratch, node);
    }
};
