//! GTK/WebKit window creation, embedding, signal delivery, and page operations.

const std = @import("std");

const LinuxGtkBackend = @import("linux.zig").LinuxGtkBackend;
const types = @import("types.zig");
const c = @import("gtk_bindings.zig");

const scheme = @import("linux_scheme.zig");
const window_state = @import("linux_window_state.zig");

/// Native widgets and the last applied configuration for a live window.
pub const LinuxWindow = struct {
    toplevel: ?*c.GtkWidget, // `null` when embedded inside external `parent_native_handle`
    /// Host container we were embedded into; `null` for toplevel windows.
    parent: ?*c.GtkWidget = null,
    webview: *c.WebKitWebView,
    ucm: *c.WebKitUserContentManager,
    min_size: ?types.LogicalSize,
    max_size: ?types.LogicalSize,
    destroyed_by_signal: bool = false,
    /// last complete P1 #8 intent snapshot received from `core.Host`.
    extras: types.WindowExtrasSnapshot = .{},
    extras_applied: bool = false,
    applied_icon_hash: ?u64 = null,
    /// Last container dimensions forwarded by `fitParent` to avoid redundant resize queues.
    last_fit_w: c.gint = 0,
    last_fit_h: c.gint = 0,
    /// scalar record of every `WindowConfig` option applied at creation.
    creation: types.WindowCreationOptions = .{},
};

/// Stable callback context for the window and WebKit signals.
pub const SignalSlot = struct {
    allocator: std.mem.Allocator,
    backend: ?*LinuxGtkBackend,
    win_id: types.WindowId,
    refs: usize = 0,
};

fn onSignalSlotDetach(data: c.gpointer, _: c.gpointer) callconv(.c) void {
    const slot: *SignalSlot = @ptrCast(@alignCast(data orelse return));
    if (slot.refs > 0) slot.refs -= 1;
    if (slot.refs != 0) return;
    if (slot.backend) |backend| {
        for (backend.signal_slots.items, 0..) |candidate, idx| {
            if (candidate == slot) {
                _ = backend.signal_slots.swapRemove(idx);
                break;
            }
        }
    }
    slot.allocator.destroy(slot);
}

/// fan out one OS-originated window-state change. A missing handler is a no-op,
/// so backends can emit unconditionally from native callbacks.
fn emitState(self: *LinuxGtkBackend, ev: types.WindowStateEvent) void {
    if (self.state_handler) |h| h.call(ev);
}

fn onScriptMessage(
    _: *c.WebKitUserContentManager,
    js_result: *c.WebKitJavascriptResult,
    user_data: c.gpointer,
) callconv(.c) void {
    const slot: *SignalSlot = @ptrCast(@alignCast(user_data.?));
    const self = slot.backend orelse return;
    const mh = self.message_handler orelse return;

    const jsc_val = c.webkit_javascript_result_get_js_value(js_result);
    const c_str_opt: ?[*:0]c.gchar = if (c.jsc_value_is_string(jsc_val) != 0)
        c.jsc_value_to_string(jsc_val)
    else
        c.jsc_value_to_json(jsc_val, 0);

    if (c_str_opt) |c_str| {
        defer c.g_free(c_str);
        mh.call(slot.win_id, std.mem.span(c_str));
    }
}

fn onWindowDestroyed(_: *c.GtkWidget, user_data: c.gpointer) callconv(.c) void {
    const slot: *SignalSlot = @ptrCast(@alignCast(user_data.?));
    const self = slot.backend orelse return;

    if (self.windows.getPtr(slot.win_id)) |w| {
        w.destroyed_by_signal = true;
        self.dropSnapshots(slot.win_id);
        scheme.cancelBodyReadersForWindow(self, slot.win_id);
        _ = self.pending.cancelForWindow(self.allocator, slot.win_id, scheme.cancelWebKitRequest);
        if (self.windows.release(slot.win_id)) |released| {
            c.g_object_unref(released.ucm);
        } else |_| {}
        if (self.close_handler) |ch| ch.call(slot.win_id);
    }
}

