//! High-Level Desktop & Headless Integration Runtime (`src/app_runtime.zig`).
//!
//! Wires together:
//! - `zts_webview.Engine` (`LinuxGtkBackend`, `MacOsBackend`, `WindowsWebView2Backend`, `HeadlessMock`)
//! - `WebviewHost` (`zts_core.Host` VTable implementation)
//! - `zts_tauri.ProtocolRouter` (`tauri://`, `ipc://`, `asset://`, and `postMessage` fallback)
//! - `zts_tauri.js_bootstrap` (`AT_DOCUMENT_START` injection of `window.__TAURI_INTERNALS__`)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const core = @import("zts_core");
const web = @import("zts_web");
const rpc = @import("zts_rpc");
const webview = @import("zts_webview");
const tauri = @import("zts_tauri");
const webview_host = @import("webview_host.zig");

/// Everything `DesktopRuntime.init()` needs: which backend to build, the app identity, the embedded
/// asset bundle, and the protocol knobs. `.{}` is runnable, with no assets or IPC grants.
pub const DesktopConfig = struct {
    /// Which WebView engine to create.
    backend: webview.BackendKind = .auto,
    /// Identity reported by `plugin:app`.
    app: tauri.AppConfig = .{},
    /// Base directories used by `plugin:path`.
    paths: tauri.PathState = .{},
    /// Frontend to serve over `asset://`.
    assets: ?*const web.Assets = null,
    /// CSP applied to served HTML.
    csp: ?[]const u8 = null,
    /// Extra globs the `asset://` route may serve.
    asset_allow_globs: []const []const u8 = &.{},
    /// Origins allowed to call IPC on top of the defaults.
    extra_allowed_origins: []const []const u8 = &.{},
    /// Fixed invoke key (tests / embedded hosts); random when `null`.
    invoke_key_override: ?[]const u8 = null,
    /// `app.security.pattern: "isolation"` key. `null` = brownfield (plaintext IPC bodies).
    /// Build it with `tauri.isolation.keyFor(io, pattern.isolation.key_hex)`.
    isolation_key: ?tauri.IsolationKey = null,
    /// Asset path prefix backing `isolation://localhost/`.
    isolation_asset_prefix: []const u8 = "/isolation/",
    /// Enables prototype freezing in every window's earliest initialization script.
    freeze_prototype: bool = false,
    /// Optional Tauri capability policy enforced on each incoming IPC command.
    acl_policy: ?*const tauri.acl.Policy = null,
    /// Access rule without a capability policy. Denial is the default.
    acl_fallback: tauri.AclFallback = .deny_all,
};

fn noopRpcDispatch(
    _: ?*anyopaque,
    _: Allocator,
    _: *rpc.Ctx,
    _: []const u8,
    _: []const u8,
) core.OutgoingResponse {
    return rpc.Responses.unknown_command;
}

/// Observes windows created/closed by `DesktopRuntime`.
///
/// This is the native-agnostic seam an optional package (for example
/// `zts_runtime_native`) uses to register a window with the OS menu backend and to unregister
/// it again. `z_ts` itself stays free of GTK / Cocoa / Win32 imports.
pub const WindowObserver = struct {
    /// Opaque pointer handed back to both callbacks.
    ctx: ?*anyopaque = null,
    /// Called after the window exists and is registered in `WindowRegistry`.
    onOpen: ?*const fn (ctx: ?*anyopaque, win_id: core.WindowId, spec: core.WindowSpec) void = null,
    /// Called before `WindowRegistry` forgets the window when a close reaches the runtime
    /// (the OS close handler). Wrappers that close programmatically must forget the window
    /// themselves; see `zts_runtime_native.NativeRuntime.closeWindow`.
    onClose: ?*const fn (ctx: ?*anyopaque, win_id: core.WindowId) void = null,
};

