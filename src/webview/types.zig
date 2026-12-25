//! Core Types & Callbacks for `zts_webview` (`src/webview/types.zig`).
//!
//! Strictly depends ONLY on `zts_foundation` so `zts_webview` remains 100% independent of
//! `zts_rpc`, `zts_bridge`, `zts_tauri`, and `zts_core`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const foundation = @import("zts_foundation");
const png_header = @import("png_header.zig");

pub const Handle = foundation.Handle;
pub const OwnedBytes = foundation.OwnedBytes;
pub const OutgoingResponse = foundation.OutgoingResponse;
pub const IpcStatus = foundation.IpcStatus;
pub const LogicalPoint = foundation.geometry.LogicalPoint;
pub const LogicalSize = foundation.geometry.LogicalSize;
pub const Color = foundation.geometry.Color;
/// shared scalar snapshot (lives in `zts_foundation`, see `core/window_extras.zig`).
pub const WindowExtrasSnapshot = foundation.WindowExtrasSnapshot;
pub const WindowCreationOptions = foundation.WindowCreationOptions;

/// Nominal 53-bit generational window identifier (`foundation.Handle(.window)` — exact same type as `zts_core.WindowId`!).
pub const WindowId = Handle(.window);

/// Nominal 53-bit generational pending scheme request identifier (`foundation.Handle(.ipc_request)`).
pub const RequestId = Handle(.ipc_request);

/// How long `step()` is allowed to block.
///
/// * `.blocking` — park the calling thread until at least one event (input, navigation, pending
///   scheme completion) arrives. Use it for a plain `while (running) try app.step(.blocking);`.
/// * `.poll` — return immediately, even when nothing happened. Use it when the main thread has
///   other work to do (a 60fps render loop, a game engine, an embedded host that owns the run loop).
pub const StepMode = enum(u32) {
    /// Park until at least one event arrives (the plain `while (running) step(...)` loop).
    blocking = 0,
    /// Return immediately; use when the host owns the run loop.
    poll = 1,
};

/// Which engine `Backend.init()` should build.
///
/// `.auto` picks a native backend when one was compiled in **and** the platform can actually open a
/// window (a GTK backend without `$DISPLAY` falls back), otherwise `HeadlessMock` if enabled.
/// `.native` and `.headless_mock` are for tests that must not silently change engine.
pub const BackendKind = enum(u32) {
    /// Native when it was compiled in and a display is available, else the mock if enabled.
    auto = 0,
    /// Force the in-memory engine (tests never silently switch backends); `error.Unsupported` if omitted.
    headless_mock = 1,
    /// Force the native engine; `error.Unsupported` if omitted or `error.DisplayUnavailable` if it cannot start.
    native = 2,
};

pub const WebviewError = error{
    InvalidArgument,
    OutOfMemory,
    Unsupported,
    WindowNotFound,
    RequestCanceled,
    DisplayUnavailable,
    PlatformFailure,
};

/// One HTTP header of a scheme request or response. Names are ASCII, values are opaque bytes.
pub const HeaderPair = struct {
    /// Header name (ASCII).
    name: []const u8,
    /// Header value (opaque bytes).
    value: []const u8,
};

/// Immutable view over an incoming custom URI scheme request (`tauri://`, `ipc://`, `asset://`, ...).
/// Lifetime of slice fields is valid for the duration of `SchemeHandler.call`; handlers that dispatch
/// asynchronously onto worker threads simply dupe the slices they need and complete later via `RequestId`.
pub const SchemeRequest = struct {
    /// Token to answer with (`completeRequest` / `zts_webview_complete_request`).
    request_id: RequestId,
    /// Window the request came from.
    window_id: WindowId,
    /// Scheme without `://` (`tauri`, `ipc`, `asset`).
    scheme: []const u8,
    /// HTTP method (`GET`, `POST`, …).
    method: []const u8,
    /// Full request URI, still percent-encoded.
    uri: []const u8,
    /// Request headers, borrowed for the duration of the handler call.
    headers: []const HeaderPair = &.{},
    /// Request body bytes (empty for `GET`).
    body: []const u8 = "",

    /// Case-insensitive header lookup, or `null`.
    pub fn header(self: SchemeRequest, target_name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, target_name)) return h.value;
        }
        return null;
    }
};

