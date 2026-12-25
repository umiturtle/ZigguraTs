//! WebView2 COM callback objects, controller configuration, and page operations.

const std = @import("std");
const builtin = @import("builtin");

const WindowsWebView2Backend = @import("windows.zig").WindowsWebView2Backend;
const types = @import("types.zig");
const win32 = @import("win32.zig");
const com = @import("webview2_com.zig");

const util = @import("windows_util.zig");

const window = @import("windows_window.zig");
const WinWindow = window.WinWindow;
const extras = @import("windows_window_extras.zig");
const scheme = @import("windows_scheme.zig");
const capture = @import("windows_capture.zig");

/// Calling convention of every COM method (`winapi` on Windows targets only — see `win32.CC`).
const CALL = win32.CC;

/// `COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL` — **`0`**, not `0xFFFFFFFF` (see `WebView2.h`:
/// `ALL = 0`, then `DOCUMENT = ALL + 1`, …). Passing `-1` here makes the browser walk an
/// out-of-range enum and crash the host process on the first `AddWebResourceRequestedFilter`.
const resource_context_all: i32 = 0;

/// Selects the COM interface used by an event handler.
pub const HandlerKind = enum(u32) { environment_ready, controller_ready, web_message, web_resource, window_close, capture_complete, noop };

var trace_state: ?bool = null;

/// `ZTS_WEBVIEW_TRACE=1` turns on the COM-stage trace below. It is the only practical way to debug
/// a silent crash inside WebView2 on a CI runner (no debugger attach, no local Windows machine).
fn traceOn() bool {
    if (comptime builtin.os.tag != .windows) return false;
    if (trace_state) |v| return v;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("ZTS_WEBVIEW_TRACE");
    var buf: [4]u16 = undefined;
    const on = win32.GetEnvironmentVariableW(name, &buf, buf.len) > 0;
    trace_state = on;
    return on;
}

/// Prints a Windows backend trace when `ZTS_WEBVIEW_TRACE` is enabled.
pub fn trace(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.os.tag != .windows) return;
    if (!traceOn()) return;
    std.debug.print("zts.windows: " ++ fmt ++ "\n", args);
}

/// Every WebView2 event handler is `{ vtable, … }` with exactly 4 vtable slots
/// (`QueryInterface`, `AddRef`, `Release`, `Invoke`). One Zig struct therefore backs all of them;
/// only the `Invoke` thunk differs, so each kind gets its own static vtable.
///
/// Handlers use atomic COM refcounting and are reaped by `reapDeadHandlers()` once `refs` reaches
/// zero (with any remaining handlers destroyed at `deinit()` after every controller and the
/// environment have been released).
pub const Handler = extern struct {
    vtable: *const anyopaque,
    refs: u32 = 1,
    backend: *WindowsWebView2Backend,
    kind: HandlerKind,
    /// `types.WindowId.toU64()` (`0` = backend-wide, e.g. the environment callback).
    ident: u64 = 0,
    /// Kind-specific payload (`capture_complete` → `*CaptureSlot`); never owned by the handler.
    aux: ?*anyopaque = null,

    fn queryInterface(self: *Handler, riid: *const com.Guid, out: *?*anyopaque) com.HResult {
        const wanted: *const com.Guid = switch (self.kind) {
            .environment_ready => &com.IID_ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler,
            .controller_ready => &com.IID_ICoreWebView2CreateCoreWebView2ControllerCompletedHandler,
            .web_message => &com.IID_ICoreWebView2WebMessageReceivedEventHandler,
            .web_resource => &com.IID_ICoreWebView2WebResourceRequestedEventHandler,
            .window_close => &com.IID_ICoreWebView2WindowCloseRequestedEventHandler,
            .capture_complete => &com.IID_ICoreWebView2CapturePreviewCompletedHandler,
            .noop => &com.IID_IUnknown,
        };
        if (guidEql(riid, &com.IID_IUnknown) or guidEql(riid, wanted)) {
            out.* = self;
            _ = self.addRef();
            return com.S_OK;
        }
        out.* = null;
        return com.E_NOINTERFACE;
    }

    fn addRef(self: *Handler) u32 {
        return @atomicRmw(u32, &self.refs, .Add, 1, .acq_rel) + 1;
    }

    fn release(self: *Handler) u32 {
        var cur = @atomicLoad(u32, &self.refs, .acquire);
        while (cur > 0) {
            if (@cmpxchgWeak(u32, &self.refs, cur, cur - 1, .acq_rel, .acquire)) |actual| {
                cur = actual;
            } else {
                return cur - 1;
            }
        }
        return 0;
    }
};

