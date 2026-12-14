//! Unit tests for symlink-safe filesystem primitives (`src/cli/safe_fs_test.zig`).

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const migrate = @import("migrate.zig");
const safe_fs = @import("safe_fs.zig");
const template = @import("template.zig");

fn dirRealPath(dir: Io.Dir, io: Io, buf: *[Io.Dir.max_path_bytes]u8) ![]const u8 {
    const len = try dir.realPath(io, buf);
    return buf[0..len];
}

fn createTestSymLink(dir: Io.Dir, target: []const u8, link_name: []const u8, is_dir: bool) !void {
    dir.symLink(testing.io, target, link_name, .{ .is_directory = is_dir }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
}

test "isSafeVirtualPath and isWithinRoot enforce path boundaries" {
    try testing.expect(safe_fs.isSafeVirtualPath("index.html"));
    try testing.expect(safe_fs.isSafeVirtualPath("web/assets/app.js"));
    try testing.expect(!safe_fs.isSafeVirtualPath(""));
    try testing.expect(!safe_fs.isSafeVirtualPath("/etc/passwd"));
    try testing.expect(!safe_fs.isSafeVirtualPath("\\etc\\passwd"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a\\b"));
    try testing.expect(!safe_fs.isSafeVirtualPath("C:foo"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a:b"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a\x00b"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a\nb"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a/../b"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a/./b"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a//b"));
    try testing.expect(!safe_fs.isSafeVirtualPath("a/"));

    try testing.expect(safe_fs.isWithinRoot("/tmp/web", "/tmp/web/index.html", false));
    try testing.expect(!safe_fs.isWithinRoot("/tmp/web", "/tmp/web", false));
    try testing.expect(safe_fs.isWithinRoot("/tmp/web", "/tmp/web", true));
    try testing.expect(!safe_fs.isWithinRoot("/tmp/web", "/tmp/web-evil/a.txt", false));
    try testing.expect(safe_fs.isWithinRoot("/", "/etc/passwd", false));
}

test "copyFileSafe and copyDirSafe copy regular trees and refuse symlinks on both sides" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.createDirPath(io, "dst");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.txt", .data = "hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/b.txt", .data = "world" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "TOP_SECRET" });

    const src_dir = try tmp.dir.openDir(io, "src", .{});
    defer src_dir.close(io);
    const dst_dir = try tmp.dir.openDir(io, "dst", .{});
    defer dst_dir.close(io);
    var b1: [Io.Dir.max_path_bytes]u8 = undefined;
    var b2: [Io.Dir.max_path_bytes]u8 = undefined;
    var b3: [Io.Dir.max_path_bytes]u8 = undefined;
    const src_real = try dirRealPath(src_dir, io, &b1);
    const dst_real = try dirRealPath(dst_dir, io, &b2);
    const tmp_real = try dirRealPath(tmp.dir, io, &b3);

    const copied = try safe_fs.copyDirSafe(io, testing.allocator, tmp.dir, tmp_real, "src", tmp.dir, tmp_real, "dst/copied", 1024);
    try testing.expectEqual(@as(usize, 2), copied);
    try safe_fs.copyFileSafe(io, testing.allocator, src_dir, src_real, "a.txt", dst_dir, dst_real, "single.txt", 1024);
    const got = try tmp.dir.readFileAlloc(io, "dst/copied/sub/b.txt", a, .limited(1024));
    try testing.expectEqualStrings("world", got);
    try testing.expectError(error.UnsafePath, safe_fs.copyFileSafe(io, testing.allocator, src_dir, src_real, "../outside/secret.txt", dst_dir, dst_real, "x.txt", 1024));

    const secret_abs = try std.fmt.allocPrint(a, "{s}/outside/secret.txt", .{tmp_real});
    const outside_abs = try std.fmt.allocPrint(a, "{s}/outside", .{tmp_real});
    try createTestSymLink(tmp.dir, secret_abs, "src/sub/leak.txt", false);
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.copyFileSafe(io, testing.allocator, src_dir, src_real, "sub/leak.txt", dst_dir, dst_real, "leak.txt", 1024));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.copyDirSafe(io, testing.allocator, tmp.dir, tmp_real, "src", tmp.dir, tmp_real, "dst/copy_sym", 1024));

    try createTestSymLink(tmp.dir, outside_abs, "top_link", true);
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.copyDirSafe(io, testing.allocator, tmp.dir, tmp_real, "top_link", tmp.dir, tmp_real, "dst/top_out", 1024));

    try createTestSymLink(tmp.dir, secret_abs, "dst/evil_out.txt", false);
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.copyFileSafe(io, testing.allocator, src_dir, src_real, "a.txt", dst_dir, dst_real, "evil_out.txt", 1024));
    try testing.expectEqualStrings("TOP_SECRET", try tmp.dir.readFileAlloc(io, "outside/secret.txt", a, .limited(1024)));
}

