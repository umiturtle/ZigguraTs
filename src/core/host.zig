//! OS-Independent Platform Host Interface (`Host` VTable) & Test Spy (`RecordingHost`).
//!
//! Resolves the circular-dependency problem that a directly-imports graph would create:
//! - Neither `zts_rpc` nor `zts_tauri` imports `zts_webview` (GTK / Cocoa / Win32) or `zts_bridge`.
//! - Instead, runtime contexts carry a 2-word `Host` fat pointer (`userdata + vtable`), allowing
//!    identical command modules (`window`, `event`, `webview`, user RPC handlers) to execute
//!   against Native WebViews, Browser HTTP Bridges, or 0ms in-memory `RecordingHost` unit tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const foundation = @import("zts_foundation");
const handle_pool = foundation.handle_pool;
const owned_bytes = foundation.owned_bytes;
const geometry = foundation.geometry;
const response = foundation.response;

pub const Handle = handle_pool.Handle;
pub const OwnedBytes = owned_bytes.OwnedBytes;
pub const LogicalPoint = geometry.LogicalPoint;
pub const LogicalSize = geometry.LogicalSize;
pub const Color = geometry.Color;

/// Generational 53-bit identifier for a window/webview instance.
pub const WindowId = Handle(.window);

/// Generational 53-bit identifier for an in-flight custom-scheme / IPC request.
pub const RequestId = Handle(.ipc_request);

/// Event-loop progression mode (`app.step(mode)`).
pub const StepMode = enum {
    /// Blocks until at least one OS / wakeup event arrives and processes pending events.
    blocking,
    /// Processes any immediately pending events without blocking (ideal for 60fps game loops).
    poll,
};

/// What the OS tells the app about its title bar. `.system` means "not reported" — a page should
/// then follow `prefers-color-scheme` instead of guessing.
pub const WindowTheme = foundation.window_extras.Theme;

/// Declarative initial window creation specification.
pub const WindowSpec = struct {
    /// Window label the page and `@tauri-apps/api` address it by. Two windows must not share one.
    label: []const u8 = "main",
    /// Initial title-bar text. Empty is allowed; the OS then shows the app name.
    title: []const u8 = "Z-Ts Application",
    /// Initial client-area size in logical (CSS) pixels.
    size: LogicalSize = .wh(800, 600),
    /// Lower bound for user resizing; `null` leaves it to the OS.
    min_size: ?LogicalSize = null,
    /// Upper bound for user resizing; `null` leaves it to the OS.
    max_size: ?LogicalSize = null,
    /// Top-left corner in logical pixels; `null` lets the window manager place the window.
    position: ?LogicalPoint = null,
    /// Whether the user may resize the window (programmatic resizes still work).
    resizable: bool = true,
    /// Draw the native title bar and frame. `false` is how a custom title bar is built.
    decorations: bool = true,
    /// Make the window background transparent. Requires a compositor.
    transparent: bool = false,
    /// Keep the window above other windows.
    always_on_top: bool = false,
    /// Map the window immediately. `false` creates it hidden (splash → main window flows).
    visible: bool = true,
    /// Start fullscreen.
    fullscreen: bool = false,
    /// Allow opening the WebView inspector for this window.
    devtools: bool = false,
    /// Painted behind the page, so the first frame is not white on a dark theme.
    background_color: ?Color = null,
    /// Which title-bar appearance to request.
    theme: WindowTheme = .system,
    /// First navigation target. The default is the embedded `dist/` bundle, not a URL.
    /// An **empty** string creates a blank window without navigating (call `Host.navigate` later).
    initial_url: []const u8 = "tauri://localhost/",
    /// P1 #10 — `tauri.conf.json` fields that used to be parsed and then dropped.
    /// They are carried on the spec so every backend can act on them without app-level OS branches.
    center: bool = false,
    /// Start the window maximised.
    maximized: bool = false,
    /// Hide the window from the taskbar / dock.
    skip_taskbar: bool = false,
    /// Keep the window below every other window.
    always_on_bottom: bool = false,
    /// Give the window keyboard focus at creation.
    focus: bool = true,
    /// Prevent screenshots / screen capture of this window.
    content_protected: bool = false,
    /// Accept file drops in the webview.
    drag_drop_enabled: bool = true,
    /// Enable the browser zoom shortcuts.
    zoom_hotkeys_enabled: bool = false,
    /// Hide the title text while keeping the title bar.
    hidden_title: bool = false,
    /// Requested title-bar appearance (`Overlay` / `Transparent` / …).
    title_bar_style: []const u8 = "",
    /// Override the WebView user-agent string.
    user_agent: ?[]const u8 = null,
    /// Native window tabbing group identifier (macOS).
    tabbing_identifier: ?[]const u8 = null,
    /// Show the window on every virtual desktop.
    visible_on_all_workspaces: bool = false,
    /// `windowEffects` kept as raw JSON text (the backend decides what it can apply).
    window_effects_json: ?[]const u8 = null,
};

