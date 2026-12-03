//! Native macOS Backend — `Cocoa` (`NSApplication` / `NSWindow`) + `WKWebView`.
//!
//! Public Zig wrapper around the Objective-C shim in [`macos_shim.m`](macos_shim.m). The entire
//! Objective-C / AppKit surface is flattened into a handful of `zts_macos_*` C functions so this
//! module stays pure Zig (no `@cImport`, no `addTranslateC`, no Objective-C runtime calls) and
//! mirrors [`linux.zig`](linux.zig) one-for-one.
//!
//! Architecture & Safety Guarantees:
//! 1. **Step-driven event loop**: `step(.blocking / .poll)` pumps exactly one AppKit run-loop
//!    iteration; `wakeup()` posts an `NSEventTypeApplicationDefined` event so a blocked
//!    `nextEventMatchingMask:untilDate:distantFuture` returns immediately (no threads, no timers).
//! 2. **`WKURLSchemeTask` isolation**: the raw task object is retained by the shim only. Zig sees a
//!    53-bit generational [`types.RequestId`] plus an opaque `u64` token.
//! 3. **`stopURLSchemeTask:` race immunity**: the shim drops the token the instant WebKit stops a
//!    task, and [`pending.PendingTable`] independently validates the generation counter — a late
//!    worker completion can therefore never resurrect a dead task (zero ABA, zero crash).
//! 4. **CSS top-left ⇔ Cocoa bottom-left** conversion lives in [`coords.zig`](coords.zig) and is
//!    unit-tested on every OS.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const foundation = @import("zts_foundation");
const types = @import("types.zig");
const pending_mod = @import("pending.zig");
pub const coords = @import("coords.zig");

/// Upper bound of request headers forwarded across the C ABI (mirrors real-world browser limits).
const max_headers: usize = 48;

// ---------------------------------------------------------------------------
// Objective-C shim C ABI (`src/webview/macos_shim.m`)
// ---------------------------------------------------------------------------

const shim = struct {
    const SchemeCb = *const fn (
        userdata: ?*anyopaque,
        win: u64,
        token: u64,
        scheme: [*:0]const u8,
        method: [*:0]const u8,
        uri: [*:0]const u8,
        names: [*]const ?[*:0]const u8,
        values: [*]const ?[*:0]const u8,
        count: usize,
        body: ?[*]const u8,
        body_len: usize,
    ) callconv(.c) void;

    const MessageCb = *const fn (userdata: ?*anyopaque, win: u64, json: [*:0]const u8) callconv(.c) void;
    const CloseCb = *const fn (userdata: ?*anyopaque, win: u64) callconv(.c) void;
    /// OS-originated window-state change from `ZtsWindowDelegate`.
    const StateCb = *const fn (
        userdata: ?*anyopaque,
        win: u64,
        kind: c_int,
        value: c_int,
        x: f64,
        y: f64,
        w: f64,
        h: f64,
    ) callconv(.c) void;

    extern fn zts_macos_backend_new(regular: c_int) ?*anyopaque;
    extern fn zts_macos_backend_free(h: ?*anyopaque) void;
    extern fn zts_macos_step(h: ?*anyopaque, block: c_int) c_int;
    extern fn zts_macos_wakeup(h: ?*anyopaque) void;
    extern fn zts_macos_request_quit(h: ?*anyopaque) void;
    extern fn zts_macos_quit_requested(h: ?*anyopaque) c_int;
    extern fn zts_macos_preflight_count(h: ?*anyopaque) u64;
    extern fn zts_macos_set_callbacks(
        h: ?*anyopaque,
        msg_userdata: ?*anyopaque,
        msg_cb: MessageCb,
        close_userdata: ?*anyopaque,
        close_cb: CloseCb,
        state_userdata: ?*anyopaque,
        state_cb: StateCb,
    ) void;
    extern fn zts_macos_screen_visible_frame(h: ?*anyopaque, x: ?*f64, y: ?*f64, w: ?*f64, ht: ?*f64) void;

    extern fn zts_macos_register_scheme(h: ?*anyopaque, scheme: [*:0]const u8, userdata: ?*anyopaque, cb: SchemeCb) void;
    extern fn zts_macos_scheme_respond(
        h: ?*anyopaque,
        token: u64,
        status: c_int,
        content_type: [*:0]const u8,
        names: [*]const ?[*:0]const u8,
        values: [*]const ?[*:0]const u8,
        count: usize,
        body: ?[*]const u8,
        body_len: usize,
    ) void;
    extern fn zts_macos_scheme_fail(h: ?*anyopaque, token: u64) void;

    extern fn zts_macos_window_new(
        h: ?*anyopaque,
        title: [*:0]const u8,
        width: f64,
        height: f64,
        resizable: c_int,
        decorations: c_int,
        transparent: c_int,
        always_on_top: c_int,
        visible: c_int,
        fullscreen: c_int,
        devtools: c_int,
        has_pos: c_int,
        pos_x: f64,
        pos_y: f64,
        parent_nsview: ?*anyopaque,
        url: ?[*:0]const u8,
        html: ?[*:0]const u8,
    ) u64;
    extern fn zts_macos_window_close(h: ?*anyopaque, ident: u64) c_int;
    extern fn zts_macos_window_native(h: ?*anyopaque, ident: u64) ?*anyopaque;
    /// Overlay embedding: 1 when resized, 0 when the window is not embedded.
    extern fn zts_macos_window_fit_parent(h: ?*anyopaque, ident: u64) c_int;
    extern fn zts_macos_window_frame(h: ?*anyopaque, ident: u64, x: ?*f64, y: ?*f64, w: ?*f64, ht: ?*f64) void;
    extern fn zts_macos_window_set_title(h: ?*anyopaque, ident: u64, title: [*:0]const u8) void;
    extern fn zts_macos_window_set_size(h: ?*anyopaque, ident: u64, width: f64, height: f64) void;
    extern fn zts_macos_window_set_min_size(h: ?*anyopaque, ident: u64, enabled: c_int, width: f64, height: f64) void;
    extern fn zts_macos_window_set_max_size(h: ?*anyopaque, ident: u64, enabled: c_int, width: f64, height: f64) void;
    extern fn zts_macos_window_set_position(h: ?*anyopaque, ident: u64, x: f64, y: f64) void;
    extern fn zts_macos_window_set_resizable(h: ?*anyopaque, ident: u64, value: c_int) void;
    extern fn zts_macos_window_set_minimized(h: ?*anyopaque, ident: u64, value: c_int) void;
    extern fn zts_macos_window_set_maximized(h: ?*anyopaque, ident: u64, value: c_int) void;
    extern fn zts_macos_window_set_fullscreen(h: ?*anyopaque, ident: u64, value: c_int) void;
    extern fn zts_macos_window_set_visible(h: ?*anyopaque, ident: u64, value: c_int) void;
    extern fn zts_macos_window_set_decorations(h: ?*anyopaque, ident: u64, value: c_int) void;
    extern fn zts_macos_apply_extras(h: ?*anyopaque, ident: u64, below: c_int, protect: c_int, all_spaces: c_int, accepts_input: c_int) void;
    extern fn zts_macos_apply_creation_options(h: ?*anyopaque, ident: u64, hidden_title: c_int, style: [*:0]const u8, user_agent: ?[*:0]const u8, tabbing: ?[*:0]const u8) void;

    // -- `plugin:window` P1 #8 extras (`WindowExtrasSnapshot`) -----------------
    // Ordinals are the shared `zts_foundation` enum values; the shim's C switch table mirrors
    // them, and the "macOS shim ordinals" test below pins the hand-off.
    /// App-wide `NSApp.appearance` (`Theme`: system=0, dark=1, light=2).
    extern fn zts_macos_set_theme(theme: c_int) void;
    /// Per-window `[NSWindow setBackgroundColor:]`; `set == 0` restores the default/transparent clear.
    extern fn zts_macos_window_set_background(h: ?*anyopaque, ident: u64, set: c_int, r: c_int, g: c_int, b: c_int, a: c_int) void;
    /// App-wide `NSApp.dockTile.badgeLabel`; `has_count == 0` clears it.
    extern fn zts_macos_set_badge_count(h: ?*anyopaque, has_count: c_int, count: c_uint) void;
    /// App-wide `[NSApp setApplicationIconImage:]` built from packed RGBA8 (`NSBitmapImageRep`).
    /// `rgba == null` restores the bundle icon (`setApplicationIconImage:nil`).
    extern fn zts_macos_set_application_icon(h: ?*anyopaque, rgba: ?[*]const u8, len: usize, width: c_uint, height: c_uint) c_int;
    /// App-wide Dock-tile progress indicator (`ProgressStatus`: none=0 … error=4).
    extern fn zts_macos_set_progress(h: ?*anyopaque, status: c_int, has_value: c_int, value: c_int) void;
    /// `NSCursor` selector for `CursorIcon` (shared ordinals 0..13).
    extern fn zts_macos_set_cursor_icon(h: ?*anyopaque, ident: u64, icon: c_int) void;
    /// `CGWarpMouseCursorPosition`; x/y are physical pixels from the WebView's CSS top-left.
    extern fn zts_macos_set_cursor_position(h: ?*anyopaque, ident: u64, x: f64, y: f64) void;
    /// `CGAssociateMouseAndMouseCursorPosition(!grab)`.
    extern fn zts_macos_set_cursor_grab(grab: c_int) void;
    /// Pairs `CGDisplayHideCursor` / `CGDisplayShowCursor` (app-wide, as AppKit cursors are).
    extern fn zts_macos_set_cursor_visible(h: ?*anyopaque, visible: c_int) void;
    /// `[NSApp requestUserAttention:]` (`AttentionType`: critical=1, informational=2).
    extern fn zts_macos_request_attention(kind: c_int) void;
    /// `[NSWindow setHasShadow:]`.
    extern fn zts_macos_window_set_shadow(h: ?*anyopaque, ident: u64, has_shadow: c_int) void;
    /// `NSVisualEffectView` behind the WebView (`Effect`: none=0 … tabbed=4).
    extern fn zts_macos_window_set_effect(h: ?*anyopaque, ident: u64, effect: c_int) void;
    /// Closest AppKit approximation (no per-window Dock entry exists).
    extern fn zts_macos_window_set_skip_taskbar(h: ?*anyopaque, ident: u64, skip: c_int) void;
    extern fn zts_macos_window_set_always_on_top(h: ?*anyopaque, ident: u64, value: c_int) void;
    extern fn zts_macos_window_set_focus(h: ?*anyopaque, ident: u64) void;
    extern fn zts_macos_window_start_drag(h: ?*anyopaque, ident: u64) void;
    extern fn zts_macos_window_add_init_script(h: ?*anyopaque, ident: u64, script: [*:0]const u8) void;
    extern fn zts_macos_window_eval_js(h: ?*anyopaque, ident: u64, script: [*:0]const u8) void;
    extern fn zts_macos_window_navigate(h: ?*anyopaque, ident: u64, url: [*:0]const u8) void;
    extern fn zts_macos_window_load_html(h: ?*anyopaque, ident: u64, html: [*:0]const u8, base_url: ?[*:0]const u8) void;
    extern fn zts_macos_window_open_devtools(h: ?*anyopaque, ident: u64) void;

    /// Screenshot completion: `bytes == null` means the render failed.
    const CaptureCb = *const fn (userdata: ?*anyopaque, win: u64, bytes: ?*const anyopaque, len: usize) callconv(.c) void;
    extern fn zts_macos_window_capture(h: ?*anyopaque, ident: u64, userdata: ?*anyopaque, cb: CaptureCb) void;
};

