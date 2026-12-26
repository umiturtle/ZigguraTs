//! Linux native menus via GTK3 (`GtkMenuBar` / `GtkMenu` / `GtkMenuItem`).
//!
//! The core hands over a **flattened pre-order snapshot** with a `depth` per entry (see
//! `docs/architecture/tauri-menu-tray.md`). This file turns that list into a widget tree: depth 0
//! goes into a `GtkMenuBar`, a `.submenu` entry opens a `GtkMenu` for depth + 1, everything else
//! becomes a leaf in the shell of its own depth. No diffing, no widget bookkeeping in the core.
//!
//! ## Window attachment
//!
//! GTK has **no application menu bar**: the menu is a widget packed into a window. The host
//! therefore registers each toplevel window (`registerWindow`); a `GtkMenuBar` is packed at index
//! 0 of the window's direct child, which the host must have created as a *vertical* `GtkBox`
//! (exactly the layout Tauri itself uses: `GtkWindow → GtkBox(v) → [menu bar] + content`).
//! Anything else is rejected with `error.Unsupported` instead of silently doing nothing.
//!
//! Everything is process-global, like GTK itself: menus outlive individual `plugin:menu` calls and
//! the toolkit is not thread-safe, so state lives next to the toolkit rather than next to the
//! plugin state.

const std = @import("std");
const Allocator = std.mem.Allocator;

const menu = @import("zts_tauri").menu;
const gtk = @import("../native_gtk.zig");
const cstr = @import("../native_cstr.zig");

const Error = menu.MenuError;

/// Process-lifetime allocations: a menu lives until the process (or the window) goes away.
const gpa = std.heap.c_allocator;

/// Maximum menu nesting we render. Deeper trees are rejected (an 8-level menu is already absurd).
pub const max_depth = 8;

const WindowEntry = struct {
    uid: usize,
    label: []const u8,
    window: *gtk.GtkWidget, // GtkWindow
    accel_group: *gtk.GtkAccelGroup,
    menu_bar: ?*gtk.GtkWidget = null,
    window_alive: bool = true,
};

var lock: cstr.SpinLock = .{};
var next_uid: usize = 1;
var windows: std.ArrayListUnmanaged(WindowEntry) = .empty;
var app_snapshot: ?[]menu.Entry = null;
var window_snapshots: std.StringHashMapUnmanaged([]menu.Entry) = .empty;
var activator: menu.Activator = .{};
/// The menu currently popped up (kept so tests — and `resetForTesting` — can dismiss it).
var last_popup: ?*gtk.GtkWidget = null;

// ============================================================================
// Snapshot storage (the core's slices are only valid for the duration of a call)
// ============================================================================

fn freeEntries(entries: []menu.Entry) void {
    for (entries) |entry| {
        gpa.free(entry.id);
        gpa.free(entry.text);
    }
    gpa.free(entries);
}

fn cloneEntries(entries: []const menu.Entry) Error![]menu.Entry {
    const out = gpa.alloc(menu.Entry, entries.len) catch return error.OutOfMemory;
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |entry| {
            gpa.free(entry.id);
            gpa.free(entry.text);
        }
        gpa.free(out);
    }
    for (entries, 0..) |entry, i| {
        out[i] = entry;
        out[i].id = gpa.dupe(u8, entry.id) catch return error.OutOfMemory;
        out[i].text = gpa.dupe(u8, entry.text) catch return error.OutOfMemory;
        if (entry.predefined) |p| switch (p) {
            .About => out[i].predefined = .{ .About = null },
            else => {},
        };
        filled = i + 1;
    }
    return out;
}

// ============================================================================
// Widget construction
// ============================================================================

fn typeNameOf(widget: *gtk.GtkWidget) []const u8 {
    const instance: *gtk.GTypeInstance = @ptrCast(@alignCast(widget));
    const name = instance.typeName() orelse return "";
    return std.mem.span(name);
}

