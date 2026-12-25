//! The native menu contract, flattened entries, and the stub and recording backends.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Accelerator = @import("accelerator.zig").Accelerator;
const item = @import("item.zig");
const ItemKind = item.ItemKind;
const Predefined = item.Predefined;
const Icon = item.Icon;
const NativeIcon = item.NativeIcon;
const Position = item.Position;
const MenuError = item.MenuError;

/// What a backend has to draw for one flattened entry: a submenu, a leaf item, or a separator.
/// Deciding this once (instead of at every backend) is what keeps Cocoa, Win32 and GTK menus
/// structurally identical.
pub const EntryKind = enum {
    /// A `Submenu`: opens its children (`depth + 1`).
    submenu,
    /// A plain / check / icon / predefined item (leaf).
    item,
    /// A `Predefined::Separator`.
    separator,

    /// Classifies an `ItemKind` as a leaf, a submenu or a separator.
    pub fn of(kind: ItemKind, predefined: ?Predefined) EntryKind {
        if (kind == .Submenu) return .submenu;
        if (predefined) |p| if (p == .Separator) return .separator;
        return .item;
    }
};

/// One flattened menu entry — the *only* shape a backend ever sees. Strings are borrowed from the
/// `Node` tree, and `depth` encodes nesting because every native menu API wants a flat list plus an
/// indent level.
pub const Entry = struct {
    /// What the backend should draw.
    kind: EntryKind,
    /// Wire `MenuId` (what `Channel<string>` reports on activation).
    id: []const u8,
    /// Label with mnemonics.
    text: []const u8,
    /// Whether the item can be activated.
    enabled: bool = true,
    /// Check state (`Check` items only).
    checked: bool = false,
    /// Keyboard shortcut shown next to the label, or `null`.
    accelerator: ?Accelerator = null,
    /// 0 for top-level entries, `parent.depth + 1` inside a submenu.
    depth: u16 = 0,
    /// Set for `Predefined` leaves so backends can map them to native roles.
    predefined: ?Predefined = null,
    /// `ItemKind` (`Check` / `Icon` / `MenuItem` / `Predefined`).
    item_kind: ItemKind = .MenuItem,
};

/// A complete menu at one instant, flattened. Built fresh on every `apply*` call rather than mutated
/// in place, so a backend never observes a half-updated menu.
pub const Snapshot = struct {
    /// The flattened menu, in display order (pre-order over the tree).
    entries: []const Entry,

    /// How many entries the backend will draw.
    pub fn len(self: Snapshot) usize {
        return self.entries.len;
    }
};

/// Receiver for menu-item activations. A native backend renders items once and then calls
/// `call(ctx, MenuId)` on every click; the core forwards that `MenuId` into the item's
/// `Channel<string>` (upstream `MenuChannels`). `Mock` stores it so the whole click → IPC path is
/// exercisable without a toolkit.
pub const Activator = struct {
    /// Opaque pointer handed back to `activate`.
    ctx: ?*anyopaque = null,
    /// Receives the wire id of the activated item. Defaults to a no-op.
    call: *const fn (ctx: ?*anyopaque, id: []const u8) void = noop,

    fn noop(_: ?*anyopaque, _: []const u8) void {}
};

/// A native menu backend: an Objective-C / Win32 / GTK implementation plus the function table that
/// `MenuState` drives. The `Mock` backend records snapshots so all three OSes run the same assertions.
pub const Backend = struct {
    /// Opaque pointer handed back to every vtable entry.
    ctx: ?*anyopaque = null,
    /// The native implementation. `StubBackend.vtable` reports `error.Unavailable` for UI operations.
    vtable: *const VTable,

    /// The four operations a native menu backend must provide.
    pub const VTable = struct {
        /// Installs `snapshot` as the app-wide (menu bar) menu.
        apply_app_menu: *const fn (ctx: ?*anyopaque, snapshot: Snapshot) MenuError!void,
        /// Installs `snapshot` as the menu bar of `window` (label; `null` = every window).
        apply_window_menu: *const fn (ctx: ?*anyopaque, window: ?[]const u8, snapshot: Snapshot) MenuError!void,
        /// Shows `snapshot` as a context menu at `at` (`null` = current mouse position).
        popup: *const fn (ctx: ?*anyopaque, window: ?[]const u8, snapshot: Snapshot, at: ?Position) MenuError!void,
        /// Registers the activation receiver (called by `MenuState` before every apply).
        set_activator: *const fn (ctx: ?*anyopaque, activator: Activator) void,
    };

    /// Installs `snapshot` as the app menu.
    pub fn applyAppMenu(self: Backend, snapshot: Snapshot) MenuError!void {
        return self.vtable.apply_app_menu(self.ctx, snapshot);
    }
    /// Installs `snapshot` as the menu bar of `window` (`null` = every window).
    pub fn applyWindowMenu(self: Backend, window: ?[]const u8, snapshot: Snapshot) MenuError!void {
        return self.vtable.apply_window_menu(self.ctx, window, snapshot);
    }
    /// Shows `snapshot` as a context menu at `at` (`null` = the cursor position).
    pub fn popup(self: Backend, window: ?[]const u8, snapshot: Snapshot, at: ?Position) MenuError!void {
        return self.vtable.popup(self.ctx, window, snapshot, at);
    }
    /// Registers the activation receiver. `MenuState` calls this before every apply.
    pub fn setActivator(self: Backend, activator: Activator) void {
        self.vtable.set_activator(self.ctx, activator);
    }
};

