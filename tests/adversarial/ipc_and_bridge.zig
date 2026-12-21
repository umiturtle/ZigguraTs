//! Adversarial IPC (`ProtocolRouter.handlePostMessage`) & `BridgeServer` Host-validation tests (`M6-32`).

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const zts_core = @import("zts_core");
const zts_rpc = @import("zts_rpc");
const zts_bridge = @import("zts_bridge");
const zts_tauri = @import("zts_tauri");

const ProtocolRouter = zts_tauri.ProtocolRouter;
const acl = zts_tauri.acl;
const isolation = zts_tauri.isolation;
const BridgeServer = zts_bridge.BridgeServer;

const SecretState = struct {
    calls: usize = 0,
};

const TestCmds = struct {
    pub const RpcState = SecretState;

    pub fn allowed_echo(_: *zts_rpc.Ctx, state: *SecretState, args: struct { msg: []const u8 }) []const u8 {
        state.calls += 1;
        return args.msg;
    }

    pub fn secret_op(_: *zts_rpc.Ctx, state: *SecretState) []const u8 {
        state.calls += 1;
        return "top-secret";
    }

    pub fn fetch_url(ctx: *zts_rpc.Ctx, state: *SecretState, args: struct { url: []const u8 }) error{UrlDenied}![]const u8 {
        if (!acl.scopeAllowsUrl(ctx, args.url)) return error.UrlDenied;
        state.calls += 1;
        return args.url;
    }
};

const TestSchema = zts_rpc.Schema(.{ .root = TestCmds });

const WindowMap = struct {
    main_id: zts_core.WindowId,
    popup_id: zts_core.WindowId,

    fn resolve(userdata: ?*anyopaque, _: std.mem.Allocator, wid: zts_core.WindowId) std.mem.Allocator.Error!?[]const u8 {
        const self: *const WindowMap = @ptrCast(@alignCast(userdata.?));
        if (wid.eql(self.main_id)) return "main";
        if (wid.eql(self.popup_id)) return "popup";
        return null;
    }
};

fn lastEval(rec: *const zts_core.RecordingHost) []const u8 {
    if (rec.eval_log.items.len == 0) return "";
    return rec.eval_log.items[rec.eval_log.items.len - 1];
}

fn sendRawAndReadAll(port: u16, request_bytes: []const u8) ![]u8 {
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(testing.io);

    var write_buf: [2048]u8 = undefined;
    var writer = stream.writer(testing.io, &write_buf);
    try writer.interface.writeAll(request_bytes);
    try writer.interface.flush();

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(testing.io, &read_buf);
    var resp: Io.Writer.Allocating = .init(testing.allocator);
    errdefer resp.deinit();
    _ = reader.interface.streamRemaining(&resp.writer) catch {};
    return resp.toOwnedSlice();
}

