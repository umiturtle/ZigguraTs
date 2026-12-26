//! macOS system-tray icons via AppKit (`NSStatusItem`), through the Flat C shim in
//! `native_macos_shim.m`.
//!
//! One `NSStatusItem` per tray id. The menu attached to a tray is built by the **menu** backend
//! (`menu/native_macos.zig` → `buildDetached`), so a tray menu click reaches the item's
//! `Channel<string>` through exactly the same activator as a menu-bar click — the tray never
//! re-implements that plumbing.
//!
//! Clicks arrive through `button.target` / `button.action` (`NSEventMaskLeftMouseUp |
//! NSEventMaskRightMouseUp`) and are forwarded into the tray's `Channel<TrayIconEvent>`; the shim
//! pops the attached menu up for right clicks (and for left clicks when
//! `menu_on_left_click`/`show_menu_on_left_click` is set).

const std = @import("std");
const Allocator = std.mem.Allocator;

const tray = @import("zts_tauri").tray;
const menu = @import("zts_tauri").menu;
const menu_macos = @import("../menu/native_macos.zig");
const cstr = @import("../native_cstr.zig");

const Error = tray.TrayError;

const gpa = std.heap.c_allocator;

/// `ZtsTrayEventFn` in the shim: `type` 0 = Click / 1 = DoubleClick, `button` 0 = left / 1 = right.
const EventFn = *const fn (ctx: ?*anyopaque, kind: c_int, button: c_int) callconv(.c) void;

extern "c" fn zts_tray_new(callback: EventFn, ctx: ?*anyopaque, menu_on_left_click: c_int) ?*anyopaque;
extern "c" fn zts_tray_free(raw: ?*anyopaque) void;
extern "c" fn zts_tray_set_menu_on_left_click(raw: ?*anyopaque, enabled: c_int) void;
extern "c" fn zts_tray_set_menu(raw: ?*anyopaque, ns_menu: ?*anyopaque) void;
extern "c" fn zts_tray_set_tooltip(raw: ?*anyopaque, tooltip: ?[*:0]const u8) void;
extern "c" fn zts_tray_set_title(raw: ?*anyopaque, title: ?[*:0]const u8) void;
extern "c" fn zts_tray_set_visible(raw: ?*anyopaque, visible: c_int) void;
extern "c" fn zts_tray_set_image_path(raw: ?*anyopaque, path: ?[*:0]const u8, as_template: c_int) void;
extern "c" fn zts_tray_set_image_bytes(raw: ?*anyopaque, data: ?*const anyopaque, len: usize, as_template: c_int) void;
extern "c" fn zts_tray_set_native_image(raw: ?*anyopaque, native_icon: c_int, as_template: c_int) void;
extern "c" fn zts_tray_set_template(raw: ?*anyopaque, as_template: c_int) void;

extern "c" fn zts_tray_is_visible(raw: ?*anyopaque) c_int;
extern "c" fn zts_tray_tooltip(raw: ?*anyopaque) ?[*:0]u8;
extern "c" fn zts_tray_title(raw: ?*anyopaque) ?[*:0]u8;
extern "c" fn zts_tray_symbol(raw: ?*anyopaque) ?[*:0]u8;
extern "c" fn zts_tray_has_image(raw: ?*anyopaque) c_int;
extern "c" fn zts_tray_is_template(raw: ?*anyopaque) c_int;
extern "c" fn zts_tray_menu_item_count(raw: ?*anyopaque) c_int;
extern "c" fn zts_tray_has_action(raw: ?*anyopaque) c_int;
extern "c" fn zts_tray_click(raw: ?*anyopaque) c_int;
extern "c" fn zts_native_free(ptr: ?*anyopaque) void;

const RcBuf = struct {
    refs: std.atomic.Value(usize) = .init(1),
    data: [:0]u8,

    fn alloc(value: []const u8) Error!*RcBuf {
        const self = gpa.create(RcBuf) catch return error.OutOfMemory;
        errdefer gpa.destroy(self);
        const z = cstr.allocZ(gpa, value) catch return error.OutOfMemory;
        self.* = .{ .data = z };
        return self;
    }
    fn retain(self: *RcBuf) *RcBuf {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    fn release(self: *RcBuf) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            gpa.free(self.data);
            gpa.destroy(self);
        }
    }
};

