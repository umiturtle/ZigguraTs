//! Linux system-tray icons via GTK3 `GtkStatusIcon`.
//!
//! `GtkStatusIcon` is deprecated (GTK4 removed it) but it is still shipped by every GTK 3.24
//! desktop and — unlike `libayatana-appindicator` — needs **no extra system dependency**, which
//! keeps `zig build -Dgtk=true` working on a bare runner. Upstream `tauri` uses
//! `libappindicator`; the wire layer above is identical either way, so swapping the widget later
//! does not touch the plugin.
//!
//! Each tray is one `GtkStatusIcon` plus a `GtkMenu` built from the tray's menu snapshot with the
//! same builder as the menu bar (`menu/native_gtk.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const tray = @import("zts_tauri").tray;
const menu = @import("zts_tauri").menu;
const gtk = @import("../native_gtk.zig");
const cstr = @import("../native_cstr.zig");
const menu_gtk = @import("../menu/native_gtk.zig");

const Error = tray.TrayError;
const gpa = std.heap.c_allocator;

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

const RcMenu = struct {
    refs: std.atomic.Value(usize) = .init(1),
    raw: *gtk.GtkWidget,

    fn wrap(raw: *gtk.GtkWidget) Error!*RcMenu {
        const self = gpa.create(RcMenu) catch {
            menu_gtk.destroyContextMenu(raw);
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
            menu_gtk.destroyContextMenu(self.raw);
            gpa.destroy(self);
        }
    }
};

const IconState = union(enum) {
    none,
    clear,
    native: menu.NativeIcon,
    path: *RcBuf,

    fn retain(self: IconState) IconState {
        return switch (self) {
            .path => |b| .{ .path = b.retain() },
            else => self,
        };
    }
    fn release(self: IconState) void {
        switch (self) {
            .path => |b| b.release(),
            else => {},
        }
    }
};

const Dirty = packed struct {
    icon: bool = false,
    tooltip: bool = false,
    title: bool = false,
    visible: bool = false,

    fn any(self: Dirty) bool {
        return self.icon or self.tooltip or self.title or self.visible;
    }
};

const Entry = struct {
    uid: usize,
    id: []const u8,
    icon: ?*gtk.GtkStatusIcon = null,
    attached: ?*RcMenu = null,
    visible: bool = true,
    tooltip: ?*RcBuf = null,
    title: ?*RcBuf = null,
    icon_state: IconState = .none,
    dirty: Dirty = .{},
    syncing: bool = false,
    refs: usize = 1,
    removed: bool = false,
};

var lock: cstr.SpinLock = .{};
var next_uid: usize = 1;
var icons: std.ArrayListUnmanaged(*Entry) = .empty;
var emitter: tray.Emitter = .{};

fn findLocked(id: []const u8) ?*Entry {
    for (icons.items) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}

fn findByUidLocked(uid: usize) ?*Entry {
    for (icons.items) |entry| {
        if (entry.uid == uid) return entry;
    }
    return null;
}

fn copyId(id: []const u8, buf: *[128]u8, heap_out: *?[]u8) ?[]const u8 {
    if (id.len <= buf.len) {
        @memcpy(buf[0..id.len], id);
        return buf[0..id.len];
    }
    const duped = gpa.dupe(u8, id) catch return null;
    heap_out.* = duped;
    return duped;
}

fn onActivate(_: ?*gtk.GtkStatusIcon, user_data: ?*anyopaque) callconv(.c) void {
    const uid = @intFromPtr(user_data);
    if (uid == 0) return;
    var id_buf: [128]u8 = undefined;
    var heap_id: ?[]u8 = null;
    defer if (heap_id) |h| gpa.free(h);

    lock.acquire();
    const entry = findByUidLocked(uid) orelse {
        lock.release();
        return;
    };
    const id_copy = copyId(entry.id, &id_buf, &heap_id) orelse {
        lock.release();
        return;
    };
    const em = emitter;
    lock.release();

    em.emit(em.ctx, tray.TrayEvent.click(id_copy, 0, 0, "Left", "Up"));
}

