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

const foundation = @import("zts_foundation");
const types = @import("types.zig");
const pending_mod = @import("pending.zig");

const shim = @import("macos_bindings.zig");
const window = @import("macos_window.zig");

/// CSS top-left to Cocoa bottom-left coordinate conversions.
pub const coords = @import("coords.zig");

/// Upper bound of request headers forwarded across the C ABI (mirrors real-world browser limits).
const max_headers: usize = 48;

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
    allocator: Allocator,
    backend: ?*MacOsBackend,
    win_id: types.WindowId,
    bytes: ?[]u8 = null,
    done: bool = false,
    failed: bool = false,
    /// Window closed (or superseded) before the completion handler ran: free the result silently.
    discard: bool = false,

    fn destroy(self: *SnapshotSlot) void {
        if (self.backend) |backend| {
            for (backend.snapshots.items, 0..) |candidate, idx| {
                if (candidate == self) {
                    _ = backend.snapshots.swapRemove(idx);
                    break;
                }
            }
        }
        if (self.bytes) |b| self.allocator.free(b);
        self.allocator.destroy(self);
    }
};

fn sameWindow(a: types.WindowId, b: types.WindowId) bool {
    return a.index == b.index and a.generation == b.generation;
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
    windows: foundation.HandlePool(window.MacWindow, .window) = .empty,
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
    /// Thread id owning the AppKit run loop (enables synchronous fast path in `completeRequest`).
    ui_thread_id: std.Thread.Id,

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
            .ui_thread_id = std.Thread.getCurrentId(),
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

        // 4. Screenshots: drop settled slots, mark in-flight slots discarded, drain up to 250 ms.
        var sidx: usize = 0;
        while (sidx < self.snapshots.items.len) {
            const slot = self.snapshots.items[sidx];
            if (slot.done or slot.failed) {
                slot.destroy();
                continue;
            }
            slot.discard = true;
            sidx += 1;
        }
        const deadline_start = Io.Clock.Timestamp.now(self.io, .awake);
        while (self.snapshots.items.len > 0) {
            if (deadline_start.untilNow(self.io).raw.nanoseconds >= 250 * std.time.ns_per_ms) break;
            shim.zts_macos_drain_ms(self.handle, 10);
        }
        for (self.snapshots.items) |slot| {
            slot.backend = null;
            if (slot.done or slot.failed) {
                slot.destroy();
            } else {
                slot.discard = true;
            }
        }
        self.snapshots.deinit(alloc);

        // 5. Tear down Objective-C handlers/tasks BEFORE freeing `scheme_slots` userdata pointers.
        shim.zts_macos_backend_free(self.handle);

        for (self.scheme_slots.items) |slot| {
            alloc.free(slot.scheme_z);
            alloc.destroy(slot);
        }
        self.scheme_slots.deinit(alloc);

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
        self.dropSnapshots(win_id);
        _ = self.windows.release(win_id) catch {};
        if (self.close_handler) |ch| ch.call(win_id);
    }

    /// Responds synchronously on the UI thread with zero-copy `OwnedBytes`, or queues from workers.
    pub fn completeRequest(self: *MacOsBackend, req_id: types.RequestId, resp: types.SchemeResponse) types.WebviewError!void {
        if (std.Thread.getCurrentId() == self.ui_thread_id) {
            var body = resp.body;
            const entry = self.pending.take(req_id) orelse {
                body.deinit();
                return;
            };
            self.respondDirect(entry.payload.token, resp.status_code, resp.content_type, resp.extra_headers, &body) catch {
                body.deinit();
                shim.zts_macos_scheme_fail(self.handle, entry.payload.token);
            };
            return;
        }
        self.completions.push(req_id, resp) catch return error.OutOfMemory;
        self.wakeup();
    }

    fn drainCompletions(self: *MacOsBackend) void {
        while (self.completions.tryPop()) |item_val| {
            var item = item_val;
            defer item.deinit(self.allocator);

            const entry = self.pending.take(item.request_id) orelse continue; // canceled / stale
            self.respondDirect(
                entry.payload.token,
                item.status_code,
                item.content_type,
                item.extra_headers,
                &item.body,
            ) catch {
                shim.zts_macos_scheme_fail(self.handle, entry.payload.token);
            };
        }
    }

    fn respondDirect(
        self: *MacOsBackend,
        token: u64,
        status_code: u16,
        content_type: []const u8,
        extra_headers: anytype,
        body: *types.OwnedBytes,
    ) !void {
        var sfb = types.StackFallbackAllocator(1024).init(self.allocator);
        var arena_state = std.heap.ArenaAllocator.init(sfb.allocator());
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const ct_z = try arena.dupeSentinel(u8, content_type, 0);

        const names = try arena.alloc(?[*:0]const u8, extra_headers.len);
        const values = try arena.alloc(?[*:0]const u8, extra_headers.len);
        for (extra_headers, 0..) |h, idx| {
            const nz = try arena.dupeSentinel(u8, h.name, 0);
            const vz = try arena.dupeSentinel(u8, h.value, 0);
            names[idx] = nz.ptr;
            values[idx] = vz.ptr;
        }

        const parts = try body.intoCParts(self.allocator);
        shim.zts_macos_scheme_respond(
            self.handle,
            token,
            @intCast(status_code),
            ct_z.ptr,
            names.ptr,
            values.ptr,
            extra_headers.len,
            parts.ptr,
            parts.len,
            if (parts.token != null) &types.OwnedBytes.destroyFromC else null,
            parts.token,
        );
    }

    fn windowIdFor(self: *MacOsBackend, native_win: u64) types.WindowId {
        var it = self.windows.iterator();
        while (it.next()) |slot| {
            if (slot.value_ptr.native == native_win) return slot.handle;
        }
        return .invalid;
    }

    /// Closes the window and frees its slot.
    pub fn closeWindow(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try window.requireWindow(self, win_id);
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

    // -----------------------------------------------------------------------
    // Screenshot capture (`M5-04`) — asynchronous, completed by `step(.poll)`
    // -----------------------------------------------------------------------

    /// Queues `takeSnapshotWithConfiguration:` for the window's visible viewport.
    pub fn captureWindow(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = try window.requireWindow(self, win_id);

        var idx: usize = 0;
        while (idx < self.snapshots.items.len) {
            const old = self.snapshots.items[idx];
            if (sameWindow(old.win_id, win_id)) {
                if (old.done or old.failed) {
                    old.destroy();
                    continue;
                }
                old.discard = true;
            }
            idx += 1;
        }

        const slot = self.allocator.create(SnapshotSlot) catch return error.OutOfMemory;
        slot.* = .{ .allocator = self.allocator, .backend = self, .win_id = win_id };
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
                if (slot.done or slot.failed) {
                    slot.destroy();
                    continue;
                }
                slot.discard = true;
            }
            idx += 1;
        }
    }

    fn onCaptureReady(userdata: ?*anyopaque, _: u64, bytes: ?*const anyopaque, len: usize) callconv(.c) void {
        const slot: *SnapshotSlot = @ptrCast(@alignCast(userdata orelse return));
        if (slot.discard or slot.backend == null) {
            slot.destroy();
            return;
        }
        const raw = bytes orelse {
            slot.failed = true;
            return;
        };
        if (len == 0) {
            slot.failed = true;
            return;
        }

        const src: [*]const u8 = @ptrCast(raw);
        const copy = slot.allocator.dupe(u8, src[0..len]) catch {
            slot.failed = true;
            return;
        };
        if (slot.bytes) |old| slot.allocator.free(old);
        slot.bytes = copy;
        slot.done = true;
    }

    /// Creates the `NSWindow` and its `WKWebView`.
    pub const createWindow = window.createWindow;
    /// The `NSView*` for `win_id`, or `null`.
    pub const nativeHandle = window.nativeHandle;
    /// Overlay embedding: resize the child `WKWebView` to the host view's bounds.
    /// The shim already installs an autoresizing mask, so this is for hosts that replace their
    /// content view wholesale or want an explicit sync each frame next to `step(.poll)`.
    pub const fitParent = window.fitParent;
    /// Calls `setTitle:`.
    pub const setTitle = window.setTitle;
    /// Calls `setContentSize:` in points.
    pub const setSize = window.setSize;
    /// Calls `setContentMinSize:`.
    pub const setMinSize = window.setMinSize;
    /// Calls `setContentMaxSize:`.
    pub const setMaxSize = window.setMaxSize;
    /// `pos` is CSS top-left; converted to Cocoa bottom-left using the window's CURRENT height.
    pub const setPosition = window.setPosition;
    /// Native Cocoa origin/size of `win_id` (Y grows upwards). Exposed for round-trip verification.
    pub const cocoaFrame = window.cocoaFrame;
    /// Toggles the `.resizable` style mask.
    pub const setResizable = window.setResizable;
    /// Calls `miniaturize:` / `deminiaturize:`.
    pub const setMinimized = window.setMinimized;
    /// Calls `zoom:`.
    pub const setMaximized = window.setMaximized;
    /// Calls `toggleFullScreen:`.
    pub const setFullscreen = window.setFullscreen;
    /// Calls `orderFront:` / `orderOut:`.
    pub const setVisible = window.setVisible;
    /// Toggles `.titled` on the style mask.
    pub const setDecorations = window.setDecorations;
    /// Calls `setLevel:(NSFloatingWindowLevel)`.
    pub const setAlwaysOnTop = window.setAlwaysOnTop;
    /// centre on `NSScreen.mainScreen.visibleFrame`, in CSS logical pixels; `setPosition`
    /// performs the Cocoa Y-flip, so all four backends share one coordinate convention.
    pub const centerWindow = window.centerWindow;
    /// Cocoa honours `theme`, `hiddenTitle`, `titleBarStyle`, `userAgent` and
    /// `tabbingIdentifier`; the rest stay in the scalar record for 3-OS parity.
    pub const applyWindowCreationOptions = window.applyWindowCreationOptions;
    /// push the OS-supported flags through the Cocoa shim; the full snapshot stays in
    /// `MacWindow.extras` so every platform reports the same intent back to Zig.
    ///
    /// AppKit is app-wide for appearance, the Dock badge/progress and user attention (upstream
    /// tao has the same limitation), so those are forwarded only on a real transition. Cursor
    /// visibility/warp are one-shot pointer actions and are likewise transition-gated.
    pub const applyWindowExtras = window.applyWindowExtras;
    /// Calls `makeKeyAndOrderFront:` on the main thread.
    pub const setFocus = window.setFocus;
    /// Calls `performWindowDragWithEvent:` semantics via the shim.
    pub const startDrag = window.startDrag;
    /// Adds a `WKUserScript` at document start.
    pub const addInitScript = window.addInitScript;
    /// Calls `evaluateJavaScript:completionHandler:`.
    pub const evalJs = window.evalJs;
    /// Calls `loadRequest:` with an `NSURLRequest`.
    pub const navigate = window.navigate;
    /// Calls `loadHTMLString:baseURL:`.
    pub const loadHtml = window.loadHtml;
    /// Opens the Safari Web Inspector.
    pub const openDevtools = window.openDevtools;
};

test {
    _ = window;
    _ = @import("macos_test.zig");
}
