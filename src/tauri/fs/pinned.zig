//! Sealed, descriptor-pinned filesystem capabilities for `plugin:fs` execution.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const scope_mod = @import("scope.zig");
const path = @import("../path.zig");

const Seal = opaque {};
const HandleOpaque = opaque {};
var seal_backing: u8 = 0;

fn makeSeal() *const Seal {
    return @ptrCast(&seal_backing);
}

/// Errors returned by pinned operations that may open a file or directory.
pub const PinnedOpenError = scope_mod.PinnedOpenError || error{OutOfScope};

/// Errors returned by [`PinnedTarget.createFileNoFollow`].
pub const PinnedCreateFileError = scope_mod.PinnedCreateFileError || error{UnsupportedOperation};

/// Errors returned by no-follow entry deletion.
pub const PinnedDeleteError = Io.Dir.DeleteFileError || Io.Dir.DeleteDirError || Io.Dir.StatFileError ||
    Io.Dir.Iterator.Error || scope_mod.PinnedOpenError || error{FileTooLarge};

const HandleState = struct {
    dir: Io.Dir,
    scope: *const scope_mod.Scope,
    /// Canonical path borrowed from the caller's path buffer; it must outlive the capability.
    canonical: []const u8,
    /// Optional leaf borrowed from the caller's path buffer; it must outlive the capability.
    leaf: ?[]const u8 = null,
    is_root: bool = false,
};

fn allocateHandle(scope: *const scope_mod.Scope, dir: Io.Dir, canonical: []const u8, leaf: ?[]const u8, is_root: bool) std.mem.Allocator.Error!*const HandleOpaque {
    const state = try scope.allocator.create(HandleState);
    state.* = .{ .dir = dir, .scope = scope, .canonical = canonical, .leaf = leaf, .is_root = is_root };
    return @ptrCast(state);
}

fn releaseHandle(state: *const HandleState, io: Io) void {
    const mutable = @constCast(state);
    mutable.dir.close(io);
    mutable.scope.allocator.destroy(mutable);
}

/// An open directory descriptor paired with its authorized scope and borrowed canonical path.
///
/// Move-only (single-owner): it owns a heap `HandleState` and an OS directory descriptor released by
/// `close`. Never copy it by value, since a copied handle would be closed twice.
pub const PinnedDir = struct {
    /// Opaque private handle state. `PinnedDir` is a move-only, single-owner handle owning this heap `HandleState` and an OS directory descriptor; never copy it by value or close it twice.
    _state: ?*const HandleOpaque,
    /// Private authenticity marker checked before every privileged operation.
    _seal: *const Seal,

    fn handleState(self: *const PinnedDir) *const HandleState {
        return @ptrCast(@alignCast(self._state.?));
    }

    fn verify(self: *const PinnedDir) error{OutOfScope}!void {
        if (self._seal != makeSeal() or self._state == null) return error.OutOfScope;
    }

    /// Closes this sealed directory capability. Invalid tokens are ignored.
    pub fn close(self: *PinnedDir, io: Io) void {
        if (self._seal != makeSeal() or self._state == null) return;
        releaseHandle(self.handleState(), io);
        self.* = undefined;
    }

    /// Creates an iterator for this pinned directory.
    pub fn iterate(self: *const PinnedDir) error{OutOfScope}!Io.Dir.Iterator {
        try self.verify();
        return self.handleState().dir.iterate();
    }

    /// Reads the next entry from an iterator created by this directory.
    pub fn next(self: *const PinnedDir, io: Io, iterator: *Io.Dir.Iterator) (Io.Dir.Iterator.Error || error{OutOfScope})!?Io.Dir.Entry {
        try self.verify();
        return iterator.next(io);
    }

    /// Stats a child entry without following a symlink or reparse point.
    pub fn statFileNoFollow(self: *const PinnedDir, io: Io, name: []const u8) (Io.Dir.StatFileError || error{OutOfScope})!Io.Dir.Stat {
        try self.verify();
        return self.handleState().dir.statFile(io, name, .{ .follow_symlinks = false });
    }

    /// Opens a child directory without following a symlink or reparse point.
    pub fn openDirNoFollow(self: *const PinnedDir, io: Io, name: []const u8, iterate_entries: bool) PinnedOpenError!PinnedDir {
        try self.verify();
        const state = self.handleState();
        const opened = try scope_mod.openDirComponentNoFollow(state.dir, io, name, iterate_entries);
        errdefer opened.close(io);
        try verifyWinOpenedDir(state.scope, io, opened);
        const handle = try allocateHandle(state.scope, opened, state.canonical, null, false);
        return .{ ._state = handle, ._seal = makeSeal() };
    }

    /// Unlinks a child file or symlink entry (including Windows directory symlinks / junctions)
    /// without dereferencing it.
    pub fn deleteFileNoFollow(self: *const PinnedDir, io: Io, name: []const u8) (Io.Dir.DeleteFileError || Io.Dir.DeleteDirError || error{OutOfScope})!void {
        try self.verify();
        try deleteLinkOrFile(self.handleState().dir, io, name);
    }

    /// Removes an empty child directory without traversing it.
    pub fn deleteDirNoFollow(self: *const PinnedDir, io: Io, name: []const u8) (Io.Dir.DeleteDirError || error{OutOfScope})!void {
        try self.verify();
        try self.handleState().dir.deleteDir(io, name);
    }
};

