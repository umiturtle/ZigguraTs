//! GTK window mutations, including cursor, appearance, and icon updates.

const std = @import("std");
const testing = std.testing;

const LinuxGtkBackend = @import("linux.zig").LinuxGtkBackend;
const types = @import("types.zig");
const c = @import("gtk_bindings.zig");

const foundation = @import("zts_foundation");

fn requireGtkWindow(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!*c.GtkWindow {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const top = w.toplevel orelse return error.Unsupported;
    return @ptrCast(top);
}

/// Applies the window's logical size limits to the GTK toplevel.
pub fn applyGeometryHints(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const top = w.toplevel orelse return error.Unsupported;
    var geom: c.GdkGeometry = .{};
    var mask: c_uint = 0;
    if (w.min_size) |ms| {
        geom.min_width = @intFromFloat(@max(0.0, ms.width.v));
        geom.min_height = @intFromFloat(@max(0.0, ms.height.v));
        mask |= c.GDK_HINT_MIN_SIZE;
    }
    if (w.max_size) |xs| {
        geom.max_width = @intFromFloat(@max(1.0, xs.width.v));
        geom.max_height = @intFromFloat(@max(1.0, xs.height.v));
        mask |= c.GDK_HINT_MAX_SIZE;
    }
    c.gtk_window_set_geometry_hints(@ptrCast(top), null, if (mask != 0) &geom else null, mask);
}

/// Calls `gtk_window_set_title`.
pub fn setTitle(self: *LinuxGtkBackend, win_id: types.WindowId, title: []const u8) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    const z = self.allocator.dupeSentinel(u8, title, 0) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    c.gtk_window_set_title(gtk_win, z.ptr);
}

/// Calls `gtk_window_resize` (logical pixels).
pub fn setSize(self: *LinuxGtkBackend, win_id: types.WindowId, size: types.LogicalSize) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    c.gtk_window_resize(
        gtk_win,
        @intFromFloat(@max(1.0, size.width.v)),
        @intFromFloat(@max(1.0, size.height.v)),
    );
}

/// Sets `gtk_widget_set_size_request` minimum.
pub fn setMinSize(self: *LinuxGtkBackend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    w.min_size = size;
    try applyGeometryHints(self, win_id);
}

/// Records the maximum via the geometry hints.
pub fn setMaxSize(self: *LinuxGtkBackend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    w.max_size = size;
    try applyGeometryHints(self, win_id);
}

/// Calls `gtk_window_move`.
pub fn setPosition(self: *LinuxGtkBackend, win_id: types.WindowId, pos: types.LogicalPoint) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    c.gtk_window_move(gtk_win, @intFromFloat(pos.x.v), @intFromFloat(pos.y.v));
}

/// Calls `gtk_window_set_resizable`.
pub fn setResizable(self: *LinuxGtkBackend, win_id: types.WindowId, resizable: bool) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    c.gtk_window_set_resizable(gtk_win, if (resizable) 1 else 0);
}

/// Calls `gtk_window_iconify` / `deiconify`.
pub fn setMinimized(self: *LinuxGtkBackend, win_id: types.WindowId, minimized: bool) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    if (minimized) c.gtk_window_iconify(gtk_win) else c.gtk_window_deiconify(gtk_win);
}

/// Calls `gtk_window_maximize` / `unmaximize`.
pub fn setMaximized(self: *LinuxGtkBackend, win_id: types.WindowId, maximized: bool) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    if (maximized) c.gtk_window_maximize(gtk_win) else c.gtk_window_unmaximize(gtk_win);
}

/// Calls `gtk_window_fullscreen` / `unfullscreen`.
pub fn setFullscreen(self: *LinuxGtkBackend, win_id: types.WindowId, fullscreen: bool) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    if (fullscreen) c.gtk_window_fullscreen(gtk_win) else c.gtk_window_unfullscreen(gtk_win);
}

/// Calls `gtk_widget_show` / `gtk_widget_hide`.
pub fn setVisible(self: *LinuxGtkBackend, win_id: types.WindowId, visible: bool) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const target = w.toplevel orelse @as(*c.GtkWidget, @ptrCast(w.webview));
    if (visible) c.gtk_widget_show_all(target) else c.gtk_widget_hide(target);
}

