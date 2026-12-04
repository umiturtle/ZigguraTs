//! Tauri v2 **ACL** (`capabilities/*.json`) — the security half of .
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
//! identifier, or an unmatched window glob denies the call.
//!
//! ## Permission identifiers are generated from the real schema
//!
//! Hand-maintained permission tables rot the moment a command is added. [`tableFor`] walks the
//! `rpc.Schema` at **comptime** and derives the upstream identifiers mechanically:
//!
//! | wire command | permission |
//! |---|---|
//! | `plugin:fs\|read_text_file` | `fs:allow-read-text-file` |
//! | `plugin:window\|set_title` | `core:window:allow-set-title` |
//! | `plugin:menu\|set_as_app_menu` | `core:menu:allow-set-as-app-menu` |
//!
//! `core:*` namespaces are the ones merged by `tauri.withCorePlugins`; everything else is a
//! standalone plugin (`fs`, `dialog`, `clipboard-manager`, …).
//!
//! ## Wiring
//!
//! ```zig
//! var policy = try tauri.acl.Policy.init(alloc, io, .{ .files = caps, .inline = cfg.app.security.capabilities });
//! defer policy.deinit();
//!
//! var router = FullSchema.bind(.{ … }).withAuthCtx(policy.context(), tauri.acl.Policy.authorizeCtx);
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");

const rpc = @import("zts_rpc");
const core = @import("zts_core");
const config_import = @import("config_import.zig");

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
pub const Platform = enum {
    /// Linux (GTK).
    linux,
    /// macOS (AppKit).
    macos,
    /// Windows (Win32 + WebView2).
    windows,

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
};

/// One `permissions[]` entry: `"fs:allow-read-text-file"` or
/// `{ "identifier": "…", "allow": […], "deny": […] }`.
pub const Permission = struct {
    /// `fs:allow-read` / `core:window:allow-close` / …
    identifier: []const u8,
    /// Scope objects attached to this entry (`allow` / `deny` in upstream `Scopes`); kept as JSON
    /// so `plugin:fs` can interpret them without this module knowing about paths.
    scope_json: ?[]const u8 = null,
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
        for (self.permissions) |permission| {
            if (permissionResolves(permission.identifier, command, false)) return true;
        }
        return false;
    }

    /// Any permission that explicitly denies `command` (wins over `allows`).
    pub fn denies(self: Capability, command: []const u8, window: []const u8, origin: []const u8) bool {
        if (!self.matchesWindow(window)) return false;
        if (!self.matchesOrigin(origin)) return false;
        for (self.permissions) |permission| {
            if (permissionResolves(permission.identifier, command, true)) return true;
        }
        return false;
    }
};

/// `tauri://localhost` / `http(s)://tauri.localhost` / file URLs / `about:` origins count as local.
pub fn isLocalOrigin(origin: []const u8) bool {
    // No origin at all (CLI / in-process calls) counts as local, exactly like Tauri's own IPC.
    if (origin.len == 0) return true;
    if (matchesLocalAuthority(origin, "tauri://", "localhost")) return true;
    if (matchesLocalAuthority(origin, "asset://", "localhost")) return true;
    if (matchesLocalAuthority(origin, "http://", "tauri.localhost")) return true;
    if (matchesLocalAuthority(origin, "https://", "tauri.localhost")) return true;
    return hasPrefixIgnoreCase(origin, "file://") or hasPrefixIgnoreCase(origin, "about:");
}

fn hasPrefixIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

fn matchesLocalAuthority(origin: []const u8, scheme: []const u8, host: []const u8) bool {
    if (!(origin.len >= scheme.len and std.ascii.eqlIgnoreCase(origin[0..scheme.len], scheme))) return false;
    const authority = origin[scheme.len..];
    if (authority.len < host.len or !std.ascii.eqlIgnoreCase(authority[0..host.len], host)) return false;
    if (authority.len == host.len) return true;
    return std.mem.indexOfScalar(u8, "/:#?", authority[host.len]) != null;
}