fn onPopupMenu(icon: ?*gtk.GtkStatusIcon, button: gtk.guint, activate_time: gtk.guint, user_data: ?*anyopaque) callconv(.c) void {
    _ = icon;
    _ = button;
    _ = activate_time;
    const uid = @intFromPtr(user_data);
    if (uid == 0) return;
    var id_buf: [128]u8 = undefined;
    var heap_id: ?[]u8 = null;
    defer if (heap_id) |h| gpa.free(h);

    lock.acquire();
    const entry = findByUidLocked(uid) orelse {
        lock.release();
        return;
    };
    const id_copy = copyId(entry.id, &id_buf, &heap_id) orelse {
        lock.release();
        return;
    };
    const em = emitter;
    lock.release();

    // Report the click first (upstream sends `Click` for the right button too) …
    em.emit(em.ctx, tray.TrayEvent.click(id_copy, 0, 0, "Right", "Up"));

    // … then re-lookup in case the emitter removed this tray, and retain the RcMenu across popup.
    lock.acquire();
    const popup_menu: ?*RcMenu = if (findByUidLocked(uid)) |live| blk: {
        if (live.attached) |pm| break :blk pm.retain();
        break :blk null;
    } else null;
    lock.release();

    if (popup_menu) |pm| {
        defer pm.release();
        gtk.gtk_widget_show_all(pm.raw);
        gtk.gtk_menu_popup_at_pointer(@ptrCast(pm.raw), null);
    }
}

/// `Icon.native` → a freedesktop icon name; a `JsImage` path is used verbatim.
fn iconName(icon: menu.Icon) ?[*:0]const u8 {
    return switch (icon) {
        .native => |native| switch (native) {
            .Add => "list-add",
            .Remove => "list-remove",
            .About => "help-about",
            .Services => "applications-system",
            .Separator => null,
            .Copy => "edit-copy",
            .Cut => "edit-cut",
            .Paste => "edit-paste",
            .SelectAll => "edit-select-all",
            .Undo => "edit-undo",
            .Redo => "edit-redo",
            .Minimize => "window-minimize",
            else => null,
        },
        .image => null,
    };
}

fn prepareIconState(options: tray.TrayIconOptions) Error!?IconState {
    if (!options.update_mask.icon) return null;
    if (options.icon) |spec| {
        return switch (spec) {
            .native => |native| .{ .native = native },
            .image => |image| switch (image) {
                .path => |path| if (path.len == 0) .clear else .{ .path = try RcBuf.alloc(path) },
                .bytes, .resource => null,
            },
        };
    }
    if (options.clear_icon) return .clear;
    return null;
}

fn createIcon(state: IconState) ?*gtk.GtkStatusIcon {
    switch (state) {
        .native => |native| if (iconName(.{ .native = native })) |name| {
            if (gtk.gtk_status_icon_new_from_icon_name(name)) |status_icon| return status_icon;
        },
        .path => |b| if (gtk.gtk_status_icon_new_from_file(b.data.ptr)) |status_icon| return status_icon,
        .none, .clear => {},
    }
    return gtk.gtk_status_icon_new();
}

fn applyIconState(icon: *gtk.GtkStatusIcon, state: IconState) void {
    switch (state) {
        .none => {},
        .clear => gtk.gtk_status_icon_set_from_pixbuf(icon, null),
        .native => |native| if (iconName(.{ .native = native })) |name| {
            gtk.gtk_status_icon_set_from_icon_name(icon, name);
        },
        .path => |b| gtk.gtk_status_icon_set_from_file(icon, b.data.ptr),
    }
}

fn destroyEntry(entry: *Entry) void {
    if (entry.icon) |icon| gtk.g_object_unref(@ptrCast(icon));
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

fn buildMenuRc(snapshot: menu.Snapshot) Error!*RcMenu {
    const built = menu_gtk.buildContextMenu(snapshot.entries) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => error.Unavailable,
        else => error.Failed,
    };
    return RcMenu.wrap(built);
}

