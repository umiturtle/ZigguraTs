//! C ABI of the Objective-C AppKit/WebKit shim (`macos_shim.m`).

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

/// Creates the AppKit and WebKit context with the requested activation policy.
pub extern fn zts_macos_backend_new(regular: c_int) ?*anyopaque;
/// Releases the shared AppKit and WebKit context.
pub extern fn zts_macos_backend_free(h: ?*anyopaque) void;
/// C callback invoked when the shim finishes reading a zero-copy response buffer.
const ReleaseCb = *const fn (ctx: ?*anyopaque) callconv(.c) void;

/// Runs one AppKit loop iteration, optionally waiting for an event.
pub extern fn zts_macos_step(h: ?*anyopaque, block: c_int) c_int;
/// Pumps AppKit events for up to `ms` milliseconds during shutdown drain.
pub extern fn zts_macos_drain_ms(h: ?*anyopaque, ms: c_int) void;
/// Posts an application-defined event to wake the AppKit loop.
pub extern fn zts_macos_wakeup(h: ?*anyopaque) void;
/// Marks the app for termination and wakes its loop.
pub extern fn zts_macos_request_quit(h: ?*anyopaque) void;
/// Reports whether app termination was requested.
pub extern fn zts_macos_quit_requested(h: ?*anyopaque) c_int;
/// Returns the number of native CORS preflights served.
pub extern fn zts_macos_preflight_count(h: ?*anyopaque) u64;
/// Binds the JS message and window lifecycle callbacks.
pub extern fn zts_macos_set_callbacks(
    h: ?*anyopaque,
    msg_userdata: ?*anyopaque,
    msg_cb: MessageCb,
    close_userdata: ?*anyopaque,
    close_cb: CloseCb,
    state_userdata: ?*anyopaque,
    state_cb: StateCb,
) void;
/// Writes the usable Cocoa screen frame in points.
pub extern fn zts_macos_screen_visible_frame(h: ?*anyopaque, x: ?*f64, y: ?*f64, w: ?*f64, ht: ?*f64) void;

/// Routes a WebKit URI scheme to the supplied Zig callback.
pub extern fn zts_macos_register_scheme(h: ?*anyopaque, scheme: [*:0]const u8, userdata: ?*anyopaque, cb: SchemeCb) void;
/// Delivers the HTTP-like reply for a pending WebKit task.
pub extern fn zts_macos_scheme_respond(
    h: ?*anyopaque,
    token: u64,
    status: c_int,
    content_type: [*:0]const u8,
    names: [*]const ?[*:0]const u8,
    values: [*]const ?[*:0]const u8,
    count: usize,
    body: ?[*]const u8,
    body_len: usize,
    release_cb: ?ReleaseCb,
    release_ctx: ?*anyopaque,
) void;
/// Fails a pending WebKit task, if it is still live.
pub extern fn zts_macos_scheme_fail(h: ?*anyopaque, token: u64) void;

