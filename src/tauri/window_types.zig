//! Error set, wire DTOs, native state-change records and extras state of `plugin:window`.
//!
//! Re-exported unchanged through `window.zig`. Everything here is plain data: no allocation, no
//! locking, no host calls, so the registry and the command files can share it freely.

const std = @import("std");

const core = @import("zts_core");
const rpc = @import("zts_rpc");

/// `plugin:window` failures: the host blew up (`core.HostError`) or the request itself was wrong.
/// `MissingHostContext` means the plugin was used without a `Host` (a unit test forgot `.withHost`),
/// `UnknownWindowLabel` means the JS asked for a window that was never created.
pub const WindowPluginError = core.HostError || error{
    MissingHostContext,
    UnknownWindowLabel,
    /// `new WebviewWindow()` / `new Window()` sent a bad `label` or duplicated an existing one.
    InvalidLabel,
    DuplicateLabel,
    /// `options` was not a JSON object, or a required field had the wrong type.
    MalformedOptions,
    /// `options.url` used a scheme ziggurats never loads (`javascript:`, `file:`, …).
    InvalidUrl,
    /// A monitor/DPI command was called before a `MonitorRegistry` was attached.
    MonitorsUnavailable,
    /// An enum setter received a value Tauri does not define.
    InvalidValue,
    /// A native window event name outside the P1 allowlist was requested.
    IllegalWindowEvent,
};

/// Width/height pair as it arrives on the wire, in the unit named by the enclosing union arm.
pub const RawDims = struct {
    /// Width in the unit named by the caller (logical for `.Logical`, device pixels for `.Physical`).
    width: f64,
    /// Height in the same unit as `width`.
    height: f64,
};

/// X/Y pair as it arrives on the wire.
pub const RawPoint = struct {
    /// X position in the unit named by the caller.
    x: f64,
    /// Y position in the same unit as `x`.
    y: f64,
};

/// Wire-compatible with `@tauri-apps/api/dpi` `new Size(...)` (`{"Logical":{...}} | {"Physical":{...}}`).
pub const WireSize = union(enum) {
    /// Size in logical (CSS) pixels — the unit a page lays out in.
    Logical: RawDims,
    /// Size in device pixels; scaled by the window's factor before use.
    Physical: RawDims,

    /// Externally tagged (`{ "Logical": { width, height } }`), as upstream sends it.
    pub const json_union: rpc.UnionConfig = .{ .style = .external };

    /// Converts either arm to logical pixels, using `scale_factor` for the physical one.
    pub fn toLogical(self: WireSize, scale_factor: f64) core.LogicalSize {
        const sf = if (scale_factor > 0.0) scale_factor else 1.0;
        return switch (self) {
            .Logical => |d| .wh(d.width, d.height),
            .Physical => |d| .wh(d.width / sf, d.height / sf),
        };
    }
};

/// Wire-compatible with `@tauri-apps/api/dpi` `new Position(...)` (`{"Logical":{...}} | {"Physical":{...}}`).
pub const WirePosition = union(enum) {
    /// Position in logical (CSS) pixels.
    Logical: RawPoint,
    /// Position in device pixels.
    Physical: RawPoint,

    /// Externally tagged (`{ "Physical": { x, y } }`).
    pub const json_union: rpc.UnionConfig = .{ .style = .external };

    /// Converts either arm to logical pixels.
    pub fn toLogical(self: WirePosition, scale_factor: f64) core.LogicalPoint {
        const sf = if (scale_factor > 0.0) scale_factor else 1.0;
        return switch (self) {
            .Logical => |p| .xy(p.x, p.y),
            .Physical => |p| .xy(p.x / sf, p.y / sf),
        };
    }
};

/// Physical (device) pixels as reported by the host — what `@tauri-apps/api` expects back from
/// `innerSize()`. Divide by the scale factor to get the logical size the page was laid out in.
pub const PhysicalSizeDto = struct {
    /// Width in device pixels.
    width: i32,
    /// Height in device pixels.
    height: i32,
};

/// Physical (device) pixel position of the window's outer top-left corner.
pub const PhysicalPosDto = struct {
    /// X in device pixels, relative to the screen origin.
    x: i32,
    /// Y in device pixels, relative to the screen origin.
    y: i32,
};

/// `null` means "no constraint on that side", which is different from `0` (a window may not be
/// resized to 0×0 but the constraint itself is absent).
pub const SizeConstraintsDto = struct {
    /// Smallest allowed width in logical pixels; `null` = unconstrained.
    min_width: ?f64 = null,
    /// Smallest allowed height; `null` = unconstrained.
    min_height: ?f64 = null,
    /// Largest allowed width; `null` = unconstrained.
    max_width: ?f64 = null,
    /// Largest allowed height; `null` = unconstrained.
    max_height: ?f64 = null,
};
/// Kinds of OS-originated state changes `WindowRegistry` understands. The order
/// is identical to `zts_webview.WindowStateKind` on purpose: `DesktopRuntime` converts with
/// `@intFromEnum`, and rule 17 verifies the two lists never drift. `zts_tauri` does NOT import
/// `zts_webview` (dependency direction is preserved).
pub const NativeStateKind = enum {
    /// `minimized` state changed by the OS.
    minimized,
    /// Maximised / restored by the OS.
    maximized,
    /// Native fullscreen entered / left.
    fullscreen,
    /// `focused` state changed by the OS.
    focused,
    /// `visible` state changed by the OS.
    visible,
    /// `decorated` state changed by the OS.
    decorated,
    /// `resizable` state changed by the OS.
    resizable,
    /// `always on top` state changed by the OS.
    always_on_top,
    /// `moved` state changed by the OS.
    moved,
    /// `resized` state changed by the OS.
    resized,
};