fn flushEntry(entry: *Entry) void {
    while (true) {
        lock.acquire();
        if (entry.removed or !entry.dirty.any() or entry.icon == null) {
            entry.syncing = false;
            entry.refs -= 1;
            const should_destroy = entry.refs == 0;
            lock.release();
            if (should_destroy) destroyEntry(entry);
            return;
        }
        const todo = entry.dirty;
        entry.dirty = .{};
        const ic = entry.icon.?;
        _ = gtk.g_object_ref(@ptrCast(ic));
        const snap_icon = if (todo.icon) entry.icon_state.retain() else IconState.none;
        const snap_tip = if (todo.tooltip) (if (entry.tooltip) |t| t.retain() else null) else null;
        const snap_title = if (todo.title) (if (entry.title) |t| t.retain() else null) else null;
        const snap_vis = entry.visible;
        lock.release();

        defer gtk.g_object_unref(@ptrCast(ic));
        defer snap_icon.release();
        defer if (snap_tip) |t| t.release();
        defer if (snap_title) |t| t.release();

        if (todo.icon) applyIconState(ic, snap_icon);
        if (todo.tooltip) gtk.gtk_status_icon_set_tooltip_text(ic, if (snap_tip) |t| t.data.ptr else null);
        if (todo.title) gtk.gtk_status_icon_set_title(ic, if (snap_title) |t| t.data.ptr else "");
        if (todo.visible) gtk.gtk_status_icon_set_visible(ic, @intFromBool(snap_vis));
    }
}

