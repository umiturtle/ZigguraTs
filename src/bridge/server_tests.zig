//! Integration, Adversarial Security, and Concurrency Tests for `BridgeServer`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const web = @import("zts_web");
const rpc = @import("zts_rpc");

const auth = @import("auth.zig");
const server = @import("server.zig");

const BridgeServer = server.BridgeServer;
const Config = server.Config;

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

test "BridgeServer.formatBaseUrl brackets IPv6 and keeps IPv4 plain" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("http://127.0.0.1:8080", BridgeServer.formatBaseUrl(&buf, false, 8080));
    try testing.expectEqualStrings("http://[::1]:8080", BridgeServer.formatBaseUrl(&buf, true, 8080));
    try testing.expectEqualStrings("http://[::1]:65535", BridgeServer.formatBaseUrl(&buf, true, 65535));
}

test "BridgeServer.wakeAddress follows the bound address family" {
    const v4 = BridgeServer.wakeAddress(false, 1234);
    try testing.expect(v4 == .ip4);
    try testing.expectEqual(@as(u16, 1234), v4.getPort());
    const v6 = BridgeServer.wakeAddress(true, 4321);
    try testing.expect(v6 == .ip6);
    try testing.expectEqual(@as(u16, 4321), v6.getPort());
}

test "BridgeServer.acceptAction keeps the loop alive on transient errors" {
    try testing.expectEqual(BridgeServer.AcceptAction.retry, BridgeServer.acceptAction(error.ConnectionAborted));
    try testing.expectEqual(BridgeServer.AcceptAction.retry, BridgeServer.acceptAction(error.ProtocolFailure));
    try testing.expectEqual(BridgeServer.AcceptAction.retry, BridgeServer.acceptAction(error.BlockedByFirewall));
    try testing.expectEqual(BridgeServer.AcceptAction.backoff, BridgeServer.acceptAction(error.SystemFdQuotaExceeded));
    try testing.expectEqual(BridgeServer.AcceptAction.stop, BridgeServer.acceptAction(error.SocketNotListening));
    try testing.expectEqual(BridgeServer.AcceptAction.stop, BridgeServer.acceptAction(error.Canceled));
}

test "BridgeServer on an IPv6 loopback listener reports [::1] and shuts down" {
    const srv = BridgeServer.start(testing.allocator, testing.io, .{ .host = "::1", .port = 0 }) catch |err| switch (err) {
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => return err,
    };
    var buf: [64]u8 = undefined;
    const url = srv.baseUrl(&buf);
    try testing.expect(std.mem.startsWith(u8, url, "http://[::1]:"));
    srv.stopAndDeinit();
}

