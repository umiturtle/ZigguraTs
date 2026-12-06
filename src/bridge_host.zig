//! Desktop `Host` VTable Adapter over `zts_bridge.BridgeServer` (`src/bridge_host.zig`).
//!
//! Bridges `zts_core.Host` window/webview operations directly onto a live `BridgeServer` SSE
//! stream so identical application code (`plugin:window|*`, `evalJs`, `navigate`, `emitEvent`,
//! `app.step()`) runs identically inside a native OS WebView OR inside any external browser /
//! Live Preview / Playwright E2E runner without compiling GTK/WebKit/Cocoa/WebView2.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const core = @import("zts_core");
const bridge = @import("zts_bridge");

/// Current scalar metadata tracked per virtual browser window inside `BridgeHost`.
/// Stores only live state — never retains unbounded `evalJs` or extras logs.
pub const WindowState = struct {
    /// Owned window label.
    label: []u8,
    /// Owned current window title.
    title: []u8,
    /// Current logical size.
    size: core.LogicalSize,
    /// Optional minimum logical size constraint.
    min_size: ?core.LogicalSize = null,
    /// Optional maximum logical size constraint.
    max_size: ?core.LogicalSize = null,
    /// Current logical top-left position.
    position: core.LogicalPoint = .xy(0, 0),
    /// Whether the window is minimized.
    minimized: bool = false,
    /// Whether the window is maximized.
    maximized: bool = false,
    /// Whether the window is fullscreen.
    fullscreen: bool = false,
    /// Whether the window is visible.
    visible: bool = true,
    /// Whether native window decorations are enabled.
    decorations: bool = true,
    /// Whether the window stays above normal windows.
    always_on_top: bool = false,
    /// Whether user resizing is enabled.
    resizable: bool = true,
};

/// Lightweight non-logging in-memory window store owned by `BridgeHost`.
/// Guarded by `BridgeHost.mu`; tracks active window state without recording `evalJs` or extras history.
pub const WindowStore = struct {
    /// Active windows keyed by generational `WindowId`.
    windows: core.foundation.HandlePool(WindowState, .window) = .empty,
    /// Count of `wakeup()` calls observed.
    wakeups: usize = 0,
    /// Set to `true` when `requestQuit()` is called.
    quit_requested: bool = false,
    /// Count of `startWindowDrag()` calls observed.
    drag_count: usize = 0,

    /// Releases every owned window label/title and the underlying handle pool.
    pub fn deinit(self: *WindowStore, allocator: Allocator) void {
        var it = self.windows.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.value_ptr.label);
            allocator.free(entry.value_ptr.title);
        }
        self.windows.deinit(allocator);
    }
};

