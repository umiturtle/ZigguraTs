//! Security regression tests for `src/build_tools/embed_main.zig`.
//!
//! Covers path normalization, symlink refusal in source and output trees,
//! and symlink-safe depfile traversal and creation (`writeDepFileSafe`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;

const assets = @import("assets.zig");
const embed_main = @import("embed_main.zig");

test "Item #15: walkedRelativePathAlloc rejects traversal, absolute, colon, control chars and POSIX backslashes" {
    const bad_paths = [_][]const u8{
        "",
        "/",
        "/abs.js",
        "../secret.txt",
        "a/../b.js",
        "a/./b.js",
        ".",
        "C:drive.js",
        "a:ads.js",
        "a\x00b.js",
        "a\x7fb.js",
    };
    for (bad_paths) |p| {
        try testing.expectError(error.InvalidPath, embed_main.walkedRelativePathAlloc(testing.allocator, p));
    }
    if (builtin.os.tag != .windows) {
        try testing.expectError(error.InvalidPath, embed_main.walkedRelativePathAlloc(testing.allocator, "sub\\evil.js"));
    } else {
        const win_ok = try embed_main.walkedRelativePathAlloc(testing.allocator, "sub\\ok.js");
        defer testing.allocator.free(win_ok);
        try testing.expectEqualStrings("sub/ok.js", win_ok);
    }
}

test "Item #15 & PR #137: embedFrontendDir stages gzip twins in gzip/ without colliding with pre-compressed .gz files" {
    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    var out_tmp = testing.tmpDir(.{});
    defer out_tmp.cleanup();

    const js_body =
        "export const x = 1;\nexport const x2 = 1;\n" ++
        "export const x3 = 1;\nexport const x4 = 1;\n";
    const pre_gz = "PRECOMPRESSED_ORIGINAL_GZ_BYTES_KEEP_INTACT";

    try src_tmp.dir.createDirPath(testing.io, "assets");
    try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/app.js", .data = js_body });
    try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/app.js.gz", .data = pre_gz });

    const src_dir = try src_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer src_dir.close(testing.io);

    const summary = try embed_main.embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null);
    try testing.expectEqual(@as(usize, 2), summary.files);
    try testing.expectEqual(@as(usize, 1), summary.gzip_count);

    const staged_pre_gz = try out_tmp.dir.readFileAlloc(testing.io, "files/assets/app.js.gz", testing.allocator, .unlimited);
    defer testing.allocator.free(staged_pre_gz);
    try testing.expectEqualStrings(pre_gz, staged_pre_gz);

    const staged_twin_gz = try out_tmp.dir.readFileAlloc(testing.io, "gzip/assets/app.js.gz", testing.allocator, .unlimited);
    defer testing.allocator.free(staged_twin_gz);
    const restored = try assets.gunzipAlloc(testing.allocator, staged_twin_gz);
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings(js_body, restored);

    const manifest = try out_tmp.dir.readFileAlloc(testing.io, "assets_manifest.zig", testing.allocator, .unlimited);
    defer testing.allocator.free(manifest);
    try testing.expect(std.mem.indexOf(u8, manifest, "@embedFile(\"files/assets/app.js\")") != null);
    try testing.expect(std.mem.indexOf(u8, manifest, "@embedFile(\"files/assets/app.js.gz\")") != null);
    try testing.expect(std.mem.indexOf(u8, manifest, "@embedFile(\"gzip/assets/app.js.gz\")") != null);
}

test "Item #15: embedFrontendDir refuses symlink files in src_dir and symlinks in out_dir" {
    var outside_tmp = testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    try outside_tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "TOP_SECRET" });

    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_len = try outside_tmp.dir.realPathFile(testing.io, "secret.txt", &outside_buf);
    const outside_path = outside_buf[0..outside_len];

    // 1. Symlink file in src_dir
    {
        var src_tmp = testing.tmpDir(.{});
        defer src_tmp.cleanup();
        var out_tmp = testing.tmpDir(.{});
        defer out_tmp.cleanup();

        src_tmp.dir.symLink(testing.io, outside_path, "leak.txt", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        const src_dir = try src_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer src_dir.close(testing.io);
        try testing.expectError(error.SymlinkNotAllowed, embed_main.embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null));
    }

    // 2. Symlink intermediate directory in out_dir
    {
        var src_tmp = testing.tmpDir(.{});
        defer src_tmp.cleanup();
        var out_tmp = testing.tmpDir(.{});
        defer out_tmp.cleanup();
        var evil_dir_tmp = testing.tmpDir(.{});
        defer evil_dir_tmp.cleanup();

        var evil_buf: [std.fs.max_path_bytes]u8 = undefined;
        const evil_len = try evil_dir_tmp.dir.realPath(testing.io, &evil_buf);
        out_tmp.dir.symLink(testing.io, evil_buf[0..evil_len], "files", .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };

        try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "index.html", .data = "<h1>hi</h1>" });
        const src_dir = try src_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer src_dir.close(testing.io);
        try testing.expectError(error.SymlinkNotAllowed, embed_main.embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null));
    }

    // 3. Symlink target file (`assets_manifest.zig`) in out_dir
    {
        var src_tmp = testing.tmpDir(.{});
        defer src_tmp.cleanup();
        var out_tmp = testing.tmpDir(.{});
        defer out_tmp.cleanup();

        out_tmp.dir.symLink(testing.io, outside_path, "assets_manifest.zig", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };

        try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "index.html", .data = "<h1>hi</h1>" });
        const src_dir = try src_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer src_dir.close(testing.io);
        try testing.expectError(error.SymlinkNotAllowed, embed_main.embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null));
        const untouched = try outside_tmp.dir.readFileAlloc(testing.io, "secret.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(untouched);
        try testing.expectEqualStrings("TOP_SECRET", untouched);
    }
}

