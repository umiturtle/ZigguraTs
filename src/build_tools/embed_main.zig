//! `M5-01` frontend embedder CLI (`src/build_tools/embed_main.zig`).
//!
//! Invoked by the `build.zig` helper `embedFrontend(...)`. Walks a frontend build output directory
//! (`Vite dist/`, `Astro dist/`, `Next.js out/`, `SvelteKit build/`, …), stages every file into
//! `<out>/files/**` (so `@embedFile` never escapes the generated module's root), writes the
//! deterministic gzip twins, and emits `<out>/assets_manifest.zig` with the `zts_web` asset table,
//! the SHA-256 digests, the gzip twins and the CSP hashes of inline scripts/styles.
//!
//! Prints one machine-readable summary line so CI can assert the step actually ran:
//! `OK build-tools embed files=N raw=B gzip=G csp=H`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const assets = @import("assets.zig");

/// Summary returned by `embedFrontendDir`.
pub const EmbedSummary = struct {
    files: usize = 0,
    raw_bytes: u64 = 0,
    gzip_count: usize = 0,
    csp_count: usize = 0,
    gzip_bytes: u64 = 0,
};

/// CLI entry point for build-time frontend asset staging, gzipping, and depfile emission.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try init.minimal.args.toSlice(arena);

    var src_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var depfile_path: ?[]const u8 = null;
    var gzip = true;
    var csp = true;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--src") and i + 1 < args.len) {
            i += 1;
            src_path = args[i];
        } else if (std.mem.eql(u8, arg, "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, arg, "--depfile") and i + 1 < args.len) {
            i += 1;
            depfile_path = args[i];
        } else if (std.mem.eql(u8, arg, "--gzip")) {
            gzip = true;
        } else if (std.mem.eql(u8, arg, "--no-gzip")) {
            gzip = false;
        } else if (std.mem.eql(u8, arg, "--csp")) {
            csp = true;
        } else if (std.mem.eql(u8, arg, "--no-csp")) {
            csp = false;
        } else {
            std.debug.print("embedFrontend: unknown argument '{s}'\n", .{arg});
            return error.InvalidArgument;
        }
    }

    const src_dir_path = src_path orelse return error.MissingSrcDir;
    const out_dir_path = out_path orelse return error.MissingOutDir;

    const cwd = Io.Dir.cwd();
    const src_dir = cwd.openDir(io, src_dir_path, .{ .iterate = true }) catch |err| {
        std.debug.print("embedFrontend: cannot open frontend directory '{s}': {t}\n", .{ src_dir_path, err });
        return err;
    };
    defer src_dir.close(io);

    try cwd.createDirPath(io, out_dir_path);
    const out_dir = try cwd.openDir(io, out_dir_path, .{});
    defer out_dir.close(io);

    var dep_list: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (dep_list.items) |p| arena.free(p);
        dep_list.deinit(arena);
    }

    const summary = try embedFrontendDir(
        arena,
        io,
        src_dir,
        out_dir,
        .{ .gzip = gzip, .csp = csp },
        if (depfile_path != null) src_dir_path else null,
        if (depfile_path != null) &dep_list else null,
    );

    if (depfile_path) |dp| {
        std.mem.sort([]u8, dep_list.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        const dep_bytes = try formatDepFile(arena, dep_list.items);
        try writeDepFileSafe(io, cwd, dp, dep_bytes);
    }

    std.debug.print(
        "OK build-tools embed files={d} raw={d} gzip={d} csp={d} gz={d}\n",
        .{ summary.files, summary.raw_bytes, summary.gzip_count, summary.csp_count, summary.gzip_bytes },
    );
}