/// GTK tells us when the *window manager* (not the app) iconifies, maximises,
/// fullscreens, focuses or re-layers a window. Only the bits in `changed_mask` are reported,
/// so a repeated identical notification cannot flood the event bus.
fn onGdkWindowState(_: *c.GtkWidget, event: *c.GdkEventWindowState, user_data: c.gpointer) callconv(.c) void {
    const slot: *SignalSlot = @ptrCast(@alignCast(user_data.?));
    const b = slot.backend orelse return;
    const mask = event.changed_mask;
    const state = event.new_window_state;
    const pairs = [_]struct { bit: c_uint, kind: types.WindowStateKind }{
        .{ .bit = c.GDK_WINDOW_STATE_ICONIFIED, .kind = .minimized },
        .{ .bit = c.GDK_WINDOW_STATE_MAXIMIZED, .kind = .maximized },
        .{ .bit = c.GDK_WINDOW_STATE_FULLSCREEN, .kind = .fullscreen },
        .{ .bit = c.GDK_WINDOW_STATE_FOCUSED, .kind = .focused },
        .{ .bit = c.GDK_WINDOW_STATE_ABOVE, .kind = .always_on_top },
    };
    for (pairs) |pair| {
        if (mask & pair.bit != 0) {
            emitState(b, .boolean(slot.win_id, pair.kind, state & pair.bit != 0));
        }
    }
    if (mask & c.GDK_WINDOW_STATE_WITHDRAWN != 0) {
        emitState(b, .boolean(slot.win_id, .visible, state & c.GDK_WINDOW_STATE_WITHDRAWN == 0));
    }
}

/// `configure-event` carries physical pixels; divide by the widget scale factor so
/// `WindowRegistry` keeps logical pixels on HiDPI exactly like the other two backends.
fn onGdkConfigure(widget: *c.GtkWidget, event: *c.GdkEventConfigure, user_data: c.gpointer) callconv(.c) void {
    const slot: *SignalSlot = @ptrCast(@alignCast(user_data.?));
    const b = slot.backend orelse return;
    const raw_scale = c.gtk_widget_get_scale_factor(widget);
    const scale: f64 = @floatFromInt(if (raw_scale > 0) raw_scale else 1);
    const x = @as(f64, @floatFromInt(event.x)) / scale;
    const y = @as(f64, @floatFromInt(event.y)) / scale;
    const w = @as(f64, @floatFromInt(event.width)) / scale;
    const h = @as(f64, @floatFromInt(event.height)) / scale;
    emitState(b, .geometry(slot.win_id, .moved, x, y, w, h));
    emitState(b, .geometry(slot.win_id, .resized, x, y, w, h));
}