test "M1: writeFileNoSymlink verifies containment before truncating existing file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try tmp.dir.createDirPath(io, "dst");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "dst/existing.txt", .data = "KEEP_ORIGINAL_DATA" });

    const dst_dir = try tmp.dir.openDir(io, "dst", .{});
    defer dst_dir.close(io);
    const other_dir = try tmp.dir.openDir(io, "other", .{});
    defer other_dir.close(io);

    var b1: [Io.Dir.max_path_bytes]u8 = undefined;
    var b2: [Io.Dir.max_path_bytes]u8 = undefined;
    const dst_real = try dirRealPath(dst_dir, io, &b1);
    const other_real = try dirRealPath(other_dir, io, &b2);

    // Must refuse without truncating when canonical containment check fails.
    try testing.expectError(error.PathEscapesRoot, safe_fs.writeFileNoSymlink(io, dst_dir, other_real, "existing.txt", "WIPED"));
    try testing.expectEqualStrings("KEEP_ORIGINAL_DATA", try tmp.dir.readFileAlloc(io, "dst/existing.txt", a, .limited(1024)));

    // Valid overwrite within root truncates shorter payload cleanly.
    try safe_fs.writeFileNoSymlink(io, dst_dir, dst_real, "existing.txt", "ok");
    try testing.expectEqualStrings("ok", try tmp.dir.readFileAlloc(io, "dst/existing.txt", a, .limited(1024)));
}

test "dirIsScaffoldable and writeScaffoldFilesSafe refuse symlinks and protect targets" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try tmp.dir.createDirPath(io, "empty_ok");
    try tmp.dir.createDirPath(io, "git_ok");
    try tmp.dir.writeFile(io, .{ .sub_path = "git_ok/.gitignore", .data = ".zig-cache/\n" });
    try tmp.dir.createDirPath(io, "occupied");
    try tmp.dir.writeFile(io, .{ .sub_path = "occupied/keep.txt", .data = "keep" });
    try tmp.dir.createDirPath(io, "victim");
    try tmp.dir.writeFile(io, .{ .sub_path = "victim/keep.txt", .data = "ORIGINAL" });

    const tmp_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expect(try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/empty_ok", .{tmp_path})));
    try testing.expect(try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/git_ok", .{tmp_path})));
    try testing.expect(!try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/occupied", .{tmp_path})));

    const files = [_]template.File{
        .{ .path = "build.zig", .contents = "// ok\n" },
        .{ .path = "src/main.zig", .contents = "pub fn main() void {}\n" },
    };
    try safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/fresh_app", .{tmp_path}), &files);
    try testing.expectEqualStrings("pub fn main() void {}\n", try tmp.dir.readFileAlloc(io, "fresh_app/src/main.zig", a, .limited(1024)));

    var b: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_real = try dirRealPath(tmp.dir, io, &b);
    const victim_file = try std.fmt.allocPrint(a, "{s}/victim/keep.txt", .{tmp_real});
    const victim_dir = try std.fmt.allocPrint(a, "{s}/victim", .{tmp_real});

    try tmp.dir.createDirPath(io, "has_file_sym");
    try createTestSymLink(tmp.dir, victim_file, "has_file_sym/build.zig", false);
    const has_file_sym_rel = try std.fmt.allocPrint(a, "{s}/has_file_sym", .{tmp_path});
    try testing.expect(!try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), has_file_sym_rel));

    try tmp.dir.createDirPath(io, "has_dir_sym");
    try createTestSymLink(tmp.dir, victim_dir, "has_dir_sym/src", true);
    const has_dir_sym_rel = try std.fmt.allocPrint(a, "{s}/has_dir_sym", .{tmp_path});
    try testing.expect(!try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), has_dir_sym_rel));

    // Trailing slash on a symlink dir itself must still be refused.
    try createTestSymLink(tmp.dir, victim_dir, "sym_dir", true);
    try testing.expect(!try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/sym_dir/", .{tmp_path})));
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/sym_dir/", .{tmp_path}), true));

    // Dangling symlink target refused even with force = true.
    try createTestSymLink(tmp.dir, "/nonexistent/dangling_target", "dangling_out", true);
    const dangling_rel = try std.fmt.allocPrint(a, "{s}/dangling_out", .{tmp_path});
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), dangling_rel, true));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), dangling_rel, &files));

    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), has_dir_sym_rel, &files));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), has_file_sym_rel, &files));
    try testing.expectEqualStrings("ORIGINAL", try tmp.dir.readFileAlloc(io, "victim/keep.txt", a, .limited(1024)));
}

