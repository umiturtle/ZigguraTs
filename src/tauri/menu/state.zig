//! Owned menu trees, resource registration, and activation routing.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("zts_core");
const Channel = @import("../channel.zig").Channel;
const ResourceTable = @import("../resources.zig").ResourceTable;
const Accelerator = @import("accelerator.zig").Accelerator;
const item = @import("item.zig");
const ItemKind = item.ItemKind;
const Predefined = item.Predefined;
const Icon = item.Icon;
const Options = item.Options;
const Spec = item.Spec;
const MenuError = item.MenuError;
const native = @import("backend.zig");
const Entry = native.Entry;
const EntryKind = native.EntryKind;
const Backend = native.Backend;
const Snapshot = native.Snapshot;
const StubBackend = native.StubBackend;

/// Flattens a tree in pre-order. Entries borrow the nodes' strings, so the snapshot is only valid
/// while the nodes live (every backend consumes it synchronously).
pub fn flatten(allocator: Allocator, root: *const Node) Allocator.Error![]Entry {
    var out: std.ArrayListUnmanaged(Entry) = .empty;
    errdefer out.deinit(allocator);
    try appendEntries(allocator, &out, root, 0);
    return out.toOwnedSlice(allocator);
}

fn appendEntries(allocator: Allocator, out: *std.ArrayListUnmanaged(Entry), node: *const Node, depth: u16) Allocator.Error!void {
    for (node.children.items) |child| {
        try out.append(allocator, .{
            .kind = EntryKind.of(child.kind, child.predefined),
            .id = child.id,
            .text = child.text,
            .enabled = child.enabled,
            .checked = child.checked,
            .accelerator = child.accelerator,
            .depth = depth,
            .predefined = child.predefined,
            .item_kind = child.kind,
        });
        if (child.kind.isContainer()) try appendEntries(allocator, out, child, depth + 1);
    }
}

fn snapshotCloned(scratch: Allocator, root: *const Node) Allocator.Error![]Entry {
    const entries = try flatten(scratch, root);
    for (entries) |*entry| {
        if (entry.id.len > 0) entry.id = try scratch.dupe(u8, entry.id);
        if (entry.text.len > 0) entry.text = try scratch.dupe(u8, entry.text);
    }
    return entries;
}

/// Observer notified after a menu tree mutation so attached trays refresh only matching menus.
pub const TrayObserver = struct {
    /// Opaque pointer passed back to `call`.
    ctx: ?*anyopaque = null,
    /// Invoked outside `MenuState.mu` with the root menu `rid` that changed.
    call: *const fn (ctx: ?*anyopaque, scratch: Allocator, root_rid: u53) MenuError!void,
};

// ============================================================================
// Tree node (stored inside the shared `plugin:resources` table)
// ============================================================================