// ---------------------------------------------------------------------------
// Records
// ---------------------------------------------------------------------------

const MacWindow = struct {
    /// Opaque `unsigned long long` identity minted by the shim (1-based).
    native: u64,
    /// Overlay embedding: `true` when the `WKWebView` lives in a host-provided `NSView`.
    embedded: bool = false,
    min_size: ?types.LogicalSize,
    max_size: ?types.LogicalSize,
    /// last complete P1 #8 intent snapshot received from `core.Host`.
    extras: types.WindowExtrasSnapshot = .{},
    /// scalar record of every `WindowConfig` option applied at creation.
    creation: types.WindowCreationOptions = .{},
};

const SchemeSlot = struct {
    backend: *MacOsBackend,
    handler: types.SchemeHandler,
    scheme_z: [:0]u8,
};

/// A scheme request parked in the shim's token table; only `(backend, token)` crosses threads.
const PendingToken = struct {
    backend: *MacOsBackend,
    token: u64,

    fn cancel(self: PendingToken) void {
        shim.zts_macos_scheme_fail(self.backend.handle, self.token);
    }
};

/// In-flight / finished-but-uncollected `takeSnapshotWithConfiguration:` render.
/// Heap-owned because WebKit can deliver the completion handler after the window was closed.
const SnapshotSlot = struct {
    backend: *MacOsBackend,
    win_id: types.WindowId,
    bytes: ?[]u8 = null,
    done: bool = false,
    failed: bool = false,
    /// Window closed (or superseded) before the completion handler ran: free the result silently.
    discard: bool = false,

    fn destroy(self: *SnapshotSlot) void {
        const backend = self.backend;
        for (backend.snapshots.items, 0..) |candidate, idx| {
            if (candidate == self) {
                _ = backend.snapshots.swapRemove(idx);
                break;
            }
        }
        if (self.bytes) |b| backend.allocator.free(b);
        backend.allocator.destroy(self);
    }
};

fn sameWindow(a: types.WindowId, b: types.WindowId) bool {
    return a.index == b.index and a.generation == b.generation;
}

// ---------------------------------------------------------------------------
// `WindowExtrasSnapshot` → shim argument policy
//
// The snapshot is complete state, not a delta: `core.Host` re-sends every field after EVERY
// setter. AppKit treats some requests as one-shot or app-wide, so pushing them unconditionally
// would warp the pointer on an unrelated `set_size`, restart Dock attention, or clear another
// window's badge. These pure helpers decide when a field is a real transition; the native state
// remains in `MacWindow.extras` so callers can still inspect the last intent.
// ---------------------------------------------------------------------------

/// Percentages outside 0..100 are ignored by `NSProgressIndicator`; clamp like tao does.
fn progressPercent(value: ?u8) c_int {
    return if (value) |v| @intCast(@min(v, 100)) else 0;
}

/// The Dock badge is a string label; `null` means "no badge".
fn badgeNumber(count: ?u32) c_uint {
    return count orelse 0;
}

/// `set_cursor_position` is one-shot: only warp when the requested physical point changed.
fn cursorPositionChanged(prev: types.WindowExtrasSnapshot, next: types.WindowExtrasSnapshot) bool {
    return prev.cursor_x != next.cursor_x or prev.cursor_y != next.cursor_y;
}

/// `requestUserAttention:` bounces the Dock icon; do not re-fire it for every unrelated setter.
fn attentionRequested(prev: foundation.AttentionType, next: foundation.AttentionType) ?foundation.AttentionType {
    if (next == .none) return null;
    if (prev == next) return null;
    return next;
}

/// Background is per-window and idempotent, but avoid a needless WebView transparency flip.
fn backgroundChanged(prev: types.WindowExtrasSnapshot, next: types.WindowExtrasSnapshot) bool {
    if (prev.bg_set != next.bg_set) return true;
    if (!next.bg_set) return false;
    return prev.bg_r != next.bg_r or prev.bg_g != next.bg_g or
        prev.bg_b != next.bg_b or prev.bg_a != next.bg_a;
}

/// Native `NSWindow` frame in Cocoa coordinates (origin = bottom-left, Y grows upwards).
pub const CocoaFrame = struct {
    /// Left edge, in Cocoa points.
    x: f64 = 0,
    /// Bottom edge (Cocoa's origin is bottom-left).
    y: f64 = 0,
    /// Width in points.
    width: f64 = 0,
    /// Height in points.
    height: f64 = 0,
};

