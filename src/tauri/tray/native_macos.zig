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

const Entry = struct {
    /// Monotonic token passed to ObjC (`@ptrFromInt(uid)`) so stale callbacks never deref freed memory.
    uid: usize,
    id: []const u8, // owned
    handle: *anyopaque,
    /// Menu handle from `menu/native_macos.zig buildDetached` (freed with the tray).
    attached: ?*anyopaque = null,
    visible: bool = true,
    tooltip: ?[]const u8 = null, // owned
    title: ?[]const u8 = null, // owned
    /// Reference count (1 held by `trays` plus 1 per in-flight `update` / `setVisible`).
    /// `zts_tray_*` calls run while `refs >= 1` guarantees `entry` and `handle` stay valid.
    refs: usize = 1,
    /// Set under `lock` when detached from `trays` so in-flight callers fail cleanly with `NotFound`.
    removed: bool = false,
    /// Count of in-flight `update` calls that may still pass a detached `NSMenu *` to `zts_tray_set_menu`.
    menu_updaters: usize = 0,
    /// Detached menus retired while `menu_updaters > 0`; freed once the last menu updater finishes or on destroy.
    retired_menus: std.ArrayListUnmanaged(*anyopaque) = .empty,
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

fn withZ(value: []const u8) Error![:0]u8 {
    return cstr.allocZ(gpa, value) catch error.OutOfMemory;
}

fn applyIconPrepared(handle: *anyopaque, image: menu.Icon, path_z: ?[:0]u8, as_template: bool) void {
    const template: c_int = @intFromBool(as_template);
    switch (image) {
        .native => |native| zts_tray_set_native_image(handle, @intCast(@backingInt(native)), template),
        .image => |js| switch (js) {
            .path => |path| {
                if (path.len == 0) {
                    zts_tray_set_image_path(handle, null, template);
                    return;
                }
                const z = path_z orelse return;
                zts_tray_set_image_path(handle, z.ptr, template);
            },
            .bytes => |bytes| {
                if (bytes.len == 0) {
                    zts_tray_set_image_path(handle, null, template);
                    return;
                }
                zts_tray_set_image_bytes(handle, @ptrCast(bytes.ptr), bytes.len, template);
            },
            .resource => {},
        },
    }
}

/// Applies the icon (`NativeIcon` / path / raw bytes). `resource` icons need the webview's
/// `plugin:resources` table and are skipped (the tray keeps whatever image it had).
fn applyIcon(entry: *Entry, image: menu.Icon, as_template: bool) Error!void {
    var path_z: ?[:0]u8 = null;
    defer if (path_z) |z| gpa.free(z);
    if (image == .image and image.image == .path and image.image.path.len > 0) {
        path_z = try withZ(image.image.path);
    }
    applyIconPrepared(entry.handle, image, path_z, as_template);
}

fn applyNew(entry: *Entry, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    if (options.update_mask.icon) {
        const as_template = options.icon_as_template orelse false;
        if (options.icon) |image| {
            try applyIcon(entry, image, as_template);
        } else if (options.clear_icon) {
            zts_tray_set_image_path(entry.handle, null, @intFromBool(as_template));
        }
    }

    if (options.update_mask.tooltip) {
        if (options.tooltip) |tooltip| {
            const copy = gpa.dupe(u8, tooltip) catch return error.OutOfMemory;
            entry.tooltip = copy;
            const z = try withZ(tooltip);
            defer gpa.free(z);
            zts_tray_set_tooltip(entry.handle, z.ptr);
        }
    }

    if (options.update_mask.title) {
        if (options.title) |title| {
            const copy = gpa.dupe(u8, title) catch return error.OutOfMemory;
            entry.title = copy;
            const z = try withZ(title);
            defer gpa.free(z);
            zts_tray_set_title(entry.handle, z.ptr);
        }
    }

    const left_click_menu = options.show_menu_on_left_click orelse options.menu_on_left_click orelse false;
    zts_tray_set_menu_on_left_click(entry.handle, @intFromBool(left_click_menu));

    if (snapshot) |menu_snapshot| {
        if (options.update_mask.menu) {
            const built = menu_macos.buildDetached(menu_snapshot) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Unavailable => error.Unavailable,
                else => error.Failed,
            };
            entry.attached = built;
            zts_tray_set_menu(entry.handle, menu_macos.nsMenuOf(built));
        }
    }

    zts_tray_set_visible(entry.handle, @intFromBool(entry.visible));
}

