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
        const info = (try state.check(testing.allocator)).?;
        defer info.deinit(testing.allocator);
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
        const info = (try state.check(testing.allocator)).?;
        defer info.deinit(testing.allocator);
        try testing.expectError(error.BadSignature, state.downloadAndInstall());
        try testing.expectEqual(@as(usize, 0), mock.installed);
    }
    // SHA-256 present but wrong.
    {
        const m = try fx.manifest("1.3.0", good_sig, ",\"sha256\":\"" ++ wrong_sha ++ "\"");
        var mock: Mock = .{ .urls = urls, .bodies = &.{ m, artefact } };
        var state = makeState(&mock, fx.pubkey());
        defer state.deinit();
        const info = (try state.check(testing.allocator)).?;
        defer info.deinit(testing.allocator);
        try testing.expectError(error.ChecksumMismatch, state.downloadAndInstall());
        try testing.expectEqual(@as(usize, 0), mock.installed);
    }
    // Older or equal manifest is never offered; a forced pending downgrade is refused.
    {
        const m = try fx.manifest("1.1.9", good_sig, "");
        var mock: Mock = .{ .urls = urls, .bodies = &.{ m, artefact } };
        var state = makeState(&mock, fx.pubkey());
        defer state.deinit();
        try testing.expect((try state.check(testing.allocator)) == null);
        state.pending = .{ .version = "1.0.0", .current_version = "1.2.0", .target = "t", .download_url = "https://dl/app", .signature = good_sig };
        try testing.expectError(error.Downgrade, state.downloadAndInstall());
        try testing.expectEqual(@as(usize, 0), mock.installed);
    }
    // Malformed manifest, missing target, invalid version, every endpoint down, invalid key.
    {
        var mock: Mock = .{ .urls = &.{"https://cdn/latest.json"}, .bodies = &.{"{not json"} };
        var state = makeState(&mock, fx.pubkey());
        defer state.deinit();
        try testing.expectError(error.InvalidManifest, state.check(testing.allocator));
        mock.bodies = &.{"{\"version\":\"9.0.0\",\"platforms\":{\"windows-x86_64\":{\"url\":\"u\",\"signature\":\"s\"}}}"};
        try testing.expectError(error.TargetNotFound, state.check(testing.allocator));
        mock.bodies = &.{"{\"version\":\"latest\",\"platforms\":{}}"};
        try testing.expectError(error.InvalidVersion, state.check(testing.allocator));
        mock.urls = &.{};
        mock.bodies = &.{};
        try testing.expectError(error.ConnectionFailed, state.check(testing.allocator));
        state.options.pubkey = "garbage";
        try testing.expectError(error.InvalidPublicKey, state.check(testing.allocator));
        state.options.transport = null;
        try testing.expectError(error.Unsupported, state.check(testing.allocator));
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
    const info1 = (try state.check(alloc)).?;
    info1.deinit(alloc);
    const info2 = (try state.check(alloc)).?; // replaces the pending update without leaking the first
    info2.deinit(alloc);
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

test "updater concurrent check() + downloadAndInstall() has 0 UAF, 0 leaks, and preserves newer pending_gen" {
    var fx1: Fx = .{ .kp = verify.testKeyPair(7) };
    const bin_130 = "BINARY-V130";
    const m_130 = try fx1.manifest("1.3.0", try fx1.signature(bin_130), "");

    var fx2: Fx = .{ .kp = verify.testKeyPair(7) };
    const bin_140 = "BINARY-V140";
    var m_140_buf: [2048]u8 = undefined;
    const m_140 = try std.fmt.bufPrint(&m_140_buf,
        \\{{"version":"1.4.0","notes":"Newer","platforms":{{"linux-x86_64":
        \\{{"url":"https://dl/app140","signature":"{s}"}}}}}}
    , .{try fx2.signature(bin_140)});

    const ConcurrentFixture = struct {
        manifest_idx: std.atomic.Value(u8) = .init(0),
        download_entered: std.atomic.Value(bool) = .init(false),
        newer_checked: std.atomic.Value(bool) = .init(false),
        m1: []const u8,
        m2: []const u8,
        b1: []const u8,
        b2: []const u8,
        installed_130: usize = 0,
        installed_140: usize = 0,

        fn get(ctx: ?*anyopaque, a: std.mem.Allocator, url: []const u8, _: usize) up.TransportError![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, url, "https://cdn/latest.json")) {
                const idx = self.manifest_idx.load(.acquire);
                return a.dupe(u8, if (idx == 0) self.m1 else self.m2);
            }
            if (std.mem.eql(u8, url, "https://dl/app")) {
                // Signal check() thread and wait until pending_arena for 1.3.0 is replaced by 1.4.0.
                self.download_entered.store(true, .release);
                while (!self.newer_checked.load(.acquire)) std.Thread.yield() catch {};
                return a.dupe(u8, self.b1);
            }
            if (std.mem.eql(u8, url, "https://dl/app140")) {
                return a.dupe(u8, self.b2);
            }
            return error.ConnectionFailed;
        }

        fn install(ctx: ?*anyopaque, bytes: []const u8, version: []const u8) up.InstallError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, version, "1.3.0") and std.mem.eql(u8, bytes, self.b1)) {
                self.installed_130 += 1;
            } else if (std.mem.eql(u8, version, "1.4.0") and std.mem.eql(u8, bytes, self.b2)) {
                self.installed_140 += 1;
            } else {
                return error.InstallFailed;
            }
        }
    };

    var cf: ConcurrentFixture = .{ .m1 = m_130, .m2 = m_140, .b1 = bin_130, .b2 = bin_140 };
    var state = up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.2.0",
        .target = "linux-x86_64",
        .endpoints = &.{"https://cdn/latest.json"},
        .pubkey = fx1.pubkey(),
        .transport = .{ .ctx = &cf, .vtable = &.{ .get = ConcurrentFixture.get } },
        .installer = .{ .ctx = &cf, .install = ConcurrentFixture.install },
    });
    defer state.deinit();

    const first = (try state.check(testing.allocator)).?;
    defer first.deinit(testing.allocator);
    try testing.expectEqualStrings("1.3.0", first.version);

    // Switch manifest to 1.4.0 for the concurrent check() thread while downloadAndInstall() runs 1.3.0.
    cf.manifest_idx.store(1, .release);

    const ThreadCtx = struct {
        state: *up.UpdaterState,
        cf: *ConcurrentFixture,
        err_seen: std.atomic.Value(bool) = .init(false),

        fn checker(tc: *@This()) void {
            while (!tc.cf.download_entered.load(.acquire)) std.Thread.yield() catch {};
            const info = (tc.state.check(testing.allocator) catch {
                tc.err_seen.store(true, .release);
                tc.cf.newer_checked.store(true, .release);
                return;
            }) orelse {
                tc.err_seen.store(true, .release);
                tc.cf.newer_checked.store(true, .release);
                return;
            };
            defer info.deinit(testing.allocator);
            if (!std.mem.eql(u8, info.version, "1.4.0")) tc.err_seen.store(true, .release);
            tc.cf.newer_checked.store(true, .release);
        }
    };
    var tc: ThreadCtx = .{ .state = &state, .cf = &cf };
    const th = try std.Thread.spawn(.{}, ThreadCtx.checker, .{&tc});
    try state.downloadAndInstall();
    th.join();

    try testing.expect(!tc.err_seen.load(.acquire));
    try testing.expectEqual(@as(usize, 1), cf.installed_130);
    // pending_gen changed during 1.3.0 install, so 1.4.0 must STILL be pending.
    try testing.expect(state.pending != null);
    try testing.expectEqualStrings("1.4.0", state.pending.?.version);

    try state.downloadAndInstall();
    try testing.expectEqual(@as(usize, 1), cf.installed_140);
    try testing.expect(state.pending == null);
}

