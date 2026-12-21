//! Tauri v2 **ACL** (`capabilities/*.json`) — capability parser and fail-closed authorizer.
//!
//! An existing Tauri app describes *what the frontend may call* in `capabilities/*.json`:
//!
//! ```json
//! {
//!   "identifier": "main-window",
//!   "windows": ["main"],
//!   "permissions": [
//!     "core:default",
//!     "fs:allow-read-text-file",
//!     { "identifier": "dialog:allow-open", "allow": [{ "path": "$HOME/**" }] }
//!   ],
//!   "platforms": ["linux", "macOS"]
//! }
//! ```
//!
//! This module parses those files and answers one question — *may `command` run in `window` from
//! `origin`?* — with **fail-closed** semantics: an unknown command, an unknown permission
//! identifier, an untrusted origin, or an unmatched window glob denies the call.
//!
//! Scopes are pre-parsed once during [`Policy.init`] into [`acl_scope.CompiledScope`] so
//! [`Policy.authorizeCall`] executes in a single pass over capabilities and [`scopeVerdict`] avoids
//! per-request JSON DOM re-parsing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const rpc = @import("zts_rpc");
const config_import = @import("config_import.zig");
const acl_scope = @import("acl_scope.zig");
const ingress = @import("ingress.zig");

/// Origin checked by the IPC ingress allowlist.
pub const ValidatedOrigin = ingress.ValidatedOrigin;
/// IPC invocation admitted by the complete ingress pipeline.
pub const AuthorizedCall = ingress.AuthorizedCall;
/// Pre-parsed allow/deny scope rules attached to a permission entry.
pub const CompiledScope = acl_scope.CompiledScope;
/// Target domain (`any`, `path`, `url`) for a compiled scope pattern.
pub const PatternKind = acl_scope.PatternKind;
/// Single pre-parsed scope glob pattern.
pub const ScopePattern = acl_scope.ScopePattern;

/// Errors returned while loading or validating capability definitions.
pub const Error = error{
    OutOfMemory,
    InvalidCapability,
    /// `settings.security.capabilities` referenced an identifier that no capability file defines.
    UnknownCapability,
};

// ============================================================================
// Capability model (upstream `tauri_utils::acl::capability`)
// ============================================================================

/// The three desktop platforms a `capabilities/*.json` file can restrict itself to. Parsing accepts
/// the upstream spellings (`Linux`, `macOS`, `Windows`) case-insensitively.
pub const Platform = enum(u8) {
    /// Linux (GTK, case-sensitive paths).
    linux = 0,
    /// macOS (AppKit, ASCII case-folded path scope matching).
    macos = 1,
    /// Windows (Win32 + WebView2, ASCII case-folded path scope matching).
    windows = 2,

    /// The platform this binary was built for.
    pub fn current() Platform {
        return switch (builtin.os.tag) {
            .macos => .macos,
            .windows => .windows,
            else => .linux,
        };
    }

    /// Upstream spells them `Linux` / `macOS` / `Windows`.
    pub fn parse(raw: []const u8) ?Platform {
        if (std.ascii.eqlIgnoreCase(raw, "linux")) return .linux;
        if (std.ascii.eqlIgnoreCase(raw, "macos")) return .macos;
        if (std.ascii.eqlIgnoreCase(raw, "windows")) return .windows;
        return null;
    }

    /// Upstream spelling (`Linux` / `macOS` / `Windows`).
    pub fn label(self: Platform) []const u8 {
        return switch (self) {
            .linux => "Linux",
            .macos => "macOS",
            .windows => "Windows",
        };
    }

    /// Whether default filesystem path scopes on this platform fold ASCII case.
    pub fn foldsAsciiCase(self: Platform) bool {
        return self != .linux;
    }
};

/// One `permissions[]` entry: `"fs:allow-read-text-file"` or
/// `{ "identifier": "…", "allow": […], "deny": […] }`.
pub const Permission = struct {
    /// `fs:allow-read` / `core:window:allow-close` / …
    identifier: []const u8,
    /// Pre-parsed allow/deny scope rules (`null` = unscoped permission grant).
    compiled_scope: ?CompiledScope = null,
};

