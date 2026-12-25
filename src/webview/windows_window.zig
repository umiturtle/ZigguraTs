//! Win32 HWND creation, message dispatch, embedding, and geometry operations.

const std = @import("std");
const Allocator = std.mem.Allocator;

const WindowsWebView2Backend = @import("windows.zig").WindowsWebView2Backend;
const types = @import("types.zig");
const win32 = @import("win32.zig");
const appearance = @import("win32_appearance.zig");
const com = @import("webview2_com.zig");

const util = @import("windows_util.zig");

const capture = @import("windows_capture.zig");
const scheme = @import("windows_scheme.zig");
const extras = @import("windows_window_extras.zig");
const webview2 = @import("windows_webview2.zig");

/// Calling convention of every COM method (`winapi` on Windows targets only — see `win32.CC`).
const CALL = win32.CC;

/// fan out one OS-originated window-state change. A missing handler is a no-op,
/// so backends can emit unconditionally from native callbacks.
fn emitState(self: *WindowsWebView2Backend, ev: types.WindowStateEvent) void {
    if (self.state_handler) |h| h.call(ev);
}

const PendingNav = union(enum) {
    url: []u8,
    html: []u8,

    /// Frees a queued navigation or HTML buffer.
    pub fn deinit(self: PendingNav, allocator: Allocator) void {
        switch (self) {
            .url => |s| allocator.free(s),
            .html => |s| allocator.free(s),
        }
    }
};

/// Live HWND, controller, and deferred window state.
pub const WinWindow = struct {
    backend: *WindowsWebView2Backend,
    id: types.WindowId = .invalid,
    hwnd: win32.HWND = undefined,
    parent: ?win32.HWND = null,

    controller: ?*com.ICoreWebView2Controller = null,
    webview: ?*com.ICoreWebView2 = null,
    settings: ?*com.ICoreWebView2Settings = null,
    ready: bool = false,
    closing: bool = false,
    finalized: bool = false,

    visible: bool = true,
    decorations: bool = true,
    transparent: bool = false,
    resizable: bool = true,
    always_on_top: bool = false,
    fullscreen: bool = false,
    dark: bool = true,

    min_size: ?types.LogicalSize = null,
    max_size: ?types.LogicalSize = null,

    /// `ShowCursor` is a counter, so the backend must issue exactly one `TRUE`/`FALSE` per
    /// transition. This records the last state it requested.
    cursor_hidden: bool = false,
    /// Cursor selected by `set_cursor_icon`. `WM_SETCURSOR` must restore it on every mouse move,
    /// otherwise `DefWindowProcW` resets the cursor to the class `hCursor` (the arrow).
    cursor: ?win32.HCURSOR = null,

    title: []u8 = &.{},
    dpi: u32 = util.base_dpi,
    saved_style: win32.DWORD = 0,
    saved_rect: win32.RECT = .{},

    /// Applied as soon as the controller becomes ready (see `applyQueued`).
    nav_queue: std.ArrayList(PendingNav) = .empty,
    scripts: std.ArrayList([]u8) = .empty,

    token_message: i64 = 0,
    token_resource: i64 = 0,
    token_close: i64 = 0,
    /// last complete P1 #8 intent snapshot received from `core.Host`.
    extras: types.WindowExtrasSnapshot = .{},
    /// Whether `applyWindowExtras` has applied at least one snapshot to this HWND.
    extras_applied: bool = false,
    /// Owned icon installed in both WM_SETICON slots. Win32 does not take ownership.
    window_icon: ?win32.HICON = null,
    applied_icon_hash: ?u64 = null,
    /// scalar record of every `WindowConfig` option applied at creation.
    creation: types.WindowCreationOptions = .{},
};

/// Registers the shared HWND class and installs the window procedure.
pub fn registerWindowClass(self: *WindowsWebView2Backend) types.WebviewError!void {
    const name = std.fmt.allocPrint(self.allocator, "ZtsWebView2Window.{x}", .{@intFromPtr(self)}) catch
        return error.OutOfMemory;
    errdefer self.allocator.free(name);
    const name_z = win32.toWide(self.allocator, name) catch return error.OutOfMemory;
    defer self.allocator.free(name_z);

    const cls = win32.WNDCLASSEXW{
        .lpfnWndProc = wndProc,
        .hInstance = win32.GetModuleHandleW(null),
        .hCursor = appearance.LoadCursorW(null, appearance.IDC_ARROW),
        .lpszClassName = name_z.ptr,
    };
    if (win32.RegisterClassExW(&cls) == 0) return error.PlatformFailure;

    self.class_atom = 1; // any non-zero marker: `UnregisterClassW` only needs the name
    self.class_name = name;
}

