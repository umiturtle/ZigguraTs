//! `plugin:window|*` commands for monitors / DPI, native window events and the scalar "extras"
//! setters (`set_theme`, `set_progress_bar`, `set_cursor_*`, `set_icon`, …).
//!
//! Aliased into `window.Commands`, which is the namespace `zts_rpc.Schema` binds.

const std = @import("std");
const Allocator = std.mem.Allocator;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const monitor = @import("monitor.zig");
const image = @import("image.zig");
const window_types = @import("window_types.zig");
const window_options = @import("window_options.zig");
const window_registry = @import("window_registry.zig");
const window_support = @import("window_support.zig");

const WindowPluginError = window_types.WindowPluginError;
const WireSize = window_types.WireSize;
const WirePosition = window_types.WirePosition;
const PhysicalSizeDto = window_types.PhysicalSizeDto;
const PhysicalPosDto = window_types.PhysicalPosDto;
const SizeConstraintsDto = window_types.SizeConstraintsDto;
const Theme = window_types.Theme;
const ProgressStatus = window_types.ProgressStatus;
const CursorIcon = window_types.CursorIcon;
const AttentionType = window_types.AttentionType;
const Effect = window_types.Effect;
const ProgressUpdate = window_types.ProgressUpdate;
const ColorValue = window_types.ColorValue;
const WindowExtras = window_types.WindowExtras;
const constraintBounds = window_types.constraintBounds;
const isWindowEventName = window_types.isWindowEventName;
const specFromOptions = window_options.specFromOptions;
const WindowRegistry = window_registry.WindowRegistry;
const openWindow = window_registry.openWindow;
const resolveTarget = window_support.resolveTarget;
const emitWindowEvent = window_support.emitWindowEvent;
const applyExtras = window_support.applyExtras;
const extrasSnapshot = window_support.extrasSnapshot;

// ---- P1 #9: Monitor / DPI --------------------------------------------------------------

fn monitorsOf(reg: *WindowRegistry) WindowPluginError!*monitor.MonitorRegistry {
    return reg.monitors orelse error.MonitorsUnavailable;
}

/// `plugin:window|available_monitors` — all displays in physical pixels.
/// Without a `MonitorRegistry` this answers `MonitorsUnavailable`, not a misleading `OutOfMemory`.
pub fn available_monitors(ctx: *rpc.Ctx, reg: *WindowRegistry) WindowPluginError![]const monitor.Monitor {
    return (try monitorsOf(reg)).all(ctx.scratch);
}

/// `plugin:window|primary_monitor` — the first display.
pub fn primary_monitor(_: *rpc.Ctx, reg: *WindowRegistry) WindowPluginError!monitor.Monitor {
    return (try monitorsOf(reg)).primary();
}

/// `plugin:window|current_monitor` — the display containing the window's centre.
pub fn current_monitor(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null },
) WindowPluginError!?monitor.Monitor {
    const m = try monitorsOf(reg);
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    const center_pos: ?struct { x: i32, y: i32 } = blk: {
        reg.mu.lockUncancelable(reg.io);
        defer reg.mu.unlock(reg.io);
        const found = reg.findLocked(args.label, fb) orelse break :blk null;
        break :blk .{
            .x = @intFromFloat(@round(found.position.x.v + found.size.width.v / 2)),
            .y = @intFromFloat(@round(found.position.y.v + found.size.height.v / 2)),
        };
    };
    const c = center_pos orelse return m.primary();
    return m.fromPoint(c.x, c.y) orelse m.primary();
}

/// `plugin:window|monitor_from_point` — the display containing a physical pixel.
pub fn monitor_from_point(
    _: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { x: i32, y: i32 },
) WindowPluginError!?monitor.Monitor {
    return (try monitorsOf(reg)).fromPoint(args.x, args.y);
}

/// `plugin:window|cursor_position` — the cursor in physical pixels.
pub fn cursor_position(_: *rpc.Ctx, reg: *WindowRegistry) WindowPluginError!monitor.Point {
    return (try monitorsOf(reg)).cursor();
}

// ---- P1 #7 / #8: native events and the remaining setters ----------------------------------