/// Unlinks `name` as a file or link; falls back to `deleteDir` when `deleteFile` answers `IsDir`.
///
/// Windows reports directory symlinks and junctions as links yet refuses to `deleteFile` them with
/// `IsDir`; `deleteDir` removes the reparse entry itself and never enters the target. A genuine
/// non-empty directory still fails (`DirNotEmpty`), so the fallback cannot recurse or follow.
fn deleteLinkOrFile(dir: Io.Dir, io: Io, name: []const u8) (Io.Dir.DeleteFileError || Io.Dir.DeleteDirError)!void {
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.IsDir => return dir.deleteDir(io, name),
        else => return err,
    };
}

test "deleteLinkOrFile removes files, links and empty dirs but never traverses or empties a directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    try deleteLinkOrFile(tmp.dir, io, "file");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "file", .{}));

    try tmp.dir.createDir(io, "empty", .default_dir);
    try deleteLinkOrFile(tmp.dir, io, "empty"); // `IsDir` fallback path
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "empty", .{}));

    try tmp.dir.createDirPath(io, "full/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "full/sub/keep", .data = "k" });
    try std.testing.expectError(error.DirNotEmpty, deleteLinkOrFile(tmp.dir, io, "full"));
    try tmp.dir.access(io, "full/sub/keep", .{});

    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "full", "link", .{ .is_directory = true });
        try deleteLinkOrFile(tmp.dir, io, "link");
        try tmp.dir.access(io, "full/sub/keep", .{});
    }
    try std.testing.expectError(error.FileNotFound, deleteLinkOrFile(tmp.dir, io, "missing"));
}

