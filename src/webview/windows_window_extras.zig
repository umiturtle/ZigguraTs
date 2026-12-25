//! Win32 window appearance, taskbar, cursor, and icon updates.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const foundation = @import("zts_foundation");

const WindowsWebView2Backend = @import("windows.zig").WindowsWebView2Backend;
const types = @import("types.zig");
const win32 = @import("win32.zig");
const appearance = @import("win32_appearance.zig");
const com = @import("webview2_com.zig");

const window = @import("windows_window.zig");
const WinWindow = window.WinWindow;

/// `tao::window::CursorIcon -> IDC_*` — the same table `tao/src/platform_impl/windows/util.rs`
/// uses, so the three backends expose identical cursor semantics for the shared enum.
fn cursorId(icon: foundation.CursorIcon) usize {
    return switch (icon) {
        .default, .arrow => appearance.IDC_ARROW,
        .crosshair => appearance.IDC_CROSS,
        .hand => appearance.IDC_HAND,
        .text => appearance.IDC_IBEAM,
        .move => appearance.IDC_SIZEALL,
        .wait => appearance.IDC_WAIT,
        .help => appearance.IDC_HELP,
        .progress => appearance.IDC_APPSTARTING,
        .not_allowed => appearance.IDC_NO,
        .resize_ew => appearance.IDC_SIZEWE,
        .resize_ns => appearance.IDC_SIZENS,
        // tao maps both grab variants to `IDC_SIZEALL`; Win32 has no open/closed-hand pair.
        .grab, .grabbing => appearance.IDC_SIZEALL,
    };
}

/// `tao.window.ProgressStatus -> TBPFLAG`.
fn progressFlag(status: foundation.ProgressStatus) i32 {
    return switch (status) {
        .none => appearance.TBPF_NOPROGRESS,
        .normal => appearance.TBPF_NORMAL,
        .indeterminate => appearance.TBPF_INDETERMINATE,
        .paused => appearance.TBPF_PAUSED,
        .@"error" => appearance.TBPF_ERROR,
    };
}

/// DWM system backdrop type for an effect; `null` means "use the legacy accent policy" (blur).
fn backdropType(effect: foundation.Effect) ?i32 {
    return switch (effect) {
        .blur => null,
        .none => appearance.DWMSBT_NONE,
        .mica => appearance.DWMSBT_MAINWINDOW,
        .acrylic => appearance.DWMSBT_TRANSIENTWINDOW,
        .tabbed => appearance.DWMSBT_TABBEDWINDOW,
    };
}

/// `.system` follows the per-user `AppsUseLightTheme` preference; the other two are explicit.
/// Resolves the requested theme, including the Windows system preference.
pub fn themeIsDark(theme: foundation.Theme) bool {
    return switch (theme) {
        .dark => true,
        .light => false,
        .system => systemPrefersDark(),
    };
}

fn systemPrefersDark() bool {
    if (comptime builtin.os.tag != .windows) {
        // Deterministic on non-Windows hosts so the pure `themeIsDark` test is host-independent.
        return false;
    } else {
        return systemPrefersDarkWindows();
    }
}

/// Reads `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\AppsUseLightTheme`.
/// Anything unexpected (missing value, wrong type) falls back to "light", matching a fresh profile.
fn systemPrefersDarkWindows() bool {
    const sub_key = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
    const value_name = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");

    var key: ?win32.HKEY = null;
    if (win32.RegOpenKeyExW(win32.HKEY_CURRENT_USER, sub_key, 0, win32.KEY_QUERY_VALUE, &key) != win32.ERROR_SUCCESS) return false;
    defer _ = win32.RegCloseKey(key.?);

    var value: u32 = 1;
    var size: u32 = @sizeOf(u32);
    var kind: u32 = 0;
    if (win32.RegQueryValueExW(key.?, value_name, null, &kind, @ptrCast(&value), &size) != win32.ERROR_SUCCESS) return false;
    if (kind != win32.REG_DWORD) return false;
    return value == 0;
}