/// `plugin:window|emit_window_event` — pushes a native window event to JS listeners.
/// Only the allowlisted `tauri://…` names are accepted (see `isWindowEventName`), so a
/// webview cannot forge arbitrary application events.
pub fn emit_window_event(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { event: []const u8, label: ?[]const u8 = null, payload: rpc.RawJson = .{} },
) WindowPluginError!void {
    if (!isWindowEventName(args.event)) return error.IllegalWindowEvent;
    emitWindowEvent(ctx, reg, args.label, args.event, args.payload.raw);
}

/// `plugin:window|set_theme` — `system` / `dark` / `light`.
pub fn set_theme(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: []const u8 }) WindowPluginError!void {
    const parsed = std.meta.stringToEnum(Theme, args.value) orelse return error.InvalidValue;
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: Theme) void {
            e.theme = v;
        }
    }.f, parsed, "tauri://theme-changed");
}

/// `plugin:window|set_skip_taskbar`.
pub fn set_skip_taskbar(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.skip_taskbar = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|set_progress_bar` — `status` + optional 0..100 percentage.
pub fn set_progress_bar(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct {
    label: ?[]const u8 = null,
    status: []const u8,
    progress: ?u8 = null,
}) WindowPluginError!void {
    const parsed = std.meta.stringToEnum(ProgressStatus, args.status) orelse return error.InvalidValue;
    if (args.progress) |p| if (p > 100) return error.InvalidValue;
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: ProgressUpdate) void {
            e.progress_status = v.status;
            e.progress_value = v.progress;
        }
    }.f, ProgressUpdate{ .status = parsed, .progress = args.progress }, "tauri://window-flags-changed");
}

/// `plugin:window|set_badge_count` — `null` clears the badge.
pub fn set_badge_count(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: ?u32 = null }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: ?u32) void {
            e.badge_count = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|set_cursor_icon`.
pub fn set_cursor_icon(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: []const u8 }) WindowPluginError!void {
    const parsed = std.meta.stringToEnum(CursorIcon, args.value) orelse return error.InvalidValue;
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: CursorIcon) void {
            e.cursor_icon = v;
        }
    }.f, parsed, "tauri://window-flags-changed");
}

/// `plugin:window|set_cursor_position` — physical pixels.
pub fn set_cursor_position(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, x: i32, y: i32 }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: monitor.Point) void {
            e.cursor_x = v.x;
            e.cursor_y = v.y;
        }
    }.f, monitor.Point{ .x = args.x, .y = args.y }, "tauri://window-flags-changed");
}

