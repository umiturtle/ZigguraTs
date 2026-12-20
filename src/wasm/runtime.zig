//! Generic Isomorphic Wasm Application Container & C ABI Exporter (`src/wasm/runtime.zig`).
//!
//! Turns ANY ziggurats application (`rpc.Schema` + `tauri.CorePluginStates` + user state) into a
//! standalone `wasm32-freestanding` `.wasm` binary with a single `comptime` declaration:
//!
//! ```zig
//! pub const wasm_exports = zts_wasm.exportApp(MyWasmSpec);
//! ```
//!
//! And equally allows instantiating `Instance(MyWasmSpec)` in native unit tests (`std.testing.allocator`)
//! to verify zero-leak lifecycles at 0ms speed!

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const tauri = @import("zts_tauri");

const host_mod = @import("host.zig");
const io_stub = @import("io_stub.zig");

/// How the JS side should decode a response body: JSON, raw bytes, or text. Encoded as a `u32`
/// across the WASM boundary (`0`/`1`/`2`), inferred from the `Content-Type` the handler set.
pub const ResponseKind = enum(u32) {
    /// Object/array payload, serialized as JSON.
    json = 0,
    /// Raw bytes.
    binary = 1,
    /// A plain string.
    text = 2,
};

fn responseKindOf(resp: *const foundation.OutgoingResponse) ResponseKind {
    const ct = resp.content_type;
    if (std.mem.startsWith(u8, ct, "application/octet-stream")) return .binary;
    if (std.mem.startsWith(u8, ct, "application/json")) return .json;
    return .text;
}

/// Validates that a pointer/length pair across the C/Wasm ABI represents a non-null,
/// non-overflowing byte span within `std.math.maxInt(isize)`. Zero-length spans are valid.
pub fn validateAbiSpan(ptr_addr: usize, len: usize) bool {
    if (len == 0) return true;
    if (ptr_addr == 0) return false;
    if (len > std.math.maxInt(isize)) return false;
    _ = std.math.add(usize, ptr_addr, len) catch return false;
    return true;
}

fn safeConstSlice(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return "";
    const p = ptr orelse return null;
    if (!validateAbiSpan(@intFromPtr(p), len)) return null;
    return p[0..len];
}

/// Normalizes a caller origin string, rejecting `"null"`, oversized values (>2048 bytes),
/// and any whitespace or control characters (`<= 0x20` or `0x7f`) by returning `""`.
pub fn normalizeOrigin(raw: []const u8) []const u8 {
    if (raw.len == 0 or raw.len > 2048) return "";
    if (std.mem.eql(u8, raw, "null")) return "";
    for (raw) |c| {
        if (c <= 0x20 or c == 0x7f) return "";
    }
    return raw;
}