/// Walks `src_dir`, validates paths and rejects symlinks, builds the manifest/gzip twins/CSP hashes,
/// and writes `files/**`, `gzip/**`, and `assets_manifest.zig` safely into `out_dir`.
pub fn embedFrontendDir(
    allocator: Allocator,
    io: Io,
    src_dir: Io.Dir,
    out_dir: Io.Dir,
    opts: assets.Options,
    dep_src_prefix: ?[]const u8,
    dep_list: ?*std.ArrayListUnmanaged([]u8),
) !EmbedSummary {
    var path_list: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (path_list.items) |p| allocator.free(p);
        path_list.deinit(allocator);
    }
    var byte_list: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (byte_list.items) |b| allocator.free(b);
        byte_list.deinit(allocator);
    }

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .sym_link) return error.SymlinkNotAllowed;
        if (entry.kind != .file) continue;

        const normalized = try walkedRelativePathAlloc(allocator, entry.path);
        errdefer allocator.free(normalized);

        const bytes = try readFileNoSymlinkAlloc(io, src_dir, normalized, allocator);
        errdefer allocator.free(bytes);

        try path_list.append(allocator, normalized);
        try byte_list.append(allocator, bytes);
        if (dep_list) |deps| {
            const prefix = dep_src_prefix orelse "";
            try deps.append(allocator, try joinDepPath(allocator, prefix, normalized));
        }
    }

    const inputs = try allocator.alloc(assets.Input, path_list.items.len);
    defer allocator.free(inputs);
    for (inputs, path_list.items, byte_list.items) |*input, path, bytes| {
        input.* = .{ .path = path, .bytes = bytes };
    }

    var bundle = assets.build(allocator, inputs, opts) catch |err| {
        std.debug.print("embedFrontend: cannot build the asset bundle: {t}\n", .{err});
        return err;
    };
    defer bundle.deinit(allocator);

    var raw_bytes: u64 = 0;
    var gzip_bytes: u64 = 0;
    var gzip_count: usize = 0;

    for (inputs, 0..) |input, index| {
        raw_bytes += input.bytes.len;
        const staged_raw = try assets.stagedPath(allocator, input.path, false);
        defer allocator.free(staged_raw);
        try writeFileNoSymlinks(io, out_dir, staged_raw, input.bytes);

        if (bundle.gzip[index]) |compressed| {
            gzip_bytes += compressed.len;
            gzip_count += 1;
            const staged_gz = try assets.stagedPath(allocator, input.path, true);
            defer allocator.free(staged_gz);
            try writeFileNoSymlinks(io, out_dir, staged_gz, compressed);
        }
    }

    try writeFileNoSymlinks(io, out_dir, "assets_manifest.zig", bundle.manifest);

    return .{
        .files = inputs.len,
        .raw_bytes = raw_bytes,
        .gzip_count = gzip_count,
        .csp_count = bundle.csp_hashes.len,
        .gzip_bytes = gzip_bytes,
    };
}

/// Normalizes OS directory separators (on Windows only) and validates the relative POSIX asset path.
pub fn walkedRelativePathAlloc(allocator: Allocator, raw_path: []const u8) ![]u8 {
    const norm = try allocator.dupe(u8, raw_path);
    errdefer allocator.free(norm);
    if (builtin.os.tag == .windows) {
        for (norm) |*ch| {
            if (ch.* == '/') return error.InvalidPath;
            if (ch.* == '\\') ch.* = '/';
        }
    }
    try assets.validateRelativeAssetPath(norm);
    return norm;
}

fn openVerifiedSubdir(io: Io, cur: Io.Dir, seg: []const u8) !Io.Dir {
    const opened = cur.openDir(io, seg, .{ .follow_symlinks = false }) catch |open_err| switch (open_err) {
        error.SymLinkLoop => return error.SymlinkNotAllowed,
        else => return open_err,
    };
    const fd_st = opened.stat(io) catch |stat_err| {
        opened.close(io);
        return stat_err;
    };
    if (fd_st.kind == .sym_link) {
        opened.close(io);
        return error.SymlinkNotAllowed;
    }
    if (fd_st.kind != .directory) {
        opened.close(io);
        return error.NotDir;
    }
    return opened;
}

fn openDirNoSymlinks(io: Io, root_dir: Io.Dir, sub_path: []const u8) !Io.Dir {
    var cur = root_dir;
    var owns_cur = false;
    errdefer if (owns_cur) cur.close(io);

    var it = std.mem.splitScalar(u8, sub_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.InvalidPath;
        }
        const st = try cur.statFile(io, seg, .{ .follow_symlinks = false });
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
        if (st.kind != .directory) return error.NotDir;

        const opened = try openVerifiedSubdir(io, cur, seg);
        if (owns_cur) cur.close(io);
        cur = opened;
        owns_cur = true;
    }
    return cur;
}