fn guidEql(a: *const com.Guid, b: *const com.Guid) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

fn handlerBase(comptime Iface: type) type {
    return struct {
        fn query(this: *Iface, riid: *const com.Guid, out: *?*anyopaque) callconv(CALL) com.HResult {
            const self: *Handler = @ptrCast(@alignCast(this));
            return self.queryInterface(riid, out);
        }
        fn addRef(this: *Iface) callconv(CALL) u32 {
            const self: *Handler = @ptrCast(@alignCast(this));
            return self.addRef();
        }
        fn release(this: *Iface) callconv(CALL) u32 {
            const self: *Handler = @ptrCast(@alignCast(this));
            return self.release();
        }
    };
}

const EnvIface = com.ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler;
const ControllerIface = com.ICoreWebView2CreateCoreWebView2ControllerCompletedHandler;
const MessageIface = com.ICoreWebView2WebMessageReceivedEventHandler;
const ResourceIface = com.ICoreWebView2WebResourceRequestedEventHandler;
const CloseIface = com.ICoreWebView2WindowCloseRequestedEventHandler;
const CaptureIface = com.ICoreWebView2CapturePreviewCompletedHandler;

fn envInvoke(
    this: *EnvIface,
    hr: com.HResult,
    env: ?*com.ICoreWebView2Environment,
) callconv(CALL) com.HResult {
    const self: *Handler = @ptrCast(@alignCast(this));
    if (self.backend.shutting_down.load(.acquire)) return com.S_OK;
    return onEnvironmentCreated(self.backend, hr, env);
}

fn controllerInvoke(
    this: *ControllerIface,
    hr: com.HResult,
    controller: ?*com.ICoreWebView2Controller,
) callconv(CALL) com.HResult {
    const self: *Handler = @ptrCast(@alignCast(this));
    if (self.backend.shutting_down.load(.acquire)) return com.S_OK;
    return onControllerCreated(self.backend, self.ident, hr, controller);
}

fn messageInvoke(
    this: *MessageIface,
    sender: ?*com.ICoreWebView2,
    args: ?*com.ICoreWebView2WebMessageReceivedEventArgs,
) callconv(CALL) com.HResult {
    _ = sender;
    const self: *Handler = @ptrCast(@alignCast(this));
    if (self.backend.shutting_down.load(.acquire)) return com.S_OK;
    return onWebMessage(self.backend, self.ident, args);
}

fn resourceInvoke(
    this: *ResourceIface,
    sender: ?*com.ICoreWebView2,
    args: ?*com.ICoreWebView2WebResourceRequestedEventArgs,
) callconv(CALL) com.HResult {
    _ = sender;
    const self: *Handler = @ptrCast(@alignCast(this));
    if (self.backend.shutting_down.load(.acquire)) return com.S_OK;
    return scheme.onWebResourceRequested(self.backend, self.ident, args);
}

fn closeInvoke(
    this: *CloseIface,
    sender: ?*com.ICoreWebView2,
    args: ?*anyopaque,
) callconv(CALL) com.HResult {
    _ = sender;
    _ = args;
    const self: *Handler = @ptrCast(@alignCast(this));
    if (self.backend.shutting_down.load(.acquire)) return com.S_OK;
    return onWindowCloseRequested(self.backend, self.ident);
}

fn captureInvoke(this: *CaptureIface, error_code: com.HResult) callconv(CALL) com.HResult {
    const self: *Handler = @ptrCast(@alignCast(this));
    if (self.backend.shutting_down.load(.acquire)) return com.S_OK;
    return capture.onCaptureComplete(self.backend, self.aux, error_code);
}

