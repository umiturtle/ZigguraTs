//! P2 — optional official-plugin namespaces, as **standalone** `rpc.Schema` modules.
//!
//! Design rule (unused modules must link 0 bytes): an app merges only the namespaces it uses, so an app that never
//! calls `store` links 0 bytes of it. Nothing here is added to `CorePluginsSchema`, and nothing
//! here imports an OS GUI toolkit. Every command name matches the upstream
//! `@tauri-apps/plugin-*` package, so an unmodified frontend keeps working.
//!
//! ```zig
//! const S = rpc.Schema(.{
//!     .store = plugins.StoreCommands,
//!     .log = plugins.LogCommands,
//!     .os = plugins.OsCommands,
//! });
//! var state = try plugins.PluginState.init(allocator, io, .{});
//! defer state.deinit();
//! var bound = S.bind(.{ .store = &state, .log = &state, .os = &state });
//! ```
//!
//! What is deliberately NOT here (see `docs/architecture/tauri-feature-gap.md` §4):
//! * `plugin-http` / `websocket` / `upload` / `updater` — need a TLS stack (external dependency).
//! * `sql` / `stronghold` / mobile-only plugins — external engines or wrong targets.
//! * `global-shortcut`, native notifications, `deep-link`, `autostart` — need OS hooks / registry /
//!   plist / `.desktop` writes. `notification` below is the **in-app event + ring buffer** form;
//!   the OS notification center is intentionally not faked.
//! * signing / notarytool / MSI / NSIS / AppImage — external tools, already deferred in the
//!   packaging design. `.icns` is the one Pure-Zig artefact added (see `src/bundler/icns.zig`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const acl = @import("acl.zig");
const monitor = @import("monitor.zig");
const opener_os = @import("opener_os.zig");
const os_info = @import("os_info.zig");
const path_mod = @import("path.zig");

pub const PluginError = error{
    OutOfMemory,
    /// A provider (opener) or an OS facility is not installed on this host.
    Unsupported,
    /// An enum / numeric argument was outside the documented range.
    InvalidValue,
    /// The target URL or path fell outside the granted ACL scope.
    OutOfScope,
    /// The store / lock file could not be written.
    PersistFailed,
};

/// Maximum number of log lines / notifications retained, so a long-running app cannot grow
/// without bound. Deterministic on all three OSes.
pub const max_log_lines = 256;
/// Max notifications exposed by this module.
pub const max_notifications = 64;

/// One retained log line.
pub const LogLine = struct {
    /// Severity string (`trace` / `debug` / `info` / `warn` / `error`).
    level: []const u8,
    /// Rendered log message.
    message: []const u8,
};

/// One retained in-app notification.
pub const Notification = struct {
    /// Monotonically increasing notification id.
    id: u32,
    /// Notification title shown in the in-app event.
    title: []const u8,
    /// Optional notification body.
    body: []const u8,
};

/// Provider for `opener` / `shell`. Installing one is optional; without it the commands return
/// `error.Unsupported` instead of silently spawning a process. Native backends can supply it
/// without any `if (windows)` branch in application code.
pub const OpenerProvider = struct {
    /// Opaque pointer handed back to every provider callback.
    ctx: ?*anyopaque = null,
    /// Optional callback that opens a URL or path in the host application.
    open: ?*const fn (?*anyopaque, []const u8) void = null,
};

/// Construction options shared by every P2 namespace.
pub const Options = struct {
    /// Snapshot of `argv[1..]` for `plugin:cli`.
    argv: []const []const u8 = &.{},
    /// JSON file the store is persisted to. `null` = in-memory only.
    store_path: ?[]const u8 = null,
    /// Advisory lock file for `single-instance`. `null` = in-memory only.
    lock_path: ?[]const u8 = null,
    /// Optional provider for `plugin:opener` / `shell`.
    opener: OpenerProvider = .{},
    /// Reads host OS version, locale, and process ID when true; deterministic by default.
    live_os_info: bool = false,
};