/// A pinned parent directory plus its single leaf, authorizing operations on that entry.
///
/// Move-only (single-owner): it owns a heap `HandleState` and an OS directory descriptor released by
/// `close`. Never copy it by value, since a copied handle would be closed twice.
pub const PinnedTarget = struct {
    /// Opaque private handle state. `PinnedTarget` is a move-only, single-owner handle owning this heap `HandleState` and an OS directory descriptor; never copy it by value or close it twice.
    _state: ?*const HandleOpaque,
    /// Private authenticity marker checked before every privileged operation.
    _seal: *const Seal,

    fn handleState(self: *const PinnedTarget) *const HandleState {
        return @ptrCast(@alignCast(self._state.?));
    }

    fn verify(self: *const PinnedTarget) error{OutOfScope}!void {
        if (self._seal != makeSeal() or self._state == null) return error.OutOfScope;
    }

    /// Closes this sealed target capability. Invalid tokens are ignored.
    pub fn close(self: *PinnedTarget, io: Io) void {
        if (self._seal != makeSeal() or self._state == null) return;
        releaseHandle(self.handleState(), io);
        self.* = undefined;
    }

    /// Whether this capability targets the filesystem root itself.
    pub fn isRoot(self: *const PinnedTarget) error{OutOfScope}!bool {
        try self.verify();
        return self.handleState().is_root;
    }

    /// Opens the target file without following its leaf symlink or reparse point.
    pub fn openFileNoFollow(self: *const PinnedTarget, io: Io, opts: Io.Dir.OpenFileOptions) (Io.File.OpenError || error{OutOfScope})!Io.File {
        try self.verify();
        const state = self.handleState();
        var effective = opts;
        effective.follow_symlinks = false;
        if (builtin.os.tag == .windows) {
            if (state.dir.statFile(io, state.leaf.?, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .sym_link) return error.SymLinkLoop;
            } else |err| switch (err) {
                error.FileNotFound => {},
                error.Streaming => return error.AccessDenied,
                else => |e| return e,
            }
        }
        const file = try state.dir.openFile(io, state.leaf.?, effective);
        if (builtin.os.tag == .windows) {
            errdefer file.close(io);
            // Zig 0.17.1 opens `.write_only` without FILE_READ_ATTRIBUTES, so `stat` would fail;
            // the final-path query below needs no access rights and works for every mode.
            if (effective.mode != .write_only) {
                const st = file.stat(io) catch return error.AccessDenied;
                if (st.kind == .sym_link) return error.SymLinkLoop;
            }
            try verifyWinFileFinalPath(state.scope, io, file, state.canonical);
        }
        return file;
    }

    /// Creates or opens the target file without following its leaf symlink or reparse point.
    ///
    /// On POSIX, the non-`exclusive` `openat` path does not support `opts.lock` or
    /// `opts.lock_nonblocking`; such requests fail with `error.UnsupportedOperation` rather than
    /// silently ignoring the requested lock. `exclusive` delegates to `Io.Dir.createFile`.
    pub fn createFileNoFollow(self: *const PinnedTarget, io: Io, opts: Io.Dir.CreateFileOptions) PinnedCreateFileError!Io.File {
        try self.verify();
        const state = self.handleState();
        const leaf = state.leaf.?;
        if (state.is_root) return error.IsDir;
        if (builtin.os.tag == .windows) {
            if (state.dir.statFile(io, leaf, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .sym_link) return error.SymLinkLoop;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            // Zig's Windows createFile lacks FILE_FLAG_OPEN_REPARSE_POINT. A swap to a dangling
            // symlink during create may leave a zero-byte out-of-scope file before the final-path
            // check rejects the returned descriptor. Replace this with a direct NtCreateFile wrapper.
            var create_opts = opts;
            create_opts.truncate = false;
            const file = try state.dir.createFile(io, leaf, create_opts);
            errdefer file.close(io);
            try verifyWinFileFinalPath(state.scope, io, file, state.canonical);
            if (opts.truncate) try file.setLength(io, 0);
            return file;
        }

        if (opts.exclusive) return state.dir.createFile(io, leaf, opts);
        if (opts.lock != .none or opts.lock_nonblocking) return error.UnsupportedOperation;
        var flags: std.posix.O = .{
            .ACCMODE = if (opts.read) .RDWR else .WRONLY,
            .CREAT = true,
            .TRUNC = opts.truncate,
            .NOFOLLOW = true,
        };
        if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        const mode: std.posix.mode_t = if (@hasDecl(Io.File.Permissions, "toMode")) opts.permissions.toMode() else 0o666;
        const fd = try std.posix.openat(state.dir.handle, leaf, flags, mode);
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    /// Opens the target as a directory without following its leaf symlink or reparse point.
    pub fn openDirNoFollow(self: *const PinnedTarget, io: Io, iterate_entries: bool) PinnedOpenError!PinnedDir {
        try self.verify();
        const state = self.handleState();
        const opened = try scope_mod.openDirComponentNoFollow(state.dir, io, state.leaf.?, iterate_entries);
        errdefer opened.close(io);
        try verifyWinDirHandle(state.scope, io, opened, state.canonical, null);
        const handle = try allocateHandle(state.scope, opened, state.canonical, null, false);
        return .{ ._state = handle, ._seal = makeSeal() };
    }

    /// Stats the target entry without following a symlink or reparse point.
    pub fn statFileNoFollow(self: *const PinnedTarget, io: Io) (Io.Dir.StatFileError || error{OutOfScope})!Io.Dir.Stat {
        try self.verify();
        const state = self.handleState();
        return state.dir.statFile(io, state.leaf.?, .{ .follow_symlinks = false });
    }

    /// Creates the target directory, without recursively creating ancestors.
    pub fn createDirNoFollow(self: *const PinnedTarget, io: Io) (Io.Dir.CreateDirError || error{OutOfScope})!void {
        try self.verify();
        const state = self.handleState();
        if (state.is_root) return error.PathAlreadyExists;
        try state.dir.createDir(io, state.leaf.?, .default_dir);
    }

    /// Unlinks the target file or symlink without dereferencing it.
    pub fn deleteFileNoFollow(self: *const PinnedTarget, io: Io) (Io.Dir.DeleteFileError || error{OutOfScope})!void {
        try self.verify();
        const state = self.handleState();
        if (state.is_root) return error.AccessDenied;
        try state.dir.deleteFile(io, state.leaf.?);
    }

    /// Removes an empty target directory without traversing it.
    pub fn deleteDirNoFollow(self: *const PinnedTarget, io: Io) (Io.Dir.DeleteDirError || error{OutOfScope})!void {
        try self.verify();
        const state = self.handleState();
        if (state.is_root) return error.AccessDenied;
        try state.dir.deleteDir(io, state.leaf.?);
    }

    /// Iteratively deletes the target directory without following links, bounded by depth and entry count.
    pub fn deleteTreeNoFollow(self: *const PinnedTarget, io: Io) PinnedDeleteError!void {
        try self.verify();
        const state = self.handleState();
        if (state.is_root) return error.AccessDenied;
        if (!state.scope.hasRecursiveRootCovering(state.canonical)) return error.OutOfScope;
        const max_depth = 64;
        var budget: usize = 65_536;
        const Frame = struct {
            dir: PinnedDir,
            iterator: Io.Dir.Iterator,
            parent_leaf: []const u8,
            is_root: bool,
        };
        var stack: [max_depth]Frame = undefined;
        var sp: usize = 0;
        var root_dir = try self.openDirNoFollow(io, true);
        const root_iterator = root_dir.iterate() catch |err| {
            root_dir.close(io);
            return err;
        };
        stack[sp] = .{ .dir = root_dir, .iterator = root_iterator, .parent_leaf = "", .is_root = true };
        sp += 1;
        defer while (sp > 0) {
            sp -= 1;
            stack[sp].dir.close(io);
        };

        while (sp > 0) {
            const top = &stack[sp - 1];
            const entry = (try top.dir.next(io, &top.iterator)) orelse {
                const is_root = top.is_root;
                const parent_leaf = top.parent_leaf;
                sp -= 1;
                top.dir.close(io);
                if (is_root) {
                    try self.deleteDirNoFollow(io);
                } else {
                    stack[sp - 1].dir.deleteDirNoFollow(io, parent_leaf) catch |err| switch (err) {
                        error.NotDir, error.SymLinkLoop => try stack[sp - 1].dir.deleteFileNoFollow(io, parent_leaf),
                        else => return err,
                    };
                }
                continue;
            };
            if (budget == 0) return error.FileTooLarge;
            budget -= 1;

            const st = top.dir.statFileNoFollow(io, entry.name) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (st.kind != .directory) {
                try top.dir.deleteFileNoFollow(io, entry.name);
                continue;
            }
            if (sp >= max_depth) return error.FileTooLarge;

            const child = top.dir.openDirNoFollow(io, entry.name, true) catch |err| switch (err) {
                error.SymLinkLoop, error.NotDir => blk: {
                    const current = top.dir.statFileNoFollow(io, entry.name) catch |stat_err| return stat_err;
                    if (current.kind == .directory) return err;
                    try top.dir.deleteFileNoFollow(io, entry.name);
                    break :blk null;
                },
                else => return err,
            };
            if (child) |opened_child| {
                var dir = opened_child;
                const iterator = dir.iterate() catch |err| {
                    dir.close(io);
                    return err;
                };
                stack[sp] = .{ .dir = dir, .iterator = iterator, .parent_leaf = entry.name, .is_root = false };
                sp += 1;
            }
        }
    }

    /// Renames this target entry to another sealed target under the same scope.
    pub fn renameTo(self: *const PinnedTarget, io: Io, destination: *const PinnedTarget) (Io.Dir.RenameError || error{OutOfScope})!void {
        try self.verify();
        try destination.verify();
        const source = self.handleState();
        const dest = destination.handleState();
        if (source.scope != dest.scope or source.is_root or dest.is_root) return error.OutOfScope;
        try source.dir.rename(source.leaf.?, dest.dir, dest.leaf.?, io);
    }
};

/// Compatibility alias for the pinned target entry token.
pub const PinnedEntry = PinnedTarget;
/// Compatibility alias for the pinned target parent/leaf token.
pub const PinnedParent = PinnedTarget;

/// Opens a validated canonical target's parent and returns a sealed target capability.
pub fn openPinnedParent(scope: *const scope_mod.Scope, io: Io, canonical: []const u8) PinnedOpenError!PinnedTarget {
    const parts = try validateCanonicalParts(scope, canonical);
    var cur = try Io.Dir.openDirAbsolute(io, parts.root, .{ .access_sub_paths = true, .iterate = false, .follow_symlinks = false });
    errdefer cur.close(io);

    var end = canonical.len;
    while (end > parts.root.len and isSep(scope.style, canonical[end - 1])) : (end -= 1) {}
    if (end <= parts.root.len) {
        try verifyWinDirHandle(scope, io, cur, parts.root, ".");
        return .{ ._state = try allocateHandle(scope, cur, parts.root, ".", true), ._seal = makeSeal() };
    }

    var leaf_start = end;
    while (leaf_start > parts.root.len and !isSep(scope.style, canonical[leaf_start - 1])) : (leaf_start -= 1) {}
    const leaf = canonical[leaf_start..end];
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return error.InvalidPath;

    try verifyWinDirHandle(scope, io, cur, parts.root, null);
    const parent_rest = if (leaf_start > parts.root.len) canonical[parts.root.len..leaf_start] else "";
    var it = ComponentIter{ .style = scope.style, .rest = parent_rest };
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return error.InvalidPath;
        const next = try scope_mod.openDirComponentNoFollow(cur, io, comp, false);
        cur.close(io);
        cur = next;
        try verifyWinDirHandle(scope, io, cur, canonical[0..compEndOffset(canonical, comp)], null);
    }
    try verifyWinDirHandle(scope, io, cur, canonical[0..leaf_start], leaf);
    return .{ ._state = try allocateHandle(scope, cur, canonical[0..end], leaf, false), ._seal = makeSeal() };
}

/// Alias builder for [`openPinnedParent`], used when a caller explicitly pins a target.
pub fn pinTarget(scope: *const scope_mod.Scope, io: Io, canonical: []const u8) PinnedOpenError!PinnedTarget {
    return openPinnedParent(scope, io, canonical);
}

/// Opens a validated canonical directory as a sealed directory capability.
pub fn openPinnedDir(scope: *const scope_mod.Scope, io: Io, canonical: []const u8, iterate_entries: bool) PinnedOpenError!PinnedDir {
    return pinDir(scope, io, canonical, iterate_entries);
}

/// Alias builder for [`openPinnedDir`], used when a caller explicitly pins a directory.
pub fn pinDir(scope: *const scope_mod.Scope, io: Io, canonical: []const u8, iterate_entries: bool) PinnedOpenError!PinnedDir {
    var target = try openPinnedParent(scope, io, canonical);
    defer target.close(io);
    return target.openDirNoFollow(io, iterate_entries);
}

/// Creates a canonical directory path component-by-component without following symlinks.
pub fn createDirPathPinned(scope: *const scope_mod.Scope, io: Io, canonical: []const u8) scope_mod.PinnedCreateDirError!void {
    const parts = try validateCanonicalParts(scope, canonical);
    var cur = try Io.Dir.openDirAbsolute(io, parts.root, .{ .access_sub_paths = true, .iterate = false, .follow_symlinks = false });
    defer cur.close(io);
    try verifyWinDirHandle(scope, io, cur, parts.root, null);

    var parent_prefix: []const u8 = parts.root;
    var it = ComponentIter{ .style = scope.style, .rest = parts.rest };
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return error.InvalidPath;
        const comp_prefix = canonical[0..compEndOffset(canonical, comp)];
        const next = scope_mod.openDirComponentNoFollow(cur, io, comp, false) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (!scope.allowsCanonical(comp_prefix)) return error.OutOfScope;
                if (builtin.os.tag == .windows) try verifyWinDirHandle(scope, io, cur, parent_prefix, null);
                cur.createDir(io, comp, .default_dir) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => {},
                    else => return create_err,
                };
                break :blk try scope_mod.openDirComponentNoFollow(cur, io, comp, false);
            },
            else => return err,
        };
        errdefer next.close(io);
        try verifyWinDirHandle(scope, io, next, comp_prefix, null);
        cur.close(io);
        cur = next;
        parent_prefix = comp_prefix;
    }
}