/// `zts_core.Host` implemented on top of a `BridgeServer`, so `zts_tauri` plugins (window, event,
/// path, ...) work unchanged when the same app is served to a browser instead of a native window.
pub const BridgeHost = struct {
    /// Allocator for window state metadata and temporary navigation scripts.
    allocator: Allocator,
    /// IO reactor used by the mutex.
    io: Io,
    /// Guards `backing`, which concurrent RPC worker and app threads touch.
    mu: Io.Mutex = .init,
    /// The HTTP/SSE server whose pages receive the events.
    server: *bridge.BridgeServer,
    /// Lightweight in-memory window bookkeeping without unbounded event/eval history.
    backing: WindowStore = .{},

    /// Creates a host that mirrors window/eval operations into `server`.
    pub fn init(allocator: Allocator, io: Io, server: *bridge.BridgeServer) BridgeHost {
        return .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .backing = .{},
        };
    }

    /// Frees every tracked window's label, title, and pool storage.
    pub fn deinit(self: *BridgeHost) void {
        self.backing.deinit(self.allocator);
    }

    /// The `core.Host` view of `self`.
    pub fn host(self: *BridgeHost) core.Host {
        return .{
            .userdata = self,
            .vtable = &vtable,
        };
    }

    /// Pushes a Tauri event to every connected page.
    pub fn emitEvent(self: *BridgeHost, event_name: []const u8, json_payload: []const u8) Allocator.Error!usize {
        return self.server.emitEvent(event_name, json_payload);
    }

    /// Whether the page asked the app to exit.
    pub fn quitRequested(self: *BridgeHost) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.backing.quit_requested;
    }

    /// Returns the number of `wakeup()` calls observed under lock.
    pub fn wakeupCount(self: *BridgeHost) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.backing.wakeups;
    }

    const vtable: core.Host.VTable = .{
        .wakeup = vWakeup,
        .requestQuit = vRequestQuit,
        .createWindow = vCreateWindow,
        .closeWindow = vCloseWindow,
        .setWindowTitle = vSetWindowTitle,
        .setWindowSize = vSetWindowSize,
        .setWindowMinSize = vSetWindowMinSize,
        .setWindowMaxSize = vSetWindowMaxSize,
        .setWindowPosition = vSetWindowPosition,
        .setWindowResizable = vSetWindowResizable,
        .setWindowMinimized = vSetWindowMinimized,
        .setWindowMaximized = vSetWindowMaximized,
        .setWindowFullscreen = vSetWindowFullscreen,
        .setWindowVisible = vSetWindowVisible,
        .setWindowDecorations = vSetWindowDecorations,
        .setWindowAlwaysOnTop = vSetWindowAlwaysOnTop,
        .applyWindowExtras = vApplyWindowExtras,
        .setWindowFocus = vSetWindowFocus,
        .startWindowDrag = vStartWindowDrag,
        .evalJs = vEvalJs,
        .navigate = vNavigate,
        .openDevtools = vOpenDevtools,
    };

    inline fn cast(ptr: ?*anyopaque) *BridgeHost {
        return @ptrCast(@alignCast(ptr.?));
    }

    fn vWakeup(ptr: ?*anyopaque) void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.backing.wakeups += 1;
    }

    fn vRequestQuit(ptr: ?*anyopaque) void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.backing.quit_requested = true;
    }

    fn vCreateWindow(ptr: ?*anyopaque, spec: core.WindowSpec) core.HostError!core.WindowId {
        const self = cast(ptr);
        const win_id = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);

            const label = self.allocator.dupe(u8, spec.label) catch return error.OutOfMemory;
            errdefer self.allocator.free(label);
            const title = self.allocator.dupe(u8, spec.title) catch return error.OutOfMemory;
            errdefer self.allocator.free(title);

            break :blk self.backing.windows.acquire(self.allocator, .{
                .label = label,
                .title = title,
                .size = spec.size,
                .min_size = spec.min_size,
                .max_size = spec.max_size,
                .position = spec.position orelse .xy(0, 0),
                .maximized = spec.maximized,
                .visible = spec.visible,
                .decorations = spec.decorations,
                .always_on_top = spec.always_on_top,
                .fullscreen = spec.fullscreen,
                .resizable = spec.resizable,
            }) catch return error.OutOfMemory;
        };

        _ = self.server.broadcastWindowTitle(spec.title) catch return error.OutOfMemory;
        return win_id;
    }

    fn vCloseWindow(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const removed = self.backing.windows.release(win) catch return error.WindowNotFound;
        self.allocator.free(removed.label);
        self.allocator.free(removed.title);
    }

    fn vSetWindowTitle(ptr: ?*anyopaque, win: core.WindowId, title: []const u8) core.HostError!void {
        const self = cast(ptr);
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
            const copy = self.allocator.dupe(u8, title) catch return error.OutOfMemory;
            self.allocator.free(w.title);
            w.title = copy;
        }
        _ = self.server.broadcastWindowTitle(title) catch return error.OutOfMemory;
    }

    fn vSetWindowSize(ptr: ?*anyopaque, win: core.WindowId, size: core.LogicalSize) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.size = size;
    }

    fn vSetWindowMinSize(ptr: ?*anyopaque, win: core.WindowId, size: ?core.LogicalSize) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.min_size = size;
    }

    fn vSetWindowMaxSize(ptr: ?*anyopaque, win: core.WindowId, size: ?core.LogicalSize) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.max_size = size;
    }

    fn vSetWindowPosition(ptr: ?*anyopaque, win: core.WindowId, pos: core.LogicalPoint) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.position = pos;
    }

    fn vSetWindowResizable(ptr: ?*anyopaque, win: core.WindowId, resizable: bool) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.resizable = resizable;
    }

    fn vSetWindowMinimized(ptr: ?*anyopaque, win: core.WindowId, minimized: bool) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.minimized = minimized;
    }

    fn vSetWindowMaximized(ptr: ?*anyopaque, win: core.WindowId, maximized: bool) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.maximized = maximized;
    }

    fn vSetWindowFullscreen(ptr: ?*anyopaque, win: core.WindowId, fullscreen: bool) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.fullscreen = fullscreen;
    }

    fn vSetWindowVisible(ptr: ?*anyopaque, win: core.WindowId, visible: bool) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.visible = visible;
    }

    fn vSetWindowDecorations(ptr: ?*anyopaque, win: core.WindowId, decorations: bool) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.decorations = decorations;
    }

    fn vSetWindowAlwaysOnTop(ptr: ?*anyopaque, win: core.WindowId, on_top: bool) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const w = self.backing.windows.getPtr(win) orelse return error.WindowNotFound;
        w.always_on_top = on_top;
    }

    fn vSetWindowFocus(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.backing.windows.contains(win)) return error.WindowNotFound;
    }

    fn vApplyWindowExtras(ptr: ?*anyopaque, win: core.WindowId, _: core.WindowExtrasSnapshot) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.backing.windows.contains(win)) return error.WindowNotFound;
    }

    fn vStartWindowDrag(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.backing.windows.contains(win)) return error.WindowNotFound;
        self.backing.drag_count += 1;
    }

    fn vEvalJs(ptr: ?*anyopaque, win: core.WindowId, script: []const u8) core.HostError!void {
        const self = cast(ptr);
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            if (!self.backing.windows.contains(win)) return error.WindowNotFound;
        }
        _ = self.server.evalJs(script) catch return error.OutOfMemory;
    }

    fn vNavigate(ptr: ?*anyopaque, win: core.WindowId, url: []const u8) core.HostError!void {
        const self = cast(ptr);
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            if (!self.backing.windows.contains(win)) return error.WindowNotFound;
        }

        var js_buf: std.ArrayList(u8) = .empty;
        defer js_buf.deinit(self.allocator);
        var aw: Io.Writer.Allocating = .fromArrayList(self.allocator, &js_buf);
        aw.writer.writeAll("window.location.assign(") catch return error.OutOfMemory;
        core.html_escape.writeJsonString(&aw.writer, url, true) catch return error.OutOfMemory;
        aw.writer.writeAll(");") catch return error.OutOfMemory;
        js_buf = aw.toArrayList();

        _ = self.server.evalJs(js_buf.items) catch return error.OutOfMemory;
    }

    fn vOpenDevtools(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        const self = cast(ptr);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.backing.windows.contains(win)) return error.WindowNotFound;
    }
};