const RcBytes = struct {
    refs: std.atomic.Value(usize) = .init(1),
    data: []u8,

    fn alloc(value: []const u8) Error!*RcBytes {
        const self = gpa.create(RcBytes) catch return error.OutOfMemory;
        errdefer gpa.destroy(self);
        const copy = gpa.dupe(u8, value) catch return error.OutOfMemory;
        self.* = .{ .data = copy };
        return self;
    }
    fn retain(self: *RcBytes) *RcBytes {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    fn release(self: *RcBytes) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            gpa.free(self.data);
            gpa.destroy(self);
        }
    }
};

const RcMenu = struct {
    refs: std.atomic.Value(usize) = .init(1),
    raw: *anyopaque,

    fn wrap(raw: *anyopaque) Error!*RcMenu {
        const self = gpa.create(RcMenu) catch {
            menu_macos.freeDetached(raw);
            return error.OutOfMemory;
        };
        self.* = .{ .raw = raw };
        return self;
    }
    fn retain(self: *RcMenu) *RcMenu {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    fn release(self: *RcMenu) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            menu_macos.freeDetached(self.raw);
            gpa.destroy(self);
        }
    }
};

const IconState = union(enum) {
    none,
    clear,
    template_only,
    native: menu.NativeIcon,
    path: *RcBuf,
    bytes: *RcBytes,

    fn retain(self: IconState) IconState {
        return switch (self) {
            .path => |b| .{ .path = b.retain() },
            .bytes => |b| .{ .bytes = b.retain() },
            else => self,
        };
    }
    fn release(self: IconState) void {
        switch (self) {
            .path => |b| b.release(),
            .bytes => |b| b.release(),
            else => {},
        }
    }
};

const Dirty = packed struct {
    icon: bool = false,
    icon_template: bool = false,
    tooltip: bool = false,
    title: bool = false,
    menu_on_left_click: bool = false,
    menu: bool = false,
    visible: bool = false,

    fn any(self: Dirty) bool {
        return self.icon or self.icon_template or self.tooltip or self.title or
            self.menu_on_left_click or self.menu or self.visible;
    }
};

const Entry = struct {
    /// Monotonic token passed to ObjC (`@ptrFromInt(uid)`) so stale callbacks never deref freed memory.
    uid: usize,
    id: []const u8, // owned
    handle: *anyopaque,
    visible: bool = true,
    menu_on_left_click: bool = false,
    tooltip: ?*RcBuf = null,
    title: ?*RcBuf = null,
    /// Menu handle from `menu/native_macos.zig buildDetached` (refcounted across concurrent flushes).
    attached: ?*RcMenu = null,
    icon_state: IconState = .none,
    icon_as_template: bool = false,
    dirty: Dirty = .{},
    syncing: bool = false,
    /// Reference count (1 held by `trays` plus 1 per in-flight `flushEntry` or test pin).
    /// `zts_tray_*` calls run while `refs >= 1` guarantees `entry` and `handle` stay valid.
    refs: usize = 1,
    /// Set under `lock` when detached from `trays` so in-flight callers fail cleanly with `NotFound`.
    removed: bool = false,
};

var lock: cstr.SpinLock = .{};
var next_uid: usize = 1;
var trays: std.ArrayListUnmanaged(*Entry) = .empty;
var emitter: tray.Emitter = .{};

fn nextUidLocked() usize {
    const uid = next_uid;
    next_uid +%= 1;
    if (next_uid == 0) next_uid = 1;
    return uid;
}

fn findLocked(id: []const u8) ?*Entry {
    for (trays.items) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}

fn findByUidLocked(uid: usize) ?*Entry {
    for (trays.items) |entry| {
        if (entry.uid == uid) return entry;
    }
    return null;
}

