//! `@tauri-apps/api/tray` v2 wire-compatible System Tray plugin (`plugin:tray|*`).
//!
//! Same split as `plugin:menu` (see `src/tauri/menu/mod.zig`): the wire layer is Pure Zig and the
//! only thing a native backend receives is a plain options struct plus the flattened menu snapshot.
//!
//! ```text
//! TrayIcon.new({ icon, tooltip, menu, action })      invoke('plugin:tray|new', { options, handler })
//!         │                                                   │
//!         ▼                                                   ▼
//!   TrayState.create(...) ──► Backend.create(TrayOptions, ?Snapshot)
//!         ▲                                                   │ (GTK status icon / NSStatusItem /
//!         │  trayState.emit(scratch, id, event)                │  Shell_NotifyIconW)
//!    Channel<TrayIconEvent> ◄─────────────────────────────────┘
//! ```
//!
//! Event payloads match `@tauri-apps/api/tray`'s `mapEvent`: `position` / `rect.position` are plain
//! `{x, y}` objects and `rect.size` is `{width, height}` (the JS side wraps them in
//! `PhysicalPosition` / `PhysicalSize`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");

const Channel = @import("../channel.zig").Channel;
const ResourceTable = @import("../resources.zig").ResourceTable;
const menu = @import("../menu/mod.zig");

pub const TrayError = error{
    Unavailable,
    Failed,
    BadResourceId,
    /// `get_by_id` / `remove_by_id` found no tray with that id.
    NotFound,
    OutOfMemory,
};

// ============================================================================
// Wire types
// ============================================================================

/// `@tauri-apps/api/tray` `TrayIconOptions` (`camelCase` on the wire). Only `menu` and `icon` have
/// native equivalents on all three platforms; the rest degrade gracefully (a tooltip on a menu-bar
/// icon is a no-op on macOS, for instance).
pub const TrayIconOptions = struct {
    /// Tray id; generated (`"1"`, `"2"`, …) when omitted.
    id: ?[]const u8 = null,
    /// `(rid, ItemKind)` of an existing `Menu` / `Submenu` resource.
    menu: ?struct { u53, menu.ItemKind } = null,
    /// Status icon (path, bytes or a loaded image).
    icon: ?menu.Icon = null,
    /// Hover text. Rendered on Windows/Linux; ignored by the macOS menu bar.
    tooltip: ?[]const u8 = null,
    /// Text next to the icon. macOS shows it in the menu bar; Windows ignores it.
    title: ?[]const u8 = null,
    /// Where to unpack image data that has to exist as a file (Windows).
    temp_dir_path: ?[]const u8 = null,
    /// Treat the icon as a template image, so macOS tints it for light/dark.
    icon_as_template: ?bool = null,
    /// Open the tray menu on left click.
    menu_on_left_click: ?bool = null,
    /// Deprecated upstream alias of `menu_on_left_click`; kept for wire compatibility.
    show_menu_on_left_click: ?bool = null,
    /// Explicitly clears the tray icon on update (distinct from `icon == null` meaning unchanged).
    clear_icon: bool = false,
    /// Explicitly detaches the tray menu on update (distinct from `menu == null` meaning unchanged).
    clear_menu: bool = false,
    /// Bitmask indicating which fields should be applied during an `update` call.
    update_mask: UpdateMask = .{},

    /// Bitmask telling a tray backend which fields changed in an `update` call.
    pub const UpdateMask = packed struct(u8) {
        /// The icon image or template flag changed.
        icon: bool = true,
        /// The hover tooltip changed.
        tooltip: bool = true,
        /// The title next to the icon changed.
        title: bool = true,
        /// The left-click menu behavior changed.
        menu_on_left_click: bool = true,
        /// The attached menu handle or snapshot changed.
        menu: bool = true,
        /// Reserved padding bits.
        _pad: u3 = 0,
        /// Mask with every updatable field enabled.
        pub const all: UpdateMask = .{};
    };

    /// Decodes the options object `plugin:tray|new` receives.
    pub fn decodeZtsJson(allocator: Allocator, raw: []const u8) rpc.DecodeError!TrayIconOptions {
        const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.UnexpectedToken;
        const obj = if (value == .object) value.object else return error.UnexpectedToken;
        var out: TrayIconOptions = .{};
        var it = obj.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            if (std.mem.eql(u8, key, "id")) {
                out.id = stringOf(v) orelse return error.UnexpectedToken;
            } else if (std.mem.eql(u8, key, "menu")) {
                if (v == .null) continue;
                const tuple = if (v == .array) v.array else return error.UnexpectedToken;
                if (tuple.items.len != 2) return error.UnexpectedToken;
                out.menu = .{ u53Of(tuple.items[0]) orelse return error.UnexpectedToken, itemKindOf(tuple.items[1]) orelse return error.UnknownField };
            } else if (std.mem.eql(u8, key, "icon")) {
                out.icon = if (v == .null) null else (menu.Icon.fromValue(v) orelse return error.UnexpectedToken);
            } else if (std.mem.eql(u8, key, "tooltip")) {
                out.tooltip = if (v == .null) null else (stringOf(v) orelse return error.UnexpectedToken);
            } else if (std.mem.eql(u8, key, "title")) {
                out.title = if (v == .null) null else (stringOf(v) orelse return error.UnexpectedToken);
            } else if (std.mem.eql(u8, key, "tempDirPath")) {
                out.temp_dir_path = if (v == .null) null else (stringOf(v) orelse return error.UnexpectedToken);
            } else if (std.mem.eql(u8, key, "iconAsTemplate")) {
                out.icon_as_template = boolOf(v) orelse return error.UnexpectedToken;
            } else if (std.mem.eql(u8, key, "menuOnLeftClick")) {
                out.menu_on_left_click = boolOf(v) orelse return error.UnexpectedToken;
            } else if (std.mem.eql(u8, key, "showMenuOnLeftClick")) {
                out.show_menu_on_left_click = boolOf(v) orelse return error.UnexpectedToken;
            }
        }
        return out;
    }
};

