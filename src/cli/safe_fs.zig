//! Symlink-safe filesystem primitives for `zts init` and `zts migrate` (`src/cli/safe_fs.zig`).
//!
//! Enforces across Linux, macOS, and Windows:
//! - Rejects any `.sym_link` entry (top-level or nested, file or dir, live or dangling) before
//!   opening, reading, copying, scaffolding, or overwriting.
//! - Resolves canonical paths (`realPath`) and checks strict boundary containment (`isWithinRoot`)
//!   without prefix-collision bugs (`/tmp/web` never matches `/tmp/web-evil`).
//! - Strips trailing separators before `.follow_symlinks = false` checks so POSIX `sym/` cannot
//!   bypass `O_NOFOLLOW`/`AT_SYMLINK_NOFOLLOW`, and rejects `\`, `:`, NUL, control chars, `.`, `..`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const migrate = @import("migrate.zig");
const template = @import("template.zig");

pub const SafeFsError = error{
    UnsafePath,
    SymlinkNotAllowed,
    PathEscapesRoot,
    NotADirectory,
    NotAFile,
    IsDir,
};

pub const ScaffoldTargetStatus = enum { ok, exists_non_empty, symlink_refused };

pub const TauriConfigLoad = struct {
    conf_path: []const u8,
    src_root: []const u8,
    config_json: []const u8,
    config_in_src_tauri: bool = true,
};

