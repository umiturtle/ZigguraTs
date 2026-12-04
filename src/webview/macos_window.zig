//! Cocoa window creation, embedding, mutations, and window-extras policy.

const std = @import("std");
const testing = std.testing;
const foundation = @import("zts_foundation");

const MacOsBackend = @import("macos.zig").MacOsBackend;
const types = @import("types.zig");
const CocoaFrame = @import("macos.zig").CocoaFrame;
const coords = @import("coords.zig");
const shim = @import("macos_bindings.zig");

/// Native identity plus the window's last applied configuration.
pub const MacWindow = struct {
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

/// Returns the live native window record for a generational id.
pub fn requireWindow(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!*MacWindow {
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

/// The `NSView*` for `win_id`, or `null`.
pub fn nativeHandle(self: *MacOsBackend, win_id: types.WindowId) ?*anyopaque {
    const w = self.windows.getPtr(win_id) orelse return null;
    return shim.zts_macos_window_native(self.handle, w.native);
}

/// Overlay embedding: resize the child `WKWebView` to the host view's bounds.
/// The shim already installs an autoresizing mask, so this is for hosts that replace their
/// content view wholesale or want an explicit sync each frame next to `step(.poll)`.
pub fn fitParent(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    if (!w.embedded) return error.Unsupported;
    if (shim.zts_macos_window_fit_parent(self.handle, w.native) == 0) return error.WindowNotFound;
}

// -----------------------------------------------------------------------
// Window properties
// -----------------------------------------------------------------------

/// Calls `setTitle:`.
pub fn setTitle(self: *MacOsBackend, win_id: types.WindowId, title: []const u8) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    const z = self.allocator.dupeSentinel(u8, title, 0) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    shim.zts_macos_window_set_title(self.handle, w.native, z.ptr);
}

/// Calls `setContentSize:` in points.
pub fn setSize(self: *MacOsBackend, win_id: types.WindowId, size: types.LogicalSize) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_size(self.handle, w.native, size.width.v, size.height.v);
}

/// Calls `setContentMinSize:`.
pub fn setMinSize(self: *MacOsBackend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.min_size = size;
    if (size) |ms| {
        shim.zts_macos_window_set_min_size(self.handle, w.native, 1, ms.width.v, ms.height.v);
    } else {
        shim.zts_macos_window_set_min_size(self.handle, w.native, 0, 0, 0);
    }
}

/// Calls `setContentMaxSize:`.
pub fn setMaxSize(self: *MacOsBackend, win_id: types.WindowId, size: ?types.LogicalSize) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    w.max_size = size;
    if (size) |xs| {
        shim.zts_macos_window_set_max_size(self.handle, w.native, 1, xs.width.v, xs.height.v);
    } else {
        shim.zts_macos_window_set_max_size(self.handle, w.native, 0, 0, 0);
    }
}

/// `pos` is CSS top-left; converted to Cocoa bottom-left using the window's CURRENT height.
pub fn setPosition(self: *MacOsBackend, win_id: types.WindowId, pos: types.LogicalPoint) types.WebviewError!void {
    const w = try requireWindow(self, win_id);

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
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_resizable(self.handle, w.native, @intFromBool(resizable));
}

/// Calls `miniaturize:` / `deminiaturize:`.
pub fn setMinimized(self: *MacOsBackend, win_id: types.WindowId, minimized: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_minimized(self.handle, w.native, @intFromBool(minimized));
}

/// Calls `zoom:`.
pub fn setMaximized(self: *MacOsBackend, win_id: types.WindowId, maximized: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_maximized(self.handle, w.native, @intFromBool(maximized));
}

/// Calls `toggleFullScreen:`.
pub fn setFullscreen(self: *MacOsBackend, win_id: types.WindowId, fullscreen: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_fullscreen(self.handle, w.native, @intFromBool(fullscreen));
}

/// Calls `orderFront:` / `orderOut:`.
pub fn setVisible(self: *MacOsBackend, win_id: types.WindowId, visible: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_visible(self.handle, w.native, @intFromBool(visible));
}

/// Toggles `.titled` on the style mask.
pub fn setDecorations(self: *MacOsBackend, win_id: types.WindowId, decorations: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_decorations(self.handle, w.native, @intFromBool(decorations));
}

/// Calls `setLevel:(NSFloatingWindowLevel)`.
pub fn setAlwaysOnTop(self: *MacOsBackend, win_id: types.WindowId, on_top: bool) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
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
    (try requireWindow(self, win_id)).creation.center = true;
}

/// Cocoa honours `theme`, `hiddenTitle`, `titleBarStyle`, `userAgent` and
/// `tabbingIdentifier`; the rest stay in the scalar record for 3-OS parity.
pub fn applyWindowCreationOptions(self: *MacOsBackend, win_id: types.WindowId, cfg: types.WindowConfig) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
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
    const w = try requireWindow(self, win_id);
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
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_set_focus(self.handle, w.native);
}

/// Calls `performWindowDragWithEvent:` semantics via the shim.
pub fn startDrag(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_start_drag(self.handle, w.native);
}

// -----------------------------------------------------------------------
// Web content
// -----------------------------------------------------------------------

/// Adds a `WKUserScript` at document start.
pub fn addInitScript(self: *MacOsBackend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    const z = self.allocator.dupeSentinel(u8, script, 0) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    shim.zts_macos_window_add_init_script(self.handle, w.native, z.ptr);
}

/// Calls `evaluateJavaScript:completionHandler:`.
pub fn evalJs(self: *MacOsBackend, win_id: types.WindowId, script: []const u8) types.WebviewError!void {
    if (script.len == 0) return;
    const w = try requireWindow(self, win_id);
    const z = self.allocator.dupeSentinel(u8, script, 0) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    shim.zts_macos_window_eval_js(self.handle, w.native, z.ptr);
}

/// Calls `loadRequest:` with an `NSURLRequest`.
pub fn navigate(self: *MacOsBackend, win_id: types.WindowId, url: []const u8) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    const z = self.allocator.dupeSentinel(u8, url, 0) catch return error.OutOfMemory;
    defer self.allocator.free(z);
    shim.zts_macos_window_navigate(self.handle, w.native, z.ptr);
}

/// Calls `loadHTMLString:baseURL:`.
pub fn loadHtml(self: *MacOsBackend, win_id: types.WindowId, html: []const u8, base_uri: ?[]const u8) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    const hz = self.allocator.dupeSentinel(u8, html, 0) catch return error.OutOfMemory;
    defer self.allocator.free(hz);
    const bz = if (base_uri) |b| (self.allocator.dupeSentinel(u8, b, 0) catch return error.OutOfMemory) else null;
    defer if (bz) |s| self.allocator.free(s);
    shim.zts_macos_window_load_html(self.handle, w.native, hz.ptr, if (bz) |s| s.ptr else null);
}

/// Opens the Safari Web Inspector.
pub fn openDevtools(self: *MacOsBackend, win_id: types.WindowId) types.WebviewError!void {
    const w = try requireWindow(self, win_id);
    shim.zts_macos_window_open_devtools(self.handle, w.native);
}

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