test "updater streaming path (get_stream + begin_staged) survives every OOM without leaks and aborts cleanly" {
    const StreamMock = struct {
        manifest_bytes: []const u8,
        payload_bytes: []const u8,
        aborted: usize = 0,
        committed: usize = 0,
        staged_slot: Staged = undefined,

        const StreamMockAlias = @This();
        const Staged = struct {
            parent: *StreamMockAlias,
            written: usize = 0,
            fn write(ctx: ?*anyopaque, chunk: []const u8) up.InstallError!void {
                const s: *@This() = @ptrCast(@alignCast(ctx.?));
                s.written += chunk.len;
            }
            fn commit(ctx: ?*anyopaque) up.InstallError!void {
                const s: *@This() = @ptrCast(@alignCast(ctx.?));
                s.parent.committed += 1;
            }
            fn abort(ctx: ?*anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ctx.?));
                s.parent.aborted += 1;
            }
        };

        fn get(ctx: ?*anyopaque, a: std.mem.Allocator, url: []const u8, _: usize) up.TransportError![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, url, "https://cdn/latest.json")) return a.dupe(u8, self.manifest_bytes);
            return error.ConnectionFailed;
        }

        fn getStream(ctx: ?*anyopaque, url: []const u8, max_bytes: usize, sink: up.ChunkSink) up.UpdaterError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!std.mem.eql(u8, url, "https://dl/app")) return error.ConnectionFailed;
            if (self.payload_bytes.len > max_bytes) return error.TooLarge;
            var i: usize = 0;
            while (i < self.payload_bytes.len) {
                const end = @min(i + 5, self.payload_bytes.len);
                try sink.write(sink.ctx, self.payload_bytes[i..end]);
                i = end;
            }
        }

        fn install(_: ?*anyopaque, _: []const u8, _: []const u8) up.InstallError!void {
            return error.InstallFailed;
        }

        fn beginStaged(ctx: ?*anyopaque, _: []const u8) up.InstallError!up.StagedFile {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.staged_slot = .{ .parent = self };
            return .{
                .ctx = &self.staged_slot,
                .vtable = &.{ .write = Staged.write, .commit = Staged.commit, .abort = Staged.abort },
            };
        }
    };

    const Scenario = struct {
        fn run(alloc: std.mem.Allocator, sm: *StreamMock, pubkey: []const u8) !void {
            var state = up.UpdaterState.init(alloc, testing.io, .{
                .current_version = "1.2.0",
                .target = "linux-x86_64",
                .endpoints = &.{"https://cdn/latest.json"},
                .pubkey = pubkey,
                .transport = .{
                    .ctx = sm,
                    .vtable = &.{ .get = StreamMock.get, .get_stream = StreamMock.getStream },
                },
                .installer = .{
                    .ctx = sm,
                    .install = StreamMock.install,
                    .begin_staged = StreamMock.beginStaged,
                },
            });
            defer state.deinit();
            const info = (try state.check(alloc)).?;
            info.deinit(alloc);
            try state.downloadAndInstall();
        }
    };

    var fx: Fx = .{ .kp = verify.testKeyPair(7) };
    const m = try fx.manifest("1.3.0", try fx.signature(artefact), "");
    var sm: StreamMock = .{ .manifest_bytes = m, .payload_bytes = artefact, .staged_slot = undefined };
    try testing.checkAllAllocationFailures(testing.allocator, Scenario.run, .{ &sm, fx.pubkey() });
    try testing.expectEqual(@as(usize, 1), sm.committed);

    // Tampered stream must call abort() and never commit().
    var bad_sm: StreamMock = .{ .manifest_bytes = m, .payload_bytes = "TAMPERED-PAYLOAD", .staged_slot = undefined };
    var bad_state = up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.2.0",
        .target = "linux-x86_64",
        .endpoints = &.{"https://cdn/latest.json"},
        .pubkey = fx.pubkey(),
        .transport = .{ .ctx = &bad_sm, .vtable = &.{ .get = StreamMock.get, .get_stream = StreamMock.getStream } },
        .installer = .{ .ctx = &bad_sm, .install = StreamMock.install, .begin_staged = StreamMock.beginStaged },
    });
    defer bad_state.deinit();
    const info = (try bad_state.check(testing.allocator)).?;
    defer info.deinit(testing.allocator);
    try testing.expectError(error.BadSignature, bad_state.downloadAndInstall());
    try testing.expectEqual(@as(usize, 0), bad_sm.committed);
    try testing.expectEqual(@as(usize, 1), bad_sm.aborted);
}

