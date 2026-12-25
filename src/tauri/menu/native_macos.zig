//! macOS native menus via AppKit (`NSMenu` / `NSMenuItem`), through the Flat C shim in
//! `native_macos_shim.m`.
//!
//! The core hands over a **flattened pre-order snapshot** with a `depth` per entry (see
//! `docs/architecture/tauri-menu-tray.md`). `snapshot_wire.zig` validates it and rewrites the
//! platform-specific bits (labels, key equivalents, command ids); this file only owns lifetime
//! and attachment:
//!
//! * `applyAppMenu` → `[NSApp setMainMenu:]`
//! * `applyWindowMenu` → `[window setMenu:]` (AppKit has no per-window menu bar, but `NSWindow`
//!   carries the menu bar shown while that window is key — what upstream `muda` uses too)
//! * `popup` → `[NSMenu popUpMenuPositioningItem:atLocation:inView:]`
//!
//! Everything is process-global, like AppKit itself. One `NSMenu` handle exists per menu target
//! (the app plus every window label), because re-applying a menu must not disturb the others.

const std = @import("std");
const Allocator = std.mem.Allocator;

const menu = @import("zts_tauri").menu;
const wire = menu.snapshot_wire;
const cstr = @import("../native_cstr.zig");

const Error = menu.MenuError;

/// Process-lifetime allocations: a menu lives until the process (or the window) goes away, which
/// is AppKit's own model. `c_allocator` keeps this independent of the host's allocator without
/// wasting a full page per tiny allocation.
const gpa = std.heap.c_allocator;

pub const max_depth = wire.max_depth;

/// `ZtsMenuActivateFn` in the shim.
const ActivateFn = *const fn (ctx: ?*anyopaque, command: u16) callconv(.c) void;

extern "c" fn zts_menu_init() c_int;
extern "c" fn zts_menu_new(callback: ?ActivateFn, ctx: ?*anyopaque) ?*anyopaque;
extern "c" fn zts_menu_set_activator(raw: ?*anyopaque, callback: ?ActivateFn, ctx: ?*anyopaque) void;
extern "c" fn zts_menu_free(raw: ?*anyopaque) void;
extern "c" fn zts_menu_apply(raw: ?*anyopaque, entries: ?[*]const wire.WireEntry, count: usize) c_int;
extern "c" fn zts_menu_root(raw: ?*anyopaque) ?*anyopaque;
extern "c" fn zts_menu_set_app(raw: ?*anyopaque) void;
extern "c" fn zts_menu_set_window(raw: ?*anyopaque, ns_window: ?*anyopaque) void;
extern "c" fn zts_menu_popup(raw: ?*anyopaque, ns_view: ?*anyopaque, x: f64, y: f64, has_position: c_int) c_int;
extern "c" fn zts_menu_window_new(width: f64, height: f64) ?*anyopaque;
extern "c" fn zts_menu_window_free(ns_window: ?*anyopaque) void;

// Introspection (tests, plus hosts that want to restyle the bar).
extern "c" fn zts_menu_item_count(raw_menu: ?*anyopaque) usize;
extern "c" fn zts_menu_item_title(raw_menu: ?*anyopaque, index: usize) ?[*:0]u8;
extern "c" fn zts_menu_item_key_equivalent(raw_menu: ?*anyopaque, index: usize) ?[*:0]u8;
extern "c" fn zts_menu_item_key_mask(raw_menu: ?*anyopaque, index: usize) c_int;
extern "c" fn zts_menu_item_enabled(raw_menu: ?*anyopaque, index: usize) c_int;
extern "c" fn zts_menu_item_state(raw_menu: ?*anyopaque, index: usize) c_int;
extern "c" fn zts_menu_item_has_role(raw_menu: ?*anyopaque, index: usize) c_int;
extern "c" fn zts_menu_item_tag(raw_menu: ?*anyopaque, index: usize) c_int;
extern "c" fn zts_menu_submenu_at(raw_menu: ?*anyopaque, index: usize) ?*anyopaque;
extern "c" fn zts_menu_fire(raw: ?*anyopaque, command: u16) c_int;
extern "c" fn zts_native_free(ptr: ?*anyopaque) void;