/// Instantiates a heap-pinned isomorphic runtime housing `WasmHost`, `tauri.CorePluginStates`,
/// and user-defined state & `rpc.Schema` bindings.
///
/// Expected `Spec` declarations:
/// - `pub const UserSchema = rpc.Schema(...);`
/// - `pub const UserState: type;`
/// - `pub const app_config: tauri.AppConfig;`
/// - `pub const path_config: tauri.PathState;`
/// - `pub const main_window: core.WindowSpec;`
/// - `pub fn initUserState(allocator: Allocator, plugins: *tauri.CorePluginStates, host: *host_mod.WasmHost) Allocator.Error!UserState`
/// - `pub fn deinitUserState(state: *UserState) void`
/// - `pub fn bindAll(comptime FullSchema: type, user_state: *UserState, plugins: *tauri.CorePluginStates) FullSchema.Router`
pub fn Instance(comptime Spec: type) type {
    const MergedSchema = tauri.withCorePlugins(Spec.UserSchema);

    return struct {
        const Self = @This();
        pub const FullSchema = MergedSchema;

        allocator: Allocator,
        wasm_host: host_mod.WasmHost,
        plugins: *tauri.CorePluginStates,
        scratch_arena: std.heap.ArenaAllocator,
        user_state: Spec.UserState,
        /// Pinned router storage — `bound.handler()` points directly into this struct.
        bound: MergedSchema.Router,
        main_win_id: core.WindowId,
        origin: ?[]u8 = null,
        in_flight: bool = false,
        pending_destroy: bool = false,
        last_response: foundation.OutgoingResponse = .{
            .status = .ok,
            .content_type = "application/json",
            .body = foundation.OwnedBytes.static("null"),
        },

        pub fn create(allocator: Allocator) !*Self {
            const io = io_stub.wasmIo();
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const plugins = try tauri.CorePluginStates.create(
                allocator,
                io,
                Spec.app_config,
                Spec.path_config,
            );
            errdefer plugins.destroy();

            self.* = .{
                .allocator = allocator,
                .wasm_host = host_mod.WasmHost.init(allocator),
                .plugins = plugins,
                .scratch_arena = std.heap.ArenaAllocator.init(allocator),
                .user_state = undefined,
                .bound = undefined,
                .main_win_id = .invalid,
            };
            errdefer self.wasm_host.deinit();
            errdefer self.scratch_arena.deinit();

            self.user_state = try Spec.initUserState(allocator, self.plugins, &self.wasm_host);
            errdefer Spec.deinitUserState(&self.user_state);

            self.bound = Spec.bindAll(MergedSchema, &self.user_state, self.plugins);

            const wid = try self.wasm_host.host().createWindow(Spec.main_window);
            try self.plugins.windows.registerWindow(wid, Spec.main_window);
            self.main_win_id = wid;

            return self;
        }

        pub fn destroy(self: *Self) void {
            const alloc = self.allocator;
            if (self.origin) |orig| alloc.free(orig);
            self.last_response.body.deinit();
            self.scratch_arena.deinit();
            Spec.deinitUserState(&self.user_state);
            self.plugins.destroy();
            self.wasm_host.deinit();
            alloc.destroy(self);
        }

        /// Sets the instance's default origin after normalization; rejects re-entrant mutation.
        pub fn setOrigin(self: *Self, raw_origin: []const u8) error{ OutOfMemory, ReentrantInvoke }!void {
            if (self.in_flight) return error.ReentrantInvoke;
            const normalized = normalizeOrigin(raw_origin);
            if (normalized.len == 0) {
                if (self.origin) |old| self.allocator.free(old);
                self.origin = null;
                return;
            }
            const copy = try self.allocator.dupe(u8, normalized);
            if (self.origin) |old| self.allocator.free(old);
            self.origin = copy;
        }

        /// Returns the configured normalized origin, or `""` when unset.
        pub fn currentOrigin(self: *const Self) []const u8 {
            return self.origin orelse "";
        }

        /// Dispatches `cmd` with `body` and explicit caller `origin`, rejecting re-entrant calls.
        pub fn invokeRawWithOrigin(
            self: *Self,
            cmd: []const u8,
            body: []const u8,
            is_binary: bool,
            origin: []const u8,
        ) i32 {
            if (self.in_flight) return -2;
            self.in_flight = true;
            defer self.in_flight = false;

            self.last_response.body.deinit();
            self.last_response.body = foundation.OwnedBytes.static("");

            // `in_flight` above ensures a re-entrant call cannot reach this defer and reset
            // `scratch_arena` while the outer dispatch still holds slices allocated from `ctx.scratch`.
            defer _ = self.scratch_arena.reset(.{ .retain_with_limit = 64 * 1024 });

            var call_ctx: core.CallContext = .{
                .host = self.wasm_host.host(),
                .window_id = self.main_win_id,
            };

            const norm_origin = normalizeOrigin(origin);
            const wasm_headers = [_]rpc.HeaderView{.{ .name = "Origin", .value = norm_origin }};
            var ctx = rpc.Ctx.init(io_stub.wasmIo(), self.scratch_arena.allocator())
                .withEnv(&call_ctx)
                .withRawRequest(body, &wasm_headers);
            ctx.origin = norm_origin;
            _ = is_binary;

            self.last_response = self.bound.handler().dispatch(self.allocator, &ctx, cmd, body);
            return if (self.last_response.status == .ok) 1 else 0;
        }

        /// Dispatches `cmd` with `body` exactly like the native `ipc://` / HTTP bridge transports.
        pub fn invokeRaw(self: *Self, cmd: []const u8, body: []const u8, is_binary: bool) i32 {
            return self.invokeRawWithOrigin(cmd, body, is_binary, self.currentOrigin());
        }

        pub fn responseKind(self: *const Self) ResponseKind {
            return responseKindOf(&self.last_response);
        }
    };
}