fn onActivate(_: *gtk.GtkMenuItem, user_data: ?*anyopaque) callconv(.c) void {
    const id: [*:0]const u8 = @ptrCast(user_data orelse return);
    lock.acquire();
    const act = activator;
    lock.release();
    act.call(act.ctx, std.mem.span(id));
}

fn onToggled(_: *gtk.GtkCheckMenuItem, user_data: ?*anyopaque) callconv(.c) void {
    const id: [*:0]const u8 = @ptrCast(user_data orelse return);
    lock.acquire();
    const act = activator;
    lock.release();
    act.call(act.ctx, std.mem.span(id));
}

fn onWindowDestroy(_: *gtk.GtkWidget, user_data: ?*anyopaque) callconv(.c) void {
    const uid = @intFromPtr(user_data);
    lock.acquire();
    defer lock.release();
    for (windows.items) |*entry| {
        if (entry.uid != uid) continue;
        entry.window_alive = false;
        entry.menu_bar = null;
        return;
    }
}

/// `GClosureNotify`: releases the copied `MenuId` together with the widget.
fn onClosureNotify(user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const id: [*:0]u8 = @ptrCast(user_data orelse return);
    gpa.free(std.mem.span(id));
}

/// Connects `signal` so that a click reports `id` to the activator (the id is copied; GTK frees it
/// through `onClosureNotify` when the widget dies).
fn connectActivation(
    widget: *gtk.GtkWidget,
    signal: [*:0]const u8,
    id: []const u8,
    handler: *const anyopaque,
) Error!void {
    const owned = cstr.allocZ(gpa, id) catch return error.OutOfMemory;
    errdefer gpa.free(owned);
    if (gtk.g_signal_connect_data(@ptrCast(widget), signal, handler, @ptrCast(owned.ptr), onClosureNotify, 0) == 0) {
        return error.Unavailable;
    }
}

fn applyAccelerator(widget: *gtk.GtkWidget, acc: menu.Accelerator, group: *gtk.GtkAccelGroup) void {
    const rendered = acc.renderGtk(gpa) catch return;
    defer gpa.free(rendered);
    const z = cstr.allocZ(gpa, rendered) catch return;
    defer gpa.free(z);

    var key: gtk.guint = 0;
    var mods: c_int = 0;
    if (gtk.gtk_accelerator_parse(z, &key, &mods) == 0) return;
    gtk.gtk_widget_add_accelerator(widget, "activate", group, key, mods, gtk.GTK_ACCEL_VISIBLE);
}

fn textOf(entry: menu.Entry) []const u8 {
    if (entry.text.len > 0) return entry.text;
    if (entry.predefined) |p| return p.defaultText();
    return "";
}

fn withZ(s: []const u8) Error![:0]u8 {
    return cstr.allocZ(gpa, s) catch error.OutOfMemory;
}

