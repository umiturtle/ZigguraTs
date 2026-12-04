//! `plugin:window|*` Multi-Window Registry & Tauri v2 Wire Commands (`src/tauri/window.zig`).
//!
//! Matches `@tauri-apps/api/window` & `@tauri-apps/api/dpi` wire formats bit-for-bit:
//! - Incoming `Size` uses Rust `serde` external tagging: `{"Logical":{"width":...,"height":...}}`
//!   or `{"Physical":{"width":...,"height":...}}` (via `pub const json_union = .{ .style = .external }`).
//! - Outgoing size/position queries (`inner_size`, `outer_size`, `inner_position`, `outer_position`)
//!   return physical pixel structs `{ width, height }` / `{ x, y }` scaled by `scale_factor`.
//! - Every mutation delegates immediately to `ctx.host` VTable (`WebviewHost`, `BridgeHost`, or `RecordingHost`).
//!
//! This file is the public surface. The implementation lives in focused siblings:
//! `window_types.zig` (errors, wire DTOs, extras state), `window_options.zig` (labels and
//! `WindowOptions`), `window_registry.zig` (`WindowRegistry`, `openWindow`), `window_support.zig`
//! (shared command plumbing) and the `window_commands_*.zig` files aliased into `Commands`.

const window_types = @import("window_types.zig");
const window_options = @import("window_options.zig");
const window_registry = @import("window_registry.zig");
const window_commands_extras = @import("window_commands_extras.zig");
const window_commands_query = @import("window_commands_query.zig");
const window_commands_lifecycle = @import("window_commands_lifecycle.zig");

// ---- Errors, labels and `WindowOptions` ----------------------------------------------------

/// `plugin:window` failures: a host error or a malformed request.
pub const WindowPluginError = window_types.WindowPluginError;
/// Maximum label length accepted by `isValidLabel`.
pub const max_label_len = window_options.max_label_len;
/// Tauri v2 label grammar: `a-zA-Z0-9-/:_`.
pub const isValidLabel = window_options.isValidLabel;
/// JSON helpers shared by `plugin:window|create` and `plugin:webview|*`.
pub const JsonHelpers = window_options.JsonHelpers;
/// Normalises `options.url` into a URL the custom-protocol router can serve.
pub const normalizeUrl = window_options.normalizeUrl;
/// Builds a `core.WindowSpec` from the raw `{ label, ...WindowOptions }` object.
pub const specFromOptions = window_options.specFromOptions;

// ---- Wire DTOs ------------------------------------------------------------------------------

/// Width/height pair as it arrives on the wire.
pub const RawDims = window_types.RawDims;
/// X/Y pair as it arrives on the wire.
pub const RawPoint = window_types.RawPoint;
/// `@tauri-apps/api/dpi` `Size` (`{"Logical":{...}} | {"Physical":{...}}`).
pub const WireSize = window_types.WireSize;
/// `@tauri-apps/api/dpi` `Position` (`{"Logical":{...}} | {"Physical":{...}}`).
pub const WirePosition = window_types.WirePosition;
/// Window size in physical (device) pixels.
pub const PhysicalSizeDto = window_types.PhysicalSizeDto;
/// Window position in physical (device) pixels.
pub const PhysicalPosDto = window_types.PhysicalPosDto;
/// Min/max size constraints; `null` means "no constraint on that side".
pub const SizeConstraintsDto = window_types.SizeConstraintsDto;
/// Converts `SizeConstraintsDto` into the min/max sizes handed to `core.Host`.
pub const constraintBounds = window_types.constraintBounds;

// ---- Native state and extras ----------------------------------------------------------------

/// Kinds of OS-originated state changes `WindowRegistry` understands.
pub const NativeStateKind = window_types.NativeStateKind;
/// One OS-originated state change, expressed only with `zts_core` types.
pub const NativeStateChange = window_types.NativeStateChange;
/// Title-bar theme requested by `set_theme` (`dark` / `light` / `system`).
pub const Theme = window_types.Theme;
/// Taskbar progress-bar state accepted by `set_progress_bar`.
pub const ProgressStatus = window_types.ProgressStatus;
/// Cursor shapes accepted by `set_cursor_icon`.
pub const CursorIcon = window_types.CursorIcon;
/// User-attention levels accepted by `request_user_attention`.
pub const AttentionType = window_types.AttentionType;
/// Named background effects accepted by `set_effects`.
pub const Effect = window_types.Effect;
/// Pair of progress state and percentage used by `set_progress_bar`.
pub const ProgressUpdate = window_types.ProgressUpdate;
/// RGBA background colour used by `set_background_color`.
pub const ColorValue = window_types.ColorValue;
/// State recorded by the remaining `plugin:window|set_*` commands.
pub const WindowExtras = window_types.WindowExtras;
/// Names accepted by `plugin:window|emit_window_event`.
pub const window_event_names = window_types.window_event_names;
/// Whether a name is on the allowlist of native window events.
pub const isWindowEventName = window_types.isWindowEventName;

// ---- Registry ---------------------------------------------------------------------------------