/// Validates a virtual/relative POSIX path (`a/b/c.txt`). Rejects empty strings, leading `/`/`\`,
/// `\`, `:`, NUL, ASCII control chars, empty segments, `.` and `..`.
pub fn isSafeVirtualPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return false;
    for (path) |ch| {
        if (ch == '\\' or ch == ':' or ch < 0x20 or ch == 0x7f) return false;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn pathSliceEql(a: []const u8, b: []const u8) bool {
    return if (comptime builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn trimTrailingSep(path: []const u8) []const u8 {
    var p = path;
    while (p.len > 1 and (p[p.len - 1] == '/' or p[p.len - 1] == '\\')) {
        if (p.len == 3 and p[1] == ':') break;
        p = p[0 .. p.len - 1];
    }
    return p;
}

/// Returns `true` iff `canonical_candidate` is inside `canonical_root` (or equal when `allow_equal`).
/// Boundary-safe: `/tmp/web` never matches `/tmp/web-evil`.
pub fn isWithinRoot(canonical_root: []const u8, canonical_candidate: []const u8, allow_equal: bool) bool {
    const root = trimTrailingSep(canonical_root);
    const cand = trimTrailingSep(canonical_candidate);
    if (root.len == 0 or cand.len == 0) return false;
    if (cand.len == root.len) return allow_equal and pathSliceEql(root, cand);
    if (cand.len < root.len or !pathSliceEql(cand[0..root.len], root)) return false;
    if (root[root.len - 1] == '/' or root[root.len - 1] == '\\') return cand.len > root.len;
    return cand[root.len] == '/' or cand[root.len] == '\\';
}

/// Resolves `frontend_dist` into a clean POSIX path relative to the Tauri project root
/// (`dirname(src_root)` when `config_in_src_tauri` is true, `src_root` when false). Rejects
/// absolute paths, `\`, `:`, control chars, and escapes above the project root.
pub fn resolveFrontendRelFromProjectRoot(
    alloc: Allocator,
    src_leaf: []const u8,
    frontend_dist: []const u8,
    config_in_src_tauri: bool,
) (Allocator.Error || error{UnsafePath})![]u8 {
    if (!migrate.isValidFrontendDistForLayout(frontend_dist, config_in_src_tauri)) return error.UnsafePath;
    if (config_in_src_tauri and !isSafeVirtualPath(src_leaf)) return error.UnsafePath;

    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(alloc);
    if (config_in_src_tauri) try stack.append(alloc, src_leaf);

    var it = std.mem.splitScalar(u8, frontend_dist, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (stack.items.len == 0) return error.UnsafePath;
            _ = stack.pop();
            continue;
        }
        try stack.append(alloc, seg);
    }
    if (stack.items.len == 0) return error.UnsafePath;
    return try std.mem.join(alloc, "/", stack.items);
}

fn statNoSymlink(dir: Io.Dir, io: Io, sub_path: []const u8) !Io.Dir.Stat {
    return dir.statFile(io, trimTrailingSep(sub_path), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkNotAllowed,
        else => return err,
    };
}

fn openDirNoSymlink(dir: Io.Dir, io: Io, sub_path: []const u8, iterate: bool) !Io.Dir {
    const clean = trimTrailingSep(sub_path);
    const st = try statNoSymlink(dir, io, clean);
    if (st.kind == .sym_link) return error.SymlinkNotAllowed;
    if (st.kind != .directory) return error.NotADirectory;
    const opened = dir.openDir(io, clean, .{ .iterate = iterate, .follow_symlinks = false }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkNotAllowed,
        else => return err,
    };
    errdefer opened.close(io);
    const fd_st = try opened.stat(io);
    if (fd_st.kind == .sym_link) return error.SymlinkNotAllowed;
    if (fd_st.kind != .directory) return error.NotADirectory;
    return opened;
}

fn dirRealPath(dir: Io.Dir, io: Io, buf: *[Io.Dir.max_path_bytes]u8) ![]const u8 {
    const len = try dir.realPath(io, buf);
    return buf[0..len];
}

/// Opens `rel_sub` beneath `base` segment-by-segment without following symlinks, verifying
/// canonical containment inside `canonical_base`.
pub fn openSubdirNoSymlinks(
    io: Io,
    base: Io.Dir,
    canonical_base: []const u8,
    rel_sub: []const u8,
    iterate_last: bool,
) !Io.Dir {
    if (!isSafeVirtualPath(rel_sub)) return error.UnsafePath;
    var total: usize = 1;
    for (rel_sub) |c| if (c == '/') {
        total += 1;
    };

    var cur: Io.Dir = base;
    var owns_cur = false;
    errdefer if (owns_cur) cur.close(io);

    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, rel_sub, '/');
    while (it.next()) |seg| : (idx += 1) {
        const next = try openDirNoSymlink(cur, io, seg, iterate_last and (idx + 1 == total));
        if (owns_cur) cur.close(io);
        cur = next;
        owns_cur = true;
    }

    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (!isWithinRoot(canonical_base, try dirRealPath(cur, io, &real_buf), false)) return error.PathEscapesRoot;
    return cur;
}

/// Creates/opens `rel_sub` beneath `base` segment-by-segment, refusing any existing symlink at any
/// intermediate or final segment and verifying canonical containment inside `canonical_base`.
pub fn createSubdirPathSafe(
    io: Io,
    base: Io.Dir,
    canonical_base: []const u8,
    rel_sub: []const u8,
) !Io.Dir {
    if (!isSafeVirtualPath(rel_sub)) return error.UnsafePath;
    var cur: Io.Dir = base;
    var owns_cur = false;
    errdefer if (owns_cur) cur.close(io);

    var it = std.mem.splitScalar(u8, rel_sub, '/');
    while (it.next()) |seg| {
        if (statNoSymlink(cur, io, seg)) |_| {} else |err| switch (err) {
            error.FileNotFound => cur.createDir(io, seg, .default_dir) catch |mkdir_err| switch (mkdir_err) {
                error.PathAlreadyExists => {},
                else => return mkdir_err,
            },
            else => return err,
        }
        const next = try openDirNoSymlink(cur, io, seg, false);
        if (owns_cur) cur.close(io);
        cur = next;
        owns_cur = true;
    }

    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (!isWithinRoot(canonical_base, try dirRealPath(cur, io, &real_buf), false)) return error.PathEscapesRoot;
    return cur;
}

fn readOpenFileSafe(
    io: Io,
    alloc: Allocator,
    parent: Io.Dir,
    leaf: []const u8,
    canonical_root: []const u8,
    max_bytes: usize,
) ![]u8 {
    const st = try statNoSymlink(parent, io, leaf);
    if (st.kind == .sym_link) return error.SymlinkNotAllowed;
    if (st.kind == .directory) return error.IsDir;
    if (st.kind != .file) return error.NotAFile;

    var file = parent.openFile(io, leaf, .{
        .mode = .read_only,
        .follow_symlinks = false,
        .allow_directory = false,
        .resolve_beneath = builtin.os.tag == .linux,
    }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkNotAllowed,
        else => return err,
    };
    defer file.close(io);

    const fd_st = try file.stat(io);
    if (fd_st.kind == .sym_link) return error.SymlinkNotAllowed;
    if (fd_st.kind != .file) return error.NotAFile;

    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = try file.realPath(io, &real_buf);
    if (!isWithinRoot(canonical_root, real_buf[0..real_len], false)) return error.PathEscapesRoot;

    var file_reader = file.reader(io, &.{});
    return file_reader.interface.allocRemaining(alloc, .limited(max_bytes)) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |e| return e,
    };
}