fn onEvent(ctx: ?*anyopaque, kind: c_int, button: c_int) callconv(.c) void {
    const uid: usize = @intFromPtr(ctx orelse return);
    if (uid == 0) return;

    var stack_buf: [128]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |buf| gpa.free(buf);

    lock.acquire();
    const entry = findByUidLocked(uid) orelse {
        lock.release();
        return;
    };
    const id_copy: []const u8 = if (entry.id.len <= stack_buf.len) blk: {
        @memcpy(stack_buf[0..entry.id.len], entry.id);
        break :blk stack_buf[0..entry.id.len];
    } else blk: {
        const dup = gpa.dupe(u8, entry.id) catch {
            lock.release();
            return;
        };
        heap_buf = dup;
        break :blk dup;
    };
    const em = emitter;
    lock.release();

    const name = if (kind == 1) "DoubleClick" else "Click";
    const which = switch (button) {
        1 => "Right",
        2 => "Middle",
        else => "Left",
    };
    em.emit(em.ctx, .{
        .type = name,
        .id = id_copy,
        .button = which,
        .button_state = if (kind == 1) null else "Up",
    });
}

fn prepareIconState(options: tray.TrayIconOptions) Error!?IconState {
    if (!options.update_mask.icon) return null;
    if (options.icon) |image| {
        return switch (image) {
            .native => |native| .{ .native = native },
            .image => |js| switch (js) {
                .path => |path| if (path.len == 0) .clear else .{ .path = try RcBuf.alloc(path) },
                .bytes => |bytes| if (bytes.len == 0) .clear else .{ .bytes = try RcBytes.alloc(bytes) },
                .resource => null, // Needs webview resource table; keep existing image.
            },
        };
    }
    if (options.clear_icon) return .clear;
    return null;
}

fn applyIconState(handle: *anyopaque, state: IconState, as_template: bool) void {
    const template: c_int = @intFromBool(as_template);
    switch (state) {
        .none => {},
        .clear => zts_tray_set_image_path(handle, null, template),
        .template_only => zts_tray_set_template(handle, template),
        .native => |native| zts_tray_set_native_image(handle, @intCast(@backingInt(native)), template),
        .path => |b| zts_tray_set_image_path(handle, b.data.ptr, template),
        .bytes => |b| zts_tray_set_image_bytes(handle, @ptrCast(b.data.ptr), b.data.len, template),
    }
}

fn buildMenuRc(snapshot: menu.Snapshot) Error!*RcMenu {
    const built = menu_macos.buildDetached(snapshot) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => error.Unavailable,
        else => error.Failed,
    };
    return RcMenu.wrap(built);
}

fn applyNew(entry: *Entry, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    if (options.update_mask.icon) {
        const as_template = options.icon_as_template orelse false;
        entry.icon_as_template = as_template;
        if (try prepareIconState(options)) |state| {
            entry.icon_state = state;
            applyIconState(entry.handle, state, as_template);
        } else if (options.icon_as_template != null) {
            zts_tray_set_template(entry.handle, @intFromBool(as_template));
        }
    }

    if (options.update_mask.tooltip) {
        if (options.tooltip) |tooltip| {
            const buf = try RcBuf.alloc(tooltip);
            entry.tooltip = buf;
            zts_tray_set_tooltip(entry.handle, buf.data.ptr);
        }
    }

    if (options.update_mask.title) {
        if (options.title) |title| {
            const buf = try RcBuf.alloc(title);
            entry.title = buf;
            zts_tray_set_title(entry.handle, buf.data.ptr);
        }
    }

    const left_click_menu = options.show_menu_on_left_click orelse options.menu_on_left_click orelse false;
    entry.menu_on_left_click = left_click_menu;
    zts_tray_set_menu_on_left_click(entry.handle, @intFromBool(left_click_menu));

    if (snapshot) |menu_snapshot| {
        if (options.update_mask.menu) {
            const rc_menu = try buildMenuRc(menu_snapshot);
            entry.attached = rc_menu;
            zts_tray_set_menu(entry.handle, menu_macos.nsMenuOf(rc_menu.raw));
        }
    }

    zts_tray_set_visible(entry.handle, @intFromBool(entry.visible));
}

fn destroyEntry(entry: *Entry) void {
    zts_tray_free(entry.handle);
    if (entry.attached) |m| m.release();
    if (entry.tooltip) |t| t.release();
    if (entry.title) |t| t.release();
    entry.icon_state.release();
    gpa.free(entry.id);
    gpa.destroy(entry);
}