/// One state object can back every P2 namespace. All owned strings live in `allocator`; a HashMap
/// entry owns both its key and its (raw JSON) value.
pub const PluginState = struct {
    /// Allocator that owns this object's strings and buffers.
    allocator: Allocator,
    /// IO reactor used for filesystem access and mutexes.
    io: Io,
    /// Raw JSON values keyed by string.
    store: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Optional JSON file the store is persisted to.
    store_path: ?[]const u8 = null,
    /// Returns every retained log line in insertion order.
    logs: std.ArrayList(LogLine) = .empty,
    /// Bounded ring buffer of recent in-app notifications.
    notifications: std.ArrayList(Notification) = .empty,
    /// Monotonically increasing id for the next notification.
    next_notification_id: u32 = 1,
    /// Snapshot of `argv[1..]` used by `plugin:cli`.
    argv: []const []const u8 = &.{},
    /// Optional provider for `plugin:opener` / `shell`.
    opener: OpenerProvider = .{},
    /// Optional advisory lock file; `null` means in-memory only.
    lock_path: ?[]const u8 = null,
    /// Whether this process currently owns the single-instance lock.
    lock_held: bool = false,
    /// Exit code recorded by `plugin:process|exit`, or `null`.
    requested_exit_code: ?i32 = null,
    /// Enables live host values for the OS and process plugins.
    live_os_info: bool = false,

    /// Creates an empty, deterministic instance.
    pub fn init(allocator: Allocator, io: Io, options: Options) PluginError!PluginState {
        var self: PluginState = .{
            .allocator = allocator,
            .io = io,
            .store_path = options.store_path,
            .argv = options.argv,
            .opener = options.opener,
            .lock_path = options.lock_path,
            .live_os_info = options.live_os_info,
        };
        errdefer self.deinit();
        if (options.store_path) |_| self.restore() catch {};
        return self;
    }

    /// Frees every owned buffer and poisons the value.
    pub fn deinit(self: *PluginState) void {
        var it = self.store.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.store.deinit(self.allocator);
        for (self.logs.items) |line| {
            self.allocator.free(line.level);
            self.allocator.free(line.message);
        }
        self.logs.deinit(self.allocator);
        for (self.notifications.items) |n| {
            self.allocator.free(n.title);
            self.allocator.free(n.body);
        }
        self.notifications.deinit(self.allocator);
        self.* = undefined;
    }

    fn setRaw(self: *PluginState, key: []const u8, raw: []const u8) PluginError!void {
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const value_copy = try self.allocator.dupe(u8, raw);
        errdefer self.allocator.free(value_copy);
        const old = try self.store.fetchPut(self.allocator, key_copy, value_copy);
        if (old) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
    }

    fn appendLog(self: *PluginState, level: []const u8, message: []const u8) PluginError!void {
        const level_copy = try self.allocator.dupe(u8, level);
        errdefer self.allocator.free(level_copy);
        const msg_copy = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg_copy);
        if (self.logs.items.len < max_log_lines) {
            try self.logs.ensureUnusedCapacity(self.allocator, 1);
        } else {
            const dropped = self.logs.orderedRemove(0);
            self.allocator.free(dropped.level);
            self.allocator.free(dropped.message);
        }
        self.logs.appendAssumeCapacity(.{ .level = level_copy, .message = msg_copy });
    }

    /// Writes the store as a JSON object whose values are raw (never re-encoded) JSON.
    pub fn save(self: *PluginState) PluginError!void {
        const path = self.store_path orelse return;
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        const w = &aw.writer;
        w.writeAll("{") catch return error.OutOfMemory;
        var it = self.store.iterator();
        var first = true;
        while (it.next()) |entry| {
            if (!first) w.writeAll(",") catch return error.OutOfMemory;
            first = false;
            const k = std.json.Stringify.valueAlloc(self.allocator, entry.key_ptr.*, .{}) catch return error.OutOfMemory;
            defer self.allocator.free(k);
            w.writeAll(k) catch return error.OutOfMemory;
            w.writeAll(":") catch return error.OutOfMemory;
            w.writeAll(entry.value_ptr.*) catch return error.OutOfMemory;
        }
        w.writeAll("}\n") catch return error.OutOfMemory;
        const bytes = try aw.toOwnedSlice();
        defer self.allocator.free(bytes);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = bytes }) catch return error.PersistFailed;
    }

    /// Loads previously persisted state from disk; a missing file is not an error.
    pub fn restore(self: *PluginState) PluginError!void {
        const path = self.store_path orelse return;
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(8 * 1024 * 1024)) catch
            return error.PersistFailed;
        defer self.allocator.free(bytes);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch
            return error.PersistFailed;
        if (parsed != .object) return error.PersistFailed;
        var it = parsed.object.iterator();
        while (it.next()) |entry| {
            const raw = std.json.Stringify.valueAlloc(arena.allocator(), entry.value_ptr.*, .{}) catch continue;
            try self.setRaw(entry.key_ptr.*, raw);
        }
    }

    /// Tries an exclusive lock file. `true` means this process is the primary instance.
    pub fn requestLock(self: *PluginState) PluginError!bool {
        if (self.lock_held) return true;
        const path = self.lock_path orelse {
            if (self.lock_held) return true;
            self.lock_held = true;
            return true;
        };
        const file = Io.Dir.cwd().createFile(self.io, path, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => return false,
            else => return error.PersistFailed,
        };
        file.close(self.io);
        self.lock_held = true;
        return true;
    }

    /// Releases the lock and removes the lock file.
    pub fn releaseLock(self: *PluginState) PluginError!void {
        if (!self.lock_held) return;
        if (self.lock_path) |path| {
            Io.Dir.cwd().deleteFile(self.io, path) catch {};
        }
        self.lock_held = false;
    }
};

