//! Real loopback `std.Io.net` HTTP server E2E tests for `StdUpdaterTransport` + `AtomicFileInstaller`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const up = @import("mod.zig");
const verify = up.verify;
const StdUpdaterTransport = up.StdUpdaterTransport;
const AtomicFileInstaller = up.AtomicFileInstaller;

const UpdaterServer = struct {
    io: Io,
    listener: Io.net.Server,
    port: u16,
    manifest_json: []const u8,
    artifact_bytes: []const u8,
    max_requests: usize,
    thread: ?std.Thread = null,

    fn start(io: Io, manifest_json: []const u8, artifact_bytes: []const u8, max_requests: usize) !UpdaterServer {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const listener = try addr.listen(io, .{ .mode = .stream, .protocol = .tcp });
        return .{
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .manifest_json = manifest_json,
            .artifact_bytes = artifact_bytes,
            .max_requests = max_requests,
        };
    }

    fn spawn(self: *UpdaterServer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn stop(self: *UpdaterServer) void {
        if (self.thread) |t| t.join();
        self.listener.deinit(self.io);
    }

    fn run(self: *UpdaterServer) void {
        var served: usize = 0;
        while (served < self.max_requests) : (served += 1) {
            var stream = self.listener.accept(self.io) catch break;
            defer stream.close(self.io);
            var rbuf: [2048]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &rbuf);
            var writer = stream.writer(self.io, &wbuf);
            var srv = std.http.Server.init(&reader.interface, &writer.interface);
            var req = srv.receiveHead() catch continue;
            const hdrs = [_]std.http.Header{.{ .name = "connection", .value = "close" }};
            if (std.mem.eql(u8, req.head.target, "/redir-manifest")) {
                const redir = [_]std.http.Header{
                    .{ .name = "location", .value = "/latest.json" },
                    .{ .name = "connection", .value = "close" },
                };
                req.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &redir }) catch {};
            } else if (std.mem.eql(u8, req.head.target, "/redir-bin")) {
                const redir = [_]std.http.Header{
                    .{ .name = "location", .value = "/app.bin" },
                    .{ .name = "connection", .value = "close" },
                };
                req.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &redir }) catch {};
            } else if (std.mem.eql(u8, req.head.target, "/latest.json")) {
                req.respond(self.manifest_json, .{ .status = .ok, .keep_alive = false, .extra_headers = &hdrs }) catch {};
            } else if (std.mem.eql(u8, req.head.target, "/app.bin")) {
                req.respond(self.artifact_bytes, .{ .status = .ok, .keep_alive = false, .extra_headers = &hdrs }) catch {};
            } else {
                req.respond("missing", .{ .status = .not_found, .keep_alive = false, .extra_headers = &hdrs }) catch {};
            }
        }
    }
};