fn releaseEntry(entry: *Entry) void {
    lock.acquire();
    entry.refs -= 1;
    const should_destroy = entry.refs == 0;
    lock.release();
    if (should_destroy) destroyEntry(entry);
}

fn flushEntry(entry: *Entry) void {
    while (true) {
        lock.acquire();
        if (entry.removed or !entry.dirty.any()) {
            entry.syncing = false;
            entry.refs -= 1;
            const should_destroy = entry.refs == 0;
            lock.release();
            if (should_destroy) destroyEntry(entry);
            return;
        }
        const todo = entry.dirty;
        entry.dirty = .{};
        const handle = entry.handle;
        const snap_icon = if (todo.icon) entry.icon_state.retain() else IconState.none;
        const snap_tpl = entry.icon_as_template;
        const snap_tip = if (todo.tooltip) (if (entry.tooltip) |t| t.retain() else null) else null;
        const snap_title = if (todo.title) (if (entry.title) |t| t.retain() else null) else null;
        const snap_left = entry.menu_on_left_click;
        const snap_menu = if (todo.menu) (if (entry.attached) |m| m.retain() else null) else null;
        const snap_vis = entry.visible;
        lock.release();

        defer snap_icon.release();
        defer if (snap_tip) |t| t.release();
        defer if (snap_title) |t| t.release();
        defer if (snap_menu) |m| m.release();

        if (todo.icon) {
            applyIconState(handle, snap_icon, snap_tpl);
        } else if (todo.icon_template) {
            zts_tray_set_template(handle, @intFromBool(snap_tpl));
        }
        if (todo.tooltip) zts_tray_set_tooltip(handle, if (snap_tip) |t| t.data.ptr else null);
        if (todo.title) zts_tray_set_title(handle, if (snap_title) |t| t.data.ptr else null);
        if (todo.menu_on_left_click) zts_tray_set_menu_on_left_click(handle, @intFromBool(snap_left));
        if (todo.menu) zts_tray_set_menu(handle, if (snap_menu) |m| menu_macos.nsMenuOf(m.raw) else null);
        if (todo.visible) zts_tray_set_visible(handle, @intFromBool(snap_vis));
    }
}

fn create(_: ?*anyopaque, id: []const u8, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    lock.acquire();
    const exists = findLocked(id) != null;
    const uid = nextUidLocked();
    lock.release();
    if (exists) return update(null, id, options, snapshot);

    var duplicate = false;
    {
        const owned = gpa.dupe(u8, id) catch return error.OutOfMemory;
        var owned_transferred = false;
        errdefer if (!owned_transferred) gpa.free(owned);
        const entry = gpa.create(Entry) catch return error.OutOfMemory;
        var entry_created = false;
        errdefer if (!entry_created) gpa.destroy(entry);
        const menu_on_left_click = options.show_menu_on_left_click orelse options.menu_on_left_click orelse false;
        const handle = zts_tray_new(onEvent, @ptrFromInt(uid), @intFromBool(menu_on_left_click)) orelse return error.Unavailable;
        entry.* = .{ .uid = uid, .id = owned, .handle = handle, .menu_on_left_click = menu_on_left_click };
        owned_transferred = true;
        entry_created = true;
        var entry_owned = true;
        // Publish only after `applyNew` succeeds so `trays` never points at freed memory.
        errdefer if (entry_owned) destroyEntry(entry);

        try applyNew(entry, options, snapshot);

        lock.acquire();
        if (findLocked(id) != null) {
            lock.release();
            duplicate = true;
            entry_owned = false;
            destroyEntry(entry);
        } else {
            trays.append(gpa, entry) catch {
                lock.release();
                return error.OutOfMemory;
            };
            entry_owned = false;
            lock.release();
        }
    }
    if (duplicate) return update(null, id, options, snapshot);
}