fn destroyEntry(entry: *Entry) void {
    zts_tray_free(entry.handle);
    if (entry.attached) |handle| menu_macos.freeDetached(handle);
    for (entry.retired_menus.items) |handle| menu_macos.freeDetached(handle);
    entry.retired_menus.deinit(gpa);
    gpa.free(entry.id);
    if (entry.tooltip) |t| gpa.free(t);
    if (entry.title) |t| gpa.free(t);
    gpa.destroy(entry);
}

fn releaseEntry(entry: *Entry) void {
    lock.acquire();
    entry.refs -= 1;
    const should_destroy = entry.refs == 0;
    lock.release();
    if (should_destroy) destroyEntry(entry);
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
        errdefer gpa.free(owned);
        const entry = gpa.create(Entry) catch return error.OutOfMemory;
        errdefer gpa.destroy(entry);
        const menu_on_left_click = options.show_menu_on_left_click orelse options.menu_on_left_click orelse false;
        const handle = zts_tray_new(onEvent, @ptrFromInt(uid), @intFromBool(menu_on_left_click)) orelse return error.Unavailable;
        entry.* = .{ .uid = uid, .id = owned, .handle = handle };
        // Publish the entry only after `applyNew` succeeded. Freeing it while `trays` still holds
        // the pointer is a use-after-free, which is what the pre-fix code did on every apply error.
        errdefer {
            if (entry.attached) |attached| menu_macos.freeDetached(attached);
            if (entry.tooltip) |t| gpa.free(t);
            if (entry.title) |t| gpa.free(t);
            zts_tray_free(entry.handle);
        }

        // Publish only after `applyNew` succeeded (the same rule as the GTK backend): the errdefer
        // above frees the entry on failure, and `trays` must never point at freed memory.
        try applyNew(entry, options, snapshot);

        lock.acquire();
        if (findLocked(id) != null) {
            lock.release();
            duplicate = true;
            destroyEntry(entry);
        } else {
            trays.append(gpa, entry) catch {
                lock.release();
                return error.OutOfMemory;
            };
            lock.release();
        }
    }
    if (duplicate) return update(null, id, options, snapshot);
}

fn finishMenuUpdate(entry: *Entry) void {
    var drained: std.ArrayListUnmanaged(*anyopaque) = .empty;
    lock.acquire();
    entry.menu_updaters -= 1;
    if (entry.menu_updaters == 0 and entry.retired_menus.items.len > 0) {
        drained = entry.retired_menus;
        entry.retired_menus = .empty;
    }
    lock.release();
    for (drained.items) |prev| menu_macos.freeDetached(prev);
    drained.deinit(gpa);
}