/// Cocoa (`NSApplication` / `NSWindow`) + `WKWebView` backend. The Objective-C side lives in
/// `macos_shim.m` behind a C ABI, so Zig never needs the Objective-C runtime headers.
pub const MacOsBackend = struct {
    /// fan out one OS-originated window-state change. A missing handler is a no-op,
    /// so backends can emit unconditionally from native callbacks.
    fn emitState(self: *@This(), ev: types.WindowStateEvent) void {
        if (self.state_handler) |h| h.call(ev);
    }
    /// Allocator for windows, slots and pending tables.
    allocator: Allocator,
    /// IO reactor behind the run-loop wakeups.
    io: Io,
    /// The shim's `ZtsMacosApp*` (an `NSApplication` plus shared configuration).
    handle: *anyopaque,
    /// Hash of the last image successfully installed as the app-wide icon.
    application_icon_hash: ?u64 = null,
    /// Live windows, keyed by handle.
    windows: foundation.HandlePool(MacWindow, .window) = .empty,
    /// Registered `WKURLSchemeHandler`s; WebKit keeps the pointers.
    scheme_slots: std.ArrayList(*SchemeSlot) = .empty,
    /// Scheme requests waiting for `completeRequest`.
    pending: pending_mod.PendingTable(PendingToken) = .{},
    /// Replies queued from worker threads, drained by `step()`.
    completions: pending_mod.CompletionQueue,

    /// Receiver for page `postMessage`, if registered.
    message_handler: ?types.MessageHandler = null,
    /// OS-originated window-state changes (see `WindowStateHandler`).
    state_handler: ?types.WindowStateHandler = null,
    /// Window-closed notification, if registered.
    close_handler: ?types.CloseHandler = null,

    /// Screenshot slots WebKit still owes a completion handler for.
    snapshots: std.ArrayList(*SnapshotSlot) = .empty,

    /// Creates the shared `NSApplication` + `WKWebViewConfiguration` (Dock icon / menu bar enabled).
    pub fn init(allocator: Allocator, io: Io) types.WebviewError!*MacOsBackend {
        return initWithPolicy(allocator, io, true);
    }

    /// Creates the backend without a Dock icon / app menu — used by headless E2E tests so CI never
    /// steals focus or depends on `LSUIElement` bundle metadata.
    pub fn initAccessory(allocator: Allocator, io: Io) types.WebviewError!*MacOsBackend {
        return initWithPolicy(allocator, io, false);
    }

    fn initWithPolicy(allocator: Allocator, io: Io, regular: bool) types.WebviewError!*MacOsBackend {
        const handle = shim.zts_macos_backend_new(if (regular) 1 else 0) orelse return error.DisplayUnavailable;

        const self = allocator.create(MacOsBackend) catch {
            shim.zts_macos_backend_free(handle);
            return error.OutOfMemory;
        };
        self.* = .{
            .allocator = allocator,
            .io = io,
            .handle = handle,
            .completions = pending_mod.CompletionQueue.init(allocator, io),
        };

        shim.zts_macos_set_callbacks(handle, self, onJsMessage, self, onWindowClosed, self, onWindowState);
        return self;
    }

    /// Destroys every window and the shared `NSApplication`.
    pub fn deinit(self: *MacOsBackend) void {
        const alloc = self.allocator;

        // 1. Detach app callbacks FIRST so closing windows cannot re-enter a torn-down Zig backend.
        self.close_handler = null;
        self.message_handler = null;
        self.state_handler = null;
        shim.zts_macos_set_callbacks(self.handle, null, onJsMessage, null, onWindowClosed, null, onWindowState);

        // 2. Cancel every in-flight request (fires `zts_macos_scheme_fail`, a no-op if already dead).
        self.pending.deinitWith(alloc, PendingToken.cancel);
        self.completions.deinit();

        // 3. Close all windows before releasing the shim (the shim owns the NSWindow objects).
        while (true) {
            var it = self.windows.iterator();
            const first = it.next() orelse break;
            _ = shim.zts_macos_window_close(self.handle, first.value_ptr.native);
            _ = self.windows.release(first.handle) catch {};
        }
        self.windows.deinit(alloc);

        for (self.scheme_slots.items) |slot| {
            alloc.free(slot.scheme_z);
            alloc.destroy(slot);
        }
        self.scheme_slots.deinit(alloc);

        // 4. Screenshots: bounded pump so outstanding completion handlers land, then free.
        var pumps: usize = 0;
        while (self.snapshots.items.len > 0 and pumps < 1000) : (pumps += 1) {
            var settled = true;
            for (self.snapshots.items) |slot| {
                if (!slot.done and !slot.failed) settled = false;
            }
            if (settled) break;
            _ = shim.zts_macos_step(self.handle, 0);
        }
        while (self.snapshots.items.len > 0) {
            self.snapshots.items[self.snapshots.items.len - 1].destroy();
        }
        self.snapshots.deinit(alloc);

        shim.zts_macos_backend_free(self.handle);
        alloc.destroy(self);
    }

    // -----------------------------------------------------------------------
    // Event loop
    // -----------------------------------------------------------------------

    /// Runs one turn of the `NSRunLoop`; `.blocking` waits for the next event.
    pub fn step(self: *MacOsBackend, mode: types.StepMode) bool {
        self.drainCompletions();
        if (shim.zts_macos_quit_requested(self.handle) != 0) return false;

        const rc = shim.zts_macos_step(self.handle, if (mode == .blocking) 1 else 0);
        self.drainCompletions();
        return rc != 0;
    }

    /// Posts to the main run loop, so a parked `step` returns.
    pub fn wakeup(self: *MacOsBackend) void {
        shim.zts_macos_wakeup(self.handle);
    }

    /// Marks the app for exit and wakes the loop.
    pub fn requestQuit(self: *MacOsBackend) void {
        shim.zts_macos_request_quit(self.handle);
    }

    /// Whether `requestQuit()` was called.
    pub fn quitRequested(self: *MacOsBackend) bool {
        return shim.zts_macos_quit_requested(self.handle) != 0;
    }

    /// Number of CORS preflights (`OPTIONS`) answered inside the shim instead of reaching Zig.
    /// Exposed for the E2E report + CI marker so preflight coverage is visible in the logs.
    pub fn preflightCount(self: *MacOsBackend) u64 {
        return shim.zts_macos_preflight_count(self.handle);
    }

    // -----------------------------------------------------------------------
    // Screen geometry
    // -----------------------------------------------------------------------

    /// The main screen's visible area, in Cocoa points (menu bar / Dock removed).
    pub fn screenVisibleFrame(self: *MacOsBackend) coords.ScreenFrame {
        var frame = coords.ScreenFrame{};
        shim.zts_macos_screen_visible_frame(self.handle, &frame.x, &frame.y, &frame.width, &frame.height);
        return frame;
    }

    // -----------------------------------------------------------------------
    // Custom URI schemes
    // -----------------------------------------------------------------------

    /// Installs a `WKURLSchemeHandler` for `scheme`.
    pub fn registerScheme(self: *MacOsBackend, scheme: []const u8, handler: types.SchemeHandler) types.WebviewError!void {
        if (scheme.len == 0) return error.InvalidArgument;

        const scheme_z = self.allocator.dupeSentinel(u8, scheme, 0) catch return error.OutOfMemory;
        errdefer self.allocator.free(scheme_z);

        const slot = self.allocator.create(SchemeSlot) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(slot);
        slot.* = .{ .backend = self, .handler = handler, .scheme_z = scheme_z };

        self.scheme_slots.append(self.allocator, slot) catch return error.OutOfMemory;
        shim.zts_macos_register_scheme(self.handle, scheme_z.ptr, slot, onSchemeRequest);
    }

    fn onSchemeRequest(
        userdata: ?*anyopaque,
        native_win: u64,
        token: u64,
        scheme: [*:0]const u8,
        method: [*:0]const u8,
        uri: [*:0]const u8,
        names: [*]const ?[*:0]const u8,
        values: [*]const ?[*:0]const u8,
        count: usize,
        body: ?[*]const u8,
        body_len: usize,
    ) callconv(.c) void {
        const slot: *SchemeSlot = @ptrCast(@alignCast(userdata orelse return));
        const self = slot.backend;

        const win_id = self.windowIdFor(native_win);
        if (!win_id.isValid()) {
            shim.zts_macos_scheme_fail(self.handle, token);
            return;
        }

        var header_buf: [max_headers]types.HeaderPair = undefined;
        const n = @min(count, max_headers);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const name_ptr = names[i] orelse continue;
            const value_ptr = values[i];
            header_buf[i] = .{
                .name = std.mem.span(name_ptr),
                .value = if (value_ptr) |v| std.mem.span(v) else "",
            };
        }

        const body_slice: []const u8 = if (body) |ptr| (if (body_len > 0) ptr[0..body_len] else &.{}) else &.{};

        const req_id = self.pending.insert(
            self.allocator,
            win_id,
            .{ .backend = self, .token = token },
        ) catch {
            shim.zts_macos_scheme_fail(self.handle, token);
            return;
        };

        slot.handler.call(.{
            .request_id = req_id,
            .window_id = win_id,
            .scheme = std.mem.span(scheme),
            .method = std.mem.span(method),
            .uri = std.mem.span(uri),
            .headers = header_buf[0..n],
            .body = body_slice,
        });
    }

    fn onJsMessage(userdata: ?*anyopaque, native_win: u64, json: [*:0]const u8) callconv(.c) void {
        const self: *MacOsBackend = @ptrCast(@alignCast(userdata orelse return));
        const mh = self.message_handler orelse return;
        const win_id = self.windowIdFor(native_win);
        mh.call(win_id, std.mem.span(json));
    }

    /// translate the C ABI ordinal into `WindowStateKind` and fan out. Geometry kinds
    /// carry logical pixels already converted from Cocoa's bottom-left points by the shim.
    fn onWindowState(
        userdata: ?*anyopaque,
        native_win: u64,
        kind: c_int,
        value: c_int,
        x: f64,
        y: f64,
        w: f64,
        h: f64,
    ) callconv(.c) void {
        const self: *MacOsBackend = @ptrCast(@alignCast(userdata orelse return));
        const win_id = self.windowIdFor(native_win);
        if (!win_id.isValid()) return;
        if (kind < 0 or kind > @backingInt(types.WindowStateKind.resized)) return;
        const k: types.WindowStateKind = @fromBackingInt(@intCast(kind));
        switch (k) {
            .moved, .resized => self.emitState(.geometry(win_id, k, x, y, w, h)),
            else => self.emitState(.boolean(win_id, k, value != 0)),
        }
    }

    fn onWindowClosed(userdata: ?*anyopaque, native_win: u64) callconv(.c) void {
        const self: *MacOsBackend = @ptrCast(@alignCast(userdata orelse return));
        const win_id = self.windowIdFor(native_win);
        if (!win_id.isValid()) return;

        _ = self.pending.cancelForWindow(self.allocator, win_id, PendingToken.cancel);
        _ = self.windows.release(win_id) catch {};
        if (self.close_handler) |ch| ch.call(win_id);
    }

    /// Queues `resp` for the main thread (safe from ANY thread) and wakes the AppKit run loop.
    pub fn completeRequest(self: *MacOsBackend, req_id: types.RequestId, resp: types.SchemeResponse) types.WebviewError!void {
        self.completions.push(req_id, resp) catch return error.OutOfMemory;
        self.wakeup();
    }

    fn drainCompletions(self: *MacOsBackend) void {
        while (self.completions.tryPop()) |item_val| {
            var item = item_val;
            defer item.deinit(self.allocator);

            const entry = self.pending.take(item.request_id) orelse continue; // canceled / stale
            self.respondToShim(entry.payload.token, &item) catch {
                shim.zts_macos_scheme_fail(self.handle, entry.payload.token);
            };
        }
    }

    fn respondToShim(self: *MacOsBackend, token: u64, resp: *const types.QueuedCompletion) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const content_type = try arena.dupeSentinel(u8, resp.content_type, 0);

        const names = try arena.alloc(?[*:0]const u8, resp.extra_headers.len);
        const values = try arena.alloc(?[*:0]const u8, resp.extra_headers.len);
        for (resp.extra_headers, 0..) |h, idx| {
            const nz = try arena.dupeSentinel(u8, h.name, 0);
            const vz = try arena.dupeSentinel(u8, h.value, 0);
            names[idx] = nz.ptr;
            values[idx] = vz.ptr;
        }

        const bytes = resp.body.slice();
        shim.zts_macos_scheme_respond(
            self.handle,
            token,
            @intCast(resp.status_code),
            content_type.ptr,
            names.ptr,
            values.ptr,
            resp.extra_headers.len,
            if (bytes.len > 0) bytes.ptr else null,
            bytes.len,
        );
    }

    fn windowIdFor(self: *MacOsBackend, native_win: u64) types.WindowId {
        var it = self.windows.iterator();
        while (it.next()) |slot| {
            if (slot.value_ptr.native == native_win) return slot.handle;
        }
        return .invalid;
    }

    fn requireWindow(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!*MacWindow {
        return self.windows.getPtr(win_id) orelse error.WindowNotFound;
    }

    // -----------------------------------------------------------------------
    // Window lifecycle
    // -----------------------------------------------------------------------

    /// Creates the `NSWindow` and its `WKWebView`.
    pub fn createWindow(self: *MacOsBackend, cfg: types.WindowConfig) types.WebviewError!types.WindowId {
        const alloc = self.allocator;

        // `initial_url` / `initial_html` are loaded AFTER user scripts are installed so that
        // `@documentStart` injection applies to the very first document (same as `linux.zig`).
        const title_z = alloc.dupeSentinel(u8, cfg.title, 0) catch return error.OutOfMemory;
        defer alloc.free(title_z);

        var pos_x: f64 = 0;
        var pos_y: f64 = 0;
        var has_pos: c_int = 0;
        if (cfg.position) |p| {
            has_pos = 1;
            const origin = coords.cssToCocoaOrigin(
                self.screenVisibleFrame(),
                p.x.v,
                p.y.v,
                cfg.size.height.v,
            );
            pos_x = origin.x;
            pos_y = origin.y;
        }

        const native = shim.zts_macos_window_new(
            self.handle,
            title_z.ptr,
            cfg.size.width.v,
            cfg.size.height.v,
            @intFromBool(cfg.resizable),
            @intFromBool(cfg.decorations),
            @intFromBool(cfg.transparent),
            @intFromBool(cfg.always_on_top),
            @intFromBool(cfg.visible),
            @intFromBool(cfg.fullscreen),
            @intFromBool(cfg.devtools),
            has_pos,
            pos_x,
            pos_y,
            cfg.parent_native_handle,
            null,
            null,
        );
        if (native == 0) return error.PlatformFailure;

        const win_id = self.windows.acquire(alloc, .{
            .native = native,
            .embedded = cfg.parent_native_handle != null,
            .min_size = cfg.min_size,
            .max_size = cfg.max_size,
        }) catch {
            _ = shim.zts_macos_window_close(self.handle, native);
            return error.OutOfMemory;
        };

        if (cfg.min_size) |ms| {
            shim.zts_macos_window_set_min_size(self.handle, native, 1, ms.width.v, ms.height.v);
        }
        if (cfg.max_size) |xs| {
            shim.zts_macos_window_set_max_size(self.handle, native, 1, xs.width.v, xs.height.v);
        }

        for (cfg.init_scripts) |script| {
            self.addInitScript(win_id, script) catch {};
        }

        if (cfg.initial_html) |html| {
            try self.loadHtml(win_id, html, cfg.initial_url);
        } else if (cfg.initial_url) |url| {
            try self.navigate(win_id, url);
        }

        return win_id;
    }

    /// Closes the window and frees its slot.
    pub fn closeWindow(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        const native = w.native;

        _ = self.pending.cancelForWindow(self.allocator, win_id, PendingToken.cancel);
        self.dropSnapshots(win_id);
        _ = self.windows.release(win_id) catch {};
        if (shim.zts_macos_window_close(self.handle, native) == 0) return error.WindowNotFound;
        // `zts_macos_window_close` detaches the delegate before `[window close]`, so
        // `windowWillClose:` cannot report this close. Do it here, matching Win32, so the
        // registry and native menu wrappers forget the window on every backend.
        if (self.close_handler) |ch| ch.call(win_id);
    }

    /// The `NSView*` for `win_id`, or `null`.
    pub fn nativeHandle(self: *MacOsBackend, win_id: types.WindowId) ?*anyopaque {
        const w = self.windows.getPtr(win_id) orelse return null;
        return shim.zts_macos_window_native(self.handle, w.native);
    }

    // -----------------------------------------------------------------------
    // Screenshot capture (`M5-04`) — asynchronous, completed by `step(.poll)`
    // -----------------------------------------------------------------------

    /// Queues `takeSnapshotWithConfiguration:` for the window's visible viewport.
    pub fn captureWindow(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try self.requireWindow(win_id);

        for (self.snapshots.items) |slot| {
            if (sameWindow(slot.win_id, win_id) and !slot.done) slot.discard = true;
        }

        const slot = self.allocator.create(SnapshotSlot) catch return error.OutOfMemory;
        slot.* = .{ .backend = self, .win_id = win_id };
        self.snapshots.append(self.allocator, slot) catch {
            self.allocator.destroy(slot);
            return error.OutOfMemory;
        };

        shim.zts_macos_window_capture(self.handle, w.native, slot, onCaptureReady);
    }

    /// Collects a finished render, or `null` while WebKit is still rasterising.
    pub fn takeCapture(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!?types.Capture {
        _ = self.windows.getPtr(win_id) orelse return error.WindowNotFound;

        for (self.snapshots.items) |slot| {
            if (!sameWindow(slot.win_id, win_id) or slot.discard) continue;
            if (!slot.done and !slot.failed) return null;

            const failed = slot.failed or slot.bytes == null;
            const owned: ?[]u8 = slot.bytes;
            slot.bytes = null;
            slot.destroy();
            if (failed) return error.PlatformFailure;
            return try types.Capture.initOwned(self.allocator, owned.?);
        }
        return null;
    }

    fn dropSnapshots(self: *MacOsBackend, win_id: types.WindowId) void {
        var idx: usize = 0;
        while (idx < self.snapshots.items.len) {
            const slot = self.snapshots.items[idx];
            if (sameWindow(slot.win_id, win_id)) {
                slot.destroy();
                continue;
            }
            idx += 1;
        }
    }

    fn onCaptureReady(userdata: ?*anyopaque, _: u64, bytes: ?*const anyopaque, len: usize) callconv(.c) void {
        const slot: *SnapshotSlot = @ptrCast(@alignCast(userdata orelse return));
        const raw = bytes orelse {
            slot.failed = true;
            return;
        };
        if (len == 0) {
            slot.failed = true;
            return;
        }
        if (slot.discard) {
            slot.failed = true;
            slot.done = true;
            return;
        }

        const src: [*]const u8 = @ptrCast(raw);
        const copy = slot.backend.allocator.dupe(u8, src[0..len]) catch {
            slot.failed = true;
            return;
        };
        if (slot.bytes) |old| slot.backend.allocator.free(old);
        slot.bytes = copy;
        slot.done = true;
    }

    /// Overlay embedding: resize the child `WKWebView` to the host view's bounds.
    /// The shim already installs an autoresizing mask, so this is for hosts that replace their
    /// content view wholesale or want an explicit sync each frame next to `step(.poll)`.
    pub fn fitParent(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        if (!w.embedded) return error.Unsupported;
        if (shim.zts_macos_window_fit_parent(self.handle, w.native) == 0) return error.WindowNotFound;
    }

    // -----------------------------------------------------------------------
    // Window properties
    // -----------------------------------------------------------------------

    /// Calls `setTitle:`.
    pub fn setTitle(self: *MacOsBackend, win_id: types.WindowId, title: []const u8) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        const z = self.allocator.dupeSentinel(u8, title, 0) catch return error.OutOfMemory;
        defer self.allocator.free(z);
        shim.zts_macos_window_set_title(self.handle, w.native, z.ptr);
    }

    /// Calls `setContentSize:` in points.
    pub fn setSize(self: *MacOsBackend, win_id: types.WindowId, size: types.LogicalSize) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_size(self.handle, w.native, size.width.v, size.height.v);
    }

    /// Calls `setContentMinSize:`.
    pub fn setMinSize(self: *MacOsBackend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        w.min_size = size;
        if (size) |ms| {
            shim.zts_macos_window_set_min_size(self.handle, w.native, 1, ms.width.v, ms.height.v);
        } else {
            shim.zts_macos_window_set_min_size(self.handle, w.native, 0, 0, 0);
        }
    }

    /// Calls `setContentMaxSize:`.
    pub fn setMaxSize(self: *MacOsBackend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        w.max_size = size;
        if (size) |xs| {
            shim.zts_macos_window_set_max_size(self.handle, w.native, 1, xs.width.v, xs.height.v);
        } else {
            shim.zts_macos_window_set_max_size(self.handle, w.native, 0, 0, 0);
        }
    }

    /// `pos` is CSS top-left; converted to Cocoa bottom-left using the window's CURRENT height.
    pub fn setPosition(self: *MacOsBackend, win_id: types.WindowId, pos: types.LogicalPoint) types.WebviewError!void {
        const w = try self.requireWindow(win_id);

        var ch: f64 = 0;
        shim.zts_macos_window_frame(self.handle, w.native, null, null, null, &ch);

        const screen = self.screenVisibleFrame();
        const target = coords.cssToCocoaOrigin(screen, pos.x.v, pos.y.v, ch);
        shim.zts_macos_window_set_position(self.handle, w.native, target.x, target.y);
    }

    /// Native Cocoa origin/size of `win_id` (Y grows upwards). Exposed for round-trip verification.
    pub fn cocoaFrame(self: *MacOsBackend, win_id: types.WindowId) ?CocoaFrame {
        const w = self.windows.getPtr(win_id) orelse return null;
        var out = CocoaFrame{};
        shim.zts_macos_window_frame(self.handle, w.native, &out.x, &out.y, &out.width, &out.height);
        return out;
    }

    /// Toggles the `.resizable` style mask.
    pub fn setResizable(self: *MacOsBackend, win_id: types.WindowId, resizable: bool) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_resizable(self.handle, w.native, @intFromBool(resizable));
    }

    /// Calls `miniaturize:` / `deminiaturize:`.
    pub fn setMinimized(self: *MacOsBackend, win_id: types.WindowId, minimized: bool) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_minimized(self.handle, w.native, @intFromBool(minimized));
    }

    /// Calls `zoom:`.
    pub fn setMaximized(self: *MacOsBackend, win_id: types.WindowId, maximized: bool) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_maximized(self.handle, w.native, @intFromBool(maximized));
    }

    /// Calls `toggleFullScreen:`.
    pub fn setFullscreen(self: *MacOsBackend, win_id: types.WindowId, fullscreen: bool) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_fullscreen(self.handle, w.native, @intFromBool(fullscreen));
    }

    /// Calls `orderFront:` / `orderOut:`.
    pub fn setVisible(self: *MacOsBackend, win_id: types.WindowId, visible: bool) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_visible(self.handle, w.native, @intFromBool(visible));
    }

    /// Toggles `.titled` on the style mask.
    pub fn setDecorations(self: *MacOsBackend, win_id: types.WindowId, decorations: bool) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_decorations(self.handle, w.native, @intFromBool(decorations));
    }

    /// Calls `setLevel:(NSFloatingWindowLevel)`.
    pub fn setAlwaysOnTop(self: *MacOsBackend, win_id: types.WindowId, on_top: bool) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_always_on_top(self.handle, w.native, @intFromBool(on_top));
    }

    /// centre on `NSScreen.mainScreen.visibleFrame`, in CSS logical pixels; `setPosition`
    /// performs the Cocoa Y-flip, so all four backends share one coordinate convention.
    pub fn centerWindow(self: *MacOsBackend, win_id: types.WindowId, size: types.LogicalSize) types.WebviewError!void {
        const screen = self.screenVisibleFrame();
        try self.setPosition(win_id, .xy(
            (screen.width - size.width.v) / 2.0,
            (screen.height - size.height.v) / 2.0,
        ));
        (try self.requireWindow(win_id)).creation.center = true;
    }

    /// Cocoa honours `theme`, `hiddenTitle`, `titleBarStyle`, `userAgent` and
    /// `tabbingIdentifier`; the rest stay in the scalar record for 3-OS parity.
    pub fn applyWindowCreationOptions(self: *MacOsBackend, win_id: types.WindowId, cfg: types.WindowConfig) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        w.creation = types.creationOptions(cfg);
        // Theme is app-wide in AppKit (`NSApp.appearance`), exactly like upstream tao. Record the
        // applied value so a later runtime setter compares against the real native state instead
        // of the snapshot default (`system`) and can switch back to system.
        shim.zts_macos_set_theme(@backingInt(cfg.theme));
        w.extras.theme = cfg.theme;
        const style = self.allocator.dupeSentinel(u8, cfg.title_bar_style, 0) catch return error.OutOfMemory;
        defer self.allocator.free(style);
        const ua = if (cfg.user_agent) |v| self.allocator.dupeSentinel(u8, v, 0) catch return error.OutOfMemory else null;
        defer if (ua) |v| self.allocator.free(v);
        const tab = if (cfg.tabbing_identifier) |v| self.allocator.dupeSentinel(u8, v, 0) catch return error.OutOfMemory else null;
        defer if (tab) |v| self.allocator.free(v);
        shim.zts_macos_apply_creation_options(
            self.handle,
            w.native,
            @intFromBool(cfg.hidden_title),
            style.ptr,
            if (ua) |v| v.ptr else null,
            if (tab) |v| v.ptr else null,
        );
    }

    /// push the OS-supported flags through the Cocoa shim; the full snapshot stays in
    /// `MacWindow.extras` so every platform reports the same intent back to Zig.
    ///
    /// AppKit is app-wide for appearance, the Dock badge/progress and user attention (upstream
    /// tao has the same limitation), so those are forwarded only on a real transition. Cursor
    /// visibility/warp are one-shot pointer actions and are likewise transition-gated.
    pub fn applyWindowExtras(self: *MacOsBackend, win_id: types.WindowId, extras: types.WindowExtrasSnapshot) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        const prev = w.extras;
        w.extras = extras;
        w.extras.icon_rgba = null;

        shim.zts_macos_apply_extras(
            self.handle,
            w.native,
            @intFromBool(extras.always_on_bottom),
            @intFromBool(extras.content_protected),
            @intFromBool(extras.visible_on_all_workspaces),
            @intFromBool(extras.enabled and !extras.ignore_cursor_events),
        );

        // App-wide title-bar appearance (`NSAppearanceNameDarkAqua` / `NSAppearanceNameAqua`).
        if (prev.theme != extras.theme) {
            shim.zts_macos_set_theme(@backingInt(extras.theme));
        }

        // Cursor shape: `.default` hands control back to WebKit's cursor rects.
        if (prev.cursor_icon != extras.cursor_icon) {
            shim.zts_macos_set_cursor_icon(self.handle, w.native, @backingInt(extras.cursor_icon));
        }
        // Cursor position is physical pixels from the WebView's CSS top-left; warp only on change.
        if (cursorPositionChanged(prev, extras)) {
            shim.zts_macos_set_cursor_position(
                self.handle,
                w.native,
                @floatFromInt(extras.cursor_x),
                @floatFromInt(extras.cursor_y),
            );
        }
        // `CGAssociateMouseAndMouseCursorPosition` is global; gating keeps every transition paired.
        if (prev.cursor_grab != extras.cursor_grab) {
            shim.zts_macos_set_cursor_grab(@intFromBool(extras.cursor_grab));
        }
        // `CGDisplayHideCursor` / `CGDisplayShowCursor` must pair exactly once per transition.
        if (prev.cursor_visible != extras.cursor_visible) {
            shim.zts_macos_set_cursor_visible(self.handle, @intFromBool(extras.cursor_visible));
        }

        // App-wide Dock state: the badge, progress and attention bounce belong to the app, not
        // the window, so only a changed snapshot may update them.
        if (prev.badge_count != extras.badge_count) {
            shim.zts_macos_set_badge_count(
                self.handle,
                @intFromBool(extras.badge_count != null),
                badgeNumber(extras.badge_count),
            );
        }
        if (prev.progress_status != extras.progress_status or prev.progress_value != extras.progress_value) {
            shim.zts_macos_set_progress(
                self.handle,
                @backingInt(extras.progress_status),
                @intFromBool(extras.progress_value != null),
                progressPercent(extras.progress_value),
            );
        }
        if (attentionRequested(prev.user_attention, extras.user_attention)) |kind| {
            shim.zts_macos_request_attention(@backingInt(kind));
        }

        // `set_icon`: AppKit has no per-window icon. The Dock icon is app-wide, so compare
        // against the last icon applied by any window, not this window's last snapshot.
        if (extras.icon_update) {
            if (extras.icon_rgba) |rgba| {
                if (self.application_icon_hash != extras.icon_hash) {
                    if (shim.zts_macos_set_application_icon(self.handle, rgba.ptr, rgba.len, extras.icon_width, extras.icon_height) == 0)
                        return error.PlatformFailure;
                    self.application_icon_hash = extras.icon_hash;
                }
            } else if (self.application_icon_hash != null) {
                if (shim.zts_macos_set_application_icon(self.handle, null, 0, 0, 0) == 0) return error.PlatformFailure;
                self.application_icon_hash = null;
            }
        }

        // Per-window Cocoa appearance.
        if (prev.shadow != extras.shadow) {
            shim.zts_macos_window_set_shadow(self.handle, w.native, @intFromBool(extras.shadow));
        }
        if (prev.effect != extras.effect) {
            shim.zts_macos_window_set_effect(self.handle, w.native, @backingInt(extras.effect));
        }
        // AppKit has no per-window Dock entry; the shim maps this to its closest approximation.
        if (prev.skip_taskbar != extras.skip_taskbar) {
            shim.zts_macos_window_set_skip_taskbar(self.handle, w.native, @intFromBool(extras.skip_taskbar));
        }
        if (backgroundChanged(prev, extras)) {
            shim.zts_macos_window_set_background(
                self.handle,
                w.native,
                @intFromBool(extras.bg_set),
                extras.bg_r,
                extras.bg_g,
                extras.bg_b,
                extras.bg_a,
            );
        }
    }

    /// Calls `makeKeyAndOrderFront:` on the main thread.
    pub fn setFocus(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_set_focus(self.handle, w.native);
    }

    /// Calls `performWindowDragWithEvent:` semantics via the shim.
    pub fn startDrag(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_start_drag(self.handle, w.native);
    }

    // -----------------------------------------------------------------------
    // Web content
    // -----------------------------------------------------------------------

    /// Adds a `WKUserScript` at document start.
    pub fn addInitScript(self: *MacOsBackend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        const z = self.allocator.dupeSentinel(u8, script, 0) catch return error.OutOfMemory;
        defer self.allocator.free(z);
        shim.zts_macos_window_add_init_script(self.handle, w.native, z.ptr);
    }

    /// Calls `evaluateJavaScript:completionHandler:`.
    pub fn evalJs(self: *MacOsBackend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
        if (script.len == 0) return;
        const w = try self.requireWindow(win_id);
        const z = self.allocator.dupeSentinel(u8, script, 0) catch return error.OutOfMemory;
        defer self.allocator.free(z);
        shim.zts_macos_window_eval_js(self.handle, w.native, z.ptr);
    }

    /// Calls `loadRequest:` with an `NSURLRequest`.
    pub fn navigate(self: *MacOsBackend, win_id: types.WindowId, url: []const u8) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        const z = self.allocator.dupeSentinel(u8, url, 0) catch return error.OutOfMemory;
        defer self.allocator.free(z);
        shim.zts_macos_window_navigate(self.handle, w.native, z.ptr);
    }

    /// Calls `loadHTMLString:baseURL:`.
    pub fn loadHtml(self: *MacOsBackend, win_id: types.WindowId, html: []const u8, base_uri: ?[]const u8) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        const hz = self.allocator.dupeSentinel(u8, html, 0) catch return error.OutOfMemory;
        defer self.allocator.free(hz);
        const bz = if (base_uri) |b| (self.allocator.dupeSentinel(u8, b, 0) catch return error.OutOfMemory) else null;
        defer if (bz) |s| self.allocator.free(s);
        shim.zts_macos_window_load_html(self.handle, w.native, hz.ptr, if (bz) |s| s.ptr else null);
    }

    /// Opens the Safari Web Inspector.
    pub fn openDevtools(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try self.requireWindow(win_id);
        shim.zts_macos_window_open_devtools(self.handle, w.native);
    }
};