fn update(_: ?*anyopaque, id: []const u8, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    lock.acquire();
    const exists = if (findLocked(id)) |entry| !entry.removed else false;
    lock.release();
    if (!exists) return error.NotFound;

    var new_tooltip: ?*RcBuf = null;
    errdefer if (new_tooltip) |t| t.release();
    var new_title: ?*RcBuf = null;
    errdefer if (new_title) |t| t.release();
    var new_menu: ?*RcMenu = null;
    errdefer if (new_menu) |m| m.release();
    var new_icon: ?IconState = null;
    errdefer if (new_icon) |ic| ic.release();

    const clear_tooltip = options.update_mask.tooltip and options.tooltip == null;
    const clear_title = options.update_mask.title and options.title == null;
    const clear_menu = snapshot == null and options.update_mask.menu and options.clear_menu;

    if (options.update_mask.tooltip) {
        if (options.tooltip) |tip| new_tooltip = try RcBuf.alloc(tip);
    }
    if (options.update_mask.title) {
        if (options.title) |title| new_title = try RcBuf.alloc(title);
    }
    new_icon = try prepareIconState(options);
    if (snapshot) |menu_snapshot| {
        if (options.update_mask.menu) new_menu = try buildMenuRc(menu_snapshot);
    }

    var old_tooltip: ?*RcBuf = null;
    var old_title: ?*RcBuf = null;
    var old_menu: ?*RcMenu = null;
    var old_icon: IconState = .none;
    var start_sync = false;

    lock.acquire();
    const entry = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    if (entry.removed) {
        lock.release();
        return error.NotFound;
    }

    if (new_icon) |ic| {
        old_icon = entry.icon_state;
        entry.icon_state = ic;
        new_icon = null;
        entry.icon_as_template = options.icon_as_template orelse false;
        entry.dirty.icon = true;
        entry.dirty.icon_template = false;
    } else if (options.update_mask.icon) {
        if (options.icon_as_template) |tpl| {
            entry.icon_as_template = tpl;
            if (!entry.dirty.icon) entry.dirty.icon_template = true;
        }
    }
    if (new_tooltip) |tip| {
        old_tooltip = entry.tooltip;
        entry.tooltip = tip;
        new_tooltip = null;
        entry.dirty.tooltip = true;
    } else if (clear_tooltip) {
        old_tooltip = entry.tooltip;
        entry.tooltip = null;
        entry.dirty.tooltip = true;
    }
    if (new_title) |title| {
        old_title = entry.title;
        entry.title = title;
        new_title = null;
        entry.dirty.title = true;
    } else if (clear_title) {
        old_title = entry.title;
        entry.title = null;
        entry.dirty.title = true;
    }
    if (options.update_mask.menu_on_left_click) {
        entry.menu_on_left_click = options.show_menu_on_left_click orelse options.menu_on_left_click orelse false;
        entry.dirty.menu_on_left_click = true;
    }
    if (new_menu) |built| {
        old_menu = entry.attached;
        entry.attached = built;
        new_menu = null;
        entry.dirty.menu = true;
    } else if (clear_menu) {
        old_menu = entry.attached;
        entry.attached = null;
        entry.dirty.menu = true;
    }
    if (!entry.syncing and entry.dirty.any()) {
        entry.syncing = true;
        entry.refs += 1;
        start_sync = true;
    }
    lock.release();

    old_icon.release();
    if (old_tooltip) |t| t.release();
    if (old_title) |t| t.release();
    if (old_menu) |m| m.release();

    if (start_sync) flushEntry(entry);
}

fn remove(_: ?*anyopaque, id: []const u8) Error!void {
    var removed: ?*Entry = null;
    lock.acquire();
    for (trays.items, 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        const detached = trays.orderedRemove(i);
        detached.removed = true;
        removed = detached;
        break;
    }
    lock.release();
    if (removed) |entry| releaseEntry(entry);
}

fn setVisible(_: ?*anyopaque, id: []const u8, visible: bool) Error!void {
    var start_sync = false;
    lock.acquire();
    const entry = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    if (entry.removed) {
        lock.release();
        return error.NotFound;
    }
    entry.visible = visible;
    entry.dirty.visible = true;
    if (!entry.syncing) {
        entry.syncing = true;
        entry.refs += 1;
        start_sync = true;
    }
    lock.release();

    if (start_sync) flushEntry(entry);
}