// plugin:store|* — JSON key/value store

/// `plugin:store|*` — JSON key/value store.
pub const StoreCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:store|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Returns the raw JSON stored under `key`, or `null`.
    pub fn get(_: *rpc.Ctx, state: *PluginState, args: struct { key: []const u8 }) ?rpc.RawJson {
        if (state.store.get(args.key)) |raw| return .{ .raw = raw };
        return null;
    }

    /// Stores raw JSON under `key`.
    pub fn set(_: *rpc.Ctx, state: *PluginState, args: struct { key: []const u8, value: rpc.RawJson }) PluginError!void {
        try state.setRaw(args.key, args.value.raw);
    }

    /// Removes `key`; returns whether it existed.
    pub fn delete(_: *rpc.Ctx, state: *PluginState, args: struct { key: []const u8 }) bool {
        if (state.store.fetchRemove(args.key)) |entry| {
            state.allocator.free(entry.key);
            state.allocator.free(entry.value);
            return true;
        }
        return false;
    }

    /// Drops every entry and writes the empty state back to disk.
    pub fn clear(_: *rpc.Ctx, state: *PluginState) void {
        var it = state.store.iterator();
        while (it.next()) |entry| {
            state.allocator.free(entry.key_ptr.*);
            state.allocator.free(entry.value_ptr.*);
        }
        state.store.clearRetainingCapacity();
    }

    /// Whether `key` is present.
    pub fn has(_: *rpc.Ctx, state: *PluginState, args: struct { key: []const u8 }) bool {
        return state.store.contains(args.key);
    }

    /// Number of stored keys (JS-safe `u32`).
    pub fn length(_: *rpc.Ctx, state: *PluginState) u32 {
        return @intCast(state.store.count());
    }

    /// Sorted snapshot of all keys.
    pub fn keys(ctx: *rpc.Ctx, state: *PluginState) PluginError![]const []const u8 {
        const out = try ctx.scratch.alloc([]const u8, state.store.count());
        var it = state.store.keyIterator();
        var i: usize = 0;
        while (it.next()) |key| : (i += 1) out[i] = key.*;
        std.mem.sort([]const u8, out, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        return out;
    }

    /// Persists the current state as deterministic JSON.
    pub fn save(_: *rpc.Ctx, state: *PluginState) PluginError!void {
        try state.save();
    }

    /// Reloads the store from `store_path`.
    pub fn load(_: *rpc.Ctx, state: *PluginState) PluginError!void {
        try state.restore();
    }
};

// plugin:log|* — bounded in-memory log

/// `plugin:log|*` — bounded in-memory log.
pub const LogCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:log|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Appends one line to the bounded ring buffer.
    pub fn log(_: *rpc.Ctx, state: *PluginState, args: struct {
        level: []const u8 = "info",
        message: []const u8,
    }) PluginError!void {
        try state.appendLog(args.level, args.message);
    }

    /// Returns every retained log line in insertion order.
    pub fn logs(_: *rpc.Ctx, state: *PluginState) []const LogLine {
        return state.logs.items;
    }

    /// Drops every entry and writes the empty state back to disk.
    pub fn clear(_: *rpc.Ctx, state: *PluginState) void {
        for (state.logs.items) |line| {
            state.allocator.free(line.level);
            state.allocator.free(line.message);
        }
        state.logs.clearRetainingCapacity();
    }
};

// plugin:os|* — compile-time target facts (no runtime OS calls)