/// One `capabilities/*.json` file: which windows/webviews it applies to, which permissions it
/// grants, and on which platforms/URLs. `windows` and `webviews` are matched as globs; leaving both
/// empty means "every window", and a capability that matches no window is a no-op rather than an
/// error (upstream behaviour).
pub const Capability = struct {
    /// Name other capabilities reference.
    identifier: []const u8,
    /// Free-form note; never parsed.
    description: []const u8 = "",
    /// Glob patterns; empty = "every window" only when `webviews` is empty as well.
    windows: []const []const u8 = &.{},
    /// Webview labels this capability applies to (empty = every window, unless `windows` is set).
    webviews: []const []const u8 = &.{},
    /// Commands this capability grants.
    permissions: []const Permission = &.{},
    /// `null` = every platform.
    platforms: ?[]const Platform = null,
    /// Whether local app URLs (`tauri://localhost`, `http://tauri.localhost`, …) match.
    local: bool = true,
    /// Remote URL patterns (`https://*.example.com`).
    remote: []const []const u8 = &.{},

    /// Whether the capability lists this platform (or lists none).
    pub fn matchesPlatform(self: Capability, platform: Platform) bool {
        const allowed = self.platforms orelse return true;
        for (allowed) |candidate| {
            if (candidate == platform) return true;
        }
        return false;
    }

    /// A capability with neither `windows` nor `webviews` applies to every window (upstream).
    pub fn matchesWindow(self: Capability, label: []const u8) bool {
        if (self.windows.len == 0 and self.webviews.len == 0) return true;
        for (self.windows) |pattern| {
            if (globMatch(pattern, label)) return true;
        }
        for (self.webviews) |pattern| {
            if (globMatch(pattern, label)) return true;
        }
        return false;
    }

    /// Whether a local or remote page origin may use this capability.
    pub fn matchesOrigin(self: Capability, origin: []const u8) bool {
        if (isLocalOrigin(origin)) return self.local;
        for (self.remote) |pattern| {
            if (urlPatternMatch(pattern, origin)) return true;
        }
        return false;
    }

    /// Any permission in this capability that allows `command` for `window`/`origin`.
    pub fn allows(self: Capability, command: []const u8, window: []const u8, origin: []const u8) bool {
        if (!self.matchesWindow(window)) return false;
        if (!self.matchesOrigin(origin)) return false;
        const matcher = CommandMatcher.init(command);
        for (self.permissions) |permission| {
            if (matcher.matchesAllow(permission.identifier)) return true;
        }
        return false;
    }

    /// Any permission that explicitly denies `command` (wins over `allows`).
    pub fn denies(self: Capability, command: []const u8, window: []const u8, origin: []const u8) bool {
        if (!self.matchesWindow(window)) return false;
        if (!self.matchesOrigin(origin)) return false;
        const matcher = CommandMatcher.init(command);
        for (self.permissions) |permission| {
            if (matcher.matchesDeny(permission.identifier)) return true;
        }
        return false;
    }
};

/// Returns `true` ONLY for genuine built-in local app origins (`tauri://localhost`,
/// `asset://localhost`, `http(s)://tauri.localhost`). Empty strings, `file://`, `about:`, `null`,
/// userinfo (`@`), and hostile authority suffixes (`tauri.localhost.evil`) all return `false`.
pub fn isLocalOrigin(origin: []const u8) bool {
    if (origin.len == 0) return false;
    if (matchesLocalAuthority(origin, "tauri://", "localhost")) return true;
    if (matchesLocalAuthority(origin, "asset://", "localhost")) return true;
    if (matchesLocalAuthority(origin, "http://", "tauri.localhost")) return true;
    if (matchesLocalAuthority(origin, "https://", "tauri.localhost")) return true;
    return false;
}

fn matchesLocalAuthority(origin: []const u8, scheme: []const u8, host: []const u8) bool {
    if (!(origin.len >= scheme.len and std.ascii.eqlIgnoreCase(origin[0..scheme.len], scheme))) return false;
    const rest = origin[scheme.len..];
    const sep_idx = std.mem.indexOfAny(u8, rest, "/#?") orelse rest.len;
    const authority = rest[0..sep_idx];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return false;
    if (authority.len < host.len or !std.ascii.eqlIgnoreCase(authority[0..host.len], host)) return false;
    if (authority.len == host.len) return true;
    if (authority[host.len] != ':') return false;
    const port_str = authority[host.len + 1 ..];
    if (port_str.len == 0) return false;
    _ = std.fmt.parseInt(u16, port_str, 10) catch return false;
    return true;
}