/// Reads `rel_path` beneath `src_root` without following symlinks and verifying canonical containment.
pub fn readFileSafe(
    io: Io,
    alloc: Allocator,
    src_root: Io.Dir,
    canonical_src_root: []const u8,
    rel_path: []const u8,
    max_bytes: usize,
) ![]u8 {
    if (!isSafeVirtualPath(rel_path)) return error.UnsafePath;
    if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |slash| {
        const parent = try openSubdirNoSymlinks(io, src_root, canonical_src_root, rel_path[0..slash], false);
        defer parent.close(io);
        return readOpenFileSafe(io, alloc, parent, rel_path[slash + 1 ..], canonical_src_root, max_bytes);
    }
    return readOpenFileSafe(io, alloc, src_root, rel_path, canonical_src_root, max_bytes);
}

/// Writes `data` to `rel_path` beneath `dst_root`, creating intermediate directories without
/// following symlinks and refusing any existing symlink at intermediate dirs or target file.
pub fn writeFileNoSymlink(
    io: Io,
    dst_root: Io.Dir,
    canonical_dst_root: []const u8,
    rel_path: []const u8,
    data: []const u8,
) !void {
    if (!isSafeVirtualPath(rel_path)) return error.UnsafePath;

    var owned_parent: ?Io.Dir = null;
    defer if (owned_parent) |d| d.close(io);

    const parent, const leaf = if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |slash| blk: {
        const d = try createSubdirPathSafe(io, dst_root, canonical_dst_root, rel_path[0..slash]);
        owned_parent = d;
        break :blk .{ d, rel_path[slash + 1 ..] };
    } else .{ dst_root, rel_path };

    var p_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (!isWithinRoot(canonical_dst_root, try dirRealPath(parent, io, &p_buf), true)) return error.PathEscapesRoot;

    if (statNoSymlink(parent, io, leaf)) |st| {
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
        if (st.kind == .directory) return error.IsDir;
        if (st.kind != .file) return error.NotAFile;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const file, const existed = if (parent.createFile(io, leaf, .{
        .read = true,
        .exclusive = true,
        .resolve_beneath = builtin.os.tag == .linux,
    })) |created|
        .{ created, false }
    else |err| switch (err) {
        error.PathAlreadyExists => blk: {
            const st = try statNoSymlink(parent, io, leaf);
            if (st.kind == .sym_link) return error.SymlinkNotAllowed;
            if (st.kind == .directory) return error.IsDir;
            if (st.kind != .file) return error.NotAFile;

            const existing = parent.openFile(io, leaf, .{
                .mode = .read_write,
                .follow_symlinks = false,
                .allow_directory = false,
                .resolve_beneath = builtin.os.tag == .linux,
            }) catch |open_err| switch (open_err) {
                error.SymLinkLoop => return error.SymlinkNotAllowed,
                else => return open_err,
            };
            errdefer existing.close(io);
            const fd_st = try existing.stat(io);
            if (fd_st.kind == .sym_link) return error.SymlinkNotAllowed;
            if (fd_st.kind != .file) return error.NotAFile;
            break :blk .{ existing, true };
        },
        else => return err,
    };
    defer file.close(io);

    var f_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const f_len = try file.realPath(io, &f_buf);
    if (!isWithinRoot(canonical_dst_root, f_buf[0..f_len], false)) return error.PathEscapesRoot;
    if (existed) try file.setLength(io, 0);
    try file.writeStreamingAll(io, data);
}

/// Copies one file safely from `src_root/src_rel` to `dst_root/dst_rel`, refusing symlinks on
/// both sides and verifying canonical containment within both roots.
pub fn copyFileSafe(
    io: Io,
    alloc: Allocator,
    src_root: Io.Dir,
    canonical_src_root: []const u8,
    src_rel: []const u8,
    dst_root: Io.Dir,
    canonical_dst_root: []const u8,
    dst_rel: []const u8,
    max_bytes: usize,
) !void {
    const bytes = try readFileSafe(io, alloc, src_root, canonical_src_root, src_rel, max_bytes);
    defer alloc.free(bytes);
    try writeFileNoSymlink(io, dst_root, canonical_dst_root, dst_rel, bytes);
}

fn entryRelPosix(alloc: Allocator, entry_path: []const u8) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        const norm = try migrate.normalizePath(alloc, entry_path);
        errdefer alloc.free(norm);
        if (!isSafeVirtualPath(norm)) return error.UnsafePath;
        return norm;
    }
    if (!isSafeVirtualPath(entry_path)) return error.UnsafePath;
    return try alloc.dupe(u8, entry_path);
}

