//! Minimal, auditable Win32 + COM bindings for the Windows backend.
//!
//! Why hand-written instead of `@cImport` / `addTranslateC`?
//! - Zig 0.17 removed `@cImport`; `addTranslateC` on `<windows.h>` costs tens of seconds on every
//!   cold CI container.
//! - Only ~120 symbols are actually needed, and every one below is named exactly as in the SDK so
//!   `grep`-based audits and diffing against MSDN stay trivial.
//!
//! Everything here is `extern "user32"` / `"kernel32"` / … so the linker resolves the DLL imports
//! directly: **no import library, no `windows.lib` shim, no `libc`**.
//!
//! The ABI declarations are inert on other OSes, so the UTF-16 and message helpers can be tested
//! on any host. Appearance, icon and taskbar bindings live in `win32_appearance.zig`.

const std = @import("std");
const builtin = @import("builtin");

// ---------------------------------------------------------------------------
// Scalar types (Windows SDK spellings, with the same width/rank)
// ---------------------------------------------------------------------------

/// `winapi` inside a Windows binary, the C convention everywhere else.
///
/// `.winapi` is a *target* calling convention: it only exists for Windows targets, so declaring it
/// unconditionally would make this file (and its allocator/conversion tests) unanalyzable on Linux
/// and on `aarch64-macos`. Every entry point below is x86-64/arm64 `extern "C"` compatible, and the
/// only consumer is the Windows backend (`windows.zig`), which is itself Windows-only at runtime.
pub const CC: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

/// A Win32 Boolean (`0` = false, nonzero = true).
pub const BOOL = i32;
/// Canonical true value for `BOOL` parameters.
pub const TRUE: BOOL = 1;
/// False value for `BOOL` parameters.
pub const FALSE: BOOL = 0;

/// Unsigned 32-bit SDK integer.
pub const UINT = u32;
/// Unsigned 32-bit SDK word.
pub const DWORD = u32;
/// Unsigned 32-bit SDK long.
pub const ULONG = u32;
/// Signed 32-bit SDK long.
pub const LONG = i32;
/// 16-bit identifier from a registered class or atom table.
pub const ATOM = u16;
/// Unsigned pointer-width window-message argument.
pub const WPARAM = usize;
/// Signed pointer-width window-message argument.
pub const LPARAM = isize;
/// Pointer-width result of a window procedure.
pub const LRESULT = isize;
/// COM success or failure code.
pub const HRESULT = i32;
/// Registry operation status code.
pub const LSTATUS = i32;

/// Module instance handle.
pub const HINSTANCE = *anyopaque;
/// Loaded module handle.
pub const HMODULE = *anyopaque;
/// Native window handle.
pub const HWND = *anyopaque;
/// Icon handle.
pub const HICON = *anyopaque;
/// Cursor handle.
pub const HCURSOR = *anyopaque;
/// GDI brush handle.
pub const HBRUSH = *anyopaque;
/// Native menu handle.
pub const HMENU = *anyopaque;
/// Registry key handle.
pub const HKEY = *anyopaque;
/// Generic kernel object handle.
pub const HANDLE = *anyopaque;
/// Device context handle.
pub const HDC = *anyopaque;
/// Global memory object handle.
pub const HGLOBAL = *anyopaque;

/// `LPCWSTR`
pub const W = [*:0]const u16;
/// `LPWSTR` (caller-owned UTF-16 buffer)
pub const WStr = [*:0]u16;

/// Registry success status.
pub const ERROR_SUCCESS: LSTATUS = 0;
/// Registry type for an ordinary string.
pub const REG_SZ: DWORD = 1;
/// Registry type for an environment-expandable string.
pub const REG_EXPAND_SZ: DWORD = 2;
/// Registry type for a 32-bit integer.
pub const REG_DWORD: DWORD = 4;
/// Access mask for reading registry values.
pub const KEY_QUERY_VALUE: DWORD = 0x0001;
/// Selects the 32-bit registry view.
pub const KEY_WOW64_32KEY: DWORD = 0x0200;
/// Selects the 64-bit registry view.
pub const KEY_WOW64_64KEY: DWORD = 0x0100;
/// Root of the current user's registry hive.
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x8000_0001);
/// Root of the machine-wide registry hive.
pub const HKEY_LOCAL_MACHINE: HKEY = @ptrFromInt(0x8000_0002);
/// Failure result from `GetFileAttributesW`.
pub const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFF_FFFF;
/// All-ones handle sentinel used for failed handle lookups.
pub const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));