fn openAbsoluteVerifiedDir(io: Io, abs_path: []const u8) !Io.Dir {
    const opened = Io.Dir.openDirAbsolute(io, abs_path, .{ .follow_symlinks = false }) catch |open_err| switch (open_err) {
        error.SymLinkLoop => return error.SymlinkNotAllowed,
        else => return open_err,
    };
    errdefer opened.close(io);
    const st = try opened.stat(io);
    if (st.kind == .sym_link) return error.SymlinkNotAllowed;
    if (st.kind != .directory) return error.NotDir;
    return opened;
}

fn stepOrCreateDirSegment(io: Io, cur: Io.Dir, seg: []const u8) !Io.Dir {
    if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
        return error.InvalidPath;
    }
    if (cur.statFile(io, seg, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
        if (st.kind != .directory) return error.NotDir;
    } else |err| switch (err) {
        error.FileNotFound => {
            cur.createDir(io, seg, .default_dir) catch |mkdir_err| switch (mkdir_err) {
                error.PathAlreadyExists => {
                    const st = try cur.statFile(io, seg, .{ .follow_symlinks = false });
                    if (st.kind == .sym_link) return error.SymlinkNotAllowed;
                    if (st.kind != .directory) return error.NotDir;
                },
                else => return mkdir_err,
            };
        },
        else => return err,
    }
    return try openVerifiedSubdir(io, cur, seg);
}

fn openOrCreateDirNoSymlinks(io: Io, root_dir: Io.Dir, sub_path: []const u8) !Io.Dir {
    var cur = root_dir;
    var owns_cur = false;
    errdefer if (owns_cur) cur.close(io);

    var it = std.mem.splitScalar(u8, sub_path, '/');
    while (it.next()) |seg| {
        const opened = try stepOrCreateDirSegment(io, cur, seg);
        if (owns_cur) cur.close(io);
        cur = opened;
        owns_cur = true;
    }
    return cur;
}

fn readFileNoSymlinkAlloc(io: Io, root_dir: Io.Dir, norm_path: []const u8, allocator: Allocator) ![]u8 {
    try assets.validateRelativeAssetPath(norm_path);
    const parent_opt: ?Io.Dir, const leaf: []const u8 = if (std.mem.lastIndexOfScalar(u8, norm_path, '/')) |slash|
        .{ try openDirNoSymlinks(io, root_dir, norm_path[0..slash]), norm_path[slash + 1 ..] }
    else
        .{ null, norm_path };
    defer if (parent_opt) |d| d.close(io);
    const parent = parent_opt orelse root_dir;

    const st_link = try parent.statFile(io, leaf, .{ .follow_symlinks = false });
    if (st_link.kind == .sym_link) return error.SymlinkNotAllowed;
    if (st_link.kind != .file) return error.InvalidPath;

    const file = try parent.openFile(io, leaf, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
    });
    defer file.close(io);

    const st_fd = try file.stat(io);
    if (st_fd.kind != .file) return error.InvalidPath;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    var bufs = [_][]u8{&buf};
    while (true) {
        const n = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n > 0) try out.appendSlice(allocator, buf[0..n]);
    }
    return try out.toOwnedSlice(allocator);
}

