//! Windows native menus via Win32 (`CreateMenu` / `CreatePopupMenu` / `AppendMenuW` / `SetMenu`).
//!
//! The core hands over a **flattened pre-order snapshot** with a `depth` per entry (see
//! `docs/architecture/tauri-menu-tray.md`). `snapshot_wire.zig` validates it and rewrites the
//! platform-specific bits (labels, accelerator text, command ids); this file owns the `HMENU`
//! construction and the activation plumbing:
//!
//! * **Activation** — every window is subclassed (`SetWindowSubclass`), so `WM_COMMAND` arrives
//!   with `LOWORD(wParam)` = the 1-based command id; that id is mapped back to the wire `MenuId`
//!   and pushed into the item's `Channel<string>`. Upstream `muda` does the same thing.
//! * **App menu** — Win32 has no application-wide menu bar: a menu belongs to a window, so
//!   `set_as_app_menu` is applied to every registered window and replayed for windows created
//!   later (identical to the GTK backend's model).
//! * **Popup** — `TrackPopupMenu(TPM_RETURNCMD)` returns the chosen id synchronously, so no
//!   `WM_COMMAND` round trip is involved (also what `muda` does).
//!
//! Everything is process-global, like the Win32 menu API itself.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const menu = @import("zts_tauri").menu;
const wire = menu.snapshot_wire;
const win = @import("../native_win32.zig");
const cstr = @import("../native_cstr.zig");

const Error = menu.MenuError;

/// Process-lifetime allocations: an `HMENU` lives until the window (or the process) goes away.
const gpa = std.heap.c_allocator;

pub const max_depth = wire.max_depth;

// ============================================================================
// Win32 surface (hand-declared: no `@cImport`)
// ============================================================================

const CALL: std.builtin.CallingConvention = .winapi;
const HWND = ?*anyopaque;
const HMENU = ?*anyopaque;
const UINT = u32;
const WPARAM = usize;
const LPARAM = isize;
const LRESULT = isize;
const DWORD = u32;
const BOOL = c_int;

const WM_COMMAND: UINT = 0x0111;
const WM_NCDESTROY: UINT = 0x0082;

// `MF_*` / `TPM_*` flags. `MF_ENABLED` and `MF_UNCHECKED` are both 0, hence the OR-only style.
const MF_STRING: UINT = 0x0000;
const MF_POPUP: UINT = 0x0010;
const MF_SEPARATOR: UINT = 0x0800;
const MF_GRAYED: UINT = 0x0001;
const MF_CHECKED: UINT = 0x0008;
const MF_BYCOMMAND: UINT = 0x0000;

const TPM_LEFTALIGN: UINT = 0x0000;
const TPM_RIGHTBUTTON: UINT = 0x0002;
const TPM_RETURNCMD: UINT = 0x0100;

const WS_OVERLAPPEDWINDOW: DWORD = 0x00CF0000;

pub const POINT = extern struct { x: i32, y: i32 };
pub const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

const SubclassProc = *const fn (HWND, UINT, WPARAM, LPARAM, usize, usize) callconv(CALL) LRESULT;

const WNDCLASSW = extern struct {
    style: UINT,
    lpfnWndProc: *const fn (HWND, UINT, WPARAM, LPARAM) callconv(CALL) LRESULT,
    cbClsExtra: c_int,
    cbWndExtra: c_int,
    hInstance: ?*anyopaque,
    hIcon: ?*anyopaque,
    hCursor: ?*anyopaque,
    hbrBackground: ?*anyopaque,
    lpszMenuName: ?[*:0]const u16,
    lpszClassName: ?[*:0]const u16,
};