test "S6: scaffold checks reject intermediate symlinks even when tail is missing and support abs+nested and leading dot paths" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try tmp.dir.createDirPath(io, "victim/existing_sub");
    try tmp.dir.createDirPath(io, "start_here");
    try tmp.dir.createDirPath(io, "rel_base");
    try tmp.dir.writeFile(io, .{ .sub_path = "victim/keep.txt", .data = "ORIGINAL" });

    var b: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_real = try dirRealPath(tmp.dir, io, &b);
    const victim_dir = try std.fmt.allocPrint(a, "{s}/victim", .{tmp_real});
    try createTestSymLink(tmp.dir, victim_dir, "sym_dir", true);

    const tmp_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const files = [_]template.File{
        .{ .path = "build.zig", .contents = "// ok\n" },
        .{ .path = "src/main.zig", .contents = "pub fn main() void {}\n" },
    };

    // 1. Intermediate symlink with missing leaf (`sym_dir/new_app`).
    const sym_new = try std.fmt.allocPrint(a, "{s}/sym_dir/new_app", .{tmp_path});
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), sym_new, false));
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), sym_new, true));
    try testing.expect(!try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), sym_new));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), sym_new, &files));
    try testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "victim/new_app", .{}));

    // 2. Intermediate symlink + existing subdir + missing leaf (`sym_dir/existing_sub/new_app`).
    const sym_sub_new = try std.fmt.allocPrint(a, "{s}/sym_dir/existing_sub/new_app", .{tmp_path});
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), sym_sub_new, false));
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), sym_sub_new, true));
    try testing.expect(!try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), sym_sub_new));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), sym_sub_new, &files));
    try testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "victim/existing_sub/new_app", .{}));

    // 3. Absolute + nested creation and absolute intermediate symlink rejection.
    const abs_nested = try std.fmt.allocPrint(a, "{s}/abs_nested/deep/app", .{tmp_real});
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.ok, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), abs_nested, false));
    try safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), abs_nested, &files);
    try testing.expectEqualStrings("pub fn main() void {}\n", try tmp.dir.readFileAlloc(io, "abs_nested/deep/app/src/main.zig", a, .limited(1024)));
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.exists_non_empty, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), abs_nested, false));
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.ok, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), abs_nested, true));

    const abs_sym = try std.fmt.allocPrint(a, "{s}/sym_dir/abs_sub/app", .{tmp_real});
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), abs_sym, true));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), abs_sym, &files));

    // 4. Relative leading `.` and `..`, plus rejecting non-leading `..`.
    const dot_nested = try std.fmt.allocPrint(a, "./{s}/dot_nested/app", .{tmp_path});
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.ok, try safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), dot_nested, false));
    try safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), dot_nested, &files);
    try testing.expectEqualStrings("// ok\n", try tmp.dir.readFileAlloc(io, "dot_nested/app/build.zig", a, .limited(1024)));

    const start_dir = try tmp.dir.openDir(io, "start_here", .{});
    defer start_dir.close(io);
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.ok, try safe_fs.checkScaffoldTarget(io, testing.allocator, start_dir, ".", false));
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.ok, try safe_fs.checkScaffoldTarget(io, testing.allocator, start_dir, "../dotdot_nested/app", false));
    try safe_fs.writeScaffoldFilesSafe(io, start_dir, "../dotdot_nested/app", &files);
    try testing.expectEqualStrings("// ok\n", try tmp.dir.readFileAlloc(io, "dotdot_nested/app/build.zig", a, .limited(1024)));
    try testing.expectEqual(safe_fs.ScaffoldTargetStatus.symlink_refused, try safe_fs.checkScaffoldTarget(io, testing.allocator, start_dir, "../sym_dir/new_app", true));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeScaffoldFilesSafe(io, start_dir, "../sym_dir/new_app", &files));

    try safe_fs.writeScaffoldFilesSafe(io, start_dir, ".", &files);
    try testing.expectEqualStrings("// ok\n", try tmp.dir.readFileAlloc(io, "start_here/build.zig", a, .limited(1024)));

    const non_leading_dotdot = try std.fmt.allocPrint(a, "{s}/rel_base/../escape", .{tmp_path});
    try testing.expectError(error.UnsafePath, safe_fs.checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), non_leading_dotdot, false));
    try testing.expectError(error.UnsafePath, safe_fs.writeScaffoldFilesSafe(io, Io.Dir.cwd(), non_leading_dotdot, &files));
    try testing.expect(!try safe_fs.dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), non_leading_dotdot));
}