/// re-exported from `zts_foundation` so `zts_webview` can share the SAME type without
/// importing `zts_core` (standalone products rule). See `window_extras.zig` for the field docs.
pub const WindowExtrasSnapshot = foundation.WindowExtrasSnapshot;

pub const IpcStatus = response.IpcStatus;
pub const OutgoingResponse = response.OutgoingResponse;

/// Per-call desktop window context injectable into `zts_rpc.Ctx` via `ctx.withEnv(&call_ctx)`.
pub const CallContext = struct {
    /// Backend the command may call into (window changes, JS eval, quit).
    host: Host,
    /// Window the IPC message arrived on; `null` for app-level calls.
    window_id: WindowId = .invalid,
};

pub const HostError = error{
    Unsupported,
    WindowNotFound,
    RequestCanceled,
    OutOfMemory,
    PlatformFailure,
};

/// Two-word fat-pointer interface implemented by `zts_webview` (Linux/macOS/Windows/Mock)
/// and `zts_bridge` (HTTP + SSE live preview).
///
/// Every method is safe to call from any thread: implementations either enqueue an internal
/// main-thread command via `wakeup` or act directly on thread-safe state.
pub const Host = struct {
    /// Backend state, passed back as the first argument of every vtable entry.
    userdata: ?*anyopaque = null,
    /// The backend. `null_host` installs a table that only implements `wakeup`/`requestQuit`.
    vtable: *const VTable,

    /// One entry per `Host` method. A `null` entry makes the matching method return
    /// `error.Unsupported`, so a backend only implements what it can.
    pub const VTable = struct {
        /// Wakes the main OS event loop from any background thread (lock-free / async-signal-safe).
        wakeup: *const fn (userdata: ?*anyopaque) void = noopWakeup,
        /// Requests graceful termination so `step()` returns `false`.
        requestQuit: *const fn (userdata: ?*anyopaque) void = noopWakeup,

        createWindow: ?*const fn (userdata: ?*anyopaque, spec: WindowSpec) HostError!WindowId = null,
        closeWindow: ?*const fn (userdata: ?*anyopaque, win: WindowId) HostError!void = null,
        setWindowTitle: ?*const fn (userdata: ?*anyopaque, win: WindowId, title: []const u8) HostError!void = null,
        setWindowSize: ?*const fn (userdata: ?*anyopaque, win: WindowId, size: LogicalSize) HostError!void = null,
        setWindowMinSize: ?*const fn (userdata: ?*anyopaque, win: WindowId, size: ?LogicalSize) HostError!void = null,
        setWindowMaxSize: ?*const fn (userdata: ?*anyopaque, win: WindowId, size: ?LogicalSize) HostError!void = null,
        setWindowPosition: ?*const fn (userdata: ?*anyopaque, win: WindowId, pos: LogicalPoint) HostError!void = null,
        setWindowResizable: ?*const fn (userdata: ?*anyopaque, win: WindowId, resizable: bool) HostError!void = null,
        setWindowMinimized: ?*const fn (userdata: ?*anyopaque, win: WindowId, minimized: bool) HostError!void = null,
        setWindowMaximized: ?*const fn (userdata: ?*anyopaque, win: WindowId, maximized: bool) HostError!void = null,
        setWindowFullscreen: ?*const fn (userdata: ?*anyopaque, win: WindowId, fullscreen: bool) HostError!void = null,
        setWindowVisible: ?*const fn (userdata: ?*anyopaque, win: WindowId, visible: bool) HostError!void = null,
        setWindowDecorations: ?*const fn (userdata: ?*anyopaque, win: WindowId, decorations: bool) HostError!void = null,
        setWindowAlwaysOnTop: ?*const fn (userdata: ?*anyopaque, win: WindowId, on_top: bool) HostError!void = null,
        setWindowFocus: ?*const fn (userdata: ?*anyopaque, win: WindowId) HostError!void = null,
        /// one shot of every `plugin:window` P1 #8 intent (see `WindowExtrasSnapshot`).
        applyWindowExtras: ?*const fn (userdata: ?*anyopaque, win: WindowId, extras: WindowExtrasSnapshot) HostError!void = null,
        startWindowDrag: ?*const fn (userdata: ?*anyopaque, win: WindowId) HostError!void = null,

        evalJs: ?*const fn (userdata: ?*anyopaque, win: WindowId, script: []const u8) HostError!void = null,
        navigate: ?*const fn (userdata: ?*anyopaque, win: WindowId, url: []const u8) HostError!void = null,
        openDevtools: ?*const fn (userdata: ?*anyopaque, win: WindowId) HostError!void = null,
        completeRequest: ?*const fn (userdata: ?*anyopaque, req_id: RequestId, resp: OutgoingResponse) HostError!void = null,
    };

    /// Null object host returning `error.Unsupported` for optional operations without crashing.
    pub const null_host: Host = .{ .userdata = null, .vtable = &.{
        .wakeup = noopWakeup,
        .requestQuit = noopWakeup,
    } };

    fn noopWakeup(_: ?*anyopaque) void {}

    /// Wakes the main event loop so a queued command runs. Safe from any thread.
    pub inline fn wakeup(self: Host) void {
        self.vtable.wakeup(self.userdata);
    }

    /// Asks the app to exit; the loop notices on its next `step()`.
    pub inline fn requestQuit(self: Host) void {
        self.vtable.requestQuit(self.userdata);
    }

    /// Opens a native window and returns its id.
    pub fn createWindow(self: Host, spec: WindowSpec) HostError!WindowId {
        const f = self.vtable.createWindow orelse return error.Unsupported;
        return f(self.userdata, spec);
    }

    /// Closes a window and drops its OS resources.
    pub fn closeWindow(self: Host, win: WindowId) HostError!void {
        const f = self.vtable.closeWindow orelse return error.Unsupported;
        return f(self.userdata, win);
    }

    /// Updates the title bar text.
    pub fn setWindowTitle(self: Host, win: WindowId, title: []const u8) HostError!void {
        const f = self.vtable.setWindowTitle orelse return error.Unsupported;
        return f(self.userdata, win, title);
    }

    /// Resizes the window (inner size, in logical pixels).
    pub fn setWindowSize(self: Host, win: WindowId, size: LogicalSize) HostError!void {
        const f = self.vtable.setWindowSize orelse return error.Unsupported;
        return f(self.userdata, win, size);
    }

    /// Sets the minimum inner size, or clears it with `null`.
    pub fn setWindowMinSize(self: Host, win: WindowId, size: ?LogicalSize) HostError!void {
        const f = self.vtable.setWindowMinSize orelse return error.Unsupported;
        return f(self.userdata, win, size);
    }

    /// Sets the maximum inner size, or clears it with `null`.
    pub fn setWindowMaxSize(self: Host, win: WindowId, size: ?LogicalSize) HostError!void {
        const f = self.vtable.setWindowMaxSize orelse return error.Unsupported;
        return f(self.userdata, win, size);
    }

    /// Moves the window's top-left corner.
    pub fn setWindowPosition(self: Host, win: WindowId, pos: LogicalPoint) HostError!void {
        const f = self.vtable.setWindowPosition orelse return error.Unsupported;
        return f(self.userdata, win, pos);
    }

    /// Toggles user resizing.
    pub fn setWindowResizable(self: Host, win: WindowId, resizable: bool) HostError!void {
        const f = self.vtable.setWindowResizable orelse return error.Unsupported;
        return f(self.userdata, win, resizable);
    }

    /// Minimizes or restores the window.
    pub fn setWindowMinimized(self: Host, win: WindowId, minimized: bool) HostError!void {
        const f = self.vtable.setWindowMinimized orelse return error.Unsupported;
        return f(self.userdata, win, minimized);
    }

    /// Maximizes or restores the window.
    pub fn setWindowMaximized(self: Host, win: WindowId, maximized: bool) HostError!void {
        const f = self.vtable.setWindowMaximized orelse return error.Unsupported;
        return f(self.userdata, win, maximized);
    }

    /// Enters or leaves fullscreen.
    pub fn setWindowFullscreen(self: Host, win: WindowId, fullscreen: bool) HostError!void {
        const f = self.vtable.setWindowFullscreen orelse return error.Unsupported;
        return f(self.userdata, win, fullscreen);
    }

    /// Shows or hides the window (hidden windows stay alive).
    pub fn setWindowVisible(self: Host, win: WindowId, visible: bool) HostError!void {
        const f = self.vtable.setWindowVisible orelse return error.Unsupported;
        return f(self.userdata, win, visible);
    }

    /// Turns the native title bar / border on or off.
    pub fn setWindowDecorations(self: Host, win: WindowId, decorations: bool) HostError!void {
        const f = self.vtable.setWindowDecorations orelse return error.Unsupported;
        return f(self.userdata, win, decorations);
    }

    /// Keeps the window above (or releases it from) other windows.
    pub fn setWindowAlwaysOnTop(self: Host, win: WindowId, on_top: bool) HostError!void {
        const f = self.vtable.setWindowAlwaysOnTop orelse return error.Unsupported;
        return f(self.userdata, win, on_top);
    }

    /// Gives the window keyboard focus.
    pub fn setWindowFocus(self: Host, win: WindowId) HostError!void {
        const f = self.vtable.setWindowFocus orelse return error.Unsupported;
        return f(self.userdata, win);
    }

    /// pushes the complete scalar intent snapshot to the OS backend. Optional so a
    /// bare `null_host` stays fail-closed (`error.Unsupported`), but every real host implements it.
    pub fn applyWindowExtras(self: Host, win: WindowId, extras: WindowExtrasSnapshot) HostError!void {
        const f = self.vtable.applyWindowExtras orelse return error.Unsupported;
        return f(self.userdata, win, extras);
    }

    /// Starts an OS-level drag, so `data-tauri-drag-region` works without a JS loop.
    pub fn startWindowDrag(self: Host, win: WindowId) HostError!void {
        const f = self.vtable.startWindowDrag orelse return error.Unsupported;
        return f(self.userdata, win);
    }

    /// Evaluates a script in the window's page.
    pub fn evalJs(self: Host, win: WindowId, script: []const u8) HostError!void {
        const f = self.vtable.evalJs orelse return error.Unsupported;
        return f(self.userdata, win, script);
    }

    /// Points the window at another URL (assets protocol or remote).
    pub fn navigate(self: Host, win: WindowId, url: []const u8) HostError!void {
        const f = self.vtable.navigate orelse return error.Unsupported;
        return f(self.userdata, win, url);
    }

    /// Opens the platform web inspector, when the backend supports it.
    pub fn openDevtools(self: Host, win: WindowId) HostError!void {
        const f = self.vtable.openDevtools orelse return error.Unsupported;
        return f(self.userdata, win);
    }

    /// Transfers ownership of `resp` to the host. On error, automatically releases `resp.body`
    /// so callers never leak response buffers when a window closes mid-flight!
    pub fn completeRequest(self: Host, req_id: RequestId, resp: OutgoingResponse) HostError!void {
        var owned = resp;
        const f = self.vtable.completeRequest orelse {
            owned.deinit();
            return error.Unsupported;
        };
        f(self.userdata, req_id, owned) catch |err| {
            owned.deinit();
            return err;
        };
    }
};