/// Custom response envelope supporting full HTTP status, extra headers (e.g. `Content-Range`,
/// `Tauri-Response`), and zero-copy `OwnedBytes` payload completion.
pub const SchemeResponse = struct {
    /// HTTP status (`200`, `404`, …).
    status_code: u16 = 200,
    /// `Content-Type` header value.
    content_type: []const u8 = "application/octet-stream",
    /// Additional headers (`Tauri-Response`, `Content-Range`, …).
    extra_headers: []const HeaderPair = &.{},
    /// Response bytes; ownership transfers to the engine.
    body: OwnedBytes,

    /// Converts an `OutgoingResponse`, folding its status into `Tauri-Response`.
    pub fn fromOutgoing(out: OutgoingResponse) SchemeResponse {
        const status_hdr: HeaderPair = .{
            .name = "Tauri-Response",
            .value = if (out.status == .ok) "ok" else "error",
        };
        _ = status_hdr;
        return .{
            .status_code = out.http_code,
            .content_type = out.content_type,
            .extra_headers = if (out.status == .ok)
                &.{.{ .name = "Tauri-Response", .value = "ok" }}
            else
                &.{.{ .name = "Tauri-Response", .value = "error" }},
            .body = out.body,
        };
    }

    /// Releases `body`. Headers are borrowed and are not freed.
    pub fn deinit(self: *SchemeResponse) void {
        self.body.deinit();
    }
};