/// The whole desktop app in one struct: a WebView engine, the Tauri protocol router, the plugin
/// registry and the per-window state. `run()` is `init` → `step` loop → `deinit`; tests can drive
/// `step(.poll)` by hand against `HeadlessMock` and never touch a window.
pub const DesktopRuntime = struct {
    /// Allocator that owns the runtime and everything it creates.
    allocator: Allocator,
    /// IO reactor shared by the engine, the plugins and the router.
    io: Io,
    /// The WebView engine (native or headless).
    engine: webview.Engine,
    /// Bridges `zts_core.Host` onto the engine.
    host_adapter: webview_host.WebviewHost,
    /// State of every core plugin (`window`, `menu`, `fs`, …).
    plugins: *tauri.CorePluginStates,
    /// Backing buffer for `invoke_key`, so the key never moves.
    invoke_key_storage: [64]u8,
    /// Secret that every `ipc://` request must present.
    invoke_key: []const u8,
    /// Serves `tauri://` / `ipc://` / `asset://` and owns the RPC handler.
    router: tauri.ProtocolRouter,
    /// Whether each window's bootstrap freezes JavaScript prototypes.
    freeze_prototype: bool = false,
    /// Optional observer used by `zts_runtime_native` (and similar wrappers) to track windows.
    window_observer: WindowObserver = .{},
    /// Last recorded origin (`"scheme://host[:port]"`) per live `WindowId.toU53()`, freed on close/destroy.
    window_origins: std.AutoHashMapUnmanaged(u64, []u8) = .empty,

    /// Builds the engine, plugins and router, and wires the callbacks between them.
    pub fn create(allocator: Allocator, io: Io, cfg: DesktopConfig) !*DesktopRuntime {
        const self = try allocator.create(DesktopRuntime);
        errdefer allocator.destroy(self);

        var eng = try webview.Engine.init(allocator, io, cfg.backend);
        errdefer eng.deinit();

        const plugins = try tauri.CorePluginStates.create(allocator, io, cfg.app, cfg.paths);
        errdefer plugins.destroy();

        const key_buf = tauri.ProtocolRouter.generateInvokeKeyHex(io);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .engine = eng,
            .host_adapter = undefined,
            .plugins = plugins,
            .invoke_key_storage = key_buf,
            .invoke_key = &.{},
            .router = undefined,
            .freeze_prototype = cfg.freeze_prototype,
            .window_observer = .{},
            .window_origins = .empty,
        };
        self.host_adapter = webview_host.WebviewHost.init(&self.engine);
        self.invoke_key = cfg.invoke_key_override orelse self.invoke_key_storage[0..];
        // JS-created windows must receive the same per-label bootstrap as startup windows, so
        // commands go through `DesktopRuntime.openWindow` instead of the bare Host vtable.
        _ = self.plugins.windows.withWindowFactory(self, onOpenWindow);
        self.router = tauri.ProtocolRouter.init(allocator, io, .{
            .invoke_key = self.invoke_key,
            .assets = cfg.assets,
            .inject_bootstrap_into_html = false,
            .freeze_prototype = cfg.freeze_prototype,
            .csp = cfg.csp,
            .asset_root_dir = cfg.paths.resource_dir,
            .asset_allow_globs = cfg.asset_allow_globs,
            .extra_allowed_origins = cfg.extra_allowed_origins,
            .isolation_key = cfg.isolation_key,
            .isolation_asset_prefix = cfg.isolation_asset_prefix,
            .acl_policy = cfg.acl_policy,
            .acl_fallback = cfg.acl_fallback,
            .acl_window_label = resolveAclWindowLabel,
            .acl_window_label_ctx = self,
        }, .{ .userdata = null, .dispatchFn = noopRpcDispatch });

        const scheme_handler: webview.SchemeHandler = .{
            .userdata = self,
            .onRequest = onSchemeRequest,
        };
        try self.engine.registerScheme("tauri", scheme_handler);
        try self.engine.registerScheme("ipc", scheme_handler);
        try self.engine.registerScheme("asset", scheme_handler);
        try self.engine.registerScheme("isolation", scheme_handler);
        self.engine.setMessageHandler(.{ .userdata = self, .onMessage = onJsMessage });
        self.engine.setCloseHandler(.{ .userdata = self, .onClose = onWindowClosed });
        // M5-22 ① — OS-driven minimise / maximise / fullscreen / focus now reach the registry.
        self.engine.setWindowStateHandler(.{ .userdata = self, .onState = onWindowState });

        return self;
    }

    /// Detaches callbacks, then tears the engine and plugins down in order.
    pub fn destroy(self: *DesktopRuntime) void {
        const alloc = self.allocator;
        // Detach callbacks BEFORE destroying GTK/OS windows so synchronous GObject `"destroy"`
        // signals emitted inside `engine.deinit()` never touch torn-down plugin registries!
        self.window_observer = .{};
        self.engine.setCloseHandler(null);
        self.engine.setMessageHandler(null);
        self.engine.setWindowStateHandler(null);
        self.engine.deinit();
        self.plugins.destroy();
        var orig_it = self.window_origins.valueIterator();
        while (orig_it.next()) |val| alloc.free(val.*);
        self.window_origins.deinit(alloc);
        alloc.destroy(self);
    }

    /// Installs the RPC handler the router calls for `ipc://` requests.
    pub inline fn setRpcHandler(self: *DesktopRuntime, handler: rpc.Handler) void {
        self.router.rpc_handler = handler;
    }

    /// The `core.Host` plugins use to reach the window backend.
    pub inline fn host(self: *DesktopRuntime) core.Host {
        return self.host_adapter.host();
    }

    /// Creates a window, injects `window.__TAURI_INTERNALS__` at `AT_DOCUMENT_START` with the
    /// window's exact `label` and `invoke_key`, registers it in `WindowRegistry`, and navigates to `initial_url`.
    pub fn openWindow(self: *DesktopRuntime, spec: core.WindowSpec) !core.WindowId {
        var iso_hex_buf: [64]u8 = undefined;
        const iso_hex: []const u8 = if (self.router.config.isolation_key) |key| blk: {
            iso_hex_buf = tauri.isolation.keyHex(key);
            break :blk &iso_hex_buf;
        } else "";
        const boot_js = try tauri.js_bootstrap.renderScriptAlloc(self.allocator, .{
            .label = spec.label,
            .invoke_key = self.invoke_key,
            .isolation_key_hex = iso_hex,
            .freeze_prototype = self.freeze_prototype,
        });
        defer self.allocator.free(boot_js);

        const scripts = [_][]const u8{boot_js};
        const win_id = try self.engine.createWindow(.{
            .title = spec.title,
            .size = spec.size,
            .min_size = spec.min_size,
            .max_size = spec.max_size,
            .position = spec.position,
            .resizable = spec.resizable,
            .decorations = spec.decorations,
            .transparent = spec.transparent,
            .always_on_top = spec.always_on_top,
            .visible = spec.visible,
            .fullscreen = spec.fullscreen,
            .devtools = spec.devtools,
            .background_color = spec.background_color,
            .theme = spec.theme,
            // An empty spec URL means "create the window but do not navigate". This is how a
            // host opens a blank window (and how the OS-boundary integration test exercises
            // menu registration without starting WebKit's network process).
            .initial_url = if (spec.initial_url.len == 0) null else spec.initial_url,
            .center = spec.center,
            .maximized = spec.maximized,
            .skip_taskbar = spec.skip_taskbar,
            .always_on_bottom = spec.always_on_bottom,
            .focus = spec.focus,
            .content_protected = spec.content_protected,
            .drag_drop_enabled = spec.drag_drop_enabled,
            .zoom_hotkeys_enabled = spec.zoom_hotkeys_enabled,
            .hidden_title = spec.hidden_title,
            .title_bar_style = spec.title_bar_style,
            .user_agent = spec.user_agent,
            .tabbing_identifier = spec.tabbing_identifier,
            .visible_on_all_workspaces = spec.visible_on_all_workspaces,
            .window_effects_json = spec.window_effects_json,
            .init_scripts = &scripts,
        });
        try self.plugins.windows.registerWindow(win_id, spec);
        errdefer self.plugins.windows.unregisterWindow(win_id);

        var orig_buf: [512]u8 = undefined;
        const origin_slice = formatOrigin(&orig_buf, spec.initial_url);
        const owned_origin = try self.allocator.dupe(u8, origin_slice);
        errdefer self.allocator.free(owned_origin);
        const gop = try self.window_origins.getOrPut(self.allocator, win_id.toU53());
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = owned_origin;

        if (self.window_observer.onOpen) |on_open| on_open(self.window_observer.ctx, win_id, spec);
        return win_id;
    }

    /// Installs (or clears) the window observer. The observer is not owned by the runtime; it
    /// must outlive the windows it tracks.
    pub fn setWindowObserver(self: *DesktopRuntime, observer: WindowObserver) void {
        self.window_observer = observer;
    }

    /// Pumps one turn of the event loop; `false` once the app asked to quit.
    pub inline fn step(self: *DesktopRuntime, mode: webview.StepMode) bool {
        return self.engine.step(mode);
    }

    /// Runs the loop until the app quits.
    pub fn run(self: *DesktopRuntime) void {
        while (self.engine.step(.blocking)) {}
    }

    fn resolveAclWindowLabel(ud: ?*anyopaque, allocator: Allocator, win_id: core.WindowId) Allocator.Error!?[]const u8 {
        const self: *DesktopRuntime = @ptrCast(@alignCast(ud orelse return null));
        return self.plugins.windows.labelForIdAlloc(allocator, win_id);
    }

    fn onWindowClosed(ud: ?*anyopaque, win_id: webview.WindowId) void {
        const self: *DesktopRuntime = @ptrCast(@alignCast(ud.?));
        if (self.window_observer.onClose) |on_close| on_close(self.window_observer.ctx, win_id);
        if (self.window_origins.fetchRemove(win_id.toU53())) |kv| {
            self.allocator.free(kv.value);
        }
        self.plugins.webviews.unregisterWindow(win_id);
        self.plugins.windows.unregisterWindow(win_id);
    }

    /// `WindowRegistry` factory used by `plugin:window|create` / `create_webview_window`.
    fn onOpenWindow(ud: ?*anyopaque, spec: core.WindowSpec) core.HostError!core.WindowId {
        const self: *DesktopRuntime = @ptrCast(@alignCast(ud.?));
        return self.openWindow(spec) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.PlatformFailure,
        };
    }

    fn onSchemeRequest(ud: ?*anyopaque, req: webview.SchemeRequest) void {
        const self: *DesktopRuntime = @ptrCast(@alignCast(ud.?));

        var sfb = webview.StackFallbackAllocator(2048).init(self.allocator);
        var scratch_arena = std.heap.ArenaAllocator.init(sfb.allocator());
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const hdrs = scratch.alloc(tauri.HeaderPair, req.headers.len) catch {
            self.engine.completeRequest(req.request_id, .{ .status_code = 500, .body = .empty }) catch {};
            return;
        };
        for (req.headers, 0..) |h, i| hdrs[i] = .{ .name = h.name, .value = h.value };

        var routed = self.router.handleRequest(self.host(), .{
            .window_id = req.window_id,
            .method = req.method,
            .uri = req.uri,
            .headers = hdrs,
            .body = req.body,
        });

        const out_pairs = routed.intoHeaderSlice(scratch) catch {
            routed.body.deinit();
            self.engine.completeRequest(req.request_id, .{ .status_code = 500, .body = .empty }) catch {};
            return;
        };
        const wv_hdrs = scratch.alloc(webview.HeaderPair, out_pairs.len) catch {
            routed.body.deinit();
            self.engine.completeRequest(req.request_id, .{ .status_code = 500, .body = .empty }) catch {};
            return;
        };
        for (out_pairs, 0..) |p, i| wv_hdrs[i] = .{ .name = p.name, .value = p.value };

        var moved_body = routed.body;
        routed.body = .empty;
        self.engine.completeRequest(req.request_id, .{
            .status_code = routed.status_code,
            .content_type = routed.content_type,
            .extra_headers = wv_hdrs,
            .body = moved_body,
        }) catch {
            moved_body.deinit();
        };
    }

    fn onJsMessage(ud: ?*anyopaque, win_id: webview.WindowId, message: []const u8) void {
        const self: *DesktopRuntime = @ptrCast(@alignCast(ud.?));
        var origin_buf: [512]u8 = undefined;
        const origin: []const u8 = switch (self.engine) {
            .headless_mock => |m| if (comptime webview.has_headless_mock) blk: {
                const win = m.windows.getPtr(win_id) orelse break :blk "";
                break :blk formatOrigin(&origin_buf, win.current_url);
            } else "",
            else => self.window_origins.get(win_id.toU53()) orelse "",
        };
        self.router.handlePostMessage(self.host(), win_id, origin, message);
    }

    /// bridge `zts_webview`'s OS event into `WindowRegistry` without making
    /// `zts_tauri` depend on `zts_webview`. The two enums share an ordinal (rule 17 checks it),
    /// so this is a plain `@enumFromInt` and contains no per-target branch.
    fn onWindowState(ud: ?*anyopaque, ev: webview.WindowStateEvent) void {
        const self: *DesktopRuntime = @ptrCast(@alignCast(ud.?));
        self.plugins.windows.applyNativeState(self.host(), .{
            .window_id = ev.window_id,
            .kind = @fromBackingInt(@intCast(@backingInt(ev.kind))),
            .value = ev.value,
            .x = ev.x,
            .y = ev.y,
            .width = ev.width,
            .height = ev.height,
        });
    }
};