/// Emits standard C ABI WebAssembly exports (`zts_wasm_*`) for `Spec` when targeting `wasm32`.
pub fn exportApp(comptime Spec: type) type {
    return struct {
        const AppInstance = Instance(Spec);
        var global_instance: ?*AppInstance = null;

        fn backingAllocator() Allocator {
            if (builtin.cpu.arch.isWasm()) return std.heap.wasm_allocator;
            return std.heap.page_allocator;
        }

        pub fn init() callconv(.c) i32 {
            if (global_instance != null) return 0;
            global_instance = AppInstance.create(backingAllocator()) catch return -1;
            return 0;
        }

        pub fn deinit() callconv(.c) void {
            if (global_instance) |inst| {
                if (inst.in_flight) {
                    inst.pending_destroy = true;
                    return;
                }
                global_instance = null;
                inst.destroy();
            }
        }

        pub fn alloc(len: usize) callconv(.c) ?[*]u8 {
            if (len == 0 or len > std.math.maxInt(isize)) return null;
            const buf = backingAllocator().alloc(u8, len) catch return null;
            return buf.ptr;
        }

        pub fn free(ptr: ?[*]u8, len: usize) callconv(.c) void {
            if (len == 0) return;
            const p = ptr orelse return;
            if (!validateAbiSpan(@intFromPtr(p), len)) return;
            backingAllocator().free(p[0..len]);
        }

        pub fn setOrigin(origin_ptr: ?[*]const u8, origin_len: usize) callconv(.c) i32 {
            const orig = safeConstSlice(origin_ptr, origin_len) orelse return -1;
            if (global_instance == null) {
                if (init() != 0) return -1;
            }
            const inst = global_instance.?;
            if (inst.in_flight) return -2;
            inst.setOrigin(orig) catch |err| switch (err) {
                error.ReentrantInvoke => return -2,
                error.OutOfMemory => return -1,
            };
            return 0;
        }

        pub fn invoke(
            cmd_ptr: ?[*]const u8,
            cmd_len: usize,
            body_ptr: ?[*]const u8,
            body_len: usize,
            is_binary: u32,
        ) callconv(.c) i32 {
            const cmd = safeConstSlice(cmd_ptr, cmd_len) orelse return -1;
            const body = safeConstSlice(body_ptr, body_len) orelse return -1;
            if (global_instance == null) {
                if (init() != 0) return -1;
            }
            const inst = global_instance.?;
            if (inst.in_flight) return -2;
            const rc = inst.invokeRaw(cmd, body, is_binary != 0);
            if (inst.pending_destroy) {
                global_instance = null;
                inst.destroy();
                return -1;
            }
            return rc;
        }

        pub fn invokeWithOrigin(
            cmd_ptr: ?[*]const u8,
            cmd_len: usize,
            body_ptr: ?[*]const u8,
            body_len: usize,
            origin_ptr: ?[*]const u8,
            origin_len: usize,
            is_binary: u32,
        ) callconv(.c) i32 {
            const cmd = safeConstSlice(cmd_ptr, cmd_len) orelse return -1;
            const body = safeConstSlice(body_ptr, body_len) orelse return -1;
            const orig = safeConstSlice(origin_ptr, origin_len) orelse return -1;
            if (global_instance == null) {
                if (init() != 0) return -1;
            }
            const inst = global_instance.?;
            if (inst.in_flight) return -2;
            const rc = inst.invokeRawWithOrigin(cmd, body, is_binary != 0, orig);
            if (inst.pending_destroy) {
                global_instance = null;
                inst.destroy();
                return -1;
            }
            return rc;
        }

        pub fn responsePtr() callconv(.c) ?[*]const u8 {
            const inst = global_instance orelse return null;
            if (inst.in_flight) return null;
            const slice = inst.last_response.body.slice();
            return if (slice.len > 0) slice.ptr else null;
        }

        pub fn responseLen() callconv(.c) usize {
            const inst = global_instance orelse return 0;
            if (inst.in_flight) return 0;
            return inst.last_response.body.slice().len;
        }

        pub fn responseKind() callconv(.c) u32 {
            const inst = global_instance orelse return 0;
            if (inst.in_flight) return 0;
            return @backingInt(inst.responseKind());
        }

        pub fn responseDispose() callconv(.c) void {
            const inst = global_instance orelse return;
            if (inst.in_flight) return;
            inst.last_response.body.deinit();
            inst.last_response.body = foundation.OwnedBytes.static("");
        }

        comptime {
            if (builtin.cpu.arch.isWasm()) {
                @export(&init, .{ .name = "zts_wasm_init", .linkage = .strong });
                @export(&deinit, .{ .name = "zts_wasm_deinit", .linkage = .strong });
                @export(&alloc, .{ .name = "zts_wasm_alloc", .linkage = .strong });
                @export(&free, .{ .name = "zts_wasm_free", .linkage = .strong });
                @export(&setOrigin, .{ .name = "zts_wasm_set_origin", .linkage = .strong });
                @export(&invoke, .{ .name = "zts_wasm_invoke", .linkage = .strong });
                @export(&invokeWithOrigin, .{ .name = "zts_wasm_invoke_with_origin", .linkage = .strong });
                @export(&responsePtr, .{ .name = "zts_wasm_response_ptr", .linkage = .strong });
                @export(&responseLen, .{ .name = "zts_wasm_response_len", .linkage = .strong });
                @export(&responseKind, .{ .name = "zts_wasm_response_kind", .linkage = .strong });
                @export(&responseDispose, .{ .name = "zts_wasm_response_dispose", .linkage = .strong });
            }
        }
    };
}