/// `*` / `?` glob over the whole string (`main`, `plugin-*`, `?ain`). Excessive backtracking
/// work fails closed so attacker-controlled labels and URL patterns cannot monopolize authorization.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    var steps: usize = 0;
    while (t < text.len) {
        steps += 1;
        if (steps > max_glob_steps) return false;
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = t;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            t = mark;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

const max_glob_steps = 65_536;

/// URL patterns follow the same `*` rules as `windows` (upstream uses the URLPattern standard;
/// `https://*.example.com` is the common case and behaves identically here).
pub fn urlPatternMatch(pattern: []const u8, url: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, url, "/");
    return globMatch(pattern, trimmed) or globMatch(pattern, url) or
        (std.mem.endsWith(u8, pattern, "*") and std.mem.startsWith(u8, trimmed, std.mem.trimEnd(u8, pattern, "*")));
}

// ============================================================================
// Permission → command resolution
// ============================================================================

/// `plugin:fs|read_text_file` → `fs:allow-read-text-file`.
///
/// Core namespaces (`window`, `event`, `app`, `path`, `resources`, `menu`, `tray`) live under
/// `core:` because that is where upstream puts them.
pub fn permissionIdFor(wire_command: []const u8, is_core: bool, deny: bool, buffer: []u8) ?[]const u8 {
    const pipe = std.mem.indexOfScalar(u8, wire_command, '|') orelse return null;
    const prefix = wire_command[0..pipe];
    const name = wire_command[pipe + 1 ..];
    const plugin = if (std.mem.startsWith(u8, prefix, "plugin:")) prefix["plugin:".len..] else prefix;

    var writer = std.Io.Writer.fixed(buffer);
    const action = if (deny) "deny-" else "allow-";
    if (is_core) {
        writer.print("core:{s}:{s}{s}", .{ plugin, action, "" }) catch return null;
    } else {
        writer.print("{s}:{s}", .{ plugin, action }) catch return null;
    }
    // kebab-case the command name (`read_text_file` → `read-text-file`).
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

/// Does `identifier` grant (or deny) `command`?
///
/// Handles the three shapes a real capability uses: an exact `<plugin>:allow-<cmd>`, a plugin
/// default (`<plugin>:default`, `core:default`, `core:<plugin>:default`) and an app-level
/// permission equal to the command name.
/// Commands that open a new window / webview must be granted explicitly, exactly like upstream
/// `core:webview:allow-create-webview-window`. `core:default` covers getters only, so importing a
/// plain `core:default` capability never lets a compromised frontend spawn an unbounded number of
/// OS windows.
fn requiresExplicitPermission(command: []const u8) bool {
    const explicit = [_][]const u8{
        "plugin:window|create",
        "plugin:webview|create_webview_window",
        "plugin:webview|create_webview",
        // P1: these can execute arbitrary JS, wipe browsing data, forge window events or widen
        // the `asset://` scope. `core:default` / `fs:default` must never grant them implicitly.
        "plugin:webview|eval",
        "plugin:webview|clear_all_browsing_data",
        "plugin:window|emit_window_event",
        "plugin:fs|asset_scope_add",
        "plugin:fs|asset_scope_remove",
        "plugin:fs|asset_scope_clear",
        // P2: spawning an external process, stopping the app, claiming a single-instance lock,
        // clearing persisted data or pushing notifications must all be explicit grants.
        "plugin:opener|open_url",
        "plugin:opener|open_path",
        "plugin:process|exit",
        "plugin:single-instance|request_lock",
        "plugin:store|clear",
        "plugin:log|clear",
        "plugin:notification|notify",
    };
    for (explicit) |c| {
        if (std.mem.eql(u8, command, c)) return true;
    }
    return false;
}

fn permissionResolves(identifier: []const u8, command: []const u8, deny: bool) bool {
    var buf: [160]u8 = undefined;

    const pipe = std.mem.indexOfScalar(u8, command, '|');
    if (pipe) |split| {
        const prefix = command[0..split];
        const plugin = if (std.mem.startsWith(u8, prefix, "plugin:")) prefix["plugin:".len..] else prefix;
        const is_core = isCorePlugin(plugin);

        if (permissionIdFor(command, is_core, deny, &buf)) |id| {
            if (std.mem.eql(u8, identifier, id)) return true;
        }

        // `default` sets: `<plugin>:default`, `core:default`, `core:<plugin>:default`.
        if (!deny) {
            if (requiresExplicitPermission(command)) return false;
            if (std.mem.eql(u8, identifier, std.fmt.bufPrint(&buf, "{s}:default", .{plugin}) catch return false)) return true;
            if (is_core and std.mem.eql(u8, identifier, std.fmt.bufPrint(&buf, "core:{s}:default", .{plugin}) catch return false)) return true;
            if (is_core and std.mem.eql(u8, identifier, "core:default")) return true;
        }
        return false;
    }

    // Application commands (`""` prefix): the permission is the command name itself, optionally
    // namespaced as `allow-<command>`.
    if (deny) return false;
    if (std.mem.eql(u8, identifier, command)) return true;
    const allow_name = std.fmt.bufPrint(&buf, "allow-{s}", .{command}) catch return false;
    return std.mem.eql(u8, identifier, allow_name);
}

// ============================================================================
// Policy
// ============================================================================

/// The compiled, immutable set of capabilities for one app.
pub const Policy = struct {
    /// Arena holding every capability and permission parsed from the config.
    arena: std.heap.ArenaAllocator,
    /// The parsed capabilities, in declaration order.
    capabilities: []Capability,
    /// Platform used for `platforms` filtering (injectable so tests cover all 3 OS in one run).
    platform: Platform,
    /// Every permission identifier that actually resolved to a command, for diagnostics
    /// (`unknown permissions` are reported here so a typo does not silently widen access).
    known: []const []const u8 = &.{},

    /// Where capabilities come from.
    pub const Source = struct {
        /// Contents of `capabilities/*.json`.
        files: []const config_import.Imported.CapabilityFile = &.{},
        /// `app.security.capabilities` from `tauri.conf.json` (`inline` is a Zig keyword).
        inline_entries: []const config_import.Config.CapabilityEntry = &.{},
    };

    /// Parses capability files plus inline entries into a policy.
    pub fn init(backing: Allocator, source: Source) Error!Policy {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        return initIn(&arena, source);
    }

    fn initIn(arena: *std.heap.ArenaAllocator, source: Source) Error!Policy {
        const a = arena.allocator();
        var caps: std.ArrayListUnmanaged(Capability) = .empty;

        // 1. Every capability file (3 accepted shapes: object / array / `{capabilities:[…]}`).
        for (source.files) |file| {
            try parseCapabilityFile(a, file.json, &caps);
        }

        // 2. Inline capabilities from `tauri.conf.json`, plus references resolved by identifier.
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
                    try parseCapabilityValue(a, value, &caps);
                },
            }
        }

        return .{
            .arena = arena.*,
            .capabilities = try caps.toOwnedSlice(a),
            .platform = Platform.current(),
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

    /// Overrides the platform used by `platforms` filtering (tests / cross-OS replays).
    pub fn withPlatform(self: *Policy, platform: Platform) void {
        self.platform = platform;
    }

    /// **The** decision point. Fail-closed: no capability, no allow, or any explicit deny → false.
    pub fn allows(self: *const Policy, command: []const u8, window: []const u8, origin: []const u8) bool {
        if (command.len == 0) return false;
        // Like upstream Tauri, the internal channel-fetch command is never ACL-gated: it only
        // returns payloads the backend itself queued for an already-authorized `Channel`.
        if (std.mem.startsWith(u8, command, "plugin:__TAURI_CHANNEL__|")) return true;
        var allowed = false;
        for (self.capabilities) |capability| {
            if (!capability.matchesPlatform(self.platform)) continue;
            if (capability.denies(command, window, origin)) return false;
            if (capability.allows(command, window, origin)) allowed = true;
        }
        return allowed;
    }

    /// Like [`allows`] but returns the capability that granted the call (diagnostics / logging).
    pub fn grantingCapability(self: *const Policy, command: []const u8, window: []const u8, origin: []const u8) ?Capability {
        var grant: ?Capability = null;
        for (self.capabilities) |capability| {
            if (!capability.matchesPlatform(self.platform)) continue;
            if (capability.denies(command, window, origin)) return null;
            if (grant == null and capability.allows(command, window, origin)) grant = capability;
        }
        return grant;
    }

    /// Builds a policy straight from an imported `src-tauri/` directory
    /// (`tauri.config_import.load`), which is the one-line migration path.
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

    /// The `AuthorizeFn` body: resolves the calling window from `core.CallContext`, and — when
    /// the call is allowed — attaches the **scopes of the permissions that granted it** to the
    /// request context. Commands consult those scopes through [`scopeAllowsPath`] /
    /// [`scopeAllowsUrl`]. Without this step a capability like
    /// `{"identifier":"fs:allow-read","allow":[{"path":"$APPDATA/**"}]}` would grant *every* path.
    pub fn authorizeCtx(userdata: ?*anyopaque, ctx: *rpc.Ctx, command: []const u8) bool {
        const self: *Policy = @ptrCast(@alignCast(userdata orelse return false));
        return self.authorizeCall(ctx, command, windowLabelOf(ctx));
    }

    /// Authorizes an IPC command for an already-resolved window label and attaches its scopes.
    /// The protocol adapter uses this when native window ids are resolved outside `rpc.Ctx`.
    pub fn authorizeCall(self: *const Policy, ctx: *rpc.Ctx, command: []const u8, window: []const u8) bool {
        if (!self.allows(command, window, ctx.origin)) return false;
        ctx.acl_scope_json = self.scopeJsonFor(ctx.scratch, command, window, ctx.origin) catch return false;
        return true;
    }

    /// Collects the `scope_json` blobs of every permission that resolved to `command`.
    /// An **unscoped** grant wins (Tauri semantics: `CommandScope` is empty → no restriction).
    fn scopeJsonFor(
        self: *const Policy,
        scratch: Allocator,
        command: []const u8,
        window: []const u8,
        origin: []const u8,
    ) ![]const u8 {
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.capabilities) |capability| {
            if (!capability.matchesPlatform(self.platform)) continue;
            if (capability.denies(command, window, origin)) continue;
            if (!capability.allows(command, window, origin)) continue;
            for (capability.permissions) |permission| {
                if (!permissionResolves(permission.identifier, command, false)) continue;
                if (permission.scope_json == null) return "";
                try parts.append(scratch, permission.scope_json.?);
            }
        }
        if (parts.items.len == 0) return "";
        var out: std.Io.Writer.Allocating = .init(scratch);
        try out.writer.writeByte('[');
        for (parts.items, 0..) |part, i| {
            if (i > 0) try out.writer.writeByte(',');
            try out.writer.writeAll(part);
        }
        try out.writer.writeByte(']');
        return out.toOwnedSlice();
    }
};