test "DesktopRuntime + HeadlessMock runs end-to-end Tauri v2 custom commands, Channel<T>, and core plugins" {
    const FrameTick = struct {
        frame: u32,
        fps: f64,
    };

    const UserCmds = struct {
        /// Emits the requested series of test frames and closes the stream.
        pub fn stream_frames(ctx: *rpc.Ctx, args: struct { count: u32, on_tick: tauri.Channel(FrameTick) }) !u32 {
            var ch = args.on_tick;
            var i: u32 = 0;
            while (i < args.count) : (i += 1) {
                try ch.sendCtx(ctx, .{ .frame = i, .fps = 60.0 });
            }
            try ch.closeCtx(ctx);
            return args.count;
        }
    };

    const FullSchema = tauri.withCorePlugins(rpc.Schema(.{ .main_app = UserCmds }));
    const assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/index.html", .bytes = "<!doctype html><h1>Z-Ts</h1>" },
        },
    };

    const rt = try DesktopRuntime.create(testing.allocator, testing.io, .{
        .backend = .headless_mock,
        .acl_fallback = .allow_all_insecure,
        .app = .{ .name = "VN Engine", .version = "1.2.3", .identifier = "jp.zts.vn" },
        .assets = &assets,
    });
    defer rt.destroy();

    var bound = FullSchema.bind(.{
        .tauri_window = &rt.plugins.windows,
        .tauri_webview = &rt.plugins.webviews,
        .tauri_event = &rt.plugins.events,
        .tauri_path = &rt.plugins.paths,
        .tauri_app = &rt.plugins.app_state,
        .tauri_resources = &rt.plugins.resources,
        .tauri_menu = &rt.plugins.menu_state,
        .tauri_tray = &rt.plugins.tray_state,
        .tauri_image = &rt.plugins.image,
        .tauri_channel = &rt.plugins.channel_queue,
    });
    rt.setRpcHandler(bound.handler());

    const win_id = try rt.openWindow(.{
        .label = "main",
        .title = "Initial Title",
        .size = .wh(1280, 720),
    });

    const mock = rt.engine.headless_mock;
    const auth_hdrs = [_]webview.HeaderPair{
        .{ .name = "Tauri-Invoke-Key", .value = rt.invoke_key },
        .{ .name = "Origin", .value = "tauri://localhost" },
    };

    // 1. Update window title via percent-encoded `ipc://localhost/plugin%3Awindow%7Cset_title`
    _ = try mock.simulateSchemeRequest(
        win_id,
        "POST",
        "ipc://localhost/plugin%3Awindow%7Cset_title",
        &auth_hdrs,
        "{\"label\":\"main\",\"value\":\"Chapter 1: Dawn\"}",
    );
    _ = rt.step(.poll);
    try testing.expectEqual(@as(u16, 200), mock.completed_records.items[0].status_code);
    try testing.expectEqualStrings("Chapter 1: Dawn", mock.windows.getPtr(win_id).?.title);

    // 2. Stream 3 frames over `Channel<FrameTick>` (`"__CHANNEL__:777"`)
    const evals_before = mock.windows.getPtr(win_id).?.evaluated_scripts.items.len;
    _ = try mock.simulateSchemeRequest(
        win_id,
        "POST",
        "ipc://localhost/streamFrames",
        &auth_hdrs,
        "{\"count\":3,\"onTick\":\"__CHANNEL__:777\"}",
    );
    _ = rt.step(.poll);
    try testing.expectEqual(@as(u16, 200), mock.completed_records.items[1].status_code);
    try testing.expectEqualStrings("3", mock.completed_records.items[1].body);
    // 3 indexed message frames + 1 end marker = 4 `evalJs` dispatches!
    try testing.expectEqual(evals_before + 4, mock.windows.getPtr(win_id).?.evaluated_scripts.items.len);

    // 3. Exercise the upstream image resource wire contract through the same IPC route.
    const pixels = [_]u8{ 255, 1, 2, 128, 3, 4, 5, 0 };
    _ = try mock.simulateSchemeRequest(win_id, "POST", "ipc://localhost/plugin%3Aimage%7Cfrom_bytes", &auth_hdrs, "{\"bytes\":[255,1,2,128,3,4,5,0],\"width\":2,\"height\":1}");
    _ = rt.step(.poll);
    const created = mock.completed_records.items[2];
    try testing.expectEqual(@as(u16, 200), created.status_code);
    const rid = try std.fmt.parseInt(u53, created.body, 10);
    var rid_buf: [64]u8 = undefined;
    const rid_payload = try std.fmt.bufPrint(&rid_buf, "{{\"rid\":{d}}}", .{rid});
    var icon_buf: [80]u8 = undefined;
    const icon_payload = try std.fmt.bufPrint(&icon_buf, "{{\"label\":\"main\",\"value\":{d}}}", .{rid});
    const calls = [_]struct { command: []const u8, payload: []const u8, expected: ?[]const u8 = null }{
        .{ .command = "plugin%3Aimage%7Crgba", .payload = rid_payload, .expected = "[255,1,2,128,3,4,5,0]" },
        .{ .command = "plugin%3Aimage%7Csize", .payload = rid_payload, .expected = "{\"width\":2,\"height\":1}" },
        .{ .command = "plugin%3Awindow%7Cset_icon", .payload = icon_payload },
        .{ .command = "plugin%3Aresources%7Cclose", .payload = rid_payload },
        .{ .command = "plugin%3Awindow%7Cset_shadow", .payload = "{\"value\":false}" },
    };
    for (calls, 3..) |call, index| {
        var path_buf: [120]u8 = undefined;
        const uri = try std.fmt.bufPrint(&path_buf, "ipc://localhost/{s}", .{call.command});
        _ = try mock.simulateSchemeRequest(win_id, "POST", uri, &auth_hdrs, call.payload);
        _ = rt.step(.poll);
        const response = mock.completed_records.items[index];
        try testing.expectEqual(@as(u16, 200), response.status_code);
        if (call.expected) |expected| try testing.expectEqualStrings(expected, response.body);
    }
    const state = mock.windows.getPtr(win_id).?;
    try testing.expectEqualSlices(u8, &pixels, state.extras.icon_rgba.?);
    try testing.expectEqual(@as(u32, 2), state.extras.icon_width);
    try testing.expectEqual(@as(u32, 1), state.extras.icon_height);
    try testing.expectError(error.BadImageId, rt.plugins.image.copyForRid(rid, testing.allocator));
    _ = try mock.simulateSchemeRequest(win_id, "POST", "ipc://localhost/plugin%3Awindow%7Cset_icon", &auth_hdrs, "{\"value\":null}");
    _ = rt.step(.poll);
    try testing.expectEqual(@as(u16, 200), mock.completed_records.items[8].status_code);
    try testing.expectEqual(@as(?[]const u8, null), state.extras.icon_rgba);
}