/// Taskbar overlay label: `1..=99` stays decimal, `100+` collapses to `99+` (the overlay is
/// 16×16 px; three glyphs is the legibility limit). `0` is handled by the caller as "clear".
fn badgeLabel(count: u32, buf: *[4]u8) []const u8 {
    if (count >= 100) {
        buf[0] = '9';
        buf[1] = '9';
        buf[2] = '+';
        return buf[0..3];
    }
    return std.fmt.bufPrint(buf, "{d}", .{count}) catch buf[0..0];
}

/// Lazily creates and caches `ITaskbarList3` on the backend; remembers failure so missing
/// shell interfaces are not retried on every progress or badge update.
fn taskbarList(self: *WindowsWebView2Backend) ?*appearance.ITaskbarList3 {
    if (self.taskbar_list) |list| return list;
    if (self.taskbar_list_failed) return null;
    var raw: ?*anyopaque = null;
    if (com.failed(appearance.CoCreateInstance(
        &appearance.CLSID_TaskbarList,
        null,
        appearance.CLSCTX_SERVER,
        &appearance.IID_ITaskbarList3,
        &raw,
    ))) {
        self.taskbar_list_failed = true;
        return null;
    }
    const list: *appearance.ITaskbarList3 = @ptrCast(@alignCast(raw orelse {
        self.taskbar_list_failed = true;
        return null;
    }));
    if (com.failed(list.vtable.HrInit(list))) {
        _ = list.vtable.Release(list);
        self.taskbar_list_failed = true;
        return null;
    }
    self.taskbar_list = list;
    return list;
}

/// Releases the cached `ITaskbarList3` instance during backend teardown.
pub fn releaseTaskbarList(self: *WindowsWebView2Backend) void {
    if (self.taskbar_list) |list| {
        _ = list.vtable.Release(list);
        self.taskbar_list = null;
    }
    self.taskbar_list_failed = false;
}

/// `SetWindowCompositionAttribute` is exported by `user32.dll` but not declared by the SDK's
/// import library for every toolchain, so it is resolved by name. `null` = unsupported build.
fn setWindowCompositionAttribute() ?appearance.SetWindowCompositionAttributeFn {
    const module = win32.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("user32.dll")) orelse return null;
    const raw = win32.GetProcAddress(module, "SetWindowCompositionAttribute") orelse return null;
    return @ptrFromInt(@intFromPtr(raw));
}

