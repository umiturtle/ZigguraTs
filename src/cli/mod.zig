//! `M5-02` `zts` CLI — `init` / `dev` / `build`.
//!
//! The CLI is split into pure, unit-tested pieces (`args`, `project`, `template`, `devserver`) plus
//! a thin `main.zig` that only does IO. Nothing here imports a `zts_*` module: the CLI drives the
//! user's `zig build`, it does not link the library.

pub const args = @import("args.zig");
pub const devserver = @import("devserver.zig");
pub const devserver_security = @import("devserver_security.zig");
pub const incremental = @import("incremental.zig");
pub const migrate = @import("migrate.zig");
pub const check_server = @import("check_server.zig");
pub const project = @import("project.zig");
pub const safe_fs = @import("safe_fs.zig");
pub const template = @import("template.zig");

// `main.zig` is intentionally absent from this test root: it imports the generated
// `zts_cli_options` module (the checkout path baked in by `build.zig`), which a bare
// `zig test src/cli/mod.zig` cannot provide. `zig build test` — and `zig build`, which installs
// the `zts` binary — type-check it instead.

test {
    _ = args;
    _ = devserver;
    _ = devserver_security;
    _ = incremental;
    _ = migrate;
    _ = check_server;
    _ = project;
    _ = safe_fs;
    _ = @import("safe_fs_test.zig");
    _ = template;
}

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

fn sendRawHttp(alloc: std.mem.Allocator, port: u16, raw_req: []const u8) ![]u8 {
    const io = testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(io);

    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(raw_req);
    try w.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var out: Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    _ = try r.interface.streamRemaining(&out.writer);
    return try out.toOwnedSlice();
}

test "DevServer enforces Host validation, canonical symlink containment, and Slowloris timeouts" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "web");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "web/index.html", .data = "<h1>safe</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "SECRET_LEAK" });

    const web_path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/web", .{tmp.sub_path});
    defer testing.allocator.free(web_path);

    var srv = try devserver.DevServer.startWithTimeouts(testing.allocator, io, web_path, "127.0.0.1", 0, .{
        .read_ms = 80,
        .write_ms = 2_000,
    });
    defer srv.deinit();
    const port = srv.port();

    // Valid loopback Hosts succeed.
    for ([_][]const u8{ "127.0.0.1", "LOCALHOST" }) |h| {
        const req = try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n", .{ h, port });
        defer testing.allocator.free(req);
        const resp = try sendRawHttp(testing.allocator, port, req);
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.find(u8, resp, " 200 ") != null);
    }

    // DNS rebinding, missing, empty, duplicate, wrong port, userinfo, and subdomain Hosts get 403.
    const bad_reqs = [_][]const u8{
        try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nConnection: close\r\n\r\n", .{}),
        try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n", .{}),
        try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: localhost:{d}\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{ port, port }),
        try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{}),
        try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: evil.localhost:{d}\r\nConnection: close\r\n\r\n", .{port}),
        try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: 127.0.0.1:{d}@evil.example\r\nConnection: close\r\n\r\n", .{port}),
        try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: evil.example:{d}\r\nConnection: close\r\n\r\n", .{port}),
        try std.fmt.allocPrint(testing.allocator, "GET /__zts_dev__/state HTTP/1.1\r\nHost: evil.example:{d}\r\nConnection: close\r\n\r\n", .{port}),
    };
    defer for (bad_reqs) |r| testing.allocator.free(r);
    for (bad_reqs) |r| {
        const resp = try sendRawHttp(testing.allocator, port, r);
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.find(u8, resp, " 403 ") != null);
    }

    // Slowloris stalled client times out across POSIX and Windows without starving subsequent requests.
    {
        const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
        const slow = try addr.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer slow.close(io);
        var swbuf: [128]u8 = undefined;
        var sw = slow.writer(io, &swbuf);
        try sw.interface.writeAll("GET /index.html HTTP/1.1\r\n");
        try sw.interface.flush();

        const valid_req = try std.fmt.allocPrint(testing.allocator, "GET /index.html HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{port});
        defer testing.allocator.free(valid_req);
        const ok_resp = try sendRawHttp(testing.allocator, port, valid_req);
        defer testing.allocator.free(ok_resp);
        try testing.expect(std.mem.find(u8, ok_resp, " 200 ") != null);
    }

    // Symlink escaping web/ cannot be read via DevServer.
    var rbuf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(io, &rbuf);
    const secret_abs = try std.fmt.allocPrint(testing.allocator, "{s}/outside/secret.txt", .{rbuf[0..tmp_len]});
    defer testing.allocator.free(secret_abs);
    tmp.dir.symLink(io, secret_abs, "web/leak.txt", .{ .is_directory = false }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const leak_req = try std.fmt.allocPrint(testing.allocator, "GET /leak.txt HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{port});
    defer testing.allocator.free(leak_req);
    const leak_resp = try sendRawHttp(testing.allocator, port, leak_req);
    defer testing.allocator.free(leak_resp);
    try testing.expect(std.mem.find(u8, leak_resp, " 200 ") == null);
    try testing.expect(std.mem.find(u8, leak_resp, "SECRET_LEAK") == null);
}

test "P1 regression: clean URL /docs resolves docs/index.html with text/html MIME and live-reload script" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, "docs");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "docs/index.html",
        .data = "<!doctype html><html><body><h1>Docs</h1></body></html>",
    });

    const root_path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root_path);
    var server = try devserver.DevServer.start(testing.allocator, testing.io, root_path, "127.0.0.1", 0);
    defer server.deinit();

    const req = try std.fmt.allocPrint(testing.allocator, "GET /docs HTTP/1.1\r\nhost: localhost:{d}\r\nconnection: close\r\n\r\n", .{server.port()});
    defer testing.allocator.free(req);
    const raw = try sendRawHttp(testing.allocator, server.port(), req);
    defer testing.allocator.free(raw);

    const split = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const head = raw[0..split];
    const body = raw[split + 4 ..];

    try testing.expect(std.mem.find(u8, head, " 200 ") != null);
    try testing.expect(std.mem.find(u8, head, "text/html") != null);
    try testing.expect(std.mem.find(u8, body, "<h1>Docs</h1>") != null);
    try testing.expect(std.mem.find(u8, body, "data-zts-dev") != null);
}