fn update(_: ?*anyopaque, id: []const u8, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    lock.acquire();
    const exists = if (findLocked(id)) |entry| !entry.removed else false;
    lock.release();
    if (!exists) return error.NotFound;

    var new_tooltip: ?[]u8 = null;
    errdefer if (new_tooltip) |t| gpa.free(t);
    var tooltip_z: ?[:0]u8 = null;
    defer if (tooltip_z) |z| gpa.free(z);

    var new_title: ?[]u8 = null;
    errdefer if (new_title) |t| gpa.free(t);
    var title_z: ?[:0]u8 = null;
    defer if (title_z) |z| gpa.free(z);

    var icon_path_z: ?[:0]u8 = null;
    defer if (icon_path_z) |z| gpa.free(z);

    var new_menu: ?*anyopaque = null;
    errdefer if (new_menu) |m| menu_macos.freeDetached(m);
    var new_ns_menu: ?*anyopaque = null;

    const clear_tooltip = options.update_mask.tooltip and options.tooltip == null;
    const clear_title = options.update_mask.title and options.title == null;
    const clear_menu = snapshot == null and options.update_mask.menu and options.clear_menu;

    if (options.update_mask.tooltip) {
        if (options.tooltip) |tip| {
            new_tooltip = gpa.dupe(u8, tip) catch return error.OutOfMemory;
            tooltip_z = try withZ(tip);
        }
    }
    if (options.update_mask.title) {
        if (options.title) |title| {
            new_title = gpa.dupe(u8, title) catch return error.OutOfMemory;
            title_z = try withZ(title);
        }
    }
    if (options.update_mask.icon) {
        if (options.icon) |image| {
            if (image == .image and image.image == .path and image.image.path.len > 0) {
                icon_path_z = try withZ(image.image.path);
            }
        }
    }
    if (snapshot) |menu_snapshot| {
        if (options.update_mask.menu) {
            const built = menu_macos.buildDetached(menu_snapshot) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Unavailable => error.Unavailable,
                else => error.Failed,
            };
            new_menu = built;
            new_ns_menu = menu_macos.nsMenuOf(built);
        }
    }

    var old_tooltip: ?[]const u8 = null;
    var old_title: ?[]const u8 = null;
    const update_menu = new_menu != null or clear_menu;

    lock.acquire();
    const entry = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    if (entry.removed) {
        lock.release();
        return error.NotFound;
    }
    if (update_menu and entry.attached != null) {
        entry.retired_menus.ensureUnusedCapacity(gpa, 1) catch {
            lock.release();
            return error.OutOfMemory;
        };
    }
    if (new_tooltip) |tip| {
        old_tooltip = entry.tooltip;
        entry.tooltip = tip;
        new_tooltip = null;
    } else if (clear_tooltip) {
        old_tooltip = entry.tooltip;
        entry.tooltip = null;
    }
    if (new_title) |title| {
        old_title = entry.title;
        entry.title = title;
        new_title = null;
    } else if (clear_title) {
        old_title = entry.title;
        entry.title = null;
    }
    if (new_menu) |built| {
        if (entry.attached) |prev| entry.retired_menus.appendAssumeCapacity(prev);
        entry.attached = built;
        new_menu = null;
        entry.menu_updaters += 1;
    } else if (clear_menu) {
        if (entry.attached) |prev| entry.retired_menus.appendAssumeCapacity(prev);
        entry.attached = null;
        entry.menu_updaters += 1;
    }
    entry.refs += 1;
    const handle = entry.handle;
    const visible = entry.visible;
    lock.release();

    // `refs >= 1` keeps `entry` and `handle` alive across all `zts_tray_*` calls even if `remove`
    // detaches the tray concurrently; `menu_updaters >= 1` keeps retired menus alive until every
    // concurrent menu update finishes `zts_tray_set_menu`.
    defer releaseEntry(entry);
    defer if (old_tooltip) |t| gpa.free(t);
    defer if (old_title) |t| gpa.free(t);
    defer if (update_menu) finishMenuUpdate(entry);

    if (options.update_mask.icon) {
        const as_template = options.icon_as_template orelse false;
        if (options.icon) |image| {
            applyIconPrepared(handle, image, icon_path_z, as_template);
        } else if (options.clear_icon) {
            zts_tray_set_image_path(handle, null, @intFromBool(as_template));
        } else if (options.icon_as_template != null) {
            zts_tray_set_template(handle, @intFromBool(as_template));
        }
    }
    if (tooltip_z) |z| {
        zts_tray_set_tooltip(handle, z.ptr);
    } else if (clear_tooltip) {
        zts_tray_set_tooltip(handle, null);
    }
    if (title_z) |z| {
        zts_tray_set_title(handle, z.ptr);
    } else if (clear_title) {
        zts_tray_set_title(handle, null);
    }
    if (options.update_mask.menu_on_left_click) {
        const left_click_menu = options.show_menu_on_left_click orelse options.menu_on_left_click orelse false;
        zts_tray_set_menu_on_left_click(handle, @intFromBool(left_click_menu));
    }
    if (update_menu) zts_tray_set_menu(handle, new_ns_menu);
    zts_tray_set_visible(handle, @intFromBool(visible));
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
    lock.acquire();
    const entry = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    if (entry.removed) {
        lock.release();
        return error.NotFound;
    }
    entry.refs += 1;
    entry.visible = visible;
    const handle = entry.handle;
    lock.release();
    defer releaseEntry(entry);
    zts_tray_set_visible(handle, @intFromBool(visible));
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
