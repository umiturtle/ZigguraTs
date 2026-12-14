//! Materialise a [`plan.Package`] into a directory (`M5-03`).
//!
//! This is the only bundler module that writes to disk, and it is deliberately dumb: create the
//! parents, write the bytes, set the mode. The AppDir and the macOS `.app` are both "a directory
//! with files in it", so one writer serves both, and `zts package --format appdir` produces exactly
//! what the `.deb` payload would contain.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;

const app_mod = @import("app.zig");
const plan = @import("plan.zig");
const Package = plan.Package;

/// Writes `package` under `root` (created if missing). Existing regular files are overwritten,
/// while symlinks at any intermediate directory or target file are strictly rejected.
pub fn write(io: Io, root: Io.Dir, package: Package) !void {
    for (package.entries) |entry| {
        try plan.validateRelativePath(entry.path);
    }

    for (package.entries) |entry| {
        const slash = std.mem.lastIndexOfScalar(u8, entry.path, '/');
        const parent_rel = if (slash) |idx| entry.path[0..idx] else "";
        const leaf = if (slash) |idx| entry.path[idx + 1 ..] else entry.path;

        var cur: Io.Dir = root;
        var owns_cur = false;
        defer if (owns_cur) cur.close(io);

        if (parent_rel.len > 0) {
            var it = std.mem.splitScalar(u8, parent_rel, '/');
            while (it.next()) |comp| {
                const next = try ensureDirComponentNoFollow(io, cur, comp);
                if (owns_cur) cur.close(io);
                cur = next;
                owns_cur = true;
            }
        }
        try writeFileNoFollow(io, cur, leaf, entry.bytes, entry.mode);
    }
}

/// Creates `<parent>/<name>/` and writes `package` into it without following symlinks. Used for
/// `.AppDir` and `.app` because both formats are a named directory that the user double-clicks.
pub fn writeNamed(io: Io, parent: Io.Dir, name: []const u8, package: Package) !void {
    try app_mod.validateDisplayName(name);
    for (package.entries) |entry| {
        try plan.validateRelativePath(entry.path);
    }
    var dir = try ensureDirComponentNoFollow(io, parent, name);
    defer dir.close(io);
    try write(io, dir, package);
}

fn openDirComponentNoFollow(io: Io, dir: Io.Dir, comp: []const u8) !Io.Dir {
    const opened = dir.openDir(io, comp, .{ .access_sub_paths = true, .iterate = false, .follow_symlinks = false }) catch |err| switch (err) {
        error.NotDir => {
            if (dir.statFile(io, comp, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .sym_link) return error.SymLinkLoop;
            } else |_| {}
            return error.NotDir;
        },
        error.FileNotFound => {
            if (dir.statFile(io, comp, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .sym_link) return error.SymLinkLoop;
                return error.NotDir;
            } else |lerr| switch (lerr) {
                error.FileNotFound => return error.FileNotFound,
                else => return lerr,
            }
        },
        else => return err,
    };
    if (builtin.os.tag == .windows) {
        errdefer opened.close(io);
        const st = opened.stat(io) catch return error.AccessDenied;
        if (st.kind == .sym_link) return error.SymLinkLoop;
    }
    return opened;
}

fn ensureDirComponentNoFollow(io: Io, dir: Io.Dir, comp: []const u8) !Io.Dir {
    return openDirComponentNoFollow(io, dir, comp) catch |err| switch (err) {
        error.FileNotFound => {
            dir.createDir(io, comp, .default_dir) catch |cerr| switch (cerr) {
                error.PathAlreadyExists => {},
                else => return cerr,
            };
            return try openDirComponentNoFollow(io, dir, comp);
        },
        else => return err,
    };
}