/// Creates the `GtkWindow`, the `WebKitWebView` and the signal handlers.
pub fn createWindow(self: *LinuxGtkBackend, cfg: types.WindowConfig) types.WebviewError!types.WindowId {
    const ucm = c.webkit_user_content_manager_new();
    var registered = false;
    errdefer if (!registered) c.g_object_unref(ucm);

    const raw_wv = c.g_object_new(
        c.webkit_web_view_get_type(),
        @as([*:0]const u8, "web-context"),
        self.web_context,
        @as([*:0]const u8, "user-content-manager"),
        ucm,
        @as(?*anyopaque, null),
    );
    const wv: *c.WebKitWebView = @ptrCast(raw_wv);

    const settings = c.webkit_web_view_get_settings(wv);
    c.webkit_settings_set_enable_developer_extras(settings, if (cfg.devtools) 1 else 0);
    if (self.force_software_render) {
        c.webkit_settings_set_hardware_acceleration_policy(settings, c.WEBKIT_HARDWARE_ACCELERATION_POLICY_NEVER);
    }

    if (cfg.transparent or cfg.background_color != null) {
        const col = cfg.background_color orelse types.Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
        const rgba: c.GdkRGBA = .{
            .red = @as(f64, @floatFromInt(col.r)) / 255.0,
            .green = @as(f64, @floatFromInt(col.g)) / 255.0,
            .blue = @as(f64, @floatFromInt(col.b)) / 255.0,
            .alpha = @as(f64, @floatFromInt(col.a)) / 255.0,
        };
        c.webkit_web_view_set_background_color(wv, &rgba);
    }

    var toplevel: ?*c.GtkWidget = null;
    var host_parent: ?*c.GtkWidget = null;
    if (cfg.parent_native_handle) |parent_ptr| {
        const container: *c.GtkContainer = @ptrCast(parent_ptr);
        host_parent = @ptrCast(parent_ptr);
        // `gtk_container_add` on a `GtkBox` packs with `expand = TRUE`, but a plain container
        // (`GtkWindow`, `GtkFixed`, …) needs the expand flags to follow a host resize.
        c.gtk_widget_set_hexpand(@ptrCast(wv), 1);
        c.gtk_widget_set_vexpand(@ptrCast(wv), 1);
        c.gtk_container_add(container, @ptrCast(wv));
    } else {
        const win_widget = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL);
        toplevel = win_widget;
        const gtk_win: *c.GtkWindow = @ptrCast(win_widget);

        const title_z = self.allocator.dupeSentinel(u8, cfg.title, 0) catch {
            c.gtk_widget_destroy(win_widget);
            return error.OutOfMemory;
        };
        defer self.allocator.free(title_z);

        c.gtk_window_set_title(gtk_win, title_z.ptr);
        c.gtk_window_set_default_size(
            gtk_win,
            @intFromFloat(@max(1.0, cfg.size.width.v)),
            @intFromFloat(@max(1.0, cfg.size.height.v)),
        );
        c.gtk_window_set_resizable(gtk_win, if (cfg.resizable) 1 else 0);
        c.gtk_window_set_decorated(gtk_win, if (cfg.decorations) 1 else 0);
        c.gtk_window_set_keep_above(gtk_win, if (cfg.always_on_top) 1 else 0);
        if (cfg.position) |p| {
            c.gtk_window_move(gtk_win, @intFromFloat(p.x.v), @intFromFloat(p.y.v));
        }
        if (cfg.fullscreen) {
            c.gtk_window_fullscreen(gtk_win);
        }
        if (cfg.transparent) {
            c.gtk_widget_set_app_paintable(win_widget, 1);
            if (c.gtk_widget_get_screen(win_widget)) |screen| {
                if (c.gdk_screen_get_rgba_visual(screen)) |visual| {
                    c.gtk_widget_set_visual(win_widget, visual);
                }
            }
        }
        // Tauri's own GTK layout is `GtkWindow → GtkBox(vertical) → WebView`. The menu
        // backend packs its `GtkMenuBar` at index 0 of that box, so a toplevel created here
        // must have one; adding the webview directly makes `registerMenuWindow` return
        // `error.Unsupported` and no menu bar can ever appear on Linux.
        const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        c.gtk_container_add(@ptrCast(win_widget), box);
        // `gtk_container_add` on a `GtkBox` packs with `expand = FALSE, fill = FALSE`, which
        // gives the WebView a 1-pixel-tall allocation (the screenshot gallery caught the
        // 900x1 capture). Pack it explicitly so it fills the window like the embed path.
        c.gtk_widget_set_hexpand(@ptrCast(wv), 1);
        c.gtk_widget_set_vexpand(@ptrCast(wv), 1);
        c.gtk_box_pack_start(@ptrCast(box), @ptrCast(wv), 1, 1, 0);
    }

    const win_id = self.windows.acquire(self.allocator, .{
        .toplevel = toplevel,
        .parent = host_parent,
        .webview = wv,
        .ucm = ucm,
        .min_size = cfg.min_size,
        .max_size = cfg.max_size,
    }) catch {
        if (toplevel) |t| c.gtk_widget_destroy(t) else c.gtk_widget_destroy(@ptrCast(wv));
        return error.OutOfMemory;
    };
    registered = true;
    errdefer {
        if (self.windows.release(win_id)) |released| {
            if (!released.destroyed_by_signal) {
                if (released.toplevel) |t| c.gtk_widget_destroy(t) else c.gtk_widget_destroy(@ptrCast(released.webview));
            }
            c.g_object_unref(released.ucm);
        } else |_| {}
    }

    if (cfg.min_size != null or cfg.max_size != null) {
        window_state.applyGeometryHints(self, win_id) catch {};
    }

    const sig_slot = self.allocator.create(SignalSlot) catch {
        return error.OutOfMemory;
    };
    sig_slot.* = .{ .allocator = self.allocator, .backend = self, .win_id = win_id, .refs = if (toplevel != null) 4 else 1 };
    self.signal_slots.append(self.allocator, sig_slot) catch {
        self.allocator.destroy(sig_slot);
        return error.OutOfMemory;
    };

    var connected: usize = 0;
    if (c.g_signal_connect_data(
        ucm,
        "script-message-received::__zts",
        @ptrCast(&onScriptMessage),
        sig_slot,
        onSignalSlotDetach,
        0,
    ) != 0) connected += 1;
    sig_slot.refs = connected;
    _ = c.webkit_user_content_manager_register_script_message_handler(ucm, "__zts");

    // Install lightweight helper alias `window.__ztsPostMessage(msg)` alongside raw WebKit handler!
    try self.addInitScript(
        win_id,
        "window.__ztsPostMessage = (m) => window.webkit.messageHandlers.__zts.postMessage(m);",
    );

    for (cfg.init_scripts) |src| {
        try self.addInitScript(win_id, src);
    }

    if (toplevel) |top| {
        if (c.g_signal_connect_data(
            top,
            "destroy",
            @ptrCast(&onWindowDestroyed),
            sig_slot,
            onSignalSlotDetach,
            0,
        ) != 0) connected += 1;
        if (c.g_signal_connect_data(
            top,
            "window-state-event",
            @ptrCast(&onGdkWindowState),
            sig_slot,
            onSignalSlotDetach,
            0,
        ) != 0) connected += 1;
        if (c.g_signal_connect_data(
            top,
            "configure-event",
            @ptrCast(&onGdkConfigure),
            sig_slot,
            onSignalSlotDetach,
            0,
        ) != 0) connected += 1;
        sig_slot.refs = connected;
        if (connected == 0) onSignalSlotDetach(sig_slot, null);
        c.gtk_widget_show(@ptrCast(wv));
        if (cfg.visible) {
            c.gtk_widget_show_all(top);
        }
    } else {
        sig_slot.refs = connected;
        if (connected == 0) onSignalSlotDetach(sig_slot, null);
        if (cfg.visible) c.gtk_widget_show(@ptrCast(wv));
    }

    if (cfg.initial_html) |html| {
        try self.loadHtml(win_id, html, cfg.initial_url);
    } else if (cfg.initial_url) |url| {
        try self.navigate(win_id, url);
    }

    return win_id;
}