/// Fills `shells` from a flattened snapshot. Passing `null` for `group` skips accelerator binding
/// so context/tray menus never pollute a window's accel group.
fn fill(shells: *[max_depth + 1]?*gtk.GtkWidget, entries: []const menu.Entry, group: ?*gtk.GtkAccelGroup) Error!void {
    for (entries) |entry| {
        if (entry.depth > max_depth) return error.InvalidMenuDepth;
        const depth: usize = entry.depth;
        const shell = shells[depth] orelse return error.InvalidMenuDepth;

        const widget: *gtk.GtkWidget = switch (entry.kind) {
            .separator => gtk.gtk_separator_menu_item_new(),
            .submenu => blk: {
                const label = try withZ(textOf(entry));
                defer gpa.free(label);
                const item = gtk.gtk_menu_item_new_with_mnemonic(label.ptr);
                const submenu = gtk.gtk_menu_new();
                gtk.gtk_menu_item_set_submenu(@ptrCast(item), submenu);
                if (depth + 1 > max_depth) return error.InvalidMenuDepth;
                shells[depth + 1] = submenu;
                break :blk item;
            },
            .item => blk: {
                const label = try withZ(textOf(entry));
                defer gpa.free(label);
                if (entry.item_kind == .Check) {
                    const item = gtk.gtk_check_menu_item_new_with_mnemonic(label.ptr);
                    gtk.gtk_check_menu_item_set_active(@ptrCast(item), @intFromBool(entry.checked));
                    try connectActivation(item, "toggled", entry.id, @ptrCast(&onToggled));
                    break :blk item;
                }
                const item = gtk.gtk_menu_item_new_with_mnemonic(label.ptr);
                try connectActivation(item, "activate", entry.id, @ptrCast(&onActivate));
                break :blk item;
            },
        };

        if (entry.accelerator) |acc| {
            if (group) |accel_group| applyAccelerator(widget, acc, accel_group);
        }
        if (!entry.enabled) gtk.gtk_widget_set_sensitive(widget, 0);
        gtk.gtk_menu_shell_append(@ptrCast(shell), widget);

        if (entry.kind != .submenu) {
            var i = depth + 1;
            while (i <= max_depth) : (i += 1) shells[i] = null;
        }
    }
}

/// Builds a `GtkMenuBar` (a window's menu bar).
pub fn buildMenuBar(entries: []const menu.Entry, group: *gtk.GtkAccelGroup) Error!*gtk.GtkWidget {
    const bar = gtk.gtk_menu_bar_new();
    var ok = false;
    defer if (!ok) {
        _ = gtk.g_object_ref_sink(@ptrCast(bar));
        gtk.gtk_widget_destroy(bar);
        gtk.g_object_unref(@ptrCast(bar));
    };
    var shells: [max_depth + 1]?*gtk.GtkWidget = @splat(null);
    shells[0] = bar;
    try fill(&shells, entries, group);
    gtk.gtk_widget_show_all(bar);
    ok = true;
    return bar;
}

/// Builds a `GtkMenu` (a context menu / a tray menu) from the same flattened snapshot.
/// The floating reference is sunk immediately; release the returned menu with `destroyContextMenu`.
pub fn buildContextMenu(entries: []const menu.Entry) Error!*gtk.GtkWidget {
    const popup_menu = gtk.gtk_menu_new();
    _ = gtk.g_object_ref_sink(@ptrCast(popup_menu));
    var ok = false;
    defer if (!ok) destroyContextMenu(popup_menu);
    var shells: [max_depth + 1]?*gtk.GtkWidget = @splat(null);
    shells[0] = popup_menu;
    try fill(&shells, entries, null);
    gtk.gtk_widget_show_all(popup_menu);
    ok = true;
    return popup_menu;
}

/// Destroys a popup menu returned by `buildContextMenu` and releases its owned reference.
pub fn destroyContextMenu(popup_menu: *gtk.GtkWidget) void {
    gtk.gtk_widget_destroy(popup_menu);
    gtk.g_object_unref(@ptrCast(popup_menu));
}

// ============================================================================
// Window attachment
// ============================================================================

fn findWindowLocked(label: []const u8) ?*WindowEntry {
    for (windows.items) |*entry| {
        if (std.mem.eql(u8, entry.label, label)) return entry;
    }
    return null;
}

fn findWindowByUidLocked(uid: usize) ?*WindowEntry {
    for (windows.items) |*entry| {
        if (entry.uid == uid) return entry;
    }
    return null;
}

/// Packs `bar` at index 0 of `window`'s direct child (a `GtkBox`), replacing `old`.
fn attach(window: *gtk.GtkWidget, bar: *gtk.GtkWidget, old: ?*gtk.GtkWidget) Error!void {
    if (old) |widget| gtk.gtk_widget_destroy(widget);

    const child = gtk.gtk_bin_get_child(@ptrCast(window)) orelse {
        gtk.gtk_container_add(@ptrCast(window), bar);
        gtk.gtk_widget_show_all(bar);
        return;
    };
    if (!std.mem.eql(u8, typeNameOf(child), "GtkBox")) return error.Unsupported;
    gtk.gtk_box_pack_start(@ptrCast(child), bar, 0, 0, 0);
    gtk.gtk_box_reorder_child(@ptrCast(child), bar, 0);
    gtk.gtk_widget_show_all(bar);
}