/// `*` / `?` glob over the whole string (`main`, `plugin-*`, `?ain`). Excessive backtracking
/// work fails closed so attacker-controlled labels cannot monopolize authorization.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    return acl_scope.globMatchFold(pattern, text, false);
}

/// Component-parsed URL pattern matcher (`https://*.example.com`, `https://example.com/api/*`).
/// Parses scheme, host, port, and normalized path before globbing so `*` never crosses `/`.
pub fn urlPatternMatch(pattern: []const u8, url: []const u8) bool {
    return acl_scope.urlPatternMatch(pattern, url);
}

// ============================================================================
// Permission → command resolution
// ============================================================================

/// `plugin:fs|read_text_file` → `fs:allow-read-text-file`.
///
/// Core namespaces (`window`, `webview`, `event`, `app`, `path`, `resources`, `menu`, `tray`)
/// live under `core:` because that is where upstream puts them.
pub fn permissionIdFor(wire_command: []const u8, is_core: bool, deny: bool, buffer: []u8) ?[]const u8 {
    const pipe = std.mem.indexOfScalar(u8, wire_command, '|') orelse return null;
    const prefix = wire_command[0..pipe];
    const name = wire_command[pipe + 1 ..];
    const plugin = if (std.mem.startsWith(u8, prefix, "plugin:")) prefix["plugin:".len..] else prefix;

    var writer = std.Io.Writer.fixed(buffer);
    const action = if (deny) "deny-" else "allow-";
    if (is_core) {
        writer.print("core:{s}:{s}", .{ plugin, action }) catch return null;
    } else {
        writer.print("{s}:{s}", .{ plugin, action }) catch return null;
    }
    for (name) |c| {
        const c2 = if (c == '_') '-' else c;
        writer.writeAll(&[_]u8{c2}) catch return null;
    }
    return writer.buffered();
}

fn isCorePlugin(plugin: []const u8) bool {
    const core_plugins = [_][]const u8{ "window", "webview", "event", "app", "path", "resources", "menu", "tray" };
    for (core_plugins) |candidate| {
        if (std.mem.eql(u8, plugin, candidate)) return true;
    }
    return false;
}

/// Commands that mutate state, execute code/SQL, access the network/clipboard, terminate the app,
/// open files/dialogs, or spawn windows/webviews must be granted explicitly and are never implied
/// by `core:default` or `<plugin>:default`.
fn requiresExplicitPermission(command: []const u8) bool {
    const explicit = [_][]const u8{
        // Window & webview lifecycle / arbitrary JS execution / forged events
        "plugin:window|create",
        "plugin:window|close",
        "plugin:window|destroy",
        "plugin:window|emit_window_event",
        "plugin:webview|create_webview_window",
        "plugin:webview|create_webview",
        "plugin:webview|close",
        "plugin:webview|eval",
        "plugin:webview|clear_all_browsing_data",
        // App termination & data store deletion
        "plugin:app|exit",
        "plugin:app|remove_data_store",
        // Filesystem mutations & asset-scope escalation
        "plugin:fs|asset_scope_add",
        "plugin:fs|asset_scope_remove",
        "plugin:fs|asset_scope_clear",
        "plugin:fs|write_file",
        "plugin:fs|write_text_file",
        "plugin:fs|remove",
        "plugin:fs|rename",
        "plugin:fs|copy_file",
        "plugin:fs|mkdir",
        "plugin:fs|create",
        "plugin:fs|open",
        "plugin:fs|truncate",
        "plugin:fs|ftruncate",
        "plugin:fs|write",
        // Dialog scope-widening pickers
        "plugin:dialog|open",
        "plugin:dialog|save",
        // External execution, process exit, single-instance lock, persistence & notifications
        "plugin:opener|open_url",
        "plugin:opener|open_path",
        "plugin:process|exit",
        "plugin:single-instance|request_lock",
        "plugin:single-instance|release",
        "plugin:store|set",
        "plugin:store|delete",
        "plugin:store|clear",
        "plugin:store|save",
        "plugin:log|clear",
        "plugin:notification|notify",
        "plugin:window-state|save",
        "plugin:window-state|clear",
        // Binary self-update, SQL execution, outbound HTTP, and clipboard access
        "plugin:updater|download_and_install",
        "plugin:sql|load",
        "plugin:sql|execute",
        "plugin:http|fetch",
        "plugin:http|fetch_send",
        "plugin:clipboard-manager|read_text",
        "plugin:clipboard-manager|write_text",
        "plugin:clipboard-manager|write_html",
        "plugin:clipboard-manager|write_secret",
        "plugin:clipboard-manager|clear",
    };
    for (explicit) |c| {
        if (std.mem.eql(u8, command, c)) return true;
    }
    return false;
}

