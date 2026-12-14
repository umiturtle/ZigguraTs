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

/// Resolves `frontend_dist` (relative to `src-tauri/`) into a clean POSIX path relative to the
/// parent Tauri project root. Rejects absolute paths, `\`, `:`, control chars, and escapes above
/// the project root (`../../etc/passwd`).
pub fn resolveFrontendRelFromProjectRoot(
    alloc: Allocator,
    src_leaf: []const u8,
    frontend_dist: []const u8,
) (Allocator.Error || error{UnsafePath})![]u8 {
    if (!isSafeVirtualPath(src_leaf) or !migrate.isValidFrontendDist(frontend_dist)) return error.UnsafePath;

    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(alloc);
    try stack.append(alloc, src_leaf);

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

    var file = parent.createFile(io, leaf, .{
        .read = true,
        .exclusive = true,
        .resolve_beneath = builtin.os.tag == .linux,
    }) catch |err| switch (err) {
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
            try existing.setLength(io, 0);
            break :blk existing;
        },
        else => return err,
    };
    defer file.close(io);

    var f_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const f_len = try file.realPath(io, &f_buf);
    if (!isWithinRoot(canonical_dst_root, f_buf[0..f_len], false)) return error.PathEscapesRoot;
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

/// Returns `true` iff `dir_path` is a real directory (not a symlink) whose entire recursive tree
/// contains no symlinks and no files other than `.gitignore`.
pub fn dirIsScaffoldable(io: Io, gpa: Allocator, cwd: Io.Dir, dir_path: []const u8) !bool {
    const dir = openDirNoSymlink(cwd, io, dir_path, true) catch return false;
    defer dir.close(io);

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

/// Checks whether `dir_path` is safe to scaffold into (detecting dangling symlinks via `follow_symlinks = false`).
pub fn checkScaffoldTarget(io: Io, gpa: Allocator, cwd: Io.Dir, dir_path: []const u8, force: bool) !ScaffoldTargetStatus {
    const st = statNoSymlink(cwd, io, dir_path) catch |err| switch (err) {
        error.FileNotFound => return .ok,
        error.SymlinkNotAllowed => return .symlink_refused,
        else => return err,
    };
    if (st.kind == .sym_link) return .symlink_refused;
    if (st.kind != .directory) return .exists_non_empty;
    if (force) return .ok;
    return if (try dirIsScaffoldable(io, gpa, cwd, dir_path)) .ok else .exists_non_empty;
}

/// Opens (or creates) `out_dir` without following symlinks at the target leaf, then writes all
/// scaffold files without following symlinks at intermediate dirs or target files.
pub fn writeScaffoldFilesSafe(io: Io, cwd: Io.Dir, out_dir: []const u8, files: []const template.File) !void {
    const clean = trimTrailingSep(out_dir);
    if (statNoSymlink(cwd, io, clean)) |st| {
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
        if (st.kind != .directory) return error.NotADirectory;
    } else |err| switch (err) {
        error.FileNotFound => try cwd.createDirPath(io, clean),
        else => return err,
    }

    const dir = try openDirNoSymlink(cwd, io, clean, false);
    defer dir.close(io);
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_out = try dirRealPath(dir, io, &real_buf);

    for (files) |file| {
        try writeFileNoSymlink(io, dir, canonical_out, file.path, file.contents);
    }
}

/// Writes a single file inside `dir_path` without following symlinks (used for `.fingerprint` patch).
pub fn writeFileInDirSafe(io: Io, cwd: Io.Dir, dir_path: []const u8, rel_path: []const u8, data: []const u8) !void {
    const dir = try openDirNoSymlink(cwd, io, dir_path, false);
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

/// Safely collects files from `frontendDist` resolved relative to `src_root` inside the Tauri
/// project root (`dirname(canonical(src_root))`), refusing symlinks and path escapes.
pub fn collectFrontendFilesSafe(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    src_root: []const u8,
    frontend_dist: []const u8,
    max_file_bytes: usize,
) ![]migrate.SourceFile {
    const src_dir = try openDirNoSymlink(Io.Dir.cwd(), io, src_root, false);
    defer src_dir.close(io);

    var src_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_src = try dirRealPath(src_dir, io, &src_buf);
    const canonical_project = std.fs.path.dirname(canonical_src) orelse return error.PathEscapesRoot;
    const rel_from_project = try resolveFrontendRelFromProjectRoot(arena, std.fs.path.basename(canonical_src), frontend_dist);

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

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn createTestSymLink(dir: Io.Dir, target: []const u8, link_name: []const u8, is_dir: bool) !void {
    dir.symLink(testing.io, target, link_name, .{ .is_directory = is_dir }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
}

test "isSafeVirtualPath and isWithinRoot enforce path boundaries" {
    try testing.expect(isSafeVirtualPath("index.html"));
    try testing.expect(isSafeVirtualPath("web/assets/app.js"));
    try testing.expect(!isSafeVirtualPath(""));
    try testing.expect(!isSafeVirtualPath("/etc/passwd"));
    try testing.expect(!isSafeVirtualPath("\\etc\\passwd"));
    try testing.expect(!isSafeVirtualPath("a\\b"));
    try testing.expect(!isSafeVirtualPath("C:foo"));
    try testing.expect(!isSafeVirtualPath("a:b"));
    try testing.expect(!isSafeVirtualPath("a\x00b"));
    try testing.expect(!isSafeVirtualPath("a\nb"));
    try testing.expect(!isSafeVirtualPath("a/../b"));
    try testing.expect(!isSafeVirtualPath("a/./b"));
    try testing.expect(!isSafeVirtualPath("a//b"));
    try testing.expect(!isSafeVirtualPath("a/"));

    try testing.expect(isWithinRoot("/tmp/web", "/tmp/web/index.html", false));
    try testing.expect(!isWithinRoot("/tmp/web", "/tmp/web", false));
    try testing.expect(isWithinRoot("/tmp/web", "/tmp/web", true));
    try testing.expect(!isWithinRoot("/tmp/web", "/tmp/web-evil/a.txt", false));
    try testing.expect(isWithinRoot("/", "/etc/passwd", false));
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

    const copied = try copyDirSafe(io, testing.allocator, tmp.dir, tmp_real, "src", tmp.dir, tmp_real, "dst/copied", 1024);
    try testing.expectEqual(@as(usize, 2), copied);
    try copyFileSafe(io, testing.allocator, src_dir, src_real, "a.txt", dst_dir, dst_real, "single.txt", 1024);
    const got = try tmp.dir.readFileAlloc(io, "dst/copied/sub/b.txt", a, .limited(1024));
    try testing.expectEqualStrings("world", got);
    try testing.expectError(error.UnsafePath, copyFileSafe(io, testing.allocator, src_dir, src_real, "../outside/secret.txt", dst_dir, dst_real, "x.txt", 1024));

    const secret_abs = try std.fmt.allocPrint(a, "{s}/outside/secret.txt", .{tmp_real});
    const outside_abs = try std.fmt.allocPrint(a, "{s}/outside", .{tmp_real});
    try createTestSymLink(tmp.dir, secret_abs, "src/sub/leak.txt", false);
    try testing.expectError(error.SymlinkNotAllowed, copyFileSafe(io, testing.allocator, src_dir, src_real, "sub/leak.txt", dst_dir, dst_real, "leak.txt", 1024));
    try testing.expectError(error.SymlinkNotAllowed, copyDirSafe(io, testing.allocator, tmp.dir, tmp_real, "src", tmp.dir, tmp_real, "dst/copy_sym", 1024));

    try createTestSymLink(tmp.dir, outside_abs, "top_link", true);
    try testing.expectError(error.SymlinkNotAllowed, copyDirSafe(io, testing.allocator, tmp.dir, tmp_real, "top_link", tmp.dir, tmp_real, "dst/top_out", 1024));

    try createTestSymLink(tmp.dir, secret_abs, "dst/evil_out.txt", false);
    try testing.expectError(error.SymlinkNotAllowed, copyFileSafe(io, testing.allocator, src_dir, src_real, "a.txt", dst_dir, dst_real, "evil_out.txt", 1024));
    try testing.expectEqualStrings("TOP_SECRET", try tmp.dir.readFileAlloc(io, "outside/secret.txt", a, .limited(1024)));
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
    try testing.expect(try dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/empty_ok", .{tmp_path})));
    try testing.expect(try dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/git_ok", .{tmp_path})));
    try testing.expect(!try dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/occupied", .{tmp_path})));

    const files = [_]template.File{
        .{ .path = "build.zig", .contents = "// ok\n" },
        .{ .path = "src/main.zig", .contents = "pub fn main() void {}\n" },
    };
    try writeScaffoldFilesSafe(io, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/fresh_app", .{tmp_path}), &files);
    try testing.expectEqualStrings("pub fn main() void {}\n", try tmp.dir.readFileAlloc(io, "fresh_app/src/main.zig", a, .limited(1024)));

    var b: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_real = try dirRealPath(tmp.dir, io, &b);
    const victim_file = try std.fmt.allocPrint(a, "{s}/victim/keep.txt", .{tmp_real});
    const victim_dir = try std.fmt.allocPrint(a, "{s}/victim", .{tmp_real});

    try tmp.dir.createDirPath(io, "has_file_sym");
    try createTestSymLink(tmp.dir, victim_file, "has_file_sym/build.zig", false);
    const has_file_sym_rel = try std.fmt.allocPrint(a, "{s}/has_file_sym", .{tmp_path});
    try testing.expect(!try dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), has_file_sym_rel));

    try tmp.dir.createDirPath(io, "has_dir_sym");
    try createTestSymLink(tmp.dir, victim_dir, "has_dir_sym/src", true);
    const has_dir_sym_rel = try std.fmt.allocPrint(a, "{s}/has_dir_sym", .{tmp_path});
    try testing.expect(!try dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), has_dir_sym_rel));

    // Trailing slash on a symlink dir itself must still be refused.
    try createTestSymLink(tmp.dir, victim_dir, "sym_dir", true);
    try testing.expect(!try dirIsScaffoldable(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/sym_dir/", .{tmp_path})));
    try testing.expectEqual(ScaffoldTargetStatus.symlink_refused, try checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), try std.fmt.allocPrint(a, "{s}/sym_dir/", .{tmp_path}), true));

    // Dangling symlink target refused even with force = true.
    try createTestSymLink(tmp.dir, "/nonexistent/dangling_target", "dangling_out", true);
    const dangling_rel = try std.fmt.allocPrint(a, "{s}/dangling_out", .{tmp_path});
    try testing.expectEqual(ScaffoldTargetStatus.symlink_refused, try checkScaffoldTarget(io, testing.allocator, Io.Dir.cwd(), dangling_rel, true));
    try testing.expectError(error.SymlinkNotAllowed, writeScaffoldFilesSafe(io, Io.Dir.cwd(), dangling_rel, &files));

    try testing.expectError(error.SymlinkNotAllowed, writeScaffoldFilesSafe(io, Io.Dir.cwd(), has_dir_sym_rel, &files));
    try testing.expectError(error.SymlinkNotAllowed, writeScaffoldFilesSafe(io, Io.Dir.cwd(), has_file_sym_rel, &files));
    try testing.expectEqualStrings("ORIGINAL", try tmp.dir.readFileAlloc(io, "victim/keep.txt", a, .limited(1024)));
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
    const fe = try collectFrontendFilesSafe(io, testing.allocator, a, src_root, "../dist", 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), fe.len);
    try testing.expectEqualStrings("index.html", fe[0].path);

    const caps = try collectSubdirFilesSafe(io, testing.allocator, a, src_root, "capabilities", 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), caps.len);

    const rs = try collectRustPathsSafe(io, testing.allocator, a, src_root);
    try testing.expectEqual(@as(usize, 1), rs.len);
    try testing.expectEqualStrings("lib.rs", rs[0]);

    try testing.expectError(error.UnsafePath, collectFrontendFilesSafe(io, testing.allocator, a, src_root, "../../outside", 1024 * 1024));

    var b: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_real = try dirRealPath(tmp.dir, io, &b);
    const secret_abs = try std.fmt.allocPrint(a, "{s}/outside/secret.txt", .{tmp_real});
    try createTestSymLink(tmp.dir, secret_abs, "app/dist/leak.txt", false);
    try testing.expectError(error.SymlinkNotAllowed, collectFrontendFilesSafe(io, testing.allocator, a, src_root, "../dist", 1024 * 1024));

    try createTestSymLink(tmp.dir, secret_abs, "app/src-tauri/src/leak.rs", false);
    try testing.expectError(error.SymlinkNotAllowed, collectRustPathsSafe(io, testing.allocator, a, src_root));
}
