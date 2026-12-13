//! Atomic on-disk installer for `plugin:updater` (`link_libc = false`).
//!
//! Verified bytes are streamed into a unique sibling temp file (`<target>.zts-update.tmp.<seq>`),
//! flushed and synced, optionally made executable, backed up safely without ever unlinking or
//! moving the live target, and only then atomically swapped over `target_path` followed by parent
//! directory `fsync`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("builtin");

const updater = @import("mod.zig");

/// Marker embedded in sibling temporary staging files next to `target_path` / `backup_path`.
pub const temp_suffix = ".zts-update.tmp";

const max_temp_attempts = 64;
const stream_buf_size = 16 * 1024;

/// POSIX mode given to the installed file when `make_executable` is set (`rwxr-xr-x`).
pub const executable_mode: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode"))
    .fromMode(0o755)
else
    .executable_file;

var temp_counter: std.atomic.Value(u32) = .init(0);

/// Writes or streams verified update bytes to `target_path` with an atomic temp-file-then-rename swap.
///
/// The struct is plain configuration plus an `updater.Installer` vtable, so it can live on the
/// stack next to `UpdaterState` and be handed over with `installer()`.
pub const AtomicFileInstaller = struct {
    /// Reactor used for every file system call (create, sync, chmod, rename, delete).
    io: Io,
    /// Allocator for the staging session and temp path string (file payloads are never buffered here).
    allocator: Allocator,
    /// Final path of the installed file, e.g. `/usr/local/bin/myapp`.
    target_path: []const u8,
    /// When set and `target_path` exists, the previous file is copied here atomically before swap.
    backup_path: ?[]const u8 = null,
    /// Whether POSIX `0o755` permissions are applied to the installed file (`false` on Windows).
    make_executable: bool = true,

    /// Type-erases the installer for `updater.Options.installer`.
    pub fn installer(self: *AtomicFileInstaller) updater.Installer {
        return .{
            .ctx = self,
            .install = installThunk,
            .begin_staged = beginStagedThunk,
        };
    }

    fn installThunk(ctx: ?*anyopaque, bytes: []const u8, version: []const u8) updater.InstallError!void {
        const self: *AtomicFileInstaller = @ptrCast(@alignCast(ctx.?));
        return self.install(bytes, version);
    }

    fn beginStagedThunk(ctx: ?*anyopaque, version: []const u8) updater.InstallError!updater.StagedFile {
        const self: *AtomicFileInstaller = @ptrCast(@alignCast(ctx.?));
        return self.beginStaged(version);
    }

    /// Opens a staged temporary file next to `target_path` for incremental streaming writes.
    pub fn beginStaged(self: *AtomicFileInstaller, version: []const u8) updater.InstallError!updater.StagedFile {
        _ = version;
        const session = self.createSession() catch return error.InstallFailed;
        return .{ .ctx = session, .vtable = &staged_vtable };
    }

    /// Installs `bytes` (already SHA-256 and Ed25519 verified by `UpdaterState`) at `target_path`.
    pub fn install(self: *AtomicFileInstaller, bytes: []const u8, version: []const u8) updater.InstallError!void {
        const staged = try self.beginStaged(version);
        var settled = false;
        errdefer if (!settled) staged.abort();
        try staged.write(bytes);
        settled = true;
        try staged.commit();
    }

    fn createSession(self: *AtomicFileInstaller) !*StagedSession {
        const tmp = try createUniqueTemp(self.allocator, self.io, self.target_path);
        var owns_tmp = true;
        errdefer if (owns_tmp) {
            tmp.file.close(self.io);
            deleteFile(self.io, tmp.path);
            self.allocator.free(tmp.path);
        };
        const session = try self.allocator.create(StagedSession);
        owns_tmp = false;
        session.* = .{
            .io = self.io,
            .allocator = self.allocator,
            .target_path = self.target_path,
            .backup_path = self.backup_path,
            .make_executable = self.make_executable,
            .temp_path = tmp.path,
            .file = tmp.file,
        };
        session.writer = session.file.writer(session.io, &session.writer_buf);
        return session;
    }
};