/// Precomputed permission identifier match state for a single wire command, avoiding repeated
/// string formatting inside nested `capabilities × permissions` loops.
const CommandMatcher = struct {
    command: []const u8,
    is_plugin: bool,
    is_core: bool,
    requires_explicit: bool,
    allow_buf: [160]u8 = undefined,
    allow_len: usize = 0,
    deny_buf: [160]u8 = undefined,
    deny_len: usize = 0,
    plugin_default_buf: [96]u8 = undefined,
    plugin_default_len: usize = 0,
    core_default_buf: [104]u8 = undefined,
    core_default_len: usize = 0,

    fn init(command: []const u8) CommandMatcher {
        var m: CommandMatcher = .{
            .command = command,
            .is_plugin = false,
            .is_core = false,
            .requires_explicit = false,
        };
        if (std.mem.indexOfScalar(u8, command, '|')) |split| {
            m.is_plugin = true;
            const prefix = command[0..split];
            const plugin = if (std.mem.startsWith(u8, prefix, "plugin:")) prefix["plugin:".len..] else prefix;
            m.is_core = isCorePlugin(plugin);
            m.requires_explicit = requiresExplicitPermission(command);
            if (permissionIdFor(command, m.is_core, false, &m.allow_buf)) |s| m.allow_len = s.len;
            if (permissionIdFor(command, m.is_core, true, &m.deny_buf)) |s| m.deny_len = s.len;
            if (!m.requires_explicit) {
                if (std.fmt.bufPrint(&m.plugin_default_buf, "{s}:default", .{plugin})) |s| {
                    m.plugin_default_len = s.len;
                } else |_| {}
                if (m.is_core) {
                    if (std.fmt.bufPrint(&m.core_default_buf, "core:{s}:default", .{plugin})) |s| {
                        m.core_default_len = s.len;
                    } else |_| {}
                }
            }
        } else {
            if (std.fmt.bufPrint(&m.allow_buf, "allow-{s}", .{command})) |s| m.allow_len = s.len else |_| {}
            if (std.fmt.bufPrint(&m.deny_buf, "deny-{s}", .{command})) |s| m.deny_len = s.len else |_| {}
        }
        return m;
    }

    fn matchesDeny(self: *const CommandMatcher, identifier: []const u8) bool {
        if (self.deny_len > 0 and std.mem.eql(u8, identifier, self.deny_buf[0..self.deny_len])) return true;
        return false;
    }

    fn matchesAllow(self: *const CommandMatcher, identifier: []const u8) bool {
        if (self.is_plugin) {
            if (self.allow_len > 0 and std.mem.eql(u8, identifier, self.allow_buf[0..self.allow_len])) return true;
            if (self.requires_explicit) return false;
            if (self.plugin_default_len > 0 and std.mem.eql(u8, identifier, self.plugin_default_buf[0..self.plugin_default_len])) return true;
            if (self.is_core) {
                if (self.core_default_len > 0 and std.mem.eql(u8, identifier, self.core_default_buf[0..self.core_default_len])) return true;
                if (std.mem.eql(u8, identifier, "core:default")) return true;
            }
            return false;
        }
        if (std.mem.eql(u8, identifier, self.command)) return true;
        return self.allow_len > 0 and std.mem.eql(u8, identifier, self.allow_buf[0..self.allow_len]);
    }
};

fn permissionResolves(identifier: []const u8, command: []const u8, deny: bool) bool {
    const matcher = CommandMatcher.init(command);
    return if (deny) matcher.matchesDeny(identifier) else matcher.matchesAllow(identifier);
}

// ============================================================================
// Policy
// ============================================================================