/// Finds a live Win32 window from a COM event token's window id.
pub fn windowByIdent(self: *WindowsWebView2Backend, ident: u64) ?*WinWindow {
    if (ident == 0) return null;
    var it = self.windows.iterator();
    while (it.next()) |slot| {
        if (slot.value_ptr.*.id.toU64() == ident) return slot.value_ptr.*;
    }
    return null;
}

/// Returns the live Win32 record for a generational window id.
pub fn requireWindow(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!*WinWindow {
    const slot = self.windows.get(win_id) orelse return error.WindowNotFound;
    return @constCast(slot.*);
}

/// Creates the Win32 window, the WebView2 controller and the view.
pub fn createWindow(self: *WindowsWebView2Backend, cfg: types.WindowConfig) types.WebviewError!types.WindowId {
    if (self.env == null) return error.PlatformFailure;

    const w = self.allocator.create(WinWindow) catch return error.OutOfMemory;
    w.* = .{
        .backend = self,
        .hwnd = undefined,
        .parent = cfg.parent_native_handle,
        .visible = cfg.visible,
        .decorations = cfg.decorations,
        .transparent = cfg.transparent,
        .resizable = cfg.resizable,
        .always_on_top = cfg.always_on_top,
        .min_size = cfg.min_size,
        .max_size = cfg.max_size,
        .title = self.allocator.dupe(u8, cfg.title) catch {
            self.allocator.destroy(w);
            return error.OutOfMemory;
        },
    };

    var acquired = false;
    errdefer if (!acquired) freeWindow(self.allocator, w);

    const id = self.windows.acquire(self.allocator, w) catch {
        acquired = true; // ownership moved into the pool? no — keep the errdefer honest
        return error.OutOfMemory;
    };
    acquired = true;
    w.id = id;
    errdefer {
        _ = self.windows.release(id) catch {};
        freeWindow(self.allocator, w);
    }

    const title_z = win32.toWide(self.allocator, cfg.title) catch return error.OutOfMemory;
    defer self.allocator.free(title_z);
    const class_z = win32.toWide(self.allocator, self.class_name) catch return error.OutOfMemory;
    defer self.allocator.free(class_z);

    const style = windowStyle(w);
    const ex_style = windowExStyle(w);

    var rect = win32.RECT{
        .left = 0,
        .top = 0,
        .right = util.logicalToPhysical(cfg.size.width.v, w.dpi),
        .bottom = util.logicalToPhysical(cfg.size.height.v, w.dpi),
    };
    _ = win32.AdjustWindowRectEx(&rect, style, win32.FALSE, ex_style);

    var x: i32 = if (cfg.position) |p| util.logicalToPhysical(p.x.v, w.dpi) else win32.CW_USEDEFAULT;
    var y: i32 = if (cfg.position) |p| util.logicalToPhysical(p.y.v, w.dpi) else win32.CW_USEDEFAULT;

    // Overlay embedding (`M3-03`): a `WS_CHILD` window is positioned inside its parent's client
    // area, so the requested size means nothing — fill the host instead (toplevel windows keep
    // the normal `AdjustWindowRectEx` outer size).
    if (w.parent) |parent| {
        var client: win32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        if (win32.GetClientRect(parent, &client) != 0 and client.right > 0 and client.bottom > 0) {
            rect.right = client.right;
            rect.bottom = client.bottom;
        }
        x = 0;
        y = 0;
    }

    const hwnd = win32.CreateWindowExW(
        ex_style,
        class_z.ptr,
        title_z.ptr,
        style,
        x,
        y,
        @max(1, rect.width()),
        @max(1, rect.height()),
        w.parent,
        null,
        win32.GetModuleHandleW(null),
        w,
    ) orelse return error.PlatformFailure;

    w.hwnd = hwnd;
    w.saved_style = style;
    w.cursor = appearance.LoadCursorW(null, appearance.IDC_ARROW);
    const hwnd_dpi = win32.GetDpiForWindow(hwnd);
    w.dpi = if (hwnd_dpi == 0) util.base_dpi else hwnd_dpi;
    // Paint the title bar with the requested theme before `ShowWindow`, so a dark window does
    // not flash a light frame on first paint.
    w.dark = extras.themeIsDark(cfg.theme);
    extras.applyDarkMode(self, w);
    if (w.always_on_top) {
        _ = win32.SetWindowPos(hwnd, win32.HWND_TOPMOST, 0, 0, 0, 0, win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOACTIVATE);
    }

    for (cfg.init_scripts) |script| {
        const copy = self.allocator.dupe(u8, script) catch continue;
        w.scripts.append(self.allocator, copy) catch self.allocator.free(copy);
    }
    if (cfg.initial_html) |html| {
        const copy = self.allocator.dupe(u8, html) catch return error.OutOfMemory;
        w.nav_queue.append(self.allocator, .{ .html = copy }) catch {
            self.allocator.free(copy);
            return error.OutOfMemory;
        };
    } else if (cfg.initial_url) |url| {
        const copy = self.allocator.dupe(u8, url) catch return error.OutOfMemory;
        w.nav_queue.append(self.allocator, .{ .url = copy }) catch {
            self.allocator.free(copy);
            return error.OutOfMemory;
        };
    }

    const env = self.env.?;
    const handler = try webview2.newHandler(self, .controller_ready, id.toU64());
    const hr = env.vtable.CreateCoreWebView2Controller(env, hwnd, @ptrCast(handler));
    webview2.releaseHandler(handler);
    if (com.failed(hr)) {
        return error.PlatformFailure;
    }

    self.had_windows = true;
    if (cfg.fullscreen) self.setFullscreen(id, true) catch {};
    if (w.visible) _ = win32.ShowWindow(hwnd, win32.SW_SHOW);
    return id;
}

fn windowStyle(w: *const WinWindow) win32.DWORD {
    if (w.parent != null) return win32.WS_CHILD | win32.WS_VISIBLE | win32.WS_CLIPCHILDREN | win32.WS_CLIPSIBLINGS;
    var style: win32.DWORD = win32.WS_CLIPCHILDREN | win32.WS_CLIPSIBLINGS;
    if (w.decorations) {
        style |= win32.WS_OVERLAPPEDWINDOW;
        if (!w.resizable) style &= ~@as(win32.DWORD, win32.WS_THICKFRAME | win32.WS_MAXIMIZEBOX);
    } else {
        style |= win32.WS_POPUP | win32.WS_MINIMIZEBOX | win32.WS_SYSMENU;
    }
    return style;
}

fn windowExStyle(w: *const WinWindow) win32.DWORD {
    var ex: win32.DWORD = 0;
    if (w.transparent) ex |= win32.WS_EX_LAYERED;
    if (w.parent == null) ex |= win32.WS_EX_APPWINDOW;
    return ex;
}

/// Destroys the window and its controller.
pub fn closeWindow(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    beginClose(self, w);
}

fn beginClose(self: *WindowsWebView2Backend, w: *WinWindow) void {
    if (w.closing) return;
    w.closing = true;
    const id = w.id;
    webview2.destroyWebView(self, w);
    _ = win32.DestroyWindow(w.hwnd); // → WM_NCDESTROY → `finalizeWindow`
    // The OS may have already destroyed the window (session shutdown), in which case no
    // `WM_NCDESTROY` ever arrives — finalize here instead, but only if the record is still live.
    if (self.windows.get(id)) |still| finalizeWindow(self, @constCast(still.*));
}

fn finalizeWindow(self: *WindowsWebView2Backend, w: *WinWindow) void {
    if (w.finalized) return;
    w.finalized = true;

    // Undo process-wide state this window installed, or it outlives the HWND.
    if (w.extras.cursor_grab) _ = appearance.ClipCursor(null);
    if (w.cursor_hidden) {
        _ = appearance.ShowCursor(win32.TRUE);
        w.cursor_hidden = false;
    }

    _ = self.pending.cancelForWindow(self.allocator, w.id, scheme.cancelToken);
    capture.dropCaptures(self, w.id);
    webview2.destroyWebView(self, w);

    const id = w.id;
    _ = win32.SetWindowLongPtrW(w.hwnd, win32.GWLP_USERDATA, 0);
    _ = self.windows.release(id) catch {};
    if (self.close_handler) |ch| ch.call(id);
    freeWindow(self.allocator, w);
}

/// Frees the window record, its icon, and any queued scripts and navigation.
pub fn freeWindow(allocator: Allocator, w: *WinWindow) void {
    if (w.window_icon) |icon| _ = appearance.DestroyIcon(icon);
    if (w.title.len > 0) allocator.free(w.title);
    for (w.scripts.items) |s| allocator.free(s);
    w.scripts.deinit(allocator);
    for (w.nav_queue.items) |nav| nav.deinit(allocator);
    w.nav_queue.deinit(allocator);
    allocator.destroy(w);
}

/// Closes the window referred to by a callback, if it is still live.
pub fn closeByIdent(self: *WindowsWebView2Backend, ident: u64) void {
    if (windowByIdent(self, ident)) |w| beginClose(self, w);
}

/// The `HWND` for `win_id`, or `null`.
pub fn nativeHandle(self: *WindowsWebView2Backend, win_id: types.WindowId) ?*anyopaque {
    const w = self.windows.get(win_id) orelse return null;
    return w.*.hwnd;
}

/// Overlay embedding: resize the child HWND to fill the host's client area.
/// `PUT/SetWindowPos` on a `WS_CHILD` window is the Win32 equivalent of
/// `gtk_widget_set_size_request` / `[NSView setFrame:]` in the other two backends.
pub fn fitParent(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const parent = w.*.parent orelse return error.Unsupported;
    var client: win32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    if (win32.GetClientRect(parent, &client) == 0) return error.PlatformFailure;
    var bounds: win32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    if (win32.GetWindowRect(w.*.hwnd, &bounds) == 0) return error.PlatformFailure;
    const width = @max(1, client.right - client.left);
    const height = @max(1, client.bottom - client.top);
    // `GetWindowRect` is in *screen* coordinates, so only the extent is comparable with the
    // parent-relative client rect.
    if (bounds.width() == width and bounds.height() == height) return;
    if (win32.SetWindowPos(
        w.*.hwnd,
        null,
        0,
        0,
        width,
        height,
        win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
    ) == 0) return error.PlatformFailure;
}

fn styleBits(style: u32) isize {
    return @as(isize, @as(i32, @bitCast(style)));
}

fn currentStyle(self: *WindowsWebView2Backend, w: *WinWindow) win32.DWORD {
    _ = self;
    const raw = win32.GetWindowLongPtrW(w.hwnd, win32.GWL_STYLE);
    return @bitCast(@as(i32, @truncate(raw)));
}

fn currentExStyle(self: *WindowsWebView2Backend, w: *WinWindow) win32.DWORD {
    _ = self;
    const raw = win32.GetWindowLongPtrW(w.hwnd, win32.GWL_EXSTYLE);
    return @bitCast(@as(i32, @truncate(raw)));
}

/// Calls `SetWindowTextW`.
pub fn setTitle(self: *WindowsWebView2Backend, win_id: types.WindowId, title: []const u8) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    const z = win32.toWide(self.allocator, title) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    _ = win32.SetWindowTextW(w.hwnd, z.ptr);
    const copy = self.allocator.dupe(u8, title) catch return error.OutOfMemory;
    if (w.title.len > 0) self.allocator.free(w.title);
    w.title = copy;
}