test "M6-32 adversarial: handlePostMessage enforces ACL (command, window label, URL scope)" {
    const cap_json =
        \\{
        \\  "identifier": "main-only",
        \\  "windows": ["main"],
        \\  "permissions": [
        \\    "allow-allowed_echo",
        \\    {
        \\      "identifier": "allow-fetch_url",
        \\      "allow": [{ "url": "https://api.example.com/**" }],
        \\      "deny": [{ "url": "https://api.example.com/admin/**" }]
        \\    }
        \\  ]
        \\}
    ;

    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "main-only.json", .json = cap_json }},
    });
    defer policy.deinit();

    var rec = zts_core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const host = rec.host();
    const main_win = try host.createWindow(.{ .label = "main", .title = "Main" });
    const popup_win = try host.createWindow(.{ .label = "popup", .title = "Popup" });
    var win_map: WindowMap = .{ .main_id = main_win, .popup_id = popup_win };

    var state: SecretState = .{};
    var rpc_router = TestSchema.bind(.{ .root = &state });

    const invoke_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = invoke_key,
        .acl_policy = &policy,
        .acl_window_label = WindowMap.resolve,
        .acl_window_label_ctx = &win_map,
    }, rpc_router.handler());

    // 1. Allowed command on "main" succeeds via ok callback (10).
    router.handlePostMessage(
        host,
        main_win,
        "tauri://localhost",
        "{\"cmd\":\"allowed_echo\",\"callback\":10,\"error\":11,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{\"msg\":\"hi\"}}",
    );
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(10,\"hi\")") != null);

    // 2. Denied command ("secret_op") on "main" hits error callback (21), never invokes handler.
    router.handlePostMessage(
        host,
        main_win,
        "tauri://localhost",
        "{\"cmd\":\"secret_op\",\"callback\":20,\"error\":21,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{}}",
    );
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(21,") != null);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "Forbidden") != null);

    // 3. Denied window label ("popup") cannot invoke "allowed_echo".
    router.handlePostMessage(
        host,
        popup_win,
        "tauri://localhost",
        "{\"cmd\":\"allowed_echo\",\"callback\":30,\"error\":31,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{\"msg\":\"nope\"}}",
    );
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(31,") != null);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "Forbidden") != null);

    // 4. URL scope: allowed URL passes, denied URL and out-of-scope URL fail cleanly.
    router.handlePostMessage(
        host,
        main_win,
        "tauri://localhost",
        "{\"cmd\":\"fetch_url\",\"callback\":40,\"error\":41,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{\"url\":\"https://api.example.com/v1/items\"}}",
    );
    try testing.expectEqual(@as(usize, 2), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(40,") != null);

    router.handlePostMessage(
        host,
        main_win,
        "tauri://localhost",
        "{\"cmd\":\"fetch_url\",\"callback\":42,\"error\":43,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{\"url\":\"https://api.example.com/admin/keys\"}}",
    );
    try testing.expectEqual(@as(usize, 2), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(43,") != null);

    router.handlePostMessage(
        host,
        main_win,
        "tauri://localhost",
        "{\"cmd\":\"fetch_url\",\"callback\":44,\"error\":45,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{\"url\":\"https://evil.example/steal\"}}",
    );
    try testing.expectEqual(@as(usize, 2), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(45,") != null);
}

test "M6-32 adversarial: handlePostMessage enforces isolation AES-GCM decryption and replay protection" {
    const cap_json =
        \\{
        \\  "identifier": "iso-cap",
        \\  "windows": ["main"],
        \\  "permissions": ["allow-allowed_echo"]
        \\}
    ;
    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "iso-cap.json", .json = cap_json }},
    });
    defer policy.deinit();

    var rec = zts_core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const host = rec.host();
    const main_win = try host.createWindow(.{ .label = "main", .title = "Main" });
    var win_map: WindowMap = .{ .main_id = main_win, .popup_id = .invalid };

    var state: SecretState = .{};
    var rpc_router = TestSchema.bind(.{ .root = &state });

    const key = try isolation.generateKey(testing.io);
    var replay: isolation.ReplayGuard = .{};
    const invoke_key = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";

    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = invoke_key,
        .acl_policy = &policy,
        .acl_window_label = WindowMap.resolve,
        .acl_window_label_ctx = &win_map,
        .isolation_key = key,
        .isolation_replay = &replay,
    }, rpc_router.handler());

    // 1. Plaintext payload when isolation_key is configured MUST be rejected.
    router.handlePostMessage(
        host,
        main_win,
        "tauri://localhost",
        "{\"cmd\":\"allowed_echo\",\"callback\":100,\"error\":101,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{\"msg\":\"plain\"}}",
    );
    try testing.expectEqual(@as(usize, 0), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(101,") != null);

    // 2. Missing payload field when isolation_key is configured MUST be rejected.
    router.handlePostMessage(
        host,
        main_win,
        "tauri://localhost",
        "{\"cmd\":\"allowed_echo\",\"callback\":102,\"error\":103,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\"}",
    );
    try testing.expectEqual(@as(usize, 0), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(103,") != null);

    // Helper to wrap an envelope inside a postMessage JSON frame.
    const wrapMsg = struct {
        fn make(a: std.mem.Allocator, ok_cb: u32, err_cb: u32, ik: []const u8, env: []const u8) ![]u8 {
            return std.fmt.allocPrint(
                a,
                "{{\"cmd\":\"allowed_echo\",\"callback\":{d},\"error\":{d},\"__TAURI_INVOKE_KEY__\":\"{s}\",\"payload\":{s}}}",
                .{ ok_cb, err_cb, ik, env },
            );
        }
    }.make;

    // 3. Valid sealed envelope succeeds.
    const nonce1: isolation.Nonce = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    const env_ok = try isolation.seal(
        testing.allocator,
        key,
        nonce1,
        .{ .cmd = "allowed_echo", .window_id = main_win.toU53(), .seq = 1 },
        "{\"msg\":\"sealed-ok\"}",
    );
    defer testing.allocator.free(env_ok);

    const msg_ok = try wrapMsg(testing.allocator, 110, 111, invoke_key, env_ok);
    defer testing.allocator.free(msg_ok);
    router.handlePostMessage(host, main_win, "tauri://localhost", msg_ok);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(110,\"sealed-ok\")") != null);

    // 4. Replaying the exact same envelope (duplicate seq=1) MUST be rejected.
    router.handlePostMessage(host, main_win, "tauri://localhost", msg_ok);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(111,") != null);

    // 5. Tampered AES-GCM tag (flip trailing tag character inside base64 "ct" value) MUST be rejected.
    const nonce2: isolation.Nonce = .{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 };
    const env_tamper_tag = try isolation.seal(
        testing.allocator,
        key,
        nonce2,
        .{ .cmd = "allowed_echo", .window_id = main_win.toU53(), .seq = 2 },
        "{\"msg\":\"tamper-tag\"}",
    );
    defer testing.allocator.free(env_tamper_tag);
    const ct_key = std.mem.indexOf(u8, env_tamper_tag, "\"ct\":\"") orelse return error.TestUnexpectedResult;
    const ct_val_start = ct_key + 6;
    const ct_val_end = std.mem.indexOfScalarPos(u8, env_tamper_tag, ct_val_start, '"') orelse return error.TestUnexpectedResult;
    var tag_pos = ct_val_end;
    while (tag_pos > ct_val_start and env_tamper_tag[tag_pos - 1] == '=') : (tag_pos -= 1) {}
    try testing.expect(tag_pos - ct_val_start >= 4);
    const flip_tag = tag_pos - 2; // Inside the trailing 16-byte AES-GCM authentication tag
    env_tamper_tag[flip_tag] = if (env_tamper_tag[flip_tag] == 'A') 'B' else 'A';
    const msg_bad_tag = try wrapMsg(testing.allocator, 120, 121, invoke_key, env_tamper_tag);
    defer testing.allocator.free(msg_bad_tag);
    router.handlePostMessage(host, main_win, "tauri://localhost", msg_bad_tag);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(121,") != null);

    // 6. Tampered nonce (flip character inside base64 "nonce" value) MUST be rejected.
    const nonce3: isolation.Nonce = .{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 };
    const env_tamper_nonce = try isolation.seal(
        testing.allocator,
        key,
        nonce3,
        .{ .cmd = "allowed_echo", .window_id = main_win.toU53(), .seq = 3 },
        "{\"msg\":\"tamper-nonce\"}",
    );
    defer testing.allocator.free(env_tamper_nonce);
    const nonce_idx = std.mem.indexOf(u8, env_tamper_nonce, "\"nonce\":\"") orelse return error.TestUnexpectedResult;
    const flip_nonce = nonce_idx + 9 + 2;
    env_tamper_nonce[flip_nonce] = if (env_tamper_nonce[flip_nonce] == 'A') 'B' else 'A';
    const msg_bad_nonce = try wrapMsg(testing.allocator, 130, 131, invoke_key, env_tamper_nonce);
    defer testing.allocator.free(msg_bad_nonce);
    router.handlePostMessage(host, main_win, "tauri://localhost", msg_bad_nonce);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(131,") != null);

    // 7. Wrong AAD (sealed for another command name) MUST be rejected.
    const nonce4: isolation.Nonce = .{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const env_wrong_cmd = try isolation.seal(
        testing.allocator,
        key,
        nonce4,
        .{ .cmd = "other_cmd", .window_id = main_win.toU53(), .seq = 4 },
        "{\"msg\":\"wrong-aad\"}",
    );
    defer testing.allocator.free(env_wrong_cmd);
    const msg_wrong_cmd = try wrapMsg(testing.allocator, 140, 141, invoke_key, env_wrong_cmd);
    defer testing.allocator.free(msg_wrong_cmd);
    router.handlePostMessage(host, main_win, "tauri://localhost", msg_wrong_cmd);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(141,") != null);
}

test "M6-32 adversarial: handlePostMessage enforces Origin checks against untrusted and spoofed origins" {
    const cap_json =
        \\{
        \\  "identifier": "origin-cap",
        \\  "windows": ["main"],
        \\  "permissions": ["allow-allowed_echo"]
        \\}
    ;
    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "origin-cap.json", .json = cap_json }},
    });
    defer policy.deinit();

    var rec = zts_core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const host = rec.host();
    const main_win = try host.createWindow(.{ .label = "main", .title = "Main" });
    var win_map: WindowMap = .{ .main_id = main_win, .popup_id = .invalid };

    var state: SecretState = .{};
    var rpc_router = TestSchema.bind(.{ .root = &state });

    const invoke_key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = invoke_key,
        .acl_policy = &policy,
        .acl_window_label = WindowMap.resolve,
        .acl_window_label_ctx = &win_map,
    }, rpc_router.handler());

    // Spoofed/untrusted origins MUST fail closed even when the JSON body includes a forged "origin" field.
    const bad_origins = [_][]const u8{
        "",
        "null",
        "https://evil.example",
        "http://evil.example",
        "tauri://localhost.evil.example",
        "http://tauri.localhost.evil.example",
        "http://tauri.localhost:8080",
        "file://",
        "javascript://tauri.localhost",
    };

    for (bad_origins, 0..) |bad_origin, i| {
        const ok_cb: u32 = @intCast(200 + i * 2);
        const err_cb: u32 = ok_cb + 1;
        const msg = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"cmd\":\"allowed_echo\",\"origin\":\"tauri://localhost\",\"callback\":{d},\"error\":{d},\"__TAURI_INVOKE_KEY__\":\"{s}\",\"payload\":{{\"msg\":\"x\"}}}}",
            .{ ok_cb, err_cb, invoke_key },
        );
        defer testing.allocator.free(msg);

        router.handlePostMessage(host, main_win, bad_origin, msg);
        try testing.expectEqual(@as(usize, 0), state.calls);
        var expect_cb_buf: [32]u8 = undefined;
        const expect_cb = try std.fmt.bufPrint(&expect_cb_buf, "runCallback({d},", .{err_cb});
        try testing.expect(std.mem.indexOf(u8, lastEval(&rec), expect_cb) != null);
        try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "ForbiddenOrigin") != null);
    }

    // Trusted origin succeeds.
    router.handlePostMessage(
        host,
        main_win,
        "http://tauri.localhost",
        "{\"cmd\":\"allowed_echo\",\"callback\":300,\"error\":301,\"__TAURI_INVOKE_KEY__\":\"" ++ invoke_key ++ "\",\"payload\":{\"msg\":\"trusted\"}}",
    );
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.indexOf(u8, lastEval(&rec), "runCallback(300,\"trusted\")") != null);
}