/// Calls `gtk_window_set_decorated`.
pub fn setDecorations(self: *LinuxGtkBackend, win_id: types.WindowId, decorations: bool) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    c.gtk_window_set_decorated(gtk_win, if (decorations) 1 else 0);
}

/// Calls `gtk_window_set_keep_above`.
pub fn setAlwaysOnTop(self: *LinuxGtkBackend, win_id: types.WindowId, on_top: bool) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    c.gtk_window_set_keep_above(gtk_win, if (on_top) 1 else 0);
}

/// centre on the GDK primary monitor, converting physical px to CSS logical px.
pub fn centerWindow(self: *LinuxGtkBackend, win_id: types.WindowId, size: types.LogicalSize) types.WebviewError!void {
    const win = try requireGtkWindow(self, win_id);
    const screen = c.gtk_window_get_screen(win) orelse return error.PlatformFailure;
    const monitor = c.gdk_screen_get_primary_monitor(screen) orelse return error.PlatformFailure;
    var rect: c.GdkRectangle = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    c.gdk_monitor_get_geometry(monitor, &rect);
    const scale: f64 = @floatFromInt(c.gtk_widget_get_scale_factor(@ptrCast(win)));
    const cx = (@as(f64, @floatFromInt(rect.x)) + @as(f64, @floatFromInt(rect.width)) / 2.0) / scale;
    const cy = (@as(f64, @floatFromInt(rect.y)) + @as(f64, @floatFromInt(rect.height)) / 2.0) / scale;
    try self.setPosition(win_id, .xy(cx - size.width.v / 2.0, cy - size.height.v / 2.0));
    (self.windows.getPtr(win_id) orelse return error.WindowNotFound).creation.center = true;
}

/// Maps the shared cursor enum to GDK's cursor name. Mirrors `tao`'s Linux table
/// (`platform_impl/linux/event_loop.rs`, `impl CursorIcon::to_str`).
fn cursorName(icon: foundation.CursorIcon) [*:0]const u8 {
    return switch (icon) {
        .default => "default",
        .arrow => "arrow",
        .crosshair => "crosshair",
        .hand => "pointer",
        .text => "text",
        .move => "move",
        .wait => "wait",
        .help => "help",
        .progress => "progress",
        .not_allowed => "not-allowed",
        .resize_ew => "ew-resize",
        .resize_ns => "ns-resize",
        .grab => "grab",
        .grabbing => "grabbing",
    };
}

/// GTK 3 has no per-window theme API: `gtk-application-prefer-dark-theme` on the default
/// `GtkSettings` is process-wide and is exactly what upstream `tao` toggles on Linux.
fn applyThemePreference(theme: foundation.Theme) void {
    const settings = c.gtk_settings_get_default() orelse return;
    const prefer_dark: c.gboolean = if (theme == .dark) 1 else 0;
    c.g_object_set(
        settings,
        "gtk-application-prefer-dark-theme",
        prefer_dark,
        @as(?*anyopaque, null),
    );
}

/// Applies the cursor shape / visibility to whichever widget represents the window. The
/// `GdkWindow` only exists after realization, so a pre-show call is a harmless no-op.
fn applyCursor(widget: *c.GtkWidget, icon: foundation.CursorIcon, visible: bool) void {
    const display = c.gdk_display_get_default() orelse return;
    const gdk_window = c.gtk_widget_get_window(widget) orelse return;
    const cursor = if (visible)
        c.gdk_cursor_new_from_name(display, cursorName(icon))
    else
        c.gdk_cursor_new_for_display(display, c.GDK_BLANK_CURSOR);
    if (cursor) |cur| {
        c.gdk_window_set_cursor(gdk_window, cur);
        c.gdk_cursor_unref(cur);
    }
}

