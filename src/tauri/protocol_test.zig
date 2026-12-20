//! Unit & Adversarial Security/Performance Tests for `ProtocolRouter` (`src/tauri/protocol_test.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const web = @import("zts_web");
const core = @import("zts_core");
const rpc = @import("zts_rpc");

const protocol = @import("protocol.zig");
const protocol_asset = @import("protocol_asset.zig");
const isolation = @import("isolation.zig");
const acl = @import("acl.zig");
const asset_scope = @import("asset_scope.zig");

const ProtocolRouter = protocol.ProtocolRouter;
const IncomingSchemeRequest = protocol.IncomingSchemeRequest;
const HeaderPair = protocol.HeaderPair;
const SchemeKind = protocol.SchemeKind;
const classifyUri = protocol.classifyUri;

fn hasHeader(hdrs: []const HeaderPair, name: []const u8, value: []const u8) bool {
    for (hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name) and std.mem.eql(u8, h.value, value)) return true;
    }
    return false;
}

test "ProtocolRouter freezes prototypes in the inline HTML bootstrap when enabled" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const assets: web.Assets = .{
        .entries = &.{.{
            .path = "/index.html",
            .bytes = "<html><head><script>appStart()</script></head><body></body></html>",
        }},
    };

    for ([_]bool{ false, true }) |freeze_prototype| {
        const router = ProtocolRouter.init(testing.allocator, testing.io, .{
            .invoke_key = "k",
            .assets = &assets,
            .inject_bootstrap_into_html = true,
            .freeze_prototype = freeze_prototype,
        }, bound.handler());

        var response = router.handleRequest(rec.host(), .{
            .window_id = win,
            .method = "GET",
            .uri = "tauri://localhost/index.html",
        });
        defer response.body.deinit();
        try testing.expectEqual(@as(u16, 200), response.status_code);
        const html = response.body.slice();
        try testing.expect(std.mem.indexOf(u8, html, "__TAURI_INTERNALS__") != null);
        const freeze_at = std.mem.indexOf(u8, html, "Object.freeze(Object.prototype)");
        try testing.expectEqual(freeze_prototype, freeze_at != null);
        if (freeze_at) |at| {
            const app_at = std.mem.indexOf(u8, html, "<script>appStart()</script>").?;
            try testing.expect(at < app_at);
        }
    }
}

test "ProtocolRouter skips bootstrap generation completely on non-HTML assets (0 allocs)" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/index.html", .bytes = "<html><head></head><body>Hi</body></html>" },
            .{ .path = "/app.js", .bytes = "console.log('ok');" },
            .{ .path = "/style.css", .bytes = "body{color:red}" },
            .{ .path = "/module.wasm", .bytes = "\x00asm\x01\x00\x00\x00" },
        },
    };

    // FailingAllocator with 0 budget proves NO bootstrap HTML is allocated for non-HTML static assets!
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const router = ProtocolRouter.init(failing.allocator(), testing.io, .{
        .invoke_key = "k",
        .assets = &assets,
        .inject_bootstrap_into_html = true,
    }, bound.handler());

    for ([_][]const u8{
        "tauri://localhost/app.js",
        "tauri://localhost/style.css?v=1",
        "tauri://localhost/module.wasm",
    }) |uri| {
        var resp = router.handleRequest(rec.host(), .{
            .window_id = win,
            .method = "GET",
            .uri = uri,
        });
        defer resp.body.deinit();
        try testing.expectEqual(@as(u16, 200), resp.status_code);
        try testing.expect(std.mem.indexOf(u8, resp.body.slice(), "__TAURI_INTERNALS__") == null);
    }
    try testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try testing.expect(protocol_asset.mayResolveToHtml("/"));
    try testing.expect(protocol_asset.mayResolveToHtml("/deep/route"));
    try testing.expect(protocol_asset.mayResolveToHtml("/index.html"));
    try testing.expect(!protocol_asset.mayResolveToHtml("/app.js"));
    try testing.expect(!protocol_asset.mayResolveToHtml("/img/logo.png?size=2"));
}