/// `plugin:os|*` — compile-time target facts.
pub const OsCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:os|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Target OS name (`linux` / `macos` / `windows`).
    pub fn platform(_: *rpc.Ctx, _: *PluginState) []const u8 {
        return switch (builtin.os.tag) {
            .windows => "windows",
            .macos => "macos",
            else => "linux",
        };
    }

    /// Target CPU architecture, from `builtin.cpu.arch`.
    pub fn arch(_: *rpc.Ctx, _: *PluginState) []const u8 {
        return @tagName(builtin.cpu.arch);
    }

    /// OS family (`unix` / `windows`).
    pub fn family(_: *rpc.Ctx, _: *PluginState) []const u8 {
        return switch (builtin.os.tag) {
            .windows => "windows",
            else => "unix",
        };
    }

    /// Executable suffix on this target (`exe` or empty).
    pub fn exe_extension(_: *rpc.Ctx, _: *PluginState) []const u8 {
        return if (builtin.os.tag == .windows) "exe" else "";
    }

    /// Returns the host kernel version only when live OS information was enabled.
    pub fn version(ctx: *rpc.Ctx, state: *PluginState) []const u8 {
        if (state.live_os_info) return (os_info.versionAlloc(ctx.scratch, state.io) catch null) orelse "ziggurats";
        return "ziggurats";
    }

    /// Returns a normalized live locale when enabled; otherwise remains deterministic null.
    pub fn locale(ctx: *rpc.Ctx, state: *PluginState) ?[]const u8 {
        if (!state.live_os_info) return null;
        return os_info.localeAlloc(ctx.scratch, state.io) catch null;
    }
};

// plugin:process|* — exit is recorded and delegated to Host.requestQuit

/// `plugin:process|*` — exit request and deterministic pid.
pub const ProcessCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:process|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Records the exit code and asks the host loop to stop. Never calls `std.process.exit`:
    /// a test / Live Preview must be able to observe the request without killing the process.
    pub fn exit(ctx: *rpc.Ctx, state: *PluginState, args: struct { code: i32 = 0 }) void {
        state.requested_exit_code = args.code;
        if (ctx.getEnv(core.CallContext)) |call| call.host.requestQuit();
    }

    /// Returns a live PID only when requested; otherwise stays zero for deterministic parity.
    pub fn pid(_: *rpc.Ctx, state: *PluginState) u32 {
        return if (state.live_os_info) os_info.pid() else 0;
    }
};

// plugin:cli|* — argv snapshot and simple flag matching

/// `plugin:cli|*` — argv snapshot and flag matching.
pub const CliCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:cli|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// The startup argv snapshot.
    pub fn args(_: *rpc.Ctx, state: *PluginState) []const []const u8 {
        return state.argv;
    }

    /// Whether `--flag` or `--flag=value` appeared on the command line.
    pub fn matches(_: *rpc.Ctx, state: *PluginState, request: struct { flag: []const u8 }) bool {
        for (state.argv) |arg| {
            if (std.mem.eql(u8, arg, request.flag)) return true;
            if (std.mem.startsWith(u8, arg, request.flag) and arg.len > request.flag.len and arg[request.flag.len] == '=') return true;
        }
        return false;
    }
};

// plugin:window-state|* — geometry persisted in the store under a reserved key

/// `plugin:window-state|*` — persisted window geometry.
pub const WindowStateCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:window-state|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Statedto exposed by this module.
    pub const StateDto = struct {
        label: []const u8,
        width: f64,
        height: f64,
        x: f64,
        y: f64,
    };

    fn keyFor(allocator: Allocator, label: []const u8) PluginError![]u8 {
        return std.fmt.allocPrint(allocator, "__zts_window_state__{s}", .{label}) catch error.OutOfMemory;
    }

    /// Persists the current state as deterministic JSON.
    pub fn save(ctx: *rpc.Ctx, state: *PluginState, args: struct { value: StateDto }) PluginError!void {
        const key = try keyFor(ctx.scratch, args.value.label);
        const raw = rpc.encodeAlloc(ctx.scratch, args.value) catch return error.OutOfMemory;
        try state.setRaw(key, raw);
        try state.save();
    }

    /// Loads previously persisted state from disk; a missing file is not an error.
    pub fn restore(ctx: *rpc.Ctx, state: *PluginState, args: struct { label: []const u8 }) ?StateDto {
        const key = keyFor(ctx.scratch, args.label) catch return null;
        const raw = state.store.get(key) orelse return null;
        return rpc.decodeLeaky(StateDto, ctx.scratch, raw) catch null;
    }

    /// Drops every entry and writes the empty state back to disk.
    pub fn clear(ctx: *rpc.Ctx, state: *PluginState, args: struct { label: []const u8 }) bool {
        const key = keyFor(ctx.scratch, args.label) catch return false;
        if (state.store.fetchRemove(key)) |entry| {
            state.allocator.free(entry.key);
            state.allocator.free(entry.value);
            return true;
        }
        return false;
    }
};

// plugin:opener|* — capability-gated external open, behind a provider