const StagedSession = struct {
    io: Io,
    allocator: Allocator,
    target_path: []const u8,
    backup_path: ?[]const u8,
    make_executable: bool,
    temp_path: []u8,
    file: Io.File,
    file_closed: bool = false,
    writer_buf: [stream_buf_size]u8 = undefined,
    writer: Io.File.Writer = undefined,

    fn writeThunk(ctx: ?*anyopaque, chunk: []const u8) updater.InstallError!void {
        const self: *StagedSession = @ptrCast(@alignCast(ctx.?));
        self.writer.interface.writeAll(chunk) catch return error.InstallFailed;
    }

    fn commitThunk(ctx: ?*anyopaque) updater.InstallError!void {
        const self: *StagedSession = @ptrCast(@alignCast(ctx.?));
        self.commitImpl() catch {
            self.destroy(true);
            return error.InstallFailed;
        };
        self.destroy(false);
    }

    fn abortThunk(ctx: ?*anyopaque) void {
        const self: *StagedSession = @ptrCast(@alignCast(ctx.?));
        self.destroy(true);
    }

    fn commitImpl(self: *StagedSession) !void {
        const io = self.io;
        try self.writer.interface.flush();
        try self.file.sync(io);
        if (self.make_executable and build_options.os.tag != .windows) {
            try self.file.setPermissions(io, executable_mode);
        }
        self.file.close(io);
        self.file_closed = true;

        if (self.backup_path) |backup_path| {
            if (fileExists(io, self.target_path)) {
                try copyAtomic(self.allocator, io, self.target_path, backup_path, self.make_executable);
            }
        }

        try renamePath(io, self.temp_path, self.target_path);
        syncParentDir(io, self.target_path);
    }

    fn destroy(self: *StagedSession, delete_temp: bool) void {
        const allocator = self.allocator;
        const io = self.io;
        if (!self.file_closed) {
            self.file.close(io);
            self.file_closed = true;
        }
        if (delete_temp) deleteFile(io, self.temp_path);
        allocator.free(self.temp_path);
        allocator.destroy(self);
    }
};

const staged_vtable: updater.StagedFile.VTable = .{
    .write = StagedSession.writeThunk,
    .commit = StagedSession.commitThunk,
    .abort = StagedSession.abortThunk,
};

const TempFile = struct {
    path: []u8,
    file: Io.File,
};

fn createUniqueTemp(allocator: Allocator, io: Io, base_path: []const u8) !TempFile {
    var attempt: usize = 0;
    while (attempt < max_temp_attempts) : (attempt += 1) {
        const seq = temp_counter.fetchAdd(1, .monotonic);
        const candidate = try std.fmt.allocPrint(allocator, "{s}{s}.{d}", .{ base_path, temp_suffix, seq });
        if (Io.Dir.cwd().createFile(io, candidate, .{ .exclusive = true, .truncate = true })) |file| {
            return .{ .path = candidate, .file = file };
        } else |err| {
            allocator.free(candidate);
            if (err == error.PathAlreadyExists) continue;
            return err;
        }
    }
    return error.PathAlreadyExists;
}

/// Copies `src_path` to a unique temp file next to `dst_path`, syncs, and atomically renames it
/// over `dst_path` so `src_path` (`target_path`) stays live and unmodified during the entire backup.
fn copyAtomic(allocator: Allocator, io: Io, src_path: []const u8, dst_path: []const u8, make_executable: bool) !void {
    const src = try Io.Dir.cwd().openFile(io, src_path, .{});
    defer src.close(io);

    const tmp = try createUniqueTemp(allocator, io, dst_path);
    defer allocator.free(tmp.path);
    var renamed = false;
    errdefer if (!renamed) deleteFile(io, tmp.path);
    {
        var file_closed = false;
        errdefer if (!file_closed) tmp.file.close(io);

        var rbuf: [stream_buf_size]u8 = undefined;
        var sr = src.reader(io, &rbuf);
        var wbuf: [stream_buf_size]u8 = undefined;
        var dw = tmp.file.writer(io, &wbuf);
        var chunk: [stream_buf_size]u8 = undefined;
        while (true) {
            const n = try sr.interface.readSliceShort(&chunk);
            if (n == 0) break;
            try dw.interface.writeAll(chunk[0..n]);
        }
        try dw.interface.flush();
        if (build_options.os.tag != .windows) {
            if (src.stat(io)) |st| {
                tmp.file.setPermissions(io, st.permissions) catch {};
            } else |_| {}
            if (make_executable) {
                try tmp.file.setPermissions(io, executable_mode);
            }
        }
        try tmp.file.sync(io);
        tmp.file.close(io);
        file_closed = true;
    }
    try renamePath(io, tmp.path, dst_path);
    renamed = true;
    syncParentDir(io, dst_path);
}