/// Resizes the window and the WebView bounds (DPI-scaled).
pub fn setSize(self: *WindowsWebView2Backend, win_id: types.WindowId, size: types.LogicalSize) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    var rect = win32.RECT{
        .left = 0,
        .top = 0,
        .right = util.logicalToPhysical(size.width.v, w.dpi),
        .bottom = util.logicalToPhysical(size.height.v, w.dpi),
    };
    _ = win32.AdjustWindowRectEx(&rect, currentStyle(self, w), win32.FALSE, currentExStyle(self, w));
    _ = win32.SetWindowPos(
        w.hwnd,
        null,
        0,
        0,
        @max(1, rect.width()),
        @max(1, rect.height()),
        win32.SWP_NOMOVE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
    );
    resizeWebView(self, w);
}

/// Updates the `WM_GETMINMAXINFO` minimum.
pub fn setMinSize(self: *WindowsWebView2Backend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.min_size = size;
}

/// Updates the `WM_GETMINMAXINFO` maximum.
pub fn setMaxSize(self: *WindowsWebView2Backend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.max_size = size;
}

/// Calls `SetWindowPos` with the DPI-scaled origin.
pub fn setPosition(self: *WindowsWebView2Backend, win_id: types.WindowId, pos: types.LogicalPoint) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    _ = win32.SetWindowPos(
        w.hwnd,
        null,
        util.logicalToPhysical(pos.x.v, w.dpi),
        util.logicalToPhysical(pos.y.v, w.dpi),
        0,
        0,
        win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
    );
}