fn clearWindowsReadOnlyNoSymlink(parent: Io.Dir, leaf: []const u8, current_perms: Io.File.Permissions) void {
    if (comptime builtin.os.tag != .windows) return;
    const windows = std.os.windows;

    const perm_attrs = current_perms.toAttributes();
    if (perm_attrs.REPARSE_POINT or perm_attrs.DIRECTORY) return;

    var wide_buf: [1024]u16 = undefined;
    if (leaf.len == 0 or leaf.len > wide_buf.len) return;
    const wide_len = std.unicode.wtf8ToWtf16Le(&wide_buf, leaf) catch return;
    var obj_name = windows.UNICODE_STRING.init(wide_buf[0..wide_len]);
    const obj_attr: windows.OBJECT.ATTRIBUTES = .{
        .RootDirectory = parent.handle,
        .ObjectName = &obj_name,
    };

    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var handle: windows.HANDLE = undefined;
    if (windows.ntdll.NtCreateFile(
        &handle,
        .{
            .SPECIFIC = .{ .FILE = .{
                .READ_ATTRIBUTES = true,
                .WRITE_ATTRIBUTES = true,
            } },
            .STANDARD = .{ .SYNCHRONIZE = true },
        },
        &obj_attr,
        &iosb,
        null,
        .{},
        .VALID_FLAGS,
        .OPEN,
        .{
            .NON_DIRECTORY_FILE = true,
            .IO = .SYNCHRONOUS_NONALERT,
            .OPEN_REPARSE_POINT = true,
        },
        null,
        0,
    ) != .SUCCESS) return;
    defer windows.CloseHandle(handle);

    var current_info: windows.FILE.BASIC_INFORMATION = undefined;
    if (windows.ntdll.NtQueryInformationFile(
        handle,
        &iosb,
        &current_info,
        @sizeOf(windows.FILE.BASIC_INFORMATION),
        .Basic,
    ) != .SUCCESS) return;
    if (current_info.FileAttributes.REPARSE_POINT or current_info.FileAttributes.DIRECTORY) return;

    var attrs = current_info.FileAttributes;
    attrs.READONLY = false;
    if (@as(windows.ULONG, @bitCast(attrs)) == 0) attrs.NORMAL = true;

    var next_info: windows.FILE.BASIC_INFORMATION = .{
        .CreationTime = 0,
        .LastAccessTime = 0,
        .LastWriteTime = 0,
        .ChangeTime = 0,
        .FileAttributes = attrs,
    };
    _ = windows.ntdll.NtSetInformationFile(
        handle,
        &iosb,
        &next_info,
        @sizeOf(windows.FILE.BASIC_INFORMATION),
        .Basic,
    );
}