fn validateCanonicalParts(scope: *const scope_mod.Scope, canonical: []const u8) PinnedOpenError!scope_mod.SplitRoot {
    if (canonical.len == 0 or !path.isAbsoluteWithStyle(scope.style, canonical)) return error.InvalidPath;
    if (!scope.allowsCanonical(canonical)) return error.OutOfScope;
    const parts = scope_mod.splitRoot(scope.style, canonical);
    if (parts.root.len == 0) return error.InvalidPath;
    return parts;
}

fn isSep(style: path.PathStyle, c: u8) bool {
    return switch (style) {
        .posix => c == '/',
        .windows => c == '\\' or c == '/',
    };
}

const ComponentIter = struct {
    style: path.PathStyle,
    rest: []const u8,
    cursor: usize = 0,

    fn next(self: *ComponentIter) ?[]const u8 {
        while (self.cursor < self.rest.len) {
            const start = self.cursor;
            var end = start;
            while (end < self.rest.len and !isSep(self.style, self.rest[end])) : (end += 1) {}
            self.cursor = end + 1;
            if (end > start) return self.rest[start..end];
        }
        return null;
    }
};

fn compEndOffset(base: []const u8, comp: []const u8) usize {
    return (@intFromPtr(comp.ptr) + comp.len) - @intFromPtr(base.ptr);
}