/// Searches for dependencies relative to the loaded module's path.
pub const LOAD_WITH_ALTERED_SEARCH_PATH: DWORD = 0x0000_0008;
/// Looks up a module without incrementing its reference count.
pub const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: DWORD = 0x0000_0002;

// ---------------------------------------------------------------------------
// Window messages, styles & flags (only what the backend touches)
// ---------------------------------------------------------------------------

/// Window creation notification.
pub const WM_CREATE = 0x0001;
/// Window destruction notification.
pub const WM_DESTROY = 0x0002;
/// Window move notification.
pub const WM_MOVE = 0x0003;
/// Window resize or show-state notification.
pub const WM_SIZE = 0x0005;
/// Window activation change.
pub const WM_ACTIVATE = 0x0006;
/// Keyboard focus entered the window.
pub const WM_SETFOCUS = 0x0007;
/// Keyboard focus left the window.
pub const WM_KILLFOCUS = 0x0008;
/// Request to close a window.
pub const WM_CLOSE = 0x0010;
/// Request to exit the thread's message loop.
pub const WM_QUIT = 0x0012;
/// Request to paint the client area.
pub const WM_PAINT = 0x000F;
/// Request to erase the client background.
pub const WM_ERASEBKGND = 0x0014;
/// Request to select the cursor over this window.
pub const WM_SETCURSOR = 0x0020;
/// Requests tracking-size limits from the window procedure.
pub const WM_GETMINMAXINFO = 0x0024;
/// The first creation callback, carrying `CREATESTRUCTW`.
pub const WM_NCCREATE = 0x0081;
/// Final destruction callback for the HWND.
pub const WM_NCDESTROY = 0x0082;
/// Requests client-area bounds for a window frame.
pub const WM_NCCALCSIZE = 0x0083;
/// Asks which part of the window contains the cursor.
pub const WM_NCHITTEST = 0x0084;
/// Left button pressed in the non-client area.
pub const WM_NCLBUTTONDOWN = 0x00A1;
/// Notifies a window of a new DPI and suggests bounds.
pub const WM_DPICHANGED = 0x02E0;
/// Enters the system's modal move or resize loop.
pub const WM_ENTERSIZEMOVE = 0x0231;
/// Leaves the system's modal move or resize loop.
pub const WM_EXITSIZEMOVE = 0x0232;
/// Requests the desired size before applying a new DPI.
pub const WM_GETDPISCALEDSIZE = 0x02E4;

/// Base style for an overlapped window.
pub const WS_OVERLAPPED = 0x0000_0000;
/// Popup window style.
pub const WS_POPUP = 0x8000_0000;
/// Host-owned child window style.
pub const WS_CHILD = 0x4000_0000;
/// Starts or marks a window as minimized.
pub const WS_MINIMIZE = 0x2000_0000;
/// Marks the window as visible.
pub const WS_VISIBLE = 0x1000_0000;
/// Disables input for the window.
pub const WS_DISABLED = 0x0800_0000;
/// Clips drawing to avoid overlapping sibling HWNDs.
pub const WS_CLIPSIBLINGS = 0x0400_0000;
/// Excludes child HWNDs from the parent's paint region.
pub const WS_CLIPCHILDREN = 0x0200_0000;
/// Starts or marks a window as maximized.
pub const WS_MAXIMIZE = 0x0100_0000;
/// Shows the title bar and its border.
pub const WS_CAPTION = 0x00C0_0000;
/// Gives the window a thin border.
pub const WS_BORDER = 0x0080_0000;
/// Provides a system menu on the title bar.
pub const WS_SYSMENU = 0x0008_0000;
/// Gives the window a resizable frame.
pub const WS_THICKFRAME = 0x0004_0000;
/// Adds a minimize button.
pub const WS_MINIMIZEBOX = 0x0002_0000;
/// Adds a maximize button.
pub const WS_MAXIMIZEBOX = 0x0001_0000;

