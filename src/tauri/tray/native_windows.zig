//! Windows system-tray icons via `Shell_NotifyIconW`.
//!
//! One `NOTIFYICONDATAW` per tray id, all routed through a single **message-only** window
//! (`HWND_MESSAGE`) that we create ourselves: the shell posts the tray callback message there, and
//! that window procedure turns it into `TrayEvent`s and pops the attached menu up.
//!
//! The menu is built by the **menu** backend (`menu/native_windows.zig` → `buildDetached`), so a
//! tray menu click reaches the item's `Channel<string>` through the same activator as a menu-bar
//! click — the tray never re-implements that plumbing.
//!
//! ## Headless runners
//!
//! `Shell_NotifyIconW(NIM_ADD)` fails when no shell (`explorer.exe`) is running. That must not make
//! the backend unusable: the window, the state and the callback plumbing exist regardless, and
//! `shell` records whether the shell accepted the icon. Tests drive the real callback message
//! (`SendMessageW(window, callback_message, uID, WM_LBUTTONUP)`), so the activation path is covered
//! even on a runner without a taskbar.
//!
//! Everything is process-global, exactly like the Win32 shell API itself.

const std = @import("std");

const tray = @import("zts_tauri").tray;
const menu = @import("zts_tauri").menu;
const menu_windows = @import("../menu/native_windows.zig");
const win = @import("../native_win32.zig");
const cstr = @import("../native_cstr.zig");

const Error = tray.TrayError;

/// Process-lifetime allocations: a tray icon lives until the tray is removed (or the process ends).
const gpa = std.heap.c_allocator;

// --- Win32 surface (hand-declared: no `@cImport`) ---
const CALL: std.builtin.CallingConvention = .winapi;
const HWND = ?*anyopaque;
const HICON = ?*anyopaque;
const HMENU = ?*anyopaque;
const HINSTANCE = ?*anyopaque;
const UINT = u32;
const DWORD = u32;
const BOOL = c_int;
const WPARAM = usize;
const LPARAM = isize;
const LRESULT = isize;
const WM_NULL: UINT = 0x0000;
const WM_DESTROY: UINT = 0x0002;
const WM_NCDESTROY: UINT = 0x0082;
const WM_MOUSEMOVE: UINT = 0x0200;
const WM_LBUTTONUP: UINT = 0x0202;
const WM_LBUTTONDBLCLK: UINT = 0x0203;
const WM_RBUTTONUP: UINT = 0x0205;
/// Vista+ (`NOTIFYICON_VERSION_4`): the shell sends this instead of `WM_LBUTTONUP` for a select.
const NIN_SELECT: UINT = 0x0400;
/// Our tray callback message (`WM_APP + 1`).
const callback_message: UINT = 0x8000 + 1;
const NIM_ADD: DWORD = 0x00000000;
const NIM_MODIFY: DWORD = 0x00000001;
const NIM_DELETE: DWORD = 0x00000002;
const NIF_MESSAGE: UINT = 0x00000001;
const NIF_ICON: UINT = 0x00000002;
const NIF_TIP: UINT = 0x00000004;
const NIF_STATE: UINT = 0x00000008;
const NIS_HIDDEN: DWORD = 0x00000001;
const TPM_LEFTALIGN: UINT = 0x0000;
const TPM_BOTTOMALIGN: UINT = 0x0020;
const TPM_RIGHTBUTTON: UINT = 0x0002;
const TPM_RETURNCMD: UINT = 0x0100;
const IMAGE_ICON: UINT = 1;
const LR_LOADFROMFILE: UINT = 0x00000010;
const LR_DEFAULTSIZE: UINT = 0x00000040;
const IDI_APPLICATION: usize = 32512;
const HWND_MESSAGE: isize = -3;

/// `NOTIFYICONDATAW`, Vista+ layout. `cbSize` must be exactly this or `NIM_ADD` fails silently.
const NOTIFYICONDATAW = extern struct {
    cbSize: DWORD,
    hWnd: HWND,
    uID: UINT,
    uFlags: UINT,
    uCallbackMessage: UINT,
    hIcon: HICON,
    szTip: [128]u16,
    dwState: DWORD,
    dwStateMask: DWORD,
    szInfo: [256]u16,
    uVersion: DWORD,
    szInfoTitle: [64]u16,
    dwInfoFlags: DWORD,
    guidItem: [16]u8,
    hBalloonIcon: HICON,
};

comptime {
    if (@sizeOf(usize) == 8 and @sizeOf(NOTIFYICONDATAW) != 976) @compileError("NOTIFYICONDATAW must be 976 bytes on x86_64");
}

const WindowProc = *const fn (HWND, UINT, WPARAM, LPARAM) callconv(CALL) LRESULT;

const WNDCLASSW = extern struct {
    style: UINT,
    lpfnWndProc: WindowProc,
    cbClsExtra: c_int,
    cbWndExtra: c_int,
    hInstance: HINSTANCE,
    hIcon: ?*anyopaque,
    hCursor: ?*anyopaque,
    hbrBackground: ?*anyopaque,
    lpszMenuName: ?[*:0]const u16,
    lpszClassName: ?[*:0]const u16,
};