/// `plugin:window|set_cursor_grab`.
pub fn set_cursor_grab(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.cursor_grab = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|set_cursor_visible`.
pub fn set_cursor_visible(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.cursor_visible = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|set_ignore_cursor_events`.
pub fn set_ignore_cursor_events(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.ignore_cursor_events = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|center` — records the request; the backend centres the window when it can.
pub fn center(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, _: void) void {
            e.centered = true;
        }
    }.f, {}, "tauri://move");
}

/// `plugin:window|request_user_attention` — `none` / `critical` / `informational`.
pub fn request_user_attention(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: []const u8 }) WindowPluginError!void {
    const parsed = std.meta.stringToEnum(AttentionType, args.value) orelse return error.InvalidValue;
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: AttentionType) void {
            e.user_attention = v;
        }
    }.f, parsed, "tauri://focus");
}

/// `plugin:window|set_content_protected`.
pub fn set_content_protected(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.content_protected = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|set_visible_on_all_workspaces`.
pub fn set_visible_on_all_workspaces(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.visible_on_all_workspaces = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|set_shadow`.
pub fn set_shadow(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.shadow = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// `plugin:window|set_effects` — one named effect; unknown names are refused.
pub fn set_effects(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: []const u8 }) WindowPluginError!void {
    const parsed = std.meta.stringToEnum(Effect, args.value) orelse return error.InvalidValue;
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: Effect) void {
            e.effect = v;
        }
    }.f, parsed, "tauri://window-flags-changed");
}

/// `plugin:window|set_background_color` — RGBA, all four channels 0..255.
pub fn set_background_color(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct {
    label: ?[]const u8 = null,
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
}) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: ColorValue) void {
            e.bg_set = true;
            e.bg_r = v.r;
            e.bg_g = v.g;
            e.bg_b = v.b;
            e.bg_a = v.a;
        }
    }.f, ColorValue{ .r = args.r, .g = args.g, .b = args.b, .a = args.a }, "tauri://window-flags-changed");
}

const IconView = struct { width: u32, height: u32, rgba: []const u8 };

/// `plugin:window|set_icon` — sends RGBA pixels, dimensions, and a deduplication hash to the host.
/// Accepts a resource ID, `{ rgba, width, height }`, PNG bytes, or `null` to restore the default.
/// Legacy square RGBA byte arrays are accepted; path strings only record the original intent.
pub fn set_icon(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: rpc.types.RawJson }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    const raw = std.mem.trim(u8, args.value.raw, " \t\r\n");
    if (raw.len == 0) return error.InvalidValue;
    const scratch = ctx.scratch;
    const icon: ?IconView = switch (raw[0]) {
        'n', '"' => null,
        '{' => blk: {
            const data = rpc.codec.decodeLeaky(struct { rgba: rpc.types.Bytes, width: u32, height: u32 }, scratch, raw) catch |err| return iconError(err);
            if (data.rgba.len() != (image.ImageRegistry.rgbaLength(data.width, data.height) catch return error.InvalidValue)) return error.InvalidValue;
            break :blk .{ .width = data.width, .height = data.height, .rgba = data.rgba.slice() };
        },
        '[' => blk: {
            const bytes = (rpc.codec.decodeLeaky(rpc.types.Bytes, scratch, raw) catch |err| return iconError(err)).slice();
            if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) {
                const decoded = image.ImageRegistry.decodePng(scratch, bytes) catch |err| return iconError(err);
                break :blk .{ .width = decoded.width, .height = decoded.height, .rgba = decoded.rgba };
            }
            const side = std.math.sqrt(bytes.len / 4);
            if (side == 0 or side > 4096 or side * side * 4 != bytes.len) return error.InvalidValue;
            break :blk .{ .width = @intCast(side), .height = @intCast(side), .rgba = bytes };
        },
        else => blk: {
            const rid = rpc.codec.decodeLeaky(u53, scratch, raw) catch |err| return iconError(err);
            const images = reg.images orelse return error.InvalidValue;
            const decoded = images.copyForRid(rid, scratch) catch |err| return iconError(err);
            break :blk .{ .width = decoded.width, .height = decoded.height, .rgba = decoded.rgba };
        },
    };
    var snapshot: core.WindowExtrasSnapshot = undefined;
    {
        reg.mu.lockUncancelable(reg.io);
        defer reg.mu.unlock(reg.io);
        const entry = reg.findLocked(args.label, t.win_id) orelse return error.UnknownWindowLabel;
        if (!entry.id.eql(t.win_id)) return error.UnknownWindowLabel;
        entry.extras.icon_hash = if (icon) |data|
            std.hash.Wyhash.hash((@as(u64, data.width) << 32) | data.height, data.rgba)
        else if (raw[0] == '"') std.hash.Wyhash.hash(0, raw) else 0;
        snapshot = extrasSnapshot(&entry.extras);
    }
    // Decode/scratch memory stays valid through the call, independently of the window registry
    // and JS image handle. Native backends copy it and never retain a Zig slice.
    snapshot.icon_update = raw[0] != '"';
    if (icon) |data| {
        snapshot.icon_rgba = data.rgba;
        snapshot.icon_width = data.width;
        snapshot.icon_height = data.height;
    }
    try t.host.applyWindowExtras(t.win_id, snapshot);
    emitWindowEvent(ctx, reg, args.label, "tauri://window-flags-changed", "null");
}

fn iconError(err: anyerror) WindowPluginError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
}

/// `plugin:window|set_always_on_bottom` / `set_enabled` — the last two scalar setters.
pub fn set_always_on_bottom(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.always_on_bottom = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}

/// Enables or disables window input and emits a flags-changed event.
pub fn set_enabled(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null, value: bool }) WindowPluginError!void {
    try applyExtras(ctx, reg, args.label, struct {
        fn f(e: *WindowExtras, v: bool) void {
            e.enabled = v;
        }
    }.f, args.value, "tauri://window-flags-changed");
}
