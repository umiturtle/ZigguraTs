//! `zts_tauri` — Standalone Tauri v2 Wire Protocol, Streaming `Channel(T)` & Core Plugins (`link_libc = false`).
//!
//! Designed around the multi-product reuse constraints:
//! - Depends ONLY on `zts_foundation`, `zts_web`, `zts_core`, and `zts_rpc` (`link_libc = false`).
//! - Zero compile-time or link-time dependency on GTK, Cocoa, Win32, or HTTP sockets.
//! - Runs identically atop `WebviewHost` (native desktop), `BridgeHost` (browser / Live Preview),
//!   or `RecordingHost` (0ms deterministic unit tests).
//! - Every plugin (`window`, `event`, `path`, `app`, `resources`) is an ordinary `zts_rpc` namespace
//!   so applications that only cherry-pick specific plugins pay **0 bytes** for the rest via DCE.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const core = @import("zts_core");
const rpc = @import("zts_rpc");

/// Capability policy and per-command scope checks.
pub const acl = @import("acl.zig");
/// Runtime grants for the asset protocol.
pub const asset_scope = @import("asset_scope.zig");
/// Application metadata and lifecycle commands.
pub const app = @import("app.zig");
/// Clipboard plugin and provider interface.
pub const clipboard = @import("clipboard/mod.zig");
/// Streaming IPC channels and payload fetch queue.
pub const channel = @import("channel.zig");
/// Import of upstream Tauri configuration files.
pub const config_import = @import("config_import.zig");
/// Deep-link commands and runtime state.
pub const deep_link = @import("deep_link.zig");
/// Desktop OS custom-scheme registration builders and writers.
pub const deep_link_os = deep_link.os;
/// Pure-Zig system URL and path opener.
pub const opener_os = @import("opener_os.zig");
/// Opt-in live host OS, locale, and process information helpers.
pub const os_info = @import("os_info.zig");
/// Real shell-handler opener type.
pub const OsOpener = opener_os.OsOpener;
/// File dialogs and their provider interface.
pub const dialog = @import("dialog/mod.zig");
/// Event delivery and listener registration.
pub const event = @import("event.zig");
/// Scoped filesystem plugin.
pub const fs = @import("fs/mod.zig");
/// Scoped HTTP client plugin.
pub const http = @import("http/mod.zig");
/// IPC origin validation and command authorization.
pub const ingress = @import("ingress.zig");
/// Isolation envelope processing and key configuration.
pub const isolation = @import("isolation.zig");
/// Image handles and decoding.
pub const image = @import("image.zig");
/// JavaScript bootstrap generation for the WebView.
pub const js_bootstrap = @import("js_bootstrap.zig");
/// Menu plugin and backend interface.
pub const menu = @import("menu/mod.zig");
/// Platform path operations and Tauri base directories.
pub const path = @import("path.zig");
/// Additional core plugin command namespaces.
pub const plugins = @import("plugins.zig");
/// WebView custom-protocol router and IPC wire types.
pub const protocol = @import("protocol.zig");
/// Resource handle table and commands.
pub const resources = @import("resources.zig");
/// Opt-in `plugin:sql` (not in `CorePluginsSchema`); merge `sql.Commands` explicitly.
pub const sql = @import("sql.zig");
/// Tray icon plugin and backend interface.
pub const tray = @import("tray/mod.zig");
/// App updater plugin and transport interface.
pub const updater = @import("updater/mod.zig");
/// Monitor enumeration and geometry.
pub const monitor = @import("monitor.zig");
/// Webview registry and commands.
pub const webview = @import("webview.zig");
/// Window registry and commands.
pub const window = @import("window.zig");