/// Renders `count` (1..=99, clamped to `99+`) into a small RGBA icon for the taskbar overlay.
///
/// A plain GDI `DrawTextW` over a 32-bpp DIB is enough: the circle is painted directly in the
/// pixel buffer, the text is drawn on top, and the alpha byte (which GDI ignores) is derived from
/// the colour content afterwards so the corners stay fully transparent.
fn createBadgeIcon(count: u32) ?win32.HICON {
    const raw_size = win32.GetSystemMetrics(appearance.SM_CXSMICON);
    const size: i32 = if (raw_size < 16 or raw_size > 64) 16 else raw_size;

    var info = appearance.BITMAPINFO{
        .bmiHeader = .{
            .biSize = @sizeOf(appearance.BITMAPINFOHEADER),
            .biWidth = size,
            .biHeight = -size, // top-down: row 0 is the top row
            .biPlanes = 1,
            .biBitCount = 32,
            .biCompression = appearance.BI_RGB,
        },
    };
    var raw_bits: ?*anyopaque = null;
    const color = appearance.CreateDIBSection(null, &info, appearance.DIB_RGB_COLORS, &raw_bits, null, 0) orelse return null;
    defer _ = appearance.DeleteObject(color);

    const bits: [*]u8 = @ptrCast(raw_bits orelse return null);
    const pixel_count: usize = @intCast(size * size);
    const pixels = bits[0 .. pixel_count * 4];

    const radius = @divTrunc(size, 2) - 1;
    const center = @divTrunc(size, 2);
    var y: i32 = 0;
    while (y < size) : (y += 1) {
        var x: i32 = 0;
        while (x < size) : (x += 1) {
            const dx = x - center;
            const dy = y - center;
            const idx: usize = @intCast((y * size + x) * 4);
            if (dx * dx + dy * dy <= radius * radius) {
                // Opaque red badge: BGRA, B=0x1E G=0x26 R=0xD9.
                pixels[idx] = 0x1E;
                pixels[idx + 1] = 0x26;
                pixels[idx + 2] = 0xD9;
                pixels[idx + 3] = 0xFF;
            } else {
                pixels[idx] = 0;
                pixels[idx + 1] = 0;
                pixels[idx + 2] = 0;
                pixels[idx + 3] = 0;
            }
        }
    }

    var label_buf: [4]u8 = undefined;
    const label = badgeLabel(count, &label_buf);
    var wide: [4]u16 = undefined;
    const wide_len = std.unicode.utf8ToUtf16Le(wide[0..], label) catch return null;

    const dc = appearance.CreateCompatibleDC(null) orelse return null;
    defer _ = appearance.DeleteDC(dc);
    const previous_bitmap = appearance.SelectObject(dc, color);
    defer _ = appearance.SelectObject(dc, previous_bitmap);

    const font = appearance.CreateFontW(
        -@divTrunc(size * 3, 4),
        0,
        0,
        0,
        appearance.FW_BOLD,
        0,
        0,
        0,
        appearance.DEFAULT_CHARSET,
        0,
        0,
        appearance.CLEARTYPE_QUALITY,
        appearance.DEFAULT_PITCH,
        std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI"),
    );
    if (font) |f| {
        const previous_font = appearance.SelectObject(dc, f);
        defer {
            _ = appearance.SelectObject(dc, previous_font);
            _ = appearance.DeleteObject(f);
        }
        _ = appearance.SetBkMode(dc, appearance.TRANSPARENT);
        _ = appearance.SetTextColor(dc, 0x00FF_FFFF);
        var rect = win32.RECT{ .left = 0, .top = 0, .right = size, .bottom = size };
        _ = appearance.DrawTextW(
            dc,
            wide[0..wide_len].ptr,
            @intCast(wide_len),
            &rect,
            appearance.DT_CENTER | appearance.DT_VCENTER | appearance.DT_SINGLELINE,
        );
    }

    // GDI leaves alpha untouched; make every painted pixel opaque and the corners transparent.
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        pixels[i + 3] = if ((pixels[i] | pixels[i + 1] | pixels[i + 2]) != 0) 0xFF else 0;
    }

    // Monochrome AND mask, all zero = "use the colour bitmap".
    var mask_bits: [512]u8 = @splat(0);
    const mask = appearance.CreateBitmap(size, size, 1, 1, @ptrCast(&mask_bits)) orelse return null;
    defer _ = appearance.DeleteObject(mask);

    const icon_info = appearance.ICONINFO{ .fIcon = win32.TRUE, .hbmMask = mask, .hbmColor = color };
    return appearance.CreateIconIndirect(&icon_info);
}

/// Converts RGBA8 into a top-down, premultiplied BGRA DIB plus the monochrome AND mask.
/// `CreateIconIndirect` copies both bitmaps, so they can be deleted before returning the icon.
fn createWindowIcon(allocator: Allocator, rgba: []const u8, width: u32, height: u32) types.WebviewError!win32.HICON {
    if (width == 0 or height == 0 or width > std.math.maxInt(i32) / 4 or height > std.math.maxInt(i32)) return error.PlatformFailure;
    const row_bytes = @as(usize, width) * 4;
    if (rgba.len / row_bytes != height or rgba.len % row_bytes != 0) return error.PlatformFailure;
    const info = appearance.BITMAPV5HEADER{
        .bV5Width = @intCast(width),
        .bV5Height = -@as(i32, @intCast(height)),
        .bV5BitCount = 32,
        .bV5Compression = appearance.BI_BITFIELDS,
        .bV5RedMask = 0x00FF_0000,
        .bV5GreenMask = 0x0000_FF00,
        .bV5BlueMask = 0x0000_00FF,
        .bV5AlphaMask = 0xFF00_0000,
        .bV5CSType = appearance.LCS_sRGB,
    };
    var raw_bits: ?*anyopaque = null;
    const color = appearance.CreateDIBSection(null, &info, appearance.DIB_RGB_COLORS, &raw_bits, null, 0) orelse return error.PlatformFailure;
    defer _ = appearance.DeleteObject(color);
    const bits: [*]u8 = @ptrCast(raw_bits orelse return error.PlatformFailure);
    // `CreateBitmap` accepts word-aligned monochrome scanlines, with the high bit first.
    const mask_stride = ((@as(usize, width) + 15) / 16) * 2;
    const mask_bytes = try allocator.alloc(u8, mask_stride * height);
    defer allocator.free(mask_bytes);
    @memset(mask_bytes, 0);
    for (0..height) |y| {
        for (0..width) |x| {
            const offset = y * row_bytes + x * 4;
            const alpha: u16 = rgba[offset + 3];
            for (0..3) |channel| bits[offset + channel] = @intCast((@as(u16, rgba[offset + (2 - channel)]) * alpha + 127) / 255);
            bits[offset + 3] = @intCast(alpha);
            if (alpha == 0) mask_bytes[y * mask_stride + x / 8] |= @as(u8, 0x80) >> @as(u3, @intCast(x % 8));
        }
    }
    const mask = appearance.CreateBitmap(@intCast(width), @intCast(height), 1, 1, mask_bytes.ptr) orelse return error.PlatformFailure;
    defer _ = appearance.DeleteObject(mask);
    return appearance.CreateIconIndirect(&.{ .fIcon = win32.TRUE, .hbmMask = mask, .hbmColor = color }) orelse error.PlatformFailure;
}