/// Keeps the window above non-topmost windows.
pub const WS_EX_TOPMOST = 0x0000_0008;
/// Paints after sibling windows; used with a layered style for click-through.
pub const WS_EX_TRANSPARENT = 0x0000_0020;
/// Forces a visible toplevel into the taskbar.
pub const WS_EX_APPWINDOW = 0x0004_0000;
/// Enables layered-window compositing.
pub const WS_EX_LAYERED = 0x0008_0000;
/// Suppresses the compositor's redirection surface.
pub const WS_EX_NOREDIRECTIONBITMAP = 0x0020_0000;

/// Standard decorated and resizable toplevel style.
pub const WS_OVERLAPPEDWINDOW = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
/// Popup style with a border and system menu.
pub const WS_POPUPWINDOW = WS_POPUP | WS_BORDER | WS_SYSMENU;

/// Hides the window.
pub const SW_HIDE = 0;
/// Shows and activates the window at its restored size.
pub const SW_SHOWNORMAL = 1;
/// Activates the window and shows it minimized.
pub const SW_SHOWMINIMIZED = 2;
/// Shows the window maximized.
pub const SW_MAXIMIZE = 3;
/// Shows the window in its current size and position.
pub const SW_SHOW = 5;
/// Minimizes the window and activates the next one.
pub const SW_MINIMIZE = 6;
/// Shows the restored window and activates it.
pub const SW_RESTORE = 9;

/// Index of the regular window style bits.
pub const GWL_STYLE: i32 = -16;
/// Index of the extended window style bits.
pub const GWL_EXSTYLE: i32 = -20;
/// Index of the caller-owned pointer-sized window data.
pub const GWLP_USERDATA: i32 = -21;
/// Index of the window procedure pointer.
pub const GWLP_WNDPROC: i32 = -4;

/// `HWND_TOP` is the null handle (`0`), which Zig's non-optional pointers cannot express.
pub const HWND_TOP: ?HWND = null;
/// Z-order marker for the topmost band.
pub const HWND_TOPMOST: HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
/// Removes the window from the topmost band.
pub const HWND_NOTOPMOST: HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));

/// Z-order marker for the bottom of the window stack.
pub const HWND_BOTTOM: HWND = @ptrFromInt(1);
/// Uses the tool-window presentation, omitting the taskbar button.
pub const WS_EX_TOOLWINDOW: DWORD = 0x0000_0080;
/// Removes window display-affinity restrictions.
pub const WDA_NONE: DWORD = 0x0000_0000;
/// Excludes the window from capture on supported Windows versions.
pub const WDA_EXCLUDEFROMCAPTURE: DWORD = 0x0000_0011;

/// Preserves the current window size.
pub const SWP_NOSIZE = 0x0001;
/// Preserves the current window position.
pub const SWP_NOMOVE = 0x0002;
/// Preserves the current z-order position.
pub const SWP_NOZORDER = 0x0004;
/// Does not focus the window when moving or resizing it.
pub const SWP_NOACTIVATE = 0x0010;
/// Recomputes the non-client frame even without a size change.
pub const SWP_FRAMECHANGED = 0x0020;
/// Shows the window as part of `SetWindowPos`.
pub const SWP_SHOWWINDOW = 0x0040;

/// Peeks at a message but leaves it in the queue.
pub const PM_NOREMOVE = 0x0000;
/// Consumes the peeked message.
pub const PM_REMOVE = 0x0001;
/// Wait mask covering all message-queue input categories.
pub const QS_ALLINPUT = 0x04FF;
/// Wakes for queued input even when previously observed.
pub const MWMO_INPUTAVAILABLE = 0x0004;
/// First signaled object in a wait result.
pub const WAIT_OBJECT_0 = 0;
/// The wait expired before any object was signaled.
pub const WAIT_TIMEOUT = 258;
/// Never time out when passed to wait APIs such as `MsgWaitForMultipleObjectsEx`.
pub const INFINITE: DWORD = 0xFFFF_FFFF;

/// Redraws the entire window after a height change.
pub const CS_VREDRAW = 0x0001;
/// Redraws the entire window after a width change.
pub const CS_HREDRAW = 0x0002;
/// Gives each window in the class its own device context.
pub const CS_OWNDC = 0x0020;

/// Lets Win32 choose the initial position or size.
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x8000_0000));
/// Primary monitor width in pixels.
pub const SM_CXSCREEN = 0;
/// Primary monitor height in pixels.
pub const SM_CYSCREEN = 1;