/// The `GtkWidget*` for `win_id`, or `null`.
pub fn nativeHandle(self: *LinuxGtkBackend, win_id: types.WindowId) ?*anyopaque {
    const w = self.windows.getPtr(win_id) orelse return null;
    // Embedded windows have no `GtkWindow` of their own: hand back the widget the host actually
    // owns, so `gtk_widget_get_parent()` from host code proves the overlay is really mounted.
    return if (w.toplevel) |t| @ptrCast(t) else @ptrCast(w.webview);
}

/// Overlay embedding: resize the child WebView to the host container's client area.
///
/// A `GtkBox` already re-packs expanding children on resize, but hosts that use a fixed/overlay
/// container (`GtkFixed`, `GtkOverlay`, a raw `GtkContainer`) need this explicit sync — and a
/// host that resizes in its own loop can call it once per frame next to `step(.poll)`.
pub fn fitParent(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const parent = w.parent orelse return error.Unsupported;
    const width = c.gtk_widget_get_allocated_width(parent);
    const height = c.gtk_widget_get_allocated_height(parent);
    if (width <= 0 or height <= 0) return error.Unsupported;
    if (w.last_fit_w == width and w.last_fit_h == height) return;
    w.last_fit_w = width;
    w.last_fit_h = height;
    c.gtk_widget_set_size_request(@ptrCast(w.webview), width, height);
    c.gtk_widget_queue_resize(parent);
}

/// Adds a `WebKitUserScript` at `DOCUMENT_START`.
pub fn addInitScript(self: *LinuxGtkBackend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const z = self.allocator.dupeSentinel(u8, script, 0) catch return error.OutOfMemory;
    defer self.allocator.free(z);

    const user_script = c.webkit_user_script_new(
        z.ptr,
        c.WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES,
        c.WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
        null,
        null,
    );
    defer c.webkit_user_script_unref(user_script);
    c.webkit_user_content_manager_add_script(w.ucm, user_script);
}

/// Calls `webkit_web_view_evaluate_javascript`.
pub fn evalJs(self: *LinuxGtkBackend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    if (script.len == 0) return;
    c.webkit_web_view_evaluate_javascript(
        w.webview,
        script.ptr,
        @intCast(script.len),
        null,
        null,
        null,
        null,
        null,
    );
}

/// Calls `webkit_web_view_load_uri`.
pub fn navigate(self: *LinuxGtkBackend, win_id: types.WindowId, url: []const u8) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const z = self.allocator.dupeSentinel(u8, url, 0) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    c.webkit_web_view_load_uri(w.webview, z.ptr);
}

/// Calls `webkit_web_view_load_html` with the base URI when given.
pub fn loadHtml(self: *LinuxGtkBackend, win_id: types.WindowId, html: []const u8, base_uri: ?[]const u8) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const hz = self.allocator.dupeSentinel(u8, html, 0) catch return error.OutOfMemory;
    defer self.allocator.free(hz);

    const bz = if (base_uri) |b| (self.allocator.dupeSentinel(u8, b, 0) catch return error.OutOfMemory) else null;
    defer if (bz) |s| self.allocator.free(s);

    c.webkit_web_view_load_html(w.webview, hz.ptr, if (bz) |s| s.ptr else null);
}

/// Enables developer extras and shows the WebKit inspector.
pub fn openDevtools(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const settings = c.webkit_web_view_get_settings(w.webview);
    c.webkit_settings_set_enable_developer_extras(settings, 1);
    const inspector = c.webkit_web_view_get_inspector(w.webview);
    c.webkit_web_inspector_show(inspector);
}