test "BridgeServer DNS rebinding defense rejects untrusted Host on GET /, HEAD /, IPC, and SSE before serving HTML or cookies" {
    const PingCmds = struct {
        pub fn ping() []const u8 {
            return "pong";
        }
    };
    const S = rpc.Schema(.{ .root = PingCmds });
    var router = S.bind(.{});

    const static_entries: []const web.StaticAsset = &.{
        .{
            .path = "/index.html",
            .bytes = "<!doctype html><html><head><title>App</title></head><body>ok</body></html>",
        },
    };

    const srv = try BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .assets = .{ .entries = static_entries },
        .rpc_handler = router.handler(),
        .allowed_hosts = &.{"trusted.preview.example"},
    });
    defer srv.stopAndDeinit();

    const p = srv.port();
    var req_buf: [1024]u8 = undefined;

    // 1. DNS rebinding on GET / and HEAD / MUST return 421, NO Set-Cookie, NO invoke key, NO HTML!
    const bad_get = try std.fmt.bufPrint(&req_buf, "GET / HTTP/1.1\r\nHost: rebind.evil.example:{d}\r\nConnection: close\r\n\r\n", .{p});
    const resp1 = try sendRawAndReadAll(p, bad_get);
    defer testing.allocator.free(resp1);
    try testing.expect(std.mem.indexOf(u8, resp1, "421 Misdirected Request") != null);
    try testing.expect(std.mem.indexOf(u8, resp1, "set-cookie") == null);
    try testing.expect(std.mem.indexOf(u8, resp1, "Set-Cookie") == null);
    try testing.expect(std.mem.indexOf(u8, resp1, srv.invokeKey()) == null);
    try testing.expect(std.mem.indexOf(u8, resp1, "<html") == null);

    const bad_head = try std.fmt.bufPrint(&req_buf, "HEAD / HTTP/1.1\r\nHost: rebind.evil.example:{d}\r\nConnection: close\r\n\r\n", .{p});
    const resp_head = try sendRawAndReadAll(p, bad_head);
    defer testing.allocator.free(resp_head);
    try testing.expect(std.mem.indexOf(u8, resp_head, "421 Misdirected Request") != null);
    try testing.expect(std.mem.indexOf(u8, resp_head, "set-cookie") == null);
    try testing.expect(std.mem.indexOf(u8, resp_head, "Set-Cookie") == null);

    // 2. Duplicate Host header smuggling MUST return 421.
    const dup_host = try std.fmt.bufPrint(&req_buf, "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nHost: evil.example:{d}\r\nConnection: close\r\n\r\n", .{ p, p });
    const resp2 = try sendRawAndReadAll(p, dup_host);
    defer testing.allocator.free(resp2);
    try testing.expect(std.mem.indexOf(u8, resp2, "421 Misdirected Request") != null);

    // 3. Wrong port on loopback Host MUST return 421.
    const wrong_port = try std.fmt.bufPrint(&req_buf, "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{p ^ 1});
    const resp3 = try sendRawAndReadAll(p, wrong_port);
    defer testing.allocator.free(resp3);
    try testing.expect(std.mem.indexOf(u8, resp3, "421 Misdirected Request") != null);

    // 4. DNS rebinding on POST /__zts_ipc__/ping EVEN with matching Origin + valid Cookie + valid Key -> 421!
    const bad_ipc = try std.fmt.bufPrint(
        &req_buf,
        "POST /__zts_ipc__/ping HTTP/1.1\r\nHost: rebind.evil.example:{d}\r\nOrigin: http://rebind.evil.example:{d}\r\nCookie: {s}={s}\r\nTauri-Invoke-Key: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{ p, p, auth.cookie_name, srv.sessionToken(), srv.invokeKey() },
    );
    const resp4 = try sendRawAndReadAll(p, bad_ipc);
    defer testing.allocator.free(resp4);
    try testing.expect(std.mem.indexOf(u8, resp4, "421 Misdirected Request") != null);

    // 5. DNS rebinding on GET /__zts_events__ -> 421!
    const bad_sse = try std.fmt.bufPrint(
        &req_buf,
        "GET /__zts_events__?key={s} HTTP/1.1\r\nHost: rebind.evil.example:{d}\r\nCookie: {s}={s}\r\nConnection: close\r\n\r\n",
        .{ srv.invokeKey(), p, auth.cookie_name, srv.sessionToken() },
    );
    const resp5 = try sendRawAndReadAll(p, bad_sse);
    defer testing.allocator.free(resp5);
    try testing.expect(std.mem.indexOf(u8, resp5, "421 Misdirected Request") != null);

    // 6. Explicitly allowlisted proxy Host succeeds on GET / and IPC.
    const ok_allow = "GET / HTTP/1.1\r\nHost: trusted.preview.example\r\nConnection: close\r\n\r\n";
    const resp6 = try sendRawAndReadAll(p, ok_allow);
    defer testing.allocator.free(resp6);
    try testing.expect(std.mem.indexOf(u8, resp6, "200 OK") != null);
    try testing.expect(std.mem.indexOf(u8, resp6, srv.invokeKey()) != null);

    // 7. HEAD / succeeds with 200 OK and skips HTML bootstrap injection (content-length == raw HTML len).
    const head_req = try std.fmt.bufPrint(&req_buf, "HEAD / HTTP/1.1\r\nHost: localhost:{d}\r\nConnection: close\r\n\r\n", .{p});
    const resp7 = try sendRawAndReadAll(p, head_req);
    defer testing.allocator.free(resp7);
    try testing.expect(std.mem.indexOf(u8, resp7, "200 OK") != null);
    var cl_buf: [64]u8 = undefined;
    const expected_cl = try std.fmt.bufPrint(&cl_buf, "content-length: {d}\r\n", .{static_entries[0].bytes.len});
    try testing.expect(std.mem.indexOf(u8, resp7, expected_cl) != null);
    try testing.expect(std.mem.indexOf(u8, resp7, srv.invokeKey()) == null);
}