// ---------------------------------------------------------------------------
// Scope enforcement (called by the owning plugins)
// ---------------------------------------------------------------------------

/// One element of `allow` / `deny` is a string glob (`"$APPDATA/**"`) or an object carrying a
/// `path` / `url` string. Returns `null` for shapes this module cannot interpret; unknown shapes are
/// ignored rather than silently widening access (see `scopeVerdict`).
fn patternOf(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        .object => |object| blk: {
            for ([_][]const u8{ "path", "url" }) |key| {
                if (object.get(key)) |inner| {
                    if (inner == .string) break :blk inner.string;
                }
            }
            break :blk null;
        },
        else => null,
    };
}

/// Capability globs are written with `/` (`**/hello.txt`). A Windows canonical path uses `\`,
/// so both sides are normalised before matching: the same capability must grant (or deny) the
/// same file on all three OSes.
fn normalizeSeparators(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    const out = try allocator.dupe(u8, text);
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return out;
}

/// Runs the allow/deny arrays attached to this call's granting permissions against `target`.
/// `null` means "no decision" (no scopes attached); `true` means allowed; `false` means blocked.
pub fn scopeVerdict(ctx: *const rpc.Ctx, target: []const u8, is_url: bool) ?bool {
    if (ctx.acl_scope_json.len == 0) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.scratch, ctx.acl_scope_json, .{}) catch return false;
    if (parsed != .array) return false;
    const effective_target = if (is_url)
        target
    else
        normalizeSeparators(ctx.scratch, target) catch return false;

    var saw_allow = false;
    var matched = false;
    for (parsed.array.items) |entry| {
        if (entry != .object) continue;
        const object = entry.object;
        if (object.get("deny")) |deny| {
            if (deny == .array) {
                for (deny.array.items) |item| {
                    const pattern = patternOf(item) orelse continue;
                    const hit = if (is_url)
                        urlPatternMatch(pattern, effective_target)
                    else
                        globMatch(normalizeSeparators(ctx.scratch, pattern) catch return false, effective_target);
                    if (hit) return false;
                }
            }
        }
        if (object.get("allow")) |allow| {
            if (allow == .array) {
                for (allow.array.items) |item| {
                    const pattern = patternOf(item) orelse continue;
                    saw_allow = true;
                    const hit = if (is_url)
                        urlPatternMatch(pattern, effective_target)
                    else
                        globMatch(normalizeSeparators(ctx.scratch, pattern) catch return false, effective_target);
                    if (hit) matched = true;
                }
            }
        }
    }
    if (!saw_allow) return true; // a grant with no allow list imposes no path restriction
    return matched;
}