test "classifyUri requires exact localhost host for custom schemes and rejects smuggling" {
    try testing.expectEqual(SchemeKind.tauri, classifyUri("tauri://localhost/index.html").kind);
    try testing.expectEqual(SchemeKind.ipc, classifyUri("ipc://LOCALHOST/greet").kind);
    try testing.expectEqual(SchemeKind.asset, classifyUri("asset://localhost/a.png").kind);
    try testing.expectEqual(SchemeKind.isolation, classifyUri("isolation://localhost/index.html").kind);
    try testing.expectEqual(SchemeKind.isolation, classifyUri("http://isolation.localhost/index.html").kind);

    // Non-localhost custom scheme hosts, ports, userinfo, and suffixes MUST classify as unknown!
    for ([_][]const u8{
        "tauri://evil.example/index.html",
        "ipc://evil.example/greet",
        "asset://attacker/etc/passwd",
        "isolation://evil.com/index.html",
        "tauri://localhost.evil/index.html",
        "ipc://user@localhost/greet",
        "tauri://localhost:8080/index.html",
        "http://tauri.localhost.evil/index.html",
        "http://ipc.localhost:9999/greet",
    }) |hostile| {
        try testing.expectEqual(SchemeKind.unknown, classifyUri(hostile).kind);
    }
}

test "ProtocolRouter enforces Invoke-Key & Origin, percent-decodes plugin commands, and blocks asset traversal" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const AppCmds = struct {
        /// Echoes the invoked name to prove dispatch reached the handler.
        pub fn greet(args: struct { who: []const u8 }) []const u8 {
            return args.who;
        }
    };
    const S = rpc.Schema(.{ .root = AppCmds });
    var bound = S.bind(.{});
    const assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/index.html", .bytes = "<html><head></head><body>Hi</body></html>" },
            .{ .path = "/voice.bin", .bytes = "0123456789ABCDEF" },
        },
    };

    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "super-secret-invoke-key",
        .acl_fallback = .allow_all_insecure,
        .assets = &assets,
        .inject_bootstrap_into_html = true,
        .asset_allow_globs = &.{"allowed/**"},
    }, bound.handler());

    var bad_key = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &.{.{ .name = "Tauri-Invoke-Key", .value = "wrong-key" }},
        .body = "{\"who\":\"attacker\"}",
    });
    defer bad_key.body.deinit();
    try testing.expectEqual(@as(u16, 403), bad_key.status_code);
    try testing.expectEqualStrings("error", bad_key.tauri_response.?);

    var bad_origin = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &.{
            .{ .name = "Tauri-Invoke-Key", .value = "super-secret-invoke-key" },
            .{ .name = "Origin", .value = "https://evil.example" },
        },
        .body = "{\"who\":\"attacker\"}",
    });
    defer bad_origin.body.deinit();
    try testing.expectEqual(@as(u16, 403), bad_origin.status_code);

    var ok_ipc = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "http://ipc.localhost/greet",
        .headers = &.{
            .{ .name = "Tauri-Invoke-Key", .value = "super-secret-invoke-key" },
            .{ .name = "Origin", .value = "http://tauri.localhost" },
        },
        .body = "{\"who\":\"Z-Ts\"}",
    });
    defer ok_ipc.body.deinit();
    try testing.expectEqual(@as(u16, 200), ok_ipc.status_code);
    try testing.expectEqualStrings("ok", ok_ipc.tauri_response.?);
    try testing.expectEqualStrings("\"Z-Ts\"", ok_ipc.body.slice());

    var html_res = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/deep/route",
    });
    defer html_res.body.deinit();
    try testing.expectEqual(@as(u16, 200), html_res.status_code);
    try testing.expect(std.mem.indexOf(u8, html_res.body.slice(), "__TAURI_INTERNALS__") != null);

    var range_res = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/voice.bin",
        .headers = &.{.{ .name = "Range", .value = "bytes=4-9" }},
    });
    defer range_res.body.deinit();
    try testing.expectEqual(@as(u16, 206), range_res.status_code);
    try testing.expectEqualStrings("456789", range_res.body.slice());

    var trav = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed%2F..%2F..%2Fetc%2Fpasswd",
    });
    defer trav.body.deinit();
    try testing.expectEqual(@as(u16, 403), trav.status_code);
}