test "Wasm Instance executes user RPC + Tauri core plugins with zero leaks in-memory" {
    const CounterCmds = struct {
        pub const RpcState = u32;

        pub fn add(state: *u32, args: struct { delta: u32 }) u32 {
            state.* += args.delta;
            return state.*;
        }
    };
    const CounterSchema = rpc.Schema(.{ .app = CounterCmds });
    const Spec = struct {
        pub const UserSchema = CounterSchema;
        pub const UserState = u32;
        pub const app_config: tauri.AppConfig = .{ .name = "WasmUnit", .version = "1.0.0", .identifier = "jp.zts.wasm" };
        pub const path_config: tauri.PathState = .{};
        pub const main_window: core.WindowSpec = .{ .label = "main", .title = "Boot" };
        pub fn initUserState(_: Allocator, _: *tauri.CorePluginStates, _: *host_mod.WasmHost) Allocator.Error!u32 {
            return 10;
        }
        pub fn deinitUserState(_: *u32) void {}
        pub fn bindAll(comptime Full: type, user_state: *u32, plugins: *tauri.CorePluginStates) Full.Router {
            return Full.bind(.{
                .app = user_state,
                .tauri_window = &plugins.windows,
                .tauri_webview = &plugins.webviews,
                .tauri_event = &plugins.events,
                .tauri_path = &plugins.paths,
                .tauri_app = &plugins.app_state,
                .tauri_resources = &plugins.resources,
                .tauri_menu = &plugins.menu_state,
                .tauri_tray = &plugins.tray_state,
                .tauri_image = &plugins.image,
                .tauri_channel = &plugins.channel_queue,
            });
        }
    };

    const inst = try Instance(Spec).create(testing.allocator);
    defer inst.destroy();

    try testing.expectEqual(@as(i32, 1), inst.invokeRaw("add", "{\"delta\":32}", false));
    try testing.expectEqualStrings("42", inst.last_response.body.slice());
    try testing.expectEqual(@as(i32, 1), inst.invokeRaw("plugin:app|name", "{}", false));
    try testing.expectEqualStrings("\"WasmUnit\"", inst.last_response.body.slice());
}