/// Recursively copies `src_root/src_sub` to `dst_root/dst_sub`. Refuses any `.sym_link` entry
/// (top-level or nested), verifies canonical containment, and refuses destination symlinks.
pub fn copyDirSafe(
    io: Io,
    gpa: Allocator,
    src_root: Io.Dir,
    canonical_src_root: []const u8,
    src_sub: []const u8,
    dst_root: Io.Dir,
    canonical_dst_root: []const u8,
    dst_sub: []const u8,
    max_file_bytes: usize,
) !usize {
    const src_dir = try openSubdirNoSymlinks(io, src_root, canonical_src_root, src_sub, true);
    defer src_dir.close(io);
    var src_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_src_sub = try dirRealPath(src_dir, io, &src_buf);

    const dst_dir = try createSubdirPathSafe(io, dst_root, canonical_dst_root, dst_sub);
    defer dst_dir.close(io);
    var dst_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_dst_sub = try dirRealPath(dst_dir, io, &dst_buf);

    var walker = try src_dir.walk(gpa);
    defer walker.deinit();

    var copied: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .sym_link) return error.SymlinkNotAllowed;
        const rel = try entryRelPosix(gpa, entry.path);
        defer gpa.free(rel);
        if (entry.kind == .directory) {
            const sub_dir = try createSubdirPathSafe(io, dst_dir, canonical_dst_sub, rel);
            sub_dir.close(io);
            continue;
        }
        if (entry.kind != .file) return error.NotAFile;

        const bytes = try readOpenFileSafe(io, gpa, entry.dir, entry.basename, canonical_src_sub, max_file_bytes);
        defer gpa.free(bytes);
        try writeFileNoSymlink(io, dst_dir, canonical_dst_sub, rel, bytes);
        copied += 1;
    }
    return copied;
}

const scaffold_seps = if (builtin.os.tag == .windows) "/\\" else "/";

const ScaffoldAnchor = struct {
    base: Io.Dir,
    owns_base: bool,
    rest: []const u8,
    is_abs: bool,
};