test "StdUpdaterTransport + AtomicFileInstaller: live loopback download, Ed25519+SHA256 verify, and atomic swap" {
    const new_bin = "#!/bin/sh\necho ziggurats-v2.0.0\n";
    const old_bin = "#!/bin/sh\necho ziggurats-v1.0.0\n";

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const target_path = try std.fmt.allocPrint(testing.allocator, "{s}/myapp", .{dir_path});
    defer testing.allocator.free(target_path);
    const backup_path = try std.fmt.allocPrint(testing.allocator, "{s}/myapp.bak", .{dir_path});
    defer testing.allocator.free(backup_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "myapp", .data = old_bin });

    // Deterministic Ed25519 keypair + minisign signature + SHA-256 hex.
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(7));
    var pub_buf: [64]u8 = undefined;
    const pubkey = verify.testMinisignPub(&pub_buf, kp, @splat(2));
    var sig_buf: [512]u8 = undefined;
    const sig_text = try verify.testMinisign(&sig_buf, kp, @splat(2), new_bin, "file:myapp");
    var wrap_buf: [1024]u8 = undefined;
    const sig_b64 = std.base64.standard.Encoder.encode(&wrap_buf, sig_text);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(new_bin, &digest, .{});
    const sha_hex = std.fmt.bytesToHex(digest, .lower);

    var srv = try UpdaterServer.start(testing.io, "", new_bin, 2);
    var manifest_buf: [2048]u8 = undefined;
    srv.manifest_json = try std.fmt.bufPrint(&manifest_buf,
        \\{{"version":"2.0.0","notes":"Live update","platforms":{{"linux-x86_64":
        \\{{"url":"http://127.0.0.1:{d}/app.bin","signature":"{s}","sha256":"{s}"}}}}}}
    , .{ srv.port, sig_b64, sha_hex });
    try srv.spawn();
    defer srv.stop();

    var transport = StdUpdaterTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    var installer: AtomicFileInstaller = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .target_path = target_path,
        .backup_path = backup_path,
        .make_executable = true,
    };

    var ep_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}/latest.json", .{srv.port});
    var state = up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.0.0",
        .target = "linux-x86_64",
        .endpoints = &.{endpoint},
        .pubkey = pubkey,
        .transport = transport.transport(),
        .installer = installer.installer(),
    });
    defer state.deinit();

    const info = (try state.check(testing.allocator)) orelse return error.TestUnexpectedResult;
    defer info.deinit(testing.allocator);
    try testing.expectEqualStrings("2.0.0", info.version);
    try state.downloadAndInstall();

    // Verify new binary replaced target atomically and old binary was preserved in backup.
    const installed = try tmp.dir.readFileAlloc(testing.io, "myapp", testing.allocator, .limited(1024));
    defer testing.allocator.free(installed);
    try testing.expectEqualStrings(new_bin, installed);

    const backed = try tmp.dir.readFileAlloc(testing.io, "myapp.bak", testing.allocator, .limited(1024));
    defer testing.allocator.free(backed);
    try testing.expectEqualStrings(old_bin, backed);
}

test "StdUpdaterTransport + AtomicFileInstaller: tampered bytes fail verification and leave target intact" {
    const good_bin = "GOOD-V2";
    const tampered = "EVIL-V2";
    const old_bin = "OLD-V1";

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const target_path = try std.fmt.allocPrint(testing.allocator, "{s}/myapp", .{dir_path});
    defer testing.allocator.free(target_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "myapp", .data = old_bin });

    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(9));
    var pub_buf: [64]u8 = undefined;
    const pubkey = verify.testMinisignPub(&pub_buf, kp, @splat(3));
    var sig_buf: [512]u8 = undefined;
    const sig_text = try verify.testMinisign(&sig_buf, kp, @splat(3), good_bin, "file:myapp");
    var wrap_buf: [1024]u8 = undefined;
    const sig_b64 = std.base64.standard.Encoder.encode(&wrap_buf, sig_text);

    var srv = try UpdaterServer.start(testing.io, "", tampered, 2);
    var manifest_buf: [2048]u8 = undefined;
    srv.manifest_json = try std.fmt.bufPrint(&manifest_buf,
        \\{{"version":"2.0.0","platforms":{{"linux-x86_64":
        \\{{"url":"http://127.0.0.1:{d}/app.bin","signature":"{s}"}}}}}}
    , .{ srv.port, sig_b64 });
    try srv.spawn();
    defer srv.stop();

    var transport = StdUpdaterTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    var installer: AtomicFileInstaller = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .target_path = target_path,
        .make_executable = false,
    };

    var ep_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}/latest.json", .{srv.port});
    var state = up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.0.0",
        .target = "linux-x86_64",
        .endpoints = &.{endpoint},
        .pubkey = pubkey,
        .transport = transport.transport(),
        .installer = installer.installer(),
    });
    defer state.deinit();

    const info = (try state.check(testing.allocator)) orelse return error.TestUnexpectedResult;
    defer info.deinit(testing.allocator);
    try testing.expectError(error.BadSignature, state.downloadAndInstall());

    const still_old = try tmp.dir.readFileAlloc(testing.io, "myapp", testing.allocator, .limited(1024));
    defer testing.allocator.free(still_old);
    try testing.expectEqualStrings(old_bin, still_old);
}

fn expectNoTempFiles(tmp: *std.testing.TmpDir) !void {
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.indexOf(u8, entry.name, up.fs_installer.temp_suffix) != null) return error.TestUnexpectedResult;
    }
}