fn replaceWindowIcon(w: *WinWindow, icon: ?win32.HICON) void {
    const param: win32.LPARAM = if (icon) |handle| @bitCast(@intFromPtr(handle)) else 0;
    _ = win32.SendMessageW(w.hwnd, appearance.WM_SETICON, appearance.ICON_SMALL, param);
    _ = win32.SendMessageW(w.hwnd, appearance.WM_SETICON, appearance.ICON_BIG, param);
    if (w.window_icon) |old| _ = appearance.DestroyIcon(old);
    w.window_icon = icon;
}

/// `ICoreWebView2Controller2::put_DefaultBackgroundColor` — transparency & solid backgrounds.
pub fn applyBackground(self: *WindowsWebView2Backend, w: *WinWindow) void {
    if (w.transparent) {
        setDefaultBackground(self, w, com.transparent);
    } else if (w.extras.bg_set) {
        setDefaultBackground(self, w, .{
            .A = w.extras.bg_a,
            .R = w.extras.bg_r,
            .G = w.extras.bg_g,
            .B = w.extras.bg_b,
        });
    } else {
        setDefaultBackground(self, w, .{});
    }
}

fn applyBackgroundColor(
    self: *WindowsWebView2Backend,
    w: *WinWindow,
    r: u8,
    g: u8,
    b: u8,
    a: u8,
) void {
    setDefaultBackground(self, w, .{ .A = a, .R = r, .G = g, .B = b });
}

fn setDefaultBackground(self: *WindowsWebView2Backend, w: *WinWindow, color: com.Color) void {
    _ = self;
    const c = w.controller orelse return;
    var raw: ?*anyopaque = null;
    if (com.failed(c.vtable.QueryInterface(c, &com.IID_ICoreWebView2Controller2, &raw))) return;
    const c2: *com.ICoreWebView2Controller2 = @ptrCast(@alignCast(raw.?));
    defer _ = c2.vtable.Release(c2);
    _ = c2.vtable.put_DefaultBackgroundColor(c2, color);
}

/// Applies the immersive-dark-mode and rounded-corner DWM attributes to one window.
pub fn applyDarkMode(self: *WindowsWebView2Backend, w: *WinWindow) void {
    _ = self;
    const on: win32.BOOL = if (w.dark) win32.TRUE else win32.FALSE;
    _ = appearance.DwmSetWindowAttribute(w.hwnd, appearance.DWMWA_USE_IMMERSIVE_DARK_MODE, &on, @sizeOf(win32.BOOL));
    const round: i32 = appearance.DWMWCP_ROUND;
    _ = appearance.DwmSetWindowAttribute(w.hwnd, appearance.DWMWA_WINDOW_CORNER_PREFERENCE, &round, @sizeOf(i32));
}