test "P0-1: JS WebviewWindow creation goes through the runtime factory and injects its own bootstrap" {
    const rt = try DesktopRuntime.create(testing.allocator, testing.io, .{ .backend = .headless_mock, .acl_fallback = .allow_all_insecure });
    defer rt.destroy();

    var bound = tauri.CorePluginsSchema.bind(.{
        .tauri_window = &rt.plugins.windows,
        .tauri_webview = &rt.plugins.webviews,
        .tauri_event = &rt.plugins.events,
        .tauri_path = &rt.plugins.paths,
        .tauri_app = &rt.plugins.app_state,
        .tauri_resources = &rt.plugins.resources,
        .tauri_menu = &rt.plugins.menu_state,
        .tauri_tray = &rt.plugins.tray_state,
        .tauri_image = &rt.plugins.image,
        .tauri_channel = &rt.plugins.channel_queue,
    });
    rt.setRpcHandler(bound.handler());
    const main = try rt.openWindow(.{ .label = "main" });
    const mock = rt.engine.headless_mock;
    const auth_hdrs = [_]webview.HeaderPair{
        .{ .name = "Tauri-Invoke-Key", .value = rt.invoke_key },
        .{ .name = "Origin", .value = "tauri://localhost" },
    };

    // `new WebviewWindow('settings', { width: 640, height: 480, url: 'settings.html' })`
    _ = try mock.simulateSchemeRequest(main, "POST", "ipc://localhost/plugin%3Awebview%7Ccreate_webview_window", &auth_hdrs,
        \\{"options":{"label":"settings","width":640,"height":480,"url":"settings.html"}}
    );
    _ = rt.step(.poll);
    try testing.expectEqual(@as(u16, 200), mock.completed_records.items[0].status_code);
    try testing.expectEqual(@as(usize, 2), rt.plugins.windows.entries.items.len);

    // The second window really exists in the engine and got a bootstrap with ITS OWN label.
    const second = rt.plugins.windows.resolveId("settings", core.WindowId.invalid).?;
    const mock_window = mock.windows.getPtr(second).?;
    try testing.expect(mock_window.init_scripts.items.len > 0);
    const boot = mock_window.init_scripts.items[0];
    try testing.expect(std.mem.indexOf(u8, boot, "LABEL=\"settings\"") != null);
    try testing.expect(std.mem.indexOf(u8, boot, "LABEL=\"main\"") == null);
    try testing.expectEqualStrings("tauri://localhost/settings.html", mock_window.current_url);

    // getAllWebviews() reports both the startup window and the JS-created one.
    _ = try mock.simulateSchemeRequest(main, "POST", "ipc://localhost/plugin%3Awebview%7Cget_all_webviews", &auth_hdrs, "{}");
    _ = rt.step(.poll);
    const list = mock.completed_records.items[1].body;
    try testing.expect(std.mem.indexOf(u8, list, "{\"label\":\"main\",\"windowLabel\":\"main\"}") != null);
    try testing.expect(std.mem.indexOf(u8, list, "{\"label\":\"settings\",\"windowLabel\":\"settings\"}") != null);
}