test "Wasm Instance reuses scratch_arena across repeated invokeRaw calls and trims >64 KiB bursts" {
    const ScratchCmds = struct {
        pub const RpcState = u32;

        pub fn burst(state: *u32, ctx: *rpc.Ctx, args: struct { size: u32 }) !u32 {
            const buf = try ctx.scratch.alloc(u8, args.size);
            @memset(buf, 0x5a);
            state.* +%= @intCast(buf.len);
            return state.*;
        }
    };
    const ScratchSchema = rpc.Schema(.{ .app = ScratchCmds });
    const Spec = struct {
        pub const UserSchema = ScratchSchema;
        pub const UserState = u32;
        pub const app_config: tauri.AppConfig = .{ .name = "ScratchTest", .version = "1.0.0", .identifier = "jp.zts.scratch" };
        pub const path_config: tauri.PathState = .{};
        pub const main_window: core.WindowSpec = .{ .label = "main", .title = "Scratch" };
        pub fn initUserState(_: Allocator, _: *tauri.CorePluginStates, _: *host_mod.WasmHost) Allocator.Error!u32 {
            return 0;
        }
        pub fn deinitUserState(_: *u32) void {}
        pub fn bindAll(comptime Full: type, user_state: *u32, plugins: *tauri.CorePluginStates) Full.Router {
            return Full.bind(.{
                .app = user_state,
                .tauri_window = &plugins.windows,
                .tauri_webview = &plugins.webviews,
                .tauri_event = &plugins.events,
                .tauri_path = &plugins.paths,
                .tauri_app = &plugins.app_state,
                .tauri_resources = &plugins.resources,
                .tauri_menu = &plugins.menu_state,
                .tauri_tray = &plugins.tray_state,
                .tauri_image = &plugins.image,
                .tauri_channel = &plugins.channel_queue,
            });
        }
    };

    const inst = try Instance(Spec).create(testing.allocator);
    defer inst.destroy();

    // Small repeated calls retain scratch capacity within 64 KiB.
    for (0..10) |_| {
        try testing.expectEqual(@as(i32, 1), inst.invokeRaw("burst", "{\"size\":1024}", false));
    }
    try testing.expect(inst.scratch_arena.queryCapacity() <= 64 * 1024);

    // >64 KiB temporary ctx.scratch burst is reclaimed by retain_with_limit.
    try testing.expectEqual(@as(i32, 1), inst.invokeRaw("burst", "{\"size\":131072}", false));
    try testing.expect(inst.scratch_arena.queryCapacity() <= 64 * 1024);

    // Subsequent calls continue cleanly with zero leaks.
    for (0..5) |_| {
        try testing.expectEqual(@as(i32, 1), inst.invokeRaw("burst", "{\"size\":2048}", false));
    }
    try testing.expectEqual(@as(u32, 10 * 1024 + 131072 + 5 * 2048), inst.user_state);
}

fn testBindCore(comptime Full: type, user_state: anytype, plugins: *tauri.CorePluginStates) Full.Router {
    return Full.bind(.{
        .app = user_state,
        .tauri_window = &plugins.windows,
        .tauri_webview = &plugins.webviews,
        .tauri_event = &plugins.events,
        .tauri_path = &plugins.paths,
        .tauri_app = &plugins.app_state,
        .tauri_resources = &plugins.resources,
        .tauri_menu = &plugins.menu_state,
        .tauri_tray = &plugins.tray_state,
        .tauri_image = &plugins.image,
        .tauri_channel = &plugins.channel_queue,
    });
}

test "validateAbiSpan and normalizeOrigin reject null, overflow, oversized, and control inputs" {
    try testing.expect(validateAbiSpan(0, 0));
    try testing.expect(validateAbiSpan(0x1000, 0));
    try testing.expect(!validateAbiSpan(0, 1));
    try testing.expect(!validateAbiSpan(std.math.maxInt(usize) - 2, 8));
    try testing.expect(!validateAbiSpan(0x1000, @as(usize, std.math.maxInt(isize)) + 1));
    try testing.expect(validateAbiSpan(0x1000, 64));

    try testing.expectEqualStrings("", normalizeOrigin(""));
    try testing.expectEqualStrings("", normalizeOrigin("null"));
    try testing.expectEqualStrings("", normalizeOrigin("tauri://localhost "));
    try testing.expectEqualStrings("", normalizeOrigin("https://evil\r\n.example"));
    try testing.expectEqualStrings("", normalizeOrigin("https://evil\x7f.example"));
    const max_buf: [2049]u8 = @splat('a');
    try testing.expectEqualStrings(max_buf[0..2048], normalizeOrigin(max_buf[0..2048]));
    try testing.expectEqualStrings("", normalizeOrigin(&max_buf));
    try testing.expectEqualStrings("tauri://localhost", normalizeOrigin("tauri://localhost"));
}