/// Applies the dark-mode media query override.
pub fn setDarkMode(self: *WindowsWebView2Backend, win_id: types.WindowId, enabled: bool) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    w.dark = enabled;
    applyDarkMode(self, w);
}

/// Win32 honours `hiddenTitle` by clearing the window caption. WebView2 settings
/// that need a newer COM interface (`userAgent`, zoom hotkeys) stay in the scalar record.
pub fn applyWindowCreationOptions(self: *WindowsWebView2Backend, win_id: types.WindowId, cfg: types.WindowConfig) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    w.creation = types.creationOptions(cfg);
    // `theme: system|dark|light` from `tauri.conf.json` / `WindowSpec`.
    try self.setDarkMode(win_id, themeIsDark(cfg.theme));
    if (cfg.hidden_title) {
        const empty = win32.toWide(self.allocator, "") catch return error.OutOfMemory;
        defer self.allocator.free(empty);
        _ = win32.SetWindowTextW(w.hwnd, empty.ptr);
    }
}

/// Applies every `WindowExtrasSnapshot` field to the HWND / WebView2 controller. Setters that
/// do not exist on Win32 are documented inline instead of silently succeeding.
pub fn applyWindowExtras(self: *WindowsWebView2Backend, win_id: types.WindowId, extras: types.WindowExtrasSnapshot) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    // Keep the previous snapshot: cursor position, flashes and DWM transitions are events,
    // not persistent state, so re-applying them on every unrelated setter would be wrong.
    const first = !w.extras_applied;
    w.extras_applied = true;
    const previous = w.extras;
    w.extras = extras;
    w.extras.icon_rgba = null;

    if (extras.icon_update) {
        if (extras.icon_rgba) |rgba| {
            if (w.applied_icon_hash != extras.icon_hash) {
                const icon = try createWindowIcon(self.allocator, rgba, extras.icon_width, extras.icon_height);
                replaceWindowIcon(w, icon);
                w.applied_icon_hash = extras.icon_hash;
            }
        } else if (w.window_icon != null) {
            replaceWindowIcon(w, null);
            w.applied_icon_hash = null;
        }
    }

    // -- theme: `system` reads the per-user AppsUseLightTheme preference --
    const wants_dark = themeIsDark(extras.theme);
    if (wants_dark != w.dark) try self.setDarkMode(win_id, wants_dark);

    if (first or extras.enabled != previous.enabled) {
        _ = win32.EnableWindow(w.hwnd, if (extras.enabled) 1 else 0);
    }
    if (first or extras.content_protected != previous.content_protected) {
        _ = win32.SetWindowDisplayAffinity(w.hwnd, if (extras.content_protected) win32.WDA_EXCLUDEFROMCAPTURE else win32.WDA_NONE);
    }

    // -- taskbar: progress + numeric overlay badge (ITaskbarList3) --
    if (extras.progress_status != previous.progress_status or extras.progress_value != previous.progress_value) {
        applyProgress(self, w, extras.progress_status, extras.progress_value);
    }
    if (extras.badge_count != previous.badge_count) applyBadge(self, w, extras.badge_count);

    // -- cursor --
    if (extras.cursor_icon != previous.cursor_icon) applyCursorIcon(self, w, extras.cursor_icon);
    if (extras.cursor_x != previous.cursor_x or extras.cursor_y != previous.cursor_y) {
        applyCursorPosition(self, w, extras.cursor_x, extras.cursor_y);
    }
    if (extras.cursor_grab != previous.cursor_grab) applyCursorGrab(self, w, extras.cursor_grab);
    if (extras.cursor_visible != previous.cursor_visible) setCursorHidden(self, w, !extras.cursor_visible);

    // -- extended styles: skip_taskbar (TOOLWINDOW) + click-through (TRANSPARENT|LAYERED) --
    if (first or extras.skip_taskbar != previous.skip_taskbar or extras.ignore_cursor_events != previous.ignore_cursor_events) {
        const style = win32.GetWindowLongPtrW(w.hwnd, win32.GWL_EXSTYLE);
        const tool_bit: isize = @intCast(win32.WS_EX_TOOLWINDOW);
        var next_style = if (extras.skip_taskbar) style | tool_bit else style & ~tool_bit;
        if (extras.ignore_cursor_events) {
            // Exactly tao's `WindowFlags::IGNORE_CURSOR_EVENT` styles.
            next_style |= @as(isize, win32.WS_EX_TRANSPARENT) | @as(isize, win32.WS_EX_LAYERED);
        } else {
            next_style &= ~@as(isize, win32.WS_EX_TRANSPARENT);
            // Keep LAYERED for genuinely transparent windows; only drop it when we added it.
            if (!w.transparent) next_style &= ~@as(isize, win32.WS_EX_LAYERED);
        }
        if (next_style != style) _ = win32.SetWindowLongPtrW(w.hwnd, win32.GWL_EXSTYLE, next_style);
    }

    if (extras.always_on_bottom and (first or !previous.always_on_bottom)) {
        _ = win32.SetWindowPos(
            w.hwnd,
            win32.HWND_BOTTOM,
            0,
            0,
            0,
            0,
            win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOACTIVATE,
        );
    } else if (!extras.always_on_bottom and !first and previous.always_on_bottom) {
        _ = win32.SetWindowPos(
            w.hwnd,
            win32.HWND_TOP,
            0,
            0,
            0,
            0,
            win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOACTIVATE,
        );
    }

    // -- attention / DWM look --
    if (extras.user_attention != previous.user_attention) applyUserAttention(self, w, extras.user_attention);
    if (extras.shadow != previous.shadow) applyShadow(self, w, extras.shadow);
    if (extras.effect != previous.effect) applyEffect(self, w, extras.effect);

    // Win32 has no public per-window virtual-desktop API. `IVirtualDesktopManager` can move a
    // window onto an existing desktop but cannot pin it to *all* desktops, and tao marks the
    // setter as unsupported on Windows too.
    _ = extras.visible_on_all_workspaces;

    // -- WebView2 background colour (ICoreWebView2Controller2) --
    if (first or
        extras.bg_set != previous.bg_set or
        extras.bg_r != previous.bg_r or
        extras.bg_g != previous.bg_g or
        extras.bg_b != previous.bg_b or
        extras.bg_a != previous.bg_a)
    {
        if (extras.bg_set) {
            applyBackgroundColor(self, w, extras.bg_r, extras.bg_g, extras.bg_b, extras.bg_a);
        } else {
            applyBackground(self, w);
        }
    }
}