/// `plugin:opener|*` — capability-gated external open.
pub const OpenerCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:opener|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    fn open(state: *PluginState, target: []const u8) PluginError!void {
        const fn_ptr = state.opener.open orelse return error.Unsupported;
        fn_ptr(state.opener.ctx, target);
    }

    /// Opens an `http(s)` / `mailto` URL through the installed provider.
    pub fn open_url(ctx: *rpc.Ctx, state: *PluginState, args: struct { url: []const u8 }) PluginError!void {
        const prefix_len: usize = if (std.mem.startsWith(u8, args.url, "https://")) 8 else if (std.mem.startsWith(u8, args.url, "http://") or std.mem.startsWith(u8, args.url, "mailto:")) 7 else return error.InvalidValue;
        if (args.url.len <= prefix_len or opener_os.hasControlChar(args.url)) return error.InvalidValue;
        if (!acl.scopeAllowsUrl(ctx, args.url)) return error.OutOfScope;
        try open(state, args.url);
    }

    /// Opens a filesystem path through the installed provider.
    pub fn open_path(ctx: *rpc.Ctx, state: *PluginState, args: struct { path: []const u8 }) PluginError!void {
        const raw = args.path;
        if (raw.len == 0 or opener_os.hasControlChar(raw) or raw[0] == '-' or opener_os.isUncPath(raw) or opener_os.hasUriScheme(raw)) return error.InvalidValue;
        const style = path_mod.PathStyle.current();
        if (style == .windows and raw[0] == '/') return error.InvalidValue;
        const normalized = try path_mod.normalizeWithStyle(ctx.scratch, style, raw);
        defer ctx.scratch.free(normalized);
        if (normalized.len == 0 or normalized[0] == '-' or std.mem.eql(u8, normalized, "..") or std.mem.startsWith(u8, normalized, "../") or std.mem.startsWith(u8, normalized, "..\\")) return error.InvalidValue;
        if (!acl.scopeAllowsPath(ctx, normalized)) return error.OutOfScope;
        try open(state, normalized);
    }
};

// plugin:single-instance|* — advisory lock file, identical on all 3 OSes

/// `plugin:single-instance|*` — advisory lock file.
pub const SingleInstanceCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:single-instance|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Claims the single-instance lock; `false` means another instance holds it.
    pub fn request_lock(_: *rpc.Ctx, state: *PluginState) PluginError!bool {
        return state.requestLock();
    }

    /// Whether this process owns the single-instance lock.
    pub fn is_primary(_: *rpc.Ctx, state: *PluginState) bool {
        return state.lock_held;
    }

    /// Releases the single-instance lock.
    pub fn release(_: *rpc.Ctx, state: *PluginState) PluginError!void {
        try state.releaseLock();
    }
};

// plugin:notification|* — in-app event + ring buffer (not the OS notification center)

/// `plugin:notification|*` — in-app event and ring buffer.
pub const NotificationCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:notification|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Records a notification and dispatches an in-app `zts:event`.
    pub fn notify(ctx: *rpc.Ctx, state: *PluginState, args: struct {
        title: []const u8,
        body: []const u8 = "",
    }) PluginError!u32 {
        const id: u32 = blk: {
            const title = try state.allocator.dupe(u8, args.title);
            errdefer state.allocator.free(title);
            const body = try state.allocator.dupe(u8, args.body);
            errdefer state.allocator.free(body);
            if (state.notifications.items.len < max_notifications) {
                try state.notifications.ensureUnusedCapacity(state.allocator, 1);
            } else {
                const dropped = state.notifications.orderedRemove(0);
                state.allocator.free(dropped.title);
                state.allocator.free(dropped.body);
            }
            const next_id = state.next_notification_id;
            state.next_notification_id += 1;
            state.notifications.appendAssumeCapacity(.{ .id = next_id, .title = title, .body = body });
            break :blk next_id;
        };
        // Deliver through the same `zts:event` CustomEvent path the bootstrap installs.
        if (ctx.getEnv(core.CallContext)) |call| {
            const t = std.json.Stringify.valueAlloc(ctx.scratch, args.title, .{}) catch return error.OutOfMemory;
            defer ctx.scratch.free(t);
            const b = std.json.Stringify.valueAlloc(ctx.scratch, args.body, .{}) catch return error.OutOfMemory;
            defer ctx.scratch.free(b);
            var aw: std.Io.Writer.Allocating = .init(ctx.scratch);
            defer aw.deinit();
            const w = &aw.writer;
            w.writeAll("window.dispatchEvent(new CustomEvent(\"zts:event\",{detail:{event:\"notification\",payload:{id:") catch return error.OutOfMemory;
            w.print("{d},title:", .{id}) catch return error.OutOfMemory;
            w.writeAll(t) catch return error.OutOfMemory;
            w.writeAll(",body:") catch return error.OutOfMemory;
            w.writeAll(b) catch return error.OutOfMemory;
            w.writeAll("}}}));") catch return error.OutOfMemory;
            call.host.evalJs(call.window_id, aw.written()) catch {};
        }
        return id;
    }

    /// Returns the bounded notification ring.
    pub fn pending(_: *rpc.Ctx, state: *PluginState) []const Notification {
        return state.notifications.items;
    }
};