/// Toggles `WS_THICKFRAME`.
pub fn setResizable(self: *WindowsWebView2Backend, win_id: types.WindowId, resizable: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.resizable = resizable;
    applyStyle(self, w);
}

/// Calls `ShowWindow(SW_MINIMIZE)` / `SW_RESTORE`.
pub fn setMinimized(self: *WindowsWebView2Backend, win_id: types.WindowId, minimized: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    _ = win32.ShowWindow(w.hwnd, if (minimized) win32.SW_MINIMIZE else win32.SW_RESTORE);
}

/// Calls `ShowWindow(SW_MAXIMIZE)` / `SW_RESTORE`.
pub fn setMaximized(self: *WindowsWebView2Backend, win_id: types.WindowId, maximized: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    _ = win32.ShowWindow(w.hwnd, if (maximized) win32.SW_MAXIMIZE else win32.SW_RESTORE);
}

/// Removes the frame and covers the monitor, or restores the saved style.
pub fn setFullscreen(self: *WindowsWebView2Backend, win_id: types.WindowId, fullscreen: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    if (w.fullscreen == fullscreen) return;
    w.fullscreen = fullscreen;

    if (fullscreen) {
        var rect: win32.RECT = .{};
        _ = win32.GetWindowRect(w.hwnd, &rect);
        w.saved_rect = rect;
        _ = win32.SetWindowLongPtrW(w.hwnd, win32.GWL_STYLE, styleBits(win32.WS_POPUP | win32.WS_VISIBLE));
        const cx = @max(1, win32.GetSystemMetrics(win32.SM_CXSCREEN));
        const cy = @max(1, win32.GetSystemMetrics(win32.SM_CYSCREEN));
        _ = win32.SetWindowPos(w.hwnd, win32.HWND_TOP, 0, 0, cx, cy, win32.SWP_FRAMECHANGED | win32.SWP_SHOWWINDOW);
    } else {
        _ = win32.SetWindowLongPtrW(w.hwnd, win32.GWL_STYLE, styleBits(w.saved_style));
        _ = win32.SetWindowPos(
            w.hwnd,
            null,
            w.saved_rect.left,
            w.saved_rect.top,
            @max(1, w.saved_rect.width()),
            @max(1, w.saved_rect.height()),
            win32.SWP_FRAMECHANGED | win32.SWP_NOZORDER,
        );
    }
    resizeWebView(self, w);
}