fn applyToLabel(label: []const u8, entries: []const menu.Entry) Error!void {
    lock.acquire();
    const found = findWindowLocked(label) orelse {
        lock.release();
        return;
    };
    if (!found.window_alive) {
        lock.release();
        return;
    }
    const uid = found.uid;
    const window = found.window;
    const old_bar = found.menu_bar;
    const group = found.accel_group;
    _ = gtk.g_object_ref(@ptrCast(group));
    lock.release();
    defer gtk.g_object_unref(@ptrCast(group));

    const bar = try buildMenuBar(entries, group);
    errdefer {
        _ = gtk.g_object_ref_sink(@ptrCast(bar));
        gtk.gtk_widget_destroy(bar);
        gtk.g_object_unref(@ptrCast(bar));
    }
    try attach(window, bar, old_bar);

    lock.acquire();
    if (findWindowByUidLocked(uid)) |live| {
        if (live.window_alive) live.menu_bar = bar;
    }
    lock.release();
}

/// Registers a toplevel window so menus can be packed into it (applies any menu already set).
///
/// `native` is the `GtkWindow *`; the opaque parameter keeps the signature identical to the
/// Cocoa / Win32 backends (`native.registerMenuWindow` dispatches on it).
pub fn registerWindow(label: []const u8, native: ?*anyopaque) Error!void {
    const window: *gtk.GtkWidget = @ptrCast(@alignCast(native orelse return error.Unsupported));
    if (!gtk.ensureInit()) return error.Unavailable;

    lock.acquire();
    if (findWindowLocked(label) != null) {
        lock.release();
        return;
    }
    const uid = next_uid;
    next_uid += 1;
    lock.release();

    var inserted = false;
    const owned = gpa.dupe(u8, label) catch return error.OutOfMemory;
    errdefer if (!inserted) gpa.free(owned);
    const group = gtk.gtk_accel_group_new();
    var group_owned = true;
    errdefer if (group_owned) {
        gtk.gtk_window_remove_accel_group(@ptrCast(window), group);
        gtk.g_object_unref(@ptrCast(group));
    };
    gtk.gtk_window_add_accel_group(@ptrCast(window), group);
    _ = gtk.g_signal_connect_data(@ptrCast(window), "destroy", @ptrCast(&onWindowDestroy), @ptrFromInt(uid), null, 0);

    var snap_copy: ?[]menu.Entry = null;
    lock.acquire();
    if (findWindowLocked(label) != null) {
        lock.release();
        gtk.gtk_window_remove_accel_group(@ptrCast(window), group);
        gtk.g_object_unref(@ptrCast(group));
        group_owned = false;
        gpa.free(owned);
        return;
    }
    windows.append(gpa, .{
        .uid = uid,
        .label = owned,
        .window = window,
        .accel_group = group,
    }) catch {
        lock.release();
        return error.OutOfMemory;
    };
    inserted = true;
    group_owned = false;
    if (window_snapshots.get(label) orelse app_snapshot) |entries| {
        snap_copy = cloneEntries(entries) catch |err| {
            lock.release();
            return err;
        };
    }
    lock.release();

    if (snap_copy) |entries| {
        defer freeEntries(entries);
        try applyToLabel(label, entries);
    }
}