// ============================================================================
// Built-in In-Memory Test Spy (`RecordingHost`) for Downstream Unit Tests
// ============================================================================

/// Lightweight deterministic `Host` implementation for unit-testing `zts_rpc` and `zts_tauri`
/// command handlers without spinning up any GUI window or network socket.
pub const RecordingHost = struct {
    /// Allocator for labels, titles and the eval log.
    allocator: Allocator,
    /// Windows created through this host, keyed by the id handed out.
    windows: handle_pool.HandlePool(MockWindow, .window) = .empty,
    /// Scripts passed to `evalJs`, in call order.
    eval_log: std.ArrayList([]u8) = .empty,
    /// How many times `wakeup`/`requestQuit` spun the loop.
    wakeups: usize = 0,
    /// Set by `requestQuit`; the test loop can assert on it.
    quit_requested: bool = false,
    /// How many times `startWindowDrag` was called.
    drag_count: usize = 0,
    /// every `applyWindowExtras` call, in order, for deterministic assertions.
    extras_log: std.ArrayList(struct { win: WindowId, extras: WindowExtrasSnapshot }) = .empty,

    /// The state remembered per window, so tests can assert on the effect of a command.
    pub const MockWindow = struct {
        label: []u8,
        title: []u8,
        size: LogicalSize,
        position: LogicalPoint = .xy(0, 0),
        minimized: bool = false,
        maximized: bool = false,
        fullscreen: bool = false,
        visible: bool = true,
        decorations: bool = true,
        always_on_top: bool = false,
        resizable: bool = true,
    };

    /// Creates an empty host. Free it with `deinit`.
    pub fn init(allocator: Allocator) RecordingHost {
        return .{ .allocator = allocator };
    }

    /// Frees every remembered label, title and eval log entry.
    pub fn deinit(self: *RecordingHost) void {
        const alloc = self.allocator;
        var it = self.windows.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.value_ptr.label);
            alloc.free(entry.value_ptr.title);
        }
        self.windows.deinit(alloc);
        for (self.eval_log.items) |s| alloc.free(s);
        self.eval_log.deinit(alloc);
        for (self.extras_log.items) |entry| if (entry.extras.icon_rgba) |rgba| alloc.free(rgba);
        self.extras_log.deinit(alloc);
    }

    /// Wraps `self` as a `Host` the command handlers can call into.
    pub fn host(self: *RecordingHost) Host {
        return .{
            .userdata = self,
            .vtable = &vtable_impl,
        };
    }

    const vtable_impl: Host.VTable = .{
        .wakeup = onWakeup,
        .requestQuit = onQuit,
        .createWindow = onCreateWindow,
        .closeWindow = onCloseWindow,
        .setWindowTitle = onSetTitle,
        .setWindowSize = onSetSize,
        .setWindowPosition = onSetPos,
        .setWindowMinimized = onSetMin,
        .setWindowMaximized = onSetMax,
        .setWindowFullscreen = onSetFull,
        .setWindowVisible = onSetVis,
        .setWindowDecorations = onSetDeco,
        .setWindowAlwaysOnTop = onSetTop,
        .setWindowResizable = onSetResizable,
        .applyWindowExtras = onApplyWindowExtras,
        .startWindowDrag = onStartDrag,
        .evalJs = onEvalJs,
    };

    fn cast(u: ?*anyopaque) *RecordingHost {
        return @ptrCast(@alignCast(u.?));
    }

    fn onWakeup(u: ?*anyopaque) void {
        cast(u).wakeups += 1;
    }

    fn onQuit(u: ?*anyopaque) void {
        cast(u).quit_requested = true;
    }

    fn onCreateWindow(u: ?*anyopaque, spec: WindowSpec) HostError!WindowId {
        const self = cast(u);
        const label = try self.allocator.dupe(u8, spec.label);
        errdefer self.allocator.free(label);
        const title = try self.allocator.dupe(u8, spec.title);
        errdefer self.allocator.free(title);

        return self.windows.acquire(self.allocator, .{
            .label = label,
            .title = title,
            .size = spec.size,
            .position = spec.position orelse .xy(0, 0),
            .visible = spec.visible,
            .decorations = spec.decorations,
            .always_on_top = spec.always_on_top,
            .fullscreen = spec.fullscreen,
            .resizable = spec.resizable,
        }) catch return error.OutOfMemory;
    }

    fn onCloseWindow(u: ?*anyopaque, win: WindowId) HostError!void {
        const self = cast(u);
        const removed = self.windows.release(win) catch return error.WindowNotFound;
        self.allocator.free(removed.label);
        self.allocator.free(removed.title);
    }

    fn onSetTitle(u: ?*anyopaque, win: WindowId, title: []const u8) HostError!void {
        const self = cast(u);
        const w = self.windows.getPtr(win) orelse return error.WindowNotFound;
        const copy = try self.allocator.dupe(u8, title);
        self.allocator.free(w.title);
        w.title = copy;
    }

    fn onSetSize(u: ?*anyopaque, win: WindowId, size: LogicalSize) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.size = size;
    }

    fn onSetPos(u: ?*anyopaque, win: WindowId, pos: LogicalPoint) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.position = pos;
    }

    fn onSetMin(u: ?*anyopaque, win: WindowId, v: bool) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.minimized = v;
    }

    fn onSetMax(u: ?*anyopaque, win: WindowId, v: bool) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.maximized = v;
    }

    fn onSetFull(u: ?*anyopaque, win: WindowId, v: bool) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.fullscreen = v;
    }

    fn onSetVis(u: ?*anyopaque, win: WindowId, v: bool) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.visible = v;
    }

    fn onSetDeco(u: ?*anyopaque, win: WindowId, v: bool) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.decorations = v;
    }

    fn onSetTop(u: ?*anyopaque, win: WindowId, v: bool) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.always_on_top = v;
    }

    fn onSetResizable(u: ?*anyopaque, win: WindowId, v: bool) HostError!void {
        const w = cast(u).windows.getPtr(win) orelse return error.WindowNotFound;
        w.resizable = v;
    }

    /// records the snapshot instead of touching an OS. Window existence is checked so
    /// an unknown id is `error.WindowNotFound`, matching every other setter.
    fn onApplyWindowExtras(u: ?*anyopaque, win: WindowId, extras: WindowExtrasSnapshot) HostError!void {
        const self = cast(u);
        if (self.windows.getPtr(win) == null) return error.WindowNotFound;
        var recorded = extras;
        recorded.icon_rgba = if (extras.icon_rgba) |rgba| try self.allocator.dupe(u8, rgba) else null;
        errdefer if (recorded.icon_rgba) |rgba| self.allocator.free(rgba);
        try self.extras_log.append(self.allocator, .{ .win = win, .extras = recorded });
    }

    fn onStartDrag(u: ?*anyopaque, win: WindowId) HostError!void {
        const self = cast(u);
        if (!self.windows.contains(win)) return error.WindowNotFound;
        self.drag_count += 1;
    }

    fn onEvalJs(u: ?*anyopaque, win: WindowId, script: []const u8) HostError!void {
        const self = cast(u);
        if (!self.windows.contains(win)) return error.WindowNotFound;
        const copy = try self.allocator.dupe(u8, script);
        try self.eval_log.append(self.allocator, copy);
    }
};