fn setEmitterImpl(_: ?*anyopaque, next: tray.Emitter) void {
    lock.acquire();
    emitter = next;
    lock.release();
}

const vtable = tray.Backend.VTable{
    .create = create,
    .update = update,
    .remove = remove,
    .set_visible = setVisible,
    .set_emitter = setEmitterImpl,
};

/// The AppKit `NSStatusItem` tray backend.
pub fn backend() tray.Backend {
    return .{ .vtable = &vtable };
}

// ============================================================================
// Introspection (tests, hosts)
// ============================================================================

/// Returns the opaque `NSStatusItem` wrapper handle for `id`, if registered.
pub fn statusItemFor(id: []const u8) ?*anyopaque {
    lock.acquire();
    defer lock.release();
    const entry = findLocked(id) orelse return null;
    return entry.handle;
}

/// Clears all registered trays and resets the emitter (for isolated tests).
pub fn resetForTesting() void {
    lock.acquire();
    var old_trays = trays;
    trays = .empty;
    emitter = .{};
    for (old_trays.items) |entry| entry.removed = true;
    lock.release();

    for (old_trays.items) |entry| releaseEntry(entry);
    old_trays.deinit(gpa);
}

// ============================================================================
// Tests — real `NSStatusItem`s (macOS CI runs them; a headless session skips)
// ============================================================================

const testing = std.testing;

fn copyString(allocator: Allocator, raw: ?[*:0]u8) ![]u8 {
    const value = raw orelse return allocator.dupe(u8, "");
    defer zts_native_free(@ptrCast(value));
    return allocator.dupe(u8, std.mem.span(value));
}

test "cocoa tray applies tooltip / title / visibility and one status item per id" {
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    try backend_.create("main", .{ .id = "main", .tooltip = "Z-Ts", .title = "Z-Ts tray" }, null);
    try backend_.create("second", .{ .id = "second" }, null);

    const first = statusItemFor("main") orelse return error.NoStatusItem;
    const second = statusItemFor("second") orelse return error.NoStatusItem;
    try testing.expect(first != second);

    try testing.expectEqual(@as(c_int, 1), zts_tray_is_visible(first));
    try testing.expectEqual(@as(c_int, 1), zts_tray_has_action(first));

    const tooltip = try copyString(testing.allocator, zts_tray_tooltip(first));
    defer testing.allocator.free(tooltip);
    try testing.expectEqualStrings("Z-Ts", tooltip);

    const title = try copyString(testing.allocator, zts_tray_title(first));
    defer testing.allocator.free(title);
    try testing.expectEqualStrings("Z-Ts tray", title);

    try backend_.setVisible("main", false);
    try testing.expectEqual(@as(c_int, 0), zts_tray_is_visible(first));
    try testing.expectEqual(@as(c_int, 1), zts_tray_is_visible(second));

    try backend_.remove("main");
    try testing.expect(statusItemFor("main") == null);
    try testing.expect(statusItemFor("second") != null);
    try testing.expectError(error.NotFound, backend_.setVisible("nope", true));
}

test "cocoa tray reports clicks through the emitter and attaches its menu snapshot" {
    resetForTesting();
    defer resetForTesting();

    const Recorder = struct {
        var count: usize = 0;
        var id_buf: [64]u8 = undefined;
        var id_len: usize = 0;
        var last_type: []const u8 = "";
        var last_button: []const u8 = "";
        fn record(_: ?*anyopaque, event: tray.TrayEvent) void {
            count += 1;
            const n = @min(event.id.len, id_buf.len);
            @memcpy(id_buf[0..n], event.id[0..n]);
            id_len = n;
            last_type = event.type;
            last_button = event.button orelse "";
        }
    };
    Recorder.count = 0;
    Recorder.id_len = 0;
    const backend_ = backend();
    backend_.setEmitter(.{ .emit = Recorder.record });

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "toggle", .text = "Toggle", .depth = 0 },
        .{ .kind = .item, .id = "quit", .text = "Quit", .depth = 0 },
    };
    try backend_.create("main", .{ .id = "main", .title = "Z-Ts" }, .{ .entries = &entries });
    const item = statusItemFor("main") orelse return error.NoStatusItem;

    // The menu was built and installed on the status item.
    try testing.expectEqual(@as(c_int, 2), zts_tray_menu_item_count(item));

    // A real `target`/`action` dispatch, exactly what a click does.
    try testing.expectEqual(@as(c_int, 1), zts_tray_click(item));
    try testing.expectEqual(@as(usize, 1), Recorder.count);
    try testing.expectEqualStrings("main", Recorder.id_buf[0..Recorder.id_len]);
    try testing.expectEqualStrings("Click", Recorder.last_type);
    try testing.expectEqualStrings("Left", Recorder.last_button);

    std.debug.print("OK tray-cocoa checks=4 menu={d}\n", .{zts_tray_menu_item_count(item)});
}

