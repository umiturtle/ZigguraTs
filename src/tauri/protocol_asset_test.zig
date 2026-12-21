//! Asset & Isolation Injection Security Tests (`src/tauri/protocol_asset_test.zig`).

const std = @import("std");
const testing = std.testing;

const web = @import("zts_web");
const core = @import("zts_core");
const rpc = @import("zts_rpc");

const protocol = @import("protocol.zig");
const protocol_asset = @import("protocol_asset.zig");
const isolation = @import("isolation.zig");

const ProtocolRouter = protocol.ProtocolRouter;

test "asset:// opens filesystem assets through a pinned scope capability" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "root", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "root/hello.txt", .data = "pinned asset" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const asset_root = try std.fs.path.join(testing.allocator, &.{ root, "root" });
    defer testing.allocator.free(asset_root);

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .asset_root_dir = asset_root,
        .asset_allow_globs = &.{"**"},
    }, bound.handler());

    var response = protocol_asset.handleFilesystemAsset(&router, .{
        .window_id = core.WindowId.invalid,
        .method = "GET",
        .uri = "asset://localhost/hello.txt",
    }, "/hello.txt");
    defer response.body.deinit();
    try testing.expectEqual(@as(u16, 200), response.status_code);
    try testing.expectEqualStrings("pinned asset", response.body.slice());
}

test "asset:// returns identical 403 Forbidden Path Traversal for existing and missing outside paths (no existence oracle)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(testing.io, &root_buf);
    const base = root_buf[0..base_len];

    try tmp.dir.createDirPath(testing.io, "root");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside_existing.txt", .data = "OUTSIDE" });

    const asset_root = try std.fs.path.join(testing.allocator, &.{ base, "root" });
    defer testing.allocator.free(asset_root);
    const existing_abs = try std.fs.path.join(testing.allocator, &.{ base, "outside_existing.txt" });
    defer testing.allocator.free(existing_abs);
    const missing_abs = try std.fs.path.join(testing.allocator, &.{ base, "outside_missing.txt" });
    defer testing.allocator.free(missing_abs);

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "k",
        .asset_root_dir = asset_root,
        .asset_allow_globs = &.{"**"},
    }, bound.handler());

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    for ([_][]const u8{ existing_abs, missing_abs }) |abs_path| {
        const trimmed_abs = std.mem.trimStart(u8, abs_path, "/");
        const double_slash_uri = try std.fmt.allocPrint(testing.allocator, "asset://localhost//{s}", .{trimmed_abs});
        defer testing.allocator.free(double_slash_uri);
        const encoded_slash_uri = try std.fmt.allocPrint(testing.allocator, "asset://localhost/%2F{s}", .{trimmed_abs});
        defer testing.allocator.free(encoded_slash_uri);

        for ([_][]const u8{ double_slash_uri, encoded_slash_uri }) |probe_uri| {
            var resp = router.handleRequest(rec.host(), .{
                .window_id = win,
                .method = "GET",
                .uri = probe_uri,
            });
            defer resp.body.deinit();
            try testing.expectEqual(@as(u16, 403), resp.status_code);
            try testing.expectEqualStrings("Forbidden Path Traversal", resp.body.slice());
        }
    }
}

test "isolation:// non-HTML paths never receive app __TAURI_INTERNALS__ bootstrap even with text/html MIME override" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .label = "main" });

    const S = rpc.Schema(.{});
    var bound = S.bind(.{});
    const key = try isolation.generateKey(testing.io);
    var replay: isolation.ReplayGuard = .{};
    const hex = isolation.keyHex(key);

    const assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/isolation/index.html", .bytes = "<html><head></head><body>iso</body></html>" },
            .{ .path = "/isolation/helper.js", .bytes = "export const iso = 1;" },
            .{
                .path = "/isolation/override.js",
                .bytes = "<html><head></head><body>override</body></html>",
                .mime_type = "text/html",
            },
            .{
                .path = "/app_override.js",
                .bytes = "<html><head></head><body>app-override</body></html>",
                .mime_type = "text/html",
            },
        },
    };
    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .invoke_key = "super-secret-invoke-key",
        .assets = &assets,
        .inject_bootstrap_into_html = true,
        .isolation_key = key,
        .isolation_replay = &replay,
    }, bound.handler());

    // 1. Standard non-HTML subresource under isolation:// receives neither app bootstrap nor isolation key.
    var js_resp = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "isolation://localhost/helper.js",
    });
    defer js_resp.body.deinit();
    try testing.expectEqual(@as(u16, 200), js_resp.status_code);
    try testing.expect(std.mem.indexOf(u8, js_resp.body.slice(), "__TAURI_INTERNALS__") == null);
    try testing.expect(std.mem.indexOf(u8, js_resp.body.slice(), "__TAURI_ISOLATION_KEY__") == null);
    try testing.expect(std.mem.indexOf(u8, js_resp.body.slice(), &hex) == null);

    // 2. Non-HTML extension (.js) with explicit `mime_type = "text/html"` under isolation:// MUST NOT
    //    trigger the app `__TAURI_INTERNALS__` bootstrap fallback or leak invoke_key / isolation_key.
    var override_resp = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "isolation://localhost/override.js",
    });
    defer override_resp.body.deinit();
    try testing.expectEqual(@as(u16, 200), override_resp.status_code);
    try testing.expectEqualStrings("<html><head></head><body>override</body></html>", override_resp.body.slice());
    try testing.expect(std.mem.indexOf(u8, override_resp.body.slice(), "__TAURI_INTERNALS__") == null);
    try testing.expect(std.mem.indexOf(u8, override_resp.body.slice(), "super-secret-invoke-key") == null);
    try testing.expect(std.mem.indexOf(u8, override_resp.body.slice(), &hex) == null);

    // 3. Contrast: tauri:// with explicit `mime_type = "text/html"` still receives app_bootstrap.
    var app_resp = router.handleRequest(rec.host(), .{
        .window_id = win,
        .method = "GET",
        .uri = "tauri://localhost/app_override.js",
    });
    defer app_resp.body.deinit();
    try testing.expectEqual(@as(u16, 200), app_resp.status_code);
    try testing.expect(std.mem.indexOf(u8, app_resp.body.slice(), "__TAURI_INTERNALS__") != null);
}