/// A menu tree node, stored inside the shared `plugin:resources` table so the JS side addresses it by
/// handle (`rid`). Only menus mutate this; backends see `Snapshot`s instead.
pub const Node = struct {
    /// Owning state; needed to reach the resource table when this node is closed.
    state: *MenuState,
    /// Allocator that owns `id_buf`, `text_buf`, `icon_buf`, and `children`.
    allocator: Allocator,
    /// `plugin:resources` handle (set right after insertion; `0` while unregistered).
    rid: u53 = 0,
    /// What the node renders as (plain item, check, icon, submenu, …).
    kind: ItemKind,
    /// Wire id reported on activation, and the key the JS `Channel` is registered under.
    id: []const u8,
    /// Label, including GTK mnemonics (`_File`).
    text: []const u8,
    /// Whether the item can be activated.
    enabled: bool = true,
    /// Check state for `Check` items.
    checked: bool = false,
    /// Keyboard shortcut, or `null`.
    accelerator: ?Accelerator = null,
    /// Set when the item is a predefined (native) role rather than user text.
    predefined: ?Predefined = null,
    /// Icon override, if any.
    icon: ?Icon = null,
    /// `Channel<string>` for this item's activation (`action` in JS).
    handler: ?u32 = null,
    /// Owning container; `null` for a root menu.
    parent: ?*Node = null,
    /// Sub-items in display order (containers only).
    children: std.ArrayListUnmanaged(*Node) = .empty,
    /// Owned heap buffer backing `id` (`&.{}` when empty).
    id_buf: []u8 = &.{},
    /// Owned heap buffer backing `text` (`&.{}` when empty).
    text_buf: []u8 = &.{},
    /// Owned heap buffer backing `icon.image.path` or `icon.image.bytes`, if allocated.
    icon_buf: ?[]u8 = null,

    /// Replaces `text` with an owned copy of `bytes`, preserving the old label on OOM.
    pub fn setText(self: *Node, bytes: []const u8) Allocator.Error!void {
        const next: []u8 = if (bytes.len == 0) &.{} else try self.allocator.dupe(u8, bytes);
        self.state.mu.lockUncancelable(self.state.io);
        const old = self.text_buf;
        self.text_buf = next;
        self.text = next;
        self.state.mu.unlock(self.state.io);
        if (old.len > 0) self.allocator.free(old);
    }

    /// Replaces `icon` with a deep copy owned by `self.allocator`, preserving the old icon on OOM.
    pub fn setIcon(self: *Node, next: ?Icon) Allocator.Error!void {
        const cloned = try item.cloneIcon(self.allocator, next);
        self.state.mu.lockUncancelable(self.state.io);
        const old = self.icon_buf;
        self.icon_buf = cloned.buf;
        self.icon = cloned.icon;
        self.state.mu.unlock(self.state.io);
        if (old) |buf| self.allocator.free(buf);
    }

    fn setId(self: *Node, bytes: []const u8) Allocator.Error!void {
        const next: []u8 = if (bytes.len == 0) &.{} else try self.allocator.dupe(u8, bytes);
        self.state.mu.lockUncancelable(self.state.io);
        const old = self.id_buf;
        self.id_buf = next;
        self.id = next;
        self.state.mu.unlock(self.state.io);
        if (old.len > 0) self.allocator.free(old);
    }

    /// Frees the owned buffers and child list. Children are owned by `resources`, not by this call.
    pub fn deinit(self: *Node) void {
        self.state.mu.lockUncancelable(self.state.io);
        self.state.detachLocked(self);
        if (self.parent) |p| {
            for (p.children.items, 0..) |child, i| {
                if (child == self) {
                    _ = p.children.orderedRemove(i);
                    break;
                }
            }
        }
        for (self.children.items) |child| child.parent = null;
        self.state.mu.unlock(self.state.io);

        self.children.deinit(self.allocator);
        if (self.id_buf.len > 0) self.allocator.free(self.id_buf);
        if (self.text_buf.len > 0) self.allocator.free(self.text_buf);
        if (self.icon_buf) |buf| self.allocator.free(buf);
    }
};