fn parseScaffoldPath(io: Io, cwd: Io.Dir, raw_path: []const u8, iterate_if_empty: bool) !ScaffoldAnchor {
    if (raw_path.len == 0) return error.UnsafePath;
    for (raw_path) |ch| {
        if (ch < 0x20 or ch == 0x7f) return error.UnsafePath;
    }
    var clean = trimTrailingSep(raw_path);

    if (comptime builtin.os.tag == .windows) {
        if (std.mem.startsWith(u8, clean, "\\\\?\\") and
            clean.len >= 7 and
            std.ascii.isAlphabetic(clean[4]) and
            clean[5] == ':' and
            (clean[6] == '\\' or clean[6] == '/'))
        {
            clean = clean[4..];
        }
        if (clean[0] == '/' or clean[0] == '\\') return error.UnsafePath;
        if (clean.len >= 2 and clean[1] == ':') {
            if (clean.len < 3 or !std.ascii.isAlphabetic(clean[0]) or (clean[2] != '\\' and clean[2] != '/')) {
                return error.UnsafePath;
            }
            const rest = std.mem.trimStart(u8, clean[3..], "/\\");
            if (std.mem.indexOfScalar(u8, rest, ':') != null) return error.UnsafePath;
            var root_buf: [3]u8 = .{ clean[0], ':', '\\' };
            const base = try Io.Dir.openDirAbsolute(io, &root_buf, .{ .iterate = iterate_if_empty and rest.len == 0 });
            return .{ .base = base, .owns_base = true, .rest = rest, .is_abs = true };
        }
        if (std.mem.indexOfScalar(u8, clean, ':') != null) return error.UnsafePath;
        return .{ .base = cwd, .owns_base = false, .rest = clean, .is_abs = false };
    }

    if (std.mem.indexOfAny(u8, clean, "\\:") != null) return error.UnsafePath;
    while (clean.len > 1 and clean[0] == '/' and clean[1] == '/') {
        clean = clean[1..];
    }
    if (clean[0] == '/') {
        if (comptime builtin.os.tag == .macos) {
            const mac_roots = [_]struct { link: []const u8, real: []const u8 }{
                .{ .link = "/tmp", .real = "/private/tmp" },
                .{ .link = "/var", .real = "/private/var" },
                .{ .link = "/etc", .real = "/private/etc" },
            };
            for (mac_roots) |m| {
                if (std.mem.eql(u8, clean, m.link) or
                    (clean.len > m.link.len and std.mem.startsWith(u8, clean, m.link) and clean[m.link.len] == '/'))
                {
                    const rest = std.mem.trimStart(u8, clean[m.link.len..], "/");
                    const base = try Io.Dir.openDirAbsolute(io, m.real, .{ .iterate = iterate_if_empty and rest.len == 0 });
                    return .{ .base = base, .owns_base = true, .rest = rest, .is_abs = true };
                }
            }
        }
        const rest = std.mem.trimStart(u8, clean, "/");
        const base = try Io.Dir.openDirAbsolute(io, "/", .{ .iterate = iterate_if_empty and rest.len == 0 });
        return .{ .base = base, .owns_base = true, .rest = rest, .is_abs = true };
    }
    return .{ .base = cwd, .owns_base = false, .rest = clean, .is_abs = false };
}

const ScaffoldPrefix = struct {
    dir: Io.Dir,
    owns_dir: bool,
    tail: []const u8,
};

fn openScaffoldPrefix(io: Io, cwd: Io.Dir, raw_path: []const u8, iterate_if_empty: bool) !ScaffoldPrefix {
    const parsed = try parseScaffoldPath(io, cwd, raw_path, iterate_if_empty);
    var cur = parsed.base;
    var owns_cur = parsed.owns_base;
    errdefer if (owns_cur) cur.close(io);
    var has_iterate = parsed.is_abs and iterate_if_empty;

    var tail = parsed.rest;
    if (!parsed.is_abs) {
        var it = std.mem.tokenizeAny(u8, parsed.rest, scaffold_seps);
        while (it.next()) |seg| {
            const after = std.mem.trimStart(u8, it.rest(), scaffold_seps);
            if (std.mem.eql(u8, seg, ".")) {
                tail = after;
                continue;
            }
            if (std.mem.eql(u8, seg, "..")) {
                const want_iter = iterate_if_empty and after.len == 0;
                const next = try openDirNoSymlink(cur, io, "..", want_iter);
                if (owns_cur) cur.close(io);
                cur = next;
                owns_cur = true;
                has_iterate = want_iter;
                tail = after;
                continue;
            }
            break;
        }
    }

    var check_it = std.mem.tokenizeAny(u8, tail, scaffold_seps);
    while (check_it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.UnsafePath;
    }

    if (tail.len == 0 and (!owns_cur or (iterate_if_empty and !has_iterate))) {
        const opened = try openDirNoSymlink(cur, io, ".", iterate_if_empty);
        if (owns_cur) cur.close(io);
        cur = opened;
        owns_cur = true;
    }
    return .{ .dir = cur, .owns_dir = owns_cur, .tail = tail };
}

