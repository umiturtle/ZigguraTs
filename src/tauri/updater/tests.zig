//! Deterministic, offline tests for `plugin:updater` with a mock transport and installer.

const std = @import("std");
const testing = std.testing;
const rpc = @import("zts_rpc");
const up = @import("mod.zig");
const verify = up.verify;

const Mock = struct {
    urls: []const []const u8,
    bodies: []const []const u8,
    fail_url: ?[]const u8 = null,
    installed: usize = 0,

    fn transport(self: *Mock) up.Transport {
        return .{ .ctx = self, .vtable = &.{ .get = get } };
    }

    fn installer(self: *Mock) up.Installer {
        return .{ .ctx = self, .install = install };
    }

    fn get(ctx: ?*anyopaque, a: std.mem.Allocator, url: []const u8, max: usize) up.TransportError![]u8 {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        if (self.fail_url) |f| if (std.mem.eql(u8, f, url)) return error.Timeout;
        for (self.urls, self.bodies) |u, b| {
            if (!std.mem.eql(u8, u, url)) continue;
            if (b.len > max) return error.TooLarge;
            return a.dupe(u8, b);
        }
        return error.ConnectionFailed;
    }

    fn install(ctx: ?*anyopaque, bytes: []const u8, version: []const u8) error{InstallFailed}!void {
        const self: *Mock = @ptrCast(@alignCast(ctx.?));
        if (bytes.len == 0 or version.len == 0) return error.InstallFailed;
        self.installed += 1;
    }
};

const artefact = "NEW-BINARY-BYTES";
const wrong_sha = "8b6e2c1f0b0f3f9bd0b3f1f2c1e8a8d1c5a4e8e1d0e4c0a3f0e6b9a2d5c7e1f0";

const Fx = struct {
    kp: std.crypto.sign.Ed25519.KeyPair,
    pub_buf: [64]u8 = undefined,
    sig_buf: [512]u8 = undefined,
    wrap_buf: [1024]u8 = undefined,
    manifest_buf: [2048]u8 = undefined,

    fn pubkey(self: *Fx) []const u8 {
        return verify.testMinisignPub(&self.pub_buf, self.kp, @splat(1));
    }

    /// Tauri-style signature: base64 of a whole minisign signature file.
    fn signature(self: *Fx, data: []const u8) ![]const u8 {
        const text = try verify.testMinisign(&self.sig_buf, self.kp, @splat(1), data, "file:app");
        return std.base64.standard.Encoder.encode(&self.wrap_buf, text);
    }

    fn manifest(self: *Fx, version: []const u8, sig: []const u8, extra: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&self.manifest_buf,
            \\{{"version":"{s}","notes":"Bug fixes","pub_date":"2026-12-01T00:00:00Z","platforms":{{
            \\"linux-x86_64":{{"url":"https://dl/app","signature":"{s}"{s}}}}},"extra":1}}
        , .{ version, sig, extra });
    }
};

fn makeState(mock: *Mock, pubkey: []const u8) up.UpdaterState {
    return up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.2.0",
        .target = "linux-x86_64",
        .endpoints = &.{ "https://down/{{target}}/{{current_version}}", "https://cdn/latest.json" },
        .pubkey = pubkey,
        .transport = mock.transport(),
        .installer = mock.installer(),
    });
}

test "updater check + download_and_install verifies minisign signature and installs" {
    var fx: Fx = .{ .kp = verify.testKeyPair(7) };
    const m = try fx.manifest("v1.3.0", try fx.signature(artefact), "");
    var mock: Mock = .{ .urls = &.{ "https://cdn/latest.json", "https://dl/app" }, .bodies = &.{ m, artefact }, .fail_url = "https://down/linux-x86_64/1.2.0" };
    var state = makeState(&mock, fx.pubkey());
    defer state.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    const info = (try up.UpdaterCommands.check(&ctx, &state)).?;
    try testing.expectEqualStrings("v1.3.0", info.version);
    try testing.expectEqualStrings("Bug fixes", info.notes.?);
    try testing.expectEqualStrings("https://dl/app", info.download_url);
    try up.UpdaterCommands.download_and_install(&ctx, &state);
    try testing.expectEqual(@as(usize, 1), mock.installed);
    try testing.expectError(error.NoPendingUpdate, up.UpdaterCommands.download_and_install(&ctx, &state));
}