/// One `NSMenu` handle plus the wire it currently renders (`command` → `MenuId`).
const Menu = struct {
    /// Monotonic token passed to ObjC (`@ptrFromInt(uid)`) so stale callbacks never deref freed memory.
    uid: usize,
    /// `null` = the application menu bar.
    label: ?[]const u8,
    handle: *anyopaque,
    wire: ?wire.Wire = null,
    /// `NSWindow *` registered for this label (window menus only).
    window: ?*anyopaque = null,
};

var lock: cstr.SpinLock = .{};
var next_uid: usize = 1;
var menus: std.ArrayListUnmanaged(*Menu) = .empty;
/// Menus with no attachment (the tray owns them); kept apart from `menus` so `findMenuLocked(null)`
/// keeps meaning "the application menu bar".
var detached: std.ArrayListUnmanaged(*Menu) = .empty;
/// Stack-local popup menus tracked only while `zts_menu_popup` is active.
var popups: std.ArrayListUnmanaged(*Menu) = .empty;
var activator: menu.Activator = .{};

fn nextUidLocked() usize {
    const uid = next_uid;
    next_uid +%= 1;
    if (next_uid == 0) next_uid = 1;
    return uid;
}

fn findMenuLocked(label: ?[]const u8) ?*Menu {
    for (menus.items) |m| {
        const matches = if (label) |l| (m.label != null and std.mem.eql(u8, m.label.?, l)) else m.label == null;
        if (matches) return m;
    }
    return null;
}

fn findByUidLocked(uid: usize) ?*Menu {
    for (menus.items) |m| {
        if (m.uid == uid) return m;
    }
    for (detached.items) |m| {
        if (m.uid == uid) return m;
    }
    for (popups.items) |m| {
        if (m.uid == uid) return m;
    }
    return null;
}

fn removePopupLocked(target: *Menu) void {
    for (popups.items, 0..) |m, i| {
        if (m != target) continue;
        _ = popups.orderedRemove(i);
        return;
    }
}

fn destroyMenu(m: *Menu) void {
    zts_menu_free(m.handle);
    if (m.wire) |*w| w.deinit();
    if (m.label) |l| gpa.free(l);
    gpa.destroy(m);
}

/// AppKit `action:` receiver → the core's `Activator`.
fn onActivate(ctx: ?*anyopaque, command: u16) callconv(.c) void {
    const uid: usize = @intFromPtr(ctx orelse return);
    if (uid == 0) return;

    var stack_buf: [128]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |buf| gpa.free(buf);

    lock.acquire();
    const m = findByUidLocked(uid) orelse {
        lock.release();
        return;
    };
    const w = m.wire orelse {
        lock.release();
        return;
    };
    const id = w.idForCommand(command) orelse {
        lock.release();
        return;
    };
    const id_copy: []const u8 = if (id.len <= stack_buf.len) blk: {
        @memcpy(stack_buf[0..id.len], id);
        break :blk stack_buf[0..id.len];
    } else blk: {
        const dup = gpa.dupe(u8, id) catch {
            lock.release();
            return;
        };
        heap_buf = dup;
        break :blk dup;
    };
    const act = activator;
    lock.release();

    act.call(act.ctx, id_copy);
}

fn ensureMenu(label: ?[]const u8) Error!*Menu {
    lock.acquire();
    if (findMenuLocked(label)) |m| {
        lock.release();
        return m;
    }
    const uid = nextUidLocked();
    lock.release();

    const copy = if (label) |l| (gpa.dupe(u8, l) catch return error.OutOfMemory) else null;
    errdefer if (copy) |c| gpa.free(c);

    const m = gpa.create(Menu) catch return error.OutOfMemory;
    errdefer gpa.destroy(m);
    const handle = zts_menu_new(onActivate, @ptrFromInt(uid)) orelse return error.Unavailable;
    errdefer zts_menu_free(handle);
    m.* = .{ .uid = uid, .label = copy, .handle = handle };

    var duplicate: ?*Menu = null;
    lock.acquire();
    if (findMenuLocked(label)) |existing| {
        duplicate = existing;
    } else {
        menus.append(gpa, m) catch {
            lock.release();
            return error.OutOfMemory;
        };
    }
    lock.release();

    if (duplicate) |existing| {
        zts_menu_free(handle);
        gpa.destroy(m);
        if (copy) |c| gpa.free(c);
        return existing;
    }
    return m;
}