/// Converts window-relative physical cursor coordinates (`cursor_x`/`cursor_y`) to GDK
/// root/screen coordinates and warps the pointer there.
///
/// `gdk_window_get_origin` reports root coordinates in the same physical/device space as
/// `gdk_monitor_get_geometry`: `centerWindow` divides that geometry by the scale factor only
/// because `gtk_window_move` consumes logical pixels. Our input is already physical, so the
/// origin is added directly without scaling. (Wayland compositors may refuse the warp.)
fn warpCursor(widget: *c.GtkWidget, x: i32, y: i32) void {
    const display = c.gdk_display_get_default() orelse return;
    const seat = c.gdk_display_get_default_seat(display) orelse return;
    const pointer = c.gdk_seat_get_pointer(seat) orelse return;
    const gdk_window = c.gtk_widget_get_window(widget) orelse return;
    const screen = c.gtk_widget_get_screen(widget) orelse return;
    var root_x: c.gint = 0;
    var root_y: c.gint = 0;
    _ = c.gdk_window_get_origin(gdk_window, &root_x, &root_y);
    c.gdk_device_warp(pointer, screen, root_x + x, root_y + y);
}

/// Confines / releases the pointer with the GDK seat grab. Upstream `tao` leaves this a
/// no-op on Linux; GDK 3.20+ exposes a real per-seat grab, so use it.
fn setCursorGrab(widget: *c.GtkWidget, grab: bool) void {
    const display = c.gdk_display_get_default() orelse return;
    const seat = c.gdk_display_get_default_seat(display) orelse return;
    if (!grab) {
        c.gdk_seat_ungrab(seat);
        return;
    }
    const gdk_window = c.gtk_widget_get_window(widget) orelse return;
    _ = c.gdk_seat_grab(
        seat,
        gdk_window,
        c.GDK_SEAT_CAPABILITY_POINTER,
        0,
        null,
        null,
        null,
        null,
    );
}

/// `ignore_cursor_events`: an empty input region makes the window transparent to the pointer.
fn setIgnoreCursorEvents(widget: *c.GtkWidget, ignore: bool) void {
    const gdk_window = c.gtk_widget_get_window(widget) orelse return;
    if (!ignore) {
        c.gdk_window_input_shape_combine_region(gdk_window, null, 0, 0);
        return;
    }
    const empty = c.cairo_region_create() orelse return;
    defer c.cairo_region_destroy(empty);
    c.gdk_window_input_shape_combine_region(gdk_window, empty, 0, 0);
}

/// `plugin:window|set_icon`: copies packed RGBA8 pixels into a freshly allocated `GdkPixbuf`
/// (`gdk_pixbuf_new`) and installs it with `gtk_window_set_icon`.
///
/// The snapshot's bytes are borrowed for this synchronous call only, so the pixels are copied
/// into memory GDK owns; GTK refs the pixbuf and nothing keeps pointing into Zig memory. GTK
/// uses the toplevel's icon for the taskbar / window list (`_NET_WM_ICON`) and the WM
/// decoration, which is exactly `tao`'s `set_icon` on Linux.
fn applyWindowIcon(top: *c.GtkWidget, rgba: []const u8, width: u32, height: u32) bool {
    if (width == 0 or height == 0) return false;
    if (width > std.math.maxInt(c_int) / 4 or height > std.math.maxInt(c_int)) return false;
    const row_bytes: usize = @as(usize, width) * 4;
    if (rgba.len / row_bytes != height or rgba.len % row_bytes != 0) return false;

    const pixbuf = c.gdk_pixbuf_new(
        c.GDK_COLORSPACE_RGB,
        1, // has_alpha
        8, // bits_per_sample
        @intCast(width),
        @intCast(height),
    ) orelse return false;
    defer c.g_object_unref(pixbuf);

    const pixels = c.gdk_pixbuf_get_pixels(pixbuf);
    const stride: usize = @intCast(c.gdk_pixbuf_get_rowstride(pixbuf));
    var y: usize = 0;
    while (y < height) : (y += 1) {
        @memcpy(pixels[y * stride ..][0..row_bytes], rgba[y * row_bytes ..][0..row_bytes]);
    }
    c.gtk_window_set_icon(@ptrCast(top), pixbuf);
    return true;
}