/// Creates an NSWindow or embeds a WKWebView in the supplied host view.
pub extern fn zts_macos_window_new(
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
/// Closes the native window and removes its record.
pub extern fn zts_macos_window_close(h: ?*anyopaque, ident: u64) c_int;
/// Returns the NSView associated with a native window id.
pub extern fn zts_macos_window_native(h: ?*anyopaque, ident: u64) ?*anyopaque;
/// Overlay embedding: 1 when resized, 0 when the window is not embedded.
pub extern fn zts_macos_window_fit_parent(h: ?*anyopaque, ident: u64) c_int;
/// Writes the native window frame in Cocoa points.
pub extern fn zts_macos_window_frame(h: ?*anyopaque, ident: u64, x: ?*f64, y: ?*f64, w: ?*f64, ht: ?*f64) void;
/// Sets the NSWindow title.
pub extern fn zts_macos_window_set_title(h: ?*anyopaque, ident: u64, title: [*:0]const u8) void;
/// Resizes the window content area in points.
pub extern fn zts_macos_window_set_size(h: ?*anyopaque, ident: u64, width: f64, height: f64) void;
/// Sets or clears the minimum content size.
pub extern fn zts_macos_window_set_min_size(h: ?*anyopaque, ident: u64, enabled: c_int, width: f64, height: f64) void;
/// Sets or clears the maximum content size.
pub extern fn zts_macos_window_set_max_size(h: ?*anyopaque, ident: u64, enabled: c_int, width: f64, height: f64) void;
/// Sets the Cocoa window origin in points.
pub extern fn zts_macos_window_set_position(h: ?*anyopaque, ident: u64, x: f64, y: f64) void;
/// Toggles the resizable style mask.
pub extern fn zts_macos_window_set_resizable(h: ?*anyopaque, ident: u64, value: c_int) void;
/// Miniaturizes or restores the NSWindow.
pub extern fn zts_macos_window_set_minimized(h: ?*anyopaque, ident: u64, value: c_int) void;
/// Zooms or unzooms the NSWindow.
pub extern fn zts_macos_window_set_maximized(h: ?*anyopaque, ident: u64, value: c_int) void;
/// Toggles the native fullscreen state.
pub extern fn zts_macos_window_set_fullscreen(h: ?*anyopaque, ident: u64, value: c_int) void;
/// Orders the NSWindow in or out.
pub extern fn zts_macos_window_set_visible(h: ?*anyopaque, ident: u64, value: c_int) void;
/// Toggles the native window decorations.
pub extern fn zts_macos_window_set_decorations(h: ?*anyopaque, ident: u64, value: c_int) void;
/// Applies window layering, capture protection, workspace and input options.
pub extern fn zts_macos_apply_extras(h: ?*anyopaque, ident: u64, below: c_int, protect: c_int, all_spaces: c_int, accepts_input: c_int) void;
/// Applies the titlebar, user agent, and tabbing options.
pub extern fn zts_macos_apply_creation_options(h: ?*anyopaque, ident: u64, hidden_title: c_int, style: [*:0]const u8, user_agent: ?[*:0]const u8, tabbing: ?[*:0]const u8) void;

// -- `plugin:window` P1 #8 extras (`WindowExtrasSnapshot`) -----------------
// Ordinals are the shared `zts_foundation` enum values; the shim's C switch table mirrors
// them, and the "macOS shim ordinals" test in `macos_window.zig` pins the hand-off.
/// App-wide `NSApp.appearance` (`Theme`: system=0, dark=1, light=2).
pub extern fn zts_macos_set_theme(theme: c_int) void;
/// Per-window `[NSWindow setBackgroundColor:]`; `set == 0` restores the default/transparent clear.
pub extern fn zts_macos_window_set_background(h: ?*anyopaque, ident: u64, set: c_int, r: c_int, g: c_int, b: c_int, a: c_int) void;
/// App-wide `NSApp.dockTile.badgeLabel`; `has_count == 0` clears it.
pub extern fn zts_macos_set_badge_count(h: ?*anyopaque, has_count: c_int, count: c_uint) void;
/// App-wide `[NSApp setApplicationIconImage:]` built from packed RGBA8 (`NSBitmapImageRep`).
/// `rgba == null` restores the bundle icon (`setApplicationIconImage:nil`).
pub extern fn zts_macos_set_application_icon(h: ?*anyopaque, rgba: ?[*]const u8, len: usize, width: c_uint, height: c_uint) c_int;
/// App-wide Dock-tile progress indicator (`ProgressStatus`: none=0 … error=4).
pub extern fn zts_macos_set_progress(h: ?*anyopaque, status: c_int, has_value: c_int, value: c_int) void;
/// `NSCursor` selector for `CursorIcon` (shared ordinals 0..13).
pub extern fn zts_macos_set_cursor_icon(h: ?*anyopaque, ident: u64, icon: c_int) void;
/// `CGWarpMouseCursorPosition`; x/y are physical pixels from the WebView's CSS top-left.
pub extern fn zts_macos_set_cursor_position(h: ?*anyopaque, ident: u64, x: f64, y: f64) void;
/// `CGAssociateMouseAndMouseCursorPosition(!grab)`.
pub extern fn zts_macos_set_cursor_grab(grab: c_int) void;
/// Pairs `CGDisplayHideCursor` / `CGDisplayShowCursor` (app-wide, as AppKit cursors are).
pub extern fn zts_macos_set_cursor_visible(h: ?*anyopaque, visible: c_int) void;
/// `[NSApp requestUserAttention:]` (`AttentionType`: critical=1, informational=2).
pub extern fn zts_macos_request_attention(kind: c_int) void;
/// `[NSWindow setHasShadow:]`.
pub extern fn zts_macos_window_set_shadow(h: ?*anyopaque, ident: u64, has_shadow: c_int) void;
/// `NSVisualEffectView` behind the WebView (`Effect`: none=0 … tabbed=4).
pub extern fn zts_macos_window_set_effect(h: ?*anyopaque, ident: u64, effect: c_int) void;
/// Closest AppKit approximation (no per-window Dock entry exists).
pub extern fn zts_macos_window_set_skip_taskbar(h: ?*anyopaque, ident: u64, skip: c_int) void;
/// Switches between the normal and floating window levels.
pub extern fn zts_macos_window_set_always_on_top(h: ?*anyopaque, ident: u64, value: c_int) void;
/// Makes the window key and brings it to front.
pub extern fn zts_macos_window_set_focus(h: ?*anyopaque, ident: u64) void;
/// Begins moving the window using the current mouse event.
pub extern fn zts_macos_window_start_drag(h: ?*anyopaque, ident: u64) void;
/// Installs a document-start user script.
pub extern fn zts_macos_window_add_init_script(h: ?*anyopaque, ident: u64, script: [*:0]const u8) void;
/// Evaluates JavaScript in the window's WKWebView.
pub extern fn zts_macos_window_eval_js(h: ?*anyopaque, ident: u64, script: [*:0]const u8) void;
/// Navigates the WKWebView to a URL.
pub extern fn zts_macos_window_navigate(h: ?*anyopaque, ident: u64, url: [*:0]const u8) void;
/// Loads HTML into the WKWebView with an optional base URL.
pub extern fn zts_macos_window_load_html(h: ?*anyopaque, ident: u64, html: [*:0]const u8, base_url: ?[*:0]const u8) void;
/// Opens the WebKit inspector when available.
pub extern fn zts_macos_window_open_devtools(h: ?*anyopaque, ident: u64) void;

/// Screenshot completion: `bytes == null` means the render failed.
const CaptureCb = *const fn (userdata: ?*anyopaque, win: u64, bytes: ?*const anyopaque, len: usize) callconv(.c) void;
/// Requests an asynchronous snapshot of the window's WebView.
pub extern fn zts_macos_window_capture(h: ?*anyopaque, ident: u64, userdata: ?*anyopaque, cb: CaptureCb) void;
