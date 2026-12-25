//! Native Windows Backend — `Win32` window + Direct WebView2.
//!
//! Pure Zig, **no C / C++ / Rust, no `@cImport`, no `WebView2Loader.dll`**: the runtime is located
//! and driven through [`webview2_loader.zig`](webview2_loader.zig) plus the hand-generated COM
//! vtables in [`webview2_com.zig`](webview2_com.zig). It mirrors [`linux.zig`](linux.zig) and
//! [`macos.zig`](macos.zig) one-for-one, so `zts_core.Host`, `zts_tauri.ProtocolRouter`,
//! `DesktopRuntime` and `examples/counter` need **zero** Windows-specific code.
//!
//! Architecture & safety guarantees:
//! 1. **Step-driven STA message pump**: `step(.blocking)` waits on an auto-reset event with
//!    `MsgWaitForMultipleObjectsEx` (`INFINITE`) and then drains `PeekMessage` — callers keep their
//!    `defer` scopes and 60/120 fps `.poll` loops work unchanged. `wakeup()` = `SetEvent`.
//! 2. **Async window creation**: `createWindow()` returns a `WindowId` immediately; the WebView2
//!    controller completes inside a later `step()` and *then* applies queued init scripts and
//!    navigates, so no Zig code ever blocks the STA.
//! 3. **`ICoreWebView2Deferral` isolation**: the raw COM pointers live in a main-thread-only table
//!    and Zig only ever sees `(window_id, RequestId)` + bytes — Architectural Invariant #4 from
//!     holds on Windows exactly as it does on GTK / WKWebView.
//! 4. **No custom scheme API needed**: `tauri://localhost/…` is rewritten to
//!    `http://tauri.localhost/…` (see [`windows_util.toWebView2Url`](windows_util.zig)) and served
//!    through `WebResourceRequested`, the same workaround wry/Tauri ship.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const foundation = @import("zts_foundation");
const types = @import("types.zig");
const pending_mod = @import("pending.zig");
const win32 = @import("win32.zig");
const appearance = @import("win32_appearance.zig");
const com = @import("webview2_com.zig");
const loader = @import("webview2_loader.zig");

const window = @import("windows_window.zig");
const extras = @import("windows_window_extras.zig");
const webview2 = @import("windows_webview2.zig");
const scheme = @import("windows_scheme.zig");
const capture = @import("windows_capture.zig");

/// Win32 DPI, URL, and runtime-path utilities.
pub const util = @import("windows_util.zig");

/// How long `init()` waits for the WebView2 environment.
const startup_timeout_ms: u32 = 15_000;