/// Prepares a toplevel for a translucent WebView background. `gtk_widget_set_visual` only has
/// an effect before realization; once realized we keep the existing visual.
fn enableWindowTransparency(widget: *c.GtkWidget) void {
    c.gtk_widget_set_app_paintable(widget, 1);
    if (c.gtk_widget_get_realized(widget) != 0) return;
    if (c.gtk_widget_get_screen(widget)) |screen| {
        if (c.gdk_screen_get_rgba_visual(screen)) |visual| {
            c.gtk_widget_set_visual(widget, visual);
        }
    }
}

/// GTK 3 honours `hiddenTitle` (empty title), `theme` (app-wide dark preference) and
/// `userAgent`. The other string options have no GTK equivalent; they stay in the scalar
/// record instead of being dropped.
pub fn applyWindowCreationOptions(self: *LinuxGtkBackend, win_id: types.WindowId, cfg: types.WindowConfig) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    w.creation = types.creationOptions(cfg);
    // GTK's `gtk-application-prefer-dark-theme` is process-wide, so it is applied here once
    // per created window exactly like `tao`'s creation path.
    applyThemePreference(cfg.theme);
    if (cfg.hidden_title) {
        if (w.toplevel) |top| c.gtk_window_set_title(@ptrCast(top), "");
    }
    if (cfg.user_agent) |ua| {
        const z = self.allocator.dupeSentinel(u8, ua, 0) catch return error.OutOfMemory;
        defer self.allocator.free(z);
        c.webkit_settings_set_user_agent(c.webkit_web_view_get_settings(w.webview), z.ptr);
    }
}

/// Applies what GTK 3 can honestly do for each `WindowExtrasSnapshot` field. Fields with no
/// GTK 3 API are read and annotated below instead of being silently dropped.
pub fn applyWindowExtras(self: *LinuxGtkBackend, win_id: types.WindowId, extras: types.WindowExtrasSnapshot) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    const prev = w.extras;
    const first = !w.extras_applied;
    w.extras_applied = true;
    w.extras = extras;
    w.extras.icon_rgba = null;

    // App-wide `GtkSettings` preference; GTK 3 cannot theme one window independently.
    if (first or prev.theme != extras.theme) {
        applyThemePreference(extras.theme);
    }

    // GTK 3 itself has no taskbar progress / badge API. Upstream Tauri reaches the Unity
    // launcher through an optional `libunity` dependency that this backend does not link.
    _ = extras.progress_status;
    _ = extras.progress_value;
    _ = extras.badge_count;

    // Capture protection and window shadow / blur effects are compositor or portal features
    // with no portable GTK 3 call (upstream `tao` marks content protection unsupported too).
    _ = extras.content_protected;
    _ = extras.shadow;
    _ = extras.effect;

    // The WebView is the widget that fills either the toplevel or the host container, so all
    // widget-level operations work for embedded windows without a `GtkWindow`.
    const widget: *c.GtkWidget = if (w.toplevel) |t| t else @ptrCast(w.webview);

    if (extras.bg_set and (first or !prev.bg_set or prev.bg_r != extras.bg_r or prev.bg_g != extras.bg_g or prev.bg_b != extras.bg_b or prev.bg_a != extras.bg_a)) {
        const rgba: c.GdkRGBA = .{
            .red = @as(f64, @floatFromInt(extras.bg_r)) / 255.0,
            .green = @as(f64, @floatFromInt(extras.bg_g)) / 255.0,
            .blue = @as(f64, @floatFromInt(extras.bg_b)) / 255.0,
            .alpha = @as(f64, @floatFromInt(extras.bg_a)) / 255.0,
        };
        c.webkit_web_view_set_background_color(w.webview, &rgba);
        if (w.toplevel) |top| {
            if (extras.bg_a < 255) enableWindowTransparency(top);
        }
    }

    if (first or prev.cursor_icon != extras.cursor_icon or prev.cursor_visible != extras.cursor_visible) {
        applyCursor(widget, extras.cursor_icon, extras.cursor_visible);
    }
    // Warp only when the request changed: `WindowExtrasSnapshot` is sent in full after every
    // setter, so an unchanged (0, 0) default must not teleport the pointer.
    if (prev.cursor_x != extras.cursor_x or prev.cursor_y != extras.cursor_y) {
        warpCursor(widget, extras.cursor_x, extras.cursor_y);
    }
    if (prev.cursor_grab != extras.cursor_grab) setCursorGrab(widget, extras.cursor_grab);
    if (first or prev.ignore_cursor_events != extras.ignore_cursor_events) {
        setIgnoreCursorEvents(widget, extras.ignore_cursor_events);
    }

    if (w.toplevel) |top| {
        const win: *c.GtkWindow = @ptrCast(top);
        if (first or prev.skip_taskbar != extras.skip_taskbar) {
            c.gtk_window_set_skip_taskbar_hint(win, if (extras.skip_taskbar) 1 else 0);
        }
        if (first or prev.always_on_bottom != extras.always_on_bottom) {
            c.gtk_window_set_keep_below(win, if (extras.always_on_bottom) 1 else 0);
        }
        if (first or prev.enabled != extras.enabled) {
            c.gtk_widget_set_sensitive(top, if (extras.enabled) 1 else 0);
        }
        if (first or prev.visible_on_all_workspaces != extras.visible_on_all_workspaces) {
            if (extras.visible_on_all_workspaces) c.gtk_window_stick(win) else c.gtk_window_unstick(win);
        }
        // Every non-`none` attention level maps to the same WM urgency hint on Linux.
        if (first or prev.user_attention != extras.user_attention) {
            c.gtk_window_set_urgency_hint(win, if (extras.user_attention != .none) 1 else 0);
        }

        // Avoid allocating a second pixbuf for an icon already installed on this window.
        if (extras.icon_update) {
            if (extras.icon_rgba) |rgba| {
                if (w.applied_icon_hash != extras.icon_hash) {
                    if (!applyWindowIcon(top, rgba, extras.icon_width, extras.icon_height)) return error.PlatformFailure;
                    w.applied_icon_hash = extras.icon_hash;
                }
            } else if (w.applied_icon_hash != null) {
                c.gtk_window_set_icon(win, null);
                w.applied_icon_hash = null;
            }
        }
    } else if (extras.icon_update) {
        // Embedded WebViews do not own a GtkWindow; the host controls its icon.
        return error.Unsupported;
    }
}