/// The compiled, immutable set of capabilities for one app.
pub const Policy = struct {
    /// Arena holding every capability and pre-parsed permission scope.
    arena: std.heap.ArenaAllocator,
    /// The parsed capabilities, in declaration order.
    capabilities: []Capability,
    /// Platform used for `platforms` filtering and path scope case folding.
    platform: Platform,
    /// Every permission identifier that actually resolved to a command, for diagnostics.
    known: []const []const u8 = &.{},

    /// Where capabilities come from.
    pub const Source = struct {
        /// Contents of `capabilities/*.json`.
        files: []const config_import.Imported.CapabilityFile = &.{},
        /// `app.security.capabilities` from `tauri.conf.json` (`inline` is a Zig keyword).
        inline_entries: []const config_import.Config.CapabilityEntry = &.{},
    };

    /// Parses capability files plus inline entries into a compiled policy.
    pub fn init(backing: Allocator, source: Source) Error!Policy {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        return initIn(&arena, source);
    }

    fn initIn(arena: *std.heap.ArenaAllocator, source: Source) Error!Policy {
        const a = arena.allocator();
        const default_platform = Platform.current();
        var caps: std.ArrayListUnmanaged(Capability) = .empty;

        for (source.files) |file| {
            try parseCapabilityFile(a, file.json, @backingInt(default_platform), &caps);
        }

        for (source.inline_entries) |entry| {
            switch (entry) {
                .reference => |id| {
                    var found = false;
                    for (caps.items) |capability| {
                        if (std.mem.eql(u8, capability.identifier, id)) found = true;
                    }
                    if (!found) return error.UnknownCapability;
                },
                .inline_json => |value| {
                    try parseCapabilityValue(a, value, @backingInt(default_platform), &caps);
                },
            }
        }

        return .{
            .arena = arena.*,
            .capabilities = try caps.toOwnedSlice(a),
            .platform = default_platform,
        };
    }

    /// Frees the arena and poisons the value.
    pub fn deinit(self: *Policy) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The arena allocator, for callers that need to extend the policy.
    pub fn allocator(self: *const Policy) Allocator {
        return self.arena.allocator();
    }

    /// Overrides the platform used by `platforms` filtering and path scope case folding.
    pub fn withPlatform(self: *Policy, platform: Platform) void {
        self.platform = platform;
    }

    /// **The** decision point. Fail-closed: no capability, no allow, or any explicit deny → false.
    pub fn allows(self: *const Policy, command: []const u8, window: []const u8, origin: []const u8) bool {
        if (command.len == 0) return false;
        // Like upstream Tauri, the internal channel-fetch command is never ACL-gated: it only
        // returns payloads the backend itself queued for an already-authorized `Channel`.
        if (std.mem.startsWith(u8, command, "plugin:__TAURI_CHANNEL__|")) return true;

        const matcher = CommandMatcher.init(command);
        var allowed = false;
        for (self.capabilities) |capability| {
            if (!capability.matchesPlatform(self.platform)) continue;
            if (!capability.matchesWindow(window)) continue;
            if (!capability.matchesOrigin(origin)) continue;
            for (capability.permissions) |permission| {
                if (matcher.matchesDeny(permission.identifier)) return false;
                if (matcher.matchesAllow(permission.identifier)) allowed = true;
            }
        }
        return allowed;
    }

    /// Like [`allows`] but returns the capability that granted the call (diagnostics / logging).
    pub fn grantingCapability(self: *const Policy, command: []const u8, window: []const u8, origin: []const u8) ?Capability {
        if (command.len == 0) return null;
        const matcher = CommandMatcher.init(command);
        var grant: ?Capability = null;
        for (self.capabilities) |capability| {
            if (!capability.matchesPlatform(self.platform)) continue;
            if (!capability.matchesWindow(window)) continue;
            if (!capability.matchesOrigin(origin)) continue;
            for (capability.permissions) |permission| {
                if (matcher.matchesDeny(permission.identifier)) return null;
                if (grant == null and matcher.matchesAllow(permission.identifier)) grant = capability;
            }
        }
        return grant;
    }

    /// Builds a policy straight from an imported `src-tauri/` directory (`tauri.config_import.load`).
    pub fn fromImported(backing: Allocator, imported: *const config_import.Imported) Error!Policy {
        return Policy.init(backing, .{
            .files = imported.capabilities,
            .inline_entries = imported.config.app.security.capabilities,
        });
    }

    /// Opaque pointer for `rpc.Router.withAuthCtx`.
    pub fn context(self: *Policy) ?*anyopaque {
        return @ptrCast(self);
    }

    /// The `AuthorizeFn` body: resolves the calling window label and attaches the compiled scopes
    /// of the granting permissions to `ctx` in a single pass. Headerless in-process calls (no
    /// transport headers and no origin set) default to `"tauri://localhost"`.
    pub fn authorizeCtx(userdata: ?*anyopaque, ctx: *rpc.Ctx, command: []const u8) bool {
        const self: *Policy = @ptrCast(@alignCast(userdata orelse return false));
        const effective_origin = if (ctx.origin.len == 0 and ctx.raw_headers.len == 0)
            "tauri://localhost"
        else
            ctx.origin;
        return self.authorizeCallWithOrigin(ctx, command, windowLabelOf(ctx), effective_origin);
    }

    /// Authorizes an IPC command for an already-resolved window label in a single pass and
    /// attaches the compiled allow/deny scopes to `ctx.acl_scope_json`.
    pub fn authorizeCall(self: *const Policy, ctx: *rpc.Ctx, command: []const u8, window: []const u8) bool {
        return self.authorizeCallWithOrigin(ctx, command, window, ctx.origin);
    }

    fn authorizeCallWithOrigin(
        self: *const Policy,
        ctx: *rpc.Ctx,
        command: []const u8,
        window: []const u8,
        origin: []const u8,
    ) bool {
        if (command.len == 0) return false;
        if (std.mem.startsWith(u8, command, "plugin:__TAURI_CHANNEL__|")) {
            ctx.acl_scope_json = "";
            return true;
        }

        const matcher = CommandMatcher.init(command);
        var allowed = false;
        var has_unscoped_allow = false;
        var scope_stack: [16]*const CompiledScope = undefined;
        var scope_stack_len: usize = 0;
        var scope_heap: std.ArrayListUnmanaged(*const CompiledScope) = .empty;

        for (self.capabilities) |*capability| {
            if (!capability.matchesPlatform(self.platform)) continue;
            if (!capability.matchesWindow(window)) continue;
            if (!capability.matchesOrigin(origin)) continue;

            for (capability.permissions) |*permission| {
                if (matcher.matchesDeny(permission.identifier)) return false;
                if (!matcher.matchesAllow(permission.identifier)) continue;

                allowed = true;
                if (permission.compiled_scope) |*cs| {
                    if (scope_heap.items.len == 0 and scope_stack_len < scope_stack.len) {
                        scope_stack[scope_stack_len] = cs;
                        scope_stack_len += 1;
                    } else {
                        if (scope_heap.items.len == 0) {
                            scope_heap.appendSlice(ctx.scratch, scope_stack[0..scope_stack_len]) catch return false;
                        }
                        scope_heap.append(ctx.scratch, cs) catch return false;
                    }
                } else {
                    has_unscoped_allow = true;
                }
            }
        }

        if (!allowed) return false;

        const collected: []const *const CompiledScope = if (scope_heap.items.len > 0)
            scope_heap.items
        else
            scope_stack[0..scope_stack_len];

        ctx.acl_scope_json = acl_scope.encodeCompiledScopes(
            ctx.scratch,
            @backingInt(self.platform),
            collected,
            has_unscoped_allow,
        ) catch return false;
        return true;
    }
};