test "StdUpdaterTransport + AtomicFileInstaller: 64 KiB multi-chunk streaming install and tampered abort leave zero temp files" {
    const payload_len = 64 * 1024 + 513;
    const good_payload = try testing.allocator.alloc(u8, payload_len);
    defer testing.allocator.free(good_payload);
    for (good_payload, 0..) |*b, i| b.* = @intCast((i * 31 + 7) & 0xff);

    const old_bin = "OLD-64K-BASELINE";

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const target_path = try std.fmt.allocPrint(testing.allocator, "{s}/myapp", .{dir_path});
    defer testing.allocator.free(target_path);
    const backup_path = try std.fmt.allocPrint(testing.allocator, "{s}/myapp.bak", .{dir_path});
    defer testing.allocator.free(backup_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "myapp", .data = old_bin });

    const kp = verify.testKeyPair(11);
    var pub_buf: [64]u8 = undefined;
    const pubkey = verify.testMinisignPub(&pub_buf, kp, @splat(4));
    var sig_buf: [512]u8 = undefined;
    const sig_text = try verify.testMinisignPrehashed(&sig_buf, kp, @splat(4), good_payload, "file:myapp-64k");
    var wrap_buf: [1024]u8 = undefined;
    const sig_b64 = std.base64.standard.Encoder.encode(&wrap_buf, sig_text);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(good_payload, &digest, .{});
    const sha_hex = std.fmt.bytesToHex(digest, .lower);

    // 1. Tampered 64 KiB stream (flipped final byte after multiple 16 KiB chunks): must abort cleanly.
    {
        const bad_payload = try testing.allocator.dupe(u8, good_payload);
        defer testing.allocator.free(bad_payload);
        bad_payload[bad_payload.len - 1] ^= 0xff;

        var srv = try UpdaterServer.start(testing.io, "", bad_payload, 2);
        var manifest_buf: [2048]u8 = undefined;
        srv.manifest_json = try std.fmt.bufPrint(&manifest_buf,
            \\{{"version":"2.0.0","platforms":{{"linux-x86_64":
            \\{{"url":"http://127.0.0.1:{d}/app.bin","signature":"{s}","sha256":"{s}"}}}}}}
        , .{ srv.port, sig_b64, sha_hex });
        try srv.spawn();
        defer srv.stop();

        var transport = StdUpdaterTransport.init(testing.allocator, testing.io);
        defer transport.deinit();
        var installer: AtomicFileInstaller = .{
            .io = testing.io,
            .allocator = testing.allocator,
            .target_path = target_path,
            .backup_path = backup_path,
            .make_executable = false,
        };
        var ep_buf: [64]u8 = undefined;
        const endpoint = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}/latest.json", .{srv.port});
        var state = up.UpdaterState.init(testing.allocator, testing.io, .{
            .current_version = "1.0.0",
            .target = "linux-x86_64",
            .endpoints = &.{endpoint},
            .pubkey = pubkey,
            .transport = transport.transport(),
            .installer = installer.installer(),
        });
        defer state.deinit();

        const info = (try state.check(testing.allocator)) orelse return error.TestUnexpectedResult;
        defer info.deinit(testing.allocator);
        try testing.expectError(error.ChecksumMismatch, state.downloadAndInstall());

        const intact = try tmp.dir.readFileAlloc(testing.io, "myapp", testing.allocator, .limited(1024));
        defer testing.allocator.free(intact);
        try testing.expectEqualStrings(old_bin, intact);
        try expectNoTempFiles(&tmp);
    }

    // 2. Valid 64 KiB stream: enforces TooLarge if cap is smaller, otherwise installs & backs up cleanly.
    {
        var srv = try UpdaterServer.start(testing.io, "", good_payload, 3);
        var manifest_buf: [2048]u8 = undefined;
        srv.manifest_json = try std.fmt.bufPrint(&manifest_buf,
            \\{{"version":"2.0.0","platforms":{{"linux-x86_64":
            \\{{"url":"http://127.0.0.1:{d}/app.bin","signature":"{s}","sha256":"{s}"}}}}}}
        , .{ srv.port, sig_b64, sha_hex });
        try srv.spawn();
        defer srv.stop();

        var transport = StdUpdaterTransport.init(testing.allocator, testing.io);
        defer transport.deinit();
        var installer: AtomicFileInstaller = .{
            .io = testing.io,
            .allocator = testing.allocator,
            .target_path = target_path,
            .backup_path = backup_path,
            .make_executable = true,
        };
        var ep_buf: [64]u8 = undefined;
        const endpoint = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}/latest.json", .{srv.port});
        var state = up.UpdaterState.init(testing.allocator, testing.io, .{
            .current_version = "1.0.0",
            .target = "linux-x86_64",
            .endpoints = &.{endpoint},
            .pubkey = pubkey,
            .transport = transport.transport(),
            .installer = installer.installer(),
            .max_download_bytes = 1024,
        });
        defer state.deinit();

        const info = (try state.check(testing.allocator)) orelse return error.TestUnexpectedResult;
        defer info.deinit(testing.allocator);
        try testing.expectError(error.TooLarge, state.downloadAndInstall());
        try expectNoTempFiles(&tmp);

        state.options.max_download_bytes = 128 * 1024;
        try state.downloadAndInstall();

        const installed = try tmp.dir.readFileAlloc(testing.io, "myapp", testing.allocator, .limited(payload_len + 16));
        defer testing.allocator.free(installed);
        try testing.expectEqualSlices(u8, good_payload, installed);

        const backed = try tmp.dir.readFileAlloc(testing.io, "myapp.bak", testing.allocator, .limited(1024));
        defer testing.allocator.free(backed);
        try testing.expectEqualStrings(old_bin, backed);
        try expectNoTempFiles(&tmp);
    }
}