test "isolation mode decrypts bound-AAD envelopes, rejects plaintext and replays, and hardens iframe script" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });
    const AppCmds = struct {
        /// Echoes the decrypted name.
        pub fn greet(args: struct { who: []const u8 }) []const u8 {
            return args.who;
        }
    };
    const S = rpc.Schema(.{ .root = AppCmds });
    var bound = S.bind(.{});
    const key = try isolation.generateKey(testing.io);
    const other_key = try isolation.generateKey(testing.io);
    const nonce: isolation.Nonce = .{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 42, 43 };
    var replay: isolation.ReplayGuard = .{};
    const assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/index.html", .bytes = "<html><head></head><body>app</body></html>" },
            .{ .path = "/isolation/index.html", .bytes = "<html><head></head><body>isolated</body></html>" },
        },
    };
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "iso-key",
        .acl_fallback = .allow_all_insecure,
        .assets = &assets,
        .inject_bootstrap_into_html = true,
        .isolation_key = key,
        .isolation_replay = &replay,
    }, bound.handler());

    const headers = [_]HeaderPair{
        .{ .name = "Tauri-Invoke-Key", .value = "iso-key" },
        .{ .name = "Origin", .value = "tauri://localhost" },
    };
    const envelope = try isolation.seal(testing.allocator, key, nonce, .{
        .cmd = "greet",
        .window_id = win.toU53(),
        .seq = 1,
    }, "{\"who\":\"from the iframe\"}");
    defer testing.allocator.free(envelope);

    // 1. Valid bound-AAD envelope succeeds once.
    var ok = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = envelope,
    });
    defer ok.body.deinit();
    try testing.expectEqual(@as(u16, 200), ok.status_code);
    try testing.expectEqualStrings("\"from the iframe\"", ok.body.slice());

    // 2. Exact replay of the same envelope is rejected with 403!
    var replayed = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = envelope,
    });
    defer replayed.body.deinit();
    try testing.expectEqual(@as(u16, 403), replayed.status_code);
    try testing.expectEqualStrings("{\"code\":\"ForbiddenIsolationEnvelope\"}", replayed.body.slice());

    // 3. Plaintext is rejected even with valid CSRF key.
    var plain = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = "{\"who\":\"plaintext\"}",
    });
    defer plain.body.deinit();
    try testing.expectEqual(@as(u16, 403), plain.status_code);

    // 4. Wrong key / wrong command AAD fails authentication.
    const wrong = try isolation.seal(testing.allocator, other_key, nonce, .{
        .cmd = "greet",
        .window_id = win.toU53(),
        .seq = 2,
    }, "{\"who\":\"x\"}");
    defer testing.allocator.free(wrong);
    var forged = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = wrong,
    });
    defer forged.body.deinit();
    try testing.expectEqual(@as(u16, 403), forged.status_code);

    // 5. Isolation iframe checks `e.origin`, runs `__TAURI_ISOLATION_HOOK__`, hoists key + TextEncoder,
    //    reuses a persistent MessagePort, and binds `(winId, seq, cmd)` in AAD.
    var iframe = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "isolation://localhost/index.html",
    });
    defer iframe.body.deinit();
    try testing.expectEqual(@as(u16, 200), iframe.status_code);
    const body = iframe.body.slice();
    const hex = isolation.keyHex(key);
    try testing.expect(std.mem.indexOf(u8, body, &hex) != null);
    try testing.expect(std.mem.indexOf(u8, body, "__tauriAllowedOrigins.has(e.origin)") != null);
    try testing.expect(std.mem.indexOf(u8, body, "__TAURI_ISOLATION_HOOK__") != null);
    try testing.expect(std.mem.indexOf(u8, body, "const __tauriKeyPromise=crypto.subtle.importKey") != null);
    try testing.expect(std.mem.indexOf(u8, body, "const __tauriTe=new TextEncoder()") != null);
    try testing.expect(std.mem.indexOf(u8, body, "ziggurats-isolation-v2|") != null);
    try testing.expect(std.mem.indexOf(u8, body, "if(__tauriPort!==null)return;") != null);

    // 6. Traversal and missing paths on isolation:// MUST NEVER fall back to app `/index.html` or leak the key!
    for ([_][]const u8{
        "isolation://localhost/../index.html",
        "isolation://localhost/%2e%2e/index.html",
        "isolation://localhost/%252e%252e/index.html",
        "isolation://localhost/%25252e%25252e/index.html",
        "isolation://localhost/./index.html",
    }) |bad_uri| {
        var r = router.handleRequest(rec.host(), .{ .window_id = win, .method = "GET", .uri = bad_uri });
        defer r.body.deinit();
        try testing.expectEqual(@as(u16, 403), r.status_code);
        try testing.expect(std.mem.indexOf(u8, r.body.slice(), &hex) == null);
    }
    var miss = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "isolation://localhost/missing",
    });
    defer miss.body.deinit();
    try testing.expectEqual(@as(u16, 404), miss.status_code);
    try testing.expect(std.mem.indexOf(u8, miss.body.slice(), &hex) == null);
    try testing.expect(std.mem.indexOf(u8, miss.body.slice(), "<body>app</body>") == null);
}