test "writeDepFileSafe supports relative nested overwrite and absolute paths while refusing symlink leaves and parents" {
    var out_tmp = testing.tmpDir(.{});
    defer out_tmp.cleanup();
    var outside_tmp = testing.tmpDir(.{});
    defer outside_tmp.cleanup();

    try outside_tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "TOP_SECRET" });
    var secret_buf: [std.fs.max_path_bytes]u8 = undefined;
    const secret_len = try outside_tmp.dir.realPathFile(testing.io, "secret.txt", &secret_buf);
    const secret_abs = secret_buf[0..secret_len];

    var outside_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_dir_len = try outside_tmp.dir.realPath(testing.io, &outside_dir_buf);
    const outside_dir_abs = outside_dir_buf[0..outside_dir_len];

    // 1. Relative nested create + overwrite + bare leaf + leading dots + invalid paths.
    try embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "nested/sub/embed.d", "first\n");
    try embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "nested/sub/embed.d", "second\n");
    const rel_got = try out_tmp.dir.readFileAlloc(testing.io, "nested/sub/embed.d", testing.allocator, .unlimited);
    defer testing.allocator.free(rel_got);
    try testing.expectEqualStrings("second\n", rel_got);

    try embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "bare.d", "bare\n");
    const bare_got = try out_tmp.dir.readFileAlloc(testing.io, "bare.d", testing.allocator, .unlimited);
    defer testing.allocator.free(bare_got);
    try testing.expectEqualStrings("bare\n", bare_got);

    try embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "./dot_rel/embed.d", "dot\n");
    const dot_got = try out_tmp.dir.readFileAlloc(testing.io, "dot_rel/embed.d", testing.allocator, .unlimited);
    defer testing.allocator.free(dot_got);
    try testing.expectEqualStrings("dot\n", dot_got);

    const sub_dir = try out_tmp.dir.openDir(testing.io, "nested", .{});
    defer sub_dir.close(testing.io);
    try embed_main.writeDepFileSafe(testing.io, sub_dir, "../up_rel/embed.d", "up\n");
    const up_got = try out_tmp.dir.readFileAlloc(testing.io, "up_rel/embed.d", testing.allocator, .unlimited);
    defer testing.allocator.free(up_got);
    try testing.expectEqualStrings("up\n", up_got);

    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "", "x"));
    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "dir/", "x"));
    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "dir\\", "x"));
    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "nested/..", "x"));
    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "nested/../escape/embed.d", "x"));
    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "nested/./embed.d", "x"));
    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "a\x01b/embed.d", "x"));
    try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "a/b\x7f.d", "x"));
    if (comptime builtin.os.tag != .windows) {
        try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "a\\b/embed.d", "x"));
        try testing.expectError(error.InvalidPath, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "a:b/embed.d", "x"));
        try embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "collapsed//sub/embed.d", "collapsed\n");
        const col_got = try out_tmp.dir.readFileAlloc(testing.io, "collapsed/sub/embed.d", testing.allocator, .unlimited);
        defer testing.allocator.free(col_got);
        try testing.expectEqualStrings("collapsed\n", col_got);
    }

    // 2. Absolute path (as passed by `zig build`).
    var out_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_abs_len = try out_tmp.dir.realPath(testing.io, &out_abs_buf);
    const abs_dep = try std.fs.path.join(testing.allocator, &.{ out_abs_buf[0..out_abs_len], "abs", "o", "embed.d" });
    defer testing.allocator.free(abs_dep);
    try embed_main.writeDepFileSafe(testing.io, Io.Dir.cwd(), abs_dep, "abs_deps\n");
    const abs_got = try out_tmp.dir.readFileAlloc(testing.io, "abs/o/embed.d", testing.allocator, .unlimited);
    defer testing.allocator.free(abs_got);
    try testing.expectEqualStrings("abs_deps\n", abs_got);

    // 3. Symlink leaf refused (outside target untouched).
    out_tmp.dir.symLink(testing.io, secret_abs, "leaf_link.d", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    try testing.expectError(error.SymlinkNotAllowed, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "leaf_link.d", "pwned"));
    const untouched = try outside_tmp.dir.readFileAlloc(testing.io, "secret.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings("TOP_SECRET", untouched);

    // 4. Symlink parent refused (nothing written inside target dir).
    out_tmp.dir.symLink(testing.io, outside_dir_abs, "sym_parent", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    try testing.expectError(error.SymlinkNotAllowed, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "sym_parent/embed.d", "pwned"));
    try testing.expectError(error.FileNotFound, outside_tmp.dir.access(testing.io, "embed.d", .{}));

    // 5. Regression: relative intermediate symlink with missing child must NOT create `sub` or write.
    try testing.expectError(error.SymlinkNotAllowed, embed_main.writeDepFileSafe(testing.io, out_tmp.dir, "sym_parent/sub/embed.d", "pwned"));
    try testing.expectError(error.FileNotFound, outside_tmp.dir.access(testing.io, "sub", .{}));

    // 6. Regression: absolute path traversing intermediate symlink with missing child must also be refused.
    const abs_sym_dep = try std.fs.path.join(testing.allocator, &.{ out_abs_buf[0..out_abs_len], "sym_parent", "sub", "embed.d" });
    defer testing.allocator.free(abs_sym_dep);
    try testing.expectError(error.SymlinkNotAllowed, embed_main.writeDepFileSafe(testing.io, Io.Dir.cwd(), abs_sym_dep, "pwned"));
    try testing.expectError(error.FileNotFound, outside_tmp.dir.access(testing.io, "sub", .{}));
}
