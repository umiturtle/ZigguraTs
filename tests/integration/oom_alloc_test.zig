//! Exhaustive out-of-memory safety for the six Issue #106 allocation-heavy targets.
//!
//! Every scenario runs under `std.testing.checkAllAllocationFailures`: the function is re-run once
//! per allocation index with exactly that allocation failing, and must (a) surface
//! `error.OutOfMemory` (never swallow it, never turn it into another error) and (b) leak nothing.
//!
//! Targets: `EventBus`, `PluginState`, `acl.Policy.init`, `isolation` seal/open, `pe.injectAlloc`,
//! `WindowRegistry`. Pure Zig, `link_libc = false`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const tauri = @import("zts_tauri");
const bundler = @import("zts_bundler");

const win_main: core.WindowId = .{ .index = 0, .generation = 1 };
const win_settings: core.WindowId = .{ .index = 1, .generation = 1 };

/// Non-allocating `Host` whose only capability is `evalJs`; keeps JS delivery out of the OOM budget.
const NullHost = struct {
    evals: usize = 0,
    handler_11_hits: usize = 0,
    handler_12_hits: usize = 0,

    fn host(self: *NullHost) core.Host {
        return .{ .userdata = self, .vtable = &.{ .evalJs = onEvalJs } };
    }

    fn onEvalJs(ud: ?*anyopaque, _: core.WindowId, script: []const u8) core.HostError!void {
        const self: *NullHost = @ptrCast(@alignCast(ud.?));
        self.evals += 1;
        if (std.mem.indexOf(u8, script, "runCallback(11,") != null) {
            self.handler_11_hits += 1;
        }
        if (std.mem.indexOf(u8, script, "runCallback(12,") != null) {
            self.handler_12_hits += 1;
        }
    }
};

// ---------------------------------------------------------------------------------------------
// 1. EventBus
// ---------------------------------------------------------------------------------------------

const ScenePayload = struct { scene: []const u8, round: u32 };

fn onNativeHit(ud: ?*anyopaque, _: []const u8, _: []const u8) void {
    const hits: *usize = @ptrCast(@alignCast(ud.?));
    hits.* += 1;
}

fn eventBusScenario(gpa: Allocator) !void {
    const Commands = tauri.event.Commands;
    var stub: NullHost = .{};
    var cc: core.CallContext = .{ .host = stub.host(), .window_id = win_main };
    var ctx = rpc.Ctx.init(testing.io, gpa).withEnv(&cc);

    var bus = tauri.EventBus.init(gpa, testing.io);
    defer bus.deinit();

    var native_hits: usize = 0;
    _ = try bus.onNative("scene:changed", &native_hits, onNativeHit);

    const listen_id = try Commands.listen(&ctx, &bus, .{
        .event = "scene:changed",
        .target = .{ .Window = .{ .label = "main" } },
        .handler = 11,
    });
    _ = try Commands.once(&ctx, &bus, .{ .event = "scene:changed", .handler = 12 });

    const payload: ScenePayload = .{ .scene = "battle \"1\"\n", .round = 3 };
    try bus.emit(stub.host(), gpa, "scene:changed", payload);
    try testing.expectEqual(@as(usize, 1), stub.handler_11_hits);
    try testing.expectEqual(@as(usize, 1), stub.handler_12_hits);

    try bus.emitTo(stub.host(), gpa, .{ .Window = .{ .label = "main" } }, "scene:changed", payload);
    try testing.expectEqual(@as(usize, 2), stub.handler_11_hits);
    try testing.expectEqual(@as(usize, 1), stub.handler_12_hits);

    Commands.unlisten(&ctx, &bus, .{ .event = "scene:changed", .event_id = listen_id });
    try bus.emit(stub.host(), gpa, "scene:changed", payload);
    try testing.expectEqual(@as(usize, 3), native_hits);
    try testing.expectEqual(@as(usize, 2), stub.handler_11_hits);
    try testing.expectEqual(@as(usize, 1), stub.handler_12_hits);
}