// ============================================================================
// Pure helper tests (run on every host, no Aqua session required)
// ============================================================================

test "progressPercent clamps percentages and treats null as zero" {
    try testing.expectEqual(@as(c_int, 0), progressPercent(null));
    try testing.expectEqual(@as(c_int, 0), progressPercent(0));
    try testing.expectEqual(@as(c_int, 1), progressPercent(1));
    try testing.expectEqual(@as(c_int, 42), progressPercent(42));
    try testing.expectEqual(@as(c_int, 100), progressPercent(100));
    try testing.expectEqual(@as(c_int, 100), progressPercent(101));
    try testing.expectEqual(@as(c_int, 100), progressPercent(255));
}

test "badgeNumber maps null to zero and preserves every count" {
    try testing.expectEqual(@as(c_uint, 0), badgeNumber(null));
    try testing.expectEqual(@as(c_uint, 0), badgeNumber(0));
    try testing.expectEqual(@as(c_uint, 7), badgeNumber(7));
    try testing.expectEqual(@as(c_uint, 4_294_967_295), badgeNumber(std.math.maxInt(u32)));
}

test "cursorPositionChanged only fires on an actual coordinate transition" {
    const base: types.WindowExtrasSnapshot = .{ .cursor_x = 10, .cursor_y = 20 };
    try testing.expect(!cursorPositionChanged(base, base));
    try testing.expect(!cursorPositionChanged(base, .{ .cursor_x = 10, .cursor_y = 20 }));
    try testing.expect(cursorPositionChanged(base, .{ .cursor_x = 11, .cursor_y = 20 }));
    try testing.expect(cursorPositionChanged(base, .{ .cursor_x = 10, .cursor_y = 21 }));
    try testing.expect(!cursorPositionChanged(.{}, .{}));
}