fn trimWinSep(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and isSep(.windows, p[end - 1]) and !(end == 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':')) : (end -= 1) {}
    return p[0..end];
}

fn winPathMatches(case_insensitive: bool, actual: []const u8, expected: []const u8) bool {
    const a = trimWinSep(actual);
    const e = trimWinSep(expected);
    if (a.len != e.len) return false;
    for (a, e) |ca, ce| {
        if (isSep(.windows, ca) and isSep(.windows, ce)) continue;
        if ((if (case_insensitive) std.ascii.toLower(ca) else ca) != (if (case_insensitive) std.ascii.toLower(ce) else ce)) return false;
    }
    return true;
}

fn normalizeWinExtendedPath(buf: []u8, len: usize) []const u8 {
    const s = buf[0..len];
    if (std.mem.startsWith(u8, s, "\\\\?\\UNC\\")) {
        buf[6] = '\\';
        return buf[6..len];
    }
    if (std.mem.startsWith(u8, s, "\\\\?\\")) return buf[4..len];
    return s;
}

fn verifyWinFileFinalPath(scope: *const scope_mod.Scope, io: Io, file: Io.File, expected: []const u8) (Io.File.OpenError || error{OutOfScope})!void {
    if (builtin.os.tag != .windows) return;
    var rp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = file.realPath(io, &rp_buf) catch return error.AccessDenied;
    const actual = normalizeWinExtendedPath(&rp_buf, len);
    if (!scope.allowsCanonical(actual) or !winPathMatches(scope.case_insensitive, actual, expected)) return error.OutOfScope;
}