test "cocoa tray icons: path, raw bytes and the native (SF Symbol) table" {
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    try backend_.create("main", .{ .id = "main", .title = "Z-Ts" }, null);
    const item = statusItemFor("main") orelse return error.NoStatusItem;

    // No icon yet: the status item is just the title text.
    try testing.expectEqual(@as(c_int, 0), zts_tray_has_image(item));

    // A stock icon maps to an SF Symbol (macOS 11+).
    try backend_.update("main", .{ .id = "main", .icon = .{ .native = .About } }, null);
    try testing.expectEqual(@as(c_int, 1), zts_tray_has_image(item));
    const symbol = try copyString(testing.allocator, zts_tray_symbol(item));
    defer testing.allocator.free(symbol);
    try testing.expectEqualStrings("info.circle", symbol);

    // `iconAsTemplate` round-trips onto `NSImage.template`.
    try backend_.update("main", .{ .id = "main", .icon = .{ .native = .Quit }, .icon_as_template = true }, null);
    try testing.expectEqual(@as(c_int, 1), zts_tray_is_template(item));

    // Raw bytes that are not an image must not crash and must not leave a bogus image behind.
    try backend_.update("main", .{ .id = "main", .icon = .{ .image = .{ .bytes = "not an image" } } }, null);
    try testing.expectEqual(@as(c_int, 0), zts_tray_has_image(item));
}

test "cocoa tray update preserves icon when null and clears only when clear_icon is set" {
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    try backend_.create("main", .{ .id = "main", .icon = .{ .native = .About } }, null);
    const item = statusItemFor("main") orelse return error.NoStatusItem;
    try testing.expectEqual(@as(c_int, 1), zts_tray_has_image(item));

    // `icon == null` without `clear_icon` leaves the existing icon in place.
    try backend_.update("main", .{ .id = "main", .title = "Still has icon" }, null);
    try testing.expectEqual(@as(c_int, 1), zts_tray_has_image(item));

    // Toggling `icon_as_template` alone updates template flag without wiping the image.
    try backend_.update("main", .{ .id = "main", .icon_as_template = true }, null);
    try testing.expectEqual(@as(c_int, 1), zts_tray_has_image(item));
    try testing.expectEqual(@as(c_int, 1), zts_tray_is_template(item));

    // Explicit `clear_icon = true` clears the image.
    try backend_.update("main", .{ .id = "main", .clear_icon = true }, null);
    try testing.expectEqual(@as(c_int, 0), zts_tray_has_image(item));
}

test "cocoa tray click allows re-entrant removal without deadlock or UAF" {
    resetForTesting();
    defer resetForTesting();

    const Reentrant = struct {
        var id_buf: [64]u8 = undefined;
        var id_len: usize = 0;
        var count: usize = 0;
        fn emit(_: ?*anyopaque, event: tray.TrayEvent) void {
            const n = @min(event.id.len, id_buf.len);
            @memcpy(id_buf[0..n], event.id[0..n]);
            id_len = n;
            count += 1;
            backend().remove(event.id) catch {};
        }
    };
    Reentrant.count = 0;
    Reentrant.id_len = 0;
    const backend_ = backend();
    backend_.setEmitter(.{ .emit = Reentrant.emit });

    try backend_.create("ephemeral", .{ .id = "ephemeral", .title = "Bye" }, null);
    const item = statusItemFor("ephemeral") orelse return error.NoStatusItem;
    try testing.expectEqual(@as(c_int, 1), zts_tray_click(item));
    try testing.expectEqual(@as(usize, 1), Reentrant.count);
    try testing.expectEqualStrings("ephemeral", Reentrant.id_buf[0..Reentrant.id_len]);
    try testing.expect(statusItemFor("ephemeral") == null);
}