extern "user32" fn CreateMenu() callconv(CALL) HMENU;
extern "user32" fn CreatePopupMenu() callconv(CALL) HMENU;
extern "user32" fn AppendMenuW(hMenu: HMENU, uFlags: UINT, uIDNewItem: usize, lpNewItem: ?[*:0]const u16) callconv(CALL) BOOL;
extern "user32" fn DestroyMenu(hMenu: HMENU) callconv(CALL) BOOL;
extern "user32" fn SetMenu(hWnd: HWND, hMenu: HMENU) callconv(CALL) BOOL;
extern "user32" fn GetMenu(hWnd: HWND) callconv(CALL) HMENU;
extern "user32" fn DrawMenuBar(hWnd: HWND) callconv(CALL) BOOL;
extern "user32" fn GetMenuItemCount(hMenu: HMENU) callconv(CALL) c_int;
extern "user32" fn GetSubMenu(hMenu: HMENU, nPos: c_int) callconv(CALL) HMENU;
extern "user32" fn GetMenuState(hMenu: HMENU, uId: UINT, uFlags: UINT) callconv(CALL) UINT;
extern "user32" fn GetMenuStringW(hMenu: HMENU, uIDItem: UINT, lpString: [*]u16, cchMax: c_int, uFlags: UINT) callconv(CALL) c_int;
extern "user32" fn TrackPopupMenu(hMenu: HMENU, uFlags: UINT, x: c_int, y: c_int, nReserved: c_int, hWnd: HWND, prcRect: ?*const RECT) callconv(CALL) BOOL;
extern "user32" fn GetCursorPos(lpPoint: *POINT) callconv(CALL) BOOL;
extern "user32" fn ClientToScreen(hWnd: HWND, lpPoint: *POINT) callconv(CALL) BOOL;
extern "user32" fn SetForegroundWindow(hWnd: HWND) callconv(CALL) BOOL;
extern "user32" fn DefWindowProcW(hWnd: HWND, Msg: UINT, wParam: WPARAM, lParam: LPARAM) callconv(CALL) LRESULT;
extern "user32" fn RegisterClassW(lpWndClass: *const WNDCLASSW) callconv(CALL) u16;
extern "user32" fn CreateWindowExW(
    dwExStyle: DWORD,
    lpClassName: ?[*:0]const u16,
    lpWindowName: ?[*:0]const u16,
    dwStyle: DWORD,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    hWndParent: HWND,
    hMenu: HMENU,
    hInstance: ?*anyopaque,
    lpParam: ?*anyopaque,
) callconv(CALL) HWND;
extern "user32" fn DestroyWindow(hWnd: HWND) callconv(CALL) BOOL;
extern "user32" fn SendMessageW(hWnd: HWND, Msg: UINT, wParam: WPARAM, lParam: LPARAM) callconv(CALL) LRESULT;
extern "kernel32" fn GetModuleHandleW(lpModuleName: ?[*:0]const u16) callconv(CALL) ?*anyopaque;

extern "comctl32" fn SetWindowSubclass(hWnd: HWND, pfnSubclass: SubclassProc, uIdSubclass: usize, dwRefData: usize) callconv(CALL) BOOL;
extern "comctl32" fn RemoveWindowSubclass(hWnd: HWND, pfnSubclass: SubclassProc, uIdSubclass: usize) callconv(CALL) BOOL;
extern "comctl32" fn DefSubclassProc(hWnd: HWND, uMsg: UINT, wParam: WPARAM, lParam: LPARAM) callconv(CALL) LRESULT;

/// Identifies our subclass among whoever else subclasses the window (`muda` also uses one).
const subclass_id: usize = 0x5A_54_53; // "ZTS"

fn loword(value: usize) u16 {
    return @truncate(value);
}

// ============================================================================
// State
// ============================================================================

const Window = struct {
    uid: usize,
    label: []const u8,
    /// Cleared when the `HWND` dies (`WM_NCDESTROY`), so a late backend call cannot use it.
    hwnd: ?HWND,
    menu: ?HMENU = null,
};

var lock: cstr.SpinLock = .{};
var next_uid: usize = 1;
var windows: std.ArrayListUnmanaged(*Window) = .empty;
/// App-wide snapshot, replayed for windows that follow it (they all render their own `HMENU`).
var app_entries: ?[]menu.Entry = null;
/// Per-window snapshots (`set_as_window_menu`), keyed by label.
var window_entries: std.StringHashMapUnmanaged([]menu.Entry) = .empty;
var activator: menu.Activator = .{};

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