test "migrate collection helpers accept valid ../dist and refuse symlinks and escapes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try tmp.dir.createDirPath(io, "app/dist");
    try tmp.dir.createDirPath(io, "app/src-tauri/capabilities");
    try tmp.dir.createDirPath(io, "app/src-tauri/src");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/dist/index.html", .data = "<h1>ok</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/src-tauri/capabilities/main.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/src-tauri/src/lib.rs", .data = "fn main() {}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "LEAK" });

    const src_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/app/src-tauri", .{tmp.sub_path});
    const fe = try safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, src_root, "../dist", true, 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), fe.len);
    try testing.expectEqualStrings("index.html", fe[0].path);

    const caps = try safe_fs.collectSubdirFilesSafe(io, testing.allocator, a, src_root, "capabilities", 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), caps.len);

    const rs = try safe_fs.collectRustPathsSafe(io, testing.allocator, a, src_root);
    try testing.expectEqual(@as(usize, 1), rs.len);
    try testing.expectEqualStrings("lib.rs", rs[0]);

    try testing.expectError(error.UnsafePath, safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, src_root, "../../outside", true, 1024 * 1024));

    var b: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_real = try dirRealPath(tmp.dir, io, &b);
    const secret_abs = try std.fmt.allocPrint(a, "{s}/outside/secret.txt", .{tmp_real});
    try createTestSymLink(tmp.dir, secret_abs, "app/dist/leak.txt", false);
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, src_root, "../dist", true, 1024 * 1024));

    try createTestSymLink(tmp.dir, secret_abs, "app/src-tauri/src/leak.rs", false);
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.collectRustPathsSafe(io, testing.allocator, a, src_root));
}

test "M2: readTauriConfigSafe and collectFrontendFilesSafe handle src-tauri and root layouts safely" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Layout A: <src>/src-tauri/tauri.conf.json
    try tmp.dir.createDirPath(io, "nested_app/src-tauri");
    try tmp.dir.createDirPath(io, "nested_app/dist");
    try tmp.dir.writeFile(io, .{ .sub_path = "nested_app/src-tauri/tauri.conf.json", .data = "{\"build\":{\"frontendDist\":\"../dist\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested_app/dist/index.html", .data = "<h1>nested</h1>" });

    // Layout B: <src>/tauri.conf.json + sibling outside_dist that must never be reachable
    try tmp.dir.createDirPath(io, "flat_app/dist");
    try tmp.dir.createDirPath(io, "outside_dist");
    try tmp.dir.writeFile(io, .{ .sub_path = "flat_app/tauri.conf.json", .data = "{\"build\":{\"frontendDist\":\"dist\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "flat_app/dist/index.html", .data = "<h1>flat</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside_dist/secret.html", .data = "SECRET" });

    const nested_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/nested_app", .{tmp.sub_path});
    const loaded_nested = try safe_fs.readTauriConfigSafe(io, a, Io.Dir.cwd(), nested_path, 64 * 1024);
    try testing.expect(loaded_nested.config_in_src_tauri);
    try testing.expectEqualStrings("dist", try safe_fs.resolveFrontendRelFromProjectRoot(a, "src-tauri", "../dist", true));
    const nested_fe = try safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, loaded_nested.src_root, "../dist", loaded_nested.config_in_src_tauri, 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), nested_fe.len);
    try testing.expectEqualStrings("<h1>nested</h1>", nested_fe[0].contents);

    const nested_src_tauri_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/nested_app/src-tauri", .{tmp.sub_path});
    const loaded_direct_src_tauri = try safe_fs.readTauriConfigSafe(io, a, Io.Dir.cwd(), nested_src_tauri_path, 64 * 1024);
    try testing.expect(loaded_direct_src_tauri.config_in_src_tauri);
    const direct_fe = try safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, loaded_direct_src_tauri.src_root, "../dist", loaded_direct_src_tauri.config_in_src_tauri, 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), direct_fe.len);
    try testing.expectEqualStrings("<h1>nested</h1>", direct_fe[0].contents);
    try testing.expectError(error.UnsafePath, safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, loaded_direct_src_tauri.src_root, "../../outside_dist", loaded_direct_src_tauri.config_in_src_tauri, 1024 * 1024));

    const src_tauri_dir = try tmp.dir.openDir(io, "nested_app/src-tauri", .{});
    defer src_tauri_dir.close(io);
    const loaded_dot = try safe_fs.readTauriConfigSafe(io, a, src_tauri_dir, ".", 64 * 1024);
    try testing.expect(loaded_dot.config_in_src_tauri);

    const flat_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/flat_app", .{tmp.sub_path});
    const loaded_flat = try safe_fs.readTauriConfigSafe(io, a, Io.Dir.cwd(), flat_path, 64 * 1024);
    try testing.expect(!loaded_flat.config_in_src_tauri);
    try testing.expectEqualStrings(flat_path, loaded_flat.src_root);
    try testing.expectEqualStrings("dist", try safe_fs.resolveFrontendRelFromProjectRoot(a, "flat_app", "dist", false));
    try testing.expectError(error.UnsafePath, safe_fs.resolveFrontendRelFromProjectRoot(a, "flat_app", "../outside_dist", false));
    try testing.expectError(error.UnsafePath, safe_fs.resolveFrontendRelFromProjectRoot(a, "flat_app", ".", false));

    const flat_fe = try safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, loaded_flat.src_root, "dist", loaded_flat.config_in_src_tauri, 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), flat_fe.len);
    try testing.expectEqualStrings("<h1>flat</h1>", flat_fe[0].contents);
    try testing.expectError(error.UnsafePath, safe_fs.collectFrontendFilesSafe(io, testing.allocator, a, loaded_flat.src_root, "../outside_dist", loaded_flat.config_in_src_tauri, 1024 * 1024));
}