/// Calls `gtk_window_present` for a toplevel. An embedded webview has no `GtkWindow` and its
/// host owns focus, so the C ABI overlay path stays `ZTS_WEBVIEW_OK` instead of `Unsupported`.
pub fn setFocus(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!void {
    const w = self.windows.getPtr(win_id) orelse return error.WindowNotFound;
    if (w.toplevel) |top| c.gtk_window_present(@ptrCast(top));
}

/// Calls `gtk_window_begin_move_drag` with the **current pointer position**.
///
/// `(0, 0)` is not "no position": GTK subtracts it from the window origin, so the window
/// jumps to the screen corner when a `data-tauri-drag-region` drag starts.
pub fn startDrag(self: *LinuxGtkBackend, win_id: types.WindowId) types.WebviewError!void {
    const gtk_win = try requireGtkWindow(self, win_id);
    var x: c.gint = 0;
    var y: c.gint = 0;
    if (c.gdk_display_get_default()) |display| {
        if (c.gdk_display_get_default_seat(display)) |seat| {
            if (c.gdk_seat_get_pointer(seat)) |pointer| {
                _ = c.gdk_device_get_position(pointer, null, &x, &y);
            }
        }
    }
    c.gtk_window_begin_move_drag(gtk_win, 1, x, y, 0);
}

test "Linux cursor mutation names match the upstream tao GTK table" {
    try testing.expectEqualStrings("default", std.mem.span(cursorName(.default)));
    try testing.expectEqualStrings("arrow", std.mem.span(cursorName(.arrow)));
    try testing.expectEqualStrings("pointer", std.mem.span(cursorName(.hand)));
    try testing.expectEqualStrings("ew-resize", std.mem.span(cursorName(.resize_ew)));
    try testing.expectEqualStrings("ns-resize", std.mem.span(cursorName(.resize_ns)));
    try testing.expectEqualStrings("grabbing", std.mem.span(cursorName(.grabbing)));
    // The shared enum is exhaustive, so every variant must have a GDK name.
    for (std.enums.values(foundation.CursorIcon)) |icon| {
        try testing.expect(std.mem.span(cursorName(icon)).len > 0);
    }
}