/// Authorization behavior when no capability policy is configured.
pub const AclFallback = ingress.AclFallback;
/// IPC invocation admitted by the complete ingress pipeline.
pub const AuthorizedCall = ingress.AuthorizedCall;
/// Origin checked by the IPC ingress allowlist.
pub const ValidatedOrigin = ingress.ValidatedOrigin;
/// Static app identity metadata.
pub const AppConfig = app.AppConfig;
/// Runtime state for app commands.
pub const AppState = app.AppState;
/// Tauri base directory discriminant.
pub const BaseDirectory = path.BaseDirectory;
/// Options for generating the WebView initialization script.
pub const BootstrapOptions = js_bootstrap.BootstrapOptions;
/// Typed stream of IPC values sent to a JavaScript client.
pub const Channel = channel.Channel;
/// Errors from channel operations.
pub const ChannelError = channel.ChannelError;
/// Pending channel payloads available to fetch.
pub const ChannelFetchQueue = channel.ChannelFetchQueue;
/// Registry and delivery mechanism for listeners.
pub const EventBus = event.EventBus;
/// Runtime state for filesystem commands.
pub const FsState = fs.FsState;
/// Runtime state for menu commands.
pub const MenuState = menu.MenuState;
/// Runtime state for tray commands.
pub const TrayState = tray.TrayState;
/// Filesystem path scope.
pub const FsScope = fs.Scope;
/// Destination selector for a Tauri event.
pub const EventTarget = event.EventTarget;
/// Borrowed IPC request or response header.
pub const HeaderPair = protocol.HeaderPair;
/// Incoming WebView custom-protocol request.
pub const IncomingSchemeRequest = protocol.IncomingSchemeRequest;
/// Key for isolation envelopes.
pub const IsolationKey = isolation.Key;
/// Runtime grants for asset protocol requests.
pub const AssetScope = asset_scope.AssetScope;
/// OS target for JavaScript bootstrap generation.
pub const OsTarget = js_bootstrap.OsTarget;
/// Base directory state for path commands.
pub const PathState = path.PathState;
/// Configuration for the custom-protocol router.
pub const ProtocolConfig = protocol.ProtocolConfig;
/// WebView custom-protocol and postMessage router.
pub const ProtocolRouter = protocol.ProtocolRouter;
/// Table of resource handles visible to JavaScript.
pub const ResourceTable = resources.ResourceTable;
/// Opt-in `plugin:sql` command namespace, for `rpc.merge` / `tauri.mergeSchema`.
pub const SqlCommands = sql.Commands;
/// Opt-in `plugin:sql` runtime state (bind it next to `CorePluginStates`).
pub const SqlState = sql.SqlState;
/// Pluggable SQL engine vtable behind `plugin:sql`.
pub const SqlDriver = sql.SqlDriver;
/// Persistent Pure Zig SQL engine for `plugin:sql` (`:memory:` or files under a base dir).
pub const FileSqlDriver = sql.FileSqlDriver;
/// Connection-URL allowlist for `plugin:sql`.
pub const SqlScope = sql.SqlScope;
/// Response to a WebView custom-protocol request.
pub const RoutedResponse = protocol.RoutedResponse;
/// Live windows and their labels.
pub const WindowRegistry = window.WindowRegistry;
/// Live webviews and their host windows.
pub const WebviewRegistry = webview.WebviewRegistry;
/// Lookup and enumeration of display monitors.
pub const MonitorRegistry = monitor.MonitorRegistry;
/// Wire representation of a window position.
pub const WirePosition = window.WirePosition;
/// Wire representation of a window size.
pub const WireSize = window.WireSize;

// Opt-in plugins: exported for `mergeSchema`, never part of `CorePluginsSchema` / `CorePluginStates`,
// so apps that do not merge them link 0 bytes of HTTP, updater or deep-link code.
/// `plugin:http|*` commands (opt-in).
pub const HttpCommands = http.HttpCommands;
/// Runtime state for `plugin:http` (transport, scope, pooled requests/bodies).
pub const HttpState = http.HttpState;
/// URL allow/deny rules and SSRF / redirect policy for `plugin:http`.
pub const HttpScope = http.HttpScope;
/// Live PureZig `std.http.Client` transport for `plugin:http` (never follows redirects itself).
pub const StdHttpTransport = http.StdHttpTransport;
/// `plugin:updater|*` commands (opt-in).
pub const UpdaterCommands = updater.UpdaterCommands;
/// Runtime state for `plugin:updater` (manifest endpoints, public key, transport).
pub const UpdaterState = updater.UpdaterState;
/// Live PureZig `std.http.Client` download transport for `plugin:updater`.
pub const StdUpdaterTransport = updater.StdUpdaterTransport;
/// Atomic temp-file-then-rename on-disk installer for `plugin:updater`.
pub const AtomicFileInstaller = updater.AtomicFileInstaller;
/// `plugin:deep-link|*` commands (opt-in).
pub const DeepLinkCommands = deep_link.DeepLinkCommands;
/// Runtime state for `plugin:deep-link` (scheme allowlist, pending URLs).
pub const DeepLinkState = deep_link.DeepLinkState;