fn syncParentDir(io: Io, path: []const u8) void {
    if (build_options.os.tag == .windows) return;
    const parent_path = std.fs.path.dirname(path) orelse ".";
    var parent_dir = Io.Dir.cwd().openDir(io, parent_path, .{ .iterate = true }) catch return;
    defer parent_dir.close(io);
    while (true) {
        switch (std.posix.errno(std.posix.system.fsync(parent_dir.handle))) {
            .INTR => continue,
            else => return,
        }
    }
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
    var tmp = testing.tmpDir(.{ .iterate = true });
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
    if (comptime Io.File.Permissions.has_executable_bit) {
        const bak_stat = try tmp.dir.statFile(testing.io, "app.bak", .{});
        try testing.expect(bak_stat.permissions.toMode() & 0o111 != 0);
    }
    try expectNoTempFiles(&tmp);

    // Second install overwrites the target and refreshes the backup.
    try installer.install("NEWER", "1.3.0");
    try expectFileContents(&tmp, "app", "NEWER");
    try expectFileContents(&tmp, "app.bak", "NEW-BINARY");
    try expectNoTempFiles(&tmp);

    // Without a backup path the target is simply replaced.
    var plain = AtomicFileInstaller{ .io = testing.io, .allocator = testing.allocator, .target_path = target };
    try plain.install("PLAIN", "1.4.0");
    try expectFileContents(&tmp, "app", "PLAIN");
    try expectNoTempFiles(&tmp);
}

test "AtomicFileInstaller reports InstallFailed, cleans up temp files, and leaves target intact" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    // A directory sitting on the target path makes every rename fail.
    const target = try std.fmt.allocPrint(testing.allocator, "{s}/blocked", .{dir_path});
    defer testing.allocator.free(target);
    try tmp.dir.createDir(testing.io, "blocked", .default_dir);
    var installer = AtomicFileInstaller{ .io = testing.io, .allocator = testing.allocator, .target_path = target };
    try testing.expectError(error.InstallFailed, installer.install("bytes", "9.9.9"));
    try expectNoTempFiles(&tmp);
}

test "AtomicFileInstaller retries past leftover .zts-update.tmp.* files and supports staged abort" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    const target = try std.fmt.allocPrint(testing.allocator, "{s}/app", .{dir_path});
    defer testing.allocator.free(target);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app", .data = "ORIG" });

    // Pre-create leftover temp files matching the next 3 counter values to simulate crash leftovers.
    const base_seq = temp_counter.load(.monotonic);
    var stale_names: [3][64]u8 = undefined;
    var stale_slices: [3][]const u8 = undefined;
    for (0..3) |i| {
        stale_slices[i] = try std.fmt.bufPrint(&stale_names[i], "app{s}.{d}", .{ temp_suffix, base_seq +% @as(u32, @intCast(i)) });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = stale_slices[i], .data = "stale" });
    }

    var installer = AtomicFileInstaller{ .io = testing.io, .allocator = testing.allocator, .target_path = target };
    try installer.install("RECOVERED", "2.0.0");
    try expectFileContents(&tmp, "app", "RECOVERED");

    // Clean stale leftovers before checking abort path leaves zero temp files.
    for (stale_slices) |name| tmp.dir.deleteFile(testing.io, name) catch {};
    try expectNoTempFiles(&tmp);

    const staged = try installer.beginStaged("2.1.0");
    try staged.write("HALF-WRITTEN");
    staged.abort();
    try expectFileContents(&tmp, "app", "RECOVERED");
    try expectNoTempFiles(&tmp);
}

test "AtomicFileInstaller cleans up temp files and leaks 0 bytes on every allocation failure" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    const target = try std.fmt.allocPrint(testing.allocator, "{s}/app", .{dir_path});
    defer testing.allocator.free(target);
    const backup = try std.fmt.allocPrint(testing.allocator, "{s}/app.bak", .{dir_path});
    defer testing.allocator.free(backup);

    for (0..4) |fail_idx| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "app", .data = "ORIG" });
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        var installer = AtomicFileInstaller{
            .io = testing.io,
            .allocator = fa.allocator(),
            .target_path = target,
            .backup_path = backup,
        };
        if (installer.install("NEW", "1.0.0")) |_| {
            try expectFileContents(&tmp, "app", "NEW");
            try expectFileContents(&tmp, "app.bak", "ORIG");
        } else |err| {
            try testing.expectEqual(error.InstallFailed, err);
            try expectFileContents(&tmp, "app", "ORIG");
        }
        try expectNoTempFiles(&tmp);
    }
}

/// Asserts that `name` in `tmp` holds `expect`.
fn expectFileContents(tmp: *std.testing.TmpDir, name: []const u8, expect: []const u8) !void {
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(expect, bytes);
}

/// Asserts that no `.zts-update.tmp.*` file exists in `tmp.dir`.
fn expectNoTempFiles(tmp: *std.testing.TmpDir) !void {
    var it = tmp.dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        if (std.mem.indexOf(u8, entry.name, temp_suffix) != null) return error.TestUnexpectedResult;
    }
}