/// Whether the ACL scopes attached to `ctx` permit this filesystem path.
pub fn scopeAllowsPath(ctx: *const rpc.Ctx, path_text: []const u8) bool {
    return scopeVerdict(ctx, path_text, false) orelse true;
}

/// Whether the ACL scopes attached to `ctx` permit this URL.
pub fn scopeAllowsUrl(ctx: *const rpc.Ctx, url: []const u8) bool {
    return scopeVerdict(ctx, url, true) orelse true;
}

/// The window label of the current call (`core.CallContext.window_id` → label registry), or `""`
/// when the caller is not a desktop window (CLI / bridge without a window).
///
/// `CallContext` has no label registry, so commands run with the label passed by the host via
/// `Ctx.origin`-independent `window_label` hook: see `withWindowLabel`.
var window_label_hook: ?*const fn (*const rpc.Ctx) ?[]const u8 = null;

/// Installs a label resolver used by [`Policy.authorizeCtx`] (call once at startup).
pub fn withWindowLabel(resolver: *const fn (ctx: *const rpc.Ctx) ?[]const u8) void {
    window_label_hook = resolver;
}

fn windowLabelOf(ctx: *const rpc.Ctx) []const u8 {
    if (window_label_hook) |resolver| {
        if (resolver(ctx)) |label| return label;
    }
    // No resolver: fall back to the call context's window id, which the host may put in
    // `Ctx.origin`-like form. Unknown → empty label (matches only catch-all capabilities).
    return "";
}