fn verifyWinDirHandle(scope: *const scope_mod.Scope, io: Io, dir: Io.Dir, expected_prefix: []const u8, leaf: ?[]const u8) scope_mod.PinnedOpenError!void {
    if (builtin.os.tag != .windows) return;
    const st = try dir.stat(io);
    if (st.kind == .sym_link) return error.SymLinkLoop;
    if (st.kind != .directory) return error.NotDir;

    var rp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const actual = normalizeWinExtendedPath(&rp_buf, try dir.realPath(io, &rp_buf));
    if (!winPathMatches(scope.case_insensitive, actual, expected_prefix)) return error.OutOfScope;
    if (scope.allowsCanonical(expected_prefix) and !scope.allowsCanonical(actual)) return error.OutOfScope;

    const name = leaf orelse return;
    if (std.mem.eql(u8, name, ".")) return if (scope.allowsCanonical(actual)) {} else error.OutOfScope;
    var joined_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sep: []const u8 = if (actual.len == 0 or !isSep(.windows, actual[actual.len - 1])) "\\" else "";
    const joined = std.fmt.bufPrint(&joined_buf, "{s}{s}{s}", .{ actual, sep, name }) catch return error.NameTooLong;
    if (!scope.allowsCanonical(joined)) return error.OutOfScope;
}