test "M6-32 adversarial: BridgeServer rejects untrusted Host headers on GET /, SSE, and IPC (DNS rebinding)" {
    const PingCmds = struct {
        pub fn ping() []const u8 {
            return "pong";
        }
    };
    const S = zts_rpc.Schema(.{ .root = PingCmds });
    var rpc_router = S.bind(.{});

    const static_entries: []const zts_core.StaticAsset = &.{
        .{
            .path = "/index.html",
            .bytes = "<!doctype html><html><head><title>Adv</title></head><body>ok</body></html>",
        },
    };

    const srv = try BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .assets = .{ .entries = static_entries },
        .rpc_handler = rpc_router.handler(),
    });
    defer srv.stopAndDeinit();

    const p = srv.port();
    const wrong_port: u16 = if (p == 65535) p - 1 else p + 1;

    // Sanity check: trusted loopback Host succeeds with 200 OK.
    {
        var req_buf: [256]u8 = undefined;
        const ok_req = try std.fmt.bufPrint(&req_buf, "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{p});
        const resp = try sendRawAndReadAll(p, ok_req);
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
    }

    const routes = [_]struct { method: []const u8, path: []const u8, body: []const u8 }{
        .{ .method = "GET", .path = "/", .body = "" },
        .{ .method = "GET", .path = zts_bridge.server.sse_path, .body = "" },
        .{ .method = "GET", .path = "/__zts/events", .body = "" },
        .{ .method = "POST", .path = zts_bridge.server.ipc_prefix ++ "ping", .body = "{}" },
        .{ .method = "POST", .path = "/__zts/ipc", .body = "{}" },
    };

    var host_evil_port_buf: [64]u8 = undefined;
    var host_prefix_buf: [64]u8 = undefined;
    var host_wrong_port_buf: [64]u8 = undefined;
    const untrusted_hosts = [_]?[]const u8{
        "evil.example",
        try std.fmt.bufPrint(&host_evil_port_buf, "evil.example:{d}", .{p}),
        try std.fmt.bufPrint(&host_prefix_buf, "127.0.0.1.evil.example:{d}", .{p}),
        try std.fmt.bufPrint(&host_wrong_port_buf, "127.0.0.1:{d}", .{wrong_port}),
        "", // empty Host header
        null, // missing Host header
    };

    for (routes) |route| {
        for (untrusted_hosts) |maybe_host| {
            var req_buf: [1024]u8 = undefined;
            const req = if (maybe_host) |h|
                try std.fmt.bufPrint(
                    &req_buf,
                    "{s} {s} HTTP/1.1\r\nHost: {s}\r\nOrigin: http://127.0.0.1:{d}\r\nTauri-Invoke-Key: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ route.method, route.path, h, p, srv.invokeKey(), route.body.len, route.body },
                )
            else
                try std.fmt.bufPrint(
                    &req_buf,
                    "{s} {s} HTTP/1.1\r\nOrigin: http://127.0.0.1:{d}\r\nTauri-Invoke-Key: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ route.method, route.path, p, srv.invokeKey(), route.body.len, route.body },
                );

            const resp = try sendRawAndReadAll(p, req);
            defer testing.allocator.free(resp);

            // Server MUST reject (421 Misdirected Request or 400 Bad Request), NEVER 200 OK,
            // and MUST NOT leak session cookies, invoke keys, HTML, or RPC output.
            try testing.expect(std.mem.indexOf(u8, resp, "200 OK") == null);
            try testing.expect(std.mem.indexOf(u8, resp, "421 ") != null or std.mem.indexOf(u8, resp, "400 ") != null);
            try testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie") == null);
            try testing.expect(std.mem.indexOf(u8, resp, "set-cookie") == null);
            try testing.expect(std.mem.indexOf(u8, resp, srv.invokeKey()) == null);
            try testing.expect(std.mem.indexOf(u8, resp, "<html") == null);
            try testing.expect(std.mem.indexOf(u8, resp, "pong") == null);
        }
    }
}