// ============================================================================
// Unit & Leak-Safety Tests
// ============================================================================

test "Host & RecordingHost: lifecycle, stale window rejection, and automatic response cleanup on error" {
    const alloc = std.testing.allocator;

    var rec = RecordingHost.init(alloc);
    defer rec.deinit();

    const h = rec.host();
    const win = try h.createWindow(.{ .label = "main", .title = "Initial", .size = .wh(900, 700) });
    try h.setWindowTitle(win, "Updated Title");
    try h.setWindowSize(win, .wh(1280, 720));
    try h.evalJs(win, "window.__ready = true;");
    try h.startWindowDrag(win);
    h.wakeup();

    try std.testing.expectEqualStrings("Updated Title", rec.windows.get(win).?.title);
    try std.testing.expectEqual(@as(f64, 1280.0), rec.windows.get(win).?.size.width.v);
    try std.testing.expectEqual(@as(usize, 1), rec.eval_log.items.len);
    try std.testing.expectEqual(@as(usize, 1), rec.drag_count);
    try std.testing.expectEqual(@as(usize, 1), rec.wakeups);

    // Calling an unimplemented method on `null_host` with an allocator-owned body MUST NOT leak!
    const owned_body = try OwnedBytes.dupe(alloc, "in-flight response payload");
    try std.testing.expectError(
        error.Unsupported,
        Host.null_host.completeRequest(.{ .index = 0, .generation = 1 }, .{ .body = owned_body }),
    );

    // Closing the window invalidates the generational `WindowId` immediately
    try h.closeWindow(win);
    try std.testing.expectError(error.WindowNotFound, h.setWindowTitle(win, "Should Fail"));
    try std.testing.expectError(error.WindowNotFound, h.evalJs(win, "alert(1)"));
}

