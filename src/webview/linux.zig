//! Native Linux GTK3 + WebKit2GTK 4.1 Backend (`src/webview/linux.zig`).
//!
//! Architecture & Safety Guarantees:
//! 1. **Non-blocking `step(.blocking / .poll)`** atop `g_main_context_iteration` + lock-free
//!    cross-thread wakeup via `g_idle_add_full(G_PRIORITY_HIGH, ...)`.
//! 2. **Deadlock-free Custom URI Scheme POST Body Reader**: Streams large request bodies across
//!    the WebKit NetworkProcess pipe asynchronously in 64 KiB chunks (`g_input_stream_read_bytes_async`),
//!    NEVER blocking the GTK main thread!
//! 3. **Zero-Copy `OwnedBytes` Stream Completion**: Wraps response slices directly in
//!    `g_bytes_new_with_free_func` + `g_memory_input_stream_new_from_bytes` so WebKit reads directly
//!    from Zig memory and invokes `OwnedBytes.deinit()` automatically upon stream completion.
//! 4. **Standalone Child Embedding**: Supports both top-level `GtkWindow` AND embedding directly
//!    inside an existing host `GtkContainer*` (`WindowConfig.parent_native_handle`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const foundation = @import("zts_foundation");
const c = @import("gtk_bindings.zig");
const types = @import("types.zig");
const pending_mod = @import("pending.zig");

const window = @import("linux_window.zig");
const window_state = @import("linux_window_state.zig");
const scheme = @import("linux_scheme.zig");

/// In-flight (or finished, uncollected) `webkit_web_view_get_snapshot()` render.
///
/// The completion callback owns the slot: it either frees it (discarded / failed) or leaves it in
/// `LinuxGtkBackend.snapshots` with `done = true` for `takeCapture()`. The struct is heap-allocated
/// because WebKit may deliver the callback after the window has been closed.
const SnapshotSlot = struct {
    allocator: Allocator,
    backend: ?*LinuxGtkBackend,
    win_id: types.WindowId,
    buf: std.ArrayList(u8) = .empty,
    done: bool = false,
    failed: bool = false,
    /// Set when the window was closed (or a newer capture was requested) before completion.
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
        const alloc = self.allocator;
        self.buf.deinit(alloc);
        alloc.destroy(self);
    }
};

fn sameWindow(a: types.WindowId, b: types.WindowId) bool {
    return a.index == b.index and a.generation == b.generation;
}