/// Hit-test result for the client area.
pub const HTCLIENT = 1;
/// Hit-test result for the title bar.
pub const HTCAPTION = 2;

/// `DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2`
pub const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: isize = -4;
/// `PROCESS_PER_MONITOR_DPI_AWARE`
pub const PROCESS_PER_MONITOR_DPI_AWARE: u32 = 2;

/// Initializes COM for a single-threaded apartment.
pub const COINIT_APARTMENTTHREADED: u32 = 0x2;
/// Disables legacy OLE 1.0 DDE in this apartment.
pub const COINIT_DISABLE_OLE1DDE: u32 = 0x4;
/// COM was already initialized with an incompatible apartment model.
pub const RPC_E_CHANGED_MODE: HRESULT = @bitCast(@as(u32, 0x8001_0106));

// ---------------------------------------------------------------------------
// Structs
// ---------------------------------------------------------------------------

/// A native point in the coordinate space defined by the API.
pub const POINT = extern struct {
    x: i32 = 0,
    y: i32 = 0,
};

/// A native rectangle described by its four edges.
pub const RECT = extern struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    /// Returns the horizontal span of the rectangle.
    pub inline fn width(self: RECT) i32 {
        return self.right - self.left;
    }

    /// Returns the vertical span of the rectangle.
    pub inline fn height(self: RECT) i32 {
        return self.bottom - self.top;
    }
};

/// Native extent with width and height.
pub const SIZE = extern struct {
    cx: i32 = 0,
    cy: i32 = 0,
};

/// A message retrieved from a Win32 thread queue.
pub const MSG = extern struct {
    hwnd: ?HWND = null,
    message: UINT = 0,
    wParam: WPARAM = 0,
    lParam: LPARAM = 0,
    time: DWORD = 0,
    pt: POINT = .{},
    /// `DWORD lPrivate` only exists under `#ifdef _MAC`; the SDK layout on x64/arm64 is 8 bytes
    /// *shorter*, but Windows zero-fills the caller's struct only up to `sizeof(MSG)`. Declaring
    /// the field keeps our struct >= the SDK's, which is the safe direction.
    lPrivate: DWORD = 0,
};

/// `CREATESTRUCTW` — read-only in `WM_NCCREATE`; `lpCreateParams` is the `*WinWindow` passed to
/// `CreateWindowExW`.
pub const CREATESTRUCTW = extern struct {
    lpCreateParams: ?*anyopaque = null,
    hInstance: ?HINSTANCE = null,
    hMenu: ?HMENU = null,
    hwndParent: ?HWND = null,
    cy: i32 = 0,
    cx: i32 = 0,
    y: i32 = 0,
    x: i32 = 0,
    style: LONG = 0,
    lpszName: ?W = null,
    lpszClass: ?W = null,
    dwExStyle: DWORD = 0,
};

/// Size and tracking limits passed to `WM_GETMINMAXINFO`.
pub const MINMAXINFO = extern struct {
    ptReserved: POINT = .{},
    ptMaxSize: POINT = .{},
    ptMaxPosition: POINT = .{},
    ptMinTrackSize: POINT = .{},
    ptMaxTrackSize: POINT = .{},
};

/// Unicode window class description.
pub const WNDCLASSEXW = extern struct {
    cbSize: UINT = @sizeOf(WNDCLASSEXW),
    style: UINT = 0,
    lpfnWndProc: ?*const fn (HWND, UINT, WPARAM, LPARAM) callconv(CC) LRESULT = null,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?HINSTANCE = null,
    hIcon: ?HICON = null,
    hCursor: ?HCURSOR = null,
    hbrBackground: ?HBRUSH = null,
    lpszMenuName: ?W = null,
    lpszClassName: ?W = null,
    hIconSm: ?HICON = null,
};

/// Native architecture, page and processor information.
pub const SYSTEM_INFO = extern struct {
    processor_architecture: u16,
    reserved: u16,
    page_size: DWORD,
    minimum_application_address: *anyopaque,
    maximum_application_address: *anyopaque,
    active_processor_mask: usize,
    number_of_processors: DWORD,
    processor_type: DWORD,
    allocation_granularity: DWORD,
    processor_level: u16,
    processor_revision: u16,
};

