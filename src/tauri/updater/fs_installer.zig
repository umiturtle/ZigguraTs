//! Atomic on-disk installer for `plugin:updater` (`link_libc = false`).
//!
//! The verified artefact is written to a sibling temp file (`<target>.tmp`), flushed and synced,
//! optionally made executable, and only then renamed over the target path. `rename(2)` is atomic
//! on POSIX and `MoveFileExW(MOVEFILE_REPLACE_EXISTING)` is on Windows, so a crash at any moment
//! leaves either the old or the new binary on disk — never a half-written one. When a
//! `backup_path` is configured the previous file is moved aside first and restored if the final
//! rename fails.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("builtin");

const updater = @import("mod.zig");

/// Suffix appended to `target_path` for the sibling temp file.
pub const temp_suffix = ".tmp";

/// POSIX mode given to the installed file when `make_executable` is set (`rwxr-xr-x`).
pub const executable_mode: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode"))
    .fromMode(0o755)
else
    .executable_file;

/// Writes verified update bytes to `target_path` with an atomic temp-file-then-rename swap.
///
/// The struct is plain configuration plus an `updater.Installer` vtable, so it can live on the
/// stack next to `UpdaterState` and be handed over with `installer()`.
pub const AtomicFileInstaller = struct {
    /// Reactor used for every file system call (create, sync, chmod, rename, delete).
    io: Io,
    /// Allocator for the temp path string (the file contents are streamed, never buffered here).
    allocator: Allocator,
    /// Final path of the installed file, e.g. `/usr/local/bin/myapp`.
    target_path: []const u8,
    /// When set and `target_path` exists, the previous file is moved here before the swap.
    backup_path: ?[]const u8 = null,
    /// Whether POSIX `0o755` permissions are applied to the installed file (`false` on Windows).
    make_executable: bool = true,

    /// Type-erases the installer for `updater.Options.installer`.
    pub fn installer(self: *AtomicFileInstaller) updater.Installer {
        return .{ .ctx = self, .install = installThunk };
    }

    fn installThunk(ctx: ?*anyopaque, bytes: []const u8, version: []const u8) error{InstallFailed}!void {
        const self: *AtomicFileInstaller = @ptrCast(@alignCast(ctx.?));
        return self.install(bytes, version);
    }

    /// Installs `bytes` (already SHA-256 and Ed25519 verified by `UpdaterState`) at
    /// `target_path`.
    ///
    /// Every failure is collapsed into `error.InstallFailed` (the `Installer` contract): the temp
    /// file is deleted, a moved-aside backup is restored, and the previous target — if the rename
    /// never happened — is left byte-for-byte intact. `version` is informational only.
    pub fn install(self: *AtomicFileInstaller, bytes: []const u8, version: []const u8) error{InstallFailed}!void {
        _ = version;
        self.swap(bytes) catch return error.InstallFailed;
    }

    fn swap(self: *AtomicFileInstaller, bytes: []const u8) !void {
        const io = self.io;
        const seq = temp_counter.fetchAdd(1, .monotonic);
        const temp_path = try std.fmt.allocPrint(self.allocator, "{s}{s}.{d}", .{ self.target_path, temp_suffix, seq });
        defer self.allocator.free(temp_path);
        try self.writeTemp(temp_path, bytes);
        errdefer deleteFile(io, temp_path);
        const backed_up = try self.moveAside();
        errdefer if (backed_up) restore(io, self.backup_path.?, self.target_path);
        try renamePath(io, temp_path, self.target_path);
    }

    /// Writes, flushes and syncs an exclusively-created temp file, then marks it executable on POSIX.
    fn writeTemp(self: *AtomicFileInstaller, temp_path: []const u8, bytes: []const u8) !void {
        const io = self.io;
        const file = try Io.Dir.cwd().createFile(io, temp_path, .{ .exclusive = true });
        var open = true;
        errdefer if (open) file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
        if (self.make_executable and build_options.os.tag != .windows) {
            try file.setPermissions(io, executable_mode);
        }
        file.close(io);
        open = false;
    }

    /// Moves an existing target to `backup_path`; returns whether anything was moved.
    fn moveAside(self: *AtomicFileInstaller) !bool {
        const backup_path = self.backup_path orelse return false;
        const io = self.io;
        if (!fileExists(io, self.target_path)) return false;
        deleteFile(io, backup_path);
        try renamePath(io, self.target_path, backup_path);
        return true;
    }
};