/// Writes `bytes` to `rel_path` inside `root_dir`, replacing any existing non-symlink file safely.
pub fn writeFileNoSymlinks(io: Io, root_dir: Io.Dir, rel_path: []const u8, bytes: []const u8) !void {
    try assets.validateRelativeAssetPath(rel_path);
    const parent_opt: ?Io.Dir, const leaf: []const u8 = if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |slash|
        .{ try openOrCreateDirNoSymlinks(io, root_dir, rel_path[0..slash]), rel_path[slash + 1 ..] }
    else
        .{ null, rel_path };
    defer if (parent_opt) |d| d.close(io);
    const parent = parent_opt orelse root_dir;

    if (parent.statFile(io, leaf, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
        if (st.kind == .directory) return error.IsDir;
        if (st.kind != .file) return error.InvalidPath;
        parent.deleteFile(io, leaf) catch |del_err| switch (del_err) {
            error.AccessDenied => {
                if (comptime builtin.os.tag == .windows) {
                    clearWindowsReadOnlyNoSymlink(parent, leaf, st.permissions);
                } else if (comptime @hasDecl(Io.File.Permissions, "setReadOnly")) {
                    if (parent.openFile(io, leaf, .{ .mode = .read_only, .allow_directory = false, .follow_symlinks = false })) |ro| {
                        defer ro.close(io);
                        ro.setPermissions(io, st.permissions.setReadOnly(false)) catch {};
                    } else |_| {}
                }
                try parent.deleteFile(io, leaf);
            },
            else => return del_err,
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const file = try parent.createFile(io, leaf, .{
        .exclusive = true,
        .permissions = .default_file,
    });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

const DepParentStart = struct {
    dir: Io.Dir,
    owns_dir: bool,
    rest: []const u8,
    is_relative: bool,
};

fn decomposeDepParent(io: Io, cwd: Io.Dir, raw_parent: []const u8, full_path: []const u8) !DepParentStart {
    if (comptime builtin.os.tag == .windows) {
        var p = raw_parent;
        var stripped_verbatim_drive = false;
        if (std.mem.startsWith(u8, p, "\\\\?\\")) {
            const has_drive = p.len >= 6 and std.ascii.isAlphabetic(p[4]) and p[5] == ':';
            const valid_sep = if (p.len >= 7)
                (p[6] == '\\' or p[6] == '/')
            else if (has_drive and full_path.len >= 7)
                (full_path[6] == '\\' or full_path[6] == '/')
            else
                false;
            if (!has_drive or !valid_sep) return error.InvalidPath;
            p = p[4..];
            stripped_verbatim_drive = true;
        }
        if (p.len == 0 or p[0] == '/' or p[0] == '\\') return error.InvalidPath;

        if (p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':') {
            const rest = if (p.len >= 3 and (p[2] == '\\' or p[2] == '/'))
                p[3..]
            else if (stripped_verbatim_drive and p.len == 2)
                ""
            else
                return error.InvalidPath;
            if (std.mem.indexOfScalar(u8, rest, ':') != null) return error.InvalidPath;
            var drive_root: [3]u8 = .{ p[0], ':', '\\' };
            return .{
                .dir = try openAbsoluteVerifiedDir(io, &drive_root),
                .owns_dir = true,
                .rest = rest,
                .is_relative = false,
            };
        }
        if (std.mem.indexOfScalar(u8, p, ':') != null) return error.InvalidPath;
        return .{
            .dir = cwd,
            .owns_dir = false,
            .rest = p,
            .is_relative = true,
        };
    } else {
        for (raw_parent) |b| {
            if (b == '\\' or b == ':') return error.InvalidPath;
        }
        if (raw_parent[0] == '/') {
            var idx: usize = 0;
            while (idx < raw_parent.len and raw_parent[idx] == '/') : (idx += 1) {}
            const tail = raw_parent[idx..];
            const first_sep = std.mem.indexOfScalar(u8, tail, '/');
            const first_seg = if (first_sep) |s| tail[0..s] else tail;

            if (comptime builtin.os.tag == .macos) {
                if (std.mem.eql(u8, first_seg, "tmp")) {
                    return .{
                        .dir = try openAbsoluteVerifiedDir(io, "/private/tmp"),
                        .owns_dir = true,
                        .rest = tail[first_seg.len..],
                        .is_relative = false,
                    };
                } else if (std.mem.eql(u8, first_seg, "var")) {
                    return .{
                        .dir = try openAbsoluteVerifiedDir(io, "/private/var"),
                        .owns_dir = true,
                        .rest = tail[first_seg.len..],
                        .is_relative = false,
                    };
                } else if (std.mem.eql(u8, first_seg, "etc")) {
                    return .{
                        .dir = try openAbsoluteVerifiedDir(io, "/private/etc"),
                        .owns_dir = true,
                        .rest = tail[first_seg.len..],
                        .is_relative = false,
                    };
                }
            }
            return .{
                .dir = try openAbsoluteVerifiedDir(io, "/"),
                .owns_dir = true,
                .rest = tail,
                .is_relative = false,
            };
        }
        return .{
            .dir = cwd,
            .owns_dir = false,
            .rest = raw_parent,
            .is_relative = true,
        };
    }
}

/// Writes `bytes` to `depfile_path` (relative to `cwd`, or absolute) by walking and creating
/// parent directories segment-by-segment without following symlinks.
pub fn writeDepFileSafe(io: Io, cwd: Io.Dir, depfile_path: []const u8, bytes: []const u8) !void {
    if (depfile_path.len == 0) return error.InvalidPath;
    const last = depfile_path[depfile_path.len - 1];
    if (last == '/' or last == '\\') return error.InvalidPath;
    for (depfile_path) |b| {
        if (b < 0x20 or b == 0x7f) return error.InvalidPath;
    }

    const leaf = std.fs.path.basename(depfile_path);
    try assets.validateRelativeAssetPath(leaf);

    const raw_parent = std.fs.path.dirname(depfile_path) orelse {
        return writeFileNoSymlinks(io, cwd, leaf, bytes);
    };

    const start = try decomposeDepParent(io, cwd, raw_parent, depfile_path);
    var cur = start.dir;
    var owns_cur = start.owns_dir;
    defer if (owns_cur) cur.close(io);

    const seps = if (comptime builtin.os.tag == .windows) "/\\" else "/";
    var seg_it = std.mem.tokenizeAny(u8, start.rest, seps);
    var allow_leading_dots = start.is_relative;
    while (seg_it.next()) |seg| {
        if (allow_leading_dots) {
            if (std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) {
                const opened = try openVerifiedSubdir(io, cur, "..");
                if (owns_cur) cur.close(io);
                cur = opened;
                owns_cur = true;
                continue;
            }
            allow_leading_dots = false;
        }
        const opened = try stepOrCreateDirSegment(io, cur, seg);
        if (owns_cur) cur.close(io);
        cur = opened;
        owns_cur = true;
    }

    try writeFileNoSymlinks(io, cur, leaf, bytes);
}

fn normalizeSlashes(allocator: Allocator, path: []const u8) Allocator.Error![]u8 {
    const out = try allocator.dupe(u8, path);
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

fn joinDepPath(allocator: Allocator, src_dir_path: []const u8, entry_path: []const u8) Allocator.Error![]u8 {
    const norm_src = try normalizeSlashes(allocator, src_dir_path);
    defer allocator.free(norm_src);
    if (norm_src.len == 0) return try allocator.dupe(u8, entry_path);
    var end = norm_src.len;
    while (end > 1 and norm_src[end - 1] == '/') : (end -= 1) {}
    const prefix = norm_src[0..end];
    if (std.mem.eql(u8, prefix, "/")) return std.fmt.allocPrint(allocator, "/{s}", .{entry_path});
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, entry_path });
}

fn writeEscapedDepPath(w: *Io.Writer, path: []const u8) Io.Writer.Error!void {
    // `std.Build.Cache.DepTokenizer` only unescapes `\ ` inside prerequisite tokens (`#` and `$` are literal).
    for (path) |ch| switch (ch) {
        ' ' => try w.writeAll("\\ "),
        else => try w.writeByte(ch),
    };
}

fn formatDepFile(allocator: Allocator, dep_paths: []const []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("assets_manifest.zig:");
    for (dep_paths) |p| {
        try w.writeByte(' ');
        try writeEscapedDepPath(w, p);
    }
    try w.writeByte('\n');
    return try aw.toOwnedSlice();
}

test "joinDepPath normalizes slashes and avoids double slash" {
    const testing = std.testing;
    const p1 = try joinDepPath(testing.allocator, "tests/e2e/ssg/fixtures/site", "index.html");
    defer testing.allocator.free(p1);
    try testing.expectEqualStrings("tests/e2e/ssg/fixtures/site/index.html", p1);

    const p2 = try joinDepPath(testing.allocator, "tests/e2e/ssg/fixtures/site/", "assets/app.js");
    defer testing.allocator.free(p2);
    try testing.expectEqualStrings("tests/e2e/ssg/fixtures/site/assets/app.js", p2);

    const p3 = try joinDepPath(testing.allocator, "dist\\\\", "sub/a.css");
    defer testing.allocator.free(p3);
    try testing.expectEqualStrings("dist/sub/a.css", p3);

    const p4 = try joinDepPath(testing.allocator, "/", "index.html");
    defer testing.allocator.free(p4);
    try testing.expectEqualStrings("/index.html", p4);
}

test "formatDepFile escapes spaces only and round-trips through std.Build.Cache.DepTokenizer" {
    const testing = std.testing;
    const expected = [_][]const u8{
        "site/a b.css",
        "site/v#1$2.js",
        "site/v #1$2.js",
    };
    const dep = try formatDepFile(testing.allocator, &expected);
    defer testing.allocator.free(dep);
    try testing.expectEqualStrings(
        "assets_manifest.zig: site/a\\ b.css site/v#1$2.js site/v\\ #1$2.js\n",
        dep,
    );

    var tok: std.Build.Cache.DepTokenizer = .{ .bytes = dep };
    const first = tok.next().?;
    try testing.expectEqualStrings("assets_manifest.zig", first.target);

    var resolved: std.ArrayList(u8) = .empty;
    defer resolved.deinit(testing.allocator);
    for (expected) |want| {
        const token = tok.next().?;
        const got = switch (token) {
            .prereq => |bytes| bytes,
            .prereq_must_resolve => blk: {
                resolved.clearRetainingCapacity();
                try token.resolve(testing.allocator, &resolved);
                break :blk resolved.items;
            },
            else => return error.UnexpectedDepToken,
        };
        try testing.expectEqualStrings(want, got);
    }
    try testing.expect(tok.next() == null);
}

test "Windows FILE_ATTRIBUTE_READONLY: clearWindowsReadOnlyNoSymlink clears READONLY, writeFileNoSymlinks overwrites, and symlink keeps target READONLY" {
    if (comptime builtin.os.tag != .windows) return;
    const testing = std.testing;
    const windows = std.os.windows;
    const WinAttr = struct {
        fn isReadOnly(dir: Io.Dir, sub: []const u8) !bool {
            const f = try dir.openFile(testing.io, sub, .{ .mode = .read_only, .follow_symlinks = false });
            defer f.close(testing.io);
            var iosb: windows.IO_STATUS_BLOCK = undefined;
            var info: windows.FILE.BASIC_INFORMATION = undefined;
            const rc = windows.ntdll.NtQueryInformationFile(
                f.handle,
                &iosb,
                &info,
                @sizeOf(windows.FILE.BASIC_INFORMATION),
                .Basic,
            );
            try testing.expect(rc == .SUCCESS);
            return info.FileAttributes.READONLY;
        }
    };
    const ro_perm: Io.File.Permissions = @fromBackingInt(@as(
        windows.DWORD,
        @bitCast(windows.FILE.ATTRIBUTE{ .READONLY = true }),
    ));

    var work_tmp = testing.tmpDir(.{});
    defer work_tmp.cleanup();
    var outside_tmp = testing.tmpDir(.{});
    defer outside_tmp.cleanup();

    try work_tmp.dir.writeFile(testing.io, .{ .sub_path = "ro.txt", .data = "initial" });
    defer writeFileNoSymlinks(testing.io, work_tmp.dir, "ro.txt", "") catch {};

    {
        const ro_f = try work_tmp.dir.openFile(testing.io, "ro.txt", .{ .mode = .read_write });
        defer ro_f.close(testing.io);
        try ro_f.setPermissions(testing.io, ro_perm);
    }
    try testing.expect(try WinAttr.isReadOnly(work_tmp.dir, "ro.txt"));

    const st_ro = try work_tmp.dir.statFile(testing.io, "ro.txt", .{ .follow_symlinks = false });
    clearWindowsReadOnlyNoSymlink(work_tmp.dir, "ro.txt", st_ro.permissions);
    try testing.expect(!(try WinAttr.isReadOnly(work_tmp.dir, "ro.txt")));

    {
        const ro_f2 = try work_tmp.dir.openFile(testing.io, "ro.txt", .{ .mode = .read_write });
        defer ro_f2.close(testing.io);
        try ro_f2.setPermissions(testing.io, ro_perm);
    }
    try testing.expect(try WinAttr.isReadOnly(work_tmp.dir, "ro.txt"));
    try writeFileNoSymlinks(testing.io, work_tmp.dir, "ro.txt", "overwritten");
    try testing.expect(!(try WinAttr.isReadOnly(work_tmp.dir, "ro.txt")));
    const got = try work_tmp.dir.readFileAlloc(testing.io, "ro.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("overwritten", got);

    try outside_tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "TOP_SECRET" });
    defer writeFileNoSymlinks(testing.io, outside_tmp.dir, "secret.txt", "") catch {};
    {
        const sec_f = try outside_tmp.dir.openFile(testing.io, "secret.txt", .{ .mode = .read_write });
        defer sec_f.close(testing.io);
        try sec_f.setPermissions(testing.io, ro_perm);
    }
    var sec_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sec_len = try outside_tmp.dir.realPathFile(testing.io, "secret.txt", &sec_buf);
    work_tmp.dir.symLink(testing.io, sec_buf[0..sec_len], "ro_link.txt", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    const link_st = try work_tmp.dir.statFile(testing.io, "ro_link.txt", .{ .follow_symlinks = false });
    clearWindowsReadOnlyNoSymlink(work_tmp.dir, "ro_link.txt", link_st.permissions);
    try testing.expectError(error.SymlinkNotAllowed, writeFileNoSymlinks(testing.io, work_tmp.dir, "ro_link.txt", "pwned"));

    try testing.expect(try WinAttr.isReadOnly(outside_tmp.dir, "secret.txt"));
    const untouched = try outside_tmp.dir.readFileAlloc(testing.io, "secret.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings("TOP_SECRET", untouched);
}

test {
    _ = @import("embed_main_security_test.zig");
}