test "StdUpdaterTransport + AtomicFileInstaller: chunked stream exceeding max_bytes aborts mid-stream without temp leak" {
    const old_bin = "CHUNKED-ORIG";
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const target_path = try std.fmt.allocPrint(testing.allocator, "{s}/myapp", .{dir_path});
    defer testing.allocator.free(target_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "myapp", .data = old_bin });

    const kp = verify.testKeyPair(13);
    var pub_buf: [64]u8 = undefined;
    const pubkey = verify.testMinisignPub(&pub_buf, kp, @splat(5));
    var sig_buf: [512]u8 = undefined;
    const sig_text = try verify.testMinisign(&sig_buf, kp, @splat(5), "anything", "file:myapp");
    var wrap_buf: [1024]u8 = undefined;
    const sig_b64 = std.base64.standard.Encoder.encode(&wrap_buf, sig_text);

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer listener.deinit(testing.io);
    const port = listener.socket.address.getPort();

    var manifest_buf: [2048]u8 = undefined;
    const manifest_json = try std.fmt.bufPrint(&manifest_buf,
        \\{{"version":"2.0.0","platforms":{{"linux-x86_64":
        \\{{"url":"http://127.0.0.1:{d}/chunked.bin","signature":"{s}"}}}}}}
    , .{ port, sig_b64 });

    const ChunkedSrv = struct {
        listener: *Io.net.Server,
        io: Io,
        manifest: []const u8,
        fn run(self: *@This()) void {
            for (0..2) |idx| {
                var stream = self.listener.accept(self.io) catch break;
                defer stream.close(self.io);
                var rbuf: [1024]u8 = undefined;
                var wbuf: [2048]u8 = undefined;
                var reader = stream.reader(self.io, &rbuf);
                var writer = stream.writer(self.io, &wbuf);
                var srv = std.http.Server.init(&reader.interface, &writer.interface);
                var req = srv.receiveHead() catch continue;
                if (idx == 0) {
                    const hdrs = [_]std.http.Header{.{ .name = "connection", .value = "close" }};
                    req.respond(self.manifest, .{ .status = .ok, .keep_alive = false, .extra_headers = &hdrs }) catch {};
                } else {
                    writer.interface.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n") catch continue;
                    const c1: [1024]u8 = @splat('A');
                    writer.interface.writeAll("400\r\n") catch continue;
                    writer.interface.writeAll(&c1) catch continue;
                    writer.interface.writeAll("\r\n400\r\n") catch continue;
                    writer.interface.writeAll(&c1) catch continue;
                    writer.interface.writeAll("\r\n0\r\n\r\n") catch continue;
                    writer.interface.flush() catch {};
                }
            }
        }
    };

    var ctx_srv: ChunkedSrv = .{ .listener = &listener, .io = testing.io, .manifest = manifest_json };
    const th = try std.Thread.spawn(.{}, ChunkedSrv.run, .{&ctx_srv});
    defer th.join();

    var transport = StdUpdaterTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    var installer: AtomicFileInstaller = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .target_path = target_path,
        .make_executable = false,
    };
    var ep_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}/latest.json", .{port});
    var state = up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.0.0",
        .target = "linux-x86_64",
        .endpoints = &.{endpoint},
        .pubkey = pubkey,
        .transport = transport.transport(),
        .installer = installer.installer(),
        .max_download_bytes = 1500,
    });
    defer state.deinit();

    const info = (try state.check(testing.allocator)) orelse return error.TestUnexpectedResult;
    defer info.deinit(testing.allocator);
    try testing.expectError(error.TooLarge, state.downloadAndInstall());

    const intact = try tmp.dir.readFileAlloc(testing.io, "myapp", testing.allocator, .limited(1024));
    defer testing.allocator.free(intact);
    try testing.expectEqualStrings(old_bin, intact);
    try expectNoTempFiles(&tmp);
}