fn dirTreeIsScaffoldable(io: Io, gpa: Allocator, dir: Io.Dir) bool {
    var walker = dir.walk(gpa) catch return false;
    defer walker.deinit();
    while (walker.next(io) catch return false) |entry| {
        if (entry.kind == .sym_link) return false;
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return false;
        if (std.mem.eql(u8, entry.path, ".gitignore")) continue;
        return false;
    }
    return true;
}

fn openScaffoldDirNoSymlinks(io: Io, cwd: Io.Dir, dir_path: []const u8, iterate_last: bool) !Io.Dir {
    const prefix = try openScaffoldPrefix(io, cwd, dir_path, iterate_last);
    var cur = prefix.dir;
    var owns_cur = prefix.owns_dir;
    errdefer if (owns_cur) cur.close(io);

    var it = std.mem.tokenizeAny(u8, prefix.tail, scaffold_seps);
    while (it.next()) |seg| {
        const is_last = std.mem.trim(u8, it.rest(), scaffold_seps).len == 0;
        const next = try openDirNoSymlink(cur, io, seg, iterate_last and is_last);
        if (owns_cur) cur.close(io);
        cur = next;
        owns_cur = true;
    }
    if (!owns_cur) return try openDirNoSymlink(cur, io, ".", iterate_last);
    return cur;
}

/// Returns `true` iff `dir_path` and every ancestor segment are real directories (not symlinks)
/// whose recursive tree contains no symlinks and no files other than `.gitignore`.
pub fn dirIsScaffoldable(io: Io, gpa: Allocator, cwd: Io.Dir, dir_path: []const u8) !bool {
    const dir = openScaffoldDirNoSymlinks(io, cwd, dir_path, true) catch return false;
    defer dir.close(io);
    return dirTreeIsScaffoldable(io, gpa, dir);
}

/// Checks whether `dir_path` is safe to scaffold into, refusing symlinks at the target leaf OR
/// any intermediate path segment (even when the tail does not exist yet).
pub fn checkScaffoldTarget(io: Io, gpa: Allocator, cwd: Io.Dir, dir_path: []const u8, force: bool) !ScaffoldTargetStatus {
    const prefix = try openScaffoldPrefix(io, cwd, dir_path, !force);
    var cur = prefix.dir;
    var owns_cur = prefix.owns_dir;
    defer if (owns_cur) cur.close(io);
    var it = std.mem.tokenizeAny(u8, prefix.tail, scaffold_seps);
    while (it.next()) |seg| {
        const is_last = std.mem.trim(u8, it.rest(), scaffold_seps).len == 0;
        const st = statNoSymlink(cur, io, seg) catch |err| switch (err) {
            error.FileNotFound => return .ok,
            error.SymlinkNotAllowed => return .symlink_refused,
            else => return err,
        };
        if (st.kind == .sym_link) return .symlink_refused;
        if (is_last) {
            if (st.kind != .directory) return .exists_non_empty;
            if (force) return .ok;
            const leaf = openDirNoSymlink(cur, io, seg, true) catch |err| switch (err) {
                error.SymlinkNotAllowed => return .symlink_refused,
                error.NotADirectory => return .exists_non_empty,
                else => return err,
            };
            defer leaf.close(io);
            return if (dirTreeIsScaffoldable(io, gpa, leaf)) .ok else .exists_non_empty;
        }
        if (st.kind != .directory) return error.NotADirectory;
        const next = openDirNoSymlink(cur, io, seg, false) catch |err| switch (err) {
            error.SymlinkNotAllowed => return .symlink_refused,
            else => return err,
        };
        if (owns_cur) cur.close(io);
        cur = next;
        owns_cur = true;
    }
    return if (force or dirTreeIsScaffoldable(io, gpa, cur)) .ok else .exists_non_empty;
}