test "default DesktopConfig denies IPC and mirrors all OS window state events" {
    var cfg: DesktopConfig = .{};
    cfg.backend = .headless_mock;
    const rt = try DesktopRuntime.create(testing.allocator, testing.io, cfg);
    defer rt.destroy();

    const win_id = try rt.openWindow(.{ .label = "main" });
    const mock = rt.engine.headless_mock;
    const e = &rt.plugins.windows.entries.items[0];

    _ = try mock.simulateSchemeRequest(win_id, "POST", "ipc://localhost/ping", &.{ .{ .name = "Origin", .value = "tauri://localhost" }, .{ .name = "Tauri-Invoke-Key", .value = rt.invoke_key } }, "{}");
    _ = rt.step(.poll);
    try testing.expectEqual(@as(u16, 403), mock.completed_records.items[0].status_code);
    try testing.expectEqualStrings("{\"code\":\"Forbidden\"}", mock.completed_records.items[0].body);

    // Boolean flags: all eight native kinds are mirrored into the registry.
    try testing.expectEqual(false, e.minimized);
    try testing.expectEqual(false, e.maximized);
    try testing.expectEqual(false, e.fullscreen);
    try testing.expectEqual(true, e.focused);
    try testing.expectEqual(true, e.visible);
    try testing.expectEqual(true, e.decorated);
    try testing.expectEqual(true, e.resizable);
    try testing.expectEqual(false, e.always_on_top);

    inline for (.{
        .{ webview.WindowStateKind.minimized, true },
        .{ webview.WindowStateKind.maximized, true },
        .{ webview.WindowStateKind.fullscreen, true },
        .{ webview.WindowStateKind.focused, false },
        .{ webview.WindowStateKind.visible, false },
        .{ webview.WindowStateKind.decorated, false },
        .{ webview.WindowStateKind.resizable, false },
        .{ webview.WindowStateKind.always_on_top, true },
    }) |pair| {
        try mock.simulateWindowStateEvent(.boolean(win_id, pair[0], pair[1]));
    }
    try testing.expectEqual(true, e.minimized);
    try testing.expectEqual(true, e.maximized);
    try testing.expectEqual(true, e.fullscreen);
    try testing.expectEqual(false, e.focused);
    try testing.expectEqual(false, e.visible);
    try testing.expectEqual(false, e.decorated);
    try testing.expectEqual(false, e.resizable);
    try testing.expectEqual(true, e.always_on_top);

    // Replaying an identical value is a no-op (OSes send duplicate notifications).
    try mock.simulateWindowStateEvent(.boolean(win_id, .minimized, true));
    try testing.expectEqual(true, e.minimized);

    // Geometry kinds feed the same logical-pixel units as the command API.
    try mock.simulateWindowStateEvent(.geometry(win_id, .moved, 96.5, 42.25, 0, 0));
    try testing.expectEqual(@as(f64, 96.5), e.position.x.v);
    try testing.expectEqual(@as(f64, 42.25), e.position.y.v);
    try mock.simulateWindowStateEvent(.geometry(win_id, .resized, 0, 0, 1024, 768));
    try testing.expectEqual(@as(f64, 1024), e.size.width.v);
    try testing.expectEqual(@as(f64, 768), e.size.height.v);

    // An unknown window id is ignored (fail-closed, never a crash).
    try testing.expectError(error.WindowNotFound, mock.simulateWindowStateEvent(
        .boolean(core.WindowId.invalid, .focused, true),
    ));
}