/// Fallback backend: every operation reports `error.Unavailable` (headless / unsupported OS).
/// Keeps `plugin:menu` importable without any native toolkit, so DCE still removes it entirely.
pub const StubBackend = struct {
    /// The do-nothing backend used until `withBackend()` installs a real one.
    pub const vtable = Backend.VTable{
        .apply_app_menu = unavailableApp,
        .apply_window_menu = unavailableWindow,
        .popup = unavailablePopup,
        .set_activator = ignoreActivator,
    };
    fn ignoreActivator(_: ?*anyopaque, _: Activator) void {}
    fn unavailableApp(_: ?*anyopaque, _: Snapshot) MenuError!void {
        return error.Unavailable;
    }
    fn unavailableWindow(_: ?*anyopaque, _: ?[]const u8, _: Snapshot) MenuError!void {
        return error.Unavailable;
    }
    fn unavailablePopup(_: ?*anyopaque, _: ?[]const u8, _: Snapshot, _: ?Position) MenuError!void {
        return error.Unavailable;
    }
};

// ============================================================================
// Mock backend — records every snapshot so all 3 OS run the same assertions
// ============================================================================

/// Recording backend used by the tests (and by `HeadlessMock` runs): it stores the last snapshot per
/// window instead of drawing anything, so assertions can be written once against the native shape.
pub const Mock = struct {
    /// Allocator that owns the recorded snapshots.
    allocator: Allocator,
    /// Last snapshot applied as the app menu.
    app_menu: ?[]Entry = null,
    /// Last snapshot applied per window label.
    window_menus: std.StringHashMapUnmanaged([]Entry) = .empty,
    /// Every context-menu popup that was requested.
    popups: std.ArrayListUnmanaged(Popup) = .empty,
    /// How many apply calls were made (assertions on "applied exactly once").
    apply_count: usize = 0,
    /// The activation receiver the state installed, if any.
    activator: ?Activator = null,

    /// One recorded context menu.
    pub const Popup = struct {
        /// Window the popup was opened for, or `null` for "the current one".
        window: ?[]const u8,
        /// Requested position, or `null` for the cursor.
        at: ?Position,
        /// What the backend was asked to draw.
        entries: []Entry,
    };

    /// Creates a backend that records what it is asked to draw.
    pub fn init(allocator: Allocator) Mock {
        return .{ .allocator = allocator };
    }

    /// Frees the recorded snapshots and popups.
    pub fn deinit(self: *Mock) void {
        if (self.app_menu) |entries| freeEntries(self.allocator, entries);
        var it = self.window_menus.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            freeEntries(self.allocator, entry.value_ptr.*);
        }
        self.window_menus.deinit(self.allocator);
        for (self.popups.items) |record| {
            if (record.window) |w| self.allocator.free(w);
            freeEntries(self.allocator, record.entries);
        }
        self.popups.deinit(self.allocator);
    }

    /// The `Backend` view of `self`, ready to hand to `MenuState.withBackend`.
    pub fn backend(self: *Mock) Backend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = Backend.VTable{
        .apply_app_menu = applyApp,
        .apply_window_menu = applyWindow,
        .popup = popup,
        .set_activator = setActivator,
    };

    fn setActivator(ctx: ?*anyopaque, activator: Activator) void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        self.activator = activator;
    }

    /// Simulates a click on the item whose `MenuId` is `id`.
    pub fn click(self: *Mock, id: []const u8) void {
        if (self.activator) |activator| activator.call(activator.ctx, id);
    }

    fn applyApp(ctx: ?*anyopaque, snapshot: Snapshot) MenuError!void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        if (self.app_menu) |old| freeEntries(self.allocator, old);
        self.app_menu = try cloneEntries(self.allocator, snapshot.entries);
        self.apply_count += 1;
    }

    fn applyWindow(ctx: ?*anyopaque, window: ?[]const u8, snapshot: Snapshot) MenuError!void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        const key = if (window) |w| try self.allocator.dupe(u8, w) else try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(key);
        const entries = try cloneEntries(self.allocator, snapshot.entries);
        const gop = self.window_menus.getOrPut(self.allocator, key) catch |err| {
            freeEntries(self.allocator, entries);
            return err;
        };
        if (gop.found_existing) {
            self.allocator.free(key);
            freeEntries(self.allocator, gop.value_ptr.*);
        }
        gop.value_ptr.* = entries;
        self.apply_count += 1;
    }

    fn popup(ctx: ?*anyopaque, window: ?[]const u8, snapshot: Snapshot, at: ?Position) MenuError!void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        try self.popups.append(self.allocator, .{
            .window = if (window) |w| try self.allocator.dupe(u8, w) else null,
            .at = at,
            .entries = try cloneEntries(self.allocator, snapshot.entries),
        });
        self.apply_count += 1;
    }

    fn cloneEntries(allocator: Allocator, entries: []const Entry) Allocator.Error![]Entry {
        const out = try allocator.alloc(Entry, entries.len);
        errdefer allocator.free(out);
        for (entries, 0..) |entry, i| {
            out[i] = entry;
            out[i].id = try allocator.dupe(u8, entry.id);
            out[i].text = try allocator.dupe(u8, entry.text);
        }
        return out;
    }

    fn freeEntries(allocator: Allocator, entries: []Entry) void {
        for (entries) |entry| {
            allocator.free(entry.id);
            allocator.free(entry.text);
        }
        allocator.free(entries);
    }
};