const POINT = extern struct { x: i32, y: i32 };
const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

extern "shell32" fn Shell_NotifyIconW(message: DWORD, data: *const NOTIFYICONDATAW) callconv(CALL) BOOL;
extern "user32" fn RegisterClassW(wc: *const WNDCLASSW) callconv(CALL) u16;
extern "user32" fn CreateWindowExW(ex_style: DWORD, class_name: ?[*:0]const u16, window_name: ?[*:0]const u16, style: DWORD, x: c_int, y: c_int, width: c_int, height: c_int, parent: HWND, hmenu: HMENU, instance: HINSTANCE, param: ?*anyopaque) callconv(CALL) HWND;
extern "user32" fn DefWindowProcW(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CALL) LRESULT;
extern "user32" fn SendMessageW(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CALL) LRESULT;
extern "user32" fn PostMessageW(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CALL) BOOL;
extern "user32" fn DestroyWindow(hwnd: HWND) callconv(CALL) BOOL;
extern "user32" fn GetCursorPos(point: *POINT) callconv(CALL) BOOL;
extern "user32" fn SetForegroundWindow(hwnd: HWND) callconv(CALL) BOOL;
extern "user32" fn TrackPopupMenu(hmenu: HMENU, flags: UINT, x: c_int, y: c_int, reserved: c_int, hwnd: HWND, rect: ?*const RECT) callconv(CALL) BOOL;
extern "user32" fn GetMenuItemCount(hmenu: HMENU) callconv(CALL) c_int;
extern "user32" fn LoadImageW(instance: HINSTANCE, name: ?[*:0]const u16, kind: UINT, cx: c_int, cy: c_int, flags: UINT) callconv(CALL) ?*anyopaque;
extern "user32" fn LoadIconW(instance: HINSTANCE, name: ?[*:0]const u16) callconv(CALL) ?*anyopaque;
extern "user32" fn CreateIconFromResourceEx(bits: [*]const u8, size: DWORD, is_icon: BOOL, version: DWORD, cx: c_int, cy: c_int, flags: UINT) callconv(CALL) ?*anyopaque;
extern "user32" fn DestroyIcon(icon: ?*anyopaque) callconv(CALL) BOOL;
extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(CALL) HINSTANCE;

// --- State ---

const Entry = struct {
    id: []const u8,
    uid: u32,
    icon: HICON = null,
    icon_owned: bool = false,
    icon_cleared: bool = false,
    attached: ?menu_windows.Detached = null,
    visible: bool = true,
    shell: bool = false,
    tooltip: ?[]const u8 = null,
    tooltip_from_title: bool = false,
    title: ?[]const u8 = null,
    menu_on_left_click: bool = false,
    gen: u64 = 0,
    syncing: bool = false,
    removed: bool = false,
    retired_icons: std.ArrayListUnmanaged(HICON) = .empty,

    fn deinit(self: *Entry) void {
        if (self.icon_owned) if (self.icon) |icon| {
            _ = DestroyIcon(icon);
        };
        for (self.retired_icons.items) |icon| _ = DestroyIcon(icon);
        self.retired_icons.deinit(gpa);
        if (self.attached) |*attached| attached.deinit();
        gpa.free(self.id);
        if (self.tooltip) |t| gpa.free(t);
        if (self.title) |t| gpa.free(t);
        gpa.destroy(self);
    }
};

var lock: cstr.SpinLock = .{};
var entries: std.ArrayListUnmanaged(*Entry) = .empty;
var emitter: tray.Emitter = .{};
var message_window: HWND = null;
var next_uid: u32 = 1;

fn findLocked(id: []const u8) ?*Entry {
    for (entries.items) |entry| if (std.mem.eql(u8, entry.id, id)) return entry;
    return null;
}