fn noopInvoke(this: *Handler, a: ?*anyopaque, b: ?*anyopaque) callconv(CALL) com.HResult {
    _ = this;
    _ = a;
    _ = b;
    return com.S_OK;
}

/// Generic 4-slot vtable used for callbacks whose result Zig never inspects
/// (`AddScriptToExecuteOnDocumentCreated`, `ExecuteScript`). Passing `null` instead makes some
/// WebView2 builds unhappy, and a real object keeps every call site uniform.
const noop_vtable = extern struct {
    QueryInterface: *const fn (*Handler, *const com.Guid, *?*anyopaque) callconv(CALL) com.HResult,
    AddRef: *const fn (*Handler) callconv(CALL) u32,
    Release: *const fn (*Handler) callconv(CALL) u32,
    Invoke: *const fn (*Handler, ?*anyopaque, ?*anyopaque) callconv(CALL) com.HResult,
}{
    .QueryInterface = struct {
        fn f(this: *Handler, riid: *const com.Guid, out: *?*anyopaque) callconv(CALL) com.HResult {
            if (guidEql(riid, &com.IID_IUnknown)) {
                out.* = this;
                _ = this.addRef();
                return com.S_OK;
            }
            out.* = null;
            return com.E_NOINTERFACE;
        }
    }.f,
    .AddRef = struct {
        fn f(this: *Handler) callconv(CALL) u32 {
            return this.addRef();
        }
    }.f,
    .Release = struct {
        fn f(this: *Handler) callconv(CALL) u32 {
            return this.release();
        }
    }.f,
    .Invoke = noopInvoke,
};

const env_vtable = EnvIface.VTable{
    .QueryInterface = handlerBase(EnvIface).query,
    .AddRef = handlerBase(EnvIface).addRef,
    .Release = handlerBase(EnvIface).release,
    .Invoke = envInvoke,
};

const controller_vtable = ControllerIface.VTable{
    .QueryInterface = handlerBase(ControllerIface).query,
    .AddRef = handlerBase(ControllerIface).addRef,
    .Release = handlerBase(ControllerIface).release,
    .Invoke = controllerInvoke,
};

const message_vtable = MessageIface.VTable{
    .QueryInterface = handlerBase(MessageIface).query,
    .AddRef = handlerBase(MessageIface).addRef,
    .Release = handlerBase(MessageIface).release,
    .Invoke = messageInvoke,
};

const resource_vtable = ResourceIface.VTable{
    .QueryInterface = handlerBase(ResourceIface).query,
    .AddRef = handlerBase(ResourceIface).addRef,
    .Release = handlerBase(ResourceIface).release,
    .Invoke = resourceInvoke,
};

const capture_vtable = CaptureIface.VTable{
    .QueryInterface = handlerBase(CaptureIface).query,
    .AddRef = handlerBase(CaptureIface).addRef,
    .Release = handlerBase(CaptureIface).release,
    .Invoke = captureInvoke,
};

const close_vtable = CloseIface.VTable{
    .QueryInterface = handlerBase(CloseIface).query,
    .AddRef = handlerBase(CloseIface).addRef,
    .Release = handlerBase(CloseIface).release,
    .Invoke = closeInvoke,
};

/// Drops the caller's initial reference so the handler is eligible for reaping once COM releases it.
pub fn releaseHandler(h: *Handler) void {
    _ = h.release();
}

/// Destroys handlers whose atomic reference count has reached zero.
pub fn reapDeadHandlers(self: *WindowsWebView2Backend) void {
    var idx: usize = 0;
    while (idx < self.handlers.items.len) {
        const h = self.handlers.items[idx];
        if (@atomicLoad(u32, &h.refs, .acquire) == 0) {
            _ = self.handlers.swapRemove(idx);
            self.allocator.destroy(h);
            continue;
        }
        idx += 1;
    }
}