/// Calls `ShowWindow(SW_SHOW)` / `SW_HIDE`.
pub fn setVisible(self: *WindowsWebView2Backend, win_id: types.WindowId, visible: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.visible = visible;
    _ = win32.ShowWindow(w.hwnd, if (visible) win32.SW_SHOW else win32.SW_HIDE);
    if (w.controller) |c| _ = c.vtable.put_IsVisible(c, if (visible) win32.TRUE else win32.FALSE);
}

/// Toggles `WS_CAPTION` and recomputes the frame.
pub fn setDecorations(self: *WindowsWebView2Backend, win_id: types.WindowId, decorations: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.decorations = decorations;
    applyStyle(self, w);
}

/// Calls `SetWindowPos(HWND_TOPMOST)`.
pub fn setAlwaysOnTop(self: *WindowsWebView2Backend, win_id: types.WindowId, on_top: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.always_on_top = on_top;
    _ = win32.SetWindowPos(
        w.hwnd,
        if (on_top) win32.HWND_TOPMOST else win32.HWND_NOTOPMOST,
        0,
        0,
        0,
        0,
        win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOACTIVATE,
    );
}

/// centre on the primary monitor, converting physical px to CSS logical px using
/// this window's DPI — the same conversion GTK uses with its widget scale factor.
pub fn centerWindow(self: *WindowsWebView2Backend, win_id: types.WindowId, size: types.LogicalSize) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    const cx = @max(1, win32.GetSystemMetrics(win32.SM_CXSCREEN));
    const cy = @max(1, win32.GetSystemMetrics(win32.SM_CYSCREEN));
    const scale = util.scaleFactor(w.dpi);
    try self.setPosition(win_id, .xy(
        (@as(f64, @floatFromInt(cx)) / scale - size.width.v) / 2.0,
        (@as(f64, @floatFromInt(cy)) / scale - size.height.v) / 2.0,
    ));
    w.creation.center = true;
}