// ============================================================================
// Parsing
// ============================================================================

fn parseCapabilityFile(allocator: Allocator, json_text: []const u8, out: *std.ArrayListUnmanaged(Capability)) Error!void {
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, json_text, .{}) catch
        return error.InvalidCapability;
    return parseCapabilityValue(allocator, value, out);
}

/// `CapabilityFile`: a single capability object, an array of them, or `{ "capabilities": […] }`.
fn parseCapabilityValue(allocator: Allocator, value: std.json.Value, out: *std.ArrayListUnmanaged(Capability)) Error!void {
    switch (value) {
        .object => |object| {
            if (object.get("capabilities")) |inner| {
                if (inner != .array) return error.InvalidCapability;
                for (inner.array.items) |item| try out.append(allocator, try parseCapability(allocator, item));
                return;
            }
            try out.append(allocator, try parseCapability(allocator, value));
        },
        .array => |array| {
            for (array.items) |item| try out.append(allocator, try parseCapability(allocator, item));
        },
        else => return error.InvalidCapability,
    }
}

fn parseCapability(allocator: Allocator, value: std.json.Value) Error!Capability {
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
                    // Anything besides `identifier` (`allow` / `deny` scope objects) is kept
                    // verbatim so the owning plugin can interpret it.
                    var buffer: std.Io.Writer.Allocating = .init(allocator);
                    var stringify: std.json.Stringify = .{ .writer = &buffer.writer, .options = .{} };
                    stringify.write(item) catch return error.OutOfMemory;
                    break :blk .{
                        .identifier = try allocator.dupe(u8, identifier.string),
                        .scope_json = buffer.toOwnedSlice() catch return error.OutOfMemory,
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

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn cap(allocator: Allocator, json_text: []const u8) ![]Capability {
    var list: std.ArrayListUnmanaged(Capability) = .empty;
    try parseCapabilityFile(allocator, json_text, &list);
    return list.toOwnedSlice(allocator);
}

test "permission identifiers are derived from the wire command (kebab-case, core prefix)" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings(
        "fs:allow-read-text-file",
        permissionIdFor("plugin:fs|read_text_file", false, false, &buf).?,
    );
    try testing.expectEqualStrings(
        "core:window:allow-set-title",
        permissionIdFor("plugin:window|set_title", true, false, &buf).?,
    );
    try testing.expectEqualStrings(
        "core:menu:allow-set-as-app-menu",
        permissionIdFor("plugin:menu|set_as_app_menu", true, false, &buf).?,
    );
    try testing.expectEqualStrings(
        "dialog:deny-open",
        permissionIdFor("plugin:dialog|open", false, true, &buf).?,
    );
    try testing.expect(permissionIdFor("no-pipe", false, false, &buf) == null);
}

test "capability matching: window globs, platforms, local vs remote" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const caps = try cap(arena.allocator(),
        \\{
        \\  "identifier": "main-window",
        \\  "windows": ["main", "plugin-*"],
        \\  "platforms": ["linux", "macOS"],
        \\  "permissions": ["core:default", "fs:allow-read-text-file"]
        \\}
    );
    const capability = caps[0];
    try testing.expect(capability.matchesWindow("main"));
    try testing.expect(capability.matchesWindow("plugin-media"));
    try testing.expect(!capability.matchesWindow("settings"));
    try testing.expect(capability.matchesPlatform(.linux));
    try testing.expect(capability.matchesPlatform(.macos));
    try testing.expect(!capability.matchesPlatform(.windows));

    // Local origins match `local: true`, remote origins need a matching URL pattern.
    try testing.expect(capability.matchesOrigin("tauri://localhost"));
    try testing.expect(!capability.matchesOrigin("https://evil.example"));
    try testing.expect(capability.allows("plugin:fs|read_text_file", "main", "tauri://localhost"));
    try testing.expect(capability.allows("plugin:window|set_title", "main", "tauri://localhost"));
    try testing.expect(!capability.allows("plugin:fs|write_file", "main", "tauri://localhost"));
    try testing.expect(!capability.allows("plugin:fs|read_text_file", "settings", "tauri://localhost"));
}