/// Opens (or creates segment-by-segment without `createDirPath`) `out_dir` while refusing symlinks
/// at any intermediate segment or leaf, then writes all scaffold files safely.
pub fn writeScaffoldFilesSafe(io: Io, cwd: Io.Dir, out_dir: []const u8, files: []const template.File) !void {
    const prefix = try openScaffoldPrefix(io, cwd, out_dir, false);
    var cur = prefix.dir;
    var owns_cur = prefix.owns_dir;
    defer if (owns_cur) cur.close(io);
    var it = std.mem.tokenizeAny(u8, prefix.tail, scaffold_seps);
    while (it.next()) |seg| {
        if (statNoSymlink(cur, io, seg)) |st| {
            if (st.kind == .sym_link) return error.SymlinkNotAllowed;
            if (st.kind != .directory) return error.NotADirectory;
        } else |err| switch (err) {
            error.FileNotFound => cur.createDir(io, seg, .default_dir) catch |mkdir_err| switch (mkdir_err) {
                error.PathAlreadyExists => {},
                else => return mkdir_err,
            },
            else => return err,
        }
        const next = try openDirNoSymlink(cur, io, seg, false);
        if (owns_cur) cur.close(io);
        cur = next;
        owns_cur = true;
    }
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_out = try dirRealPath(cur, io, &real_buf);
    for (files) |file| try writeFileNoSymlink(io, cur, canonical_out, file.path, file.contents);
}

/// Writes a single file inside `dir_path` without following symlinks (used for `.fingerprint` patch).
pub fn writeFileInDirSafe(io: Io, cwd: Io.Dir, dir_path: []const u8, rel_path: []const u8, data: []const u8) !void {
    const dir = try openScaffoldDirNoSymlinks(io, cwd, dir_path, false);
    defer dir.close(io);
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    try writeFileNoSymlink(io, dir, try dirRealPath(dir, io, &real_buf), rel_path, data);
}

/// Locates and reads `tauri.conf.json` without following symlinks at `src-tauri` or `tauri.conf.json`.
pub fn readTauriConfigSafe(io: Io, arena: Allocator, cwd: Io.Dir, src: []const u8, max_bytes: usize) !TauriConfigLoad {
    const clean_src = trimTrailingSep(src);
    const src_dir = try openDirNoSymlink(cwd, io, clean_src, false);
    defer src_dir.close(io);

    var src_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_src = try dirRealPath(src_dir, io, &src_buf);

    if (readOpenFileSafe(io, arena, src_dir, "tauri.conf.json", canonical_src, max_bytes)) |bytes| {
        return .{
            .conf_path = try std.fmt.allocPrint(arena, "{s}/tauri.conf.json", .{clean_src}),
            .src_root = clean_src,
            .config_json = bytes,
            .config_in_src_tauri = pathSliceEql(std.fs.path.basename(canonical_src), "src-tauri"),
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const nested_dir = openSubdirNoSymlinks(io, src_dir, canonical_src, "src-tauri", false) catch |err| switch (err) {
        error.FileNotFound => return error.ConfigNotFound,
        else => return err,
    };
    defer nested_dir.close(io);

    var nested_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const bytes = readOpenFileSafe(io, arena, nested_dir, "tauri.conf.json", try dirRealPath(nested_dir, io, &nested_buf), max_bytes) catch |err| switch (err) {
        error.FileNotFound => return error.ConfigNotFound,
        else => return err,
    };
    return .{
        .conf_path = try std.fmt.allocPrint(arena, "{s}/src-tauri/tauri.conf.json", .{clean_src}),
        .src_root = try std.fmt.allocPrint(arena, "{s}/src-tauri", .{clean_src}),
        .config_json = bytes,
        .config_in_src_tauri = true,
    };
}

fn sourceFileLess(_: void, a: migrate.SourceFile, b: migrate.SourceFile) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

fn collectWalkedFiles(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    base: Io.Dir,
    canonical_base: []const u8,
    rel_sub: []const u8,
    max_file_bytes: usize,
) ![]migrate.SourceFile {
    const dir = openSubdirNoSymlinks(io, base, canonical_base, rel_sub, true) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);

    var sub_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_sub = try dirRealPath(dir, io, &sub_buf);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var out: std.ArrayList(migrate.SourceFile) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .sym_link) return error.SymlinkNotAllowed;
        if (entry.kind != .file) continue;
        const rel = try entryRelPosix(arena, entry.path);
        if (!migrate.isSafeRelativePath(rel)) return error.UnsafePath;
        const bytes = try readOpenFileSafe(io, arena, entry.dir, entry.basename, canonical_sub, max_file_bytes);
        try out.append(arena, .{ .path = rel, .contents = bytes });
    }
    const slice = try out.toOwnedSlice(arena);
    std.mem.sort(migrate.SourceFile, slice, {}, sourceFileLess);
    return slice;
}