/// Calls `SetForegroundWindow`.
pub fn setFocus(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    _ = win32.SetForegroundWindow(w.hwnd);
    _ = win32.SetFocus(w.hwnd);
    if (w.controller) |c| _ = c.vtable.MoveFocus(c, 0);
}

/// Sends `WM_NCLBUTTONDOWN` with `HTCAPTION`, so Windows runs the drag.
pub fn startDrag(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    // Hand the caption hit-test to the window manager: it then runs the native modal move loop,
    // which is exactly what a frameless HTML titlebar needs for `data-tauri-drag-region`.
    _ = win32.ReleaseCapture();
    _ = win32.SendMessageW(w.hwnd, win32.WM_NCLBUTTONDOWN, win32.HTCAPTION, 0);
}

fn applyStyle(self: *WindowsWebView2Backend, w: *WinWindow) void {
    _ = win32.SetWindowLongPtrW(w.hwnd, win32.GWL_STYLE, styleBits(windowStyle(w)));
    _ = win32.SetWindowLongPtrW(w.hwnd, win32.GWL_EXSTYLE, styleBits(windowExStyle(w)));
    _ = win32.SetWindowPos(
        w.hwnd,
        null,
        0,
        0,
        0,
        0,
        win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE | win32.SWP_FRAMECHANGED,
    );
    resizeWebView(self, w);
}

/// Fits the WebView2 controller to the HWND client rectangle.
pub fn resizeWebView(self: *WindowsWebView2Backend, w: *WinWindow) void {
    _ = self;
    const controller = w.controller orelse return;
    var rect: win32.RECT = .{};
    if (win32.GetClientRect(w.hwnd, &rect) == 0) return;
    _ = controller.vtable.put_Bounds(controller, .{
        .left = 0,
        .top = 0,
        .right = @max(1, rect.width()),
        .bottom = @max(1, rect.height()),
    });
}

/// `WM_SIZE` / `WM_MOVE` report CLIENT geometry in physical pixels, while GTK's
/// `configure-event` and Cocoa's frame report OUTER geometry. Use `GetWindowRect` + the window
/// DPI so all three backends feed `WindowRegistry` the same CSS logical values.
fn emitWin32Geometry(win: *WinWindow, kind: types.WindowStateKind) void {
    var rect: win32.RECT = undefined;
    if (win32.GetWindowRect(win.hwnd, &rect) == 0) return;
    const scale = util.scaleFactor(win.dpi);
    const x = @as(f64, @floatFromInt(rect.left)) / scale;
    const y = @as(f64, @floatFromInt(rect.top)) / scale;
    const width = @as(f64, @floatFromInt(rect.right - rect.left)) / scale;
    const height = @as(f64, @floatFromInt(rect.bottom - rect.top)) / scale;
    emitState(win.backend, .geometry(win.id, kind, x, y, width, height));
}

