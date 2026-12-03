//! `plugin:window|*` lifecycle and geometry commands: `create`, title, size and position,
//! minimise / maximise / fullscreen, show / hide / close and dragging.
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
const window_commands_query = @import("window_commands_query.zig");
const is_maximized = window_commands_query.is_maximized;

/// `plugin:window|create` — `new Window(label, options)`.
///
/// The wire payload is `{ "options": { "label": "...", ...WindowOptions } }`. Keeping
/// `options` as `RawJson` means every upstream option we do not implement (`center`,
/// `skipTaskbar`, `titleBarStyle`, …) is ignored instead of failing the call.
pub fn create(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { options: rpc.RawJson },
) WindowPluginError!void {
    const spec = try specFromOptions(ctx.scratch, args.options.raw);
    if (reg.resolveId(spec.label, core.WindowId.invalid) != null) return error.DuplicateLabel;
    const call_ctx = ctx.getEnv(core.CallContext);
    const host: ?core.Host = if (call_ctx) |c| c.host else null;
    _ = try openWindow(reg, host, spec);
}

/// `plugin:window|set_title` — replaces the title bar text.
pub fn set_title(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: []const u8 },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowTitle(t.win_id, args.value);

    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| {
        const copy = try reg.allocator.dupe(u8, args.value);
        reg.allocator.free(e.title);
        e.title = copy;
    }
    emitWindowEvent(ctx, reg, args.label, "tauri://window-flags-changed", "null");
}

/// `plugin:window|set_size` — resizes to a `Logical` or `Physical` size.
pub fn set_size(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: WireSize },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    const logical = args.value.toLogical(t.scale);
    try t.host.setWindowSize(t.win_id, logical);

    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| {
        e.size = logical;
    }
    emitWindowEvent(ctx, reg, args.label, "tauri://resize", "null");
}

/// `plugin:window|set_min_size` — sets or clears (`null`) the lower resize bound.
pub fn set_min_size(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: ?WireSize = null },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    const logical = if (args.value) |v| v.toLogical(t.scale) else null;
    try t.host.setWindowMinSize(t.win_id, logical);
}

/// `plugin:window|set_max_size` — sets or clears (`null`) the upper resize bound.
pub fn set_max_size(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: ?WireSize = null },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    const logical = if (args.value) |v| v.toLogical(t.scale) else null;
    try t.host.setWindowMaxSize(t.win_id, logical);
}

/// `plugin:window|set_size_constraints` — sets both bounds at once; absent fields are cleared.
pub fn set_size_constraints(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: SizeConstraintsDto },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    const bounds = constraintBounds(args.value);
    // Both sides are always pushed: a side whose fields are all `null` clears that constraint
    // on the host instead of silently keeping the previous one.
    try t.host.setWindowMinSize(t.win_id, bounds.min);
    try t.host.setWindowMaxSize(t.win_id, bounds.max);
}

/// `plugin:window|set_position` — moves the window (logical or physical).
pub fn set_position(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: WirePosition },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    const logical = args.value.toLogical(t.scale);
    try t.host.setWindowPosition(t.win_id, logical);

    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| {
        e.position = logical;
    }
    emitWindowEvent(ctx, reg, args.label, "tauri://move", "null");
}

/// `plugin:window|set_fullscreen` — enters or leaves fullscreen.
pub fn set_fullscreen(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: bool },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowFullscreen(t.win_id, args.value);

    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.fullscreen = args.value;
    emitWindowEvent(ctx, reg, args.label, "tauri://resize", "null");
}

/// `plugin:window|minimize` — minimises (iconifies) the window.
pub fn minimize(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowMinimized(t.win_id, true);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.minimized = true;
    emitWindowEvent(ctx, reg, args.label, "tauri://resize", "null");
}

/// `plugin:window|unminimize` — restores a minimised window.
pub fn unminimize(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowMinimized(t.win_id, false);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.minimized = false;
    emitWindowEvent(ctx, reg, args.label, "tauri://resize", "null");
}

/// `plugin:window|maximize` — maximises / zooms the window.
pub fn maximize(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowMaximized(t.win_id, true);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.maximized = true;
    emitWindowEvent(ctx, reg, args.label, "tauri://resize", "null");
}

/// `plugin:window|unmaximize` — restores a maximised window.
pub fn unmaximize(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowMaximized(t.win_id, false);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.maximized = false;
    emitWindowEvent(ctx, reg, args.label, "tauri://resize", "null");
}

/// `plugin:window|toggle_maximize` — flips the maximised state.
pub fn toggle_maximize(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const is_max = is_maximized(ctx, reg, .{ .label = args.label });
    if (is_max) return unmaximize(ctx, reg, .{ .label = args.label }) else return maximize(ctx, reg, .{ .label = args.label });
}

/// `plugin:window|internal_toggle_maximize` — the double-click-on-titlebar path; same effect as `toggle_maximize`, kept separate so the JS shim can call it with a different argument shape.
pub fn internal_toggle_maximize(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    return toggle_maximize(ctx, reg, .{ .label = args.label });
}

/// `plugin:window|show` — maps the window (and focuses it if it was hidden).
pub fn show(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowVisible(t.win_id, true);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.visible = true;
    emitWindowEvent(ctx, reg, args.label, "tauri://window-flags-changed", "null");
}

/// `plugin:window|hide` — unmaps the window without destroying it.
pub fn hide(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowVisible(t.win_id, false);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.visible = false;
    emitWindowEvent(ctx, reg, args.label, "tauri://window-flags-changed", "null");
}

/// `plugin:window|close` — asks the window to close (close handlers still run).
pub fn close(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.closeWindow(t.win_id);
    emitWindowEvent(ctx, reg, args.label, "tauri://close-requested", "null");
}

/// `plugin:window|destroy` — closes the window unconditionally, skipping close handlers.
pub fn destroy(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    emitWindowEvent(ctx, reg, args.label, "tauri://window-destroyed", "null");
    return close(ctx, reg, .{ .label = args.label });
}

/// `plugin:window|set_decorations` — adds or removes the native frame and title bar.
pub fn set_decorations(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: bool },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowDecorations(t.win_id, args.value);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.decorated = args.value;
    emitWindowEvent(ctx, reg, args.label, "tauri://window-flags-changed", "null");
}

/// `plugin:window|set_always_on_top` — keeps the window above (or below) others.
pub fn set_always_on_top(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: bool },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowAlwaysOnTop(t.win_id, args.value);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.always_on_top = args.value;
    emitWindowEvent(ctx, reg, args.label, "tauri://window-flags-changed", "null");
}

/// `plugin:window|set_resizable` — toggles user resizing.
pub fn set_resizable(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    args: struct { label: ?[]const u8 = null, value: bool },
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowResizable(t.win_id, args.value);
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, t.win_id)) |e| e.resizable = args.value;
    emitWindowEvent(ctx, reg, args.label, "tauri://window-flags-changed", "null");
}

/// `plugin:window|set_focus` — raises and focuses the window.
pub fn set_focus(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    try t.host.setWindowFocus(t.win_id);
    emitWindowEvent(ctx, reg, args.label, "tauri://focus", "null");
}

/// `plugin:window|start_dragging` — begins an OS window move from the current cursor position.
pub fn start_dragging(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, args.label);
    {
        reg.mu.lockUncancelable(reg.io);
        defer reg.mu.unlock(reg.io);
        if (reg.findLocked(args.label, t.win_id)) |e| e.drag_count += 1;
    }
    try t.host.startWindowDrag(t.win_id);
    emitWindowEvent(ctx, reg, args.label, "tauri://move", "null");
}