/// Allocates a COM handler that is reaped when its refcount hits zero (or at backend shutdown).
pub fn newHandler(self: *WindowsWebView2Backend, kind: HandlerKind, ident: u64) types.WebviewError!*Handler {
    reapDeadHandlers(self);
    const h = self.allocator.create(Handler) catch return error.OutOfMemory;
    h.* = .{
        .vtable = switch (kind) {
            .environment_ready => &env_vtable,
            .controller_ready => &controller_vtable,
            .web_message => &message_vtable,
            .web_resource => &resource_vtable,
            .window_close => &close_vtable,
            .capture_complete => &capture_vtable,
            .noop => &noop_vtable,
        },
        .backend = self,
        .kind = kind,
        .ident = ident,
    };
    self.handlers.append(self.allocator, h) catch {
        self.allocator.destroy(h);
        return error.OutOfMemory;
    };
    return h;
}

fn onEnvironmentCreated(
    self: *WindowsWebView2Backend,
    hr: com.HResult,
    env: ?*com.ICoreWebView2Environment,
) com.HResult {
    const e = env orelse {
        self.env_failed = true;
        return com.S_OK;
    };
    if (com.failed(hr)) {
        self.env_failed = true;
        return com.S_OK;
    }
    _ = e.vtable.AddRef(e);
    self.env = e;
    return com.S_OK;
}

fn onControllerCreated(
    self: *WindowsWebView2Backend,
    ident: u64,
    hr: com.HResult,
    controller: ?*com.ICoreWebView2Controller,
) com.HResult {
    const w = window.windowByIdent(self, ident) orelse return com.S_OK;
    const c = controller orelse return com.S_OK;
    if (com.failed(hr) or w.closing) return com.S_OK;
    trace("controller created hr={d}", .{hr});

    _ = c.vtable.AddRef(c);
    w.controller = c;

    var webview: ?*com.ICoreWebView2 = null;
    if (com.failed(c.vtable.get_CoreWebView2(c, &webview))) return com.S_OK;
    const wv = webview orelse return com.S_OK;
    w.webview = wv;
    trace("get_CoreWebView2 ok", .{});

    extras.applyBackground(self, w);
    trace("background applied", .{});
    _ = c.vtable.put_IsVisible(c, if (w.visible) win32.TRUE else win32.FALSE);
    trace("visible applied", .{});
    configureWebView(self, w);
    trace("webview configured", .{});
    window.resizeWebView(self, w);
    trace("bounds applied", .{});

    w.ready = true;
    applyQueued(self, w);
    trace("queued navigation applied", .{});
    return com.S_OK;
}

fn configureWebView(self: *WindowsWebView2Backend, w: *WinWindow) void {
    const wv = w.webview orelse return;

    var settings: ?*com.ICoreWebView2Settings = null;
    if (!com.failed(wv.vtable.get_Settings(wv, &settings))) {
        if (settings) |s| {
            w.settings = s;
            _ = s.vtable.put_AreDevToolsEnabled(s, win32.TRUE); // Zig decides via `devtools` below
            _ = s.vtable.put_IsStatusBarEnabled(s, win32.FALSE);
            _ = s.vtable.put_IsScriptEnabled(s, win32.TRUE);
            _ = s.vtable.put_IsWebMessageEnabled(s, win32.TRUE);
        }
    }
    trace("settings applied", .{});

    // One JS surface for every backend: the shared bootstrap calls `__ztsPostMessage`.
    addDocumentScript(self, w, "window.__ztsPostMessage = (m) => window.chrome.webview.postMessage(typeof m === 'string' ? m : JSON.stringify(m));");

    const message_handler = newHandler(self, .web_message, w.id.toU64()) catch return;
    const message_hr = wv.vtable.add_WebMessageReceived(wv, @ptrCast(message_handler), &w.token_message);
    releaseHandler(message_handler);
    trace("add_WebMessageReceived hr={d} token={d}", .{ message_hr, w.token_message });

    const resource_handler = newHandler(self, .web_resource, w.id.toU64()) catch return;
    const resource_hr = wv.vtable.add_WebResourceRequested(wv, @ptrCast(resource_handler), &w.token_resource);
    releaseHandler(resource_handler);
    trace("add_WebResourceRequested hr={d} token={d}", .{ resource_hr, w.token_resource });

    for ([_]util.Protocol{ .tauri, .ipc, .asset }) |protocol| {
        var pattern_buf: [64]u8 = undefined;
        const pattern = util.filterPattern(&pattern_buf, protocol) catch continue;
        const z = win32.toWide(self.allocator, pattern) catch continue;
        defer self.allocator.free(z);
        const filter_hr = wv.vtable.AddWebResourceRequestedFilter(wv, z.ptr, resource_context_all);
        trace("AddWebResourceRequestedFilter {s} hr={d}", .{ pattern, filter_hr });
    }

    const close_handler = newHandler(self, .window_close, w.id.toU64()) catch return;
    const close_hr = wv.vtable.add_WindowCloseRequested(wv, @ptrCast(close_handler), &w.token_close);
    releaseHandler(close_handler);
    trace("add_WindowCloseRequested hr={d}", .{close_hr});
}