/// Dispatches Win32 notifications for the backend's HWNDs.
fn wndProc(hwnd: win32.HWND, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(CALL) win32.LRESULT {
    if (msg == win32.WM_NCCREATE) {
        const create: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        if (create.lpCreateParams) |p| {
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(p)));
        }
        return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    const raw = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    const w: ?*WinWindow = if (raw == 0) null else @ptrFromInt(@as(usize, @bitCast(raw)));

    switch (msg) {
        win32.WM_CLOSE => {
            if (w) |win| {
                closeByIdent(win.backend, win.id.toU64());
                return 0;
            }
            _ = win32.DestroyWindow(hwnd);
            return 0;
        },
        win32.WM_DESTROY => {
            return 0;
        },
        win32.WM_NCDESTROY => {
            if (w) |win| finalizeWindow(win.backend, win);
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        win32.WM_SIZE => {
            if (w) |win| {
                resizeWebView(win.backend, win);
                emitWin32Geometry(win, .resized);
                // SIZE_RESTORED / SIZE_MINIMIZED / SIZE_MAXIMIZED.
                switch (wparam) {
                    1 => emitState(win.backend, .boolean(win.id, .minimized, true)),
                    2 => emitState(win.backend, .boolean(win.id, .maximized, true)),
                    0 => {
                        emitState(win.backend, .boolean(win.id, .minimized, false));
                        emitState(win.backend, .boolean(win.id, .maximized, false));
                    },
                    else => {},
                }
            }
            return 0;
        },
        win32.WM_MOVE => {
            if (w) |win| {
                if (win.controller) |c| _ = c.vtable.NotifyParentWindowPositionChanged(c);
                emitWin32Geometry(win, .moved);
            }
            return 0;
        },
        win32.WM_DPICHANGED => {
            if (w) |win| {
                const dpi: u32 = win32.loword(lparam);
                win.dpi = if (dpi == 0) util.base_dpi else dpi;
                const suggested: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                _ = win32.SetWindowPos(
                    hwnd,
                    null,
                    suggested.left,
                    suggested.top,
                    @max(1, suggested.width()),
                    @max(1, suggested.height()),
                    win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
                );
                resizeWebView(win.backend, win);
            }
            return 0;
        },
        win32.WM_ACTIVATE => {
            if (w) |win| {
                // WA_INACTIVE = 0, WA_ACTIVE = 1, WA_CLICKACTIVE = 2.
                const active: u16 = @truncate(wparam);
                emitState(win.backend, .boolean(win.id, .focused, active != 0));
            }
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        win32.WM_SETCURSOR => {
            if (w) |win| {
                if (win32.loword(lparam) == win32.HTCLIENT) {
                    // Restore the cursor selected by `set_cursor_icon`; the class cursor is the
                    // arrow, which `DefWindowProcW` would otherwise reinstall on every move.
                    const cursor = win.cursor orelse appearance.LoadCursorW(null, appearance.IDC_ARROW);
                    _ = appearance.SetCursor(cursor);
                    return win32.TRUE;
                }
            }
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        win32.WM_SETFOCUS => {
            if (w) |win| {
                // Re-apply the confinement / hidden cursor the snapshot asked for.
                if (win.extras.cursor_grab) extras.applyCursorGrab(win.backend, win, true);
                if (!win.extras.cursor_visible) extras.setCursorHidden(win.backend, win, true);
            }
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        win32.WM_KILLFOCUS => {
            if (w) |win| {
                // `ClipCursor` and `ShowCursor` are process-wide; do not hold them while another
                // window (or application) has focus.
                if (win.extras.cursor_grab) _ = appearance.ClipCursor(null);
                if (win.cursor_hidden) extras.setCursorHidden(win.backend, win, false);
            }
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        win32.WM_GETMINMAXINFO => {
            if (w) |win| {
                const info: *win32.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
                if (win.min_size) |ms| {
                    info.ptMinTrackSize = .{
                        .x = util.logicalToPhysical(ms.width.v, win.dpi),
                        .y = util.logicalToPhysical(ms.height.v, win.dpi),
                    };
                }
                if (win.max_size) |xs| {
                    info.ptMaxTrackSize = .{
                        .x = util.logicalToPhysical(xs.width.v, win.dpi),
                        .y = util.logicalToPhysical(xs.height.v, win.dpi),
                    };
                }
            }
            return 0;
        },
        else => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

test "styleBits preserves the signed LONG semantics of Get/SetWindowLongPtrW" {
    const style: u32 = win32.WS_POPUP | win32.WS_VISIBLE;
    const bits = styleBits(style);
    try std.testing.expectEqual(@as(isize, -0x7000_0000), bits);
    try std.testing.expectEqual(@as(u32, 0x9000_0000), @as(u32, @bitCast(@as(i32, @truncate(bits)))));
}