fn create(_: ?*anyopaque, id: []const u8, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    lock.acquire();
    const exists = findLocked(id) != null;
    lock.release();
    if (exists) return update(null, id, options, snapshot);

    var duplicate = false;
    {
        const owned = gpa.dupe(u8, id) catch return error.OutOfMemory;
        const entry = gpa.create(Entry) catch {
            gpa.free(owned);
            return error.OutOfMemory;
        };

        lock.acquire();
        const uid = next_uid;
        next_uid += 1;
        lock.release();

        entry.* = .{ .uid = uid, .id = owned };
        var entry_owned = true;
        errdefer if (entry_owned) destroyEntry(entry);

        if (options.tooltip) |tooltip| entry.tooltip = try RcBuf.alloc(tooltip);
        if (options.title) |title| entry.title = try RcBuf.alloc(title);
        if (snapshot) |menu_snapshot| entry.attached = try buildMenuRc(menu_snapshot);
        if (try prepareIconState(options)) |state| entry.icon_state = state;

        const icon = createIcon(entry.icon_state) orelse return error.Unavailable;
        entry.icon = icon;
        if (entry.tooltip) |t| gtk.gtk_status_icon_set_tooltip_text(icon, t.data.ptr);
        if (entry.title) |t| gtk.gtk_status_icon_set_title(icon, t.data.ptr);
        gtk.gtk_status_icon_set_visible(icon, @intFromBool(entry.visible));
        _ = gtk.g_signal_connect_data(@ptrCast(icon), "activate", @ptrCast(&onActivate), @ptrFromInt(uid), null, 0);
        _ = gtk.g_signal_connect_data(@ptrCast(icon), "popup-menu", @ptrCast(&onPopupMenu), @ptrFromInt(uid), null, 0);

        lock.acquire();
        if (findLocked(id) != null) {
            lock.release();
            entry_owned = false;
            destroyEntry(entry);
            duplicate = true;
        } else {
            icons.append(gpa, entry) catch {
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
    if (!gtk.ensureInit()) return error.Unavailable;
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
    const want_clear_menu = snapshot == null and options.update_mask.menu and options.clear_menu;

    if (options.update_mask.tooltip) {
        if (options.tooltip) |t| new_tooltip = try RcBuf.alloc(t);
    }
    if (options.update_mask.title) {
        if (options.title) |t| new_title = try RcBuf.alloc(t);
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
    const live = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    if (live.removed) {
        lock.release();
        return error.NotFound;
    }
    if (new_icon) |ic| {
        old_icon = live.icon_state;
        live.icon_state = ic;
        new_icon = null;
        live.dirty.icon = true;
    }
    if (new_tooltip) |t| {
        old_tooltip = live.tooltip;
        live.tooltip = t;
        new_tooltip = null;
        live.dirty.tooltip = true;
    } else if (clear_tooltip) {
        old_tooltip = live.tooltip;
        live.tooltip = null;
        live.dirty.tooltip = true;
    }
    if (new_title) |t| {
        old_title = live.title;
        live.title = t;
        new_title = null;
        live.dirty.title = true;
    } else if (clear_title) {
        old_title = live.title;
        live.title = null;
        live.dirty.title = true;
    }
    if (new_menu) |m| {
        old_menu = live.attached;
        live.attached = m;
        new_menu = null;
    } else if (want_clear_menu) {
        old_menu = live.attached;
        live.attached = null;
    }
    if (!live.syncing and live.dirty.any()) {
        live.syncing = true;
        live.refs += 1;
        start_sync = true;
    }
    lock.release();

    old_icon.release();
    if (old_tooltip) |t| t.release();
    if (old_title) |t| t.release();
    if (old_menu) |m| m.release();

    if (start_sync) flushEntry(live);
}

fn remove(_: ?*anyopaque, id: []const u8) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    var removed: ?*Entry = null;
    lock.acquire();
    for (icons.items, 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        const detached = icons.orderedRemove(i);
        detached.removed = true;
        removed = detached;
        break;
    }
    lock.release();
    if (removed) |entry| releaseEntry(entry);
}

fn setVisible(_: ?*anyopaque, id: []const u8, visible: bool) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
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

pub fn backend() tray.Backend {
    return .{ .vtable = &vtable };
}

/// Test helper: the live `GtkStatusIcon` for `id`.
pub fn statusIconFor(id: []const u8) ?*gtk.GtkStatusIcon {
    lock.acquire();
    defer lock.release();
    const entry = findLocked(id) orelse return null;
    return entry.icon;
}

/// Test helper: the live popup `GtkMenu` attached to `id`, if any.
pub fn menuFor(id: []const u8) ?*gtk.GtkWidget {
    lock.acquire();
    defer lock.release();
    const entry = findLocked(id) orelse return null;
    return if (entry.attached) |m| m.raw else null;
}

/// Test helper: stored tooltip for `id`, if any.
pub fn tooltipFor(id: []const u8) ?[]const u8 {
    lock.acquire();
    defer lock.release();
    const entry = findLocked(id) orelse return null;
    return if (entry.tooltip) |t| t.data else null;
}

/// Test helper: stored title for `id`, if any.
pub fn titleFor(id: []const u8) ?[]const u8 {
    lock.acquire();
    defer lock.release();
    const entry = findLocked(id) orelse return null;
    return if (entry.title) |t| t.data else null;
}

pub fn resetForTesting() void {
    menu_gtk.popdown();
    lock.acquire();
    var old_icons = icons;
    icons = .empty;
    emitter = .{};
    next_uid = 1;
    for (old_icons.items) |entry| entry.removed = true;
    lock.release();
    for (old_icons.items) |entry| releaseEntry(entry);
    old_icons.deinit(gpa);
}

// ============================================================================
// Tests (a real `GtkStatusIcon`; CI runs these under Xvfb)
// ============================================================================

const testing = std.testing;

test "gtk tray creates one status icon per id and applies tooltip / title / visibility" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    const options = tray.TrayIconOptions{ .id = "main", .tooltip = "Z-Ts", .title = "Z-Ts tray" };
    try backend_.create("main", options, null);
    try backend_.create("second", .{ .id = "second" }, null);

    const first = statusIconFor("main") orelse return error.NoStatusIcon;
    const second = statusIconFor("second") orelse return error.NoStatusIcon;
    try testing.expect(first != second);
    try testing.expect(gtk.gtk_status_icon_get_visible(first) != 0);

    try backend_.setVisible("main", false);
    try testing.expectEqual(@as(gtk.gboolean, 0), gtk.gtk_status_icon_get_visible(first));
    try testing.expect(gtk.gtk_status_icon_get_visible(second) != 0);

    try backend_.remove("main");
    try testing.expect(statusIconFor("main") == null);
    try testing.expect(statusIconFor("second") != null);

    try testing.expectError(error.NotFound, backend_.setVisible("nope", true));
}

test "gtk tray reports clicks through the emitter and attaches the menu snapshot" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const Recorder = struct {
        var count: usize = 0;
        var id_buf: [64]u8 = undefined;
        var last_id: []const u8 = "";
        var last_type: []const u8 = "";
        fn record(_: ?*anyopaque, event: tray.TrayEvent) void {
            count += 1;
            const n = @min(event.id.len, id_buf.len);
            @memcpy(id_buf[0..n], event.id[0..n]);
            last_id = id_buf[0..n];
            last_type = event.type;
        }
    };
    Recorder.count = 0;
    const backend_ = backend();
    backend_.setEmitter(.{ .emit = Recorder.record });

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "toggle", .text = "Toggle", .depth = 0 },
    };
    try backend_.create("main", .{ .id = "main", .title = "Z-Ts" }, .{ .entries = &entries });
    const icon = statusIconFor("main") orelse return error.NoStatusIcon;

    gtk.g_signal_emit_by_name(@ptrCast(icon), "activate");
    try testing.expectEqual(@as(usize, 1), Recorder.count);
    try testing.expectEqualStrings("main", Recorder.last_id);
    try testing.expectEqualStrings("Click", Recorder.last_type);
}

