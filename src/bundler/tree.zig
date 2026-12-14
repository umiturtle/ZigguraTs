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
    if (builtin.os.tag == .windows) {
        if (dir.statFile(io, leaf, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return error.SymLinkLoop;
            if (st.kind == .directory) return error.IsDir;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        var file = try dir.createFile(io, leaf, .{ .read = true, .permissions = perms, .truncate = false });
        defer file.close(io);
        const st = file.stat(io) catch return error.AccessDenied;
        if (st.kind == .sym_link) return error.SymLinkLoop;
        try verifyWinChildPath(io, dir, file, leaf);
        try file.setLength(io, 0);
        try file.writeStreamingAll(io, bytes);
    } else {
        var flags: std.posix.O = .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .NOFOLLOW = true,
        };
        if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        const posix_mode: std.posix.mode_t = if (@hasDecl(Io.File.Permissions, "toMode")) perms.toMode() else @intCast(mode);
        const fd = try std.posix.openat(dir.handle, leaf, flags, posix_mode);
        var file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(io);
        if (comptime Io.File.Permissions.has_executable_bit) {
            try file.setPermissions(io, perms);
        }
        try file.writeStreamingAll(io, bytes);
    }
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
