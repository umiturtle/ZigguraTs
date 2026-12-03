//! `WindowRegistry`: the label ⇄ `WindowId` book keeping behind `plugin:window`, plus `openWindow`.
//!
//! Re-exported unchanged through `window.zig`. The registry owns its labels and titles, guards them
//! with one mutex, and folds OS-originated state changes back in (`applyNativeState`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const core = @import("zts_core");
const monitor = @import("monitor.zig");
const event = @import("event.zig");
const image = @import("image.zig");
const window_types = @import("window_types.zig");

const WindowPluginError = window_types.WindowPluginError;
const NativeStateChange = window_types.NativeStateChange;
const WindowExtras = window_types.WindowExtras;

/// One live window in the registry, with its label and last known state.
///
/// The engine's mirror of one OS window. The WebView is the source of truth for pixels; this book
/// keeping exists because `@tauri-apps/api` can read back properties (`isMaximized()`,
/// `scaleFactor()`, …) that a WebView API cannot answer synchronously.
pub const TrackedWindow = struct {
    /// Live `WindowId`; `0` once the window is gone.
    id: core.WindowId,
    /// Stable JS-visible label (`"main"`, `"settings"`, …). Owned copy, never borrowed.
    label: []u8,
    /// Last title set through the API (the OS may have been changed externally).
    title: []u8,
    /// Client-area size in logical pixels, as last reported by the backend.
    size: core.LogicalSize = .wh(800, 600),
    /// Outer top-left corner in logical pixels.
    position: core.LogicalPoint = .xy(0, 0),
    /// Device pixel ratio last reported by the backend (1.0 = no HiDPI).
    scale_factor: f64 = 1.0,
    /// Whether the window is fullscreen.
    fullscreen: bool = false,
    /// Whether the window is minimised.
    minimized: bool = false,
    /// Whether the window is maximised.
    maximized: bool = false,
    /// Whether the window currently has keyboard focus.
    focused: bool = true,
    /// Whether the native title bar is drawn.
    decorated: bool = true,
    /// Whether the user may resize the window.
    resizable: bool = true,
    /// Whether the maximise button is enabled.
    maximizable: bool = true,
    /// Whether the minimise button is enabled.
    minimizable: bool = true,
    /// Whether the close button is enabled.
    closable: bool = true,
    /// Whether the window is mapped.
    visible: bool = true,
    /// Whether the window accepts input (`setEnabled`).
    enabled: bool = true,
    /// Whether the window stays above others.
    always_on_top: bool = false,
    /// How many `startDragging()` calls are outstanding; the OS drag ends when it returns to 0.
    drag_count: usize = 0,
    /// Title-bar theme requested for this window.
    theme: []const u8 = "dark",
    /// P1 #8 setters state.
    extras: WindowExtras = .{},

    fn deinit(self: *TrackedWindow, allocator: Allocator) void {
        allocator.free(self.label);
        allocator.free(self.title);
    }
};