// ---------------------------------------------------------------------------
// user32.dll
// ---------------------------------------------------------------------------

/// Registers a Unicode window class.
pub extern "user32" fn RegisterClassExW(cls: *const WNDCLASSEXW) callconv(CC) ATOM;
/// Releases a registered window class.
pub extern "user32" fn UnregisterClassW(name: W, instance: ?HINSTANCE) callconv(CC) BOOL;
/// Creates an HWND from a class, style, geometry, and optional parent.
pub extern "user32" fn CreateWindowExW(
    ex_style: DWORD,
    class_name: W,
    window_name: W,
    style: DWORD,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    parent: ?HWND,
    menu: ?HMENU,
    instance: ?HINSTANCE,
    param: ?*anyopaque,
) callconv(CC) ?HWND;
/// Destroys an HWND and sends its destruction messages.
pub extern "user32" fn DestroyWindow(hwnd: HWND) callconv(CC) BOOL;
/// Applies default handling for an unhandled window message.
pub extern "user32" fn DefWindowProcW(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CC) LRESULT;
/// Changes an HWND's show state.
pub extern "user32" fn ShowWindow(hwnd: HWND, cmd: i32) callconv(CC) BOOL;
/// Paints the invalid region without waiting for the next queued message.
pub extern "user32" fn UpdateWindow(hwnd: HWND) callconv(CC) BOOL;
/// Reports whether the window and its ancestors are marked visible.
pub extern "user32" fn IsWindowVisible(hwnd: HWND) callconv(CC) BOOL;
/// Enables or disables keyboard and mouse input to the window.
pub extern "user32" fn EnableWindow(hwnd: HWND, enable: BOOL) callconv(CC) BOOL;
/// Controls how the window appears in screen captures.
pub extern "user32" fn SetWindowDisplayAffinity(hwnd: HWND, affinity: DWORD) callconv(CC) BOOL;
/// Changes a window's caption or control text.
pub extern "user32" fn SetWindowTextW(hwnd: HWND, text: W) callconv(CC) BOOL;
/// Copies the caption or control text into a caller buffer.
pub extern "user32" fn GetWindowTextW(hwnd: HWND, buf: [*]u16, max: i32) callconv(CC) i32;
/// Reads a style or pointer-width value attached to the HWND.
pub extern "user32" fn GetWindowLongPtrW(hwnd: HWND, index: i32) callconv(CC) isize;
/// Replaces a style or pointer-width value attached to the HWND.
pub extern "user32" fn SetWindowLongPtrW(hwnd: HWND, index: i32, value: isize) callconv(CC) isize;
/// Updates a window's size, position, or z-order.
pub extern "user32" fn SetWindowPos(
    hwnd: HWND,
    insert_after: ?HWND,
    x: i32,
    y: i32,
    cx: i32,
    cy: i32,
    flags: UINT,
) callconv(CC) BOOL;
/// Writes the client rectangle in local coordinates.
pub extern "user32" fn GetClientRect(hwnd: HWND, out: *RECT) callconv(CC) BOOL;
/// Writes the outer window rectangle in screen coordinates.
pub extern "user32" fn GetWindowRect(hwnd: HWND, out: *RECT) callconv(CC) BOOL;
/// Adds non-client frame extents to a requested client rectangle.
pub extern "user32" fn AdjustWindowRectEx(out: *RECT, style: DWORD, menu: BOOL, ex_style: DWORD) callconv(CC) BOOL;
/// Returns the window's effective DPI.
pub extern "user32" fn GetDpiForWindow(hwnd: HWND) callconv(CC) UINT;
/// Sets the process-default DPI awareness mode.
pub extern "user32" fn SetProcessDpiAwarenessContext(ctx: isize) callconv(CC) BOOL;
/// Returns a system metric or setting by index.
pub extern "user32" fn GetSystemMetrics(index: i32) callconv(CC) i32;
/// Gives keyboard focus to a window on the input queue.
pub extern "user32" fn SetFocus(hwnd: HWND) callconv(CC) ?HWND;
/// Brings the window to the foreground and activates it.
pub extern "user32" fn SetForegroundWindow(hwnd: HWND) callconv(CC) BOOL;
/// Returns the current foreground HWND, if any.
pub extern "user32" fn GetForegroundWindow() callconv(CC) ?HWND;
/// Releases the thread's mouse capture.
pub extern "user32" fn ReleaseCapture() callconv(CC) BOOL;
/// Directs mouse input to the specified HWND.
pub extern "user32" fn SetCapture(hwnd: HWND) callconv(CC) ?HWND;
/// Sends a synchronous message to a window procedure.
pub extern "user32" fn SendMessageW(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CC) LRESULT;
/// Queues a message for a window without waiting for a reply.
pub extern "user32" fn PostMessageW(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(CC) BOOL;
/// Queues `WM_QUIT` with the supplied exit code.
pub extern "user32" fn PostQuitMessage(exit_code: i32) callconv(CC) void;
/// Checks the queue without blocking.
pub extern "user32" fn PeekMessageW(msg: *MSG, hwnd: ?HWND, min: UINT, max: UINT, remove: UINT) callconv(CC) BOOL;
/// Waits for and retrieves a message from the thread queue.
pub extern "user32" fn GetMessageW(msg: *MSG, hwnd: ?HWND, min: UINT, max: UINT) callconv(CC) BOOL;
/// Converts virtual-key messages into character messages.
pub extern "user32" fn TranslateMessage(msg: *const MSG) callconv(CC) BOOL;
/// Sends a retrieved message to its window procedure.
pub extern "user32" fn DispatchMessageW(msg: *const MSG) callconv(CC) LRESULT;
/// Waits for handles or message-queue input.
pub extern "user32" fn MsgWaitForMultipleObjectsEx(
    count: DWORD,
    handles: *const HANDLE,
    milliseconds: DWORD,
    wake_mask: DWORD,
    flags: DWORD,
) callconv(CC) DWORD;
/// Displays a modal message box.
pub extern "user32" fn MessageBoxW(hwnd: ?HWND, text: W, caption: W, kind: UINT) callconv(CC) i32;
/// Marks an area of the client region for repaint.
pub extern "user32" fn InvalidateRect(hwnd: HWND, rect: ?*const RECT, erase: BOOL) callconv(CC) BOOL;

// ---------------------------------------------------------------------------
// kernel32.dll
// ---------------------------------------------------------------------------

/// Finds a module already loaded in this process.
pub extern "kernel32" fn GetModuleHandleW(name: ?W) callconv(CC) ?HMODULE;
/// Finds a loaded module with explicit reference-count flags.
pub extern "kernel32" fn GetModuleHandleExW(flags: DWORD, name: ?W, out: *?HMODULE) callconv(CC) BOOL;
/// Returns the calling thread's last Win32 error code.
pub extern "kernel32" fn GetLastError() callconv(CC) DWORD;
/// Loads a module with the specified search flags.
pub extern "kernel32" fn LoadLibraryExW(path: W, file: ?HANDLE, flags: DWORD) callconv(CC) ?HMODULE;
/// Releases a loaded module reference.
pub extern "kernel32" fn FreeLibrary(module: HMODULE) callconv(CC) BOOL;
/// Looks up an exported entry point by name.
pub extern "kernel32" fn GetProcAddress(module: HMODULE, name: [*:0]const u8) callconv(CC) ?*const anyopaque;
/// Creates a manual- or auto-reset event object.
pub extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: BOOL, initial_state: BOOL, name: ?W) callconv(CC) ?HANDLE;
/// Signals an event object.
pub extern "kernel32" fn SetEvent(event: HANDLE) callconv(CC) BOOL;
/// Clears an event object's signaled state.
pub extern "kernel32" fn ResetEvent(event: HANDLE) callconv(CC) BOOL;
/// Releases a kernel object handle.
pub extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(CC) BOOL;
/// Copies a process environment variable into a UTF-16 buffer.
pub extern "kernel32" fn GetEnvironmentVariableW(name: W, buf: [*]u16, size: DWORD) callconv(CC) DWORD;
/// Returns filesystem attributes for a Unicode path.
pub extern "kernel32" fn GetFileAttributesW(path: W) callconv(CC) DWORD;
/// Returns the calling thread's numeric id.
pub extern "kernel32" fn GetCurrentThreadId() callconv(CC) DWORD;
/// Suspends the calling thread for an interval in milliseconds.
pub extern "kernel32" fn Sleep(ms: DWORD) callconv(CC) void;
/// Returns milliseconds elapsed since system startup.
pub extern "kernel32" fn GetTickCount64() callconv(CC) u64;
/// Writes basic processor and virtual-memory information.
pub extern "kernel32" fn GetSystemInfo(out: *SYSTEM_INFO) callconv(CC) void;