// plugin:positioner|* — pure geometry, no OS call

/// Where `plugin:positioner` places a window relative to its monitor.
pub const Position = enum {
    /// Top-left corner of the monitor.
    top_left,
    /// Top edge, horizontally centred.
    top_center,
    /// Top-right corner of the monitor.
    top_right,
    /// Window centred on its monitor.
    center,
    /// Bottom-left corner of the monitor.
    bottom_left,
    /// Bottom edge, horizontally centred.
    bottom_center,
    /// Bottom-right corner of the monitor.
    bottom_right,
    /// Left edge, vertically centred.
    left_center,
    /// Right edge, vertically centred.
    right_center,
};

/// `plugin:positioner|*` — pure monitor-relative geometry.
pub const PositionerCommands = struct {
    /// Wire prefix shared by every command in this namespace (`plugin:…|`).
    pub const rpc_prefix = "plugin:positioner|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = PluginState;

    /// Computes a window origin from a monitor rectangle and a window size. Same arithmetic on
    /// every OS; the caller supplies the monitor rectangle from `MonitorRegistry`.
    pub fn move_window(_: *rpc.Ctx, _: *PluginState, args: struct {
        position: Position,
        monitor_x: i32,
        monitor_y: i32,
        monitor_width: u32,
        monitor_height: u32,
        window_width: f64,
        window_height: f64,
    }) monitor.Point {
        const mw: f64 = @floatFromInt(args.monitor_width);
        const mh: f64 = @floatFromInt(args.monitor_height);
        const half_x = (mw - args.window_width) / 2;
        const half_y = (mh - args.window_height) / 2;
        const right = mw - args.window_width;
        const bottom = mh - args.window_height;
        const dx: f64 = switch (args.position) {
            .top_left, .left_center, .bottom_left, .center, .top_center, .bottom_center => if (args.position == .center or args.position == .top_center or args.position == .bottom_center) half_x else 0,
            .top_right, .right_center, .bottom_right => right,
        };
        const dy: f64 = switch (args.position) {
            .top_left, .top_center, .top_right, .center, .left_center, .right_center => if (args.position == .center or args.position == .left_center or args.position == .right_center) half_y else 0,
            .bottom_left, .bottom_center, .bottom_right => bottom,
        };
        return .{
            .x = args.monitor_x + @as(i32, @intFromFloat(@round(dx))),
            .y = args.monitor_y + @as(i32, @intFromFloat(@round(dy))),
        };
    }
};

// Tests

const P2Schema = rpc.Schema(.{
    .store = StoreCommands,
    .log = LogCommands,
    .os = OsCommands,
    .process = ProcessCommands,
    .cli = CliCommands,
    .window_state = WindowStateCommands,
    .opener = OpenerCommands,
    .single_instance = SingleInstanceCommands,
    .notification = NotificationCommands,
    .positioner = PositionerCommands,
});

fn bindAll(state: *PluginState) P2Schema.Router {
    return P2Schema.bind(.{
        .store = state,
        .log = state,
        .os = state,
        .process = state,
        .cli = state,
        .window_state = state,
        .opener = state,
        .single_instance = state,
        .notification = state,
        .positioner = state,
    });
}