/// One OS-originated state change, expressed only with `zts_core` types.
pub const NativeStateChange = struct {
    /// Window the change belongs to.
    window_id: core.WindowId,
    /// Which state changed.
    kind: NativeStateKind,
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
};

/// Title-bar theme requested by `set_theme` (`dark` / `light` / `system`).
/// Shared with `zts_foundation` so the webview backends and the wire layer cannot drift.
pub const Theme = core.foundation.Theme;
/// Taskbar progress-bar state accepted by `set_progress_bar`.
pub const ProgressStatus = core.foundation.ProgressStatus;
/// Cursor shapes accepted by `set_cursor_icon`.
pub const CursorIcon = core.foundation.CursorIcon;
/// User-attention levels accepted by `request_user_attention`.
pub const AttentionType = core.foundation.AttentionType;
/// Named background effects accepted by `set_effects`.
pub const Effect = core.foundation.Effect;

/// Pair of progress state and percentage used by `set_progress_bar`.
pub const ProgressUpdate = struct { status: ProgressStatus, progress: ?u8 };
/// RGBA background colour used by `set_background_color`.
pub const ColorValue = struct { r: u8, g: u8, b: u8, a: u8 };

/// State recorded by the remaining `plugin:window|set_*` commands.
///
/// Every field is a scalar or an enum, so no per-command allocation can leak and the state is
/// byte-identical on all three OSes. Visual effects that need a real OS object are applied by the
/// backend where available; the command always records the intent and emits the matching event.
pub const WindowExtras = struct {
    /// Requested title-bar theme.
    theme: Theme = .system,
    /// Hide the window from the taskbar / dock.
    skip_taskbar: bool = false,
    /// Progress-bar state.
    progress_status: ProgressStatus = .none,
    /// Progress percentage (0..100), or `null`.
    progress_value: ?u8 = null,
    /// Dock / taskbar badge count, or `null` to clear it.
    badge_count: ?u32 = null,
    /// Current cursor shape.
    cursor_icon: CursorIcon = .default,
    /// Cursor X position in physical pixels.
    cursor_x: i32 = 0,
    /// Cursor Y position in physical pixels.
    cursor_y: i32 = 0,
    /// Whether the cursor is grabbed (confined to the window).
    cursor_grab: bool = false,
    /// Whether the cursor is drawn.
    cursor_visible: bool = true,
    /// Let mouse events pass through the window.
    ignore_cursor_events: bool = false,
    /// Whether `plugin:window|center` was requested.
    centered: bool = false,
    /// Last requested user-attention type.
    user_attention: AttentionType = .none,
    /// Prevent screenshots / screen capture of this window.
    content_protected: bool = false,
    /// Show the window on every virtual desktop.
    visible_on_all_workspaces: bool = false,
    /// Whether the window draws a drop shadow.
    shadow: bool = true,
    /// Keep the window below every other window.
    always_on_bottom: bool = false,
    /// Whether the window accepts input.
    enabled: bool = true,
    /// Requested background effect.
    effect: Effect = .none,
    /// Whether a background colour was set.
    bg_set: bool = false,
    /// Background red channel.
    bg_r: u8 = 0,
    /// Background green channel.
    bg_g: u8 = 0,
    /// Background blue channel.
    bg_b: u8 = 0,
    /// Background alpha channel.
    bg_a: u8 = 255,
    /// Deterministic hash of the icon bytes supplied to `set_icon`.
    icon_hash: u64 = 0,
    /// Devtools open of this record.
    devtools_open: bool = false,
};

/// `SizeConstraintsDto` → the min/max sizes handed to `core.Host`; `null` clears that side.
/// A half-specified side keeps the other axis unconstrained (`0` for min, `16384` for max).
pub fn constraintBounds(dto: SizeConstraintsDto) struct { min: ?core.LogicalSize, max: ?core.LogicalSize } {
    const min: ?core.LogicalSize = if (dto.min_width != null or dto.min_height != null)
        .wh(dto.min_width orelse 0, dto.min_height orelse 0)
    else
        null;
    const max: ?core.LogicalSize = if (dto.max_width != null or dto.max_height != null)
        .wh(dto.max_width orelse 16384, dto.max_height orelse 16384)
    else
        null;
    return .{ .min = min, .max = max };
}

/// Names native backends / the app may push through `plugin:window|emit_window_event`. Keeping an
/// allowlist stops a webview from forging unrelated application events.
pub const window_event_names = [_][]const u8{
    "tauri://resize",
    "tauri://move",
    "tauri://focus",
    "tauri://blur",
    "tauri://scale-change",
    "tauri://theme-changed",
    "tauri://close-requested",
    "tauri://file-drop",
    "tauri://page-load",
    "tauri://navigation",
    "tauri://window-created",
    "tauri://window-destroyed",
    "tauri://window-flags-changed",
};

/// Whether a name is on the allowlist of native window events.
pub fn isWindowEventName(name: []const u8) bool {
    for (window_event_names) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}