fn findWindowLocked(label: []const u8) ?*Window {
    for (windows.items) |entry| {
        if (std.mem.eql(u8, entry.label, label)) return entry;
    }
    return null;
}

fn findWindowByUidLocked(uid: usize) ?*Window {
    for (windows.items) |entry| {
        if (entry.uid == uid) return entry;
    }
    return null;
}

fn entriesForLocked(label: []const u8) ?[]menu.Entry {
    return window_entries.get(label) orelse app_entries;
}

/// The `MenuId` behind a Win32 command id, in the scope that built the menu.
fn menuIdForCommand(entries: []const menu.Entry, command: u16) ?[]const u8 {
    if (command == 0) return null;
    const index = @as(usize, command) - 1;
    if (index >= entries.len) return null;
    return entries[index].id;
}

// ============================================================================
// HMENU construction
// ============================================================================

/// Builds an `HMENU` from a flattened snapshot. `as_popup` chooses `CreatePopupMenu` over `CreateMenu`.
fn buildMenu(entries: []const menu.Entry, as_popup: bool) Error!HMENU {
    const root = if (as_popup) CreatePopupMenu() else CreateMenu();
    if (root == null) return error.Failed;
    var ok = false;
    defer {
        if (!ok) _ = DestroyMenu(root);
    }

    var shells: [max_depth + 1]?HMENU = @splat(null);
    shells[0] = root;

    for (entries, 0..) |entry, i| {
        if (entry.depth > max_depth) return error.InvalidMenuDepth;
        const depth: usize = entry.depth;
        const parent = shells[depth] orelse return error.InvalidMenuDepth;

        if (entry.predefined != null and entry.predefined.? == .Separator) {
            if (AppendMenuW(parent, MF_SEPARATOR, 0, null) == 0) return error.Failed;
            var d = depth + 1;
            while (d <= max_depth) : (d += 1) shells[d] = null;
            continue;
        }

        const text = try labelFor(entry);
        defer gpa.free(text);

        if (entry.kind == .submenu) {
            const submenu = CreatePopupMenu() orelse return error.Failed;
            if (AppendMenuW(parent, MF_POPUP, @intFromPtr(submenu), text.ptr) == 0) {
                _ = DestroyMenu(submenu);
                return error.Failed;
            }
            if (depth + 1 > max_depth) return error.InvalidMenuDepth;
            shells[depth + 1] = submenu;
            var d = depth + 2;
            while (d <= max_depth) : (d += 1) shells[d] = null;
            continue;
        }

        var flags: UINT = MF_STRING;
        if (!entry.enabled) flags |= MF_GRAYED;
        if (entry.checked) flags |= MF_CHECKED;
        const command = try wire.commandId(i);
        if (AppendMenuW(parent, flags, command, text.ptr) == 0) return error.Failed;
        var d = depth + 1;
        while (d <= max_depth) : (d += 1) shells[d] = null;
    }

    ok = true;
    return root;
}

/// `&`-encoded label plus the right-aligned accelerator text (`"&New\tCtrl+N"`), as UTF-16.
fn labelFor(entry: menu.Entry) Error![:0]u16 {
    const label = wire.labelFor(gpa, wire.textOf(entry), .windows) catch return error.OutOfMemory;
    defer gpa.free(label);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    aw.writer.writeAll(label) catch return error.OutOfMemory;
    if (entry.accelerator) |acc| {
        const accel = wire.acceleratorText(gpa, acc) catch return error.OutOfMemory;
        defer gpa.free(accel);
        if (accel.len > 0) {
            aw.writer.writeByte('\t') catch return error.OutOfMemory;
            aw.writer.writeAll(accel) catch return error.OutOfMemory;
        }
    }
    return win.utf8ToUtf16ZAlloc(gpa, aw.written()) catch error.OutOfMemory;
}