/// Initializes COM on the calling thread.
pub extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, co_init: u32) callconv(CC) HRESULT;
/// Balances a successful COM initialization on the current thread.
pub extern "ole32" fn CoUninitialize() callconv(CC) void;
/// Releases a buffer allocated by the COM task allocator.
pub extern "ole32" fn CoTaskMemFree(mem: ?*anyopaque) callconv(CC) void;

/// `SHCreateMemStream` builds a COM `IStream` over a byte buffer — used for WebView2 response
/// bodies so Zig never has to implement `IStream` by hand.
pub extern "shlwapi" fn SHCreateMemStream(init: ?[*]const u8, cb_init: u32) callconv(CC) ?*anyopaque;

// ---------------------------------------------------------------------------
// advapi32.dll (registry: WebView2 runtime discovery)
// ---------------------------------------------------------------------------

/// Opens a registry key with the requested access mask.
pub extern "advapi32" fn RegOpenKeyExW(
    key: HKEY,
    sub_key: W,
    options: DWORD,
    sam: DWORD,
    out: *?HKEY,
) callconv(CC) LSTATUS;
/// Reads the type and bytes of a registry value.
pub extern "advapi32" fn RegQueryValueExW(
    key: HKEY,
    value_name: W,
    reserved: ?*DWORD,
    kind: *DWORD,
    data: ?[*]u8,
    size: *DWORD,
) callconv(CC) LSTATUS;
/// Releases an open registry key handle.
pub extern "advapi32" fn RegCloseKey(key: HKEY) callconv(CC) LSTATUS;