/// `plugin:menu` state: the owned `Node` trees, the handle table that connects them to
/// `plugin:resources`, and the active `Backend`. Every public command starts here.
pub const MenuState = struct {
    /// Allocator that owns the id map and channel entries.
    allocator: Allocator,
    /// IO reactor used for the state mutex.
    io: Io,
    /// Synchronizes `channels`, `app_menu`, `window_menus`, `tray_observer`, `next_id`, and tree edges.
    /// Never hold `mu` while calling `resources.*`, `backend.*`, `tray_observer.call`, or `channel.send`.
    mu: Io.Mutex = .init,
    /// The shared `plugin:resources` table (menu `rid`s live there, like upstream).
    resources: *ResourceTable,
    /// Native backend that applies the snapshots. Starts as `StubBackend`, which records nothing.
    backend: Backend,
    /// `muda::util::next_id` replacement: ids default to `"1"`, `"2"`, …
    next_id: u32 = 1,
    /// Root of the app-wide menu bar, or `null` when none was set.
    app_menu: ?*Node = null,
    /// Per-window menu bars, keyed by window label.
    window_menus: std.StringHashMapUnmanaged(*Node) = .empty,
    /// Menu id → activation channel. Values are fixed-size so the map never reallocates payloads.
    channels: std.StringHashMapUnmanaged(ChannelEntry) = .empty,
    /// Optional observer notified when a menu tree mutates (used by `TrayState`).
    tray_observer: ?TrayObserver = null,

    /// Activation route for one menu id.
    pub const ChannelEntry = struct {
        /// Channel the frontend listens on; the payload is the menu id.
        channel: Channel([]const u8),
        /// Caller context captured when the item was created, so the event carries its window.
        call_ctx: ?core.CallContext = null,
    };

    /// Creates empty state that applies menus through `StubBackend`.
    pub fn init(allocator: Allocator, io: Io, resources: *ResourceTable) MenuState {
        return .{ .allocator = allocator, .io = io, .resources = resources, .backend = Backend{ .vtable = &StubBackend.vtable } };
    }

    /// Returns a copy of `self` that draws through `backend` (the handle is not updated).
    pub fn withBackend(self: MenuState, backend: Backend) MenuState {
        var copy = self;
        copy.backend = backend;
        return copy;
    }

    /// Registers or replaces the tray observer notified after menu tree mutations.
    pub fn setTrayObserver(self: *MenuState, observer: ?TrayObserver) void {
        self.mu.lockUncancelable(self.io);
        self.tray_observer = observer;
        self.mu.unlock(self.io);
    }

    /// Clears the tray observer if it is currently registered with `ctx`.
    pub fn clearTrayObserver(self: *MenuState, ctx: ?*anyopaque) void {
        self.mu.lockUncancelable(self.io);
        if (self.tray_observer) |obs| {
            if (obs.ctx == ctx) self.tray_observer = null;
        }
        self.mu.unlock(self.io);
    }

    /// Frees bookkeeping only: every `Node` is owned by `resources`, so call `resources.deinit()`
    /// **before** this.
    pub fn deinit(self: *MenuState) void {
        var ch = self.channels.iterator();
        while (ch.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.channels.deinit(self.allocator);
        var wm = self.window_menus.iterator();
        while (wm.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.window_menus.deinit(self.allocator);
    }

    /// Assigns `node.id`: user-supplied ids verbatim, otherwise `"1"`, `"2"`, … (`muda`).
    fn assignId(self: *MenuState, node: *Node, explicit: ?[]const u8) Allocator.Error!void {
        if (explicit) |id| {
            try node.setId(id);
            return;
        }
        self.mu.lockUncancelable(self.io);
        const seq = self.next_id;
        self.next_id += 1;
        self.mu.unlock(self.io);
        const rendered = try std.fmt.allocPrint(self.allocator, "{d}", .{seq});
        defer self.allocator.free(rendered);
        try node.setId(rendered);
    }

    fn registerChannel(self: *MenuState, id: []const u8, handler: ?u32, call_ctx: ?core.CallContext) Allocator.Error!void {
        const number = handler orelse return;
        const key = try self.allocator.dupe(u8, id);
        var key_used = false;
        self.mu.lockUncancelable(self.io);
        const gop = self.channels.getOrPut(self.allocator, key) catch |err| {
            self.mu.unlock(self.io);
            self.allocator.free(key);
            return err;
        };
        if (!gop.found_existing) key_used = true;
        gop.value_ptr.* = .{ .channel = Channel([]const u8).init(number), .call_ctx = call_ctx };
        self.mu.unlock(self.io);
        if (!key_used) self.allocator.free(key);
    }

    /// Pushes an activation for `id` into its channel (called by native backends / the `Mock`).
    pub fn activate(self: *MenuState, scratch: Allocator, id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        const ptr = self.channels.getPtr(id) orelse {
            self.mu.unlock(self.io);
            return;
        };
        var entry: ChannelEntry = ptr.*;
        if (!ptr.channel.closed) ptr.channel.next_index += 1;
        self.mu.unlock(self.io);
        const call_ctx = entry.call_ctx orelse return;
        entry.channel.send(call_ctx.host, call_ctx.window_id, scratch, id) catch {};
    }

    /// Drops `node` from the app/window registries (caller holds `self.mu`).
    fn detachLocked(self: *MenuState, node: *Node) void {
        if (self.app_menu == node) self.app_menu = null;
        while (true) {
            var found: ?[]const u8 = null;
            var it = self.window_menus.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == node) {
                    found = entry.key_ptr.*;
                    break;
                }
            }
            const key = found orelse break;
            _ = self.window_menus.remove(key);
            self.allocator.free(key);
        }
    }

    fn activatorThunk(ctx: ?*anyopaque, id: []const u8) void {
        const self: *MenuState = @ptrCast(@alignCast(ctx orelse return));
        self.activate(self.allocator, id);
    }

    /// Re-pushes only the app menu, window menus, or tray observer attached to `mutated`'s root tree.
    pub fn refreshNode(self: *MenuState, scratch: Allocator, mutated: *const Node) MenuError!void {
        var win_labels: std.ArrayListUnmanaged([]const u8) = .empty;
        var entries: []Entry = &.{};
        var want_app = false;
        var has_entries = false;
        var root_rid: u53 = 0;
        var observer: ?TrayObserver = null;

        self.mu.lockUncancelable(self.io);
        var root: *const Node = mutated;
        while (root.parent) |p| root = p;
        root_rid = root.rid;
        want_app = (self.app_menu == root);
        observer = self.tray_observer;

        var it = self.window_menus.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != root) continue;
            const label = scratch.dupe(u8, entry.key_ptr.*) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
            win_labels.append(scratch, label) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
        }

        if (want_app or win_labels.items.len > 0) {
            entries = snapshotCloned(scratch, root) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
            has_entries = true;
        }
        self.mu.unlock(self.io);

        if (has_entries) {
            syncActivator(self);
            const snapshot: Snapshot = .{ .entries = entries };
            if (want_app) try self.backend.applyAppMenu(snapshot);
            for (win_labels.items) |label| try self.backend.applyWindowMenu(label, snapshot);
        }
        if (observer) |obs| try obs.call(obs.ctx, scratch, root_rid);
    }

    /// Re-pushes every attached menu to the backend after a mutation.
    pub fn refresh(self: *MenuState, scratch: Allocator) MenuError!void {
        const WindowSnapshot = struct { label: []const u8, entries: []Entry };
        var app_entries: ?[]Entry = null;
        var windows: std.ArrayListUnmanaged(WindowSnapshot) = .empty;

        self.mu.lockUncancelable(self.io);
        if (self.app_menu) |root| {
            app_entries = snapshotCloned(scratch, root) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
        }
        var it = self.window_menus.iterator();
        while (it.next()) |entry| {
            const label = scratch.dupe(u8, entry.key_ptr.*) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
            const entries = snapshotCloned(scratch, entry.value_ptr.*) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
            windows.append(scratch, .{ .label = label, .entries = entries }) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
        }
        self.mu.unlock(self.io);

        if (app_entries != null or windows.items.len > 0) syncActivator(self);
        if (app_entries) |entries| try self.backend.applyAppMenu(.{ .entries = entries });
        for (windows.items) |w| try self.backend.applyWindowMenu(w.label, .{ .entries = w.entries });
    }

    /// Returns a scratch-owned flattened snapshot for `(rid, kind)`, or `null` if not found.
    pub fn snapshotFor(self: *MenuState, scratch: Allocator, rid: u53, kind: ItemKind) Allocator.Error!?[]Entry {
        const node = self.lookup(rid, kind) orelse return null;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return try snapshotCloned(scratch, node);
    }

    /// Returns a scratch-owned snapshot of a known node (safe for concurrent mutations).
    pub fn snapshotNode(self: *MenuState, scratch: Allocator, node: *const Node) MenuError![]Entry {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return snapshotCloned(scratch, node) catch error.OutOfMemory;
    }

    /// Looks up a node by resource id, verifying the caller's `kind` claim.
    pub fn lookup(self: *MenuState, rid: u53, kind: ItemKind) ?*Node {
        const node = self.resources.getPtr(Node, rid) catch return null;
        if (node.state != self) return null;
        if (node.kind != kind and !(kind.isContainer() and node.kind.isContainer())) return null;
        return node;
    }
};