test "attentionRequested ignores repeats and the none state" {
    try testing.expectEqual(
        @as(?foundation.AttentionType, null),
        attentionRequested(.critical, .critical),
    );
    try testing.expectEqual(
        @as(?foundation.AttentionType, null),
        attentionRequested(.none, .none),
    );
    try testing.expectEqual(
        @as(?foundation.AttentionType, .informational),
        attentionRequested(.critical, .informational),
    );
    try testing.expectEqual(
        @as(?foundation.AttentionType, null),
        attentionRequested(.critical, .none),
    );
}

test "backgroundChanged treats an unset colour as default state" {
    const unset: types.WindowExtrasSnapshot = .{};
    try testing.expect(!backgroundChanged(unset, unset));
    try testing.expect(backgroundChanged(unset, .{ .bg_set = true, .bg_a = 255 }));
    const set: types.WindowExtrasSnapshot = .{ .bg_set = true, .bg_r = 1, .bg_g = 2, .bg_b = 3, .bg_a = 255 };
    try testing.expect(!backgroundChanged(set, .{ .bg_set = true, .bg_r = 1, .bg_g = 2, .bg_b = 3, .bg_a = 255 }));
    try testing.expect(backgroundChanged(set, .{ .bg_set = true, .bg_r = 4, .bg_g = 2, .bg_b = 3, .bg_a = 255 }));
    try testing.expect(backgroundChanged(set, .{ .bg_set = true, .bg_r = 1, .bg_g = 2, .bg_b = 3, .bg_a = 128 }));
    try testing.expect(backgroundChanged(set, .{}));
}