fn verifyWinOpenedDir(scope: *const scope_mod.Scope, io: Io, dir: Io.Dir) PinnedOpenError!void {
    if (builtin.os.tag != .windows) return;
    const st = try dir.stat(io);
    if (st.kind == .sym_link) return error.SymLinkLoop;
    if (st.kind != .directory) return error.NotDir;
    var rp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const actual = normalizeWinExtendedPath(&rp_buf, try dir.realPath(io, &rp_buf));
    if (!scope.allowsCanonical(actual)) return error.OutOfScope;
}

test "PinnedTarget.openFileNoFollow opens an existing file write_only and truncates it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "wo.txt", .data = "data" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const style = path.PathStyle.current();
    const canonical = try std.fmt.allocPrint(std.testing.allocator, "{s}{c}wo.txt", .{ root, style.sep() });
    defer std.testing.allocator.free(canonical);
    var scope = try scope_mod.Scope.initCanonical(std.testing.allocator, io, style, &.{.{ .path = root }});
    defer scope.deinit();
    var target = try openPinnedParent(&scope, io, canonical);
    defer target.close(io);
    const file = try target.openFileNoFollow(io, .{ .mode = .write_only, .allow_directory = false });
    defer file.close(io);
    try file.setLength(io, 0);
    try std.testing.expectEqual(@as(u64, 0), (try tmp.dir.statFile(io, "wo.txt", .{})).size);
}