test "BridgeServer enforces max_connections cap and recovers when slots free" {
    const static_entries: []const web.StaticAsset = &.{
        .{ .path = "/ok.txt", .bytes = "ok" },
    };
    const srv = try BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .assets = .{ .entries = static_entries },
        .max_connections = 2,
        .read_timeout_ms = 5_000,
        .idle_timeout_ms = 5_000,
    });
    defer srv.stopAndDeinit();

    const p = srv.port();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(p) };

    // Hold 2 connections open (reaching max_connections = 2).
    const hold1 = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer hold1.close(testing.io);
    const hold2 = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer hold2.close(testing.io);

    // Wait briefly until both workers are registered.
    var polls: usize = 0;
    while (srv.activeConnections() < 2 and polls < 100) : (polls += 1) {
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(@as(usize, 2), srv.activeConnections());

    // 3rd connection exceeds cap and MUST be rejected/closed without spawning a 3rd worker.
    var req_buf: [256]u8 = undefined;
    const req_str = try std.fmt.bufPrint(&req_buf, "GET /ok.txt HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{p});
    const over_cap = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer over_cap.close(testing.io);
    var wbuf: [256]u8 = undefined;
    var wr = over_cap.writer(testing.io, &wbuf);
    wr.interface.writeAll(req_str) catch {};
    wr.interface.flush() catch {};
    var rbuf: [256]u8 = undefined;
    var rd = over_cap.reader(testing.io, &rbuf);
    var acc: Io.Writer.Allocating = .init(testing.allocator);
    defer acc.deinit();
    _ = rd.interface.streamRemaining(&acc.writer) catch {};
    // Rejected connection received no HTTP 200 response.
    try testing.expectEqual(@as(usize, 0), acc.written().len);
    try testing.expect(srv.activeConnections() <= 2);

    // Close one held connection and verify the server recovers and serves a new request.
    hold1.shutdown(testing.io, .both) catch {};
    polls = 0;
    while (srv.activeConnections() >= 2 and polls < 100) : (polls += 1) {
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(srv.activeConnections() < 2);

    const recovered = try sendRawAndReadAll(p, req_str);
    defer testing.allocator.free(recovered);
    try testing.expect(std.mem.indexOf(u8, recovered, "200 OK") != null);
}

test "BridgeServer closes Slowloris partial-header and idle Keep-Alive sockets on timeout" {
    const static_entries: []const web.StaticAsset = &.{
        .{ .path = "/ok.txt", .bytes = "ok" },
    };
    const srv = try BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .assets = .{ .entries = static_entries },
        .read_timeout_ms = 120,
        .idle_timeout_ms = 120,
    });
    defer srv.stopAndDeinit();

    const p = srv.port();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(p) };

    // 1. Slowloris: send incomplete HTTP headers and stall -> server closes socket after ~120ms.
    const slow = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer slow.close(testing.io);
    var wbuf: [256]u8 = undefined;
    var wr = slow.writer(testing.io, &wbuf);
    try wr.interface.writeAll("GET /ok.txt HTTP/1.1\r\nHost: 127.0.0.1:");
    try wr.interface.flush();

    var rbuf: [256]u8 = undefined;
    var rd = slow.reader(testing.io, &rbuf);
    var sink: Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    _ = rd.interface.streamRemaining(&sink.writer) catch {};
    try testing.expectEqual(@as(usize, 0), sink.written().len);

    // 2. Idle Keep-Alive: complete one request, then sit idle -> server reaps socket after ~120ms.
    const idle = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer idle.close(testing.io);
    var iwr = idle.writer(testing.io, &wbuf);
    try iwr.interface.print("GET /ok.txt HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: keep-alive\r\n\r\n", .{p});
    try iwr.interface.flush();

    var ird = idle.reader(testing.io, &rbuf);
    var idle_resp: Io.Writer.Allocating = .init(testing.allocator);
    defer idle_resp.deinit();
    _ = ird.interface.streamRemaining(&idle_resp.writer) catch {};
    try testing.expect(std.mem.indexOf(u8, idle_resp.written(), "200 OK") != null);

    // Wait briefly for worker teardown and verify zero lingering workers.
    var polls: usize = 0;
    while (srv.activeConnections() > 0 and polls < 100) : (polls += 1) {
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(@as(usize, 0), srv.activeConnections());
}