test "macOS shim ordinals match the shared foundation enums" {
    // `src/webview/macos_shim.m` switches on these raw ints. Pinning the table here means a
    // reorder in `zts_foundation` becomes a compile-time test failure, not a silent mis-map.
    try testing.expectEqual(@as(u8, 0), @backingInt(foundation.Theme.system));
    try testing.expectEqual(@as(u8, 1), @backingInt(foundation.Theme.dark));
    try testing.expectEqual(@as(u8, 2), @backingInt(foundation.Theme.light));

    try testing.expectEqual(@as(u8, 0), @backingInt(foundation.ProgressStatus.none));
    try testing.expectEqual(@as(u8, 1), @backingInt(foundation.ProgressStatus.normal));
    try testing.expectEqual(@as(u8, 2), @backingInt(foundation.ProgressStatus.indeterminate));
    try testing.expectEqual(@as(u8, 3), @backingInt(foundation.ProgressStatus.paused));
    try testing.expectEqual(@as(u8, 4), @backingInt(foundation.ProgressStatus.@"error"));

    try testing.expectEqual(@as(u8, 1), @backingInt(foundation.AttentionType.critical));
    try testing.expectEqual(@as(u8, 2), @backingInt(foundation.AttentionType.informational));

    try testing.expectEqual(@as(u8, 0), @backingInt(foundation.Effect.none));
    try testing.expectEqual(@as(u8, 1), @backingInt(foundation.Effect.blur));
    try testing.expectEqual(@as(u8, 2), @backingInt(foundation.Effect.acrylic));
    try testing.expectEqual(@as(u8, 3), @backingInt(foundation.Effect.mica));
    try testing.expectEqual(@as(u8, 4), @backingInt(foundation.Effect.tabbed));

    try testing.expectEqual(@as(u16, 0), @backingInt(foundation.CursorIcon.default));
    try testing.expectEqual(@as(u16, 1), @backingInt(foundation.CursorIcon.arrow));
    try testing.expectEqual(@as(u16, 2), @backingInt(foundation.CursorIcon.crosshair));
    try testing.expectEqual(@as(u16, 3), @backingInt(foundation.CursorIcon.hand));
    try testing.expectEqual(@as(u16, 4), @backingInt(foundation.CursorIcon.text));
    try testing.expectEqual(@as(u16, 5), @backingInt(foundation.CursorIcon.move));
    try testing.expectEqual(@as(u16, 6), @backingInt(foundation.CursorIcon.wait));
    try testing.expectEqual(@as(u16, 7), @backingInt(foundation.CursorIcon.help));
    try testing.expectEqual(@as(u16, 8), @backingInt(foundation.CursorIcon.progress));
    try testing.expectEqual(@as(u16, 9), @backingInt(foundation.CursorIcon.not_allowed));
    try testing.expectEqual(@as(u16, 10), @backingInt(foundation.CursorIcon.resize_ew));
    try testing.expectEqual(@as(u16, 11), @backingInt(foundation.CursorIcon.resize_ns));
    try testing.expectEqual(@as(u16, 12), @backingInt(foundation.CursorIcon.grab));
    try testing.expectEqual(@as(u16, 13), @backingInt(foundation.CursorIcon.grabbing));
}