test "exportApp rejects invalid ABI spans before init and safely handles alloc/free" {
    const Cmds = struct {
        pub const RpcState = u32;
        pub fn add(state: *u32, args: struct { delta: u32 }) u32 {
            state.* += args.delta;
            return state.*;
        }
    };
    const Schema = rpc.Schema(.{ .app = Cmds });
    const Spec = struct {
        pub const UserSchema = Schema;
        pub const UserState = u32;
        pub const app_config: tauri.AppConfig = .{ .name = "AbiGuard", .version = "1.0.0", .identifier = "jp.zts.abi" };
        pub const path_config: tauri.PathState = .{};
        pub const main_window: core.WindowSpec = .{ .label = "main", .title = "ABI" };
        pub fn initUserState(_: Allocator, _: *tauri.CorePluginStates, _: *host_mod.WasmHost) Allocator.Error!u32 {
            return 10;
        }
        pub fn deinitUserState(_: *u32) void {}
        pub fn bindAll(comptime Full: type, user_state: *u32, plugins: *tauri.CorePluginStates) Full.Router {
            return testBindCore(Full, user_state, plugins);
        }
    };
    const App = exportApp(Spec);
    defer App.deinit();

    try testing.expectEqual(@as(?[*]u8, null), App.alloc(0));
    try testing.expectEqual(@as(?[*]u8, null), App.alloc(std.math.maxInt(usize)));
    try testing.expectEqual(@as(?[*]u8, null), App.alloc(@as(usize, std.math.maxInt(isize)) + 1));

    const wrap_mut: [*]u8 = @ptrFromInt(std.math.maxInt(usize) - 2);
    App.free(null, 16);
    App.free(wrap_mut, 16);

    const cmd = "add";
    const wrap_const: [*]const u8 = @ptrFromInt(std.math.maxInt(usize) - 2);
    try testing.expectEqual(@as(i32, -1), App.invoke(null, 5, null, 0, 0));
    try testing.expectEqual(@as(i32, -1), App.invoke(wrap_const, 8, null, 0, 0));
    try testing.expectEqual(@as(i32, -1), App.invoke(cmd.ptr, cmd.len, null, 5, 0));
    try testing.expectEqual(@as(i32, -1), App.invokeWithOrigin(cmd.ptr, cmd.len, "{}", 2, null, 3, 0));
    try testing.expectEqual(@as(i32, -1), App.setOrigin(null, 3));
    try testing.expectEqual(@as(?[*]const u8, null), App.responsePtr());

    const buf = App.alloc(16).?;
    App.free(buf, 16);
    try testing.expectEqual(@as(i32, 1), App.invoke(cmd.ptr, cmd.len, "{\"delta\":5}", 11, 0));
    try testing.expectEqual(@as(usize, 2), App.responseLen());
    App.deinit();
    try testing.expectEqual(@as(?[*]const u8, null), App.responsePtr());
}

test "Instance rejects reentrant invoke and setOrigin while preserving outer scratch_arena" {
    const Cmds = struct {
        pub const RpcState = u32;
        pub fn noop(_: *u32) u32 {
            return 99;
        }
        pub fn trigger(_: *u32, ctx: *rpc.Ctx) ![]const u8 {
            const sentinel = try ctx.scratch.alloc(u8, 64);
            @memset(sentinel, 0xAB);
            const call_ctx = try ctx.requireEnv(core.CallContext);
            try call_ctx.host.evalJs(call_ctx.window_id, "window.__reenter=1;");
            for (sentinel) |b| {
                if (b != 0xAB) return error.ScratchCorrupted;
            }
            return "outer-ok";
        }
    };
    const Schema = rpc.Schema(.{ .app = Cmds });
    const Spec = struct {
        pub const UserSchema = Schema;
        pub const UserState = u32;
        pub const app_config: tauri.AppConfig = .{ .name = "ReentrantUnit", .version = "1.0.0", .identifier = "jp.zts.reent" };
        pub const path_config: tauri.PathState = .{};
        pub const main_window: core.WindowSpec = .{ .label = "main", .title = "Reent" };
        pub fn initUserState(_: Allocator, _: *tauri.CorePluginStates, _: *host_mod.WasmHost) Allocator.Error!u32 {
            return 0;
        }
        pub fn deinitUserState(_: *u32) void {}
        pub fn bindAll(comptime Full: type, user_state: *u32, plugins: *tauri.CorePluginStates) Full.Router {
            return testBindCore(Full, user_state, plugins);
        }
    };
    const AppInst = Instance(Spec);
    const HookCtx = struct {
        inst: *AppInst,
        calls: usize = 0,
        inner_invoke_rc: i32 = 0,
        inner_origin_rc: i32 = 0,
        inner_set_origin_rejected: bool = false,

        fn onEval(raw: ?*anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.inner_invoke_rc = self.inst.invokeRaw("noop", "{}", false);
            self.inner_origin_rc = self.inst.invokeRawWithOrigin("noop", "{}", false, "tauri://localhost");
            if (self.inst.setOrigin("tauri://localhost")) |_| {
                self.inner_set_origin_rejected = false;
            } else |err| {
                self.inner_set_origin_rejected = (err == error.ReentrantInvoke);
            }
        }
    };

    const inst = try AppInst.create(testing.allocator);
    defer inst.destroy();

    var hook: HookCtx = .{ .inst = inst };
    inst.wasm_host.eval_hook = .{ .ctx = &hook, .callFn = HookCtx.onEval };

    try testing.expectEqual(@as(i32, 1), inst.invokeRaw("trigger", "{}", false));
    try testing.expectEqual(@as(usize, 1), hook.calls);
    try testing.expectEqual(@as(i32, -2), hook.inner_invoke_rc);
    try testing.expectEqual(@as(i32, -2), hook.inner_origin_rc);
    try testing.expect(hook.inner_set_origin_rejected);
    try testing.expectEqualStrings("\"outer-ok\"", inst.last_response.body.slice());
}

