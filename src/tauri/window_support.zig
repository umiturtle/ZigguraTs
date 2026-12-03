//! Shared plumbing of the `plugin:window|*` command files: target resolution, native→JS event
//! emission and the full-snapshot extras setter.
//!
//! Internal to `zts_tauri`: applications reach these behaviours through `window.Commands`.

const std = @import("std");

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const event = @import("event.zig");
const window_types = @import("window_types.zig");
const window_registry = @import("window_registry.zig");

const WindowPluginError = window_types.WindowPluginError;
const WindowExtras = window_types.WindowExtras;
const WindowRegistry = window_registry.WindowRegistry;

/// Resolves `label` (or the calling window when `null`) to the host, `WindowId` and scale factor
/// a command acts on. `MissingHostContext` without a `core.CallContext`, `UnknownWindowLabel` for
/// a label the registry does not know.
pub fn resolveTarget(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    label: ?[]const u8,
) WindowPluginError!struct { host: core.Host, win_id: core.WindowId, scale: f64 } {
    const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;
    reg.mu.lockUncancelable(reg.io);
    defer reg.mu.unlock(reg.io);

    if (reg.findLocked(label, call_ctx.window_id)) |entry| {
        return .{ .host = call_ctx.host, .win_id = entry.id, .scale = entry.scale_factor };
    }
    if (label == null and call_ctx.window_id.isValid()) {
        return .{ .host = call_ctx.host, .win_id = call_ctx.window_id, .scale = 1.0 };
    }
    return error.UnknownWindowLabel;
}

/// P1 #7 — emits a native→JS window event to the target window's listeners. `dispatchRaw` uses
/// `Host.evalJs`, so the same path works for the real WebView and `RecordingHost` in tests. A
/// missing event bus (standalone `WindowRegistry` usage) is a no-op, never an error.
pub fn emitWindowEvent(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    label: ?[]const u8,
    event_name: []const u8,
    payload_json: []const u8,
) void {
    const bus = reg.events orelse return;
    const call = ctx.getEnv(core.CallContext) orelse return;
    const target: event.EventTarget = if (label) |lbl|
        .{ .Window = .{ .label = lbl } }
    else
        .Any;
    bus.dispatchRaw(call.host, ctx.scratch, target, event_name, payload_json) catch {};
}

/// Flattens `WindowExtras` into the ownership-free `core.Host` snapshot. Enum ordinals are the
/// ones declared in `window_types.zig`; `core` never imports `tauri` (rule 2 / standalone modules).
pub fn extrasSnapshot(e: *const WindowExtras) core.WindowExtrasSnapshot {
    return .{
        .theme = e.theme,
        .skip_taskbar = e.skip_taskbar,
        .progress_status = e.progress_status,
        .progress_value = e.progress_value,
        .badge_count = e.badge_count,
        .cursor_icon = e.cursor_icon,
        .cursor_x = e.cursor_x,
        .cursor_y = e.cursor_y,
        .cursor_grab = e.cursor_grab,
        .cursor_visible = e.cursor_visible,
        .ignore_cursor_events = e.ignore_cursor_events,
        .centered = e.centered,
        .user_attention = e.user_attention,
        .content_protected = e.content_protected,
        .visible_on_all_workspaces = e.visible_on_all_workspaces,
        .shadow = e.shadow,
        .always_on_bottom = e.always_on_bottom,
        .enabled = e.enabled,
        .effect = e.effect,
        .bg_set = e.bg_set,
        .bg_r = e.bg_r,
        .bg_g = e.bg_g,
        .bg_b = e.bg_b,
        .bg_a = e.bg_a,
        .icon_hash = e.icon_hash,
        .devtools_open = e.devtools_open,
    };
}

/// P1 #8 / shared body of the 17 scalar setters. Resolves the window, records the intent
/// under the registry mutex, pushes the COMPLETE snapshot to `core.Host` (so every OS backend sees
/// the same authoritative state), then emits the matching native→JS event. No app-level OS branch.
pub fn applyExtras(
    ctx: *rpc.Ctx,
    reg: *WindowRegistry,
    label: ?[]const u8,
    comptime apply: anytype,
    value: anytype,
    event_name: []const u8,
) WindowPluginError!void {
    const t = try resolveTarget(ctx, reg, label);
    var snapshot: ?core.WindowExtrasSnapshot = null;
    {
        reg.mu.lockUncancelable(reg.io);
        defer reg.mu.unlock(reg.io);
        if (reg.findLocked(label, t.win_id)) |entry| {
            apply(&entry.extras, value);
            snapshot = extrasSnapshot(&entry.extras);
        }
    }
    // Outside the mutex: a backend may call back into the event loop while applying a native flag.
    if (snapshot) |snap| try t.host.applyWindowExtras(t.win_id, snap);
    emitWindowEvent(ctx, reg, label, event_name, "null");
}