test "writeFileInDirSafe rejects intermediate and leaf symlinks while allowing nested and dot paths" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try tmp.dir.createDirPath(io, "nested/sub");
    try tmp.dir.createDirPath(io, "dot_dir");
    try tmp.dir.createDirPath(io, "victim/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "victim/keep.txt", .data = "ORIGINAL" });
    try tmp.dir.writeFile(io, .{ .sub_path = "victim/sub/keep.txt", .data = "SUB_ORIGINAL" });

    const tmp_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const nested_sub = try std.fmt.allocPrint(a, "{s}/nested/sub", .{tmp_path});
    try safe_fs.writeFileInDirSafe(io, Io.Dir.cwd(), nested_sub, "build.zig.zon", "// nested\n");
    try testing.expectEqualStrings("// nested\n", try tmp.dir.readFileAlloc(io, "nested/sub/build.zig.zon", a, .limited(1024)));

    const dot_dir = try tmp.dir.openDir(io, "dot_dir", .{});
    defer dot_dir.close(io);
    try safe_fs.writeFileInDirSafe(io, dot_dir, ".", "build.zig.zon", "// dot\n");
    try testing.expectEqualStrings("// dot\n", try tmp.dir.readFileAlloc(io, "dot_dir/build.zig.zon", a, .limited(1024)));

    var b: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_real = try dirRealPath(tmp.dir, io, &b);
    const victim_dir = try std.fmt.allocPrint(a, "{s}/victim", .{tmp_real});
    const victim_file = try std.fmt.allocPrint(a, "{s}/victim/keep.txt", .{tmp_real});
    try createTestSymLink(tmp.dir, victim_dir, "sym_dir", true);
    try createTestSymLink(tmp.dir, victim_file, "nested/sub/sym_leaf.txt", false);

    const rel_sym_sub = try std.fmt.allocPrint(a, "{s}/sym_dir/sub", .{tmp_path});
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeFileInDirSafe(io, Io.Dir.cwd(), rel_sym_sub, "build.zig.zon", "PWNED"));
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeFileInDirSafe(io, tmp.dir, "sym_dir/sub", "build.zig.zon", "PWNED"));

    const rel_sym_new = try std.fmt.allocPrint(a, "{s}/sym_dir/new_sub", .{tmp_path});
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeFileInDirSafe(io, Io.Dir.cwd(), rel_sym_new, "build.zig.zon", "PWNED"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "victim/new_sub", .{}));

    const abs_sym_sub = try std.fmt.allocPrint(a, "{s}/sym_dir/sub", .{tmp_real});
    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeFileInDirSafe(io, Io.Dir.cwd(), abs_sym_sub, "build.zig.zon", "PWNED"));

    try testing.expectError(error.SymlinkNotAllowed, safe_fs.writeFileInDirSafe(io, Io.Dir.cwd(), nested_sub, "sym_leaf.txt", "PWNED"));

    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "victim/sub/build.zig.zon", .{}));
    try testing.expectEqualStrings("ORIGINAL", try tmp.dir.readFileAlloc(io, "victim/keep.txt", a, .limited(1024)));
    try testing.expectEqualStrings("SUB_ORIGINAL", try tmp.dir.readFileAlloc(io, "victim/sub/keep.txt", a, .limited(1024)));
}