// -- WindowExtras helpers ---------------------------------------------

fn applyProgress(
    self: *WindowsWebView2Backend,
    w: *WinWindow,
    status: foundation.ProgressStatus,
    value: ?u8,
) void {
    const list = taskbarList(self) orelse return;

    _ = list.vtable.SetProgressState(list, w.hwnd, progressFlag(status));
    if (status == .none) return;
    if (value) |percent| {
        const completed: u64 = @min(@as(u32, percent), 100);
        _ = list.vtable.SetProgressValue(list, w.hwnd, completed, 100);
    }
}

/// `ITaskbarList3::SetOverlayIcon` with a lazily rasterised numeric icon. `null` (or `0`)
/// removes the overlay, matching Tauri's documented "0 or None clears the badge".
fn applyBadge(self: *WindowsWebView2Backend, w: *WinWindow, count: ?u32) void {
    const list = taskbarList(self) orelse return;

    const n = count orelse {
        _ = list.vtable.SetOverlayIcon(list, w.hwnd, null, null);
        return;
    };
    if (n == 0) {
        _ = list.vtable.SetOverlayIcon(list, w.hwnd, null, null);
        return;
    }
    const icon = createBadgeIcon(n) orelse return;
    defer _ = appearance.DestroyIcon(icon);
    _ = list.vtable.SetOverlayIcon(list, w.hwnd, icon, null);
}

fn applyCursorIcon(self: *WindowsWebView2Backend, w: *WinWindow, icon: foundation.CursorIcon) void {
    _ = self;
    const cursor = appearance.LoadCursorW(null, cursorId(icon)) orelse return;
    // Remember it for `WM_SETCURSOR`; `SetCursor` alone is undone by the next mouse move.
    w.cursor = cursor;
    _ = appearance.SetCursor(cursor);
}