test "OOM: EventBus init/listen/once/emit/emitTo/unlisten/deinit leak nothing on any failing allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, eventBusScenario, .{});
}

// ---------------------------------------------------------------------------------------------
// 2. PluginState (notification, log, in-memory store)
// ---------------------------------------------------------------------------------------------

fn pluginStateScenario(gpa: Allocator) !void {
    const plugins = tauri.plugins;
    var state = try plugins.PluginState.init(gpa, testing.io, .{});
    defer state.deinit();
    // No `CallContext` in the env: `notify` records the notification without a (swallowing) JS push.
    var ctx = rpc.Ctx.init(testing.io, gpa);

    const first = try plugins.NotificationCommands.notify(&ctx, &state, .{ .title = "Build", .body = "finished" });
    const second = try plugins.NotificationCommands.notify(&ctx, &state, .{ .title = "Deploy" });
    try testing.expect(second != first);

    try plugins.LogCommands.log(&ctx, &state, .{ .level = "warn", .message = "disk almost full" });
    try plugins.LogCommands.log(&ctx, &state, .{ .message = "default level" });

    try plugins.StoreCommands.set(&ctx, &state, .{ .key = "theme", .value = .{ .raw = "\"dark\"" } });
    try plugins.StoreCommands.set(&ctx, &state, .{ .key = "window", .value = .{ .raw = "{\"w\":800,\"h\":600}" } });
    // Overwriting an existing key must free the old value on both the success and the OOM path.
    try plugins.StoreCommands.set(&ctx, &state, .{ .key = "theme", .value = .{ .raw = "\"light\"" } });

    const got = plugins.StoreCommands.get(&ctx, &state, .{ .key = "theme" }) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("\"light\"", got.raw);
}

test "OOM: PluginState notify/log/store set+get leak nothing on any failing allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, pluginStateScenario, .{});
}

test "OOM: PluginState store overwrite failure preserves previous value" {
    const plugins = tauri.plugins;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();
    var state = try plugins.PluginState.init(alloc, testing.io, .{});
    defer state.deinit();
    var ctx = rpc.Ctx.init(testing.io, alloc);

    try plugins.StoreCommands.set(&ctx, &state, .{ .key = "theme", .value = .{ .raw = "\"dark\"" } });
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, plugins.StoreCommands.set(&ctx, &state, .{ .key = "theme", .value = .{ .raw = "\"light\"" } }));
    const got = plugins.StoreCommands.get(&ctx, &state, .{ .key = "theme" }) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("\"dark\"", got.raw);
}

// ---------------------------------------------------------------------------------------------
// 3. acl.Policy.init
// ---------------------------------------------------------------------------------------------

const acl_json =
    \\[
    \\  {
    \\    "identifier": "main-cap",
    \\    "description": "main window + remote docs",
    \\    "windows": ["main", "settings-*"],
    \\    "remote": { "urls": ["https://*.example.com", "https://docs.example.org/**"] },
    \\    "permissions": [
    \\      "core:default",
    \\      { "identifier": "fs:allow-read-text-file",
    \\        "allow": [{ "path": "$APPDATA/**" }, { "path": "**/hello.txt" }],
    \\        "deny": [{ "path": "**/private/**" }] }
    \\    ]
    \\  },
    \\  {
    \\    "identifier": "net-cap",
    \\    "windows": ["*"],
    \\    "local": true,
    \\    "permissions": [
    \\      { "identifier": "fs:allow-write-file",
    \\        "allow": [{ "url": "https://example.com/api/*" }, { "url": "mailto:*@example.com" }],
    \\        "deny": [{ "url": "https://example.com/admin/**" }] },
    \\      "fs:deny-read-text-file"
    \\    ]
    \\  }
    \\]
;

fn aclPolicyScenario(gpa: Allocator) !void {
    var policy = try tauri.acl.Policy.init(gpa, .{
        .files = &.{.{ .file_name = "oom.json", .json = acl_json }},
    });
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 2), policy.capabilities.len);
    std.mem.doNotOptimizeAway(policy.allows("plugin:fs|write_file", "main", "tauri://localhost"));
}