/// `tauri::tray::TrayIconEvent` as `@tauri-apps/api/tray` reads it.
pub const TrayEvent = struct {
    /// `"Click"` / `"DoubleClick"` / `"Enter"` / `"Move"` / `"Leave"`.
    type: []const u8 = "Click",
    /// Tray the event belongs to.
    id: []const u8,
    /// Cursor position in physical pixels, relative to the screen.
    position: Point = .{},
    /// Bounding box of the tray icon, in physical pixels.
    rect: Rect = .{},
    /// `"Left"` / `"Right"` / `"Middle"` (`Click` & `DoubleClick` only).
    button: ?[]const u8 = null,
    /// `"Up"` / `"Down"` (`Click` only).
    button_state: ?[]const u8 = null,

    /// Cursor position, in physical pixels relative to the screen origin.
    pub const Point = struct {
        /// X in physical pixels.
        x: f64 = 0,
        /// Y in physical pixels.
        y: f64 = 0,
    };
    /// Size of the icon, in physical pixels.
    pub const Size = struct {
        /// Width in physical pixels.
        width: f64 = 0,
        /// Height in physical pixels.
        height: f64 = 0,
    };
    /// Bounding box of the tray icon on screen.
    pub const Rect = struct {
        /// Top-left corner of the icon.
        position: Point = .{},
        /// Size of the icon.
        size: Size = .{},
    };

    /// Convenience constructor for a `Click` event (used by the mock and by tests).
    pub fn click(id: []const u8, x: f64, y: f64, button: []const u8, state: []const u8) TrayEvent {
        return .{ .type = "Click", .id = id, .position = .{ .x = x, .y = y }, .button = button, .button_state = state };
    }
};

/// Receiver for tray interactions (click / double-click / hover).
pub const Emitter = struct {
    /// Opaque pointer passed back to `emit`.
    ctx: ?*anyopaque = null,
    /// Delivers a `TrayEvent` to the JS `Channel<TrayEvent>`.
    emit: *const fn (ctx: ?*anyopaque, event: TrayEvent) void = noop,
    fn noop(_: ?*anyopaque, _: TrayEvent) void {}
};

/// Native tray backend vtable (`NSStatusItem`, `Shell_NotifyIcon`, `GtkStatusIcon`).
pub const Backend = struct {
    /// Opaque pointer handed back to every vtable entry.
    ctx: ?*anyopaque = null,
    /// The native implementation; `StubBackend.vtable` reports `error.Unavailable`.
    vtable: *const VTable,

    /// The operations a native tray backend must provide.
    pub const VTable = struct {
        /// Creates (or replaces) the tray `id`. `menu_snapshot` is the flattened menu, if any.
        create: *const fn (ctx: ?*anyopaque, id: []const u8, options: TrayIconOptions, menu_snapshot: ?menu.Snapshot) TrayError!void,
        /// Applies `options` to an existing tray.
        update: *const fn (ctx: ?*anyopaque, id: []const u8, options: TrayIconOptions, menu_snapshot: ?menu.Snapshot) TrayError!void,
        /// Removes the tray `id`.
        remove: *const fn (ctx: ?*anyopaque, id: []const u8) TrayError!void,
        /// Shows / hides the icon without touching the rest of the tray state.
        set_visible: *const fn (ctx: ?*anyopaque, id: []const u8, visible: bool) TrayError!void,
        /// Registers the interaction receiver (called by `TrayState` before every apply).
        set_emitter: *const fn (ctx: ?*anyopaque, emitter: Emitter) void,
    };

    /// Creates (or replaces) the tray `id`, attaching `snapshot` when given.
    pub fn create(self: Backend, id: []const u8, options: TrayIconOptions, snapshot: ?menu.Snapshot) TrayError!void {
        return self.vtable.create(self.ctx, id, options, snapshot);
    }
    /// Applies options to an existing tray.
    pub fn update(self: Backend, id: []const u8, options: TrayIconOptions, snapshot: ?menu.Snapshot) TrayError!void {
        return self.vtable.update(self.ctx, id, options, snapshot);
    }
    /// Removes the tray and its icon.
    pub fn remove(self: Backend, id: []const u8) TrayError!void {
        return self.vtable.remove(self.ctx, id);
    }
    /// Shows or hides the icon without touching the rest of the state.
    pub fn setVisible(self: Backend, id: []const u8, visible: bool) TrayError!void {
        return self.vtable.set_visible(self.ctx, id, visible);
    }
    /// Registers the interaction receiver; `TrayState` calls this before every apply.
    pub fn setEmitter(self: Backend, emitter: Emitter) void {
        self.vtable.set_emitter(self.ctx, emitter);
    }
};