test "handlePostMessage enforces ACL, Isolation decryption, and Origin checks identically to handleIpc" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const AppCmds = struct {
        /// Echoes the authorized postMessage payload.
        pub fn greet(args: struct { who: []const u8 }) []const u8 {
            return args.who;
        }
    };
    const S = rpc.Schema(.{ .root = AppCmds });
    var bound = S.bind(.{});

    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "acl.json", .json = "{\"identifier\":\"main\",\"windows\":[\"main\"],\"permissions\":[\"allow-greet\"]}" }},
    });
    defer policy.deinit();

    const Resolver = struct {
        fn resolve(ud: ?*anyopaque, allocator: Allocator, _: core.WindowId) Allocator.Error!?[]const u8 {
            const label: *const []const u8 = @ptrCast(@alignCast(ud.?));
            return try allocator.dupe(u8, label.*);
        }
    };
    var label: []const u8 = "settings";
    const iso_key = try isolation.generateKey(testing.io);
    var replay: isolation.ReplayGuard = .{};

    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "pm-secret",
        .acl_policy = &policy,
        .acl_window_label = Resolver.resolve,
        .acl_window_label_ctx = @ptrCast(&label),
        .isolation_key = iso_key,
        .isolation_replay = &replay,
    }, bound.handler());

    // 1. Disallowed native origin -> ForbiddenOrigin (even if JSON attempts to spoof `"origin":"tauri://localhost"`).
    router.handlePostMessage(
        rec.host(),
        win,
        "https://evil.example",
        "{\"cmd\":\"greet\",\"callback\":1,\"error\":2,\"__TAURI_INVOKE_KEY__\":\"pm-secret\",\"origin\":\"tauri://localhost\",\"payload\":{\"who\":\"x\"}}",
    );
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(2,{\"code\":\"ForbiddenOrigin\"})") != null);

    // 2. Unauthorized window (`settings`) -> Forbidden sent to error callback (2).
    router.handlePostMessage(
        rec.host(),
        win,
        "tauri://localhost",
        "{\"cmd\":\"greet\",\"callback\":1,\"error\":2,\"__TAURI_INVOKE_KEY__\":\"pm-secret\",\"payload\":{\"who\":\"x\"}}",
    );
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(2,{\"code\":\"Forbidden\"})") != null);

    // 3. Authorized window (`main`), but plaintext payload in isolation mode -> ForbiddenIsolationEnvelope!
    label = "main";
    router.handlePostMessage(
        rec.host(),
        win,
        "tauri://localhost",
        "{\"cmd\":\"greet\",\"callback\":1,\"error\":2,\"__TAURI_INVOKE_KEY__\":\"pm-secret\",\"payload\":{\"who\":\"plaintext\"}}",
    );
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(2,{\"code\":\"ForbiddenIsolationEnvelope\"})") != null);

    // 4. Valid ACL + valid Origin + valid bound-AAD isolation envelope -> callback (1) succeeds!
    const nonce: isolation.Nonce = .{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8 };
    const env = try isolation.seal(testing.allocator, iso_key, nonce, .{
        .cmd = "greet",
        .window_id = win.toU53(),
        .seq = 1,
    }, "{\"who\":\"postmsg-ok\"}");
    defer testing.allocator.free(env);
    const full_msg = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"cmd\":\"greet\",\"callback\":1,\"error\":2,\"__TAURI_INVOKE_KEY__\":\"pm-secret\",\"origin\":\"https://evil.example\",\"payload\":{s}}}",
        .{env},
    );
    defer testing.allocator.free(full_msg);

    // Empty native origin fails closed even when JSON spoofs `"origin"`.
    router.handlePostMessage(rec.host(), win, "", full_msg);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(2,{\"code\":\"ForbiddenOrigin\"})") != null);

    // Valid native origin succeeds once!
    router.handlePostMessage(rec.host(), win, "tauri://localhost", full_msg);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(1,\"postmsg-ok\")") != null);

    // 5. Replaying the same postMessage envelope is rejected!
    router.handlePostMessage(rec.host(), win, "tauri://localhost", full_msg);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(2,{\"code\":\"ForbiddenIsolationEnvelope\"})") != null);
}

