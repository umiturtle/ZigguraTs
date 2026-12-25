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

const Entry = struct {
    uid: usize,
    id: []const u8,
    icon: ?*gtk.GtkStatusIcon = null,
    menu: ?*gtk.GtkWidget = null,
    visible: bool = true,
    tooltip: ?[]const u8 = null,
    title: ?[]const u8 = null,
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

    // … then re-lookup in case the emitter removed this tray, and hold a ref across popup.
    lock.acquire();
    const popup_menu: ?*gtk.GtkWidget = if (findByUidLocked(uid)) |live| blk: {
        if (live.menu) |pm| {
            _ = gtk.g_object_ref(@ptrCast(pm));
            break :blk pm;
        }
        break :blk null;
    } else null;
    lock.release();

    if (popup_menu) |pm| {
        defer gtk.g_object_unref(@ptrCast(pm));
        gtk.gtk_widget_show_all(pm);
        gtk.gtk_menu_popup_at_pointer(@ptrCast(pm), null);
    }
}

/// `Icon.native` → a freedesktop icon name; a `JsImage` path is used verbatim.
fn iconName(icon: menu.Icon) ?[]const u8 {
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

fn createIcon(options: tray.TrayIconOptions) Error!?*gtk.GtkStatusIcon {
    if (options.icon) |icon| {
        switch (icon) {
            .native => |native| {
                if (iconName(.{ .native = native })) |name| {
                    const z = cstr.allocZ(gpa, name) catch return error.OutOfMemory;
                    defer gpa.free(z);
                    if (gtk.gtk_status_icon_new_from_icon_name(z)) |status_icon| return status_icon;
                }
            },
            .image => |image| switch (image) {
                .path => |path| {
                    if (path.len == 0) return null;
                    const z = cstr.allocZ(gpa, path) catch return error.OutOfMemory;
                    defer gpa.free(z);
                    if (gtk.gtk_status_icon_new_from_file(z)) |status_icon| return status_icon;
                },
                .bytes, .resource => {},
            },
        }
    }
    return gtk.gtk_status_icon_new();
}

fn updateStatusIcon(icon: *gtk.GtkStatusIcon, maybe_icon: ?menu.Icon, clear_icon: bool) Error!void {
    if (maybe_icon) |spec| {
        switch (spec) {
            .native => |native| {
                if (iconName(.{ .native = native })) |name| {
                    const z = cstr.allocZ(gpa, name) catch return error.OutOfMemory;
                    defer gpa.free(z);
                    gtk.gtk_status_icon_set_from_icon_name(icon, z.ptr);
                }
            },
            .image => |image| switch (image) {
                .path => |path| {
                    if (path.len == 0) {
                        gtk.gtk_status_icon_set_from_pixbuf(icon, null);
                        return;
                    }
                    const z = cstr.allocZ(gpa, path) catch return error.OutOfMemory;
                    defer gpa.free(z);
                    gtk.gtk_status_icon_set_from_file(icon, z.ptr);
                },
                .bytes, .resource => {},
            },
        }
        return;
    }
    if (clear_icon) gtk.gtk_status_icon_set_from_pixbuf(icon, null);
}

fn destroyEntry(entry: *Entry) void {
    if (entry.icon) |icon| gtk.g_object_unref(@ptrCast(icon));
    if (entry.menu) |popup_menu| menu_gtk.destroyContextMenu(popup_menu);
    gpa.free(entry.id);
    if (entry.tooltip) |t| gpa.free(t);
    if (entry.title) |t| gpa.free(t);
    gpa.destroy(entry);
}

fn buildMenu(snapshot: menu.Snapshot) Error!*gtk.GtkWidget {
    return menu_gtk.buildContextMenu(snapshot.entries) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => error.Unavailable,
        else => error.Failed,
    };
}