test "OOM: acl.Policy.init with two capabilities (windows, origins, URL and path scopes) leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, aclPolicyScenario, .{});
}

// ---------------------------------------------------------------------------------------------
// 4. isolation seal() / open() + ReplayGuard
// ---------------------------------------------------------------------------------------------

fn isolationScenario(gpa: Allocator) !void {
    const isolation = tauri.isolation;
    const key: isolation.Key = @splat(0x5a);
    const nonce: isolation.Nonce = @splat(0x11);
    const body = "{\"path\":\"/tmp/a.txt\",\"contents\":\"hello\"}";
    var guard: isolation.ReplayGuard = .{};

    // Short command: AAD fits the 256-byte stack buffer.
    {
        const cmd = "plugin:fs|read_text_file";
        const sealed = try isolation.seal(gpa, key, nonce, .{ .cmd = cmd, .window_id = 7, .seq = 1 }, body);
        defer gpa.free(sealed);
        const plain = try isolation.open(gpa, key, cmd, 7, sealed, &guard);
        defer gpa.free(plain);
        try testing.expectEqualStrings(body, plain);
    }

    // Oversized command: AAD spills to a heap `allocPrint` on both seal and open.
    {
        const pad: [300]u8 = @splat('x');
        const cmd = "plugin:fs|" ++ &pad;
        const sealed = try isolation.seal(gpa, key, nonce, .{ .cmd = cmd, .window_id = 7, .seq = 2 }, body);
        defer gpa.free(sealed);
        const plain = try isolation.open(gpa, key, cmd, 7, sealed, &guard);
        defer gpa.free(plain);
        try testing.expectEqualStrings(body, plain);
        try testing.expectError(error.ReplayDetected, isolation.open(gpa, key, cmd, 7, sealed, &guard));
    }
}

test "OOM: isolation seal/open round-trip with ReplayGuard leaks nothing on any failing allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, isolationScenario, .{});
}

// ---------------------------------------------------------------------------------------------
// 5. pe.injectAlloc
// ---------------------------------------------------------------------------------------------