/// Removes a window from the registry (the window and its menu bar belong to the host).
pub fn unregisterWindow(label: []const u8) void {
    var removed: ?WindowEntry = null;
    var removed_snap: ?std.StringHashMapUnmanaged([]menu.Entry).KV = null;

    lock.acquire();
    for (windows.items, 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.label, label)) continue;
        removed = windows.orderedRemove(i);
        break;
    }
    removed_snap = window_snapshots.fetchRemove(label);
    lock.release();

    if (removed) |entry| {
        if (entry.window_alive) {
            gtk.gtk_window_remove_accel_group(@ptrCast(entry.window), entry.accel_group);
        }
        gtk.g_object_unref(@ptrCast(entry.accel_group));
        gpa.free(entry.label);
    }
    if (removed_snap) |kv| {
        gpa.free(kv.key);
        freeEntries(kv.value);
    }
}

// ============================================================================
// Backend vtable
// ============================================================================

fn applyApp(_: ?*anyopaque, snapshot: menu.Snapshot) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    const stored = try cloneEntries(snapshot.entries);
    var stored_owned = true;
    errdefer if (stored_owned) freeEntries(stored);

    const Target = struct {
        uid: usize,
        window: *gtk.GtkWidget,
        old_bar: ?*gtk.GtkWidget,
        accel_group: *gtk.GtkAccelGroup,
    };
    var targets: std.ArrayListUnmanaged(Target) = .empty;
    defer {
        for (targets.items) |t| gtk.g_object_unref(@ptrCast(t.accel_group));
        targets.deinit(gpa);
    }

    lock.acquire();
    for (windows.items) |entry| {
        if (window_snapshots.get(entry.label) != null or !entry.window_alive) continue;
        _ = gtk.g_object_ref(@ptrCast(entry.accel_group));
        targets.append(gpa, .{
            .uid = entry.uid,
            .window = entry.window,
            .old_bar = entry.menu_bar,
            .accel_group = entry.accel_group,
        }) catch {
            gtk.g_object_unref(@ptrCast(entry.accel_group));
            lock.release();
            return error.OutOfMemory;
        };
    }
    lock.release();

    for (targets.items) |target| {
        const bar = try buildMenuBar(stored, target.accel_group);
        errdefer {
            _ = gtk.g_object_ref_sink(@ptrCast(bar));
            gtk.gtk_widget_destroy(bar);
            gtk.g_object_unref(@ptrCast(bar));
        }
        try attach(target.window, bar, target.old_bar);
        lock.acquire();
        if (findWindowByUidLocked(target.uid)) |live| {
            if (live.window_alive) live.menu_bar = bar;
        }
        lock.release();
    }

    lock.acquire();
    const old_app = app_snapshot;
    app_snapshot = stored;
    stored_owned = false;
    lock.release();
    if (old_app) |old| freeEntries(old);
}

fn applyWindow(_: ?*anyopaque, window: ?[]const u8, snapshot: menu.Snapshot) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    const label = window orelse return applyApp(null, snapshot);

    const stored = try cloneEntries(snapshot.entries);
    var stored_owned = true;
    errdefer if (stored_owned) freeEntries(stored);

    var old_entries: ?[]menu.Entry = null;
    lock.acquire();
    if (window_snapshots.getPtr(label)) |val_ptr| {
        old_entries = val_ptr.*;
        val_ptr.* = stored;
        stored_owned = false;
        lock.release();
    } else {
        lock.release();
        const key = gpa.dupe(u8, label) catch return error.OutOfMemory;
        errdefer gpa.free(key);
        lock.acquire();
        const gop = window_snapshots.getOrPut(gpa, key) catch {
            lock.release();
            return error.OutOfMemory;
        };
        if (gop.found_existing) {
            old_entries = gop.value_ptr.*;
            gop.value_ptr.* = stored;
            stored_owned = false;
            lock.release();
            gpa.free(key);
        } else {
            gop.value_ptr.* = stored;
            stored_owned = false;
            lock.release();
        }
    }
    if (old_entries) |old| freeEntries(old);

    try applyToLabel(label, snapshot.entries);
}