/// One live window in the registry, with its label and last known state.
pub const TrackedWindow = window_registry.TrackedWindow;
/// Label ⇄ `WindowId` map for `plugin:window`, guarded by a mutex.
pub const WindowRegistry = window_registry.WindowRegistry;
/// Opens a window through the runtime factory or `ctx.host`, then registers it.
pub const openWindow = window_registry.openWindow;

/// `plugin:window|*` RPC command namespace (`Schema` key: `.window`).
///
/// Every command is implemented in a `window_commands_*.zig` sibling and aliased here in the
/// original declaration order, so the generated wire names and their order are unchanged.
pub const Commands = struct {
    /// Every command in this namespace starts with this prefix.
    pub const rpc_prefix = "plugin:window|";
    /// The state type `zts_rpc` resolves per app; identical to `WindowRegistry` here.
    pub const RpcState = WindowRegistry;

    /// `plugin:window|create` — `new Window(label, options)`.
    pub const create = window_commands_lifecycle.create;
    /// `plugin:window|available_monitors` — all displays in physical pixels.
    pub const available_monitors = window_commands_extras.available_monitors;
    /// `plugin:window|primary_monitor` — the first display.
    pub const primary_monitor = window_commands_extras.primary_monitor;
    /// `plugin:window|current_monitor` — the display containing the window's centre.
    pub const current_monitor = window_commands_extras.current_monitor;
    /// `plugin:window|monitor_from_point` — the display containing a physical pixel.
    pub const monitor_from_point = window_commands_extras.monitor_from_point;
    /// `plugin:window|cursor_position` — the cursor in physical pixels.
    pub const cursor_position = window_commands_extras.cursor_position;
    /// `plugin:window|emit_window_event` — pushes a native window event to JS listeners.
    pub const emit_window_event = window_commands_extras.emit_window_event;
    /// `plugin:window|set_theme` — `system` / `dark` / `light`.
    pub const set_theme = window_commands_extras.set_theme;
    /// `plugin:window|set_skip_taskbar`.
    pub const set_skip_taskbar = window_commands_extras.set_skip_taskbar;
    /// `plugin:window|set_progress_bar` — `status` + optional 0..100 percentage.
    pub const set_progress_bar = window_commands_extras.set_progress_bar;
    /// `plugin:window|set_badge_count` — `null` clears the badge.
    pub const set_badge_count = window_commands_extras.set_badge_count;
    /// `plugin:window|set_cursor_icon`.
    pub const set_cursor_icon = window_commands_extras.set_cursor_icon;
    /// `plugin:window|set_cursor_position` — physical pixels.
    pub const set_cursor_position = window_commands_extras.set_cursor_position;
    /// `plugin:window|set_cursor_grab`.
    pub const set_cursor_grab = window_commands_extras.set_cursor_grab;
    /// `plugin:window|set_cursor_visible`.
    pub const set_cursor_visible = window_commands_extras.set_cursor_visible;
    /// `plugin:window|set_ignore_cursor_events`.
    pub const set_ignore_cursor_events = window_commands_extras.set_ignore_cursor_events;
    /// `plugin:window|center` — records the request; the backend centres the window when it can.
    pub const center = window_commands_extras.center;
    /// `plugin:window|request_user_attention` — `none` / `critical` / `informational`.
    pub const request_user_attention = window_commands_extras.request_user_attention;
    /// `plugin:window|set_content_protected`.
    pub const set_content_protected = window_commands_extras.set_content_protected;
    /// `plugin:window|set_visible_on_all_workspaces`.
    pub const set_visible_on_all_workspaces = window_commands_extras.set_visible_on_all_workspaces;
    /// `plugin:window|set_shadow`.
    pub const set_shadow = window_commands_extras.set_shadow;
    /// `plugin:window|set_effects` — one named effect; unknown names are refused.
    pub const set_effects = window_commands_extras.set_effects;
    /// `plugin:window|set_background_color` — RGBA, all four channels 0..255.
    pub const set_background_color = window_commands_extras.set_background_color;
    /// `plugin:window|set_icon` — sends RGBA pixels, dimensions, and a deduplication hash to the host.
    pub const set_icon = window_commands_extras.set_icon;
    /// `plugin:window|set_always_on_bottom` / `set_enabled` — the last two scalar setters.
    pub const set_always_on_bottom = window_commands_extras.set_always_on_bottom;
    /// Enables or disables window input and emits a flags-changed event.
    pub const set_enabled = window_commands_extras.set_enabled;
    /// `plugin:window|get_all_windows` — labels of every open window.
    pub const get_all_windows = window_commands_query.get_all_windows;
    /// `plugin:window|scale_factor` — device pixel ratio of the window (1.0 = no HiDPI).
    pub const scale_factor = window_commands_query.scale_factor;
    /// `plugin:window|inner_size` — client-area size in device pixels.
    pub const inner_size = window_commands_query.inner_size;
    /// `plugin:window|outer_size` — size including the frame, in device pixels.
    pub const outer_size = window_commands_query.outer_size;
    /// `plugin:window|inner_position` — client-area origin in device pixels.
    pub const inner_position = window_commands_query.inner_position;
    /// `plugin:window|outer_position` — window origin including the frame, in device pixels.
    pub const outer_position = window_commands_query.outer_position;
    /// `plugin:window|title` — current title.
    pub const title = window_commands_query.title;
    /// `plugin:window|theme` — title-bar theme (`"system"` / `"dark"` / `"light"`).
    pub const theme = window_commands_query.theme;
    /// `plugin:window|is_fullscreen`.
    pub const is_fullscreen = window_commands_query.is_fullscreen;
    /// `plugin:window|is_minimized`.
    pub const is_minimized = window_commands_query.is_minimized;
    /// `plugin:window|is_maximized`.
    pub const is_maximized = window_commands_query.is_maximized;
    /// `plugin:window|is_focused`.
    pub const is_focused = window_commands_query.is_focused;
    /// `plugin:window|is_decorated`.
    pub const is_decorated = window_commands_query.is_decorated;
    /// `plugin:window|is_resizable`.
    pub const is_resizable = window_commands_query.is_resizable;
    /// `plugin:window|is_maximizable`.
    pub const is_maximizable = window_commands_query.is_maximizable;
    /// `plugin:window|is_minimizable`.
    pub const is_minimizable = window_commands_query.is_minimizable;
    /// `plugin:window|is_closable`.
    pub const is_closable = window_commands_query.is_closable;
    /// `plugin:window|is_visible`.
    pub const is_visible = window_commands_query.is_visible;
    /// `plugin:window|is_enabled`.
    pub const is_enabled = window_commands_query.is_enabled;
    /// `plugin:window|is_always_on_top`.
    pub const is_always_on_top = window_commands_query.is_always_on_top;
    /// `plugin:window|set_title` — replaces the title bar text.
    pub const set_title = window_commands_lifecycle.set_title;
    /// `plugin:window|set_size` — resizes to a `Logical` or `Physical` size.
    pub const set_size = window_commands_lifecycle.set_size;
    /// `plugin:window|set_min_size` — sets or clears (`null`) the lower resize bound.
    pub const set_min_size = window_commands_lifecycle.set_min_size;
    /// `plugin:window|set_max_size` — sets or clears (`null`) the upper resize bound.
    pub const set_max_size = window_commands_lifecycle.set_max_size;
    /// `plugin:window|set_size_constraints` — sets both bounds at once; absent fields are cleared.
    pub const set_size_constraints = window_commands_lifecycle.set_size_constraints;
    /// `plugin:window|set_position` — moves the window (logical or physical).
    pub const set_position = window_commands_lifecycle.set_position;
    /// `plugin:window|set_fullscreen` — enters or leaves fullscreen.
    pub const set_fullscreen = window_commands_lifecycle.set_fullscreen;
    /// `plugin:window|minimize` — minimises (iconifies) the window.
    pub const minimize = window_commands_lifecycle.minimize;
    /// `plugin:window|unminimize` — restores a minimised window.
    pub const unminimize = window_commands_lifecycle.unminimize;
    /// `plugin:window|maximize` — maximises / zooms the window.
    pub const maximize = window_commands_lifecycle.maximize;
    /// `plugin:window|unmaximize` — restores a maximised window.
    pub const unmaximize = window_commands_lifecycle.unmaximize;
    /// `plugin:window|toggle_maximize` — flips the maximised state.
    pub const toggle_maximize = window_commands_lifecycle.toggle_maximize;
    /// `plugin:window|internal_toggle_maximize` — the double-click-on-titlebar path; same effect as `toggle_maximize`, kept separate so the JS shim can call it with a different argument shape.
    pub const internal_toggle_maximize = window_commands_lifecycle.internal_toggle_maximize;
    /// `plugin:window|show` — maps the window (and focuses it if it was hidden).
    pub const show = window_commands_lifecycle.show;
    /// `plugin:window|hide` — unmaps the window without destroying it.
    pub const hide = window_commands_lifecycle.hide;
    /// `plugin:window|close` — asks the window to close (close handlers still run).
    pub const close = window_commands_lifecycle.close;
    /// `plugin:window|destroy` — closes the window unconditionally, skipping close handlers.
    pub const destroy = window_commands_lifecycle.destroy;
    /// `plugin:window|set_decorations` — adds or removes the native frame and title bar.
    pub const set_decorations = window_commands_lifecycle.set_decorations;
    /// `plugin:window|set_always_on_top` — keeps the window above (or below) others.
    pub const set_always_on_top = window_commands_lifecycle.set_always_on_top;
    /// `plugin:window|set_resizable` — toggles user resizing.
    pub const set_resizable = window_commands_lifecycle.set_resizable;
    /// `plugin:window|set_focus` — raises and focuses the window.
    pub const set_focus = window_commands_lifecycle.set_focus;
    /// `plugin:window|start_dragging` — begins an OS window move from the current cursor position.
    pub const start_dragging = window_commands_lifecycle.start_dragging;
};

test {
    _ = window_types;
    _ = window_options;
    _ = window_registry;
    _ = @import("window_support.zig");
    _ = window_commands_extras;
    _ = window_commands_query;
    _ = window_commands_lifecycle;
    _ = @import("window_commands_test.zig");
}