/// Minimal valid PE32+ (one `.text` section, room for a second section header).
fn makeMinimalPe(allocator: Allocator) ![]u8 {
    const file_alignment = 0x200;
    const bytes = try allocator.alloc(u8, 0x400);
    @memset(bytes, 0);
    @memcpy(bytes[0..2], "MZ");
    std.mem.writeInt(u32, bytes[0x3c..0x40], 0x40, .little);
    @memcpy(bytes[0x40..0x44], "PE\x00\x00");
    std.mem.writeInt(u16, bytes[0x44..0x46], 0x8664, .little);
    std.mem.writeInt(u16, bytes[0x46..0x48], 1, .little);
    std.mem.writeInt(u16, bytes[0x54..0x56], 0xf0, .little);
    std.mem.writeInt(u16, bytes[0x56..0x58], 0x22, .little);
    const opt = 0x58;
    std.mem.writeInt(u16, bytes[opt..][0..2], 0x20b, .little);
    std.mem.writeInt(u32, bytes[opt + 8 ..][0..4], file_alignment, .little);
    std.mem.writeInt(u32, bytes[opt + 32 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[opt + 36 ..][0..4], file_alignment, .little);
    std.mem.writeInt(u32, bytes[opt + 56 ..][0..4], 0x2000, .little);
    std.mem.writeInt(u32, bytes[opt + 60 ..][0..4], 0x200, .little);
    std.mem.writeInt(u16, bytes[opt + 68 ..][0..2], 3, .little);
    std.mem.writeInt(u32, bytes[opt + 108 ..][0..4], 16, .little);
    const sec = opt + 0xf0;
    @memcpy(bytes[sec..][0..8], ".text\x00\x00\x00");
    std.mem.writeInt(u32, bytes[sec + 8 ..][0..4], 0x10, .little);
    std.mem.writeInt(u32, bytes[sec + 12 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[sec + 16 ..][0..4], file_alignment, .little);
    std.mem.writeInt(u32, bytes[sec + 20 ..][0..4], 0x200, .little);
    std.mem.writeInt(u32, bytes[sec + 36 ..][0..4], 0x6000_0020, .little);
    bytes[0x200] = 0xc3;
    return bytes;
}

// `GRPICONDIR` header (reserved 0, type 1, count 2) + two zeroed 14-byte entries.
const icon_group = [_]u8{ 0, 0, 1, 0, 2, 0 } ++ @as([28]u8, @splat(0));
const icon_images = [_][]const u8{ "\xaa\xbb\xcc\xdd", "\x01\x02\x03" };

fn peScenario(gpa: Allocator, pe_bytes: []const u8) !void {
    const resources: bundler.pe.Resources = .{
        .icon = .{ .group = &icon_group, .images = &icon_images },
        .manifest = "<assembly manifestVersion=\"1.0\"/>",
    };
    const out = try bundler.pe.injectAlloc(gpa, pe_bytes, resources);
    defer gpa.free(out);
    try testing.expect(out.len > pe_bytes.len);
    try testing.expectEqualStrings("MZ", out[0..2]);
    try testing.expect(std.mem.indexOf(u8, out, ".rsrc") != null);
}

test "OOM: pe.injectAlloc with icon + manifest resources leaks nothing on any failing allocation" {
    const pe_bytes = try makeMinimalPe(testing.allocator);
    defer testing.allocator.free(pe_bytes);
    try testing.checkAllAllocationFailures(testing.allocator, peScenario, .{@as([]const u8, pe_bytes)});
}

// ---------------------------------------------------------------------------------------------
// 6. WindowRegistry
// ---------------------------------------------------------------------------------------------

fn windowRegistryScenario(gpa: Allocator) !void {
    var reg = tauri.WindowRegistry.init(gpa, testing.io);
    defer reg.deinit();

    try reg.registerWindow(win_main, .{ .label = "main", .title = "Main" });
    try reg.registerWindow(win_settings, .{ .label = "settings", .title = "Settings" });

    try testing.expect(reg.setDevtoolsOpen("settings", win_main, true));
    try testing.expect(reg.devtoolsOpen("settings", win_main));

    const label = (try reg.labelForIdAlloc(gpa, win_settings)) orelse return error.TestUnexpectedResult;
    defer gpa.free(label);
    try testing.expectEqualStrings("settings", label);

    // Re-registering a label replaces (and frees) the old label/title copies.
    try reg.registerWindow(win_settings, .{ .label = "settings", .title = "Settings (2)" });

    reg.unregisterWindow(win_main);
    const gone = try reg.labelForIdAlloc(gpa, win_main);
    try testing.expect(gone == null);
}

test "OOM: WindowRegistry register/devtools/labelForIdAlloc/unregister leak nothing on any failing allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, windowRegistryScenario, .{});
}

test "WindowRegistry.applyNativeState folds OS state in (OOM-tolerant by design, so checked without failure injection)" {
    var reg = tauri.WindowRegistry.init(testing.allocator, testing.io);
    defer reg.deinit();
    var stub: NullHost = .{};

    try reg.registerWindow(win_main, .{ .label = "main", .title = "Main" });
    reg.applyNativeState(stub.host(), .{ .window_id = win_main, .kind = .maximized, .value = true });
    reg.applyNativeState(stub.host(), .{ .window_id = win_main, .kind = .moved, .x = 10, .y = 20 });
    // An unknown window id is ignored rather than crashing.
    reg.applyNativeState(stub.host(), .{ .window_id = win_settings, .kind = .focused, .value = false });

    try testing.expect(reg.entries.items[0].maximized);
    try testing.expectEqual(@as(usize, 1), reg.entries.items.len);
}