/// Rebuilds `m` from `snapshot`; the previous wire is only dropped once AppKit accepted the new one.
fn applyTo(m: *Menu, snapshot: menu.Snapshot) Error!void {
    var next = try wire.build(gpa, snapshot, .macos);
    if (zts_menu_apply(m.handle, next.entries.ptr, next.entries.len) != 0) {
        next.deinit();
        return error.Failed;
    }

    lock.acquire();
    var old = m.wire;
    m.wire = next;
    const uid = m.uid;
    const handle = m.handle;
    lock.release();

    if (old) |*prev| prev.deinit();
    zts_menu_set_activator(handle, onActivate, @ptrFromInt(uid));
}

fn applyApp(_: ?*anyopaque, snapshot: menu.Snapshot) Error!void {
    const m = try ensureMenu(null);
    try applyTo(m, snapshot);
    lock.acquire();
    const handle = m.handle;
    lock.release();
    zts_menu_set_app(handle);
}

fn applyWindow(_: ?*anyopaque, window: ?[]const u8, snapshot: menu.Snapshot) Error!void {
    const label = window orelse return applyApp(null, snapshot);
    const m = try ensureMenu(label);
    try applyTo(m, snapshot);
    lock.acquire();
    const ns_window = m.window;
    const handle = m.handle;
    lock.release();
    if (ns_window) |w| zts_menu_set_window(handle, w);
}