fn addDocumentScript(self: *WindowsWebView2Backend, w: *WinWindow, script: []const u8) void {
    const wv = w.webview orelse return;
    const z = win32.toWide(self.allocator, script) catch return;
    defer self.allocator.free(z);
    // A real (no-op) completion object rather than `null`: some WebView2 builds dereference the
    // handler unconditionally on the document-created path.
    const handler = newHandler(self, .noop, w.id.toU64()) catch return;
    const hr = wv.vtable.AddScriptToExecuteOnDocumentCreated(wv, z.ptr, @ptrCast(handler));
    releaseHandler(handler);
    trace("AddScriptToExecuteOnDocumentCreated hr={d} len={d}", .{ hr, script.len });
}

fn applyQueued(self: *WindowsWebView2Backend, w: *WinWindow) void {
    for (w.scripts.items) |script| addDocumentScript(self, w, script);
    for (w.scripts.items) |script| self.allocator.free(script);
    w.scripts.clearRetainingCapacity();

    for (w.nav_queue.items) |nav| {
        switch (nav) {
            .url => |u| self.navigate(w.id, u) catch {},
            .html => |h| self.loadHtml(w.id, h, null) catch {},
        }
        nav.deinit(self.allocator);
    }
    w.nav_queue.clearRetainingCapacity();
}

fn onWebMessage(
    self: *WindowsWebView2Backend,
    ident: u64,
    args: ?*com.ICoreWebView2WebMessageReceivedEventArgs,
) com.HResult {
    const a = args orelse return com.S_OK;
    const w = window.windowByIdent(self, ident) orelse return com.S_OK;

    var wide: ?com.PWStr = null;
    if (com.failed(a.vtable.TryGetWebMessageAsString(a, &wide)) or wide == null) {
        wide = null;
        if (com.failed(a.vtable.get_WebMessageAsJson(a, &wide)) or wide == null) return com.S_OK;
    }
    const text = win32.fromWide(self.allocator, wide.?, true) catch return com.S_OK;
    defer self.allocator.free(text);

    if (self.message_handler) |mh| mh.call(w.id, text);
    return com.S_OK;
}

fn onWindowCloseRequested(self: *WindowsWebView2Backend, ident: u64) com.HResult {
    window.closeByIdent(self, ident);
    return com.S_OK;
}

/// Runs `AddScriptToExecuteOnDocumentCreated`.
pub fn addInitScript(self: *WindowsWebView2Backend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    if (w.webview != null) {
        addDocumentScript(self, w, script);
        return;
    }
    const copy = self.allocator.dupe(u8, script) catch return error.OutOfMemory;
    w.scripts.append(self.allocator, copy) catch {
        self.allocator.free(copy);
        return error.OutOfMemory;
    };
}

/// Calls `ExecuteScript`.
pub fn evalJs(self: *WindowsWebView2Backend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    const wv = w.webview orelse return error.PlatformFailure;
    const z = win32.toWide(self.allocator, script) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    _ = wv.vtable.ExecuteScript(wv, z.ptr, null);
}