test "updater concurrent downloadAndInstall rejects second call with InstallInProgress and resets clean" {
    var fx: Fx = .{ .kp = verify.testKeyPair(12) };
    const m = try fx.manifest("2.0.0", try fx.signature(artefact), "");
    const SlowMock = struct {
        manifest_bytes: []const u8,
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        installed: usize = 0,

        fn get(ctx: ?*anyopaque, a: std.mem.Allocator, url: []const u8, _: usize) up.TransportError![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, url, "https://cdn/latest.json")) return a.dupe(u8, self.manifest_bytes);
            self.entered.store(true, .release);
            while (!self.release.load(.acquire)) std.Thread.yield() catch {};
            return a.dupe(u8, artefact);
        }

        fn install(ctx: ?*anyopaque, _: []const u8, _: []const u8) up.InstallError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.installed += 1;
        }
    };
    var sm: SlowMock = .{ .manifest_bytes = m };
    var state = up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.2.0",
        .target = "linux-x86_64",
        .endpoints = &.{"https://cdn/latest.json"},
        .pubkey = fx.pubkey(),
        .transport = .{ .ctx = &sm, .vtable = &.{ .get = SlowMock.get } },
        .installer = .{ .ctx = &sm, .install = SlowMock.install },
    });
    defer state.deinit();

    const info = (try state.check(testing.allocator)).?;
    defer info.deinit(testing.allocator);

    const Runner = struct {
        state: *up.UpdaterState,
        err: ?up.UpdaterError = null,
        fn run(r: *@This()) void {
            r.state.downloadAndInstall() catch |e| {
                r.err = e;
            };
        }
    };
    var r1: Runner = .{ .state = &state };
    const t1 = try std.Thread.spawn(.{}, Runner.run, .{&r1});
    while (!sm.entered.load(.acquire)) std.Thread.yield() catch {};

    try testing.expectError(error.InstallInProgress, state.downloadAndInstall());
    sm.release.store(true, .release);
    t1.join();

    try testing.expect(r1.err == null);
    try testing.expectEqual(@as(usize, 1), sm.installed);
    try testing.expectError(error.NoPendingUpdate, state.downloadAndInstall());
}