// ---------------------------------------------------------------------------
// COM `IStream` (only `Read` + `Release` are ever called; the rest keep the ABI layout)
// ---------------------------------------------------------------------------

/// Signed COM status returned by the stream methods.
pub const HResult = i32;

/// Stream method is not implemented (`E_NOTIMPL`).
pub const E_NOTIMPL: HResult = @bitCast(@as(u32, 0x80004001));
/// Invalid function or seek origin/offset (`STG_E_INVALIDFUNCTION`).
pub const STG_E_INVALIDFUNCTION: HResult = @bitCast(@as(u32, 0x80030001));
/// Null or invalid pointer passed to storage method (`STG_E_INVALIDPOINTER`).
pub const STG_E_INVALIDPOINTER: HResult = @bitCast(@as(u32, 0x80030009));
/// `STGTY_STREAM` value for `STATSTG.type`.
pub const STGTY_STREAM: u32 = 2;

/// Windows SDK `FILETIME` (two `u32` words with 4-byte alignment, matching `<minwindef.h>`).
pub const FILETIME = extern struct {
    low: u32 = 0,
    high: u32 = 0,
};

/// Windows SDK `STATSTG` (`<objidl.h>`) layout returned by `IStream::Stat`.
pub const STATSTG = extern struct {
    pwcsName: ?[*:0]u16 = null,
    type: u32 = 0,
    cbSize: u64 = 0,
    mtime: FILETIME = .{},
    ctime: FILETIME = .{},
    atime: FILETIME = .{},
    grfMode: u32 = 0,
    grfLocksSupported: u32 = 0,
    clsid: extern struct {
        d1: u32 = 0,
        d2: u16 = 0,
        d3: u16 = 0,
        d4: [8]u8 = @splat(0),
    } = .{},
    grfStateBits: u32 = 0,
    reserved: u32 = 0,
};