// ============================================================================
// Real Native Cocoa + WKWebView End-to-End Integration Test (GitHub Actions `macos-latest`)
// ============================================================================

test "MacOsBackend renders HTML, injects UserScript, streams binary & JSON over `tauri://` + `ipc://`, and shuts down with 0 leaks" {
    // Accessory activation policy: real window + real WKWebView, but no Dock icon / focus stealing
    // so this runs unattended on CI runners.
    const backend = MacOsBackend.initAccessory(testing.allocator, testing.io) catch |err| switch (err) {
        error.DisplayUnavailable => {
            // Loud skip: `.github/workflows/ci.yml` greps for `OK macos-wk` and FAILS the job when
            // this marker is absent, so the native gate can never silently degrade to a no-op.
            std.debug.print("\n[MacOsBackend E2E] SKIPPED: no Aqua session (DisplayUnavailable)\n", .{});
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer backend.deinit();

    const E2eCtx = struct {
        backend: *MacOsBackend,
        allocator: Allocator,
        final_report: ?[]u8 = null,

        fn onTauriScheme(userdata: ?*anyopaque, req: types.SchemeRequest) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const html =
                \\<!doctype html>
                \\<html><body><script>
                \\(async () => {
                \\  try {
                \\    // 1. Large 96 KiB binary round trip over `ipc://` POST (exercises HTTPBodyStream).
                \\    const tx = new Uint8Array(98304);
                \\    for (let i = 0; i < tx.length; i++) tx[i] = (i * 31 + 7) & 0xff;
                \\    const binRes = await fetch("ipc://localhost/xor", {
                \\      method: "POST",
                \\      headers: { "Content-Type": "application/octet-stream", "X-Test-Token": "zts-42" },
                \\      body: tx,
                \\    });
                \\    const rx = new Uint8Array(await binRes.arrayBuffer());
                \\    const binOk = rx.length === tx.length && rx[0] === (tx[0] ^ 0x5a) && rx[98303] === (tx[98303] ^ 0x5a);
                \\
                \\    // 2. JSON RPC completed from a real background OS worker thread (CompletionQueue).
                \\    const jsonRes = await fetch("ipc://localhost/compute", {
                \\      method: "POST",
                \\      headers: { "Content-Type": "application/json" },
                \\      body: JSON.stringify({ a: 20, b: 22 }),
                \\    });
                \\    const data = await jsonRes.json();
                \\
                \\    window.__ztsPostMessage({
                \\      bootInjected: window.__BOOT_TAG__ === "injected-ok",
                \\      binOk,
                \\      tauriHdr: jsonRes.headers.get("tauri-response"),
                \\      cors: binRes.headers.get("access-control-allow-origin"),
                \\      sum: data.sum,
                \\      ua: navigator.userAgent.indexOf("Mac") >= 0,
                \\    });
                \\  } catch (e) {
                \\    window.__ztsPostMessage({ err: String(e) });
                \\  }
                \\})();
                \\</script></body></html>
            ;
            self.backend.completeRequest(req.request_id, .{
                .status_code = 200,
                .content_type = "text/html; charset=utf-8",
                .body = .static(html),
            }) catch unreachable;
        }

        fn onIpcScheme(userdata: ?*anyopaque, req: types.SchemeRequest) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (std.mem.endsWith(u8, req.uri, "/xor")) {
                const tok = req.header("x-test-token") orelse "";
                if (!std.mem.eql(u8, tok, "zts-42")) {
                    self.backend.completeRequest(req.request_id, .{
                        .status_code = 403,
                        .content_type = "text/plain",
                        .body = .static("bad header"),
                    }) catch unreachable;
                    return;
                }
                const out = self.allocator.alloc(u8, req.body.len) catch unreachable;
                for (req.body, 0..) |b, i| out[i] = b ^ 0x5a;
                self.backend.completeRequest(req.request_id, .{
                    .status_code = 200,
                    .content_type = "application/octet-stream",
                    .body = types.OwnedBytes.fromOwnedSlice(self.allocator, out),
                }) catch unreachable;
                return;
            }

            // `/compute`: complete from a detached worker thread — proves cross-thread `completeRequest`.
            const t = std.Thread.spawn(.{}, bgComputeWorker, .{ self.backend, self.allocator, req.request_id }) catch unreachable;
            t.detach();
        }

        fn bgComputeWorker(b: *MacOsBackend, alloc: Allocator, req_id: types.RequestId) void {
            const payload = alloc.dupe(u8, "{\"sum\":42}") catch unreachable;
            b.completeRequest(req_id, .{
                .status_code = 200,
                .content_type = "application/json",
                .extra_headers = &.{.{ .name = "Tauri-Response", .value = "ok" }},
                .body = types.OwnedBytes.fromOwnedSlice(alloc, payload),
            }) catch unreachable;
        }

        fn onJsMessage(userdata: ?*anyopaque, _: types.WindowId, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.final_report = self.allocator.dupe(u8, msg) catch null;
            self.backend.requestQuit();
        }
    };

    var ctx: E2eCtx = .{ .backend = backend, .allocator = testing.allocator };
    defer if (ctx.final_report) |r| testing.allocator.free(r);

    backend.message_handler = .{ .userdata = &ctx, .onMessage = E2eCtx.onJsMessage };
    try backend.registerScheme("tauri", .{ .userdata = &ctx, .onRequest = E2eCtx.onTauriScheme });
    try backend.registerScheme("ipc", .{ .userdata = &ctx, .onRequest = E2eCtx.onIpcScheme });

    // CSS top-left origin → Cocoa bottom-left conversion on the REAL screen.
    const screen = backend.screenVisibleFrame();
    try testing.expect(screen.height > 0);

    const win = try backend.createWindow(.{
        .title = "Z-Ts Native WKWebView E2E",
        .size = .wh(640, 480),
        .position = .{ .x = .init(24), .y = .init(48) },
        .visible = true,
        .init_scripts = &.{"window.__BOOT_TAG__ = 'injected-ok';"},
        .initial_url = "tauri://localhost/index.html",
    });

    // Native window geometry: CSS (24, 48) with a 480px-tall window must land at
    // cocoa_y = screen.top - 48 - 480 (within the frame/title-bar fudge of a decorated window).
    if (backend.cocoaFrame(win)) |frame| {
        const expected = coords.cssToCocoaY(screen.top(), 48, 480);
        try testing.expect(@abs(frame.y - expected) < 96);
        try testing.expect(frame.width >= 640);
        try testing.expect(frame.height >= 480);
    }

    // Property round trip (must not crash and must keep the window alive).
    try backend.setTitle(win, "Z-Ts Native WKWebView E2E (retitled)");
    try backend.setMinSize(win, .wh(320, 240));
    try backend.setMaxSize(win, .wh(1280, 900));
    try backend.setResizable(win, true);
    try backend.setAlwaysOnTop(win, true);
    try backend.setAlwaysOnTop(win, false);
    try backend.setPosition(win, .{ .x = .init(32), .y = .init(64) });
    try backend.setSize(win, .wh(720, 520));
    try testing.expect(backend.nativeHandle(win) != null);
    try testing.expect(backend.nativeHandle(types.WindowId.invalid) == null);

    const Watchdog = struct {
        b: *MacOsBackend,
        done: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This(), io: Io) void {
            var ticks: usize = 0;
            while (ticks < 120 and !w.done.load(.acquire)) : (ticks += 1) {
                io.sleep(.fromMilliseconds(100), .awake) catch {};
            }
            if (!w.done.load(.acquire)) {
                w.timed_out.store(true, .release);
                w.b.requestQuit();
            }
        }
    };

    var wd: Watchdog = .{ .b = backend };
    const wd_thread = try std.Thread.spawn(.{}, Watchdog.run, .{ &wd, testing.io });

    while (backend.step(.blocking)) {}

    wd.done.store(true, .release);
    wd_thread.join();

    try backend.closeWindow(win);

    if (wd.timed_out.load(.acquire)) {
        std.debug.print("\n[MacOsBackend E2E] Watchdog timed out waiting for WKWebView JS report!\n", .{});
        return error.WKWebViewE2eTimeout;
    }

    const report = ctx.final_report orelse return error.MissingJsReport;
    const ParsedReport = struct {
        err: ?[]const u8 = null,
        bootInjected: ?bool = null,
        binOk: ?bool = null,
        tauriHdr: ?[]const u8 = null,
        cors: ?[]const u8 = null,
        sum: ?i64 = null,
        ua: ?bool = null,
    };
    var parsed = try std.json.parseFromSlice(ParsedReport, testing.allocator, report, .{});
    defer parsed.deinit();

    if (parsed.value.err) |e| {
        std.debug.print("\n[MacOsBackend E2E] JS error: {s}\n", .{e});
        return error.WKWebViewJsError;
    }

    try testing.expect(parsed.value.bootInjected orelse false);
    try testing.expect(parsed.value.binOk orelse false);
    try testing.expectEqualStrings("ok", parsed.value.tauriHdr orelse "");
    try testing.expectEqualStrings("*", parsed.value.cors orelse "");
    try testing.expectEqual(@as(i64, 42), parsed.value.sum orelse -1);
    try testing.expect(parsed.value.ua orelse false);

    // Closing the last window ends `step()` — assert the loop actually terminates.
    try testing.expectEqual(@as(u32, 0), backend.windows.count());
    try testing.expect(!backend.step(.poll));

    // CI marker: verified by `.github/workflows/ci.yml` so the native gate can never silently skip.
    std.debug.print(
        "OK macos-wk checks=10 binary=98304 sum={d} screen={d:.0}x{d:.0} preflights={d}\n",
        .{ parsed.value.sum.?, screen.width, screen.height, backend.preflightCount() },
    );
}