fn writeFileNoFollow(io: Io, dir: Io.Dir, leaf: []const u8, bytes: []const u8, mode: u32) !void {
    const perms = permissionsFor(mode);
    if (dir.statFile(io, leaf, .{ .follow_symlinks = false })) |st| {
        switch (st.kind) {
            .file => {},
            .sym_link => return error.SymLinkLoop,
            .directory => return error.IsDir,
            else => return error.AccessDenied,
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var file = if (dir.createFile(io, leaf, .{
        .read = true,
        .exclusive = true,
        .permissions = perms,
    })) |created| blk: {
        errdefer created.close(io);
        if (builtin.os.tag == .windows) {
            const st = try created.stat(io);
            if (st.kind == .sym_link) return error.SymLinkLoop;
            if (st.kind != .file) return error.AccessDenied;
            try verifyWinChildPath(io, dir, created, leaf);
        }
        break :blk created;
    } else |err| switch (err) {
        error.PathAlreadyExists => blk: {
            var existing = try dir.openFile(io, leaf, .{
                .mode = .read_write,
                .follow_symlinks = false,
                .allow_directory = false,
            });
            errdefer existing.close(io);
            const st = try existing.stat(io);
            switch (st.kind) {
                .file => {},
                .sym_link => return error.SymLinkLoop,
                .directory => return error.IsDir,
                else => return error.AccessDenied,
            }
            if (builtin.os.tag == .windows) {
                try verifyWinChildPath(io, dir, existing, leaf);
            }
            try existing.setLength(io, 0);
            break :blk existing;
        },
        else => return err,
    };
    defer file.close(io);

    if (comptime Io.File.Permissions.has_executable_bit) {
        try file.setPermissions(io, perms);
    }
    try file.writeStreamingAll(io, bytes);
}

fn normalizeWinExtended(buf: []u8, len: usize) []const u8 {
    const s = buf[0..len];
    if (std.mem.startsWith(u8, s, "\\\\?\\UNC\\")) {
        buf[6] = '\\';
        return buf[6..len];
    }
    if (std.mem.startsWith(u8, s, "\\\\?\\")) return buf[4..len];
    return s;
}

fn verifyWinChildPath(io: Io, dir: Io.Dir, file: Io.File, leaf: []const u8) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = dir.realPath(io, &dir_buf) catch return error.AccessDenied;
    const file_len = file.realPath(io, &file_buf) catch return error.AccessDenied;
    const dir_path = std.mem.trimEnd(u8, normalizeWinExtended(&dir_buf, dir_len), "\\/");
    const file_path = normalizeWinExtended(&file_buf, file_len);
    var expected_buf: [std.fs.max_path_bytes]u8 = undefined;
    const expected = std.fmt.bufPrint(&expected_buf, "{s}\\{s}", .{ dir_path, leaf }) catch return error.NameTooLong;
    if (!std.ascii.eqlIgnoreCase(file_path, expected)) return error.SymLinkLoop;
}

/// Maps POSIX permission bits onto `Io.File.Permissions`, which is a bit set on POSIX and an
/// attribute word on Windows (where the executable bit does not exist and is ignored).
fn permissionsFor(mode: u32) Io.File.Permissions {
    if (comptime Io.File.Permissions.has_executable_bit) {
        return .fromMode(@intCast(mode));
    } else {
        return .default_file;
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

test "write creates parents, sets the executable bit and overwrites stale files" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const entries = [_]plan.Entry{
        .{ .path = "usr/bin/demo", .bytes = "binary", .mode = 0o755 },
        .{ .path = "usr/share/applications/demo.desktop", .bytes = "[Desktop Entry]\n", .mode = 0o644 },
    };
    const package: Package = .{ .entries = @constCast(&entries) };
    try write(io, tmp.dir, package);

    const bin = try tmp.dir.readFileAlloc(io, "usr/bin/demo", alloc, .limited(1024));
    defer alloc.free(bin);
    try testing.expectEqualStrings("binary", bin);

    const desktop = try tmp.dir.readFileAlloc(io, "usr/share/applications/demo.desktop", alloc, .limited(1024));
    defer alloc.free(desktop);
    try testing.expectEqualStrings("[Desktop Entry]\n", desktop);

    if (comptime @import("builtin").os.tag != .windows) {
        const stat = try tmp.dir.statFile(io, "usr/bin/demo", .{});
        try testing.expect(stat.permissions.readOnly() == false);
        try testing.expect(@as(u32, @intCast(stat.permissions.toMode())) & 0o111 != 0);

        const plain = try tmp.dir.statFile(io, "usr/share/applications/demo.desktop", .{});
        try testing.expect(@as(u32, @intCast(plain.permissions.toMode())) & 0o111 == 0);
    }

    // Overwriting replaces the payload instead of appending.
    const replacement = [_]plan.Entry{.{ .path = "usr/bin/demo", .bytes = "new", .mode = 0o755 }};
    try write(io, tmp.dir, .{ .entries = @constCast(&replacement) });
    const again = try tmp.dir.readFileAlloc(io, "usr/bin/demo", alloc, .limited(1024));
    defer alloc.free(again);
    try testing.expectEqualStrings("new", again);
}

test "writeNamed creates a package directory (the AppDir shape)" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const entries = [_]plan.Entry{.{ .path = "AppRun", .bytes = "#!/bin/sh\n", .mode = 0o755 }};
    try writeNamed(io, tmp.dir, "Demo.AppDir", .{ .entries = @constCast(&entries) });

    const app_run = try tmp.dir.readFileAlloc(io, "Demo.AppDir/AppRun", alloc, .limited(1024));
    defer alloc.free(app_run);
    try testing.expectEqualStrings("#!/bin/sh\n", app_run);
}

test "write truncates longer existing file with shorter bytes and updates mode" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const initial = [_]plan.Entry{
        .{ .path = "bin/tool", .bytes = "very-long-initial-payload-0123456789abcdef", .mode = 0o644 },
    };
    try write(io, tmp.dir, .{ .entries = @constCast(&initial) });

    const shorter_exec = [_]plan.Entry{
        .{ .path = "bin/tool", .bytes = "short", .mode = 0o755 },
    };
    try write(io, tmp.dir, .{ .entries = @constCast(&shorter_exec) });

    const after_exec = try tmp.dir.readFileAlloc(io, "bin/tool", alloc, .limited(1024));
    defer alloc.free(after_exec);
    try testing.expectEqualStrings("short", after_exec);

    if (comptime builtin.os.tag != .windows) {
        const st_exec = try tmp.dir.statFile(io, "bin/tool", .{});
        try testing.expect(@as(u32, @intCast(st_exec.permissions.toMode())) & 0o111 != 0);
    }

    const shorter_plain = [_]plan.Entry{
        .{ .path = "bin/tool", .bytes = "x", .mode = 0o644 },
    };
    try write(io, tmp.dir, .{ .entries = @constCast(&shorter_plain) });

    const after_plain = try tmp.dir.readFileAlloc(io, "bin/tool", alloc, .limited(1024));
    defer alloc.free(after_plain);
    try testing.expectEqualStrings("x", after_plain);

    if (comptime builtin.os.tag != .windows) {
        const st_plain = try tmp.dir.statFile(io, "bin/tool", .{});
        try testing.expect(@as(u32, @intCast(st_plain.permissions.toMode())) & 0o111 == 0);
    }
}