fn lastEval(rec: *const core.RecordingHost) []const u8 {
    return rec.eval_log.items[rec.eval_log.items.len - 1];
}

test "asset:// blocks symlink escape outside root or allowed glob, and serves Range via pread" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];

    try tmp.dir.createDirPath(testing.io, "root/allowed");
    try tmp.dir.createDirPath(testing.io, "root/private");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.txt", .data = "OUTSIDE_SECRET" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "root/private/secret.txt", .data = "PRIVATE_SECRET" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "root/allowed/media.bin", .data = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" });

    // Symlink escaping asset_root_dir AND symlink escaping allowed/** into sibling private/.
    const outside_abs = try std.fs.path.join(testing.allocator, &.{ root, "outside.txt" });
    defer testing.allocator.free(outside_abs);
    const private_abs = try std.fs.path.join(testing.allocator, &.{ root, "root/private/secret.txt" });
    defer testing.allocator.free(private_abs);
    try tmp.dir.symLink(testing.io, outside_abs, "root/allowed/escape_root.txt", .{});
    try tmp.dir.symLink(testing.io, private_abs, "root/allowed/escape_glob.txt", .{});

    const asset_root = try std.fs.path.join(testing.allocator, &.{ root, "root" });
    defer testing.allocator.free(asset_root);

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .asset_root_dir = asset_root,
        .asset_allow_globs = &.{"allowed/**"},
    }, bound.handler());

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    // 1. Symlink pointing outside asset_root_dir -> 403 Forbidden!
    var esc1 = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/escape_root.txt",
    });
    defer esc1.body.deinit();
    try testing.expectEqual(@as(u16, 403), esc1.status_code);

    // 2. Symlink inside root escaping allowed/** into private/ -> 403 Forbidden!
    var esc2 = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/escape_glob.txt",
    });
    defer esc2.body.deinit();
    try testing.expectEqual(@as(u16, 403), esc2.status_code);

    // 3. Partial Range read returns exact 206 slice with Content-Range via positional pread!
    var ranged = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/media.bin",
        .headers = &.{.{ .name = "Range", .value = "bytes=10-15" }},
    });
    defer ranged.body.deinit();
    try testing.expectEqual(@as(u16, 206), ranged.status_code);
    try testing.expectEqualStrings("ABCDEF", ranged.body.slice());
    try testing.expectEqualStrings("bytes 10-15/36", ranged.content_range_buf[0..ranged.content_range_len]);

    // 4. Unsatisfiable Range returns 416 with 0-byte body.
    var bad_range = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/media.bin",
        .headers = &.{.{ .name = "Range", .value = "bytes=100-200" }},
    });
    defer bad_range.body.deinit();
    try testing.expectEqual(@as(u16, 416), bad_range.status_code);
    try testing.expectEqualStrings("", bad_range.body.slice());
}