// ---------------------------------------------------------------------------
// Scope enforcement (called by the owning plugins)
// ---------------------------------------------------------------------------

/// Runs the allow/deny scopes attached to `ctx` against `target`.
/// `null` means no scope is attached; `true` means allowed; `false` means blocked.
/// Folds ASCII case for path scopes on Windows and macOS (and when the authorizing `Policy`
/// targets `.windows` or `.macos`).
pub fn scopeVerdict(ctx: *const rpc.Ctx, target: []const u8, is_url: bool) ?bool {
    return acl_scope.evaluateScope(ctx, target, is_url, null, Platform.current().foldsAsciiCase());
}

/// Like [`scopeVerdict`], with an explicit target `platform` for cross-OS policy evaluation.
pub fn scopeVerdictForPlatform(ctx: *const rpc.Ctx, target: []const u8, is_url: bool, platform: Platform) ?bool {
    return acl_scope.evaluateScope(ctx, target, is_url, platform.foldsAsciiCase(), platform.foldsAsciiCase());
}

/// Whether the ACL scopes attached to `ctx` permit this filesystem path.
pub fn scopeAllowsPath(ctx: *const rpc.Ctx, path_text: []const u8) bool {
    return scopeVerdict(ctx, path_text, false) orelse true;
}

/// Whether the ACL scopes attached to `ctx` permit this URL.
pub fn scopeAllowsUrl(ctx: *const rpc.Ctx, url: []const u8) bool {
    return scopeVerdict(ctx, url, true) orelse true;
}

var window_label_hook: ?*const fn (*const rpc.Ctx) ?[]const u8 = null;