test "M5-22 ③: tauri.conf.json creation options reach the backend instead of being dropped" {
    const assets: web.Assets = .{
        .entries = &.{.{ .path = "/index.html", .bytes = "<h1>config</h1>" }},
    };
    const rt = try DesktopRuntime.create(testing.allocator, testing.io, .{
        .backend = .headless_mock,
        .app = .{ .name = "Config", .version = "1.0.0", .identifier = "jp.zts.config" },
        .assets = &assets,
    });
    defer rt.destroy();

    const win_id = try rt.openWindow(.{
        .label = "main",
        .size = .wh(800, 600),
        .center = true,
        .maximized = true,
        .skip_taskbar = true,
        .always_on_bottom = true,
        .focus = false,
        .content_protected = true,
        .drag_drop_enabled = false,
        .zoom_hotkeys_enabled = true,
        .hidden_title = true,
        .title_bar_style = "Transparent",
        .user_agent = "zts-test/1.0",
        .tabbing_identifier = "docs",
        .visible_on_all_workspaces = true,
        .window_effects_json = "{\"effects\":[\"mica\"]}",
    });

    const w = rt.engine.headless_mock.windows.getPtr(win_id).?;
    // The six 3-OS-common options are real operations, not just recorded fields.
    try testing.expectEqual(true, w.maximized);
    try testing.expectEqual(@as(f64, 240), w.position.x.v); // (1280 - 800) / 2
    try testing.expectEqual(@as(f64, 100), w.position.y.v); // (800 - 600) / 2
    try testing.expectEqual(false, w.focused); // focus: false
    try testing.expectEqual(true, w.extras.skip_taskbar);
    try testing.expectEqual(true, w.extras.always_on_bottom);
    try testing.expectEqual(true, w.extras.content_protected);
    try testing.expectEqual(true, w.extras.visible_on_all_workspaces);
    try testing.expectEqual(true, w.extras.centered);
    try testing.expectEqual(@as(usize, 1), w.extras_applied);

    // Target-specific options are still captured (deterministic hashes) on every backend.
    try testing.expectEqual(true, w.creation.center);
    try testing.expectEqual(true, w.creation.maximized);
    try testing.expectEqual(true, w.creation.hidden_title);
    try testing.expectEqual(false, w.creation.focus);
    try testing.expectEqual(false, w.creation.drag_drop_enabled);
    try testing.expectEqual(true, w.creation.zoom_hotkeys_enabled);
    try testing.expect(w.creation.title_bar_style_hash != 0);
    try testing.expect(w.creation.user_agent_hash != 0);
    try testing.expect(w.creation.tabbing_identifier_hash != 0);
    try testing.expect(w.creation.window_effects_hash != 0);
}