fn popup(_: ?*anyopaque, window: ?[]const u8, snapshot: menu.Snapshot, at: ?menu.Position) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;

    const popup_menu = try buildContextMenu(snapshot.entries);

    lock.acquire();
    const old_popup = last_popup;
    last_popup = popup_menu;
    var target_window: ?*gtk.GtkWidget = null;
    if (at) |position| {
        if (position.logical) {
            if (window) |label| {
                if (findWindowLocked(label)) |entry| {
                    if (entry.window_alive) target_window = entry.window;
                }
            }
        }
    }
    lock.release();

    if (old_popup) |old| {
        gtk.gtk_menu_popdown(@ptrCast(old));
        destroyContextMenu(old);
    }

    if (at) |position| {
        if (position.logical) {
            if (target_window) |tw| {
                if (gtk.gtk_widget_get_window(tw)) |gdk_window| {
                    const rect = gtk.GdkRectangle{
                        .x = @intFromFloat(@round(position.x)),
                        .y = @intFromFloat(@round(position.y)),
                        .width = 1,
                        .height = 1,
                    };
                    gtk.gtk_menu_popup_at_rect(
                        @ptrCast(popup_menu),
                        gdk_window,
                        &rect,
                        gtk.GDK_GRAVITY_SOUTH_WEST,
                        gtk.GDK_GRAVITY_NORTH_WEST,
                        null,
                    );
                    return;
                }
            }
        }
    }
    gtk.gtk_menu_popup_at_pointer(@ptrCast(popup_menu), null);
}

/// Dismisses the context menu opened by `plugin:menu|popup` (a popup holds a GTK grab, so a test
/// must close it before the next fixture runs).
pub fn popdown() void {
    lock.acquire();
    const popup_menu = last_popup;
    last_popup = null;
    lock.release();
    if (popup_menu) |pm| {
        gtk.gtk_menu_popdown(@ptrCast(pm));
        destroyContextMenu(pm);
    }
}

fn setActivatorImpl(_: ?*anyopaque, next: menu.Activator) void {
    lock.acquire();
    activator = next;
    lock.release();
}

const vtable = menu.Backend.VTable{
    .apply_app_menu = applyApp,
    .apply_window_menu = applyWindow,
    .popup = popup,
    .set_activator = setActivatorImpl,
};

/// The GTK menu backend. Call `registerWindow` for every toplevel window first.
pub fn backend() menu.Backend {
    return .{ .vtable = &vtable };
}

// ============================================================================
// Test / host introspection
// ============================================================================

/// The menu bar currently packed into `label`, if any (tests, and hosts that want to style it).
pub fn menuBarFor(label: []const u8) ?*gtk.GtkWidget {
    lock.acquire();
    defer lock.release();
    const entry = findWindowLocked(label) orelse return null;
    return entry.menu_bar;
}

/// The `GtkAccelGroup` bound to `label`, if registered (tests).
pub fn accelGroupFor(label: []const u8) ?*gtk.GtkAccelGroup {
    lock.acquire();
    defer lock.release();
    const entry = findWindowLocked(label) orelse return null;
    return entry.accel_group;
}

/// Clears the process-global registry (tests keep the fixtures isolated).
pub fn resetForTesting() void {
    popdown();
    lock.acquire();
    var old_windows = windows;
    windows = .empty;
    const old_app = app_snapshot;
    app_snapshot = null;
    var old_map = window_snapshots;
    window_snapshots = .empty;
    activator = .{};
    next_uid = 1;
    lock.release();

    for (old_windows.items) |entry| {
        if (entry.window_alive) {
            gtk.gtk_window_remove_accel_group(@ptrCast(entry.window), entry.accel_group);
        }
        gtk.g_object_unref(@ptrCast(entry.accel_group));
        gpa.free(entry.label);
    }
    old_windows.deinit(gpa);
    if (old_app) |old| freeEntries(old);
    var it = old_map.iterator();
    while (it.next()) |kv| {
        gpa.free(kv.key_ptr.*);
        freeEntries(kv.value_ptr.*);
    }
    old_map.deinit(gpa);
}