test "write rejects pre-existing symlink leaf without touching valid or dangling target" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "pkg", .default_dir);
    try tmp.dir.createDir(io, "outside", .default_dir);

    var pkg_dir = try tmp.dir.openDir(io, "pkg", .{ .iterate = true });
    defer pkg_dir.close(io);

    const target = try tmp.dir.createFile(io, "outside/target.txt", .{});
    try target.writeStreamingAll(io, "untouched-target");
    target.close(io);

    const valid_ok = blk: {
        tmp.dir.symLink(io, "../outside/target.txt", "pkg/valid_leaf", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => break :blk false,
            else => return err,
        };
        break :blk true;
    };
    if (valid_ok) {
        try testing.expectEqual(Io.File.Kind.file, (try pkg_dir.statFile(io, "valid_leaf", .{})).kind);
        const entry = [_]plan.Entry{.{ .path = "valid_leaf", .bytes = "pwnd", .mode = 0o644 }};
        try testing.expectError(error.SymLinkLoop, write(io, pkg_dir, .{ .entries = @constCast(&entry) }));

        const kept = try tmp.dir.readFileAlloc(io, "outside/target.txt", alloc, .limited(64));
        defer alloc.free(kept);
        try testing.expectEqualStrings("untouched-target", kept);

        const link_st = try pkg_dir.statFile(io, "valid_leaf", .{ .follow_symlinks = false });
        try testing.expectEqual(Io.File.Kind.sym_link, link_st.kind);
    }

    const dangling_ok = blk: {
        tmp.dir.symLink(io, "../outside/missing.txt", "pkg/dangling_leaf", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => break :blk false,
            else => return err,
        };
        break :blk true;
    };
    if (dangling_ok) {
        const entry = [_]plan.Entry{.{ .path = "dangling_leaf", .bytes = "pwnd", .mode = 0o644 }};
        try testing.expectError(error.SymLinkLoop, write(io, pkg_dir, .{ .entries = @constCast(&entry) }));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/missing.txt", .{}));

        const link_st = try pkg_dir.statFile(io, "dangling_leaf", .{ .follow_symlinks = false });
        try testing.expectEqual(Io.File.Kind.sym_link, link_st.kind);
    }
}