// ============================================================================
// Window attachment
// ============================================================================

fn subclassProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM, uIdSubclass: usize, dwRefData: usize) callconv(CALL) LRESULT {
    _ = uIdSubclass;
    switch (msg) {
        WM_COMMAND => {
            const command = loword(wparam);
            var id_buf: [128]u8 = undefined;
            var heap_id: ?[]u8 = null;
            var id_copy: []const u8 = "";
            var act: menu.Activator = .{};
            var found = false;

            lock.acquire();
            if (findWindowByUidLocked(dwRefData)) |entry| {
                if (entriesForLocked(entry.label)) |entries| {
                    if (menuIdForCommand(entries, command)) |id| {
                        if (id.len <= id_buf.len) {
                            @memcpy(id_buf[0..id.len], id);
                            id_copy = id_buf[0..id.len];
                            act = activator;
                            found = true;
                        } else if (gpa.dupe(u8, id)) |duped| {
                            heap_id = duped;
                            id_copy = duped;
                            act = activator;
                            found = true;
                        } else |_| {}
                    }
                }
            }
            lock.release();

            if (found) {
                defer if (heap_id) |h| gpa.free(h);
                act.call(act.ctx, id_copy);
                return 0;
            }
            return DefSubclassProc(hwnd, msg, wparam, lparam);
        },
        WM_NCDESTROY => {
            _ = RemoveWindowSubclass(hwnd, subclassProc, subclass_id);
            lock.acquire();
            if (findWindowByUidLocked(dwRefData)) |entry| entry.hwnd = null;
            lock.release();
            return DefSubclassProc(hwnd, msg, wparam, lparam);
        },
        else => return DefSubclassProc(hwnd, msg, wparam, lparam),
    }
}

/// Rebuilds and installs the menu for `label` without holding `lock` across Win32 calls.
fn rebuildForLabel(label: []const u8) Error!void {
    lock.acquire();
    const window = findWindowLocked(label) orelse {
        lock.release();
        return;
    };
    const hwnd = window.hwnd orelse {
        lock.release();
        return error.Unavailable;
    };
    const uid = window.uid;
    const raw_entries = entriesForLocked(label) orelse {
        lock.release();
        return;
    };
    const entries_copy = cloneEntries(raw_entries) catch |err| {
        lock.release();
        return err;
    };
    lock.release();
    defer freeEntries(entries_copy);

    const built = try buildMenu(entries_copy, false);
    if (SetMenu(hwnd, built) == 0) {
        _ = DestroyMenu(built);
        return error.Failed;
    }
    _ = DrawMenuBar(hwnd);

    lock.acquire();
    var to_destroy: ?HMENU = built;
    if (findWindowByUidLocked(uid)) |live| {
        to_destroy = live.menu;
        live.menu = built;
    }
    lock.release();
    if (to_destroy) |old| _ = DestroyMenu(old);
}

/// Registers a toplevel `HWND` so menus can be installed on it (applies any menu already set).
pub fn registerWindow(label: []const u8, native: ?*anyopaque) Error!void {
    const hwnd: HWND = native orelse return error.Unsupported;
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
    const window = gpa.create(Window) catch return error.OutOfMemory;
    errdefer if (!inserted) gpa.destroy(window);
    window.* = .{ .uid = uid, .label = owned, .hwnd = hwnd };

    if (SetWindowSubclass(hwnd, subclassProc, subclass_id, uid) == 0) return error.Failed;
    errdefer if (!inserted) {
        _ = RemoveWindowSubclass(hwnd, subclassProc, subclass_id);
    };

    lock.acquire();
    if (findWindowLocked(label) != null) {
        lock.release();
        _ = RemoveWindowSubclass(hwnd, subclassProc, subclass_id);
        gpa.destroy(window);
        gpa.free(owned);
        return;
    }
    windows.append(gpa, window) catch {
        lock.release();
        return error.OutOfMemory;
    };
    inserted = true;
    lock.release();

    try rebuildForLabel(label);
}