test "BridgeServer synchronized setRpcHandler and setEnv under concurrent RPC traffic" {
    const EnvA = struct { tag: u32 };
    const CmdsA = struct {
        pub fn read_tag(ctx: *rpc.Ctx) !u32 {
            const e = try ctx.requireEnv(EnvA);
            return e.tag;
        }
    };
    const S = rpc.Schema(.{ .root = CmdsA });
    var router = S.bind(.{});
    var env1 = EnvA{ .tag = 11 };
    var env2 = EnvA{ .tag = 22 };

    const srv = try BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .rpc_handler = router.handler(),
    });
    defer srv.stopAndDeinit();
    srv.setEnv(&env1);

    const MutatorCtx = struct {
        srv: *BridgeServer,
        handler: rpc.Handler,
        env1: *EnvA,
        env2: *EnvA,
        stop: std.atomic.Value(bool) = .init(false),
    };
    var mctx = MutatorCtx{
        .srv = srv,
        .handler = router.handler(),
        .env1 = &env1,
        .env2 = &env2,
    };
    const mutator = try std.Thread.spawn(.{}, struct {
        fn run(c: *MutatorCtx) void {
            var i: usize = 0;
            while (!c.stop.load(.acquire)) : (i += 1) {
                c.srv.setRpcHandler(c.handler);
                c.srv.setEnv(if ((i & 1) == 0) c.env1 else c.env2);
            }
        }
    }.run, .{&mctx});

    const p = srv.port();
    var req_buf: [512]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "POST /__zts_ipc__/read_tag HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\nCookie: {s}={s}\r\nTauri-Invoke-Key: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{ p, p, auth.cookie_name, srv.sessionToken(), srv.invokeKey() },
    );

    for (0..25) |_| {
        const resp = try sendRawAndReadAll(p, req);
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
        try testing.expect(std.mem.indexOf(u8, resp, "11") != null or std.mem.indexOf(u8, resp, "22") != null);
    }

    mctx.stop.store(true, .release);
    mutator.join();
}

test "BridgeServer E2E on port 0: HTML bootstrap injection, 206 media seeking, JSON/Binary RPC, live SSE & 6 CSRF attacks -> 403" {
    const AppState = struct {
        total: i53 = 100,
    };

    const BridgeRef = struct {
        srv: ?*BridgeServer = null,
    };

    const AppCmds = struct {
        pub fn add_amount(state: *AppState, args: struct { delta: i53 }) error{NegativeDelta}!i53 {
            if (args.delta < 0) return error.NegativeDelta;
            state.total += args.delta;
            return state.total;
        }
    };

    const BlobPlugin = struct {
        pub const rpc_prefix = "blob:";

        pub fn png_magic() rpc.Bytes {
            return .init("\x89PNG\r\n\x1a\n");
        }
    };

    const WindowPlugin = struct {
        pub const rpc_prefix = "plugin:window|";

        pub fn set_title(ctx: *rpc.Ctx, args: struct { title: []const u8 }) !void {
            const ref = try ctx.requireEnv(BridgeRef);
            if (ref.srv) |srv| {
                _ = try srv.broadcastWindowTitle(args.title);
                _ = try srv.emitEvent("title:updated", "{\"ok\":true}");
                _ = try srv.evalJs("globalThis.__ranEval = 1;");
            }
        }
    };

    const TestRpc = rpc.Schema(.{
        .app = .{ .State = AppState, .Cmds = AppCmds },
        .blob = BlobPlugin,
        .window = WindowPlugin,
    });

    var state = AppState{};
    var ref = BridgeRef{};
    var router = TestRpc.bind(.{ .app = &state });

    const static_entries: []const web.StaticAsset = &.{
        .{
            .path = "/index.html",
            .bytes = "<!doctype html><html><head><title>Z-Ts Bridge</title></head><body><h1>Hello</h1></body></html>",
        },
        .{
            .path = "/media/sample.mp4",
            .bytes = "AAAA_VIDEO_PAYLOAD_0123456789_ZZZZ",
        },
    };

    const srv = try BridgeServer.start(
        testing.allocator,
        testing.io,
        (Config{
            .host = "127.0.0.1",
            .port = 0,
            .assets = .{ .entries = static_entries },
            .rpc_handler = router.handler(),
        }).withEnv(&ref),
    );
    defer srv.stopAndDeinit();
    ref.srv = srv;

    try testing.expect(srv.port() > 0);

    var url_buf: [64]u8 = undefined;
    const base_url = srv.baseUrl(&url_buf);

    const res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "node", "tests/bridge/verify_bridge_e2e.ts", base_url },
    });
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("\n=== Bridge E2E FAILED ===\nstdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
        return error.BridgeE2eFailed;
    }

    try testing.expectEqual(@as(i53, 150), state.total);
}