/// Merges several `rpc.Schema` types (or namespace struct literals) into one, e.g.
/// `tauri.mergeSchema(.{ tauri.withCorePlugins(App), rpc.Schema(.{ .http = tauri.HttpCommands }) })`.
pub const mergeSchema = rpc.merge;

/// Pre-built schema combining all 8 official `@tauri-apps/api` v2 core plugin namespaces.
/// Prefixed with `tauri_*` so user schemas can freely declare `.app`, `.window`, `.event`, or `.path`!
pub const CorePluginsSchema = rpc.Schema(.{
    .tauri_window = window.Commands,
    .tauri_webview = webview.Commands,
    .tauri_event = event.Commands,
    .tauri_path = path.Commands,
    .tauri_app = app.Commands,
    .tauri_resources = resources.Commands,
    // `M4-03`: `plugin:menu|*` / `plugin:tray|*` live in the same `withCorePlugins` bundle, exactly
    // like upstream `tauri`, so `@tauri-apps/api/menu` & `/tray` work without extra wiring.
    .tauri_menu = menu.Commands,
    .tauri_tray = tray.Commands,
    .tauri_image = image.Commands,
    // `plugin:__TAURI_CHANNEL__|fetch` serves large / binary `Channel` payloads.
    .tauri_channel = channel.ChannelCommands,
});

/// Merges a user's application `rpc.Schema(...)` (or `.{ .ns = Cmds }` struct literal)
/// with all 8 Tauri v2 core plugins (`window`, `webview`, `event`, `path`, `app`, `resources`, `menu`, `tray`)
/// in one line.
pub fn withCorePlugins(comptime app_schema_or_specs: anytype) type {
    if (@TypeOf(app_schema_or_specs) == type) {
        return rpc.merge(.{ app_schema_or_specs, CorePluginsSchema });
    }
    return rpc.merge(.{ rpc.Schema(app_schema_or_specs), CorePluginsSchema });
}