/// Calls `Navigate`.
pub fn navigate(self: *WindowsWebView2Backend, win_id: types.WindowId, url: []const u8) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    const wv = w.webview orelse {
        const copy = self.allocator.dupe(u8, url) catch return error.OutOfMemory;
        w.nav_queue.append(self.allocator, .{ .url = copy }) catch {
            self.allocator.free(copy);
            return error.OutOfMemory;
        };
        return;
    };
    var buf: [8192]u8 = undefined;
    const mapped = util.toWebView2Url(&buf, url) catch url;
    const z = win32.toWide(self.allocator, mapped) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    _ = wv.vtable.Navigate(wv, z.ptr);
}

/// Calls `NavigateToString` (with a base URI when one is given).
pub fn loadHtml(
    self: *WindowsWebView2Backend,
    win_id: types.WindowId,
    html: []const u8,
    base_uri: ?[]const u8,
) types.WebviewError!void {
    _ = base_uri;
    const w = try window.requireWindow(self, win_id);
    const wv = w.webview orelse {
        const copy = self.allocator.dupe(u8, html) catch return error.OutOfMemory;
        w.nav_queue.append(self.allocator, .{ .html = copy }) catch {
            self.allocator.free(copy);
            return error.OutOfMemory;
        };
        return;
    };
    const z = win32.toWide(self.allocator, html) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    _ = wv.vtable.NavigateToString(wv, z.ptr);
}

/// Opens the WebView2 DevTools window.
pub fn openDevtools(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    const wv = w.webview orelse return error.PlatformFailure;
    _ = wv.vtable.OpenDevToolsWindow(wv);
}

/// Detaches COM handlers and closes the window's controller.
pub fn destroyWebView(self: *WindowsWebView2Backend, w: *WinWindow) void {
    if (w.webview) |wv| {
        if (w.token_message != 0) _ = wv.vtable.remove_WebMessageReceived(wv, w.token_message);
        if (w.token_resource != 0) _ = wv.vtable.remove_WebResourceRequested(wv, w.token_resource);
        if (w.token_close != 0) _ = wv.vtable.remove_WindowCloseRequested(wv, w.token_close);
        w.token_message = 0;
        w.token_resource = 0;
        w.token_close = 0;
        _ = wv.vtable.Release(wv);
        w.webview = null;
    }
    if (w.settings) |s| {
        _ = s.vtable.Release(s);
        w.settings = null;
    }
    if (w.controller) |c| {
        _ = c.vtable.Close(c);
        _ = c.vtable.Release(c);
        w.controller = null;
    }
    w.ready = false;
    reapDeadHandlers(self);
}

test "Handler atomic addRef/release and reapDeadHandlers free only zero-ref handlers" {
    var dummy_vtable: u8 = 0;
    var backend: WindowsWebView2Backend = undefined;
    backend.allocator = std.testing.allocator;
    backend.handlers = .empty;
    defer {
        for (backend.handlers.items) |h| backend.allocator.destroy(h);
        backend.handlers.deinit(backend.allocator);
    }

    const dead = try backend.allocator.create(Handler);
    dead.* = .{ .vtable = &dummy_vtable, .backend = &backend, .kind = .noop, .ident = 1 };
    try backend.handlers.append(backend.allocator, dead);
    const live = try backend.allocator.create(Handler);
    live.* = .{ .vtable = &dummy_vtable, .backend = &backend, .kind = .web_message, .ident = 2 };
    try backend.handlers.append(backend.allocator, live);

    try std.testing.expectEqual(@as(u32, 2), dead.addRef());
    try std.testing.expectEqual(@as(u32, 1), dead.release());
    try std.testing.expectEqual(@as(u32, 0), dead.release());
    // Extra release clamps at zero instead of underflowing.
    try std.testing.expectEqual(@as(u32, 0), dead.release());

    try std.testing.expectEqual(@as(u32, 2), live.addRef());
    releaseHandler(live);
    try std.testing.expectEqual(@as(u32, 1), @atomicLoad(u32, &live.refs, .acquire));

    reapDeadHandlers(&backend);
    try std.testing.expectEqual(@as(usize, 1), backend.handlers.items.len);
    try std.testing.expectEqual(live, backend.handlers.items[0]);

    releaseHandler(live);
    reapDeadHandlers(&backend);
    try std.testing.expectEqual(@as(usize, 0), backend.handlers.items.len);
}