/// `cursor_x` / `cursor_y` are physical pixels relative to the window's client area; Win32's
/// `SetCursorPos` is screen-relative, so `ClientToScreen` bridges the two.
fn applyCursorPosition(self: *WindowsWebView2Backend, w: *WinWindow, x: i32, y: i32) void {
    _ = self;
    var point = win32.POINT{ .x = x, .y = y };
    if (appearance.ClientToScreen(w.hwnd, &point) == 0) return;
    _ = appearance.SetCursorPos(point.x, point.y);
}

/// Confines the cursor to this window when it has focus, or releases it.
pub fn applyCursorGrab(self: *WindowsWebView2Backend, w: *WinWindow, grab: bool) void {
    _ = self;
    if (!grab) {
        _ = appearance.ClipCursor(null);
        return;
    }
    var client: win32.RECT = .{};
    if (win32.GetClientRect(w.hwnd, &client) == 0) return;
    var top_left = win32.POINT{ .x = client.left, .y = client.top };
    var bottom_right = win32.POINT{ .x = client.right, .y = client.bottom };
    if (appearance.ClientToScreen(w.hwnd, &top_left) == 0) return;
    if (appearance.ClientToScreen(w.hwnd, &bottom_right) == 0) return;
    const clip = win32.RECT{
        .left = top_left.x,
        .top = top_left.y,
        .right = bottom_right.x,
        .bottom = bottom_right.y,
    };
    _ = appearance.ClipCursor(&clip);
}

/// `ShowCursor` is a counter: pair each hide with exactly one show.
/// Balances the process-wide cursor show count for this window.
pub fn setCursorHidden(self: *WindowsWebView2Backend, w: *WinWindow, hidden: bool) void {
    _ = self;
    if (w.cursor_hidden == hidden) return;
    w.cursor_hidden = hidden;
    _ = appearance.ShowCursor(if (hidden) win32.FALSE else win32.TRUE);
}

fn applyUserAttention(self: *WindowsWebView2Backend, w: *WinWindow, attention: foundation.AttentionType) void {
    _ = self;
    // Upstream tao skips flashing a focused, non-minimised window.
    const active = appearance.GetActiveWindow();
    if (active != null and active.? == w.hwnd and appearance.IsIconic(w.hwnd) == 0) return;

    var flags: u32 = appearance.FLASHW_STOP;
    var count: u32 = 0;
    switch (attention) {
        .none => {},
        .informational => {
            flags = appearance.FLASHW_TRAY;
            count = 4;
        },
        .critical => {
            flags = appearance.FLASHW_ALL | appearance.FLASHW_TIMERNOFG;
            count = std.math.maxInt(u32);
        },
    }
    const info = appearance.FLASHWINFO{ .hwnd = w.hwnd, .dwFlags = flags, .uCount = count };
    _ = appearance.FlashWindowEx(&info);
}

/// One-pixel DWM frame extension is the supported way to give a borderless (`WS_POPUP`)
/// window a drop shadow; all-zero margins remove it. Decorated windows already receive the
/// OS shadow, so this is best-effort there.
fn applyShadow(self: *WindowsWebView2Backend, w: *WinWindow, enabled: bool) void {
    _ = self;
    const margins = if (enabled)
        appearance.MARGINS{ .cxLeftWidth = 1, .cxRightWidth = 1, .cyTopHeight = 1, .cyBottomHeight = 1 }
    else
        appearance.MARGINS{};
    _ = appearance.DwmExtendFrameIntoClientArea(w.hwnd, &margins);
}

/// Windows 11 22H2+ system backdrop (`DWMWA_SYSTEMBACKDROP_TYPE`); `.blur` uses the legacy
/// accent policy. Both are silently ignored when the build does not implement them.
fn applyEffect(self: *WindowsWebView2Backend, w: *WinWindow, effect: foundation.Effect) void {
    if (backdropType(effect)) |kind| {
        setAccent(self, w, appearance.ACCENT_DISABLED);
        const value: i32 = kind;
        _ = appearance.DwmSetWindowAttribute(w.hwnd, appearance.DWMWA_SYSTEMBACKDROP_TYPE, &value, @sizeOf(i32));
    } else {
        setAccent(self, w, appearance.ACCENT_ENABLE_BLURBEHIND);
    }
}