test "ACL policy gates IPC commands by window label and fails closed without a resolver" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const AppCmds = struct {
        /// Echoes the name for a window authorized by the policy.
        pub fn greet(args: struct { who: []const u8 }) []const u8 {
            return args.who;
        }
    };
    const S = rpc.Schema(.{ .root = AppCmds });
    var bound = S.bind(.{});

    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "acl.json", .json = "{\"identifier\":\"main\",\"windows\":[\"main\"],\"permissions\":[\"allow-greet\"]}" }},
    });
    defer policy.deinit();

    const Resolver = struct {
        fn resolve(ud: ?*anyopaque, allocator: Allocator, _: core.WindowId) Allocator.Error!?[]const u8 {
            const label: *const []const u8 = @ptrCast(@alignCast(ud.?));
            return try allocator.dupe(u8, label.*);
        }
    };
    var label: []const u8 = "main";
    const headers = [_]HeaderPair{
        .{ .name = "Tauri-Invoke-Key", .value = "k" },
        .{ .name = "Origin", .value = "tauri://localhost" },
    };
    const req: IncomingSchemeRequest = .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/greet",
        .headers = &headers,
        .body = "{\"who\":\"acl\"}",
    };

    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .acl_policy = &policy,
        .acl_fallback = .allow_all_insecure, // A configured policy still takes precedence.
        .acl_window_label = Resolver.resolve,
        .acl_window_label_ctx = @ptrCast(&label),
    }, bound.handler());

    var ok = router.handleRequest(rec.host(), req);
    defer ok.body.deinit();
    try testing.expectEqual(@as(u16, 200), ok.status_code);

    label = "settings";
    var denied = router.handleRequest(rec.host(), req);
    defer denied.body.deinit();
    try testing.expectEqual(@as(u16, 403), denied.status_code);
    try testing.expectEqualStrings("{\"code\":\"Forbidden\"}", denied.body.slice());

    const no_resolver = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .acl_policy = &policy,
    }, bound.handler());
    var nr = no_resolver.handleRequest(rec.host(), req);
    defer nr.body.deinit();
    try testing.expectEqual(@as(u16, 403), nr.status_code);
    try testing.expectEqualStrings("{\"code\":\"ForbiddenAclWindow\"}", nr.body.slice());
}

test "Accept-Encoding gzip is served from the embedded twin with Vary and Range coexistence" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const raw = "export const bundle = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';\n";
    const twin = "\x1f\x8bGZIP-TWIN";
    const entries = [_]web.StaticAsset{.{ .path = "/app.js", .bytes = raw }};
    const twins = [_]?[]const u8{twin};
    const assets: web.Assets = .{ .entries = &entries, .gzip_entries = &twins };
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .assets = &assets,
    }, bound.handler());

    var zipped = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
        .headers = &.{.{ .name = "Accept-Encoding", .value = "gzip, deflate" }},
    });
    defer zipped.body.deinit();
    try testing.expectEqual(@as(u16, 200), zipped.status_code);
    try testing.expectEqualStrings(twin, zipped.body.slice());
    try testing.expectEqualStrings("gzip", zipped.content_encoding.?);
    try testing.expect(zipped.vary_accept_encoding);
    {
        const hdrs = try zipped.intoHeaderSlice(testing.allocator);
        defer testing.allocator.free(hdrs);
        try testing.expect(hasHeader(hdrs, "Content-Encoding", "gzip"));
        try testing.expect(hasHeader(hdrs, "Vary", "Accept-Encoding"));
    }

    var plain = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
    });
    defer plain.body.deinit();
    try testing.expectEqualStrings(raw, plain.body.slice());
    try testing.expect(plain.content_encoding == null);

    var ranged = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
        .headers = &.{
            .{ .name = "Accept-Encoding", .value = "gzip" },
            .{ .name = "Range", .value = "bytes=0-5" },
        },
    });
    defer ranged.body.deinit();
    try testing.expectEqual(@as(u16, 206), ranged.status_code);
    try testing.expectEqualStrings("export", ranged.body.slice());
    try testing.expect(ranged.content_encoding == null);

    var refused = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app.js",
        .headers = &.{.{ .name = "Accept-Encoding", .value = "gzip;q=0" }},
    });
    defer refused.body.deinit();
    try testing.expectEqualStrings(raw, refused.body.slice());
}