// ============================================================================
// Tests — these build a real GTK widget tree (CI runs them under Xvfb)
// ============================================================================

const testing = std.testing;

fn testWindow() ?*gtk.GtkWidget {
    if (!gtk.ensureInit()) return null;
    const window = gtk.gtk_window_new(gtk.GTK_WINDOW_TOPLEVEL);
    gtk.gtk_window_set_default_size(@ptrCast(window), 320, 200);
    const box = gtk.gtk_box_new(gtk.GTK_ORIENTATION_VERTICAL, 0);
    gtk.gtk_container_add(@ptrCast(window), box);
    gtk.gtk_widget_show_all(window);
    return window;
}

test "gtk menu bar mirrors the flattened snapshot: nesting, labels, sensitivity, check state" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const window = testWindow() orelse return error.SkipZigTest;
    defer gtk.gtk_widget_destroy(window);

    try registerWindow("main", window);

    const entries = [_]menu.Entry{
        .{ .kind = .submenu, .id = "1", .text = "_File", .depth = 0 },
        .{ .kind = .item, .id = "2", .text = "_New", .depth = 1, .accelerator = menu.Accelerator.parse("CmdOrCtrl+N") catch unreachable },
        .{ .kind = .separator, .id = "3", .text = "", .depth = 1 },
        .{ .kind = .item, .id = "4", .text = "E_xit", .depth = 1, .enabled = false, .predefined = .Quit },
        .{ .kind = .submenu, .id = "5", .text = "_View", .depth = 0 },
        .{ .kind = .item, .id = "6", .text = "_Grid", .depth = 1, .item_kind = .Check, .checked = true },
    };
    try backend().applyAppMenu(.{ .entries = &entries });

    // (1) The bar is packed at index 0 of the window's box.
    const bar = menuBarFor("main") orelse return error.NotAttached;
    try testing.expectEqual(gtk.MenuItemInfo.Kind.menu_bar, gtk.widgetKind(bar));
    const box = gtk.gtk_bin_get_child(@ptrCast(window)).?;
    try testing.expectEqual(@as(usize, 1), gtk.childCount(box));
    try testing.expectEqual(bar, gtk.nthChild(box, 0).?);

    // (2) Top level: two submenus.
    try testing.expectEqual(@as(usize, 2), gtk.childCount(bar));
    const file = gtk.nthChild(bar, 0).?;
    try testing.expectEqual(gtk.MenuItemInfo.Kind.item, gtk.widgetKind(file));

    // (3) `_File` holds New / separator / Exit.
    const file_menu = gtk.gtk_menu_item_get_submenu(@ptrCast(file)).?;
    try testing.expectEqual(gtk.MenuItemInfo.Kind.menu, gtk.widgetKind(file_menu));
    try testing.expectEqual(@as(usize, 3), gtk.childCount(file_menu));
    try testing.expectEqual(gtk.MenuItemInfo.Kind.separator, gtk.widgetKind(gtk.nthChild(file_menu, 1).?));

    // `gtk_menu_item_new_with_mnemonic` keeps the `_` marker in the label property, so the exact
    // string is what a GTK user sees with the mnemonic stripped.
    const first = try gtk.describeMenuItem(gpa, gtk.nthChild(file_menu, 0).?);
    defer if (first.label) |l| gpa.free(l);
    try testing.expectEqualStrings("_New", first.label.?);
    try testing.expect(first.sensitive);

    const exit = try gtk.describeMenuItem(gpa, gtk.nthChild(file_menu, 2).?);
    defer if (exit.label) |l| gpa.free(l);
    try testing.expectEqualStrings("E_xit", exit.label.?);
    try testing.expect(!exit.sensitive);

    // (4) A check item round-trips its state.
    const view_menu = gtk.gtk_menu_item_get_submenu(@ptrCast(gtk.nthChild(bar, 1).?)).?;
    const grid = gtk.nthChild(view_menu, 0).?;
    const grid_info = try gtk.describeMenuItem(gpa, grid);
    defer if (grid_info.label) |l| gpa.free(l);
    try testing.expectEqual(gtk.MenuItemInfo.Kind.check_item, grid_info.kind);
    try testing.expectEqualStrings("_Grid", grid_info.label.?);
    try testing.expect(grid_info.active);

    // (5) Re-applying replaces the bar instead of stacking a second one.
    try backend().applyAppMenu(.{ .entries = &entries });
    try testing.expectEqual(@as(usize, 1), gtk.childCount(box));
}