/// Installs a label resolver used by [`Policy.authorizeCtx`] (call once at startup).
pub fn withWindowLabel(resolver: *const fn (ctx: *const rpc.Ctx) ?[]const u8) void {
    window_label_hook = resolver;
}

fn windowLabelOf(ctx: *const rpc.Ctx) []const u8 {
    if (window_label_hook) |resolver| {
        if (resolver(ctx)) |label| return label;
    }
    return "";
}

// ============================================================================
// Parsing
// ============================================================================

fn parseCapabilityFile(
    allocator: Allocator,
    json_text: []const u8,
    default_platform_id: u8,
    out: *std.ArrayListUnmanaged(Capability),
) Error!void {
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, json_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCapability,
    };
    return parseCapabilityValue(allocator, value, default_platform_id, out);
}

fn parseCapabilityValue(
    allocator: Allocator,
    value: std.json.Value,
    default_platform_id: u8,
    out: *std.ArrayListUnmanaged(Capability),
) Error!void {
    switch (value) {
        .object => |object| {
            if (object.get("capabilities")) |inner| {
                if (inner != .array) return error.InvalidCapability;
                for (inner.array.items) |item| {
                    try out.append(allocator, try parseCapability(allocator, item, default_platform_id));
                }
                return;
            }
            try out.append(allocator, try parseCapability(allocator, value, default_platform_id));
        },
        .array => |array| {
            for (array.items) |item| {
                try out.append(allocator, try parseCapability(allocator, item, default_platform_id));
            }
        },
        else => return error.InvalidCapability,
    }
}

fn parseCapability(allocator: Allocator, value: std.json.Value, default_platform_id: u8) Error!Capability {
    if (value != .object) return error.InvalidCapability;
    const object = value.object;

    var capability: Capability = .{ .identifier = "" };
    if (object.get("identifier")) |identifier| {
        if (identifier != .string) return error.InvalidCapability;
        capability.identifier = try allocator.dupe(u8, identifier.string);
    }
    if (capability.identifier.len == 0) return error.InvalidCapability;

    if (object.get("description")) |description| {
        if (description == .string) capability.description = try allocator.dupe(u8, description.string);
    }
    if (object.get("windows")) |windows| capability.windows = try stringList(allocator, windows);
    if (object.get("webviews")) |webviews| capability.webviews = try stringList(allocator, webviews);
    if (object.get("local")) |local| {
        if (local == .bool) capability.local = local.bool;
    }
    if (object.get("remote")) |remote| {
        if (remote != .object) return error.InvalidCapability;
        if (remote.object.get("urls")) |urls| capability.remote = try stringList(allocator, urls);
    }
    if (object.get("platforms")) |platforms| {
        if (platforms != .array) return error.InvalidCapability;
        var list = try allocator.alloc(Platform, platforms.array.items.len);
        for (platforms.array.items, 0..) |item, i| {
            if (item != .string) return error.InvalidCapability;
            list[i] = Platform.parse(item.string) orelse return error.InvalidCapability;
        }
        capability.platforms = list;
    }
    if (object.get("permissions")) |permissions| {
        if (permissions != .array) return error.InvalidCapability;
        var list = try allocator.alloc(Permission, permissions.array.items.len);
        for (permissions.array.items, 0..) |item, i| {
            list[i] = switch (item) {
                .string => |s| .{ .identifier = try allocator.dupe(u8, s) },
                .object => |entry| blk: {
                    const identifier = entry.get("identifier") orelse return error.InvalidCapability;
                    if (identifier != .string) return error.InvalidCapability;
                    const compiled = try acl_scope.parseCompiledScope(allocator, entry, default_platform_id);
                    break :blk .{
                        .identifier = try allocator.dupe(u8, identifier.string),
                        .compiled_scope = compiled,
                    };
                },
                else => return error.InvalidCapability,
            };
        }
        capability.permissions = list;
    }
    return capability;
}

fn stringList(allocator: Allocator, value: std.json.Value) Error![]const []const u8 {
    if (value != .array) return error.InvalidCapability;
    var out = try allocator.alloc([]const u8, value.array.items.len);
    for (value.array.items, 0..) |item, i| {
        if (item != .string) return error.InvalidCapability;
        out[i] = try allocator.dupe(u8, item.string);
    }
    return out;
}

test {
    _ = acl_scope;
    _ = @import("acl_hardening_test.zig");
}