test "exportApp defers deinit and guards response accessors during in-flight invoke" {
    const Cmds = struct {
        pub const RpcState = u32;
        pub fn trigger(_: *u32, ctx: *rpc.Ctx) ![]const u8 {
            const sentinel = try ctx.scratch.alloc(u8, 32);
            @memset(sentinel, 0xCD);
            const call_ctx = try ctx.requireEnv(core.CallContext);
            try call_ctx.host.evalJs(call_ctx.window_id, "window.__deinit=1;");
            for (sentinel) |b| {
                if (b != 0xCD) return error.ScratchCorrupted;
            }
            return "outer-done";
        }
    };
    const State = struct {
        var on_eval: ?*const fn () void = null;
        var eval_ran: bool = false;
        var ptr_was_null: bool = false;
        var len_was_zero: bool = false;
        var kind_was_zero: bool = false;
        var inner_rc: i32 = 0;

        fn evalHook(_: ?*anyopaque, _: []const u8) void {
            if (on_eval) |f| f();
        }
    };
    const Schema = rpc.Schema(.{ .app = Cmds });
    const Spec = struct {
        pub const UserSchema = Schema;
        pub const UserState = u32;
        pub const app_config: tauri.AppConfig = .{ .name = "DeinitReent", .version = "1.0.0", .identifier = "jp.zts.deinit" };
        pub const path_config: tauri.PathState = .{};
        pub const main_window: core.WindowSpec = .{ .label = "main", .title = "Deinit" };
        pub fn initUserState(_: Allocator, _: *tauri.CorePluginStates, host: *host_mod.WasmHost) Allocator.Error!u32 {
            host.eval_hook = .{ .ctx = null, .callFn = State.evalHook };
            return 0;
        }
        pub fn deinitUserState(_: *u32) void {}
        pub fn bindAll(comptime Full: type, user_state: *u32, plugins: *tauri.CorePluginStates) Full.Router {
            return testBindCore(Full, user_state, plugins);
        }
    };
    const App = exportApp(Spec);
    defer {
        State.on_eval = null;
        App.deinit();
    }
    const Callbacks = struct {
        fn onEval() void {
            State.eval_ran = true;
            State.ptr_was_null = App.responsePtr() == null;
            State.len_was_zero = App.responseLen() == 0;
            State.kind_was_zero = App.responseKind() == 0;
            App.responseDispose();
            const cmd = "trigger";
            State.inner_rc = App.invoke(cmd.ptr, cmd.len, "{}", 2, 0);
            App.deinit();
        }
    };

    State.on_eval = null;
    State.eval_ran = false;
    try testing.expectEqual(@as(i32, 0), App.init());

    State.on_eval = Callbacks.onEval;
    const cmd = "trigger";
    try testing.expectEqual(@as(i32, -1), App.invoke(cmd.ptr, cmd.len, "{}", 2, 0));
    try testing.expect(State.eval_ran);
    try testing.expect(State.ptr_was_null);
    try testing.expect(State.len_was_zero);
    try testing.expect(State.kind_was_zero);
    try testing.expectEqual(@as(i32, -2), State.inner_rc);
    try testing.expectEqual(@as(?[*]const u8, null), App.responsePtr());
    try testing.expectEqual(@as(usize, 0), App.responseLen());
}