/// Bundles runtime state for all 5 Tauri v2 core plugins and wires automatic window-label lookup.
pub const CorePluginStates = struct {
    /// `plugin:window` state: the live windows and their labels.
    windows: WindowRegistry,
    /// `plugin:webview` state: child webviews beyond the one each window owns.
    webviews: WebviewRegistry,
    /// `plugin:window` monitor / DPI provider (P1 #9).
    monitors: MonitorRegistry,
    /// `plugin:event` state: JS and native listeners.
    events: EventBus,
    /// `plugin:path` state: base directories.
    paths: PathState,
    /// `plugin:app` state: identity and theme.
    app_state: AppState,
    /// `plugin:resources` state: handles handed to JS.
    resources: ResourceTable,
    /// `plugin:menu`. Starts on the `Stub` backend; `withMenuBackend` swaps in a native
    /// one (`native.menuBackend()`) or a `Mock` for tests.
    menu_state: MenuState,
    /// `plugin:tray` (needs `menu_state` for the attached menus).
    tray_state: TrayState,
    /// `plugin:image` RGBA image handles.
    image: image.ImageRegistry,
    /// `plugin:__TAURI_CHANNEL__` state: large JSON / binary `Channel` payloads awaiting `fetch`.
    channel_queue: ChannelFetchQueue,

    /// Heap-allocated bundle because internal cross-references (`events.window_labels -> &self.windows`)
    /// require a stable memory address.
    pub fn create(
        allocator: Allocator,
        io: Io,
        app_cfg: AppConfig,
        path_cfg: PathState,
    ) Allocator.Error!*CorePluginStates {
        const self = try allocator.create(CorePluginStates);
        var effective_paths = path_cfg;
        if (std.mem.eql(u8, effective_paths.app_identifier, "com.zts.app")) {
            effective_paths.app_identifier = app_cfg.identifier;
        }
        self.* = .{
            .windows = WindowRegistry.init(allocator, io),
            .webviews = WebviewRegistry.init(allocator, io, &self.windows),
            .monitors = try MonitorRegistry.init(allocator, io),
            .events = EventBus.init(allocator, io),
            .paths = effective_paths,
            .app_state = AppState.init(io, app_cfg),
            .resources = ResourceTable.init(allocator, io),
            // `self` is heap-allocated, so `&self.resources` / `&self.menu_state` stay valid for
            // the whole lifetime of the bundle.
            .menu_state = MenuState.init(allocator, io, &self.resources),
            .channel_queue = ChannelFetchQueue.init(allocator, io),
            .tray_state = undefined, // patched right below: it needs `&self.menu_state`
            .image = image.ImageRegistry.init(allocator, io),
        };
        self.tray_state = TrayState.init(allocator, io, &self.resources, &self.menu_state);
        self.image.resource_table = &self.resources;
        self.windows.images = &self.image;
        self.windows.monitors = &self.monitors;
        self.windows.events = &self.events;
        self.events.window_labels = lookupWindowLabel;
        self.events.webview_parent = lookupWebviewParent;
        self.events.webview_parent_ctx = &self.webviews;
        self.events.window_labels_ctx = &self.windows;
        return self;
    }

    /// Swaps in a native `plugin:menu` backend (e.g. `native.menuBackend()`).
    pub fn withMenuBackend(self: *CorePluginStates, backend: menu.Backend) *CorePluginStates {
        self.menu_state = self.menu_state.withBackend(backend);
        return self;
    }

    /// Swaps in a native `plugin:tray` backend (e.g. `native.trayBackend()`).
    pub fn withTrayBackend(self: *CorePluginStates, backend: tray.Backend) *CorePluginStates {
        self.tray_state = self.tray_state.withBackend(backend);
        return self;
    }

    /// Frees the bundle after tearing every plugin down.
    pub fn destroy(self: *CorePluginStates) void {
        const alloc = self.windows.allocator;
        // Menu nodes are owned by `resources`; closing the table detaches them from `menu_state`
        // first, so the bookkeeping maps must be freed afterwards.
        self.resources.deinit();
        self.menu_state.deinit();
        self.tray_state.deinit();
        self.image.deinit();
        self.channel_queue.deinit();
        self.events.deinit();
        self.webviews.deinit();
        self.monitors.deinit();
        self.windows.deinit();
        alloc.destroy(self);
    }

    fn lookupWindowLabel(ud: ?*anyopaque, alloc: Allocator, wid: core.WindowId) Allocator.Error!?[]u8 {
        const reg: *WindowRegistry = @ptrCast(@alignCast(ud.?));
        return reg.labelForIdAlloc(alloc, wid);
    }

    /// P1 #11 — `emitTo({kind:"Webview",label})` resolves to the hosting window's label.
    fn lookupWebviewParent(ud: ?*anyopaque, label: []const u8) ?[]const u8 {
        const reg: *WebviewRegistry = @ptrCast(@alignCast(ud.?));
        return reg.parentWindowLabel(label);
    }
};

test {
    _ = os_info;
    _ = opener_os;
    _ = deep_link_os;
    _ = acl;
    _ = asset_scope;
    _ = isolation;
    _ = image;
    _ = app;
    _ = channel;
    _ = clipboard;
    _ = config_import;
    _ = deep_link;
    _ = http;
    _ = updater;
    _ = dialog;
    _ = event;
    _ = fs;
    _ = js_bootstrap;
    _ = menu;
    _ = path;
    _ = protocol;
    _ = plugins;
    _ = resources;
    _ = sql;
    _ = tray;
    _ = window;
    _ = webview;
    _ = monitor;
    _ = @import("acl_edge_test.zig");
    _ = @import("acl_test.zig");
}