test "runtime asset:// grant is honoured on the very next request" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];
    try tmp.dir.createDirPath(testing.io, "allowed");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "allowed/pic.png", .data = "PNGDATA" });

    var scope = try asset_scope.AssetScope.init(testing.allocator, testing.io, &.{}, null);
    defer scope.deinit();

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .asset_root_dir = root,
        .asset_allow_globs = &.{},
        .asset_scope = &scope,
    }, bound.handler());

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    var denied = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/pic.png",
    });
    defer denied.body.deinit();
    try testing.expectEqual(@as(u16, 403), denied.status_code);

    try testing.expect(try scope.add("allowed/**"));
    var granted = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/pic.png",
    });
    defer granted.body.deinit();
    try testing.expectEqual(@as(u16, 200), granted.status_code);
    try testing.expectEqualStrings("PNGDATA", granted.body.slice());

    try testing.expect(try scope.remove("allowed/**"));
    var revoked = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "asset://localhost/allowed/pic.png",
    });
    defer revoked.body.deinit();
    try testing.expectEqual(@as(u16, 403), revoked.status_code);
}

test "ipc:// exposes raw body and case-insensitive request headers on rpc.Ctx" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const RawCmds = struct {
        /// Reports the received headers and binary body for assertion.
        pub fn upload(ctx: *rpc.Ctx) error{MissingHeader}![]const u8 {
            const trace = ctx.header("x-trace-id") orelse return error.MissingHeader;
            const ctype = ctx.header("CONTENT-TYPE") orelse return error.MissingHeader;
            return std.fmt.allocPrint(ctx.scratch, "{s}|{s}|{d}|{x}", .{
                trace,
                ctype,
                ctx.raw_body.?.len,
                ctx.raw_body.?,
            }) catch return error.MissingHeader;
        }
    };
    const S = rpc.Schema(.{ .root = RawCmds });
    var bound = S.bind(.{});
    const assets: web.Assets = .{ .entries = &.{} };
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .acl_fallback = .allow_all_insecure,
        .assets = &assets,
    }, bound.handler());

    var res = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/upload",
        .headers = &.{
            .{ .name = "Tauri-Invoke-Key", .value = "k" },
            .{ .name = "Origin", .value = "tauri://localhost" },
            .{ .name = "Content-Type", .value = "application/octet-stream" },
            .{ .name = "X-Trace-ID", .value = "t-42" },
        },
        .body = "\x00\xff\x10",
    });
    defer res.body.deinit();
    try testing.expectEqual(@as(u16, 200), res.status_code);
    try testing.expectEqualStrings("\"t-42|application/octet-stream|3|00ff10\"", res.body.slice());

    var missing = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "POST",
        .uri = "ipc://localhost/upload",
        .headers = &.{
            .{ .name = "Tauri-Invoke-Key", .value = "k" },
            .{ .name = "Origin", .value = "tauri://localhost" },
        },
        .body = "",
    });
    defer missing.body.deinit();
    try testing.expectEqual(@as(u16, 400), missing.status_code);
    try testing.expectEqualStrings("{\"code\":\"MissingHeader\"}", missing.body.slice());
}

test "tryGenerateInvokeKeyHex produces distinct 64-char hex CSPRNG tokens" {
    const k1 = try ProtocolRouter.tryGenerateInvokeKeyHex(testing.io);
    const k2 = try ProtocolRouter.tryGenerateInvokeKeyHex(testing.io);
    try testing.expectEqual(@as(usize, 64), k1.len);
    try testing.expect(!std.mem.eql(u8, &k1, &k2));
    for (k1) |c| {
        try testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}