test "NoRpcHandler 404 sets connection: close and closes socket without draining POST body" {
    const srv = try BridgeServer.start(
        testing.allocator,
        testing.io,
        .{
            .host = "127.0.0.1",
            .port = 0,
            .rpc_handler = null,
        },
    );
    defer srv.stopAndDeinit();

    const p = srv.port();
    const post_body = "{\"a\":1234}";
    var req_buf: [1024]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "POST /__zts_ipc__/ping HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Origin: http://127.0.0.1:{d}\r\n" ++
            "Cookie: {s}={s}\r\n" ++
            "Tauri-Invoke-Key: {s}\r\n" ++
            "Connection: keep-alive\r\n" ++
            "Content-Length: {d}\r\n\r\n{s}",
        .{
            p,
            p,
            auth.cookie_name,
            srv.sessionToken(),
            srv.invokeKey(),
            post_body.len,
            post_body,
        },
    );

    const raw = try sendRawAndReadAll(p, req);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "404 Not Found") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "{\"code\":\"NoRpcHandler\"}") != null);
    try testing.expect(
        std.mem.indexOf(u8, raw, "connection: close") != null or
            std.mem.indexOf(u8, raw, "Connection: close") != null,
    );
}

test "ipc POST exposes raw body and case-insensitive headers on rpc.Ctx" {
    const RawCmds = struct {
        pub fn echo_raw(ctx: *rpc.Ctx) error{MissingHeader}![]const u8 {
            const trace = ctx.header("x-trace-id") orelse return error.MissingHeader;
            const ctype = ctx.header("CONTENT-TYPE") orelse return error.MissingHeader;
            return std.fmt.allocPrint(ctx.scratch, "{s}|{s}|{s}", .{ trace, ctype, ctx.raw_body.? }) catch
                return error.MissingHeader;
        }
    };
    const S = rpc.Schema(.{ .root = RawCmds });
    var router = S.bind(.{});

    const srv = try BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .rpc_handler = router.handler(),
    });
    defer srv.stopAndDeinit();

    const p = srv.port();
    const post_body = "raw-bytes-123";
    var req_buf: [1024]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "POST /__zts_ipc__/echo_raw HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Origin: http://127.0.0.1:{d}\r\n" ++
            "Cookie: {s}={s}\r\n" ++
            "Tauri-Invoke-Key: {s}\r\n" ++
            "Connection: close\r\n" ++
            "Content-Type: application/octet-stream\r\n" ++
            "X-Trace-Id: trace-7\r\n" ++
            "Content-Length: {d}\r\n\r\n{s}",
        .{
            p,
            p,
            auth.cookie_name,
            srv.sessionToken(),
            srv.invokeKey(),
            post_body.len,
            post_body,
        },
    );

    const raw = try sendRawAndReadAll(p, req);
    defer testing.allocator.free(raw);
    const expected = "\"trace-7|application/octet-stream|raw-bytes-123\"";
    try testing.expect(std.mem.indexOf(u8, raw, "200 OK") != null);
    try testing.expect(std.mem.indexOf(u8, raw, expected) != null);
}