test "cocoa tray retains entry across remove until releaseEntry and rejects update after remove" {
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    try backend_.create("pinned", .{ .id = "pinned", .title = "Alive" }, null);

    lock.acquire();
    const maybe_entry = findLocked("pinned");
    if (maybe_entry) |e| e.refs += 1;
    lock.release();
    const entry = maybe_entry orelse return error.NoStatusItem;
    const handle = entry.handle;

    try backend_.remove("pinned");
    try testing.expect(statusItemFor("pinned") == null);
    lock.acquire();
    const was_removed = entry.removed;
    const active_refs = entry.refs;
    lock.release();
    try testing.expect(was_removed);
    try testing.expectEqual(@as(usize, 1), active_refs);
    try testing.expectEqual(@as(c_int, 1), zts_tray_is_visible(handle));

    try testing.expectError(error.NotFound, backend_.update("pinned", .{ .id = "pinned", .title = "Gone" }, null));
    try testing.expectError(error.NotFound, backend_.setVisible("pinned", false));

    releaseEntry(entry);
}

test "cocoa tray update preserves hidden visibility and coalesces dirty fields while syncing" {
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    try backend_.create("main", .{ .id = "main", .tooltip = "old-tip", .title = "old-title" }, null);
    const item = statusItemFor("main") orelse return error.NoStatusItem;

    try backend_.setVisible("main", false);
    try testing.expectEqual(@as(c_int, 0), zts_tray_is_visible(item));

    // Masked tooltip update must not touch visibility.
    try backend_.update("main", .{
        .tooltip = "new-tip",
        .update_mask = .{ .icon = false, .tooltip = true, .title = false, .menu_on_left_click = false, .menu = false },
    }, null);
    try testing.expectEqual(@as(c_int, 0), zts_tray_is_visible(item));
    const tip1 = try copyString(testing.allocator, zts_tray_tooltip(item));
    defer testing.allocator.free(tip1);
    try testing.expectEqualStrings("new-tip", tip1);

    // Coalesce multiple updates while `entry.syncing == true`, then drain via `flushEntry`.
    lock.acquire();
    const entry = findLocked("main") orelse {
        lock.release();
        return error.NoStatusItem;
    };
    entry.syncing = true;
    lock.release();

    try backend_.update("main", .{
        .tooltip = "coalesced-tip",
        .update_mask = .{ .icon = false, .tooltip = true, .title = false, .menu_on_left_click = false, .menu = false },
    }, null);
    try backend_.update("main", .{
        .title = "coalesced-title",
        .update_mask = .{ .icon = false, .tooltip = false, .title = true, .menu_on_left_click = false, .menu = false },
    }, null);

    // Still un-flushed until `flushEntry` runs.
    const tip_before = try copyString(testing.allocator, zts_tray_tooltip(item));
    defer testing.allocator.free(tip_before);
    try testing.expectEqualStrings("new-tip", tip_before);

    lock.acquire();
    try testing.expect(entry.dirty.tooltip and entry.dirty.title and !entry.dirty.visible);
    entry.refs += 1;
    lock.release();
    flushEntry(entry);

    lock.acquire();
    try testing.expect(!entry.syncing);
    try testing.expect(!entry.dirty.any());
    lock.release();

    try testing.expectEqual(@as(c_int, 0), zts_tray_is_visible(item));
    const tip_after = try copyString(testing.allocator, zts_tray_tooltip(item));
    defer testing.allocator.free(tip_after);
    try testing.expectEqualStrings("coalesced-tip", tip_after);
    const title_after = try copyString(testing.allocator, zts_tray_title(item));
    defer testing.allocator.free(title_after);
    try testing.expectEqualStrings("coalesced-title", title_after);
}