fn popup(_: ?*anyopaque, window: ?[]const u8, snapshot: menu.Snapshot, at: ?menu.Position) Error!void {
    var w = try wire.build(gpa, snapshot, .macos);
    defer w.deinit();

    lock.acquire();
    const view: ?*anyopaque = blk: {
        const label = window orelse break :blk null;
        const m = findMenuLocked(label) orelse break :blk null;
        break :blk m.window;
    };
    const uid = nextUidLocked();
    lock.release();

    // A throwaway handle: the popup blocks until dismissed, so nothing has to outlive this call.
    // The stack-local `Menu` is registered in `popups` so `onActivate` maps `command` → `MenuId`.
    var temp: Menu = .{ .uid = uid, .label = null, .handle = undefined, .wire = w, .window = view };
    const handle = zts_menu_new(onActivate, @ptrFromInt(uid)) orelse return error.Unavailable;
    defer zts_menu_free(handle);
    temp.handle = handle;

    if (zts_menu_apply(handle, w.entries.ptr, w.entries.len) != 0) return error.Failed;

    lock.acquire();
    popups.append(gpa, &temp) catch {
        lock.release();
        return error.OutOfMemory;
    };
    lock.release();
    defer {
        lock.acquire();
        removePopupLocked(&temp);
        lock.release();
    }

    const position = at orelse menu.Position{ .x = 0, .y = 0 };
    const shown = zts_menu_popup(handle, view, position.x, position.y, if (at != null) 1 else 0);
    if (shown == 0) return error.Unavailable;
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

/// The AppKit menu backend. `registerWindow` must run for every toplevel that wants a menu bar.
pub fn backend() menu.Backend {
    return .{ .vtable = &vtable };
}

// ============================================================================
// Window attachment / host API
// ============================================================================

/// Registers a toplevel `NSWindow *` so a window menu can be installed on it. A menu that was
/// applied before the window existed is attached immediately (same replay rule as GTK).
pub fn registerWindow(label: []const u8, ns_window: ?*anyopaque) Error!void {
    const handle = ns_window orelse return error.Unsupported;
    const m = try ensureMenu(label);
    lock.acquire();
    m.window = handle;
    const has_wire = m.wire != null;
    const menu_handle = m.handle;
    lock.release();
    if (has_wire) zts_menu_set_window(menu_handle, handle);
}

/// Forgets a window (the `NSWindow` itself belongs to the host).
pub fn unregisterWindow(label: []const u8) void {
    var removed: ?*Menu = null;
    lock.acquire();
    for (menus.items, 0..) |m, i| {
        if (m.label == null or !std.mem.eql(u8, m.label.?, label)) continue;
        removed = menus.orderedRemove(i);
        break;
    }
    lock.release();
    if (removed) |m| destroyMenu(m);
}

/// The `NSMenu *` currently rendered for `label` (`null` = the app menu), if any.
pub fn menuFor(label: ?[]const u8) ?*anyopaque {
    lock.acquire();
    const m = findMenuLocked(label) orelse {
        lock.release();
        return null;
    };
    const handle = m.handle;
    lock.release();
    return zts_menu_root(handle);
}

/// The opaque handle behind `label` (tests drive activations through it).
pub fn handleFor(label: ?[]const u8) ?*anyopaque {
    lock.acquire();
    defer lock.release();
    const m = findMenuLocked(label) orelse return null;
    return m.handle;
}

// ============================================================================
// Detached menus (tray icons and hosts that own the `NSMenu` themselves)
// ============================================================================

/// Builds an `NSMenu` that is not attached to a window or the app bar. It shares this module's
/// `Activator`, so a click anywhere (tray, popover, …) still reaches the item's
/// `Channel<string>` exactly like a menu-bar item.
///
/// The returned handle must be released with `freeDetached`; the `NSMenu *` itself is
/// `nsMenuOf(handle)`.
pub fn buildDetached(snapshot: menu.Snapshot) Error!*anyopaque {
    lock.acquire();
    const uid = nextUidLocked();
    lock.release();

    const m = gpa.create(Menu) catch return error.OutOfMemory;
    errdefer gpa.destroy(m);
    m.* = .{ .uid = uid, .label = null, .handle = undefined };
    m.handle = zts_menu_new(onActivate, @ptrFromInt(uid)) orelse return error.Unavailable;
    errdefer zts_menu_free(m.handle);
    try applyTo(m, snapshot);
    errdefer if (m.wire) |*w| w.deinit();
    lock.acquire();
    detached.append(gpa, m) catch {
        lock.release();
        return error.OutOfMemory;
    };
    lock.release();
    return m.handle;
}

/// Releases a detached menu handle returned by `buildDetached`.
pub fn freeDetached(handle: ?*anyopaque) void {
    const target = handle orelse return;
    var removed: ?*Menu = null;
    lock.acquire();
    for (detached.items, 0..) |m, i| {
        if (m.handle != target) continue;
        removed = detached.orderedRemove(i);
        break;
    }
    lock.release();
    if (removed) |m| destroyMenu(m);
}

/// The `NSMenu *` behind a handle from `buildDetached` / `handleFor`.
pub fn nsMenuOf(handle: ?*anyopaque) ?*anyopaque {
    return zts_menu_root(handle);
}

/// Clears the process-global registry (tests keep the fixtures isolated).
pub fn resetForTesting() void {
    lock.acquire();
    var old_menus = menus;
    menus = .empty;
    var old_detached = detached;
    detached = .empty;
    activator = .{};
    lock.release();

    for (old_menus.items) |m| destroyMenu(m);
    old_menus.deinit(gpa);
    for (old_detached.items) |m| destroyMenu(m);
    old_detached.deinit(gpa);
}

// ============================================================================
// Tests — these build real NSMenus (macOS CI runs them; a headless session skips)
// ============================================================================

const testing = std.testing;

fn titleOf(allocator: Allocator, raw_menu: ?*anyopaque, index: usize) ![]u8 {
    const raw = zts_menu_item_title(raw_menu, index) orelse return error.NoTitle;
    defer zts_native_free(@ptrCast(raw));
    return allocator.dupe(u8, std.mem.span(raw));
}

fn keyOf(allocator: Allocator, raw_menu: ?*anyopaque, index: usize) ![]u8 {
    const raw = zts_menu_item_key_equivalent(raw_menu, index) orelse return allocator.dupe(u8, "");
    defer zts_native_free(@ptrCast(raw));
    return allocator.dupe(u8, std.mem.span(raw));
}

test "cocoa menu mirrors the flattened snapshot: nesting, labels, state, accelerators" {
    if (zts_menu_init() == 0) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const entries = [_]menu.Entry{
        .{ .kind = .submenu, .id = "1", .text = "_File", .depth = 0 },
        .{ .kind = .item, .id = "2", .text = "_New", .depth = 1, .accelerator = menu.Accelerator.parse("CmdOrCtrl+N") catch unreachable },
        .{ .kind = .separator, .id = "3", .text = "", .depth = 1 },
        .{ .kind = .item, .id = "4", .text = "E_xit", .depth = 1, .enabled = false, .predefined = .Quit },
        .{ .kind = .submenu, .id = "5", .text = "_View", .depth = 0 },
        .{ .kind = .item, .id = "6", .text = "_Grid", .depth = 1, .item_kind = .Check, .checked = true },
        .{ .kind = .item, .id = "7", .text = "Fish & Chips", .depth = 0 },
    };
    try backend().applyAppMenu(.{ .entries = &entries });

    const root = menuFor(null) orelse return error.NotAttached;
    try testing.expectEqual(@as(usize, 3), zts_menu_item_count(root));

    // (1) AppKit has no mnemonics: `_File` must render as `File`.
    const file_title = try titleOf(testing.allocator, root, 0);
    defer testing.allocator.free(file_title);
    try testing.expectEqualStrings("File", file_title);

    // (2) `File` holds New / separator / Exit.
    const file_menu = zts_menu_submenu_at(root, 0) orelse return error.NoSubmenu;
    try testing.expectEqual(@as(usize, 3), zts_menu_item_count(file_menu));

    const new_title = try titleOf(testing.allocator, file_menu, 0);
    defer testing.allocator.free(new_title);
    try testing.expectEqualStrings("New", new_title);

    // (3) The accelerator lives on the item itself (rendered *and* active on macOS).
    const key = try keyOf(testing.allocator, file_menu, 0);
    defer testing.allocator.free(key);
    try testing.expectEqualStrings("n", key);
    const mask = zts_menu_item_key_mask(file_menu, 0);
    try testing.expect(mask & 0x8 != 0); // Command (from CmdOrCtrl)

    // (4) Quit is a native role (`terminate:`) and disabled.
    const quit_title = try titleOf(testing.allocator, file_menu, 2);
    defer testing.allocator.free(quit_title);
    try testing.expectEqualStrings("Exit", quit_title);
    try testing.expectEqual(@as(c_int, 1), zts_menu_item_has_role(file_menu, 2));
    try testing.expectEqual(@as(c_int, 0), zts_menu_item_enabled(file_menu, 2));

    // (5) A check item round-trips `state`, and `&` stays a literal on macOS.
    const view_menu = zts_menu_submenu_at(root, 1) orelse return error.NoSubmenu;
    try testing.expectEqual(@as(c_int, 1), zts_menu_item_state(view_menu, 0));
    const grid = try titleOf(testing.allocator, view_menu, 0);
    defer testing.allocator.free(grid);
    try testing.expectEqualStrings("Grid", grid);
    const chips = try titleOf(testing.allocator, root, 2);
    defer testing.allocator.free(chips);
    try testing.expectEqualStrings("Fish & Chips", chips);
    try testing.expectEqual(@as(c_int, 0), zts_menu_item_has_role(root, 2));

    // (6) Re-applying replaces the items instead of stacking a second menu.
    try backend().applyAppMenu(.{ .entries = &entries });
    try testing.expectEqual(@as(usize, 3), zts_menu_item_count(menuFor(null).?));

    std.debug.print("OK menu-cocoa checks=6 items={d}\n", .{zts_menu_item_count(root)});
}

test "cocoa activation reports the MenuId through the bridge object" {
    if (zts_menu_init() == 0) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const Recorder = struct {
        var bufs: [4][64]u8 = undefined;
        var lens: [4]usize = .{ 0, 0, 0, 0 };
        var count: usize = 0;
        fn record(_: ?*anyopaque, id: []const u8) void {
            if (count < bufs.len) {
                const n = @min(id.len, bufs[count].len);
                @memcpy(bufs[count][0..n], id[0..n]);
                lens[count] = n;
            }
            count += 1;
        }
        fn idAt(idx: usize) []const u8 {
            return bufs[idx][0..lens[idx]];
        }
    };
    Recorder.count = 0;
    backend().setActivator(.{ .call = Recorder.record });

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "save", .text = "Save", .depth = 0 },
        .{ .kind = .item, .id = "grid", .text = "Grid", .depth = 0, .item_kind = .Check },
    };
    try backend().applyAppMenu(.{ .entries = &entries });

    const handle = handleFor(null) orelse return error.NotAttached;
    try testing.expectEqual(@as(c_int, 1), zts_menu_fire(handle, 1));
    try testing.expectEqual(@as(usize, 1), Recorder.count);
    try testing.expectEqualStrings("save", Recorder.idAt(0));

    try testing.expectEqual(@as(c_int, 1), zts_menu_fire(handle, 2));
    try testing.expectEqualStrings("grid", Recorder.idAt(1));

    // An unknown command is simply not found.
    try testing.expectEqual(@as(c_int, 0), zts_menu_fire(handle, 99));
}