var temp_counter: std.atomic.Value(u64) = .init(0);

/// Restores `from` back onto `to`, ignoring a secondary failure.
fn restore(io: Io, from: []const u8, to: []const u8) void {
    renamePath(io, from, to) catch {};
}

/// Deletes `path`, treating "already gone" as success.
fn deleteFile(io: Io, path: []const u8) void {
    Io.Dir.cwd().deleteFile(io, path) catch {};
}

/// Whether `path` names an existing file.
fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.statFile(.cwd(), io, path, .{}) catch return false;
    return true;
}

/// `rename` that works for both absolute (production) and relative (tests) paths.
fn renamePath(io: Io, from: []const u8, to: []const u8) !void {
    if (std.fs.path.isAbsolute(from) and std.fs.path.isAbsolute(to)) {
        return Io.Dir.renameAbsolute(from, to, io);
    }
    return Io.Dir.rename(.cwd(), from, .cwd(), to, io);
}

test "AtomicFileInstaller writes, swaps and backs up a real file atomically" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    const target = try std.fmt.allocPrint(testing.allocator, "{s}/app", .{dir_path});
    defer testing.allocator.free(target);
    const backup = try std.fmt.allocPrint(testing.allocator, "{s}/app.bak", .{dir_path});
    defer testing.allocator.free(backup);

    // Old binary present, so the swap has something to preserve.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app", .data = "OLD" });
    var installer = AtomicFileInstaller{
        .io = testing.io,
        .allocator = testing.allocator,
        .target_path = target,
        .backup_path = backup,
    };
    try installer.install("NEW-BINARY", "1.2.3");
    try expectFileContents(&tmp, "app", "NEW-BINARY");
    try expectFileContents(&tmp, "app.bak", "OLD");
    try expectFileAbsent(&tmp, "app.tmp");

    // Second install overwrites the target and refreshes the backup.
    try installer.install("NEWER", "1.3.0");
    try expectFileContents(&tmp, "app", "NEWER");
    try expectFileContents(&tmp, "app.bak", "NEW-BINARY");

    // Without a backup path the target is simply replaced.
    var plain = AtomicFileInstaller{ .io = testing.io, .allocator = testing.allocator, .target_path = target };
    try plain.install("PLAIN", "1.4.0");
    try expectFileContents(&tmp, "app", "PLAIN");
}

test "AtomicFileInstaller reports InstallFailed and leaves the old target intact" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    // A directory sitting on the target path makes every rename fail.
    const target = try std.fmt.allocPrint(testing.allocator, "{s}/blocked", .{dir_path});
    defer testing.allocator.free(target);
    try tmp.dir.createDir(testing.io, "blocked", .default_dir);
    var installer = AtomicFileInstaller{ .io = testing.io, .allocator = testing.allocator, .target_path = target };
    try testing.expectError(error.InstallFailed, installer.install("bytes", "9.9.9"));
    try expectFileAbsent(&tmp, "blocked" ++ temp_suffix);
}

/// Asserts that `name` in `tmp` holds `expect`.
fn expectFileContents(tmp: *std.testing.TmpDir, name: []const u8, expect: []const u8) !void {
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(expect, bytes);
}

/// Asserts that `name` does not exist in `tmp`.
fn expectFileAbsent(tmp: *std.testing.TmpDir, name: []const u8) !void {
    _ = tmp.dir.statFile(std.testing.io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.TestUnexpectedResult;
}