test "M5-22 ②: RecordingHost records the complete applyWindowExtras snapshot" {
    const testing = std.testing;
    var rec = RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const h = rec.host();
    const win = try h.createWindow(.{ .label = "main" });

    try h.applyWindowExtras(win, .{
        .skip_taskbar = true,
        .content_protected = true,
        .badge_count = 7,
        .cursor_x = 11,
        .bg_r = 200,
    });
    try testing.expectEqual(@as(usize, 1), rec.extras_log.items.len);
    const entry = rec.extras_log.items[0];
    try testing.expectEqual(win, entry.win);
    try testing.expectEqual(true, entry.extras.skip_taskbar);
    try testing.expectEqual(true, entry.extras.content_protected);
    try testing.expectEqual(@as(?u32, 7), entry.extras.badge_count);
    try testing.expectEqual(@as(i32, 11), entry.extras.cursor_x);
    try testing.expectEqual(@as(u8, 200), entry.extras.bg_r);
    // Defaults are preserved: a snapshot is the COMPLETE state, not just the changed field.
    try testing.expectEqual(true, entry.extras.cursor_visible);
    try testing.expectEqual(true, entry.extras.shadow);

    // Fail-closed for an unknown window, and `null_host` stays `error.Unsupported`.
    try testing.expectError(error.WindowNotFound, h.applyWindowExtras(WindowId.invalid, .{}));
    try testing.expectError(error.Unsupported, Host.null_host.applyWindowExtras(win, .{}));
}