test "updater fails closed: tampered bytes, wrong key, bad sha256, downgrade, bad manifest" {
    var fx: Fx = .{ .kp = verify.testKeyPair(7) };
    const good_sig = try fx.signature(artefact);
    const urls: []const []const u8 = &.{ "https://cdn/latest.json", "https://dl/app" };

    // Tampered artefact: signature was made over different bytes.
    {
        const m = try fx.manifest("1.3.0", good_sig, "");
        var mock: Mock = .{ .urls = urls, .bodies = &.{ m, "NEW-BINARY-BYTEZ" } };
        var state = makeState(&mock, fx.pubkey());
        defer state.deinit();
        _ = (try state.check()).?;
        try testing.expectError(error.BadSignature, state.downloadAndInstall());
        try testing.expectEqual(@as(usize, 0), mock.installed);
    }
    // Wrong public key.
    {
        const m = try fx.manifest("1.3.0", good_sig, "");
        var mock: Mock = .{ .urls = urls, .bodies = &.{ m, artefact } };
        var other: Fx = .{ .kp = verify.testKeyPair(8) };
        var state = makeState(&mock, other.pubkey());
        defer state.deinit();
        _ = (try state.check()).?;
        try testing.expectError(error.BadSignature, state.downloadAndInstall());
        try testing.expectEqual(@as(usize, 0), mock.installed);
    }
    // SHA-256 present but wrong.
    {
        const m = try fx.manifest("1.3.0", good_sig, ",\"sha256\":\"" ++ wrong_sha ++ "\"");
        var mock: Mock = .{ .urls = urls, .bodies = &.{ m, artefact } };
        var state = makeState(&mock, fx.pubkey());
        defer state.deinit();
        _ = (try state.check()).?;
        try testing.expectError(error.ChecksumMismatch, state.downloadAndInstall());
        try testing.expectEqual(@as(usize, 0), mock.installed);
    }
    // Older or equal manifest is never offered; a forced pending downgrade is refused.
    {
        const m = try fx.manifest("1.1.9", good_sig, "");
        var mock: Mock = .{ .urls = urls, .bodies = &.{ m, artefact } };
        var state = makeState(&mock, fx.pubkey());
        defer state.deinit();
        try testing.expect((try state.check()) == null);
        state.pending = .{ .version = "1.0.0", .current_version = "1.2.0", .target = "t", .download_url = "https://dl/app", .signature = good_sig };
        try testing.expectError(error.Downgrade, state.downloadAndInstall());
        try testing.expectEqual(@as(usize, 0), mock.installed);
    }
    // Malformed manifest, missing target, invalid version, every endpoint down, invalid key.
    {
        var mock: Mock = .{ .urls = &.{"https://cdn/latest.json"}, .bodies = &.{"{not json"} };
        var state = makeState(&mock, fx.pubkey());
        defer state.deinit();
        try testing.expectError(error.InvalidManifest, state.check());
        mock.bodies = &.{"{\"version\":\"9.0.0\",\"platforms\":{\"windows-x86_64\":{\"url\":\"u\",\"signature\":\"s\"}}}"};
        try testing.expectError(error.TargetNotFound, state.check());
        mock.bodies = &.{"{\"version\":\"latest\",\"platforms\":{}}"};
        try testing.expectError(error.InvalidVersion, state.check());
        mock.urls = &.{};
        mock.bodies = &.{};
        try testing.expectError(error.ConnectionFailed, state.check());
        state.options.pubkey = "garbage";
        try testing.expectError(error.InvalidPublicKey, state.check());
        state.options.transport = null;
        try testing.expectError(error.Unsupported, state.check());
    }
}

fn oomScenario(alloc: std.mem.Allocator, mock: *Mock, pubkey: []const u8) !void {
    var state = up.UpdaterState.init(alloc, testing.io, .{
        .current_version = "1.2.0",
        .target = "linux-x86_64",
        .endpoints = &.{"https://cdn/latest.json"},
        .pubkey = pubkey,
        .transport = mock.transport(),
        .installer = mock.installer(),
    });
    defer state.deinit();
    _ = (try state.check()).?;
    _ = (try state.check()).?; // replaces the pending update without leaking the first
    try state.downloadAndInstall();
}

test "updater survives every allocation failure without leaks" {
    var fx: Fx = .{ .kp = verify.testKeyPair(7) };
    const m = try fx.manifest("1.3.0", try fx.signature(artefact), "");
    var mock: Mock = .{ .urls = &.{ "https://cdn/latest.json", "https://dl/app" }, .bodies = &.{ m, artefact } };
    try testing.checkAllAllocationFailures(testing.allocator, oomScenario, .{ &mock, fx.pubkey() });
}

test "updater dispatches through rpc.Schema" {
    var fx: Fx = .{ .kp = verify.testKeyPair(7) };
    const m = try fx.manifest("1.3.0", try fx.signature(artefact), "");
    var mock: Mock = .{ .urls = &.{ "https://cdn/latest.json", "https://dl/app" }, .bodies = &.{ m, artefact } };
    var state = makeState(&mock, fx.pubkey());
    defer state.deinit();
    const S = rpc.Schema(.{ .updater = up.UpdaterCommands });
    var router = S.bind(.{ .updater = &state });
    var h = router.handler();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    var r1 = h.dispatch(testing.allocator, &ctx, "plugin:updater|check", "{}");
    defer r1.deinit();
    try testing.expect(std.mem.indexOf(u8, r1.body.slice(), "\"version\":\"1.3.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, r1.body.slice(), "\"currentVersion\":\"1.2.0\"") != null);
    var r2 = h.dispatch(testing.allocator, &ctx, "plugin:updater|download_and_install", "{}");
    defer r2.deinit();
    try testing.expectEqual(@as(u16, 200), r2.http_code);
    try testing.expectEqual(@as(usize, 1), mock.installed);
}