fn findByUidLocked(uid: u32) ?*Entry {
    for (entries.items) |entry| if (entry.uid == uid) return entry;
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

// --- Message-only window ---
fn showMenuWith(attached: menu_windows.Detached, hwnd: HWND) void {
    var point: POINT = .{ .x = 0, .y = 0 };
    if (GetCursorPos(&point) == 0) return;
    _ = SetForegroundWindow(hwnd);
    const chosen = TrackPopupMenu(attached.handle(), TPM_LEFTALIGN | TPM_BOTTOMALIGN | TPM_RIGHTBUTTON | TPM_RETURNCMD, point.x, point.y, 0, hwnd, null);
    _ = PostMessageW(hwnd, WM_NULL, 0, 0);
    if (chosen > 0) if (attached.idForCommand(@intCast(chosen))) |id| menu_windows.fire(id);
}

fn wndProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CALL) LRESULT {
    switch (msg) {
        callback_message => {
            const uid = std.math.cast(u32, wparam) orelse return 0;
            const mouse_msg: UINT = @intCast(lparam & 0xFFFF);
            const ev: struct { kind: []const u8, button: ?[]const u8, state: ?[]const u8 } = switch (mouse_msg) {
                NIN_SELECT, WM_LBUTTONUP => .{ .kind = "Click", .button = "Left", .state = "Up" },
                WM_LBUTTONDBLCLK => .{ .kind = "DoubleClick", .button = "Left", .state = null },
                WM_RBUTTONUP => .{ .kind = "Click", .button = "Right", .state = "Up" },
                WM_MOUSEMOVE => .{ .kind = "Move", .button = null, .state = null },
                else => return 0,
            };

            var id_buf: [128]u8 = undefined;
            var heap_id: ?[]u8 = null;
            defer if (heap_id) |h| gpa.free(h);

            lock.acquire();
            const entry = findByUidLocked(uid) orelse {
                lock.release();
                return 0;
            };
            const id_copy = copyId(entry.id, &id_buf, &heap_id) orelse {
                lock.release();
                return 0;
            };
            const em = emitter;
            lock.release();

            em.emit(em.ctx, .{ .type = ev.kind, .id = id_copy, .button = ev.button, .button_state = ev.state });

            const is_right = mouse_msg == WM_RBUTTONUP;
            const is_left = mouse_msg == NIN_SELECT or mouse_msg == WM_LBUTTONUP;
            if (is_right or is_left) {
                lock.acquire();
                var retained: ?menu_windows.Detached = null;
                if (findByUidLocked(uid)) |live| {
                    const want_menu = is_right or (is_left and live.menu_on_left_click);
                    if (want_menu) {
                        if (live.attached) |attached| retained = attached.retain();
                    }
                }
                lock.release();
                if (retained) |*r| {
                    defer r.deinit();
                    showMenuWith(r.*, hwnd);
                }
            }
            return 0;
        },
        WM_DESTROY, WM_NCDESTROY => {
            lock.acquire();
            if (hwnd == message_window) message_window = null;
            lock.release();
            return DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        else => return DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn ensureMessageWindow() Error!HWND {
    lock.acquire();
    if (message_window) |hwnd| {
        lock.release();
        return hwnd;
    }
    lock.release();

    const class_name = win.utf8ToUtf16ZAlloc(gpa, "ZtsTrayMessageWindow") catch return error.OutOfMemory;
    defer gpa.free(class_name);

    var wc: WNDCLASSW = .{ .style = 0, .lpfnWndProc = wndProc, .cbClsExtra = 0, .cbWndExtra = 0, .hInstance = GetModuleHandleW(null), .hIcon = null, .hCursor = null, .hbrBackground = null, .lpszMenuName = null, .lpszClassName = class_name.ptr };
    _ = RegisterClassW(&wc);

    const parent: HWND = @ptrFromInt(@as(usize, @bitCast(HWND_MESSAGE)));
    const hwnd = CreateWindowExW(0, class_name.ptr, null, 0, 0, 0, 0, 0, parent, null, wc.hInstance, null) orelse
        return error.Failed;

    lock.acquire();
    if (message_window) |existing| {
        lock.release();
        _ = DestroyWindow(hwnd);
        return existing;
    }
    message_window = hwnd;
    lock.release();
    return hwnd;
}

// ============================================================================
// NOTIFYICONDATAW plumbing
// ============================================================================

fn fill(entry: *const Entry, hwnd: HWND) NOTIFYICONDATAW {
    var data = std.mem.zeroes(NOTIFYICONDATAW);
    data.cbSize = @sizeOf(NOTIFYICONDATAW);
    data.hWnd = hwnd;
    data.uID = entry.uid;
    data.uCallbackMessage = callback_message;
    // Always include NIF_STATE and NIF_TIP so setVisible(true) clears NIS_HIDDEN
    // and tooltip == null sends szTip[0] == 0 to clear Explorer's tooltip.
    data.uFlags = NIF_MESSAGE | NIF_STATE | NIF_TIP;
    data.dwState = if (entry.visible) 0 else NIS_HIDDEN;
    data.dwStateMask = NIS_HIDDEN;
    if (entry.icon != null or entry.icon_cleared) {
        data.uFlags |= NIF_ICON;
        data.hIcon = entry.icon;
    }
    if (entry.tooltip) |tooltip| copyTip(&data.szTip, tooltip);
    return data;
}

fn copyTip(dest: []u16, text: []const u8) void {
    _ = win.copyUtf8ToUtf16ZFixed(dest, text);
}

fn drainIcons(list: *std.ArrayListUnmanaged(HICON)) void {
    for (list.items) |ic| _ = DestroyIcon(ic);
    list.deinit(gpa);
}

fn flushSync(entry: *Entry) void {
    while (true) {
        lock.acquire();
        var drained = entry.retired_icons;
        entry.retired_icons = .empty;
        const hwnd = message_window;
        if (entry.removed or hwnd == null) {
            const was_removed = entry.removed;
            const del = if (was_removed and entry.shell and hwnd != null) fill(entry, hwnd) else null;
            entry.syncing = false;
            lock.release();
            drainIcons(&drained);
            if (del) |d| _ = Shell_NotifyIconW(NIM_DELETE, &d);
            if (was_removed) entry.deinit();
            return;
        }
        const target_gen = entry.gen;
        const msg: DWORD = if (entry.shell) NIM_MODIFY else NIM_ADD;
        const data = fill(entry, hwnd);
        lock.release();
        drainIcons(&drained);

        const ok = Shell_NotifyIconW(msg, &data) != 0;

        lock.acquire();
        if (ok) entry.shell = true;
        if (!entry.removed and entry.gen == target_gen) {
            drained = entry.retired_icons;
            entry.retired_icons = .empty;
            entry.syncing = false;
            lock.release();
            drainIcons(&drained);
            return;
        }
        lock.release();
    }
}

fn stockIcon() HICON {
    return LoadIconW(null, @ptrFromInt(IDI_APPLICATION));
}

const ResolvedIcon = struct { icon: HICON, owned: bool };

fn resolveIcon(icon: ?menu.Icon) ResolvedIcon {
    var next_icon: HICON = null;
    var owned = false;
    if (icon) |spec| {
        switch (spec) {
            .native => next_icon = stockIcon(),
            .image => |image| switch (image) {
                .path => |path| {
                    if (path.len > 0) {
                        if (win.utf8ToUtf16ZAlloc(gpa, path)) |wide| {
                            defer gpa.free(wide);
                            next_icon = LoadImageW(null, wide.ptr, IMAGE_ICON, 0, 0, LR_LOADFROMFILE | LR_DEFAULTSIZE);
                            owned = next_icon != null;
                        } else |_| {}
                    }
                },
                .bytes => |bytes| {
                    if (bytes.len > 0) {
                        next_icon = CreateIconFromResourceEx(bytes.ptr, @intCast(bytes.len), 1, 0x00030000, 0, 0, LR_DEFAULTSIZE);
                        owned = next_icon != null;
                    }
                },
                .resource => {},
            },
        }
    }
    return .{ .icon = next_icon orelse stockIcon(), .owned = owned };
}

fn mapMenuError(err: menu.MenuError) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => error.Unavailable,
        error.NotFound, error.BadResourceId => error.BadResourceId,
        else => error.Failed,
    };
}

const Prepared = struct {
    tooltip: ?[]u8 = null,
    title: ?[]u8 = null,
    title_tip: ?[]u8 = null,
    clear_tooltip: bool = false,
    clear_title: bool = false,
    attached: ?menu_windows.Detached = null,
    clear_menu: bool = false,
    clear_icon: bool = false,
    resolved_icon: ?ResolvedIcon = null,

    fn deinitUnused(self: *Prepared) void {
        if (self.tooltip) |t| gpa.free(t);
        if (self.title) |t| gpa.free(t);
        if (self.title_tip) |t| gpa.free(t);
        if (self.attached) |*a| a.deinit();
        if (self.resolved_icon) |ri| if (ri.owned) if (ri.icon) |ic| {
            _ = DestroyIcon(ic);
        };
        self.* = .{};
    }
};

fn prepareOptions(options: tray.TrayIconOptions, snapshot: ?menu.Snapshot, is_create: bool) Error!Prepared {
    var p: Prepared = .{};
    errdefer p.deinitUnused();

    if (is_create or options.update_mask.tooltip) {
        if (options.tooltip) |tip| {
            p.tooltip = gpa.dupe(u8, tip) catch return error.OutOfMemory;
        } else if (!is_create) p.clear_tooltip = true;
    }
    if (is_create or options.update_mask.title) {
        if (options.title) |t| {
            p.title = gpa.dupe(u8, t) catch return error.OutOfMemory;
            if (options.tooltip == null) p.title_tip = gpa.dupe(u8, t) catch return error.OutOfMemory;
        } else if (!is_create) p.clear_title = true;
    }
    if (snapshot) |menu_snapshot| {
        if (is_create or options.update_mask.menu) {
            p.attached = menu_windows.buildDetached(menu_snapshot) catch |err| return mapMenuError(err);
        }
    } else if (!is_create and options.update_mask.menu and options.clear_menu) p.clear_menu = true;
    if (options.update_mask.icon and options.icon == null and options.clear_icon) {
        p.resolved_icon = .{ .icon = null, .owned = false };
        p.clear_icon = true;
    } else if (is_create or (options.update_mask.icon and options.icon != null)) {
        p.resolved_icon = resolveIcon(options.icon);
    }
    return p;
}

fn stashTooltip(old: *Prepared, prev: ?[]const u8) void {
    const t = prev orelse return;
    if (old.tooltip) |already| gpa.free(already);
    old.tooltip = @constCast(t);
}

fn commitPreparedLocked(entry: *Entry, options: tray.TrayIconOptions, p: *Prepared, is_create: bool) Prepared {
    var old: Prepared = .{};
    if (p.tooltip) |tip| {
        stashTooltip(&old, entry.tooltip);
        entry.tooltip = tip;
        entry.tooltip_from_title = false;
        p.tooltip = null;
    } else if (p.clear_tooltip) {
        stashTooltip(&old, entry.tooltip);
        entry.tooltip = null;
        entry.tooltip_from_title = false;
    }
    if (p.title) |t| {
        old.title = if (entry.title) |prev| @constCast(prev) else null;
        entry.title = t;
        p.title = null;
    } else if (p.clear_title) {
        old.title = if (entry.title) |prev| @constCast(prev) else null;
        entry.title = null;
        if (entry.tooltip_from_title) {
            stashTooltip(&old, entry.tooltip);
            entry.tooltip = null;
            entry.tooltip_from_title = false;
        }
    }
    if (p.title_tip) |tip| {
        if (is_create or entry.tooltip == null or entry.tooltip_from_title) {
            stashTooltip(&old, entry.tooltip);
            entry.tooltip = tip;
            entry.tooltip_from_title = true;
            p.title_tip = null;
        }
    }
    if (is_create or options.update_mask.menu_on_left_click) {
        entry.menu_on_left_click = options.show_menu_on_left_click orelse options.menu_on_left_click orelse false;
    }
    if (p.attached) |next| {
        old.attached = entry.attached;
        entry.attached = next;
        p.attached = null;
    } else if (p.clear_menu) {
        old.attached = entry.attached;
        entry.attached = null;
    }
    if (p.resolved_icon) |ri| {
        old.resolved_icon = .{ .icon = entry.icon, .owned = entry.icon_owned };
        entry.icon = ri.icon;
        entry.icon_owned = ri.owned;
        entry.icon_cleared = p.clear_icon;
        p.resolved_icon = null;
    }
    return old;
}

fn create(_: ?*anyopaque, id: []const u8, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    lock.acquire();
    const exists = findLocked(id) != null;
    lock.release();
    if (exists) return update(null, id, options, snapshot);

    _ = try ensureMessageWindow();
    var duplicate = false;
    var sync_entry: ?*Entry = null;
    {
        var p = try prepareOptions(options, snapshot, true);
        errdefer p.deinitUnused();

        var entry_owns_id = false;
        const owned = gpa.dupe(u8, id) catch return error.OutOfMemory;
        errdefer if (!entry_owns_id) gpa.free(owned);
        const entry = gpa.create(Entry) catch return error.OutOfMemory;

        lock.acquire();
        if (findLocked(id) != null) {
            lock.release();
            gpa.destroy(entry);
            gpa.free(owned);
            p.deinitUnused();
            duplicate = true;
        } else {
            const uid = next_uid;
            next_uid += 1;
            entry.* = .{ .id = owned, .uid = uid };
            entry_owns_id = true;
            var old = commitPreparedLocked(entry, options, &p, true);
            entries.append(gpa, entry) catch {
                lock.release();
                entry.deinit();
                old.deinitUnused();
                return error.OutOfMemory;
            };
            entry.gen +%= 1;
            if (!entry.syncing and message_window != null) {
                entry.syncing = true;
                sync_entry = entry;
            }
            lock.release();
            old.deinitUnused();
            p.deinitUnused();
        }
    }
    if (duplicate) return update(null, id, options, snapshot);
    if (sync_entry) |entry| flushSync(entry);
}

fn update(_: ?*anyopaque, id: []const u8, options: tray.TrayIconOptions, snapshot: ?menu.Snapshot) Error!void {
    lock.acquire();
    const exists = findLocked(id) != null;
    lock.release();
    if (!exists) return error.NotFound;

    var p = try prepareOptions(options, snapshot, false);
    defer p.deinitUnused();

    lock.acquire();
    const entry = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    const retire_icon = p.resolved_icon != null and entry.syncing and entry.icon_owned and entry.icon != null;
    if (retire_icon) {
        entry.retired_icons.ensureUnusedCapacity(gpa, 1) catch {
            lock.release();
            return error.OutOfMemory;
        };
    }
    var old = commitPreparedLocked(entry, options, &p, false);
    if (retire_icon) {
        if (old.resolved_icon) |ri| {
            if (ri.icon) |ic| entry.retired_icons.appendAssumeCapacity(ic);
            old.resolved_icon = null;
        }
    }
    entry.gen +%= 1;
    const start_sync = !entry.syncing and message_window != null;
    if (start_sync) entry.syncing = true;
    lock.release();

    old.deinitUnused();
    if (start_sync) flushSync(entry);
}

fn remove(_: ?*anyopaque, id: []const u8) Error!void {
    var removed: ?*Entry = null;
    var delete_data: ?NOTIFYICONDATAW = null;

    lock.acquire();
    for (entries.items, 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        _ = entries.orderedRemove(i);
        entry.removed = true;
        if (!entry.syncing) {
            removed = entry;
            if (entry.shell and message_window != null) delete_data = fill(entry, message_window);
        }
        break;
    }
    lock.release();

    if (delete_data) |data| _ = Shell_NotifyIconW(NIM_DELETE, &data);
    if (removed) |entry| entry.deinit();
}

fn setVisible(_: ?*anyopaque, id: []const u8, visible: bool) Error!void {
    lock.acquire();
    const entry = findLocked(id) orelse {
        lock.release();
        return error.NotFound;
    };
    entry.visible = visible;
    entry.gen +%= 1;
    const start_sync = !entry.syncing and message_window != null;
    if (start_sync) entry.syncing = true;
    lock.release();

    if (start_sync) flushSync(entry);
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

// --- Introspection (tests, hosts) ---
/// The message-only window every tray reports through (created by the first `create`).
pub fn window() ?HWND {
    lock.acquire();
    defer lock.release();
    return message_window;
}
pub fn windowFor(id: []const u8) ?HWND {
    lock.acquire();
    defer lock.release();
    return if (findLocked(id) != null) message_window else null;
}
pub fn uidFor(id: []const u8) ?u32 {
    lock.acquire();
    defer lock.release();
    return (findLocked(id) orelse return null).uid;
}
pub fn isVisible(id: []const u8) ?bool {
    lock.acquire();
    defer lock.release();
    return (findLocked(id) orelse return null).visible;
}
pub fn shellAccepted(id: []const u8) ?bool {
    lock.acquire();
    defer lock.release();
    return (findLocked(id) orelse return null).shell;
}
pub fn tooltipFor(id: []const u8) ?[]const u8 {
    lock.acquire();
    defer lock.release();
    return (findLocked(id) orelse return null).tooltip;
}
/// Current stored title for `id`, if any (tests / introspection).
pub fn titleFor(id: []const u8) ?[]const u8 {
    lock.acquire();
    defer lock.release();
    return (findLocked(id) orelse return null).title;
}
pub fn menuItemCount(id: []const u8) ?c_int {
    lock.acquire();
    var retained: ?menu_windows.Detached = null;
    if (findLocked(id)) |entry| if (entry.attached) |attached| {
        retained = attached.retain();
    };
    lock.release();
    if (retained) |*r| {
        defer r.deinit();
        return GetMenuItemCount(r.handle());
    }
    return null;
}

pub fn resetForTesting() void {
    lock.acquire();
    var old_entries = entries;
    entries = .empty;
    const old_hwnd = message_window;
    message_window = null;
    emitter = .{};
    next_uid = 1;
    var free_len: usize = 0;
    for (old_entries.items) |entry| {
        entry.removed = true;
        if (!entry.syncing) {
            old_entries.items[free_len] = entry;
            free_len += 1;
        }
    }
    lock.release();

    for (old_entries.items[0..free_len]) |entry| {
        if (entry.shell and old_hwnd != null) {
            const data = fill(entry, old_hwnd);
            _ = Shell_NotifyIconW(NIM_DELETE, &data);
        }
        entry.deinit();
    }
    old_entries.deinit(gpa);
    if (old_hwnd) |hwnd| _ = DestroyWindow(hwnd);
}

// ============================================================================
// Tests — real `NOTIFYICONDATAW`s (Windows CI runs them)
// ============================================================================

const testing = std.testing;

test "win32 tray registers one icon per id and tracks visibility" {
    resetForTesting();
    defer resetForTesting();

    const native = backend();
    try native.create("main", .{ .id = "main", .tooltip = "Z-Ts", .title = "Z-Ts tray" }, null);
    try native.create("second", .{ .id = "second" }, null);

    try testing.expect(windowFor("main") != null);
    try testing.expect(uidFor("main").? != uidFor("second").?);
    try testing.expectEqual(@as(?bool, true), isVisible("main"));
    try testing.expectEqualStrings("Z-Ts", tooltipFor("main").?);

    try native.setVisible("main", false);
    try testing.expectEqual(@as(?bool, false), isVisible("main"));
    try testing.expectEqual(@as(?bool, true), isVisible("second"));

    try native.remove("main");
    try testing.expect(uidFor("main") == null);
    try testing.expect(uidFor("second") != null);
    try testing.expectError(error.NotFound, native.setVisible("nope", true));

    try native.create("main", .{ .id = "main" }, null);
    try testing.expect(uidFor("main").? != uidFor("second").?);
}

test "win32 tray callback message reaches the emitter, with the menu attached" {
    const Recorder = struct {
        var count: usize = 0;
        var id_buf: [64]u8 = undefined;
        var last_id: []const u8 = "";
        var last_type: []const u8 = "";
        var last_button: []const u8 = "";

        fn reset() void {
            count = 0;
            last_id = "";
            last_type = "";
            last_button = "";
        }

        fn record(_: ?*anyopaque, event: tray.TrayEvent) void {
            count += 1;
            const n = @min(event.id.len, id_buf.len);
            @memcpy(id_buf[0..n], event.id[0..n]);
            last_id = id_buf[0..n];
            last_type = event.type;
            last_button = event.button orelse "";
        }
    };

    resetForTesting();
    defer resetForTesting();
    Recorder.reset();

    const native = backend();
    native.setEmitter(.{ .emit = Recorder.record });

    const items = [_]menu.Entry{
        .{ .kind = .item, .id = "toggle", .text = "Toggle" },
        .{ .kind = .item, .id = "quit", .text = "Quit" },
    };
    try native.create("main", .{ .id = "main", .title = "Z-Ts" }, .{ .entries = &items });
    try native.create("bare", .{ .id = "bare" }, null);

    try testing.expectEqual(@as(?c_int, 2), menuItemCount("main"));
    try testing.expect(menuItemCount("bare") == null);

    const hwnd = windowFor("main").?;
    const uid = uidFor("main").?;
    try testing.expect(hwnd == windowFor("bare").?);

    _ = SendMessageW(hwnd, callback_message, uid, WM_LBUTTONUP);
    try testing.expectEqual(@as(usize, 1), Recorder.count);
    try testing.expectEqualStrings("main", Recorder.last_id);
    try testing.expectEqualStrings("Click", Recorder.last_type);
    try testing.expectEqualStrings("Left", Recorder.last_button);

    _ = SendMessageW(hwnd, callback_message, uid, NIN_SELECT);
    try testing.expectEqual(@as(usize, 2), Recorder.count);

    _ = SendMessageW(hwnd, callback_message, uid, WM_LBUTTONDBLCLK);
    try testing.expectEqualStrings("DoubleClick", Recorder.last_type);
    try testing.expectEqualStrings("main", Recorder.last_id);

    _ = SendMessageW(hwnd, callback_message, uidFor("bare").?, WM_RBUTTONUP);
    try testing.expectEqual(@as(usize, 4), Recorder.count);
    try testing.expectEqualStrings("bare", Recorder.last_id);
    try testing.expectEqualStrings("Right", Recorder.last_button);

    _ = SendMessageW(hwnd, callback_message, 9999, WM_LBUTTONUP);
    try testing.expectEqual(@as(usize, 4), Recorder.count);

    std.debug.print("OK tray-win32 checks=9 shell={d} menu={d}\n", .{
        @intFromBool(shellAccepted("main") orelse false),
        menuItemCount("main") orelse 0,
    });
}

test "win32 tray icons: stock, raw bytes and the fail-closed fallback" {
    resetForTesting();
    defer resetForTesting();

    const native = backend();
    try native.create("main", .{ .id = "main" }, null);
    try testing.expect(menuItemCount("main") == null);

    try native.update("main", .{ .id = "main", .icon = .{ .native = .About } }, null);
    try native.update("main", .{ .id = "main", .icon = .{ .image = .{ .bytes = "not an icon" } } }, null);
    try native.update("main", .{ .id = "main", .icon = .{ .image = .{ .path = "/nonexistent/zts.png" } } }, null);
    try native.update("main", .{ .id = "main", .icon = .{ .image = .{ .resource = 7 } } }, null);
    try testing.expect(uidFor("main") != null);
}

test "win32 tray fill clears NIS_HIDDEN on setVisible(true)" {
    resetForTesting();
    defer resetForTesting();

    const native = backend();
    try native.create("main", .{ .id = "main" }, null);
    const hwnd = windowFor("main").?;

    try native.setVisible("main", false);
    lock.acquire();
    const hidden_data = fill(findLocked("main").?, hwnd);
    lock.release();
    try testing.expect(hidden_data.uFlags & NIF_STATE != 0);
    try testing.expectEqual(NIS_HIDDEN, hidden_data.dwState);
    try testing.expectEqual(NIS_HIDDEN, hidden_data.dwStateMask);

    try native.setVisible("main", true);
    lock.acquire();
    const visible_data = fill(findLocked("main").?, hwnd);
    lock.release();
    try testing.expect(visible_data.uFlags & NIF_STATE != 0);
    try testing.expectEqual(@as(DWORD, 0), visible_data.dwState);
    try testing.expectEqual(NIS_HIDDEN, visible_data.dwStateMask);
}

test "win32 tray preserves HICON across tooltip-only updates and clears icon/menu on explicit flags" {
    resetForTesting();
    defer resetForTesting();

    const native = backend();
    const items = [_]menu.Entry{.{ .kind = .item, .id = "a", .text = "A" }};
    try native.create("main", .{ .id = "main", .tooltip = "old" }, .{ .entries = &items });

    const sentinel_icon: HICON = @ptrFromInt(0x1234);
    lock.acquire();
    const entry = findLocked("main").?;
    entry.icon = sentinel_icon;
    entry.icon_owned = false;
    lock.release();

    try native.update("main", .{
        .tooltip = "new",
        .update_mask = .{ .icon = false, .tooltip = true, .title = false, .menu_on_left_click = false, .menu = false },
    }, null);
    lock.acquire();
    try testing.expectEqual(sentinel_icon, findLocked("main").?.icon);
    lock.release();
    try testing.expectEqualStrings("new", tooltipFor("main").?);

    try native.update("main", .{ .icon = null, .clear_icon = false }, null);
    lock.acquire();
    try testing.expectEqual(sentinel_icon, findLocked("main").?.icon);
    lock.release();

    try native.update("main", .{
        .icon = null,
        .clear_icon = true,
        .clear_menu = true,
        .update_mask = .{ .icon = true, .tooltip = false, .title = false, .menu_on_left_click = false, .menu = true },
    }, null);
    const hwnd = windowFor("main").?;
    lock.acquire();
    const cleared = findLocked("main").?;
    try testing.expect(cleared.icon == null);
    try testing.expect(cleared.icon_cleared);
    const cleared_data = fill(cleared, hwnd);
    lock.release();
    try testing.expect(cleared_data.uFlags & NIF_ICON != 0);
    try testing.expect(cleared_data.hIcon == null);
    try testing.expect(menuItemCount("main") == null);

    // `create` with `icon == null` (and `clear_icon == false`) still gets `stockIcon()`.
    try native.create("default", .{ .id = "default" }, null);
    lock.acquire();
    try testing.expectEqual(stockIcon(), findLocked("default").?.icon);
    lock.release();
}

test "win32 tray allows re-entrant remove inside emitter callback without UAF" {
    resetForTesting();
    defer resetForTesting();

    const Remover = struct {
        var fired: usize = 0;
        fn onEvent(_: ?*anyopaque, event: tray.TrayEvent) void {
            fired += 1;
            backend().remove(event.id) catch {};
        }
    };
    Remover.fired = 0;
    const native = backend();
    native.setEmitter(.{ .emit = Remover.onEvent });

    const items = [_]menu.Entry{.{ .kind = .item, .id = "quit", .text = "Quit" }};
    try native.create("reent", .{ .id = "reent" }, .{ .entries = &items });
    const hwnd = windowFor("reent").?;
    const uid = uidFor("reent").?;

    // Must emit, remove the entry, and skip TrackPopupMenu cleanly without UAF.
    _ = SendMessageW(hwnd, callback_message, uid, WM_RBUTTONUP);
    try testing.expectEqual(@as(usize, 1), Remover.fired);
    try testing.expect(uidFor("reent") == null);
}

test "win32 tray clears tooltip with NIF_TIP and clears fallback title_tip without touching explicit tooltip" {
    resetForTesting();
    defer resetForTesting();

    const native = backend();
    try native.create("fallback", .{ .id = "fallback", .title = "Title Tip" }, null);
    try testing.expectEqualStrings("Title Tip", titleFor("fallback").?);
    try testing.expectEqualStrings("Title Tip", tooltipFor("fallback").?);

    // Clearing title also clears the title-derived fallback tooltip.
    try native.update("fallback", .{
        .title = null,
        .update_mask = .{ .icon = false, .tooltip = false, .title = true, .menu_on_left_click = false, .menu = false },
    }, null);
    try testing.expect(titleFor("fallback") == null);
    try testing.expect(tooltipFor("fallback") == null);

    const hwnd = windowFor("fallback").?;
    lock.acquire();
    const cleared_data = fill(findLocked("fallback").?, hwnd);
    lock.release();
    try testing.expect(cleared_data.uFlags & NIF_TIP != 0);
    try testing.expectEqual(@as(u16, 0), cleared_data.szTip[0]);

    // Explicit tooltip survives set_title(null), then clears on set_tooltip(null).
    try native.create("explicit", .{ .id = "explicit", .tooltip = "Tip", .title = "Title" }, null);
    try native.update("explicit", .{
        .title = null,
        .update_mask = .{ .icon = false, .tooltip = false, .title = true, .menu_on_left_click = false, .menu = false },
    }, null);
    try testing.expect(titleFor("explicit") == null);
    try testing.expectEqualStrings("Tip", tooltipFor("explicit").?);

    try native.update("explicit", .{
        .tooltip = null,
        .update_mask = .{ .icon = false, .tooltip = true, .title = false, .menu_on_left_click = false, .menu = false },
    }, null);
    try testing.expect(tooltipFor("explicit") == null);

    lock.acquire();
    const tip_cleared_data = fill(findLocked("explicit").?, hwnd);
    lock.release();
    try testing.expect(tip_cleared_data.uFlags & NIF_TIP != 0);
    try testing.expectEqual(@as(u16, 0), tip_cleared_data.szTip[0]);
}

test "win32 tray single-flight syncing coalesces generation and defers removal until flushSync" {
    resetForTesting();
    defer resetForTesting();

    const native = backend();
    try native.create("main", .{ .id = "main", .tooltip = "v1" }, null);

    lock.acquire();
    const entry = findLocked("main").?;
    const gen_before = entry.gen;
    entry.syncing = true;
    lock.release();

    try native.update("main", .{
        .tooltip = "v2",
        .update_mask = .{ .icon = false, .tooltip = true, .title = false, .menu_on_left_click = false, .menu = false },
    }, null);
    try native.setVisible("main", false);
    lock.acquire();
    try testing.expectEqual(gen_before + 2, entry.gen);
    try testing.expect(entry.syncing);
    try testing.expectEqualStrings("v2", entry.tooltip.?);
    try testing.expect(!entry.visible);
    lock.release();

    // Remove while syncing marks removed and defers entry.deinit() to flushSync.
    try native.remove("main");
    try testing.expect(uidFor("main") == null);
    lock.acquire();
    try testing.expect(entry.removed);
    try testing.expect(entry.syncing);
    lock.release();

    flushSync(entry);
}