test "gtk tray supports icon update, preserve, clear, clear_menu, and re-entrant popup remove" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "quit", .text = "Quit", .depth = 0 },
    };
    try backend_.create("main", .{ .id = "main", .tooltip = "init" }, .{ .entries = &entries });
    try testing.expect(menuFor("main") != null);

    // Icon update: preserve when icon == null & clear_icon == false; update native; clear explicitly.
    try backend_.update("main", .{ .icon = null, .clear_icon = false }, null);
    try backend_.update("main", .{
        .icon = .{ .native = .Add },
        .update_mask = .{ .icon = true, .tooltip = false, .title = false, .menu_on_left_click = false, .menu = false },
    }, null);
    try backend_.update("main", .{
        .icon = null,
        .clear_icon = true,
        .clear_menu = true,
        .update_mask = .{ .icon = true, .tooltip = false, .title = false, .menu_on_left_click = false, .menu = true },
    }, null);
    try testing.expect(menuFor("main") == null);

    // Re-attach menu and remove inside popup-menu emitter callback without UAF.
    const Remover = struct {
        var count: usize = 0;
        fn onEvent(_: ?*anyopaque, event: tray.TrayEvent) void {
            count += 1;
            backend().remove(event.id) catch {};
        }
    };
    Remover.count = 0;
    backend_.setEmitter(.{ .emit = Remover.onEvent });
    try backend_.update("main", .{
        .update_mask = .{ .icon = false, .tooltip = false, .title = false, .menu_on_left_click = false, .menu = true },
    }, .{ .entries = &entries });
    const icon = statusIconFor("main") orelse return error.NoStatusIcon;
    gtk.g_signal_emit_by_name(@ptrCast(icon), "popup-menu", @as(gtk.guint, 3), @as(gtk.guint, 0));
    try testing.expectEqual(@as(usize, 1), Remover.count);
    try testing.expect(statusIconFor("main") == null);
}