/// Owned heap copy of `SchemeResponse` queued safely across worker -> main UI thread boundaries.
pub const QueuedCompletion = struct {
    /// Request this reply belongs to.
    request_id: RequestId,
    /// Owned copy of the HTTP status.
    status_code: u16,
    /// Owned `Content-Type`.
    content_type: []u8,
    /// Owned copies of the extra headers.
    extra_headers: []OwnedHeader,
    /// Owned response bytes, moved from the `SchemeResponse`.
    body: OwnedBytes,

    /// One header, copied so the completion can outlive the handler call.
    pub const OwnedHeader = struct {
        /// Owned header name.
        name: []u8,
        /// Owned header value.
        value: []u8,
    };

    /// Deep-copies `resp` (except the body, which is moved) so it can cross a thread boundary.
    pub fn cloneFrom(allocator: Allocator, request_id: RequestId, resp: SchemeResponse) Allocator.Error!QueuedCompletion {
        // Note: on OOM caller still owns `resp.body` until moved at the very end!
        const ct_copy = try allocator.dupe(u8, resp.content_type);
        errdefer allocator.free(ct_copy);

        const hdrs = try allocator.alloc(OwnedHeader, resp.extra_headers.len);
        var initialized: usize = 0;
        errdefer {
            for (hdrs[0..initialized]) |h| {
                allocator.free(h.name);
                allocator.free(h.value);
            }
            allocator.free(hdrs);
        }

        for (resp.extra_headers, 0..) |src_h, idx| {
            const n = try allocator.dupe(u8, src_h.name);
            errdefer allocator.free(n);
            const v = try allocator.dupe(u8, src_h.value);
            hdrs[idx] = .{ .name = n, .value = v };
            initialized += 1;
        }

        return .{
            .request_id = request_id,
            .status_code = resp.status_code,
            .content_type = ct_copy,
            .extra_headers = hdrs,
            .body = resp.body,
        };
    }

    /// Frees the copies and the body.
    pub fn deinit(self: *QueuedCompletion, allocator: Allocator) void {
        allocator.free(self.content_type);
        for (self.extra_headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(self.extra_headers);
        self.body.deinit();
    }
};

/// Callback invoked (on the backend's main thread) for every `tauri://` / `ipc://` / `asset://` hit.
///
/// `onRequest` must either call `completeRequest()` before returning — synchronous handlers such as
/// `zts_bridge` do exactly that — or keep the `RequestId` and complete it from a worker thread;
/// the backend holds the request pending until then (`step()` keeps servicing the UI meanwhile).
pub const SchemeHandler = struct {
    /// Opaque pointer passed back on every call.
    userdata: ?*anyopaque = null,
    /// Handles one request; must complete it now or keep the id for later.
    onRequest: *const fn (userdata: ?*anyopaque, req: SchemeRequest) void,

    /// Invokes `onRequest` with `userdata`.
    pub inline fn call(self: SchemeHandler, req: SchemeRequest) void {
        self.onRequest(self.userdata, req);
    }
};

/// Receives `window.__zts.postMessage(...)` payloads from the page (`ipc://` channel).
///
/// `message` is borrowed for the duration of the call; dupe it if the handler hands it to a queue.
/// Returning is the only acknowledgement the page gets, so a handler that needs to reply should do
/// so through the same IPC channel rather than through the return path.
pub const MessageHandler = struct {
    /// Opaque pointer passed back on every call.
    userdata: ?*anyopaque = null,
    /// Receives one page message; `message` is only valid during the call.
    onMessage: *const fn (userdata: ?*anyopaque, window_id: WindowId, message: []const u8) void,

    /// Invokes `onMessage` with `userdata`.
    pub inline fn call(self: MessageHandler, window_id: WindowId, message: []const u8) void {
        self.onMessage(self.userdata, window_id, message);
    }
};

/// Called after a window has been closed (user clicked the frame button, or the app called
/// `closeWindow()`). By the time it runs the `WindowId` is already invalid, so the handler is for
/// bookkeeping — dropping per-window state, decrementing a "quit when zero" counter — not for
/// cancelling the close.
pub const CloseHandler = struct {
    /// Opaque pointer passed back on every call.
    userdata: ?*anyopaque = null,
    /// Bookkeeping only: the window is already gone when this runs.
    onClose: *const fn (userdata: ?*anyopaque, window_id: WindowId) void,

    /// Invokes `onClose` with `userdata`.
    pub inline fn call(self: CloseHandler, window_id: WindowId) void {
        self.onClose(self.userdata, window_id);
    }
};

/// Kinds of OS-originated window-state changes.
///
/// The OS changed a window behind the app's back (title-bar button, OS shortcut,
/// window manager, display reconfiguration). Native backends push these through
/// `Engine.setWindowStateHandler()` so an upper layer can keep its own bookkeeping in sync
/// instead of answering `is_maximized()` with a stale flag.
pub const WindowStateKind = enum {
    /// Iconified / restored.
    minimized,
    /// Zoomed / unzoomed.
    maximized,
    /// Entered / left native fullscreen.
    fullscreen,
    /// Gained / lost keyboard focus.
    focused,
    /// Mapped / unmapped.
    visible,
    /// Native frame toggled.
    decorated,
    /// User resizing toggled.
    resizable,
    /// Above-others flag toggled by the window manager.
    always_on_top,
    /// Outer position changed (`x` / `y` are logical pixels).
    moved,
    /// Client size changed (`width` / `height` are logical pixels).
    resized,
};

/// One OS-originated window-state change. `value` carries the boolean kinds; `moved` / `resized`
/// use the geometry fields. No borrowed slices, so a backend can queue these across threads.
pub const WindowStateEvent = struct {
    /// Window the change belongs to.
    window_id: WindowId,
    /// Which state changed.
    kind: WindowStateKind,
    /// New boolean value for flag kinds.
    value: bool = false,
    /// Logical-pixel left edge for `moved`.
    x: f64 = 0,
    /// Logical-pixel top edge for `moved`.
    y: f64 = 0,
    /// Logical-pixel width for `resized`.
    width: f64 = 0,
    /// Logical-pixel height for `resized`.
    height: f64 = 0,

    /// Builds a boolean flag change; geometry fields stay zero.
    pub fn boolean(window_id: WindowId, kind: WindowStateKind, value: bool) WindowStateEvent {
        return .{ .window_id = window_id, .kind = kind, .value = value };
    }

    /// Builds a `moved` / `resized` change in CSS logical pixels.
    pub fn geometry(
        window_id: WindowId,
        kind: WindowStateKind,
        x: f64,
        y: f64,
        width: f64,
        height: f64,
    ) WindowStateEvent {
        return .{ .window_id = window_id, .kind = kind, .x = x, .y = y, .width = width, .height = height };
    }
};

/// Receives OS-originated window-state changes. `ev` is passed by value and owns nothing.
pub const WindowStateHandler = struct {
    /// Opaque pointer passed back on every call.
    userdata: ?*anyopaque = null,
    /// Handles one state change.
    onState: *const fn (userdata: ?*anyopaque, ev: WindowStateEvent) void,

    /// Invokes `onState` with `userdata`.
    pub inline fn call(self: WindowStateHandler, ev: WindowStateEvent) void {
        self.onState(self.userdata, ev);
    }
};

/// Image format requested from `captureWindow()`. All backends are required to support `.png`
/// (cairo, `NSBitmapImageRep`, WebView2 `CapturePreview` all encode it natively); the enum exists so
/// a future `.jpeg` can be added without changing the ABI.
pub const CaptureFormat = enum(u32) {
    /// PNG — the only format every backend can encode natively.
    png = 0,
};

/// A finished screen capture: PNG bytes plus the dimensions parsed back out of the IHDR chunk.
///
/// Ownership: `takeCapture()` moves the value to the caller, who must call `deinit()`. The backend
/// never frees bytes it has already handed out, and `closeWindow()` / `deinit()` free anything the
/// caller left behind (verified with `std.testing.allocator`).
pub const Capture = struct {
    /// PNG bytes. Freed by `deinit()`, never by the backend.
    bytes: []u8,
    /// Width parsed from the PNG's IHDR chunk.
    width: u32,
    /// Height parsed from the PNG's IHDR chunk.
    height: u32,
    /// Allocator that owns `bytes`.
    allocator: Allocator,

    /// Takes ownership of `bytes`; returns `error.PlatformFailure` (and frees them) when the buffer
    /// is not a readable PNG, so a broken encoder can never surface as a "0×0 screenshot".
    pub fn initOwned(allocator: Allocator, bytes: []u8) WebviewError!Capture {
        const size = png_header.parseSize(bytes) catch {
            allocator.free(bytes);
            return error.PlatformFailure;
        };
        return .{
            .bytes = bytes,
            .width = size.width,
            .height = size.height,
            .allocator = allocator,
        };
    }

    /// Frees the PNG bytes and poisons the value.
    pub fn deinit(self: *Capture) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Everything a window needs at creation time. Every field has a default, so
/// `.{}` is a valid (and common) configuration.
///
/// String fields are borrowed only until `createWindow()` returns; the backend copies what it keeps.
/// `size` / `min_size` / `position` are in **logical (CSS) pixels**, which is what a HiDPI screen
/// scales for you — the same numbers produce the same layout on every OS.
pub const WindowConfig = struct {
    /// Title bar text.
    title: []const u8 = "Z-Ts Window",
    /// Initial client size in logical pixels.
    size: LogicalSize = .wh(800, 600),
    /// Lower bound for user resizing.
    min_size: ?LogicalSize = null,
    /// Upper bound for user resizing.
    max_size: ?LogicalSize = null,
    /// Initial top-left corner; `null` lets the window manager place it.
    position: ?LogicalPoint = null,
    /// Whether the user may resize the window.
    resizable: bool = true,
    /// Draw the native title bar and frame.
    decorations: bool = true,
    /// Transparent background; needs a compositor.
    transparent: bool = false,
    /// Keep the window above others.
    always_on_top: bool = false,
    /// Map the window immediately; `false` creates it hidden.
    visible: bool = true,
    /// Start fullscreen.
    fullscreen: bool = false,
    /// Allow the WebView inspector for this window.
    devtools: bool = false,
    /// Painted before the first frame, so a dark theme does not flash white.
    background_color: ?Color = null,
    /// Requested title-bar appearance (shared `zts_foundation.Theme` ordinal).
    theme: foundation.Theme = .system,
    /// Optional native parent widget/view handle (`*GtkWidget` / `NSView*` / `HWND`) for embedding
    /// a WebView inside an existing game engine / broadcast dock window!
    parent_native_handle: ?*anyopaque = null,
    /// UserScripts injected at `DOCUMENT_START` before any page `<script>` executes.
    init_scripts: []const []const u8 = &.{},
    /// URL to open first; `null` means `about:blank` until `navigate()`.
    initial_url: ?[]const u8 = null,
    /// Inline HTML to load first; overrides `initial_url` when set.
    initial_html: ?[]const u8 = null,
    /// P1 #10 — declarative window options carried from `tauri.conf.json`.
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
    /// `windowEffects` kept as raw JSON text for the backend to interpret.
    window_effects_json: ?[]const u8 = null,
};

/// flatten a `WindowConfig` into the scalar record every backend stores. String
/// options are hashed so no borrow of the caller's config outlives `createWindow`.
pub fn creationOptions(cfg: WindowConfig) WindowCreationOptions {
    return .{
        .theme = cfg.theme,
        .center = cfg.center,
        .maximized = cfg.maximized,
        .skip_taskbar = cfg.skip_taskbar,
        .always_on_bottom = cfg.always_on_bottom,
        .focus = cfg.focus,
        .content_protected = cfg.content_protected,
        .drag_drop_enabled = cfg.drag_drop_enabled,
        .zoom_hotkeys_enabled = cfg.zoom_hotkeys_enabled,
        .hidden_title = cfg.hidden_title,
        .title_bar_style_hash = std.hash.Wyhash.hash(0, cfg.title_bar_style),
        .user_agent_hash = if (cfg.user_agent) |ua| std.hash.Wyhash.hash(0, ua) else 0,
        .tabbing_identifier_hash = if (cfg.tabbing_identifier) |t| std.hash.Wyhash.hash(0, t) else 0,
        .visible_on_all_workspaces = cfg.visible_on_all_workspaces,
        .window_effects_hash = if (cfg.window_effects_json) |j| std.hash.Wyhash.hash(0, j) else 0,
    };
}

/// Fixed stack buffer allocator that spills to `fallback` when exhausted (replaces removed `std.heap.stackFallback` in Zig 0.17.1).
pub fn StackFallbackAllocator(comptime size: usize) type {
    return struct {
        const Self = @This();

        buf: [size]u8 = undefined,
        end: usize = 0,
        fallback: std.mem.Allocator,

        /// Initializes the allocator with `fallback` for allocations that exceed `size`.
        pub fn init(fallback: std.mem.Allocator) Self {
            return .{ .fallback = fallback };
        }

        /// Returns a `std.mem.Allocator` backed by the stack buffer first, then `fallback`.
        pub fn allocator(self: *Self) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = resize,
                    .remap = remap,
                    .free = free,
                },
            };
        }

        inline fn ownsPtr(self: *const Self, ptr: [*]u8) bool {
            const addr = @intFromPtr(ptr);
            const start = @intFromPtr(&self.buf);
            return addr >= start and addr < start + self.buf.len;
        }

        fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const ptr_align = alignment.toByteUnits();
            const off = std.mem.alignPointerOffset(self.buf[self.end..].ptr, ptr_align);
            if (off) |adj| {
                const start = self.end + adj;
                if (n <= self.buf.len -| start) {
                    self.end = start + n;
                    return self.buf[start..].ptr;
                }
            }
            return self.fallback.rawAlloc(n, alignment, ra);
        }

        fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_size: usize, ra: usize) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.ownsPtr(buf.ptr)) {
                if (new_size <= buf.len) {
                    if (buf.ptr + buf.len == self.buf[self.end..].ptr) self.end -= buf.len - new_size;
                    return true;
                }
                if (buf.ptr + buf.len == self.buf[self.end..].ptr) {
                    const add = new_size - buf.len;
                    if (add <= self.buf.len - self.end) {
                        self.end += add;
                        return true;
                    }
                }
                return false;
            }
            return self.fallback.rawResize(buf, alignment, new_size, ra);
        }

        fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_size: usize, ra: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.ownsPtr(buf.ptr)) return if (resize(ctx, buf, alignment, new_size, ra)) buf.ptr else null;
            return self.fallback.rawRemap(buf, alignment, new_size, ra);
        }

        fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.ownsPtr(buf.ptr)) {
                if (buf.ptr + buf.len == self.buf[self.end..].ptr) self.end -= buf.len;
                return;
            }
            self.fallback.rawFree(buf, alignment, ra);
        }
    };
}

test "StackFallbackAllocator uses stack buffer then spills cleanly to fallback" {
    var sfb = StackFallbackAllocator(64).init(std.testing.allocator);
    const a = sfb.allocator();
    const small = try a.alloc(u8, 16);
    try std.testing.expect(sfb.ownsPtr(small.ptr));
    const big = try a.alloc(u8, 128);
    try std.testing.expect(!sfb.ownsPtr(big.ptr));
    a.free(big);
    a.free(small);
}
