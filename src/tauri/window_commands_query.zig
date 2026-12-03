//! `plugin:window|*` read-only queries: window list, scale factor, sizes and positions in device
//! pixels, title, theme and every `is_*` flag.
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

/// `plugin:window|get_all_windows` — labels of every open window.
pub fn get_all_windows(ctx: *rpc.Ctx, reg: *WindowRegistry) Allocator.Error![]const []const u8 {
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    // Zero open windows answer `[]`: fabricating a `"main"` label would point JS at a window
    // that does not exist.
    const out = try ctx.scratch.alloc([]const u8, reg.entries.items.len);
    for (reg.entries.items, 0..) |e, i| {
        out[i] = try ctx.scratch.dupe(u8, e.label);
    }
    return out;
}

/// `plugin:window|scale_factor` — device pixel ratio of the window (1.0 = no HiDPI).
pub fn scale_factor(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) f64 {
    const call_ctx = ctx.getEnv(core.CallContext);
    const fb = if (call_ctx) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.scale_factor else 1.0;
}

/// `plugin:window|inner_size` — client-area size in device pixels.
pub fn inner_size(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) PhysicalSizeDto {
    const call_ctx = ctx.getEnv(core.CallContext);
    const fb = if (call_ctx) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, fb)) |e| {
        return .{
            .width = @intFromFloat(@round(e.size.width.v * e.scale_factor)),
            .height = @intFromFloat(@round(e.size.height.v * e.scale_factor)),
        };
    }
    return .{ .width = 800, .height = 600 };
}

/// `plugin:window|outer_size` — size including the frame, in device pixels.
pub fn outer_size(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) PhysicalSizeDto {
    return inner_size(ctx, reg, .{ .label = args.label });
}

/// `plugin:window|inner_position` — client-area origin in device pixels.
pub fn inner_position(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) PhysicalPosDto {
    const call_ctx = ctx.getEnv(core.CallContext);
    const fb = if (call_ctx) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, fb)) |e| {
        return .{
            .x = @intFromFloat(@round(e.position.x.v * e.scale_factor)),
            .y = @intFromFloat(@round(e.position.y.v * e.scale_factor)),
        };
    }
    return .{ .x = 0, .y = 0 };
}

/// `plugin:window|outer_position` — window origin including the frame, in device pixels.
pub fn outer_position(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) PhysicalPosDto {
    return inner_position(ctx, reg, .{ .label = args.label });
}

/// `plugin:window|title` — current title.
pub fn title(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) Allocator.Error![]const u8 {
    const call_ctx = ctx.getEnv(core.CallContext);
    const fb = if (call_ctx) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    if (reg.findLocked(args.label, fb)) |e| {
        return ctx.scratch.dupe(u8, e.title);
    }
    return "Z-Ts Application";
}

/// `plugin:window|theme` — title-bar theme (`"system"` / `"dark"` / `"light"`).
pub fn theme(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) []const u8 {
    const call_ctx = ctx.getEnv(core.CallContext);
    const fb = if (call_ctx) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| @tagName(e.extras.theme) else "dark";
}

/// `plugin:window|is_fullscreen`.
pub fn is_fullscreen(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.fullscreen else false;
}

/// `plugin:window|is_minimized`.
pub fn is_minimized(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.minimized else false;
}

/// `plugin:window|is_maximized`.
pub fn is_maximized(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.maximized else false;
}

/// `plugin:window|is_focused`.
pub fn is_focused(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.focused else true;
}

/// `plugin:window|is_decorated`.
pub fn is_decorated(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.decorated else true;
}

/// `plugin:window|is_resizable`.
pub fn is_resizable(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.resizable else true;
}

/// `plugin:window|is_maximizable`.
pub fn is_maximizable(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.maximizable else true;
}

/// `plugin:window|is_minimizable`.
pub fn is_minimizable(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.minimizable else true;
}

/// `plugin:window|is_closable`.
pub fn is_closable(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.closable else true;
}

/// `plugin:window|is_visible`.
pub fn is_visible(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.visible else true;
}

/// `plugin:window|is_enabled`.
pub fn is_enabled(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.extras.enabled else true;
}

/// `plugin:window|is_always_on_top`.
pub fn is_always_on_top(ctx: *rpc.Ctx, reg: *WindowRegistry, args: struct { label: ?[]const u8 = null }) bool {
    const fb = if (ctx.getEnv(core.CallContext)) |c| c.window_id else core.WindowId.invalid;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);
    return if (reg.findLocked(args.label, fb)) |e| e.always_on_top else false;
}