test "Instance propagates real normalized origin to ctx.origin and tauri.acl.Policy" {
    const Cmds = struct {
        pub const RpcState = struct {
            policy: tauri.acl.Policy,
            origin_buf: [256]u8 = undefined,
        };
        pub fn local_ping(state: *RpcState, ctx: *rpc.Ctx) []const u8 {
            const n = @min(ctx.origin.len, state.origin_buf.len);
            @memcpy(state.origin_buf[0..n], ctx.origin[0..n]);
            return state.origin_buf[0..n];
        }
        pub fn remote_ping(state: *RpcState, ctx: *rpc.Ctx) []const u8 {
            const n = @min(ctx.origin.len, state.origin_buf.len);
            @memcpy(state.origin_buf[0..n], ctx.origin[0..n]);
            return state.origin_buf[0..n];
        }
    };
    const Schema = rpc.Schema(.{ .app = Cmds });
    const Spec = struct {
        pub const UserSchema = Schema;
        pub const UserState = Cmds.RpcState;
        pub const app_config: tauri.AppConfig = .{ .name = "AclOrigin", .version = "1.0.0", .identifier = "jp.zts.acl" };
        pub const path_config: tauri.PathState = .{};
        pub const main_window: core.WindowSpec = .{ .label = "main", .title = "ACL" };
        pub fn initUserState(allocator: Allocator, _: *tauri.CorePluginStates, _: *host_mod.WasmHost) Allocator.Error!UserState {
            const policy = tauri.acl.Policy.init(allocator, .{
                .files = &.{
                    .{
                        .file_name = "local.json",
                        .json = "{\"identifier\":\"local-cap\",\"local\":true,\"permissions\":[\"allow-local_ping\"]}",
                    },
                    .{
                        .file_name = "remote.json",
                        .json = "{\"identifier\":\"remote-cap\",\"local\":false,\"remote\":{\"urls\":[\"https://app.example.com\"]},\"permissions\":[\"allow-remote_ping\"]}",
                    },
                },
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            return .{ .policy = policy };
        }
        pub fn deinitUserState(state: *UserState) void {
            state.policy.deinit();
        }
        pub fn bindAll(comptime Full: type, user_state: *UserState, plugins: *tauri.CorePluginStates) Full.Router {
            return testBindCore(Full, user_state, plugins).withAuthCtx(user_state.policy.context(), tauri.acl.Policy.authorizeCtx);
        }
    };

    const inst = try Instance(Spec).create(testing.allocator);
    defer inst.destroy();

    try testing.expectEqualStrings("", inst.currentOrigin());
    try testing.expectEqual(@as(i32, 0), inst.invokeRaw("local_ping", "{}", false));
    try testing.expectEqual(@as(i32, 0), inst.invokeRawWithOrigin("local_ping", "{}", false, ""));
    try testing.expectEqual(@as(i32, 0), inst.invokeRawWithOrigin("local_ping", "{}", false, "null"));
    try testing.expectEqual(@as(i32, 0), inst.invokeRawWithOrigin("local_ping", "{}", false, "https://evil\n.example"));
    try testing.expectEqual(@as(i32, 0), inst.invokeRawWithOrigin("local_ping", "{}", false, "https://zts-ssg.local"));

    try testing.expectEqual(@as(i32, 1), inst.invokeRawWithOrigin("local_ping", "{}", false, "tauri://localhost"));
    try testing.expectEqualStrings("\"tauri://localhost\"", inst.last_response.body.slice());
    try testing.expectEqual(@as(i32, 0), inst.invokeRawWithOrigin("remote_ping", "{}", false, "tauri://localhost"));

    try testing.expectEqual(@as(i32, 1), inst.invokeRawWithOrigin("remote_ping", "{}", false, "https://app.example.com"));
    try testing.expectEqualStrings("\"https://app.example.com\"", inst.last_response.body.slice());
    try testing.expectEqual(@as(i32, 0), inst.invokeRawWithOrigin("local_ping", "{}", false, "https://app.example.com"));

    try inst.setOrigin("tauri://localhost");
    try inst.setOrigin(inst.currentOrigin());
    try testing.expectEqualStrings("tauri://localhost", inst.currentOrigin());
    try testing.expectEqual(@as(i32, 1), inst.invokeRaw("local_ping", "{}", false));
    try inst.setOrigin("null");
    try testing.expectEqualStrings("", inst.currentOrigin());
    try testing.expectEqual(@as(i32, 0), inst.invokeRaw("local_ping", "{}", false));
    try inst.setOrigin("https://evil\n.example");
    try testing.expectEqualStrings("", inst.currentOrigin());
}