test "gtk tray clears tooltip and title on masked null updates" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    try backend_.create("main", .{ .id = "main", .tooltip = "hello", .title = "world" }, null);
    const icon = statusIconFor("main") orelse return error.NoStatusIcon;

    try testing.expectEqualStrings("hello", tooltipFor("main").?);
    try testing.expectEqualStrings("world", titleFor("main").?);
    const raw_tip_before = gtk.gtk_status_icon_get_tooltip_text(icon);
    try testing.expect(raw_tip_before != null);
    defer if (raw_tip_before) |p| gtk.g_free(@ptrCast(p));
    try testing.expectEqualStrings("hello", std.mem.span(raw_tip_before.?));
    try testing.expectEqualStrings("world", std.mem.span(gtk.gtk_status_icon_get_title(icon).?));

    try backend_.update("main", .{
        .tooltip = null,
        .title = null,
        .update_mask = .{ .icon = false, .tooltip = true, .title = true, .menu_on_left_click = false, .menu = false },
    }, null);
    try testing.expect(tooltipFor("main") == null);
    try testing.expect(titleFor("main") == null);

    const raw_tip_after = gtk.gtk_status_icon_get_tooltip_text(icon);
    if (raw_tip_after) |p| gtk.g_free(@ptrCast(p));
    try testing.expect(raw_tip_after == null);
    const raw_title_after = gtk.gtk_status_icon_get_title(icon);
    try testing.expect(raw_title_after != null);
    try testing.expectEqualStrings("", std.mem.span(raw_title_after.?));
}

test "gtk tray update preserves hidden visibility, coalesces dirty fields, and defers remove while syncing" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const backend_ = backend();
    try backend_.create("main", .{ .id = "main", .tooltip = "old-tip", .title = "old-title" }, null);
    const icon = statusIconFor("main") orelse return error.NoStatusIcon;

    try backend_.setVisible("main", false);
    try testing.expectEqual(@as(gtk.gboolean, 0), gtk.gtk_status_icon_get_visible(icon));

    // Masked tooltip update must preserve visibility == false.
    try backend_.update("main", .{
        .tooltip = "new-tip",
        .update_mask = .{ .icon = false, .tooltip = true, .title = false, .menu_on_left_click = false, .menu = false },
    }, null);
    try testing.expectEqual(@as(gtk.gboolean, 0), gtk.gtk_status_icon_get_visible(icon));
    const tip1 = gtk.gtk_status_icon_get_tooltip_text(icon);
    defer if (tip1) |p| gtk.g_free(@ptrCast(p));
    try testing.expect(tip1 != null);
    try testing.expectEqualStrings("new-tip", std.mem.span(tip1.?));

    // Queue multiple dirty updates while `entry.syncing == true`.
    lock.acquire();
    const entry = findLocked("main") orelse {
        lock.release();
        return error.NoStatusIcon;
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
    const tip_before = gtk.gtk_status_icon_get_tooltip_text(icon);
    defer if (tip_before) |p| gtk.g_free(@ptrCast(p));
    try testing.expect(tip_before != null);
    try testing.expectEqualStrings("new-tip", std.mem.span(tip_before.?));

    lock.acquire();
    try testing.expect(entry.dirty.tooltip and entry.dirty.title and !entry.dirty.visible);
    entry.refs += 1;
    lock.release();
    flushEntry(entry);

    lock.acquire();
    try testing.expect(!entry.syncing);
    try testing.expect(!entry.dirty.any());
    lock.release();

    try testing.expectEqual(@as(gtk.gboolean, 0), gtk.gtk_status_icon_get_visible(icon));
    const tip_after = gtk.gtk_status_icon_get_tooltip_text(icon);
    defer if (tip_after) |p| gtk.g_free(@ptrCast(p));
    try testing.expect(tip_after != null);
    try testing.expectEqualStrings("coalesced-tip", std.mem.span(tip_after.?));
    try testing.expectEqualStrings("coalesced-title", std.mem.span(gtk.gtk_status_icon_get_title(icon).?));

    // Remove while `syncing == true` defers destruction until `flushEntry` returns.
    lock.acquire();
    entry.syncing = true;
    entry.refs += 1;
    lock.release();
    try backend_.remove("main");
    try testing.expect(statusIconFor("main") == null);
    lock.acquire();
    try testing.expect(entry.removed);
    try testing.expectEqual(@as(usize, 1), entry.refs);
    lock.release();
    flushEntry(entry);
}