test "cocoa per-window menus attach to the registered NSWindow" {
    if (zts_menu_init() == 0) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const window = zts_menu_window_new(320, 200) orelse return error.SkipZigTest;
    defer zts_menu_window_free(window);

    // A menu applied before the window exists is replayed by `registerWindow`.
    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "only", .text = "Only", .depth = 0 },
    };
    try backend().applyWindowMenu("main", .{ .entries = &entries });
    try registerWindow("main", window);
    try testing.expectEqual(@as(usize, 1), zts_menu_item_count(menuFor("main").?));

    // Replacing it through the backend keeps the same NSMenu object (attached to the window).
    try backend().applyWindowMenu("main", .{ .entries = &entries });
    try testing.expectEqual(@as(usize, 1), zts_menu_item_count(menuFor("main").?));

    // A `null` label is the app menu bar.
    try backend().applyWindowMenu(null, .{ .entries = &entries });
    try testing.expect(menuFor(null) != null);

    unregisterWindow("main");
    try testing.expect(menuFor("main") == null);
}

test "cocoa popup accepts a registered NSWindow handle without selector crash" {
    if (zts_menu_init() == 0) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const window = zts_menu_window_new(320, 200) orelse return error.SkipZigTest;
    defer zts_menu_window_free(window);
    try registerWindow("main", window);

    // Use an empty snapshot so AppKit converts NSWindow -> contentView and computes coordinates
    // without entering a blocking modal tracking loop in headless CI.
    const empty = [_]menu.Entry{};
    backend().popup("main", .{ .entries = &empty }, .{ .x = 12, .y = 24 }) catch |err| switch (err) {
        error.Unavailable => {},
        else => return err,
    };
}