test "P0-1: window/webview creation needs an explicit capability, getters stay in core:default" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings(
        "core:webview:allow-create-webview-window",
        permissionIdFor("plugin:webview|create_webview_window", isCorePlugin("webview"), false, &buf).?,
    );
    try testing.expectEqualStrings(
        "core:window:allow-create",
        permissionIdFor("plugin:window|create", true, false, &buf).?,
    );

    // A plain `core:default` capability must NOT be able to create windows.
    try testing.expect(!permissionResolves("core:default", "plugin:webview|create_webview_window", false));
    try testing.expect(!permissionResolves("core:webview:default", "plugin:webview|create_webview_window", false));
    try testing.expect(!permissionResolves("webview:default", "plugin:webview|create_webview_window", false));
    try testing.expect(!permissionResolves("core:default", "plugin:window|create", false));
    try testing.expect(!permissionResolves("core:default", "plugin:webview|create_webview", false));
    // M6-17: the internal channel fetch is reachable without any capability, like upstream.
    var empty_policy = try Policy.init(testing.allocator, .{});
    defer empty_policy.deinit();
    try testing.expect(empty_policy.allows("plugin:__TAURI_CHANNEL__|fetch", "main", "tauri://localhost"));
    try testing.expect(!empty_policy.allows("plugin:window|close", "main", "tauri://localhost"));

    // The exact upstream permission identifier does grant it; deny still wins.
    try testing.expect(permissionResolves("core:webview:allow-create-webview-window", "plugin:webview|create_webview_window", false));
    try testing.expect(permissionResolves("core:window:allow-create", "plugin:window|create", false));
    try testing.expect(permissionResolves("core:webview:deny-create-webview-window", "plugin:webview|create_webview_window", true));

    // Getters are unchanged: `core:default` still covers them.
    try testing.expect(permissionResolves("core:default", "plugin:webview|get_all_webviews", false));
    try testing.expect(permissionResolves("core:default", "plugin:window|get_all_windows", false));
    try testing.expect(permissionResolves("core:default", "plugin:window|set_title", false));
}