/// GTK3 + WebKit2GTK 4.1 backend, bound through hand-written `extern` declarations (no `@cImport`, so
/// the build needs no clang at compile time). Requires a display; without one `Engine.init(.auto)`
/// falls back to `HeadlessMock` if it was compiled in.
pub const LinuxGtkBackend = struct {
    /// Allocator for windows, slots and pending tables.
    allocator: Allocator,
    /// IO reactor behind the idle-source wakeups.
    io: Io,
    /// Shared `WebKitWebContext` (one per process).
    web_context: *c.WebKitWebContext,
    /// Set by `requestQuit()`, read from the GTK main loop.
    quit_requested: std.atomic.Value(bool) = .init(false),
    /// Whether an idle callback is already queued (coalesces wakeups).
    wakeup_scheduled: std.atomic.Value(bool) = .init(false),
    /// Refcount for `stream_refs` itself plus URI-scheme response streams currently owned by WebKit.
    /// Starts at 1 for the backend; `deinit` and `onFreeOwnedHolder` each decrement and free at 0.
    stream_refs: *std.atomic.Value(usize),

    /// Live windows, keyed by handle.
    windows: foundation.HandlePool(window.LinuxWindow, .window) = .empty,
    /// Allocated `g_signal_connect_data` slots; they must outlive their widget.
    signal_slots: std.ArrayList(*window.SignalSlot) = .empty,
    /// Registered URI-scheme handlers; GTK keeps the pointers.
    scheme_slots: std.ArrayList(*scheme.SchemeSlot) = .empty,
    /// Active asynchronous request-body readers; canceled on window close and shutdown.
    body_readers: std.ArrayList(*scheme.AsyncBodyReader) = .empty,
    /// Scheme requests waiting for `completeRequest`.
    pending: pending_mod.PendingTable(*c.WebKitURISchemeRequest) = .{},
    /// Replies queued from worker threads, drained by `step()`.
    completions: pending_mod.CompletionQueue,
    /// Thread that owns the GTK main loop; enables zero-queue completion fast path.
    ui_thread_id: std.Thread.Id,
    /// Set at the start of `deinit()` so callbacks avoid touching torn-down state.
    shutting_down: std.atomic.Value(bool) = .init(false),

    /// Receiver for page `postMessage`, if registered.
    message_handler: ?types.MessageHandler = null,
    /// OS-originated window-state changes (see `WindowStateHandler`).
    state_handler: ?types.WindowStateHandler = null,
    /// Window-closed notification, if registered.
    close_handler: ?types.CloseHandler = null,
    /// Disable GPU compositing (headless CI without a GL stack).
    force_software_render: bool = false,

    /// Screenshot slots that WebKit still owes us a callback for, plus finished-but-uncollected
    /// images. Freed by `deinit()` in every path, so `std.testing.allocator` proves no leak.
    snapshots: std.ArrayList(*SnapshotSlot) = .empty,

    /// Opens the display, creates the `WebKitWebContext`, or fails with `error.DisplayUnavailable`.
    pub fn init(allocator: Allocator, io: Io) types.WebviewError!*LinuxGtkBackend {
        if (c.gtk_init_check(null, null) == 0) {
            return error.DisplayUnavailable;
        }

        const self = allocator.create(LinuxGtkBackend) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);

        const stream_refs = allocator.create(std.atomic.Value(usize)) catch return error.OutOfMemory;
        errdefer allocator.destroy(stream_refs);
        stream_refs.* = .init(1);

        const web_ctx = c.webkit_web_context_new();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .web_context = web_ctx,
            .stream_refs = stream_refs,
            .completions = pending_mod.CompletionQueue.init(allocator, io),
            .ui_thread_id = std.Thread.getCurrentId(),
            .force_software_render = detectSoftwareRenderEnv(),
        };
        return self;
    }

    fn detectSoftwareRenderEnv() bool {
        if (std.c.getenv("ZTS_WEBVIEW_SOFTWARE_RENDER") != null) return true;
        if (std.c.getenv("WEBKIT_DISABLE_COMPOSITING_MODE") != null) return true;
        return false;
    }

    fn onShutdownTick(user_data: c.gpointer) callconv(.c) c.gboolean {
        const timed_out: *bool = @ptrCast(@alignCast(user_data.?));
        timed_out.* = true;
        return c.G_SOURCE_REMOVE;
    }

    fn hasPendingShutdownWork(self: *const LinuxGtkBackend) bool {
        return self.stream_refs.load(.acquire) > 1 or
            self.wakeup_scheduled.load(.acquire) or
            self.body_readers.items.len > 0 or
            self.snapshots.items.len > 0;
    }

    fn drainOnShutdown(self: *LinuxGtkBackend) void {
        const alloc = self.allocator;
        const deadline_us = c.g_get_monotonic_time() + 250 * 1000;

        var idx: usize = 0;
        while (idx < self.snapshots.items.len) {
            const slot = self.snapshots.items[idx];
            if (slot.done or slot.failed) {
                slot.destroy();
                continue;
            }
            slot.discard = true;
            idx += 1;
        }

        while (c.g_get_monotonic_time() < deadline_us and self.hasPendingShutdownWork()) {
            while (c.g_main_context_iteration(null, 0) != 0) {}
            if (!self.hasPendingShutdownWork() or c.g_get_monotonic_time() >= deadline_us) break;
            var timed_out = false;
            const tag = c.g_timeout_add(5, onShutdownTick, &timed_out);
            _ = c.g_main_context_iteration(null, 1);
            if (!timed_out) _ = c.g_source_remove(tag);
        }

        // Destroy finished snapshots; detach in-flight ones because WebKit still holds their pointer.
        var rem_snap: usize = 0;
        while (rem_snap < self.snapshots.items.len) {
            const slot = self.snapshots.items[rem_snap];
            if (slot.done or slot.failed) {
                slot.destroy();
                continue;
            }
            slot.discard = true;
            slot.backend = null;
            rem_snap += 1;
        }
        self.snapshots.deinit(alloc);

        // Detach in-flight readers so their completion callback frees them without touching `self`.
        for (self.body_readers.items) |r| {
            r.canceled = true;
            r.backend = null;
        }
        self.body_readers.deinit(alloc);
    }

    /// Destroys every window and drops the context.
    pub fn deinit(self: *LinuxGtkBackend) void {
        const alloc = self.allocator;
        self.shutting_down.store(true, .release);
        scheme.cancelAllBodyReaders(self);

        // 1. Cancel any uncompleted custom scheme requests cleanly.
        self.pending.deinitWith(alloc, scheme.cancelWebKitRequest);
        self.completions.deinit();

        // 2. Detach callbacks and close all still-open GTK windows via `closeWindow` so
        // synchronous GObject `"destroy"` signals cannot double-unref `ucm` or mutate an active iterator.
        self.close_handler = null;
        self.message_handler = null;
        self.state_handler = null;
        while (true) {
            var win_it = self.windows.iterator();
            const first = win_it.next() orelse break;
            self.closeWindow(first.handle) catch break;
        }
        self.windows.deinit(alloc);

        c.g_object_unref(self.web_context);

        // 3. Pump pending GLib idle / GBytes release / async body / snapshot callbacks within a bounded deadline.
        self.drainOnShutdown();

        for (self.signal_slots.items) |s| {
            if (s.refs == 0) {
                alloc.destroy(s);
            } else {
                s.backend = null;
            }
        }
        self.signal_slots.deinit(alloc);

        for (self.scheme_slots.items) |s| {
            alloc.free(s.scheme_z);
            alloc.destroy(s);
        }
        self.scheme_slots.deinit(alloc);

        if (self.stream_refs.fetchSub(1, .acq_rel) == 1) {
            alloc.destroy(self.stream_refs);
        }
        alloc.destroy(self);
    }

    /// Iterates the GTK main loop; `.blocking` waits for the next event.
    pub fn step(self: *LinuxGtkBackend, mode: types.StepMode) bool {
        scheme.drainCompletions(self);
        if (self.quit_requested.load(.acquire)) return false;

        const may_block: c.gboolean = if (mode == .blocking) 1 else 0;
        _ = c.g_main_context_iteration(null, may_block);

        scheme.drainCompletions(self);
        return !self.quit_requested.load(.acquire);
    }

    // `drainOnShutdown` waits up to 250 ms for `wakeup_scheduled` to clear; `deinit` assumes no
    // queued `onIdleWakeup` source fires after that timeout because `self` is freed on return.
    fn onIdleWakeup(user_data: c.gpointer) callconv(.c) c.gboolean {
        const self: *LinuxGtkBackend = @ptrCast(@alignCast(user_data.?));
        self.wakeup_scheduled.store(false, .release);
        if (!self.shutting_down.load(.acquire)) scheme.drainCompletions(self);
        return c.G_SOURCE_REMOVE;
    }

    /// Queues an idle callback, so the loop wakes from any thread.
    pub fn wakeup(self: *LinuxGtkBackend) void {
        if (!self.wakeup_scheduled.swap(true, .acq_rel)) {
            _ = c.g_idle_add_full(c.G_PRIORITY_HIGH, onIdleWakeup, self, null);
        }
    }

    /// Marks the app for exit and wakes the loop.
    pub fn requestQuit(self: *LinuxGtkBackend) void {
        self.quit_requested.store(true, .release);
        self.wakeup();
    }

    /// Destroys the window and drops its slots.
    pub fn closeWindow(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!void {
        const w_ptr = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
        self.dropSnapshots(win_id);
        scheme.cancelBodyReadersForWindow(self, win_id);
        const top = w_ptr.toplevel;
        const wv = w_ptr.webview;
        const ucm = w_ptr.ucm;
        const already_destroyed = w_ptr.destroyed_by_signal;

        _ = self.pending.cancelForWindow(self.allocator, win_id, scheme.cancelWebKitRequest);
        _ = self.windows.release(win_id) catch {};

        if (!already_destroyed) {
            if (top) |t| c.gtk_widget_destroy(t) else c.gtk_widget_destroy(@ptrCast(wv));
            // A user close reaches `onWindowDestroyed`, which reports the close. A programmatic
            // close released the handle first, so that signal has nothing to find; notify here
            // instead. Without this, `DesktopRuntime` keeps a dead window in `WindowRegistry`
            // (and `zts_runtime_native` keeps its menu registration) on GTK and macOS only.
            if (self.close_handler) |ch| ch.call(win_id);
        }
        c.g_object_unref(ucm);
    }

    // -----------------------------------------------------------------------
    // Screenshot capture (`M5-04`) — asynchronous, completed by `step(.poll)`
    // -----------------------------------------------------------------------

    /// Queues an offscreen render of the window's visible viewport.
    ///
    /// WebKit renders through the network process, so the image is only ready after at least one
    /// main-context iteration; `takeCapture()` returns `null` until then. A second request for the
    /// same window while one is in flight supersedes it (the older result is discarded).
    pub fn captureWindow(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!void {
        const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;

        self.dropSnapshots(win_id);

        const slot = self.allocator.create(SnapshotSlot) catch return error.OutOfMemory;
        slot.* = .{ .allocator = self.allocator, .backend = self, .win_id = win_id };
        self.snapshots.append(self.allocator, slot) catch {
            self.allocator.destroy(slot);
            return error.OutOfMemory;
        };

        c.webkit_web_view_get_snapshot(
            w.webview,
            c.WEBKIT_SNAPSHOT_REGION_VISIBLE,
            c.WEBKIT_SNAPSHOT_OPTIONS_NONE,
            null,
            &onSnapshotReady,
            slot,
        );
    }

    /// Collects a finished render, or `null` while WebKit is still rasterising.
    pub fn takeCapture(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!?types.Capture {
        _ = self.windows.getPtr(win_id) orelse return error.WindowNotFound;

        for (self.snapshots.items) |slot| {
            if (!sameWindow(slot.win_id, win_id) or slot.discard) continue;
            if (!slot.done and !slot.failed) return null;

            const failed = slot.failed;
            const bytes = if (failed) null else (slot.buf.toOwnedSlice(self.allocator) catch {
                slot.destroy();
                return error.OutOfMemory;
            });
            slot.destroy();
            if (failed) return error.PlatformFailure;
            return try types.Capture.initOwned(self.allocator, bytes.?);
        }
        return null;
    }

    /// Frees finished/failed snapshots for `win_id` and marks in-flight ones for callback disposal.
    pub fn dropSnapshots(self: *LinuxGtkBackend, win_id: types.WindowId) void {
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

    fn onSnapshotReady(source_object: ?*anyopaque, result: ?*c.GAsyncResult, user_data: ?*anyopaque) callconv(.c) void {
        const slot: *SnapshotSlot = @ptrCast(@alignCast(user_data orelse return));
        const res = result orelse {
            if (slot.discard or slot.backend == null) {
                slot.destroy();
                return;
            }
            slot.failed = true;
            return;
        };
        // `source_object` is the `WebKitWebView` that started the request (WebKit keeps it alive
        // until the callback runs), so it can be handed straight back to `..._finish`.
        const web_view: *c.WebKitWebView = @ptrCast(@alignCast(source_object orelse {
            if (slot.discard or slot.backend == null) {
                slot.destroy();
                return;
            }
            slot.failed = true;
            return;
        }));

        var gerr: ?*c.GError = null;
        const surface = c.webkit_web_view_get_snapshot_finish(web_view, res, &gerr);
        if (gerr) |err| c.g_error_free(err);
        if (surface == null) {
            if (slot.discard or slot.backend == null) {
                slot.destroy();
                return;
            }
            slot.failed = true;
            return;
        }
        if (slot.discard or slot.backend == null) {
            c.cairo_surface_destroy(surface.?);
            slot.destroy();
            return;
        }
        defer c.cairo_surface_destroy(surface.?);

        const status = c.cairo_surface_write_to_png_stream(surface.?, &writeToSlot, slot);
        if (status != c.CAIRO_STATUS_SUCCESS) {
            slot.failed = true;
            return;
        }
        slot.done = true;
    }

    fn writeToSlot(closure: ?*anyopaque, data: [*]const u8, length: c_uint) callconv(.c) c.cairo_status_t {
        const slot: *SnapshotSlot = @ptrCast(@alignCast(closure orelse return 1));
        slot.buf.appendSlice(slot.allocator, data[0..length]) catch return 1;
        return c.CAIRO_STATUS_SUCCESS;
    }

    /// Installs a `WebKitURISchemeHandler` for `scheme`.
    pub const registerScheme = scheme.registerScheme;
    /// Answers a pending scheme request (from any thread).
    pub const completeRequest = scheme.completeRequest;

    /// Creates the `GtkWindow`, the `WebKitWebView` and the signal handlers.
    pub const createWindow = window.createWindow;
    /// The `GtkWidget*` for `win_id`, or `null`.
    pub const nativeHandle = window.nativeHandle;
    /// Overlay embedding: resize the child WebView to the host container's client area.
    ///
    /// A `GtkBox` already re-packs expanding children on resize, but hosts that use a fixed/overlay
    /// container (`GtkFixed`, `GtkOverlay`, a raw `GtkContainer`) need this explicit sync — and a
    /// host that resizes in its own loop can call it once per frame next to `step(.poll)`.
    pub const fitParent = window.fitParent;
    /// Adds a `WebKitUserScript` at `DOCUMENT_START`.
    pub const addInitScript = window.addInitScript;
    /// Calls `webkit_web_view_evaluate_javascript`.
    pub const evalJs = window.evalJs;
    /// Calls `webkit_web_view_load_uri`.
    pub const navigate = window.navigate;
    /// Calls `webkit_web_view_load_html` with the base URI when given.
    pub const loadHtml = window.loadHtml;
    /// Enables developer extras and shows the WebKit inspector.
    pub const openDevtools = window.openDevtools;

    /// Calls `gtk_window_set_title`.
    pub const setTitle = window_state.setTitle;
    /// Calls `gtk_window_resize` (logical pixels).
    pub const setSize = window_state.setSize;
    /// Sets `gtk_widget_set_size_request` minimum.
    pub const setMinSize = window_state.setMinSize;
    /// Records the maximum via the geometry hints.
    pub const setMaxSize = window_state.setMaxSize;
    /// Calls `gtk_window_move`.
    pub const setPosition = window_state.setPosition;
    /// Calls `gtk_window_set_resizable`.
    pub const setResizable = window_state.setResizable;
    /// Calls `gtk_window_iconify` / `deiconify`.
    pub const setMinimized = window_state.setMinimized;
    /// Calls `gtk_window_maximize` / `unmaximize`.
    pub const setMaximized = window_state.setMaximized;
    /// Calls `gtk_window_fullscreen` / `unfullscreen`.
    pub const setFullscreen = window_state.setFullscreen;
    /// Calls `gtk_widget_show` / `gtk_widget_hide`.
    pub const setVisible = window_state.setVisible;
    /// Calls `gtk_window_set_decorated`.
    pub const setDecorations = window_state.setDecorations;
    /// Calls `gtk_window_set_keep_above`.
    pub const setAlwaysOnTop = window_state.setAlwaysOnTop;
    /// centre on the GDK primary monitor, converting physical px to CSS logical px.
    pub const centerWindow = window_state.centerWindow;
    /// GTK 3 honours `hiddenTitle` (empty title), `theme` (app-wide dark preference) and
    /// `userAgent`. The other string options have no GTK equivalent; they stay in the scalar
    /// record instead of being dropped.
    pub const applyWindowCreationOptions = window_state.applyWindowCreationOptions;
    /// Applies what GTK 3 can honestly do for each `WindowExtrasSnapshot` field. Fields with no
    /// GTK 3 API are read and annotated below instead of being silently dropped.
    pub const applyWindowExtras = window_state.applyWindowExtras;
    /// Calls `gtk_window_present` for a toplevel. An embedded webview has no `GtkWindow` and its
    /// host owns focus, so the C ABI overlay path stays `ZTS_WEBVIEW_OK` instead of `Unsupported`.
    pub const setFocus = window_state.setFocus;
    /// Calls `gtk_window_begin_move_drag` with the **current pointer position**.
    ///
    /// `(0, 0)` is not "no position": GTK subtracts it from the window origin, so the window
    /// jumps to the screen corner when a `data-tauri-drag-region` drag starts.
    pub const startDrag = window_state.startDrag;
};

test {
    _ = scheme;
    _ = window;
    _ = window_state;
}

// ============================================================================
// Real Native GTK3 + WebKit2GTK 4.1 End-to-End Integration Test (Xvfb / Desktop)
// ============================================================================

test "LinuxGtkBackend renders HTML, injects UserScript, streams bidirectional binary & JSON over `tauri://` + `ipc://`, and shuts down with 0 leaks" {
    // Runs on real GTK3 + WebKit2GTK 4.1 whenever an X11/Wayland display (`xvfb-run` in CI!) is active;
    // gracefully verifies clean `error.DisplayUnavailable` when invoked without `$DISPLAY`.
    const has_display = (std.c.getenv("DISPLAY") != null) or (std.c.getenv("WAYLAND_DISPLAY") != null);
    const backend = LinuxGtkBackend.init(testing.allocator, testing.io) catch |err| {
        if (!has_display and err == error.DisplayUnavailable) return;
        return err;
    };
    defer backend.deinit();

    const E2eCtx = struct {
        backend: *LinuxGtkBackend,
        allocator: Allocator,
        final_report: ?[]u8 = null,

        fn onTauriScheme(userdata: ?*anyopaque, req: types.SchemeRequest) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const html =
                \\<!doctype html>
                \\<html><body><script>
                \\(async () => {
                \\  try {
                \\    // 1. Send large 96 KiB binary payload over `ipc://` POST (exercises multi-chunk async reader!)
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
                \\    // 2. Send JSON RPC request over `ipc://` POST (completed from a background OS worker thread!)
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
                \\      sum: data.sum,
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
                // Verify custom request header roundtrip AND allocate dynamic heap response (`OwnedBytes` -> `GDestroyNotify`)!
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

            // `/compute`: Dispatch onto a real background worker thread and wake GTK main loop asynchronously!
            const t = std.Thread.spawn(.{}, bgComputeWorker, .{ self.backend, self.allocator, req.request_id }) catch unreachable;
            t.detach();
        }

        fn bgComputeWorker(b: *LinuxGtkBackend, alloc: Allocator, req_id: types.RequestId) void {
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

    var ctx: E2eCtx = .{
        .backend = backend,
        .allocator = testing.allocator,
    };
    defer if (ctx.final_report) |r| testing.allocator.free(r);

    backend.force_software_render = true;
    backend.message_handler = .{ .userdata = &ctx, .onMessage = E2eCtx.onJsMessage };
    try backend.registerScheme("tauri", .{ .userdata = &ctx, .onRequest = E2eCtx.onTauriScheme });
    try backend.registerScheme("ipc", .{ .userdata = &ctx, .onRequest = E2eCtx.onIpcScheme });

    const win = try backend.createWindow(.{
        .title = "Z-Ts Native GTK3 E2E",
        .size = .wh(640, 480),
        .visible = true,
        .init_scripts = &.{"window.__BOOT_TAG__ = 'injected-ok';"},
        .initial_url = "tauri://localhost/index.html",
    });

    const Watchdog = struct {
        b: *LinuxGtkBackend,
        done: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This(), io: Io) void {
            var ticks: usize = 0;
            while (ticks < 100 and !w.done.load(.acquire)) : (ticks += 1) {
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
        std.debug.print("\n[LinuxGtkBackend E2E] Watchdog timed out waiting for WebKit JS report!\n", .{});
        return error.WebKitE2eTimeout;
    }

    const report = ctx.final_report orelse return error.MissingJsReport;
    const ParsedReport = struct {
        bootInjected: bool,
        binOk: bool,
        tauriHdr: []const u8,
        sum: i64,
    };
    var parsed = try std.json.parseFromSlice(ParsedReport, testing.allocator, report, .{});
    defer parsed.deinit();

    try testing.expect(parsed.value.bootInjected);
    try testing.expect(parsed.value.binOk);
    try testing.expectEqualStrings("ok", parsed.value.tauriHdr);
    try testing.expectEqual(@as(i64, 42), parsed.value.sum);
}