test "cocoa menu activation allows re-entrant window removal without deadlock or UAF" {
    if (zts_menu_init() == 0) return error.SkipZigTest;
    resetForTesting();
    defer resetForTesting();

    const Reentrant = struct {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        var count: usize = 0;
        fn call(_: ?*anyopaque, id: []const u8) void {
            const n = @min(id.len, buf.len);
            @memcpy(buf[0..n], id[0..n]);
            len = n;
            count += 1;
            unregisterWindow("reent");
        }
    };
    Reentrant.count = 0;
    Reentrant.len = 0;
    backend().setActivator(.{ .call = Reentrant.call });

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "close-self", .text = "Close", .depth = 0 },
    };
    try backend().applyWindowMenu("reent", .{ .entries = &entries });
    const handle = handleFor("reent") orelse return error.NotAttached;
    try testing.expectEqual(@as(c_int, 1), zts_menu_fire(handle, 1));
    try testing.expectEqual(@as(usize, 1), Reentrant.count);
    try testing.expectEqualStrings("close-self", Reentrant.buf[0..Reentrant.len]);
    try testing.expect(handleFor("reent") == null);
}

test "the app menu handle is reusable and the backend fails closed without AppKit" {
    resetForTesting();
    defer resetForTesting();

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "x", .text = "X", .depth = 0 },
    };
    try backend().applyAppMenu(.{ .entries = &entries });
    const first = handleFor(null).?;
    try backend().applyAppMenu(.{ .entries = &entries });
    try testing.expectEqual(first, handleFor(null).?);

    // A snapshot that skips a level must never reach AppKit.
    const broken = [_]menu.Entry{
        .{ .kind = .item, .id = "deep", .text = "Deep", .depth = 1 },
    };
    try testing.expectError(error.InvalidMenuDepth, backend().applyAppMenu(.{ .entries = &broken }));
}