/// Forgets a window: detaches the menu and our subclass, then frees the `HMENU` we own.
pub fn unregisterWindow(label: []const u8) void {
    var removed: ?*Window = null;
    var removed_entries: ?std.StringHashMapUnmanaged([]menu.Entry).KV = null;

    lock.acquire();
    for (windows.items, 0..) |window, i| {
        if (!std.mem.eql(u8, window.label, label)) continue;
        removed = windows.orderedRemove(i);
        break;
    }
    removed_entries = window_entries.fetchRemove(label);
    lock.release();

    if (removed) |window| {
        if (window.hwnd) |hwnd| {
            _ = SetMenu(hwnd, null);
            _ = DrawMenuBar(hwnd);
            _ = RemoveWindowSubclass(hwnd, subclassProc, subclass_id);
        }
        if (window.menu) |hmenu| _ = DestroyMenu(hmenu);
        gpa.free(window.label);
        gpa.destroy(window);
    }
    if (removed_entries) |kv| {
        gpa.free(kv.key);
        freeEntries(kv.value);
    }
}

// ============================================================================
// Backend vtable
// ============================================================================

fn applyApp(_: ?*anyopaque, snapshot: menu.Snapshot) Error!void {
    const stored = try cloneEntries(snapshot.entries);
    var stored_owned = true;
    errdefer if (stored_owned) freeEntries(stored);

    const Target = struct { uid: usize, hwnd: HWND };
    var targets: std.ArrayListUnmanaged(Target) = .empty;
    defer targets.deinit(gpa);

    lock.acquire();
    for (windows.items) |window| {
        if (window_entries.get(window.label) != null) continue;
        const hwnd = window.hwnd orelse continue;
        targets.append(gpa, .{ .uid = window.uid, .hwnd = hwnd }) catch {
            lock.release();
            return error.OutOfMemory;
        };
    }
    lock.release();

    for (targets.items) |target| {
        const built = try buildMenu(stored, false);
        if (SetMenu(target.hwnd, built) == 0) {
            _ = DestroyMenu(built);
            return error.Failed;
        }
        _ = DrawMenuBar(target.hwnd);

        lock.acquire();
        var to_destroy: ?HMENU = built;
        if (findWindowByUidLocked(target.uid)) |live| {
            to_destroy = live.menu;
            live.menu = built;
        }
        lock.release();
        if (to_destroy) |old| _ = DestroyMenu(old);
    }

    lock.acquire();
    const old_app = app_entries;
    app_entries = stored;
    stored_owned = false;
    lock.release();
    if (old_app) |old| freeEntries(old);
}

