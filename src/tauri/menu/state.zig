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

// ============================================================================
// Tree node (stored inside the shared `plugin:resources` table)
// ============================================================================

/// A menu tree node, stored inside the shared `plugin:resources` table so the JS side addresses it by
/// handle (`rid`). Only menus mutate this; backends see `Snapshot`s instead.
pub const Node = struct {
    /// Owning state; needed to reach the resource table when this node is closed.
    state: *MenuState,
    /// Allocator that owns `id` and `text`.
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
    /// Every string this node owns (freed in `deinit`).
    owned: std.ArrayListUnmanaged([]u8) = .empty,

    /// Frees the id, text and child list. Children are owned by `resources`, not by this call.
    pub fn deinit(self: *Node) void {
        // Detach from the parent so a closed node never leaves a dangling child pointer.
        self.state.detach(self);
        if (self.parent) |p| {
            for (p.children.items, 0..) |child, i| {
                if (child == self) {
                    _ = p.children.orderedRemove(i);
                    break;
                }
            }
        }
        for (self.children.items) |child| child.parent = null;
        self.children.deinit(self.allocator);
        for (self.owned.items) |s| self.allocator.free(s);
        self.owned.deinit(self.allocator);
    }
};

/// `plugin:menu` state: the owned `Node` trees, the handle table that connects them to
/// `plugin:resources`, and the active `Backend`. Every public command starts here.
pub const MenuState = struct {
    /// Allocator that owns the id map and channel entries.
    allocator: Allocator,
    /// IO reactor used for the state mutex.
    io: Io,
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
            node.id = try adopt(node, id);
            return;
        }
        const rendered = try std.fmt.allocPrint(self.allocator, "{d}", .{self.next_id});
        defer self.allocator.free(rendered);
        self.next_id += 1;
        node.id = try adopt(node, rendered);
    }

    fn registerChannel(self: *MenuState, id: []const u8, handler: ?u32, call_ctx: ?core.CallContext) Allocator.Error!void {
        const number = handler orelse return;
        const key = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(key);
        try self.channels.put(self.allocator, key, .{ .channel = Channel([]const u8).init(number), .call_ctx = call_ctx });
    }

    /// Pushes an activation for `id` into its channel (called by native backends / the `Mock`).
    pub fn activate(self: *MenuState, scratch: Allocator, id: []const u8) void {
        const entry = self.channels.getPtr(id) orelse return;
        const call_ctx = entry.call_ctx orelse return;
        entry.channel.send(call_ctx.host, call_ctx.window_id, scratch, id) catch {};
    }

    /// Drops `node` from the app/window registries (called from `Node.deinit`).
    fn detach(self: *MenuState, node: *Node) void {
        if (self.app_menu == node) self.app_menu = null;
        var it = self.window_menus.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != node) continue;
            // `removeByPtr` cannot hand the key back, so remove by key and free it here.
            const key = entry.key_ptr.*;
            _ = self.window_menus.remove(key);
            self.allocator.free(key);
            return;
        }
    }

    fn activatorThunk(ctx: ?*anyopaque, id: []const u8) void {
        const self: *MenuState = @ptrCast(@alignCast(ctx orelse return));
        self.activate(self.allocator, id);
    }

    /// Re-pushes every attached menu to the backend after a mutation.
    pub fn refresh(self: *MenuState, scratch: Allocator) MenuError!void {
        syncActivator(self);
        if (self.app_menu) |root| {
            try self.backend.applyAppMenu(.{ .entries = try snapshotOf(scratch, root) });
        }
        var it = self.window_menus.iterator();
        while (it.next()) |entry| {
            try self.backend.applyWindowMenu(entry.key_ptr.*, .{ .entries = try snapshotOf(scratch, entry.value_ptr.*) });
        }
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

/// Copies a string into the node's owned storage.
pub fn adopt(self: *Node, bytes: []const u8) Allocator.Error![]const u8 {
    const copy = try self.allocator.dupe(u8, bytes);
    errdefer self.allocator.free(copy);
    try self.owned.append(self.allocator, copy);
    return copy;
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
    node.text = adopt(node, options.text orelse switch (kind) {
        .Predefined => if (options.item) |p| p.defaultText() else "",
        else => "",
    }) catch return error.OutOfMemory;

    node.enabled = options.enabled orelse true;
    node.checked = options.checked orelse false;
    node.predefined = options.item;
    node.icon = options.icon;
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
            child.parent = node;
            node.children.append(self.allocator, child) catch return error.OutOfMemory;
        }
    }

    try self.registerChannel(node.id, node.handler, call_ctx);
    return node;
}

/// Resolves a detached resource or creates a child from inline options.
pub fn createChild(self: *MenuState, scratch: Allocator, spec: Spec, call_ctx: ?core.CallContext) MenuError!*Node {
    if (spec.resource) |ref| {
        const existing = self.lookup(ref.rid, ref.kind) orelse return error.BadResourceId;
        if (existing.parent != null) return error.UnexpectedMenuKind;
        return existing;
    }
    const opts = spec.options orelse return error.UnexpectedMenuKind;
    return createNode(self, scratch, inferKind(opts), opts, call_ctx);
}