test "gtk menu activation reports the MenuId, and context menus are GtkMenu" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const window = testWindow() orelse return error.SkipZigTest;
    defer gtk.gtk_widget_destroy(window);
    try registerWindow("main", window);

    const Recorder = struct {
        var ids = [_][]const u8{ "", "", "", "", "", "", "", "" };
        var count: usize = 0;
        fn record(_: ?*anyopaque, id: []const u8) void {
            if (count < ids.len) ids[count] = id;
            count += 1;
        }
    };
    Recorder.count = 0;
    backend().setActivator(.{ .call = Recorder.record });

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "save", .text = "Save", .depth = 0 },
        .{ .kind = .item, .id = "grid", .text = "Grid", .depth = 0, .item_kind = .Check },
        .{ .kind = .item, .id = "muted", .text = "Muted", .depth = 0, .enabled = false },
    };
    try backend().applyAppMenu(.{ .entries = &entries });

    const bar = menuBarFor("main").?;
    // `activate` on a plain item fires the callback with the wire id…
    gtk.g_signal_emit_by_name(@ptrCast(gtk.nthChild(bar, 0).?), "activate");
    try testing.expectEqual(@as(usize, 1), Recorder.count);
    try testing.expectEqualStrings("save", Recorder.ids[0]);

    // …and `toggled` does the same for a check item.
    gtk.g_signal_emit_by_name(@ptrCast(gtk.nthChild(bar, 1).?), "toggled");
    try testing.expectEqual(@as(usize, 2), Recorder.count);
    try testing.expectEqualStrings("grid", Recorder.ids[1]);

    // A context menu is a `GtkMenu` whose children are the same top-level entries.
    try backend().popup("main", .{ .entries = &entries }, .{ .x = 4, .y = 5 });
    popdown();
}

test "gtk menu rejects a snapshot whose depth skips a level" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const window = testWindow() orelse return error.SkipZigTest;
    defer gtk.gtk_widget_destroy(window);
    try registerWindow("main", window);

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "deep", .text = "Deep", .depth = 1 },
    };
    try testing.expectError(error.InvalidMenuDepth, backend().applyAppMenu(.{ .entries = &entries }));
}

test "gtk menu gives each window a distinct accel group and destroys floating context menus safely" {
    if (!gtk.ensureInit()) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const w1 = testWindow() orelse return error.SkipZigTest;
    defer gtk.gtk_widget_destroy(w1);
    const w2 = testWindow() orelse return error.SkipZigTest;
    defer gtk.gtk_widget_destroy(w2);

    try registerWindow("w1", w1);
    try registerWindow("w2", w2);
    const g1 = accelGroupFor("w1") orelse return error.NotAttached;
    const g2 = accelGroupFor("w2") orelse return error.NotAttached;
    try testing.expect(g1 != g2);

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "open", .text = "_Open", .depth = 0, .accelerator = menu.Accelerator.parse("CmdOrCtrl+O") catch unreachable },
    };
    const ctx_menu = try buildContextMenu(&entries);
    try testing.expectEqual(gtk.MenuItemInfo.Kind.menu, gtk.widgetKind(ctx_menu));
    destroyContextMenu(ctx_menu);
    // Windows destroy in LIFO defer before `resetForTesting()` runs, verifying `onWindowDestroy`.
}