/// Label ⇄ `WindowId` map for `plugin:window`. Guarded by a mutex because a command may be
/// dispatched from the event loop while a worker thread reads a label.
pub const WindowRegistry = struct {
    /// Allocator that owns the labels, titles and entry array.
    allocator: Allocator,
    /// IO reactor used for the mutex.
    io: Io,
    /// Guards `entries`: commands run on the event loop while worker threads may read.
    mu: Io.Mutex = .init,
    /// Every live window, in creation order.
    entries: std.ArrayList(TrackedWindow) = .empty,
    /// Optional runtime hook. `DesktopRuntime` installs `openWindow` so a window created from JS
    /// receives the *same* per-label bootstrap injection as one created at startup. Without it the
    /// command falls back to `ctx.host.createWindow()` (which is what unit-test hosts provide).
    window_factory_ctx: ?*anyopaque = null,
    /// Optional runtime hook that injects a per-label bootstrap into new windows.
    window_factory: ?*const fn (?*anyopaque, core.WindowSpec) core.HostError!core.WindowId = null,
    /// P1 #9 — monitor/DPI provider. `null` keeps the old behaviour (scale factor 1.0).
    monitors: ?*monitor.MonitorRegistry = null,
    /// Current runtime's image resource registry for `Window.setIcon(Image)`.
    images: ?*image.ImageRegistry = null,
    /// P1 #7 — event bus used to emit window lifecycle events to JS listeners.
    events: ?*event.EventBus = null,

    /// Installs a runtime window factory (see the field docs). Returns `self` for chaining.
    pub fn withWindowFactory(
        self: *WindowRegistry,
        ctx: ?*anyopaque,
        factory: *const fn (?*anyopaque, core.WindowSpec) core.HostError!core.WindowId,
    ) *WindowRegistry {
        self.window_factory_ctx = ctx;
        self.window_factory = factory;
        return self;
    }

    /// Creates an empty registry. One per engine; `withCorePlugins()` owns it.
    pub fn init(allocator: Allocator, io: Io) WindowRegistry {
        return .{ .allocator = allocator, .io = io };
    }

    /// Frees every tracked window's label and title.
    pub fn deinit(self: *WindowRegistry) void {
        for (self.entries.items) |*e| e.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    /// Records a window the host just created. Called by the plugin before the first command can see it.
    pub fn registerWindow(self: *WindowRegistry, id: core.WindowId, spec: core.WindowSpec) Allocator.Error!void {
        const lbl = try self.allocator.dupe(u8, spec.label);
        errdefer self.allocator.free(lbl);
        const ttl = try self.allocator.dupe(u8, spec.title);
        errdefer self.allocator.free(ttl);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        // Replace existing label if re-opened
        for (self.entries.items) |*existing| {
            if (std.mem.eql(u8, existing.label, spec.label)) {
                self.allocator.free(existing.label);
                self.allocator.free(existing.title);
                existing.* = .{
                    .id = id,
                    .label = lbl,
                    .title = ttl,
                    .size = spec.size,
                    .position = spec.position orelse .xy(0, 0),
                    .fullscreen = spec.fullscreen,
                    .decorated = spec.decorations,
                    .resizable = spec.resizable,
                    .visible = spec.visible,
                    .always_on_top = spec.always_on_top,
                    // Seed the extra snapshot with the creation intent. `applyExtras` re-sends
                    // the FULL snapshot after every setter; leaving these at their defaults
                    // would switch a dark window back to system on the next unrelated call.
                    .extras = .{
                        .theme = spec.theme,
                        .skip_taskbar = spec.skip_taskbar,
                        .content_protected = spec.content_protected,
                        .visible_on_all_workspaces = spec.visible_on_all_workspaces,
                        .always_on_bottom = spec.always_on_bottom,
                    },
                };
                return;
            }
        }

        try self.entries.append(self.allocator, .{
            .id = id,
            .label = lbl,
            .title = ttl,
            .size = spec.size,
            .position = spec.position orelse .xy(0, 0),
            .fullscreen = spec.fullscreen,
            .decorated = spec.decorations,
            .resizable = spec.resizable,
            .visible = spec.visible,
            .always_on_top = spec.always_on_top,
            .extras = .{
                .theme = spec.theme,
                .skip_taskbar = spec.skip_taskbar,
                .content_protected = spec.content_protected,
                .visible_on_all_workspaces = spec.visible_on_all_workspaces,
                .always_on_bottom = spec.always_on_bottom,
            },
        });
    }

    /// Forgets a closed window. Safe to call for an id that is already gone.
    /// fold an OS-originated state change into the registry so `is_*` commands stop
    /// answering with a stale flag. Emits the matching `tauri://…` event exactly once per real
    /// change (native window managers repeat the same notification), through the same EventBus
    /// the command setters use. `host` is used only for `EventBus.dispatchRaw` → `Host.evalJs`.
    pub fn applyNativeState(
        self: *WindowRegistry,
        host: core.Host,
        change: NativeStateChange,
    ) void {
        var event_name: ?[]const u8 = null;
        var label_copy: ?[]u8 = null;
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            const e = self.findLocked(null, change.window_id) orelse return;

            const changed: bool = switch (change.kind) {
                .minimized => blk: {
                    const c = e.minimized != change.value;
                    e.minimized = change.value;
                    break :blk c;
                },
                .maximized => blk: {
                    const c = e.maximized != change.value;
                    e.maximized = change.value;
                    break :blk c;
                },
                .fullscreen => blk: {
                    const c = e.fullscreen != change.value;
                    e.fullscreen = change.value;
                    break :blk c;
                },
                .focused => blk: {
                    const c = e.focused != change.value;
                    e.focused = change.value;
                    break :blk c;
                },
                .visible => blk: {
                    const c = e.visible != change.value;
                    e.visible = change.value;
                    break :blk c;
                },
                .decorated => blk: {
                    const c = e.decorated != change.value;
                    e.decorated = change.value;
                    break :blk c;
                },
                .resizable => blk: {
                    const c = e.resizable != change.value;
                    e.resizable = change.value;
                    break :blk c;
                },
                .always_on_top => blk: {
                    const c = e.always_on_top != change.value;
                    e.always_on_top = change.value;
                    break :blk c;
                },
                .moved => blk: {
                    const p = core.LogicalPoint.xy(change.x, change.y);
                    const c = e.position.x.v != p.x.v or e.position.y.v != p.y.v;
                    e.position = p;
                    break :blk c;
                },
                .resized => blk: {
                    const sz = core.LogicalSize.wh(change.width, change.height);
                    const c = e.size.width.v != sz.width.v or e.size.height.v != sz.height.v;
                    e.size = sz;
                    break :blk c;
                },
            };
            if (!changed) return;
            event_name = switch (change.kind) {
                .minimized, .maximized, .fullscreen, .resized => "tauri://resize",
                .moved => "tauri://move",
                .focused => if (change.value) "tauri://focus" else "tauri://blur",
                .visible, .decorated, .resizable, .always_on_top => "tauri://window-flags-changed",
            };
            label_copy = self.allocator.dupe(u8, e.label) catch null;
        }

        defer if (label_copy) |lbl| self.allocator.free(lbl);
        if (self.events) |bus| {
            const target: event.EventTarget = if (label_copy) |lbl|
                .{ .Window = .{ .label = lbl } }
            else
                .Any;
            bus.dispatchRaw(host, self.allocator, target, event_name.?, "null") catch {};
        }
    }

    /// Removes a window from the registry after the OS closed it; event listeners stop targeting it.
    pub fn unregisterWindow(self: *WindowRegistry, id: core.WindowId) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items, 0..) |*e, i| {
            if (e.id.eql(id)) {
                e.deinit(self.allocator);
                _ = self.entries.swapRemove(i);
                return;
            }
        }
    }

    /// How many `start_dragging()` calls are outstanding for `label` (0 = not being dragged).
    pub fn dragCount(self: *WindowRegistry, label: []const u8) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.label, label)) return e.drag_count;
        }
        return 0;
    }

    /// Maps a JS `label` (or `null` for the focused window) to a live `WindowId`, or `error.UnknownWindowLabel`.
    pub fn resolveId(self: *WindowRegistry, label: ?[]const u8, fallback_id: core.WindowId) ?core.WindowId {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        if (label) |lbl| {
            for (self.entries.items) |*e| {
                if (std.mem.eql(u8, e.label, lbl)) return e.id;
            }
            if (self.entries.items.len == 0 and fallback_id.isValid()) return fallback_id;
            return null;
        }
        if (fallback_id.isValid()) return fallback_id;
        return if (self.entries.items.len > 0) self.entries.items[0].id else null;
    }

    /// P1 #6 — devtools state for a window (upstream `isDevtoolsOpen`). The Host vtable has an
    /// `openDevtools` hook but no portable "close" hook, so the registry owns the boolean and all
    /// three OSes report the same value after `open_devtools` / `close_devtools`.
    pub fn setDevtoolsOpen(self: *WindowRegistry, label: ?[]const u8, fallback_id: core.WindowId, value: bool) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findLocked(label, fallback_id)) |e| {
            e.extras.devtools_open = value;
            return true;
        }
        return false;
    }

    /// Whether devtools are recorded as open for this window.
    pub fn devtoolsOpen(self: *WindowRegistry, label: ?[]const u8, fallback_id: core.WindowId) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return if (self.findLocked(label, fallback_id)) |e| e.extras.devtools_open else false;
    }

    /// Returns an owned copy of the label for `id`, or `null` when the window is gone.
    pub fn labelForIdAlloc(self: *WindowRegistry, allocator: Allocator, id: core.WindowId) Allocator.Error!?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |*e| {
            if (e.id.eql(id)) return try allocator.dupe(u8, e.label);
        }
        return null;
    }

    /// Finds the entry for `label`, else for `fallback_id`, else the first window. The caller must
    /// already hold `mu`; commands use it to read and update one entry under a single lock.
    pub fn findLocked(self: *WindowRegistry, label: ?[]const u8, fallback_id: core.WindowId) ?*TrackedWindow {
        if (label) |lbl| {
            for (self.entries.items) |*e| {
                if (std.mem.eql(u8, e.label, lbl)) return e;
            }
            return null;
        }
        for (self.entries.items) |*e| {
            if (e.id.eql(fallback_id)) return e;
        }
        return if (self.entries.items.len > 0) &self.entries.items[0] else null;
    }
};

/// Opens a window through the runtime factory (production) or through `ctx.host` (unit tests),
/// then records it in the registry so `label` based commands can find it immediately.
pub fn openWindow(
    reg: *WindowRegistry,
    host_opt: ?core.Host,
    spec: core.WindowSpec,
) WindowPluginError!core.WindowId {
    const id: core.WindowId = if (reg.window_factory) |factory|
        try factory(reg.window_factory_ctx, spec)
    else if (host_opt) |host|
        try host.createWindow(spec)
    else
        return error.MissingHostContext;
    try reg.registerWindow(id, spec);
    return id;
}