fn applyWindow(_: ?*anyopaque, window: ?[]const u8, snapshot: menu.Snapshot) Error!void {
    const label = window orelse return applyApp(null, snapshot);

    const stored = try cloneEntries(snapshot.entries);
    var stored_owned = true;
    errdefer if (stored_owned) freeEntries(stored);

    var old_entries: ?[]menu.Entry = null;
    lock.acquire();
    if (window_entries.getPtr(label)) |val_ptr| {
        old_entries = val_ptr.*;
        val_ptr.* = stored;
        stored_owned = false;
        lock.release();
    } else {
        lock.release();
        const key = gpa.dupe(u8, label) catch return error.OutOfMemory;
        errdefer gpa.free(key);
        lock.acquire();
        const gop = window_entries.getOrPut(gpa, key) catch {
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

    try rebuildForLabel(label);
}

fn popup(_: ?*anyopaque, window: ?[]const u8, snapshot: menu.Snapshot, at: ?menu.Position) Error!void {
    const label = window orelse return error.Unsupported;
    lock.acquire();
    const entry = findWindowLocked(label) orelse {
        lock.release();
        return error.Unavailable;
    };
    const hwnd = entry.hwnd orelse {
        lock.release();
        return error.Unavailable;
    };
    lock.release();

    const stored = try cloneEntries(snapshot.entries);
    defer freeEntries(stored);

    const hmenu = try buildMenu(stored, true);
    defer _ = DestroyMenu(hmenu);

    var point: POINT = .{ .x = 0, .y = 0 };
    if (at) |position| {
        point = .{ .x = @intFromFloat(@round(position.x)), .y = @intFromFloat(@round(position.y)) };
        _ = ClientToScreen(hwnd, &point);
    } else if (GetCursorPos(&point) == 0) {
        return error.Failed;
    }

    _ = SetForegroundWindow(hwnd);
    const chosen = TrackPopupMenu(hmenu, TPM_LEFTALIGN | TPM_RIGHTBUTTON | TPM_RETURNCMD, point.x, point.y, 0, hwnd, null);
    if (chosen > 0) {
        if (menuIdForCommand(stored, @intCast(chosen))) |id| fire(id);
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

/// The Win32 menu backend. Call `registerWindow` for every toplevel window first.
pub fn backend() menu.Backend {
    return .{ .vtable = &vtable };
}

/// The `HMENU` currently installed on a registered window (tests / hosts).
pub fn menuFor(label: []const u8) ?HMENU {
    lock.acquire();
    defer lock.release();
    const window = findWindowLocked(label) orelse return null;
    return window.menu;
}

// ============================================================================
// Detached menus (tray icons and hosts that own the `HMENU`)
// ============================================================================

const Inner = struct {
    refs: std.atomic.Value(u32),
    hmenu: HMENU,
    entries: []menu.Entry,
};

/// A reference-counted popup `HMENU` plus the snapshot it was built from (so a returned command
/// id can be mapped back to its `MenuId`). Activations go through this module's `Activator`.
pub const Detached = struct {
    /// Underlying Win32 popup menu handle.
    hmenu: HMENU,
    /// Shared reference-counted storage owning `hmenu` and its entries.
    inner: *Inner,

    /// Increments the reference count and returns a retained copy of this handle.
    pub fn retain(self: Detached) Detached {
        _ = self.inner.refs.fetchAdd(1, .monotonic);
        return self;
    }

    /// Releases one reference, destroying the `HMENU` and entries when the count hits zero.
    pub fn deinit(self: *Detached) void {
        const inner = self.inner;
        self.* = undefined;
        if (inner.refs.fetchSub(1, .acq_rel) == 1) {
            _ = DestroyMenu(inner.hmenu);
            freeEntries(inner.entries);
            gpa.destroy(inner);
        }
    }

    /// Maps a Win32 command id back to its wire `MenuId`, if present.
    pub fn idForCommand(self: Detached, command: u16) ?[]const u8 {
        return menuIdForCommand(self.inner.entries, command);
    }

    /// Returns the underlying popup `HMENU` handle.
    pub fn handle(self: Detached) HMENU {
        return self.hmenu;
    }
};

/// Builds a reference-counted detached popup `HMENU` from `snapshot`.
pub fn buildDetached(snapshot: menu.Snapshot) Error!Detached {
    const entries = try cloneEntries(snapshot.entries);
    errdefer freeEntries(entries);
    const inner = gpa.create(Inner) catch return error.OutOfMemory;
    errdefer gpa.destroy(inner);
    const hmenu = try buildMenu(entries, true);
    inner.* = .{ .refs = .init(1), .hmenu = hmenu, .entries = entries };
    return .{ .hmenu = hmenu, .inner = inner };
}

/// Reports an activation to the menu backend's `Activator` (tray items use this).
pub fn fire(id: []const u8) void {
    lock.acquire();
    const act = activator;
    lock.release();
    act.call(act.ctx, id);
}

/// Clears the process-global registry (tests keep the fixtures isolated).
pub fn resetForTesting() void {
    lock.acquire();
    var old_windows = windows;
    windows = .empty;
    const old_app = app_entries;
    app_entries = null;
    var old_map = window_entries;
    window_entries = .empty;
    activator = .{};
    next_uid = 1;
    lock.release();

    for (old_windows.items) |window| {
        if (window.hwnd) |hwnd| {
            _ = SetMenu(hwnd, null);
            _ = RemoveWindowSubclass(hwnd, subclassProc, subclass_id);
        }
        if (window.menu) |hmenu| _ = DestroyMenu(hmenu);
        gpa.free(window.label);
        gpa.destroy(window);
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
// Tests — these build real HMENUs (Windows CI runs them; other OSes do not compile this file)
// ============================================================================

const testing = std.testing;

fn win32TestWindow() ?HWND {
    const class_name = win.utf8ToUtf16ZAlloc(gpa, "ZtsMenuTestWindow") catch return null;
    defer gpa.free(class_name);
    const title = win.utf8ToUtf16ZAlloc(gpa, "Z-Ts menu test") catch return null;
    defer gpa.free(title);

    var wc = WNDCLASSW{
        .style = 0,
        .lpfnWndProc = testWindowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = GetModuleHandleW(null),
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class_name.ptr,
    };
    // A second test run in the same process would see `ERROR_CLASS_ALREADY_EXISTS`, which is fine.
    _ = RegisterClassW(&wc);
    return CreateWindowExW(0, class_name.ptr, title.ptr, WS_OVERLAPPEDWINDOW, 0, 0, 320, 200, null, null, wc.hInstance, null);
}

fn testWindowProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CALL) LRESULT {
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn menuString(hmenu: HMENU, item: u32) ![]u8 {
    var buffer: [256]u16 = undefined;
    const len = GetMenuStringW(hmenu, item, &buffer, buffer.len, MF_BYCOMMAND);
    if (len <= 0) return error.NoSuchItem;
    return win.utf16ZToUtf8(testing.allocator, @ptrCast(&buffer));
}

test "win32 menu mirrors the flattened snapshot: nesting, labels, state, accelerator text" {
    resetForTesting();
    defer resetForTesting();

    const hwnd = win32TestWindow() orelse return error.SkipZigTest;
    defer {
        _ = DestroyWindow(hwnd);
    }
    try registerWindow("main", hwnd);

    const entries = [_]menu.Entry{
        .{ .kind = .submenu, .id = "1", .text = "_File", .depth = 0 },
        .{ .kind = .item, .id = "2", .text = "_New", .depth = 1, .accelerator = menu.Accelerator.parse("CmdOrCtrl+N") catch unreachable },
        .{ .kind = .separator, .id = "3", .text = "", .depth = 1, .predefined = .Separator },
        .{ .kind = .item, .id = "4", .text = "E_xit", .depth = 1, .enabled = false, .predefined = .Quit },
        .{ .kind = .submenu, .id = "5", .text = "_View", .depth = 0 },
        .{ .kind = .item, .id = "6", .text = "_Grid", .depth = 1, .item_kind = .Check, .checked = true },
    };
    try backend().applyAppMenu(.{ .entries = &entries });

    // (1) `SetMenu` installed our bar on the window.
    const root = GetMenu(hwnd) orelse return error.NotAttached;
    try testing.expectEqual(root, menuFor("main").?);
    try testing.expectEqual(@as(c_int, 2), GetMenuItemCount(root));

    // (2) `File` holds New / separator / Exit; labels are `&`-encoded with the accelerator text.
    const file = GetSubMenu(root, 0) orelse return error.NoSubmenu;
    try testing.expectEqual(@as(c_int, 3), GetMenuItemCount(file));

    const new_label = try menuString(file, 2);
    defer testing.allocator.free(new_label);
    try testing.expectEqualStrings("&New\tCtrl+N", new_label);

    // (3) The disabled predefined item is greyed, the check item is checked.
    try testing.expect(GetMenuState(file, 4, MF_BYCOMMAND) & MF_GRAYED != 0);
    const view = GetSubMenu(root, 1) orelse return error.NoSubmenu;
    try testing.expect(GetMenuState(view, 6, MF_BYCOMMAND) & MF_CHECKED != 0);

    // (4) Re-applying replaces the bar instead of leaking a second `HMENU`.
    try backend().applyAppMenu(.{ .entries = &entries });
    try testing.expectEqual(@as(c_int, 2), GetMenuItemCount(GetMenu(hwnd).?));
}

test "win32 WM_COMMAND reaches the activator with the wire MenuId" {
    resetForTesting();
    defer resetForTesting();

    const hwnd = win32TestWindow() orelse return error.SkipZigTest;
    defer {
        _ = DestroyWindow(hwnd);
    }
    try registerWindow("main", hwnd);

    const Recorder = struct {
        var id_bufs: [4][64]u8 = undefined;
        var ids = [_][]const u8{ "", "", "", "" };
        var count: usize = 0;
        fn record(_: ?*anyopaque, id: []const u8) void {
            if (count < ids.len) {
                const n = @min(id.len, id_bufs[count].len);
                @memcpy(id_bufs[count][0..n], id[0..n]);
                ids[count] = id_bufs[count][0..n];
            }
            count += 1;
        }
    };
    Recorder.count = 0;
    backend().setActivator(.{ .call = Recorder.record });

    const entries = [_]menu.Entry{
        .{ .kind = .item, .id = "save", .text = "Save", .depth = 0 },
        .{ .kind = .item, .id = "grid", .text = "Grid", .depth = 0, .item_kind = .Check },
    };
    try backend().applyAppMenu(.{ .entries = &entries });

    // A real `WM_COMMAND`, exactly what Windows sends when the item is clicked.
    _ = SendMessageW(hwnd, WM_COMMAND, 1, 0);
    try testing.expectEqual(@as(usize, 1), Recorder.count);
    try testing.expectEqualStrings("save", Recorder.ids[0]);

    _ = SendMessageW(hwnd, WM_COMMAND, 2, 0);
    try testing.expectEqualStrings("grid", Recorder.ids[1]);

    // An id nobody claimed falls through to `DefSubclassProc` and is not reported.
    _ = SendMessageW(hwnd, WM_COMMAND, 4242, 0);
    try testing.expectEqual(@as(usize, 2), Recorder.count);

    // `WM_NCDESTROY` (from `DestroyWindow`) detaches the subclass on its own: after the window is
    // gone, unregistering must stay safe.
    _ = DestroyWindow(hwnd);
    unregisterWindow("main");
    try testing.expect(menuFor("main") == null);

    std.debug.print("OK menu-win32 checks=5\n", .{});
}

test "win32 per-window menus win over the app menu and are replayed on registration" {
    resetForTesting();
    defer resetForTesting();

    const hwnd = win32TestWindow() orelse return error.SkipZigTest;
    defer {
        _ = DestroyWindow(hwnd);
    }

    // Applied before the window exists: registering replays it.
    const per_window = [_]menu.Entry{
        .{ .kind = .item, .id = "only", .text = "Only", .depth = 0 },
    };
    try backend().applyWindowMenu("main", .{ .entries = &per_window });
    try registerWindow("main", hwnd);
    try testing.expectEqual(@as(c_int, 1), GetMenuItemCount(GetMenu(hwnd).?));

    // An app menu must not stomp on a window menu...
    const app_items = [_]menu.Entry{
        .{ .kind = .item, .id = "a", .text = "A", .depth = 0 },
        .{ .kind = .item, .id = "b", .text = "B", .depth = 0 },
    };
    try backend().applyAppMenu(.{ .entries = &app_items });
    try testing.expectEqual(@as(c_int, 1), GetMenuItemCount(GetMenu(hwnd).?));

    // ...but a second window without its own menu follows the app menu.
    const other = win32TestWindow() orelse return error.SkipZigTest;
    defer {
        _ = DestroyWindow(other);
    }
    try registerWindow("other", other);
    try testing.expectEqual(@as(c_int, 2), GetMenuItemCount(GetMenu(other).?));

    unregisterWindow("main");
    try testing.expect(GetMenu(hwnd) == null);
}