/// Fallback backend: every operation reports `error.Unavailable`.
pub const StubBackend = struct {
    /// The fallback table: every operation reports `error.Unavailable`.
    pub const vtable = Backend.VTable{
        .create = unavailable,
        .update = unavailable,
        .remove = unavailableRemove,
        .set_visible = unavailableVisible,
        .set_emitter = ignoreEmitter,
    };
    fn ignoreEmitter(_: ?*anyopaque, _: Emitter) void {}
    fn unavailable(_: ?*anyopaque, _: []const u8, _: TrayIconOptions, _: ?menu.Snapshot) TrayError!void {
        return error.Unavailable;
    }
    fn unavailableRemove(_: ?*anyopaque, _: []const u8) TrayError!void {
        return error.Unavailable;
    }
    fn unavailableVisible(_: ?*anyopaque, _: []const u8, _: bool) TrayError!void {
        return error.Unavailable;
    }
};

/// `plugin:tray` state: live trays, attached menu state, and resource table handles.
pub const TrayState = struct {
    /// Allocator that owns the recorded options.
    allocator: Allocator,
    /// IO reactor used for the state mutex.
    io: Io,
    /// Serializes tray state mutations with native backend calls so concurrent updates never invert.
    apply_gate: Io.Mutex = .init,
    /// Synchronizes `trays`, `channels`, and `next_id`. Never hold `mu` while calling
    /// `apply_gate`, `resources.*`, `menu_state.*`, `backend.*`, or `channel.send`.
    mu: Io.Mutex = .init,
    /// Shared `plugin:resources` table: the JS side addresses a tray by handle.
    resources: *ResourceTable,
    /// Menu tree the trays attach to.
    menu_state: *menu.MenuState,
    /// Native backend that actually draws the icons.
    backend: Backend,
    /// Counter behind the generated ids.
    next_id: u32 = 1,
    /// Wire tray id → current options (owned strings).
    trays: std.StringHashMapUnmanaged(TrayRecord) = .empty,
    /// Tray id → event channel.
    channels: std.StringHashMapUnmanaged(EventChannel) = .empty,

    /// Everything the state remembers about one tray.
    pub const TrayRecord = struct {
        /// Owned copy of the last options applied.
        options: OwnedOptions,
        /// `plugin:resources` handle handed to JS (`get_by_id` must return the *same* one).
        rid: u53 = 0,
        /// Whether the tray icon is currently visible.
        visible: bool = true,
    };

    /// Where a tray's interactions are delivered.
    pub const EventChannel = struct {
        /// Channel the JS `handler` listens on; the payload is a `TrayEvent`.
        channel: Channel(TrayEvent),
        /// Caller context captured at creation, so the event carries its window.
        call_ctx: ?core.CallContext = null,
    };

    /// `TrayIconOptions` with every string and icon payload copied into `TrayState.allocator`.
    pub const OwnedOptions = struct {
        /// Tray id slice backed by `id_buf`.
        id: []const u8 = "",
        /// Whether a menu handle is attached.
        has_menu: bool = false,
        /// Resource id of the attached menu.
        menu_rid: u53 = 0,
        /// Kind of the attached menu resource.
        menu_kind: menu.ItemKind = .Menu,
        /// Icon override, with slice payloads backed by `icon_buf`.
        icon: ?menu.Icon = null,
        /// Hover tooltip backed by `tooltip_buf`.
        tooltip: ?[]const u8 = null,
        /// Title backed by `title_buf`.
        title: ?[]const u8 = null,
        /// Temporary directory path backed by `temp_dir_path_buf`.
        temp_dir_path: ?[]const u8 = null,
        /// Whether macOS treats the icon as a template image.
        icon_as_template: ?bool = null,
        /// Whether a left click opens the tray menu.
        menu_on_left_click: ?bool = null,
        /// Deprecated alias of `menu_on_left_click`.
        show_menu_on_left_click: ?bool = null,
        /// Owned heap buffer backing `id`.
        id_buf: ?[]u8 = null,
        /// Owned heap buffer backing `tooltip`.
        tooltip_buf: ?[]u8 = null,
        /// Owned heap buffer backing `title`.
        title_buf: ?[]u8 = null,
        /// Owned heap buffer backing `temp_dir_path`.
        temp_dir_path_buf: ?[]u8 = null,
        /// Owned heap buffer backing `icon.image.path` or `icon.image.bytes`.
        icon_buf: ?[]u8 = null,

        /// Frees every owned buffer held by this options record.
        pub fn deinit(self: *OwnedOptions, allocator: Allocator) void {
            inline for (.{ "id_buf", "tooltip_buf", "title_buf", "temp_dir_path_buf", "icon_buf" }) |name| {
                if (@field(self, name)) |b| allocator.free(b);
            }
            self.* = .{};
        }

        fn replaceOpt(allocator: Allocator, slot: *?[]u8, value: ?[]const u8) Allocator.Error!?[]const u8 {
            const copy: ?[]u8 = if (value) |bytes| try allocator.dupe(u8, bytes) else null;
            if (slot.*) |old| allocator.free(old);
            slot.* = copy;
            return copy;
        }

        fn replaceIcon(self: *OwnedOptions, allocator: Allocator, icon: ?menu.Icon) Allocator.Error!void {
            const cloned = try menu.cloneIcon(allocator, icon);
            if (self.icon_buf) |old| allocator.free(old);
            self.icon_buf = cloned.buf;
            self.icon = cloned.icon;
        }

        /// Copies `options` into an owned record backed by `allocator`.
        pub fn from(allocator: Allocator, options: TrayIconOptions) Allocator.Error!OwnedOptions {
            var out: OwnedOptions = .{
                .has_menu = options.menu != null,
                .menu_rid = if (options.menu) |m| m[0] else 0,
                .menu_kind = if (options.menu) |m| m[1] else .Menu,
                .icon_as_template = options.icon_as_template,
                .menu_on_left_click = options.menu_on_left_click,
                .show_menu_on_left_click = options.show_menu_on_left_click,
            };
            errdefer out.deinit(allocator);
            if (try replaceOpt(allocator, &out.id_buf, options.id)) |s| out.id = s;
            try out.replaceIcon(allocator, options.icon);
            out.tooltip = try replaceOpt(allocator, &out.tooltip_buf, options.tooltip);
            out.title = try replaceOpt(allocator, &out.title_buf, options.title);
            out.temp_dir_path = try replaceOpt(allocator, &out.temp_dir_path_buf, options.temp_dir_path);
            return out;
        }

        /// Re-renders the owned record back into the borrowed wire struct for the backend.
        pub fn toOptions(self: OwnedOptions) TrayIconOptions {
            return .{
                .id = self.id,
                .menu = if (self.has_menu) .{ self.menu_rid, self.menu_kind } else null,
                .icon = self.icon,
                .tooltip = self.tooltip,
                .title = self.title,
                .temp_dir_path = self.temp_dir_path,
                .icon_as_template = self.icon_as_template,
                .menu_on_left_click = self.menu_on_left_click,
                .show_menu_on_left_click = self.show_menu_on_left_click,
            };
        }
    };

    /// Creates empty state that draws through `StubBackend`.
    pub fn init(allocator: Allocator, io: Io, resources: *ResourceTable, menu_state: *menu.MenuState) TrayState {
        return .{ .allocator = allocator, .io = io, .resources = resources, .menu_state = menu_state, .backend = .{ .vtable = &StubBackend.vtable } };
    }

    /// Returns a copy of `self` that draws through `backend`.
    pub fn withBackend(self: TrayState, backend: Backend) TrayState {
        var copy = self;
        copy.backend = backend;
        return copy;
    }

    /// Detaches from `menu_state` and frees the recorded tray options and channels.
    pub fn deinit(self: *TrayState) void {
        self.menu_state.clearTrayObserver(self);
        var it = self.trays.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.options.deinit(self.allocator);
        }
        self.trays.deinit(self.allocator);
        var ch = self.channels.iterator();
        while (ch.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.channels.deinit(self.allocator);
    }

    fn menuSnapshot(self: *TrayState, scratch: Allocator, menu_rid: u53, menu_kind: menu.ItemKind) TrayError!?menu.Snapshot {
        const entries = self.menu_state.snapshotFor(scratch, menu_rid, menu_kind) catch return error.OutOfMemory;
        return .{ .entries = entries orelse return null };
    }

    /// Called by native backends (and the `Mock`) when the user interacts with a tray icon.
    pub fn emit(self: *TrayState, scratch: Allocator, event: TrayEvent) void {
        self.mu.lockUncancelable(self.io);
        const ptr = self.channels.getPtr(event.id) orelse return self.mu.unlock(self.io);
        var entry: EventChannel = ptr.*;
        if (!ptr.channel.closed) ptr.channel.next_index += 1;
        self.mu.unlock(self.io);
        const call_ctx = entry.call_ctx orelse return;
        entry.channel.send(call_ctx.host, call_ctx.window_id, scratch, event) catch {};
    }

    fn syncEmitter(self: *TrayState) void {
        self.backend.setEmitter(.{ .ctx = self, .emit = emitterThunk });
        self.menu_state.setTrayObserver(.{ .ctx = self, .call = menuObserverThunk });
    }

    fn emitterThunk(ctx: ?*anyopaque, event: TrayEvent) void {
        const self: *TrayState = @ptrCast(@alignCast(ctx orelse return));
        self.emit(self.allocator, event);
    }

    fn menuObserverThunk(ctx: ?*anyopaque, scratch: Allocator, menu_rid: u53) menu.MenuError!void {
        const self: *TrayState = @ptrCast(@alignCast(ctx orelse return));
        self.refreshMenuForRid(scratch, menu_rid) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    }

    const RefreshTarget = struct { id: []const u8, menu_rid: u53, menu_kind: menu.ItemKind, opts: TrayIconOptions };

    fn refreshMatching(self: *TrayState, scratch: Allocator, target_rid: ?u53) TrayError!void {
        var targets: std.ArrayListUnmanaged(RefreshTarget) = .empty;
        self.apply_gate.lockUncancelable(self.io);
        defer self.apply_gate.unlock(self.io);
        self.mu.lockUncancelable(self.io);
        var err_out: ?TrayError = null;
        var it = self.trays.iterator();
        while (it.next()) |entry| {
            const opts = entry.value_ptr.options;
            if (!opts.has_menu) continue;
            if (target_rid) |rid| if (opts.menu_rid != rid) continue;
            const id_copy = scratch.dupe(u8, entry.key_ptr.*) catch {
                err_out = error.OutOfMemory;
                break;
            };
            const snap_opts = OwnedOptions.from(scratch, opts.toOptions()) catch {
                err_out = error.OutOfMemory;
                break;
            };
            var wire_opts = snap_opts.toOptions();
            wire_opts.update_mask = .{ .icon = false, .tooltip = false, .title = false, .menu_on_left_click = false, .menu = true };
            targets.append(scratch, .{ .id = id_copy, .menu_rid = opts.menu_rid, .menu_kind = opts.menu_kind, .opts = wire_opts }) catch {
                err_out = error.OutOfMemory;
                break;
            };
        }
        self.mu.unlock(self.io);
        if (err_out) |e| return e;
        if (targets.items.len == 0) return;
        self.syncEmitter();
        for (targets.items) |t| try self.backend.update(t.id, t.opts, try self.menuSnapshot(scratch, t.menu_rid, t.menu_kind));
    }

    /// Re-pushes only trays whose attached menu matches `menu_rid`.
    pub fn refreshMenuForRid(self: *TrayState, scratch: Allocator, menu_rid: u53) TrayError!void {
        return self.refreshMatching(scratch, menu_rid);
    }

    /// Re-pushes every tray menu after a `plugin:menu` mutation.
    pub fn refreshMenus(self: *TrayState, scratch: Allocator) TrayError!void {
        return self.refreshMatching(scratch, null);
    }
};