/// Safely collects files from `src_root/<sub_dir>` (`capabilities`, `icons`) into `arena`.
pub fn collectSubdirFilesSafe(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    src_root: []const u8,
    sub_dir: []const u8,
    max_file_bytes: usize,
) ![]migrate.SourceFile {
    const dir = openDirNoSymlink(Io.Dir.cwd(), io, src_root, false) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    return collectWalkedFiles(io, gpa, arena, dir, try dirRealPath(dir, io, &real_buf), sub_dir, max_file_bytes);
}

/// Safely collects files from `frontendDist` resolved relative to `src_root` (`dirname(canonical(src_root))`
/// when `config_in_src_tauri` is true, or strictly inside `canonical(src_root)` when false).
pub fn collectFrontendFilesSafe(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    src_root: []const u8,
    frontend_dist: []const u8,
    config_in_src_tauri: bool,
    max_file_bytes: usize,
) ![]migrate.SourceFile {
    const src_dir = try openDirNoSymlink(Io.Dir.cwd(), io, src_root, false);
    defer src_dir.close(io);

    var src_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_src = try dirRealPath(src_dir, io, &src_buf);
    if (!config_in_src_tauri) {
        const rel_from_src = try resolveFrontendRelFromProjectRoot(arena, std.fs.path.basename(canonical_src), frontend_dist, false);
        return collectWalkedFiles(io, gpa, arena, src_dir, canonical_src, rel_from_src, max_file_bytes);
    }

    const canonical_project = std.fs.path.dirname(canonical_src) orelse return error.PathEscapesRoot;
    const rel_from_project = try resolveFrontendRelFromProjectRoot(arena, std.fs.path.basename(canonical_src), frontend_dist, true);

    const project_dir = try Io.Dir.openDirAbsolute(io, canonical_project, .{});
    defer project_dir.close(io);
    return collectWalkedFiles(io, gpa, arena, project_dir, canonical_project, rel_from_project, max_file_bytes);
}

/// Safely collects relative `*.rs` paths under `src_root/src`, refusing any symlinks or escapes.
pub fn collectRustPathsSafe(io: Io, gpa: Allocator, arena: Allocator, src_root: []const u8) ![]const []const u8 {
    const base_dir = openDirNoSymlink(Io.Dir.cwd(), io, src_root, false) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer base_dir.close(io);
    var base_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = openSubdirNoSymlinks(io, base_dir, try dirRealPath(base_dir, io, &base_buf), "src", true) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var out: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .sym_link) return error.SymlinkNotAllowed;
        if (entry.kind != .file) continue;
        const rel = try entryRelPosix(arena, entry.path);
        if (!migrate.isSafeRelativePath(rel)) return error.UnsafePath;
        if (std.mem.endsWith(u8, rel, ".rs")) try out.append(arena, rel);
    }
    const slice = try out.toOwnedSlice(arena);
    std.mem.sort([]const u8, slice, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return slice;
}