fn formatOrigin(buf: *[512]u8, raw_url: []const u8) []const u8 {
    if (raw_url.len == 0) return "";
    const parsed = foundation.url.ParsedUrl.parse(raw_url) catch return "";
    if (parsed.host.len == 0 or std.mem.indexOfScalar(u8, parsed.host, '@') != null) return "";
    if (parsed.port) |port| {
        return std.fmt.bufPrint(buf, "{s}://{s}:{d}", .{ parsed.scheme, parsed.host, port }) catch "";
    }
    return std.fmt.bufPrint(buf, "{s}://{s}", .{ parsed.scheme, parsed.host }) catch "";
}

test "DesktopRuntime postMessage tracks live window origin and fails closed for blank or hostile pages" {
    const Cmds = struct {
        /// Returns a sentinel for successful IPC from allowed local or remote origins.
        pub fn ping() []const u8 {
            return "pong";
        }
        /// Returns a sentinel for a command restricted to the local origin.
        pub fn local_only() []const u8 {
            return "secret";
        }
    };
    const Schema = tauri.withCorePlugins(rpc.Schema(.{ .root = Cmds }));

    var policy = try tauri.acl.Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "acl.json",
            .json =
            \\[
            \\  {"identifier":"local-cap","windows":["*"],"local":true,"permissions":["allow-ping","allow-local_only"]},
            \\  {"identifier":"remote-cap","windows":["*"],"local":false,"remote":{"urls":["https://remote.example:8443"]},"permissions":["allow-ping"]}
            \\]
            ,
        }},
    });
    defer policy.deinit();

    const rt = try DesktopRuntime.create(testing.allocator, testing.io, .{
        .backend = .headless_mock,
        .invoke_key_override = "runtime-pm-key",
        .extra_allowed_origins = &.{"https://remote.example:8443"},
        .acl_policy = &policy,
    });
    defer rt.destroy();

    var bound = Schema.bind(.{
        .tauri_window = &rt.plugins.windows,
        .tauri_webview = &rt.plugins.webviews,
        .tauri_event = &rt.plugins.events,
        .tauri_path = &rt.plugins.paths,
        .tauri_app = &rt.plugins.app_state,
        .tauri_resources = &rt.plugins.resources,
        .tauri_menu = &rt.plugins.menu_state,
        .tauri_tray = &rt.plugins.tray_state,
        .tauri_image = &rt.plugins.image,
        .tauri_channel = &rt.plugins.channel_queue,
    });
    rt.setRpcHandler(bound.handler());

    const mock = rt.engine.headless_mock;
    const ping_msg =
        \\{"cmd":"ping","callback":1,"error":2,"__TAURI_INVOKE_KEY__":"runtime-pm-key","origin":"tauri://localhost","payload":{}}
    ;
    const local_msg =
        \\{"cmd":"local_only","callback":1,"error":2,"__TAURI_INVOKE_KEY__":"runtime-pm-key","payload":{}}
    ;

    // 1. Local window (`tauri://localhost/index.html`) + valid invoke key -> `runCallback(1, ...)` succeeds.
    const local_win = try rt.openWindow(.{ .label = "main", .initial_url = "tauri://localhost/index.html" });
    try mock.simulateScriptMessage(local_win, ping_msg);
    const local_evals = mock.windows.getPtr(local_win).?.evaluated_scripts.items;
    try testing.expectEqualStrings("window.__TAURI_INTERNALS__.runCallback(1,\"pong\");", local_evals[local_evals.len - 1]);

    // 2. Blank window (`initial_url = ""`) fails closed even with valid invoke key and spoofed JSON `"origin"`.
    const blank_win = try rt.openWindow(.{ .label = "blank", .initial_url = "" });
    try mock.simulateScriptMessage(blank_win, ping_msg);
    const blank_evals = mock.windows.getPtr(blank_win).?.evaluated_scripts.items;
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(2,{\"code\":\"ForbiddenOrigin\"});",
        blank_evals[blank_evals.len - 1],
    );

    // 3. Navigated remote window (`https://evil.example/`) fails closed despite valid invoke key and spoofed JSON.
    try rt.host().navigate(local_win, "https://evil.example/");
    try mock.simulateScriptMessage(local_win, ping_msg);
    const evil_evals = mock.windows.getPtr(local_win).?.evaluated_scripts.items;
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(2,{\"code\":\"ForbiddenOrigin\"});",
        evil_evals[evil_evals.len - 1],
    );

    // 4. Allowed remote origin (`extra_allowed_origins` + `remote.urls`) runs permitted commands, blocks local-only.
    const remote_win = try rt.openWindow(.{ .label = "remote", .initial_url = "https://remote.example:8443/app?v=1" });
    try mock.simulateScriptMessage(remote_win, ping_msg);
    {
        const evals = mock.windows.getPtr(remote_win).?.evaluated_scripts.items;
        try testing.expectEqualStrings("window.__TAURI_INTERNALS__.runCallback(1,\"pong\");", evals[evals.len - 1]);
    }

    try mock.simulateScriptMessage(remote_win, local_msg);
    {
        const evals = mock.windows.getPtr(remote_win).?.evaluated_scripts.items;
        try testing.expectEqualStrings(
            "window.__TAURI_INTERNALS__.runCallback(2,{\"code\":\"Forbidden\"});",
            evals[evals.len - 1],
        );
    }

    // 5. `loadHtml` with base URI updates HeadlessMock origin immediately; closing frees `window_origins`.
    try mock.loadHtml(remote_win, "<h1>evil</h1>", "https://evil.example/frame");
    try mock.simulateScriptMessage(remote_win, ping_msg);
    {
        const evals = mock.windows.getPtr(remote_win).?.evaluated_scripts.items;
        try testing.expectEqualStrings(
            "window.__TAURI_INTERNALS__.runCallback(2,{\"code\":\"ForbiddenOrigin\"});",
            evals[evals.len - 1],
        );
    }

    // Closing one window exercises `onWindowClosed` cleanup; `defer rt.destroy()` exercises teardown cleanup.
    try rt.host().closeWindow(remote_win);
}