test "StdUpdaterTransport + AtomicFileInstaller: follows 302 redirects on manifest and streamed artefact" {
    const old_bin = "OLD-REDIR";
    const new_bin_len = 20 * 1024;
    const new_bin = try testing.allocator.alloc(u8, new_bin_len);
    defer testing.allocator.free(new_bin);
    for (new_bin, 0..) |*b, i| b.* = @intCast((i * 17 + 5) & 0xff);

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const target_path = try std.fmt.allocPrint(testing.allocator, "{s}/myapp", .{dir_path});
    defer testing.allocator.free(target_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "myapp", .data = old_bin });

    const kp = verify.testKeyPair(19);
    var pub_buf: [64]u8 = undefined;
    const pubkey = verify.testMinisignPub(&pub_buf, kp, @splat(6));
    var sig_buf: [512]u8 = undefined;
    const sig_text = try verify.testMinisign(&sig_buf, kp, @splat(6), new_bin, "file:redir");
    var wrap_buf: [1024]u8 = undefined;
    const sig_b64 = std.base64.standard.Encoder.encode(&wrap_buf, sig_text);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(new_bin, &digest, .{});
    const sha_hex = std.fmt.bytesToHex(digest, .lower);

    // 4 requests: /redir-manifest -> /latest.json -> /redir-bin -> /app.bin
    var srv = try UpdaterServer.start(testing.io, "", new_bin, 4);
    var manifest_buf: [2048]u8 = undefined;
    srv.manifest_json = try std.fmt.bufPrint(&manifest_buf,
        \\{{"version":"2.1.0","platforms":{{"linux-x86_64":
        \\{{"url":"http://127.0.0.1:{d}/redir-bin","signature":"{s}","sha256":"{s}"}}}}}}
    , .{ srv.port, sig_b64, sha_hex });
    try srv.spawn();
    defer srv.stop();

    var transport = StdUpdaterTransport.init(testing.allocator, testing.io);
    defer transport.deinit();
    var installer: AtomicFileInstaller = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .target_path = target_path,
        .make_executable = false,
    };

    var ep_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}/redir-manifest", .{srv.port});
    var state = up.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.0.0",
        .target = "linux-x86_64",
        .endpoints = &.{endpoint},
        .pubkey = pubkey,
        .transport = transport.transport(),
        .installer = installer.installer(),
    });
    defer state.deinit();

    const info = (try state.check(testing.allocator)) orelse return error.TestUnexpectedResult;
    defer info.deinit(testing.allocator);
    try testing.expectEqualStrings("2.1.0", info.version);
    try state.downloadAndInstall();

    const installed = try tmp.dir.readFileAlloc(testing.io, "myapp", testing.allocator, .limited(new_bin_len + 16));
    defer testing.allocator.free(installed);
    try testing.expectEqualSlices(u8, new_bin, installed);
    try expectNoTempFiles(&tmp);
}