fn setAccent(self: *WindowsWebView2Backend, w: *WinWindow, state: u32) void {
    _ = self;
    const proc = setWindowCompositionAttribute() orelse return;
    var policy = appearance.ACCENT_POLICY{ .AccentState = state };
    var data = appearance.WINDOWCOMPOSITIONATTRIBDATA{
        .pvData = &policy,
        .cbData = @sizeOf(appearance.ACCENT_POLICY),
    };
    _ = proc(w.hwnd, &data);
}

test "WindowExtras mappings match tao's Windows tables" {
    // Cursor: every shared ordinal maps to the same IDC_* tao uses.
    try std.testing.expectEqual(appearance.IDC_ARROW, cursorId(.default));
    try std.testing.expectEqual(appearance.IDC_ARROW, cursorId(.arrow));
    try std.testing.expectEqual(appearance.IDC_CROSS, cursorId(.crosshair));
    try std.testing.expectEqual(appearance.IDC_HAND, cursorId(.hand));
    try std.testing.expectEqual(appearance.IDC_IBEAM, cursorId(.text));
    try std.testing.expectEqual(appearance.IDC_SIZEALL, cursorId(.move));
    try std.testing.expectEqual(appearance.IDC_WAIT, cursorId(.wait));
    try std.testing.expectEqual(appearance.IDC_HELP, cursorId(.help));
    try std.testing.expectEqual(appearance.IDC_APPSTARTING, cursorId(.progress));
    try std.testing.expectEqual(appearance.IDC_NO, cursorId(.not_allowed));
    try std.testing.expectEqual(appearance.IDC_SIZEWE, cursorId(.resize_ew));
    try std.testing.expectEqual(appearance.IDC_SIZENS, cursorId(.resize_ns));
    try std.testing.expectEqual(appearance.IDC_SIZEALL, cursorId(.grab));
    try std.testing.expectEqual(appearance.IDC_SIZEALL, cursorId(.grabbing));

    // Progress: `ProgressStatus` ordinals must not leak into `TBPFLAG`.
    try std.testing.expectEqual(appearance.TBPF_NOPROGRESS, progressFlag(.none));
    try std.testing.expectEqual(appearance.TBPF_NORMAL, progressFlag(.normal));
    try std.testing.expectEqual(appearance.TBPF_INDETERMINATE, progressFlag(.indeterminate));
    try std.testing.expectEqual(appearance.TBPF_PAUSED, progressFlag(.paused));
    try std.testing.expectEqual(appearance.TBPF_ERROR, progressFlag(.@"error"));

    // Effects: blur is the accent-policy escape hatch; the rest are DWM backdrop types.
    try std.testing.expect(backdropType(.blur) == null);
    try std.testing.expectEqual(@as(?i32, appearance.DWMSBT_NONE), backdropType(.none));
    try std.testing.expectEqual(@as(?i32, appearance.DWMSBT_MAINWINDOW), backdropType(.mica));
    try std.testing.expectEqual(@as(?i32, appearance.DWMSBT_TRANSIENTWINDOW), backdropType(.acrylic));
    try std.testing.expectEqual(@as(?i32, appearance.DWMSBT_TABBEDWINDOW), backdropType(.tabbed));
}

test "themeIsDark treats explicit themes literally and delegates system" {
    try std.testing.expect(themeIsDark(.dark));
    try std.testing.expect(!themeIsDark(.light));
    try std.testing.expectEqual(systemPrefersDark(), themeIsDark(.system));
}

test "badgeLabel keeps one or two digits and clamps at 99+" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("1", badgeLabel(1, &buf));
    try std.testing.expectEqualStrings("7", badgeLabel(7, &buf));
    try std.testing.expectEqualStrings("42", badgeLabel(42, &buf));
    try std.testing.expectEqualStrings("99", badgeLabel(99, &buf));
    try std.testing.expectEqualStrings("99+", badgeLabel(100, &buf));
    try std.testing.expectEqualStrings("99+", badgeLabel(std.math.maxInt(u32), &buf));
}