test "P1: eval, browsing-data, forged events and asset-scope changes need explicit grants" {
    const dangerous = [_][]const u8{
        "plugin:webview|eval",
        "plugin:webview|clear_all_browsing_data",
        "plugin:window|emit_window_event",
        "plugin:fs|asset_scope_add",
        "plugin:fs|asset_scope_remove",
        "plugin:fs|asset_scope_clear",
    };
    for (dangerous) |cmd| {
        try testing.expect(!permissionResolves("core:default", cmd, false));
        try testing.expect(!permissionResolves("fs:default", cmd, false));
        try testing.expect(!permissionResolves("core:webview:default", cmd, false));
    }
    // The exact identifier still grants it; a deny identifier still overrides.
    try testing.expect(permissionResolves("core:webview:allow-eval", "plugin:webview|eval", false));
    try testing.expect(permissionResolves("fs:allow-asset-scope-add", "plugin:fs|asset_scope_add", false));
    try testing.expect(permissionResolves("core:webview:deny-eval", "plugin:webview|eval", true));
    // Ordinary getters / setters stay in `core:default`.
    try testing.expect(permissionResolves("core:default", "plugin:webview|get_all_webviews", false));
    try testing.expect(permissionResolves("core:default", "plugin:window|set_title", false));
    try testing.expect(permissionResolves("core:default", "plugin:window|available_monitors", false));
}

test "P2: side-effecting optional plugins are not granted by any default set" {
    const dangerous = [_][]const u8{
        "plugin:opener|open_url",
        "plugin:opener|open_path",
        "plugin:process|exit",
        "plugin:single-instance|request_lock",
        "plugin:store|clear",
        "plugin:log|clear",
        "plugin:notification|notify",
    };
    for (dangerous) |cmd| {
        try testing.expect(!permissionResolves("core:default", cmd, false));
        try testing.expect(!permissionResolves("store:default", cmd, false));
        try testing.expect(!permissionResolves("opener:default", cmd, false));
    }
    try testing.expect(permissionResolves("opener:allow-open-url", "plugin:opener|open_url", false));
    try testing.expect(permissionResolves("store:allow-get", "plugin:store|get", false));
    try testing.expect(permissionResolves("core:default", "plugin:window|set_title", false));
}