fn applyWidgetProps(icon: *gtk.GtkStatusIcon, options: tray.TrayIconOptions, is_create: bool, visible: bool) Error!void {
    if (!is_create and options.update_mask.icon) {
        try updateStatusIcon(icon, options.icon, options.clear_icon);
    }
    if (is_create or options.update_mask.tooltip) {
        if (options.tooltip) |tip| {
            const z = cstr.allocZ(gpa, tip) catch return error.OutOfMemory;
            defer gpa.free(z);
            gtk.gtk_status_icon_set_tooltip_text(icon, z.ptr);
        } else if (!is_create) {
            gtk.gtk_status_icon_set_tooltip_text(icon, null);
        }
    }
    if (is_create or options.update_mask.title) {
        if (options.title) |title| {
            const z = cstr.allocZ(gpa, title) catch return error.OutOfMemory;
            defer gpa.free(z);
            gtk.gtk_status_icon_set_title(icon, z.ptr);
        } else if (!is_create) {
            gtk.gtk_status_icon_set_title(icon, "");
        }
    }
    gtk.gtk_status_icon_set_visible(icon, @intFromBool(visible));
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

        if (options.tooltip) |tooltip| entry.tooltip = gpa.dupe(u8, tooltip) catch return error.OutOfMemory;
        if (options.title) |title| entry.title = gpa.dupe(u8, title) catch return error.OutOfMemory;
        if (snapshot) |menu_snapshot| entry.menu = try buildMenu(menu_snapshot);

        const icon = (try createIcon(options)) orelse return error.Unavailable;
        entry.icon = icon;
        try applyWidgetProps(icon, options, true, entry.visible);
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
    const found = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    const uid = found.uid;
    const icon = found.icon orelse {
        lock.release();
        return error.Unavailable;
    };
    _ = gtk.g_object_ref(@ptrCast(icon));
    lock.release();
    defer gtk.g_object_unref(@ptrCast(icon));

    var new_tooltip: ?[]u8 = null;
    errdefer if (new_tooltip) |t| gpa.free(t);
    var new_title: ?[]u8 = null;
    errdefer if (new_title) |t| gpa.free(t);
    var new_menu: ?*gtk.GtkWidget = null;
    errdefer if (new_menu) |m| menu_gtk.destroyContextMenu(m);

    if (options.update_mask.tooltip) {
        if (options.tooltip) |t| new_tooltip = gpa.dupe(u8, t) catch return error.OutOfMemory;
    }
    if (options.update_mask.title) {
        if (options.title) |t| new_title = gpa.dupe(u8, t) catch return error.OutOfMemory;
    }
    const want_clear_menu = snapshot == null and options.update_mask.menu and options.clear_menu;
    if (snapshot) |menu_snapshot| {
        if (options.update_mask.menu) new_menu = try buildMenu(menu_snapshot);
    }

    var old_tooltip: ?[]const u8 = null;
    var old_title: ?[]const u8 = null;
    var old_menu: ?*gtk.GtkWidget = null;

    lock.acquire();
    const live = findByUidLocked(uid) orelse {
        lock.release();
        return error.NotFound;
    };
    if (options.update_mask.tooltip) {
        old_tooltip = live.tooltip;
        live.tooltip = new_tooltip;
        new_tooltip = null;
    }
    if (options.update_mask.title) {
        old_title = live.title;
        live.title = new_title;
        new_title = null;
    }
    if (new_menu) |m| {
        old_menu = live.menu;
        live.menu = m;
        new_menu = null;
    } else if (want_clear_menu) {
        old_menu = live.menu;
        live.menu = null;
    }
    const visible = live.visible;
    lock.release();

    if (old_tooltip) |t| gpa.free(t);
    if (old_title) |t| gpa.free(t);
    if (old_menu) |m| menu_gtk.destroyContextMenu(m);

    try applyWidgetProps(icon, options, false, visible);
}

fn remove(_: ?*anyopaque, id: []const u8) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    var removed: ?*Entry = null;
    lock.acquire();
    for (icons.items, 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        removed = icons.orderedRemove(i);
        break;
    }
    lock.release();
    if (removed) |entry| destroyEntry(entry);
}

fn setVisible(_: ?*anyopaque, id: []const u8, visible: bool) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    lock.acquire();
    const entry = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    entry.visible = visible;
    const icon = entry.icon;
    if (icon) |ic| _ = gtk.g_object_ref(@ptrCast(ic));
    lock.release();
    if (icon) |ic| {
        defer gtk.g_object_unref(@ptrCast(ic));
        gtk.gtk_status_icon_set_visible(ic, @intFromBool(visible));
    }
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
    return entry.menu;
}

/// Test helper: stored tooltip for `id`, if any.
pub fn tooltipFor(id: []const u8) ?[]const u8 {
    lock.acquire();
    defer lock.release();
    const entry = findLocked(id) orelse return null;
    return entry.tooltip;
}

/// Test helper: stored title for `id`, if any.
pub fn titleFor(id: []const u8) ?[]const u8 {
    lock.acquire();
    defer lock.release();
    const entry = findLocked(id) orelse return null;
    return entry.title;
}

pub fn resetForTesting() void {
    menu_gtk.popdown();
    lock.acquire();
    var old_icons = icons;
    icons = .empty;
    emitter = .{};
    next_uid = 1;
    lock.release();
    for (old_icons.items) |entry| destroyEntry(entry);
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