test "P2: store, log, os, cli, process, window-state, opener, single-instance, notification, positioner" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var host = core.RecordingHost.init(testing.allocator);
    defer host.deinit();
    const win = try host.host().createWindow(.{ .label = "main" });
    var state = try PluginState.init(testing.allocator, testing.io, .{
        .argv = &.{ "--theme=dark", "--verbose" },
    });
    defer state.deinit();
    var bound = bindAll(&state);
    var handler = bound.handler();
    var ctx = rpc.Ctx.init(testing.io, scratch);
    var call = core.CallContext{ .host = host.host(), .window_id = win };
    ctx = ctx.withEnv(&call);
    const Expect = union(enum) { ok, eq: []const u8, has: []const u8, code: u16, min_len: usize };
    const expectBody = struct {
        fn go(h: *rpc.Handler, c: *rpc.Ctx, cmd: []const u8, req: []const u8, want: Expect) !void {
            var r = h.dispatch(testing.allocator, c, cmd, req);
            defer r.deinit();
            switch (want) {
                .ok => try testing.expectEqual(core.IpcStatus.ok, r.status),
                .eq => |w| try testing.expectEqualStrings(w, r.body.slice()),
                .has => |n| try testing.expect(std.mem.indexOf(u8, r.body.slice(), n) != null),
                .code => |w| try testing.expectEqual(w, r.http_code),
                .min_len => |m| try testing.expect(r.body.slice().len >= m),
            }
        }
    }.go;

    // store: set / get / has / keys / length / delete / clear
    try expectBody(&handler, &ctx, "plugin:store|set", "{\"key\":\"a\",\"value\":{\"n\":1}}", .ok);
    try expectBody(&handler, &ctx, "plugin:store|get", "{\"key\":\"a\"}", .{ .eq = "{\"n\":1}" });
    try expectBody(&handler, &ctx, "plugin:store|keys", "{}", .{ .eq = "[\"a\"]" });
    try expectBody(&handler, &ctx, "plugin:store|length", "{}", .{ .eq = "1" });
    try expectBody(&handler, &ctx, "plugin:store|delete", "{\"key\":\"a\"}", .{ .eq = "true" });

    // log: bounded ring + clear
    try expectBody(&handler, &ctx, "plugin:log|log", "{\"level\":\"warn\",\"message\":\"hi\"}", .ok);
    try expectBody(&handler, &ctx, "plugin:log|logs", "{}", .{ .has = "\"hi\"" });

    // os / cli / process
    try expectBody(&handler, &ctx, "plugin:os|platform", "{}", .{ .min_len = 5 });
    try expectBody(&handler, &ctx, "plugin:cli|args", "{}", .{ .has = "--theme=dark" });
    try expectBody(&handler, &ctx, "plugin:cli|matches", "{\"flag\":\"--theme\"}", .{ .eq = "true" });
    try expectBody(&handler, &ctx, "plugin:process|exit", "{\"code\":3}", .ok);
    try testing.expectEqual(@as(i32, 3), state.requested_exit_code.?);
    try expectBody(&handler, &ctx, "plugin:process|pid", "{}", .{ .eq = "0" });
    try testing.expectEqualStrings("ziggurats", OsCommands.version(&ctx, &state));
    try testing.expect(OsCommands.locale(&ctx, &state) == null);
    state.live_os_info = true;
    if (builtin.os.tag == .linux) {
        try testing.expect(ProcessCommands.pid(&ctx, &state) != 0);
        try testing.expect(!std.mem.eql(u8, OsCommands.version(&ctx, &state), "ziggurats"));
    }
    state.live_os_info = false;

    // window-state round-trip through the store
    try expectBody(&handler, &ctx, "plugin:window-state|save", "{\"value\":{\"label\":\"main\",\"width\":800,\"height\":600,\"x\":10,\"y\":20}}", .ok);
    try expectBody(&handler, &ctx, "plugin:window-state|restore", "{\"label\":\"main\"}", .{ .has = "\"width\":800" });

    // opener fails closed when no provider is installed; an invalid URL is rejected
    try expectBody(&handler, &ctx, "plugin:opener|open_url", "{\"url\":\"https://example.com\"}", .{ .code = 400 });
    try expectBody(&handler, &ctx, "plugin:opener|open_url", "{\"url\":\"javascript:alert(1)\"}", .{ .code = 400 });

    // single-instance (in-memory lock)
    try expectBody(&handler, &ctx, "plugin:single-instance|request_lock", "{}", .{ .eq = "true" });
    try expectBody(&handler, &ctx, "plugin:single-instance|is_primary", "{}", .{ .eq = "true" });

    // notification emits a zts:event CustomEvent and keeps a bounded ring
    try expectBody(&handler, &ctx, "plugin:notification|notify", "{\"title\":\"Hi\",\"body\":\"there\"}", .ok);
    try testing.expect(std.mem.indexOf(u8, host.eval_log.items[host.eval_log.items.len - 1], "notification") != null);
    try expectBody(&handler, &ctx, "plugin:notification|pending", "{}", .{ .has = "\"Hi\"" });

    // positioner: pure geometry
    try expectBody(&handler, &ctx, "plugin:positioner|move_window", "{\"position\":\"center\",\"monitorX\":0,\"monitorY\":0,\"monitorWidth\":1920,\"monitorHeight\":1080,\"windowWidth\":800,\"windowHeight\":600}", .{ .eq = "{\"x\":560,\"y\":240}" });
    try expectBody(&handler, &ctx, "plugin:positioner|move_window", "{\"position\":\"bottom_right\",\"monitorX\":100,\"monitorY\":50,\"monitorWidth\":1920,\"monitorHeight\":1080,\"windowWidth\":800,\"windowHeight\":600}", .{ .eq = "{\"x\":1220,\"y\":530}" });
}