/// COM stream layout used for WebView2 request and response bodies.
pub const IStream = extern struct {
    vtable: *const VTable,

    /// ABI-ordered `IStream` methods; only `Read` and `Release` are used here.
    pub const VTable = extern struct {
        QueryInterface: ?*const anyopaque,
        AddRef: ?*const anyopaque,
        Release: *const fn (*IStream) callconv(CC) u32,
        Read: *const fn (*IStream, buffer: [*]u8, to_read: u32, read: ?*u32) callconv(CC) HResult,
        Write: ?*const anyopaque,
        Seek: ?*const anyopaque,
        SetSize: ?*const anyopaque,
        CopyTo: ?*const anyopaque,
        Commit: ?*const anyopaque,
        Revert: ?*const anyopaque,
        LockRegion: ?*const anyopaque,
        UnlockRegion: ?*const anyopaque,
        Stat: ?*const anyopaque,
        Clone: ?*const anyopaque,
    };
};

comptime {
    // IUnknown(3) + Read/Write/Seek/SetSize/CopyTo/Commit/Revert/LockRegion/UnlockRegion/Stat/Clone
    std.debug.assert(@sizeOf(IStream.VTable) == 14 * @sizeOf(*anyopaque));
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(STATSTG) == 80);
        std.debug.assert(@offsetOf(STATSTG, "cbSize") == 16);
    }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Extracts the low 16 bits of a packed message argument.
pub inline fn loword(value: LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(value)));
}

/// Extracts bits 16–31 of a packed message argument.
pub inline fn hiword(value: LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(value)) >> 16);
}

/// Packs two 16-bit halves into an unsigned message value.
pub inline fn makeIntAtom(lo: u16, hi: u16) WPARAM {
    return (@as(usize, hi) << 16) | lo;
}

/// Converts a UTF-8 slice into a NUL-terminated UTF-16 buffer owned by `allocator`.
///
/// The buffer is allocated with the **exact** UTF-16 length (`calcUtf16LeLen`) rather than an
/// upper bound: `Allocator.free` derives the byte count from `slice.len`, so returning a
/// shorter-than-allocated sub-slice would make every `free` corrupt the allocator's metadata
/// (that was the `free of invalid memory` panic on the Windows runner).
pub fn toWide(allocator: std.mem.Allocator, utf8: []const u8) error{ OutOfMemory, InvalidUtf8 }![:0]u16 {
    const len = std.unicode.calcUtf16LeLen(utf8) catch return error.InvalidUtf8;
    const buf = try allocator.allocSentinel(u16, len, 0);
    errdefer allocator.free(buf);
    _ = std.unicode.utf8ToUtf16Le(buf, utf8) catch {
        // `calcUtf16LeLen` already validated the input; this is unreachable in practice.
        return error.InvalidUtf8;
    };
    return buf;
}

/// Frees a COM-owned `LPWSTR`. Kept behind an OS check so the UTF-16 conversion helpers above stay
/// linkable (and testable) on hosts that have no `ole32.dll`.
fn freeWideString(wide: [*:0]const u16) void {
    if (builtin.os.tag == .windows) {
        CoTaskMemFree(@ptrCast(@constCast(wide)));
    }
}

/// Converts a NUL-terminated UTF-16 string into UTF-8 (allocated). Frees `wide` via CoTaskMem if
/// `free_wide` is set (WebView2 getters hand back CoTaskMem strings).
pub fn fromWide(
    allocator: std.mem.Allocator,
    wide: [*:0]const u16,
    free_wide: bool,
) error{ OutOfMemory, InvalidUtf16 }![]u8 {
    defer if (free_wide) freeWideString(wide);
    const units = std.mem.span(wide);
    return std.unicode.utf16LeToUtf8Alloc(allocator, units) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidUtf16,
    };
}

test "toWide / fromWide round-trip ASCII, BMP and astral code points" {
    const a = std.testing.allocator;
    const cases = [_][]const u8{ "hello", "Z-Ts ウィンドウ", "emoji 🚀 ok", "" };
    for (cases) |case| {
        const wide = try toWide(a, case);
        defer a.free(wide);
        const back = try fromWide(a, wide.ptr, false);
        defer a.free(back);
        try std.testing.expectEqualStrings(case, back);
    }
}

test "toWide rejects invalid UTF-8 instead of writing a truncated string" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidUtf8, toWide(a, "\xff\xfe"));
}

test "loword / hiword split the packed WM_DPICHANGED coordinates" {
    const value: LPARAM = @bitCast((@as(usize, 192) << 16) | @as(usize, 144));
    try std.testing.expectEqual(@as(u16, 144), loword(value));
    try std.testing.expectEqual(@as(u16, 192), hiword(value));
}