/// Recording backend used by tests.
pub const Mock = struct {
    /// Which backend entry was called.
    pub const CallKind = enum { create, update, remove, set_visible };
    /// One recorded backend call, with owned copies of everything the backend saw.
    pub const Call = struct {
        /// The entry point that was called.
        kind: CallKind,
        /// Tray id the call targeted.
        id: []const u8,
        /// Flattened menu ids (`len == 0` when no menu snapshot was passed).
        menu_ids: []const []const u8,
        /// Recorded tooltip, if any.
        tooltip: ?[]const u8 = null,
        /// Recorded title, if any.
        title: ?[]const u8 = null,
        /// Recorded visibility flag for `set_visible`.
        visible: ?bool = null,
        /// Update bitmask observed by the backend.
        update_mask: TrayIconOptions.UpdateMask = .{},
        /// Whether `clear_icon` was set on this call.
        clear_icon: bool = false,
        /// Whether `clear_menu` was set on this call.
        clear_menu: bool = false,
    };

    /// Allocator that owns the recorded ids, tooltips and titles.
    allocator: Allocator,
    /// Every backend call, in order.
    calls: std.ArrayListUnmanaged(Call) = .empty,
    /// The receiver the state installed, so `interact()` can replay a click.
    emitter: ?Emitter = null,

    /// Creates a backend that records what it is asked to do.
    pub fn init(allocator: Allocator) Mock {
        return .{ .allocator = allocator };
    }

    /// Frees every recorded call.
    pub fn deinit(self: *Mock) void {
        for (self.calls.items) |call| {
            self.allocator.free(call.id);
            if (call.tooltip) |t| self.allocator.free(t);
            if (call.title) |t| self.allocator.free(t);
            for (call.menu_ids) |id| self.allocator.free(id);
            self.allocator.free(call.menu_ids);
        }
        self.calls.deinit(self.allocator);
    }

    /// The `Backend` view of `self`, ready for `TrayState.withBackend`.
    pub fn backend(self: *Mock) Backend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The most recent call, or `null` when nothing has been applied yet.
    pub fn lastCall(self: *Mock) ?Call {
        return if (self.calls.items.len == 0) null else self.calls.items[self.calls.items.len - 1];
    }

    const vtable = Backend.VTable{ .create = create, .update = update, .remove = remove, .set_visible = setVisible, .set_emitter = setEmitter };
    fn setEmitter(ctx: ?*anyopaque, emitter: Emitter) void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        self.emitter = emitter;
    }
    /// Simulates a user interaction with tray `id`.
    pub fn interact(self: *Mock, event: TrayEvent) void {
        if (self.emitter) |emitter| emitter.emit(emitter.ctx, event);
    }
    fn create(ctx: ?*anyopaque, id: []const u8, options: TrayIconOptions, snapshot: ?menu.Snapshot) TrayError!void {
        return record(ctx, .create, id, options, snapshot);
    }
    fn update(ctx: ?*anyopaque, id: []const u8, options: TrayIconOptions, snapshot: ?menu.Snapshot) TrayError!void {
        return record(ctx, .update, id, options, snapshot);
    }
    fn remove(ctx: ?*anyopaque, id: []const u8) TrayError!void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        try self.calls.append(self.allocator, .{ .kind = .remove, .id = try self.allocator.dupe(u8, id), .menu_ids = try self.allocator.alloc([]const u8, 0) });
    }
    fn setVisible(ctx: ?*anyopaque, id: []const u8, visible: bool) TrayError!void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        try self.calls.append(self.allocator, .{ .kind = .set_visible, .id = try self.allocator.dupe(u8, id), .menu_ids = try self.allocator.alloc([]const u8, 0), .visible = visible });
    }
    fn record(ctx: ?*anyopaque, kind: CallKind, id: []const u8, options: TrayIconOptions, snapshot: ?menu.Snapshot) TrayError!void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        const ids = try self.allocator.alloc([]const u8, if (snapshot) |s| s.entries.len else 0);
        errdefer self.allocator.free(ids);
        for (ids, 0..) |*slot, i| slot.* = try self.allocator.dupe(u8, snapshot.?.entries[i].id);
        try self.calls.append(self.allocator, .{
            .kind = kind,
            .id = try self.allocator.dupe(u8, id),
            .menu_ids = ids,
            .tooltip = if (options.tooltip) |t| try self.allocator.dupe(u8, t) else null,
            .title = if (options.title) |t| try self.allocator.dupe(u8, t) else null,
            .update_mask = options.update_mask,
            .clear_icon = options.clear_icon,
            .clear_menu = options.clear_menu,
        });
    }
};