/// Infers the `ItemKind` of an inline options object (the wire object itself carries no `kind`).
fn inferKind(opts: Options) ItemKind {
    if (opts.items != null) return .Submenu;
    if (opts.item != null) return .Predefined;
    if (opts.checked != null) return .Check;
    if (opts.icon != null) return .Icon;
    return .MenuItem;
}

/// Flattens a menu into entries owned by the caller's scratch allocator.
pub fn snapshotOf(scratch: Allocator, root: *const Node) MenuError![]Entry {
    return flatten(scratch, root) catch error.OutOfMemory;
}

/// Points the backend's activation receiver at this state. Called before every backend call so
/// `withBackend` keeps working no matter when the host attaches the native backend.
pub fn syncActivator(self: *MenuState) void {
    self.backend.setActivator(.{ .ctx = self, .call = MenuState.activatorThunk });
}

/// Builds a node (and its nested children) from decoded options.
pub fn createNode(
    self: *MenuState,
    scratch: Allocator,
    kind: ItemKind,
    options: Options,
    call_ctx: ?core.CallContext,
) MenuError!*Node {
    if (kind == .Predefined and options.item == null) return error.MissingPredefinedItem;

    // Insert a shell first: `ResourceTable` owns the storage, so the `*Node` every tree edge
    // and every `rid` lookup uses is the *table* copy (stable address for the table's lifetime).
    const rid = self.resources.insertOwned(Node, .{
        .state = self,
        .allocator = self.allocator,
        .kind = kind,
        .id = "",
        .text = "",
    }) catch return error.OutOfMemory;
    errdefer self.resources.closeRid(rid) catch {};
    const node = self.resources.getPtr(Node, rid) catch return error.BadResourceId;
    node.rid = rid;

    self.assignId(node, options.id) catch return error.OutOfMemory;
    node.setText(options.text orelse switch (kind) {
        .Predefined => if (options.item) |p| p.defaultText() else "",
        else => "",
    }) catch return error.OutOfMemory;

    node.enabled = options.enabled orelse true;
    node.checked = options.checked orelse false;
    node.predefined = options.item;
    node.setIcon(options.icon) catch return error.OutOfMemory;
    node.handler = options.handler;
    if (options.accelerator) |raw| {
        node.accelerator = Accelerator.parse(raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAccelerator => return error.InvalidAccelerator,
        };
    }

    if (options.items) |specs| {
        for (specs) |spec| {
            const child = try createChild(self, scratch, spec, call_ctx);
            self.mu.lockUncancelable(self.io);
            if (child.parent != null) {
                self.mu.unlock(self.io);
                return error.UnexpectedMenuKind;
            }
            node.children.append(self.allocator, child) catch {
                self.mu.unlock(self.io);
                return error.OutOfMemory;
            };
            child.parent = node;
            self.mu.unlock(self.io);
        }
    }

    try self.registerChannel(node.id, node.handler, call_ctx);
    return node;
}

/// Resolves a detached resource or creates a child from inline options.
pub fn createChild(self: *MenuState, scratch: Allocator, spec: Spec, call_ctx: ?core.CallContext) MenuError!*Node {
    if (spec.resource) |ref| {
        const existing = self.lookup(ref.rid, ref.kind) orelse return error.BadResourceId;
        self.mu.lockUncancelable(self.io);
        const already_attached = (existing.parent != null);
        self.mu.unlock(self.io);
        if (already_attached) return error.UnexpectedMenuKind;
        return existing;
    }
    const opts = spec.options orelse return error.UnexpectedMenuKind;
    return createNode(self, scratch, inferKind(opts), opts, call_ctx);
}