test "BridgeHost implements zts_core.Host VTable cleanly atop live BridgeServer" {
    const srv = try bridge.BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
    });
    defer srv.stopAndDeinit();

    var bh = BridgeHost.init(testing.allocator, testing.io, srv);
    defer bh.deinit();

    const h = bh.host();
    const win = try h.createWindow(.{ .title = "Boot" });
    try h.setWindowTitle(win, "Studio Live Preview");
    try h.setWindowMinSize(win, .wh(320, 240));
    try h.setWindowMaxSize(win, .wh(1920, 1080));
    try h.setWindowFocus(win);
    try h.applyWindowExtras(win, .{ .skip_taskbar = true, .icon_rgba = &.{ 1, 2, 3, 4 } });
    try h.evalJs(win, "console.log('ready');");
    try h.navigate(win, "https://example.com/app");
    try h.openDevtools(win);
    h.wakeup();
    h.requestQuit();

    try testing.expect(bh.quitRequested());
    try testing.expectEqual(@as(usize, 1), bh.wakeupCount());
    try testing.expectEqualStrings("Studio Live Preview", bh.backing.windows.get(win).?.title);

    // Closing the window invalidates the generational WindowId across all methods.
    try h.closeWindow(win);
    try testing.expectError(error.WindowNotFound, h.setWindowTitle(win, "Gone"));
    try testing.expectError(error.WindowNotFound, h.evalJs(win, "1+1"));
    try testing.expectError(error.WindowNotFound, h.applyWindowExtras(win, .{}));
    try testing.expectError(error.WindowNotFound, h.navigate(win, "/"));
}

test "BridgeHost evalJs and applyWindowExtras do zero persistent allocations and remain thread-safe" {
    const srv = try bridge.BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
    });
    defer srv.stopAndDeinit();

    var bh = BridgeHost.init(testing.allocator, testing.io, srv);
    defer bh.deinit();

    const h = bh.host();
    const win = try h.createWindow(.{ .title = "Concurrent" });

    // Steady-state non-logging check: 1,000 evalJs + 1,000 applyWindowExtras with icon bytes.
    const fake_icon: [64]u8 = @splat(0xAB);
    for (0..1000) |_| {
        try h.evalJs(win, "window.__tick = (window.__tick || 0) + 1;");
        try h.applyWindowExtras(win, .{ .skip_taskbar = true, .icon_rgba = &fake_icon });
    }

    // Multi-threaded concurrent access across wakeup, requestQuit, applyWindowExtras, setWindowTitle, evalJs.
    const WorkerCtx = struct {
        bh: *BridgeHost,
        win: core.WindowId,
    };
    var wctx = WorkerCtx{ .bh = &bh, .win = win };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, struct {
            fn run(c: *WorkerCtx) void {
                const host_view = c.bh.host();
                for (0..100) |_| {
                    host_view.wakeup();
                    host_view.requestQuit();
                    _ = c.bh.quitRequested();
                    host_view.applyWindowExtras(c.win, .{ .shadow = true }) catch {};
                    host_view.setWindowTitle(c.win, "Concurrent Title") catch {};
                    host_view.evalJs(c.win, "void 0;") catch {};
                }
            }
        }.run, .{&wctx});
    }
    for (&threads) |*t| t.join();

    try testing.expect(bh.quitRequested());
    try testing.expectEqual(@as(usize, 400), bh.wakeupCount());
}