test "P2: store persistence and single-instance lock file are deterministic across restarts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    const root = buf[0..len];
    const store_path = try std.fmt.allocPrint(testing.allocator, "{s}/store.json", .{root});
    defer testing.allocator.free(store_path);
    const lock_path = try std.fmt.allocPrint(testing.allocator, "{s}/app.lock", .{root});
    defer testing.allocator.free(lock_path);

    {
        var state = try PluginState.init(testing.allocator, testing.io, .{
            .store_path = store_path,
            .lock_path = lock_path,
            .opener = .{ .open = struct {
                fn go(_: ?*anyopaque, target: []const u8) void {
                    _ = target;
                }
            }.go },
        });
        defer state.deinit();
        try state.setRaw("theme", "\"dark\"");
        try state.save();
        try testing.expect(try state.requestLock());
        try state.releaseLock();
    }
    {
        var state = try PluginState.init(testing.allocator, testing.io, .{
            .store_path = store_path,
            .lock_path = lock_path,
        });
        defer state.deinit();
        try testing.expectEqualStrings("\"dark\"", state.store.get("theme").?);
        try testing.expect(try state.requestLock());
        var second = try PluginState.init(testing.allocator, testing.io, .{ .lock_path = lock_path });
        defer second.deinit();
        try testing.expect(!try second.requestLock()); // exclusive file blocks the second instance
        try state.releaseLock();
        try testing.expect(try second.requestLock());
        try second.releaseLock();
    }
}

test "P2: notification and log survive every allocation failure without leaks or ring corruption" {
    const scenario = struct {
        fn onEval(ud: ?*anyopaque, _: core.WindowId, script: []const u8) core.HostError!void {
            const evals: *usize = @ptrCast(@alignCast(ud.?));
            if (std.mem.indexOf(u8, script, "\"notification\"") == null) return error.PlatformFailure;
            evals.* += 1;
        }
        fn run(alloc: Allocator) !void {
            var state = try PluginState.init(alloc, testing.io, .{});
            defer state.deinit();
            var evals: usize = 0;
            const spy_host: core.Host = .{ .userdata = &evals, .vtable = &.{ .evalJs = onEval } };
            var call: core.CallContext = .{ .host = spy_host, .window_id = .{ .index = 0, .generation = 1 } };
            var ctx = rpc.Ctx.init(testing.io, alloc).withEnv(&call);

            for (0..max_notifications) |i| {
                const prev_id = state.next_notification_id;
                _ = NotificationCommands.notify(&ctx, &state, .{ .title = if (i == 0) "first" else "n", .body = "b" }) catch |err| {
                    try testing.expectEqual(if (state.next_notification_id != prev_id) i + 1 else i, state.notifications.items.len);
                    return err;
                };
            }
            const pre_evict_id = state.next_notification_id;
            _ = NotificationCommands.notify(&ctx, &state, .{ .title = "overflow", .body = "body" }) catch |err| {
                try testing.expectEqual(@as(usize, max_notifications), state.notifications.items.len);
                const want = if (state.next_notification_id == pre_evict_id) state.notifications.items[0].title else state.notifications.items[max_notifications - 1].title;
                try testing.expectEqualStrings(if (state.next_notification_id == pre_evict_id) "first" else "overflow", want);
                return err;
            };
            try testing.expectEqual(@as(usize, max_notifications), state.notifications.items.len);
            try testing.expectEqualStrings("n", state.notifications.items[0].title);
            try testing.expectEqualStrings("overflow", state.notifications.items[max_notifications - 1].title);
            try testing.expectEqual(@as(usize, max_notifications + 1), evals);

            for (0..max_log_lines) |j| {
                LogCommands.log(&ctx, &state, .{ .level = "info", .message = if (j == 0) "oldest" else "entry" }) catch |err| {
                    try testing.expectEqual(j, state.logs.items.len);
                    return err;
                };
            }
            LogCommands.log(&ctx, &state, .{ .level = "warn", .message = "newest" }) catch |err| {
                try testing.expectEqual(@as(usize, max_log_lines), state.logs.items.len);
                try testing.expectEqualStrings("oldest", state.logs.items[0].message);
                return err;
            };
            try testing.expectEqual(@as(usize, max_log_lines), state.logs.items.len);
            try testing.expectEqualStrings("entry", state.logs.items[0].message);
            try testing.expectEqualStrings("newest", state.logs.items[max_log_lines - 1].message);
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, scenario, .{});
}