/// The `plugin:tray|*` RPC namespace (`create`, `update`, `remove`, …).
pub const Commands = struct {
    /// Every command in this namespace starts with this prefix.
    pub const rpc_prefix = "plugin:tray|";
    /// The state type `zts_rpc` resolves per app; identical to `TrayState` here.
    pub const RpcState = TrayState;
    const Created = struct { u53, []const u8 };

    fn callCtx(ctx: *rpc.Ctx) ?core.CallContext {
        return if (ctx.getEnv(core.CallContext)) |ptr| ptr.* else null;
    }

    /// `TrayIcon.new({ options, handler })` — returns `[rid, id]`.
    pub fn new(ctx: *rpc.Ctx, state: *TrayState, args: struct { options: TrayIconOptions = .{}, handler: ?Channel(TrayEvent) = null }) TrayError!Created {
        var options = args.options;
        if (options.id == null) {
            state.mu.lockUncancelable(state.io);
            const seq = state.next_id;
            state.next_id += 1;
            state.mu.unlock(state.io);
            options.id = std.fmt.allocPrint(ctx.scratch, "{d}", .{seq}) catch return error.OutOfMemory;
        }
        const id = options.id.?;
        var owned = TrayState.OwnedOptions.from(state.allocator, options) catch return error.OutOfMemory;
        var committed = false;
        errdefer if (!committed) owned.deinit(state.allocator);

        const key = state.allocator.dupe(u8, id) catch return error.OutOfMemory;
        errdefer if (!committed) state.allocator.free(key);
        const ch_key: ?[]u8 = if (args.handler != null) (state.allocator.dupe(u8, id) catch return error.OutOfMemory) else null;
        errdefer if (!committed) if (ch_key) |ck| state.allocator.free(ck);
        const handle_id = state.allocator.dupe(u8, id) catch return error.OutOfMemory;
        const rid = state.resources.insertOwned(TrayHandle, .{ .allocator = state.allocator, .id = handle_id }) catch {
            state.allocator.free(handle_id);
            return error.OutOfMemory;
        };
        errdefer if (!committed) state.resources.closeRid(rid) catch {};

        var prev_tray_opts: ?TrayState.OwnedOptions = null;
        var prev_rid: u53 = 0;
        var free_new_key = false;
        var free_ch_key: ?[]const u8 = null;
        {
            state.apply_gate.lockUncancelable(state.io);
            defer state.apply_gate.unlock(state.io);
            const snapshot = if (owned.has_menu) try state.menuSnapshot(ctx.scratch, owned.menu_rid, owned.menu_kind) else null;
            state.mu.lockUncancelable(state.io);
            const had_existing = state.trays.contains(id);
            state.trays.ensureUnusedCapacity(state.allocator, 1) catch {
                state.mu.unlock(state.io);
                return error.OutOfMemory;
            };
            if (args.handler != null) state.channels.ensureUnusedCapacity(state.allocator, 1) catch {
                state.mu.unlock(state.io);
                return error.OutOfMemory;
            };
            state.mu.unlock(state.io);

            state.syncEmitter();
            try state.backend.create(id, owned.toOptions(), snapshot);
            errdefer if (!committed and !had_existing) state.backend.remove(id) catch {};

            state.mu.lockUncancelable(state.io);
            const tray_gop = state.trays.getOrPutAssumeCapacity(key);
            if (tray_gop.found_existing) {
                prev_tray_opts = tray_gop.value_ptr.options;
                prev_rid = tray_gop.value_ptr.rid;
                free_new_key = true;
            }
            tray_gop.value_ptr.* = .{ .options = owned, .rid = rid };
            if (args.handler) |h| {
                const ch_gop = state.channels.getOrPutAssumeCapacity(ch_key.?);
                if (ch_gop.found_existing) free_ch_key = ch_key.?;
                ch_gop.value_ptr.* = .{ .channel = h, .call_ctx = callCtx(ctx) };
            } else if (state.channels.fetchRemove(id)) |old_ch| free_ch_key = old_ch.key;
            committed = true;
            state.mu.unlock(state.io);
        }

        if (free_new_key) state.allocator.free(key);
        if (prev_tray_opts) |*previous| previous.deinit(state.allocator);
        if (prev_rid != 0) state.resources.closeRid(prev_rid) catch {};
        if (free_ch_key) |ck| state.allocator.free(ck);
        return .{ rid, id };
    }

    /// `get_by_id` — the handle for a tray id, or `null` when it is gone.
    pub fn get_by_id(ctx: *rpc.Ctx, state: *TrayState, args: struct { id: []const u8 }) TrayError!?u53 {
        _ = ctx;
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        return if (state.trays.getPtr(args.id)) |record| record.rid else null;
    }

    /// `remove_by_id` — destroys the tray and its channel.
    pub fn remove_by_id(ctx: *rpc.Ctx, state: *TrayState, args: struct { id: []const u8 }) TrayError!void {
        _ = ctx;
        state.apply_gate.lockUncancelable(state.io);
        state.mu.lockUncancelable(state.io);
        const removed_tray = state.trays.fetchRemove(args.id) orelse {
            state.mu.unlock(state.io);
            state.apply_gate.unlock(state.io);
            return error.NotFound;
        };
        const removed_ch = state.channels.fetchRemove(args.id);
        state.mu.unlock(state.io);
        state.syncEmitter();
        const remove_res = state.backend.remove(args.id);
        state.apply_gate.unlock(state.io);

        state.allocator.free(removed_tray.key);
        var options = removed_tray.value.options;
        options.deinit(state.allocator);
        if (removed_ch) |entry| state.allocator.free(entry.key);
        try remove_res;
    }

    /// One state change applied to an existing tray.
    pub const Mutation = union(enum) {
        /// Replace or clear the icon.
        icon: ?menu.Icon,
        /// Attach or detach a menu handle.
        menu: ?struct { u53, menu.ItemKind },
        /// Replace or clear the tooltip.
        tooltip: ?[]const u8,
        /// Replace or clear the title.
        title: ?[]const u8,
        /// Replace or clear the temporary icon directory.
        temp_dir_path: ?[]const u8,
        /// Toggle macOS template icon rendering.
        icon_as_template: bool,
        /// Toggle opening the menu on left click.
        show_menu_on_left_click: bool,
        /// Replace or clear the icon and its template flag together.
        icon_with_template: struct { icon: ?menu.Icon, as_template: bool },
    };

    fn maskFor(mutation: Mutation) TrayIconOptions.UpdateMask {
        var m = TrayIconOptions.UpdateMask{ .icon = false, .tooltip = false, .title = false, .menu_on_left_click = false, .menu = false };
        switch (mutation) {
            .icon, .icon_as_template, .icon_with_template => m.icon = true,
            .menu => m.menu = true,
            .tooltip => m.tooltip = true,
            .title => m.title = true,
            .show_menu_on_left_click => m.menu_on_left_click = true,
            .temp_dir_path => {},
        }
        return m;
    }

    fn update(ctx: *rpc.Ctx, state: *TrayState, id: []const u8, mutation: Mutation) TrayError!void {
        state.apply_gate.lockUncancelable(state.io);
        defer state.apply_gate.unlock(state.io);
        state.mu.lockUncancelable(state.io);
        const record = state.trays.getPtr(id) orelse {
            state.mu.unlock(state.io);
            return error.BadResourceId;
        };
        apply(record, state.allocator, mutation) catch |err| {
            state.mu.unlock(state.io);
            return err;
        };
        const snap_owned = TrayState.OwnedOptions.from(ctx.scratch, record.options.toOptions()) catch {
            state.mu.unlock(state.io);
            return error.OutOfMemory;
        };
        state.mu.unlock(state.io);

        var opts = snap_owned.toOptions();
        opts.update_mask = maskFor(mutation);
        opts.clear_icon = switch (mutation) {
            .icon => |i| i == null,
            .icon_with_template => |v| v.icon == null,
            else => false,
        };
        opts.clear_menu = (mutation == .menu and mutation.menu == null);
        const snapshot = if (mutation == .menu and mutation.menu != null)
            try state.menuSnapshot(ctx.scratch, mutation.menu.?[0], mutation.menu.?[1])
        else
            null;
        state.syncEmitter();
        try state.backend.update(id, opts, snapshot);
    }

    fn apply(record: *TrayState.TrayRecord, alloc: Allocator, mutation: Mutation) TrayError!void {
        const o = &record.options;
        switch (mutation) {
            .icon => |icon| o.replaceIcon(alloc, icon) catch return error.OutOfMemory,
            .menu => |m| {
                o.has_menu = m != null;
                if (m) |t| {
                    o.menu_rid = t[0];
                    o.menu_kind = t[1];
                }
            },
            .tooltip => |v| o.tooltip = TrayState.OwnedOptions.replaceOpt(alloc, &o.tooltip_buf, v) catch return error.OutOfMemory,
            .title => |v| o.title = TrayState.OwnedOptions.replaceOpt(alloc, &o.title_buf, v) catch return error.OutOfMemory,
            .temp_dir_path => |v| o.temp_dir_path = TrayState.OwnedOptions.replaceOpt(alloc, &o.temp_dir_path_buf, v) catch return error.OutOfMemory,
            .icon_as_template => |v| o.icon_as_template = v,
            .show_menu_on_left_click => |v| o.show_menu_on_left_click = v,
            .icon_with_template => |v| {
                o.replaceIcon(alloc, v.icon) catch return error.OutOfMemory;
                o.icon_as_template = v.as_template;
            },
        }
    }

    fn idOf(state: *TrayState, rid: u53) TrayError![]const u8 {
        return (state.resources.getPtr(TrayHandle, rid) catch return error.BadResourceId).id;
    }

    /// `set_icon` — replaces the icon image.
    pub fn set_icon(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, icon: menu.JsonArg = .{} }) TrayError!void {
        return update(ctx, state, try idOf(state, args.rid), .{ .icon = if (args.icon.value) |v| menu.Icon.fromValue(v) else null });
    }

    /// `set_menu` — attaches (or detaches, with `null`) the tray's menu.
    pub fn set_menu(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, menu: menu.JsonArg = .{} }) TrayError!void {
        const id = try idOf(state, args.rid);
        const target: ?struct { u53, menu.ItemKind } = if (args.menu.value) |value| blk: {
            const tuple = if (value == .array) value.array else return error.Failed;
            if (tuple.items.len != 2) return error.Failed;
            break :blk .{ u53Of(tuple.items[0]) orelse return error.Failed, itemKindOf(tuple.items[1]) orelse return error.Failed };
        } else null;
        return update(ctx, state, id, .{ .menu = target });
    }

    /// `set_tooltip` — sets the hover text.
    pub fn set_tooltip(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, tooltip: ?[]const u8 = null }) TrayError!void {
        return update(ctx, state, try idOf(state, args.rid), .{ .tooltip = args.tooltip });
    }

    /// `set_title` — sets the text shown next to the icon on macOS.
    pub fn set_title(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, title: ?[]const u8 = null }) TrayError!void {
        return update(ctx, state, try idOf(state, args.rid), .{ .title = args.title });
    }

    /// `set_visible` — shows or hides the icon.
    pub fn set_visible(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, visible: bool }) TrayError!void {
        _ = ctx;
        const id = try idOf(state, args.rid);
        state.apply_gate.lockUncancelable(state.io);
        defer state.apply_gate.unlock(state.io);
        state.mu.lockUncancelable(state.io);
        if (state.trays.getPtr(id)) |record| record.visible = args.visible;
        state.mu.unlock(state.io);
        state.syncEmitter();
        try state.backend.setVisible(id, args.visible);
    }

    /// `set_temp_dir_path` — where the backend may unpack an icon file.
    pub fn set_temp_dir_path(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, path: ?[]const u8 = null }) TrayError!void {
        return update(ctx, state, try idOf(state, args.rid), .{ .temp_dir_path = args.path });
    }

    /// `set_icon_as_template` — treats the icon as a macOS template image.
    pub fn set_icon_as_template(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, as_template: bool }) TrayError!void {
        return update(ctx, state, try idOf(state, args.rid), .{ .icon_as_template = args.as_template });
    }

    /// `set_icon_with_as_template` — replaces the icon and its template flag in one call.
    pub fn set_icon_with_as_template(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, icon: menu.JsonArg = .{}, as_template: bool }) TrayError!void {
        return update(ctx, state, try idOf(state, args.rid), .{ .icon_with_template = .{ .icon = if (args.icon.value) |v| menu.Icon.fromValue(v) else null, .as_template = args.as_template } });
    }

    /// `set_show_menu_on_left_click` — whether a left click opens the menu.
    pub fn set_show_menu_on_left_click(ctx: *rpc.Ctx, state: *TrayState, args: struct { rid: u53, on_left: bool }) TrayError!void {
        return update(ctx, state, try idOf(state, args.rid), .{ .show_menu_on_left_click = args.on_left });
    }
};

/// Opaque `plugin:resources` payload so `tray.close()` resolves the tray by id.
pub const TrayHandle = struct {
    /// Allocator that owns `id`.
    allocator: Allocator,
    /// Wire tray id, so `tray.close()` can find the record again.
    id: []u8,
    /// Frees the tray id (called when the resource table drops the handle).
    pub fn deinit(self: *TrayHandle) void {
        self.allocator.free(self.id);
    }
};

fn stringOf(value: std.json.Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}
fn boolOf(value: std.json.Value) ?bool {
    return if (value == .bool) value.bool else null;
}
fn u53Of(value: std.json.Value) ?u53 {
    return switch (value) {
        .integer => |n| if (n < 0) null else @intCast(n),
        .float => |f| if (f < 0) null else @intFromFloat(f),
        else => null,
    };
}
fn itemKindOf(value: std.json.Value) ?menu.ItemKind {
    const raw = stringOf(value) orelse return null;
    inline for (@typeInfo(menu.ItemKind).@"enum".field_names, 0..) |field_name, index| {
        if (std.mem.eql(u8, raw, field_name)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

test {
    _ = @import("tray_test.zig");
}