/// Win32 + Direct `WebView2` backend. The COM vtables are declared by hand
/// (`webview2_com.zig`) and the runtime is found through the registry, so no
/// `WebView2Loader.dll` ships with the app.
pub const WindowsWebView2Backend = struct {
    /// Allocator for windows, handlers and pending tables.
    allocator: Allocator,
    /// IO reactor behind the wakeup event reuse.
    io: Io,

    /// Loaded `WebView2Loader.dll` entry points.
    runtime: loader.Runtime,
    /// Whether `CoInitializeEx` was called on this thread by `init()`.
    com_initialized: bool = false,
    /// Registered window class atom (`0` before `init()`).
    class_atom: win32.ATOM = 0,
    /// Generated window class name; must outlive every window.
    class_name: []u8 = &.{},
    /// Auto-reset event `step(.blocking)` waits on.
    wakeup_event: win32.HANDLE,
    /// Thread id of the STA thread that initialized this backend.
    sta_thread_id: win32.DWORD = 0,

    /// Shared WebView2 environment (one per process), or `null` until created.
    env: ?*com.ICoreWebView2Environment = null,
    /// Set when environment creation failed, so it is not retried every window.
    env_failed: bool = false,
    /// Cached `ITaskbarList3` instance for progress/badge updates.
    taskbar_list: ?*appearance.ITaskbarList3 = null,
    /// Set when `ITaskbarList3` creation/initialization failed so it is not retried per call.
    taskbar_list_failed: bool = false,

    /// Live windows, keyed by handle.
    windows: foundation.HandlePool(*window.WinWindow, .window) = .empty,
    /// Running `AddWebResourceRequestedFilter` slots; they must stay alive.
    scheme_slots: std.ArrayList(*scheme.SchemeSlot) = .empty,
    /// Scheme requests waiting for `completeRequest`.
    pending: pending_mod.PendingTable(scheme.PendingToken) = .{},
    /// Replies queued from worker threads, drained by `step()`.
    completions: pending_mod.CompletionQueue,
    /// Callbacks postponed until the message loop is pumping.
    deferred: std.AutoHashMapUnmanaged(u64, scheme.Deferred) = .empty,
    /// Counter behind COM event tokens, so `RemoveHandler` can find them.
    next_token: u64 = 1,
    /// Allocated COM event handlers (`*webview2.Handler`), reaped when refcount hits zero or at `deinit()`.
    handlers: std.ArrayList(*webview2.Handler) = .empty,

    /// Receiver for page `postMessage`, if registered.
    message_handler: ?types.MessageHandler = null,
    /// OS-originated window-state changes (see `WindowStateHandler`).
    state_handler: ?types.WindowStateHandler = null,
    /// Window-closed notification, if registered.
    close_handler: ?types.CloseHandler = null,

    /// Screenshot slots: pending renders and finished images not yet collected.
    captures: std.ArrayList(*capture.CaptureSlot) = .empty,

    /// Set by `requestQuit()`.
    quit: std.atomic.Value(bool) = .init(false),
    /// Whether any window was ever created (a zero-window app must not exit at once).
    had_windows: bool = false,
    /// Set while `deinit()` runs, so callbacks stop touching torn-down state.
    shutting_down: std.atomic.Value(bool) = .init(false),
    /// How many environment preflights ran (tests assert it is not repeated).
    preflight_count: u64 = 0,

    // -- lifecycle ---------------------------------------------------------

    /// Registers the window class, loads the loader DLL and creates the shared environment.
    pub fn init(allocator: Allocator, io: Io) types.WebviewError!*WindowsWebView2Backend {
        _ = win32.SetProcessDpiAwarenessContext(win32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

        // WebView2 requires an STA. `RPC_E_CHANGED_MODE` means the caller already initialized an MTA
        // (e.g. inside another library) and the browser can never be hosted — fail loudly instead.
        const hr = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED | win32.COINIT_DISABLE_OLE1DDE);
        if (hr == win32.RPC_E_CHANGED_MODE) return error.PlatformFailure;
        const com_initialized = !com.failed(hr);

        const runtime = loader.load(allocator) catch |err| {
            if (com_initialized) win32.CoUninitialize();
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                // No Evergreen runtime / no `EmbeddedBrowserWebView.dll` → same code as a headless
                // Linux box without a display, so `Engine.init(.native)` degrades identically.
                error.RuntimeNotFound => error.DisplayUnavailable,
                else => error.PlatformFailure,
            };
        };

        const event = win32.CreateEventW(null, win32.FALSE, win32.FALSE, null) orelse {
            var rt = runtime;
            rt.deinit(allocator);
            if (com_initialized) win32.CoUninitialize();
            return error.PlatformFailure;
        };

        const self = allocator.create(WindowsWebView2Backend) catch {
            var rt = runtime;
            rt.deinit(allocator);
            _ = win32.CloseHandle(event);
            if (com_initialized) win32.CoUninitialize();
            return error.OutOfMemory;
        };
        self.* = .{
            .allocator = allocator,
            .io = io,
            .runtime = runtime,
            .com_initialized = com_initialized,
            .wakeup_event = event,
            .sta_thread_id = win32.GetCurrentThreadId(),
            .completions = pending_mod.CompletionQueue.init(allocator, io),
        };
        errdefer self.deinit();

        try window.registerWindowClass(self);
        try self.startEnvironment();
        return self;
    }

    /// Creates the WebView2 environment and pumps the STA queue until the callback lands.
    fn startEnvironment(self: *WindowsWebView2Backend) types.WebviewError!void {
        const handler = try webview2.newHandler(self, .environment_ready, 0);

        const runtime_type: i32 = if (self.runtime.fixed) loader.RUNTIME_TYPE_FIXED else loader.RUNTIME_TYPE_INSTALLED;
        const hr = self.runtime.create(
            win32.TRUE, // `fromClientDll` — the lite loader is linked in-process
            runtime_type,
            null, // default user-data folder (`<exe>.WebView2`)
            null,
            @ptrCast(handler),
        );
        webview2.releaseHandler(handler);
        if (com.failed(hr)) return error.PlatformFailure;

        if (!self.waitForEnvironment()) {
            if (self.env) |env| {
                _ = env.vtable.Release(env);
                self.env = null;
            }
            return if (self.env_failed) error.PlatformFailure else error.DisplayUnavailable;
        }
    }

    fn waitForEnvironment(self: *WindowsWebView2Backend) bool {
        const deadline = win32.GetTickCount64() + startup_timeout_ms;
        while (true) {
            self.pumpMessages();
            if (self.env != null) return true;
            if (self.env_failed) return false;
            const now = win32.GetTickCount64();
            if (now >= deadline) return false;
            const slice_ms: win32.DWORD = @intCast(@min(deadline - now, 50));
            _ = win32.MsgWaitForMultipleObjectsEx(1, &self.wakeup_event, slice_ms, win32.QS_ALLINPUT, win32.MWMO_INPUTAVAILABLE);
        }
    }

    /// Destroys the windows, drops COM references and unregisters the class.
    pub fn deinit(self: *WindowsWebView2Backend) void {
        self.shutting_down.store(true, .release);
        self.message_handler = null;
        self.state_handler = null;
        self.close_handler = null;

        // 1. Cancel in-flight requests; every deferral is completed so WebView2 is never left hanging.
        self.pending.deinitWith(self.allocator, scheme.cancelToken);
        scheme.clearDeferred(self);
        self.completions.deinit();

        // 2. Close every controller (releases the browser process for this HWND) before the windows die.
        var it = self.windows.iterator();
        while (it.next()) |slot| webview2.destroyWebView(self, slot.value_ptr.*);
        self.pumpMessages();

        // 3. Destroy the remaining native windows, detaching the user-data pointer first so
        //    `wndProc` cannot re-enter `finalizeWindow` for a record that is already freed.
        while (true) {
            var wit = self.windows.iterator();
            const first = wit.next() orelse break;
            const w = first.value_ptr.*;
            w.finalized = true;
            _ = win32.SetWindowLongPtrW(w.hwnd, win32.GWLP_USERDATA, 0);
            _ = win32.DestroyWindow(w.hwnd);
            _ = self.windows.release(first.handle) catch {};
            window.freeWindow(self.allocator, w);
        }
        self.windows.deinit(self.allocator);
        self.pumpMessages();

        // 3b. Screenshots: any handler that has not fired by now can never be observed, so the
        //     slot (stream included) is released here instead of leaking until process exit.
        capture.clearCaptures(self);

        // 3c. Release cached COM objects and pump before freeing scheme slots and handlers.
        extras.releaseTaskbarList(self);
        if (self.env) |env| {
            _ = env.vtable.Release(env);
            self.env = null;
        }
        self.pumpMessages();

        for (self.scheme_slots.items) |slot| {
            self.allocator.free(slot.scheme);
            self.allocator.destroy(slot);
        }
        self.scheme_slots.deinit(self.allocator);

        for (self.handlers.items) |h| self.allocator.destroy(h);
        self.handlers.deinit(self.allocator);

        if (self.class_name.len > 0) {
            if (win32.toWide(self.allocator, self.class_name) catch null) |z| {
                _ = win32.UnregisterClassW(z.ptr, win32.GetModuleHandleW(null));
                self.allocator.free(z);
            }
            self.allocator.free(self.class_name);
            self.class_name = &.{};
        }

        _ = win32.CloseHandle(self.wakeup_event);
        self.runtime.deinit(self.allocator);
        if (self.com_initialized) win32.CoUninitialize();

        const allocator = self.allocator;
        allocator.destroy(self);
    }

    // -- helpers -----------------------------------------------------------

    fn pumpMessages(self: *WindowsWebView2Backend) void {
        var msg: win32.MSG = .{};
        while (win32.PeekMessageW(&msg, null, 0, 0, win32.PM_REMOVE) != 0) {
            if (msg.message == win32.WM_QUIT) {
                self.quit.store(true, .release);
                return;
            }
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        }
    }

    /// Pumps messages; `.blocking` waits on the wakeup event.
    pub fn step(self: *WindowsWebView2Backend, mode: types.StepMode) bool {
        scheme.drainCompletions(self);
        if (self.quit.load(.acquire)) return false;

        if (mode == .blocking) {
            _ = win32.MsgWaitForMultipleObjectsEx(1, &self.wakeup_event, win32.INFINITE, win32.QS_ALLINPUT, win32.MWMO_INPUTAVAILABLE);
        }
        self.pumpMessages();
        scheme.drainCompletions(self);

        if (self.quit.load(.acquire)) return false;
        if (self.had_windows and self.windows.count() == 0) return false;
        return true;
    }

    /// Signals the wakeup event from any thread.
    pub fn wakeup(self: *WindowsWebView2Backend) void {
        _ = win32.SetEvent(self.wakeup_event);
    }

    /// Marks the app for exit and wakes the loop.
    pub fn requestQuit(self: *WindowsWebView2Backend) void {
        self.quit.store(true, .release);
        self.wakeup();
    }

    /// Whether `requestQuit()` was called.
    pub fn quitRequested(self: *WindowsWebView2Backend) bool {
        return self.quit.load(.acquire);
    }

    /// Number of CORS preflights (`OPTIONS`) absorbed before reaching Zig — the same metric the
    /// macOS shim exposes, so CI markers stay comparable across backends.
    pub fn preflightCount(self: *WindowsWebView2Backend) u64 {
        return self.preflight_count;
    }

    /// Registers the page-message receiver.
    pub fn setMessageHandler(self: *WindowsWebView2Backend, handler: ?types.MessageHandler) void {
        self.message_handler = handler;
    }

    /// Registers the window-closed receiver.
    pub fn setCloseHandler(self: *WindowsWebView2Backend, handler: ?types.CloseHandler) void {
        self.close_handler = handler;
    }

    /// Queues `resp` for the main thread (safe from ANY thread) and wakes the STA message loop.
    pub const completeRequest = scheme.completeRequest;
    /// Adds a `WebResourceRequested` filter for `scheme`.
    pub const registerScheme = scheme.registerScheme;

    /// Creates the Win32 window, the WebView2 controller and the view.
    pub const createWindow = window.createWindow;
    /// Destroys the window and its controller.
    pub const closeWindow = window.closeWindow;
    /// The `HWND` for `win_id`, or `null`.
    pub const nativeHandle = window.nativeHandle;
    /// Overlay embedding: resize the child HWND to fill the host's client area.
    /// `PUT/SetWindowPos` on a `WS_CHILD` window is the Win32 equivalent of
    /// `gtk_widget_set_size_request` / `[NSView setFrame:]` in the other two backends.
    pub const fitParent = window.fitParent;
    /// Calls `SetWindowTextW`.
    pub const setTitle = window.setTitle;
    /// Resizes the window and the WebView bounds (DPI-scaled).
    pub const setSize = window.setSize;
    /// Updates the `WM_GETMINMAXINFO` minimum.
    pub const setMinSize = window.setMinSize;
    /// Updates the `WM_GETMINMAXINFO` maximum.
    pub const setMaxSize = window.setMaxSize;
    /// Calls `SetWindowPos` with the DPI-scaled origin.
    pub const setPosition = window.setPosition;
    /// Toggles `WS_THICKFRAME`.
    pub const setResizable = window.setResizable;
    /// Calls `ShowWindow(SW_MINIMIZE)` / `SW_RESTORE`.
    pub const setMinimized = window.setMinimized;
    /// Calls `ShowWindow(SW_MAXIMIZE)` / `SW_RESTORE`.
    pub const setMaximized = window.setMaximized;
    /// Removes the frame and covers the monitor, or restores the saved style.
    pub const setFullscreen = window.setFullscreen;
    /// Calls `ShowWindow(SW_SHOW)` / `SW_HIDE`.
    pub const setVisible = window.setVisible;
    /// Toggles `WS_CAPTION` and recomputes the frame.
    pub const setDecorations = window.setDecorations;
    /// Calls `SetWindowPos(HWND_TOPMOST)`.
    pub const setAlwaysOnTop = window.setAlwaysOnTop;
    /// centre on the primary monitor, converting physical px to CSS logical px using
    /// this window's DPI — the same conversion GTK uses with its widget scale factor.
    pub const centerWindow = window.centerWindow;
    /// Calls `SetForegroundWindow`.
    pub const setFocus = window.setFocus;
    /// Sends `WM_NCLBUTTONDOWN` with `HTCAPTION`, so Windows runs the drag.
    pub const startDrag = window.startDrag;

    /// Applies the dark-mode media query override.
    pub const setDarkMode = extras.setDarkMode;
    /// Win32 honours `hiddenTitle` by clearing the window caption. WebView2 settings
    /// that need a newer COM interface (`userAgent`, zoom hotkeys) stay in the scalar record.
    pub const applyWindowCreationOptions = extras.applyWindowCreationOptions;
    /// Applies every `WindowExtrasSnapshot` field to the HWND / WebView2 controller. Setters that
    /// do not exist on Win32 are documented inline instead of silently succeeding.
    pub const applyWindowExtras = extras.applyWindowExtras;

    /// Runs `AddScriptToExecuteOnDocumentCreated`.
    pub const addInitScript = webview2.addInitScript;
    /// Calls `ExecuteScript`.
    pub const evalJs = webview2.evalJs;
    /// Calls `Navigate`.
    pub const navigate = webview2.navigate;
    /// Calls `NavigateToString` (with a base URI when one is given).
    pub const loadHtml = webview2.loadHtml;
    /// Opens the WebView2 DevTools window.
    pub const openDevtools = webview2.openDevtools;

    /// Queues `ICoreWebView2::CapturePreview(PNG, stream, handler)`.
    ///
    /// WebView2 refuses to capture before the first `ContentLoading`, so the caller must have waited
    /// for the page (the gallery app polls for `ready` + a load tick). Anything captured earlier
    /// fails the same way a hidden window does: the handler never fires and `takeCapture()` keeps
    /// returning `null` until the app's own deadline expires.
    pub const captureWindow = capture.captureWindow;
    /// Collects a finished render, or `null` while WebView2 is still rasterising.
    pub const takeCapture = capture.takeCapture;
};

test {
    _ = window;
    _ = extras;
    _ = scheme;
    _ = webview2;
    _ = capture;
}
