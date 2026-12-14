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

fn openOrCreateDirNoSymlinks(io: Io, root_dir: Io.Dir, sub_path: []const u8) !Io.Dir {
    var cur = root_dir;
    var owns_cur = false;
    errdefer if (owns_cur) cur.close(io);

    var it = std.mem.splitScalar(u8, sub_path, '/');
    while (it.next()) |seg| {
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
        const opened = try openVerifiedSubdir(io, cur, seg);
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

fn writeFileNoSymlinks(io: Io, root_dir: Io.Dir, rel_path: []const u8, bytes: []const u8) !void {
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

fn writeDepFileSafe(io: Io, cwd: Io.Dir, depfile_path: []const u8, bytes: []const u8) !void {
    if (depfile_path.len == 0) return error.InvalidPath;
    const last = depfile_path[depfile_path.len - 1];
    if (last == '/' or last == '\\') return error.InvalidPath;

    const leaf = std.fs.path.basename(depfile_path);
    try assets.validateRelativeAssetPath(leaf);

    if (std.fs.path.dirname(depfile_path)) |parent_path| {
        if (cwd.statFile(io, parent_path, .{ .follow_symlinks = false })) |pre_st| {
            if (pre_st.kind == .sym_link) return error.SymlinkNotAllowed;
            if (pre_st.kind != .directory) return error.NotDir;
        } else |stat_err| switch (stat_err) {
            error.FileNotFound => {
                var it = std.fs.path.componentIterator(parent_path);
                if (it.last() != null) {
                    cwd.createDirPath(io, parent_path) catch |mkdir_err| switch (mkdir_err) {
                        error.NotDir => {
                            if (cwd.statFile(io, parent_path, .{ .follow_symlinks = false })) |st| {
                                if (st.kind == .sym_link) return error.SymlinkNotAllowed;
                            } else |_| {}
                            return error.NotDir;
                        },
                        else => return mkdir_err,
                    };
                }
            },
            else => return stat_err,
        }

        const parent_dir = cwd.openDir(io, parent_path, .{ .follow_symlinks = false }) catch |open_err| switch (open_err) {
            error.SymLinkLoop => return error.SymlinkNotAllowed,
            else => return open_err,
        };
        defer parent_dir.close(io);

        const st = try parent_dir.stat(io);
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
        if (st.kind != .directory) return error.NotDir;

        try writeFileNoSymlinks(io, parent_dir, leaf, bytes);
    } else {
        try writeFileNoSymlinks(io, cwd, leaf, bytes);
    }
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
    const p1 = try joinDepPath(testing.allocator, "tests/ssg/fixtures/site", "index.html");
    defer testing.allocator.free(p1);
    try testing.expectEqualStrings("tests/ssg/fixtures/site/index.html", p1);

    const p2 = try joinDepPath(testing.allocator, "tests/ssg/fixtures/site/", "assets/app.js");
    defer testing.allocator.free(p2);
    try testing.expectEqualStrings("tests/ssg/fixtures/site/assets/app.js", p2);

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

test "Item #15: walkedRelativePathAlloc rejects traversal, absolute, colon, control chars and POSIX backslashes" {
    const testing = std.testing;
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
        try testing.expectError(error.InvalidPath, walkedRelativePathAlloc(testing.allocator, p));
    }
    if (builtin.os.tag != .windows) {
        try testing.expectError(error.InvalidPath, walkedRelativePathAlloc(testing.allocator, "sub\\evil.js"));
    } else {
        const win_ok = try walkedRelativePathAlloc(testing.allocator, "sub\\ok.js");
        defer testing.allocator.free(win_ok);
        try testing.expectEqualStrings("sub/ok.js", win_ok);
    }
}

test "Item #15 & PR #137: embedFrontendDir stages gzip twins in gzip/ without colliding with pre-compressed .gz files" {
    const testing = std.testing;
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

    const summary = try embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null);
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
    const testing = std.testing;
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
        try testing.expectError(error.SymlinkNotAllowed, embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null));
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
        try testing.expectError(error.SymlinkNotAllowed, embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null));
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
        try testing.expectError(error.SymlinkNotAllowed, embedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir, .{}, null, null));
        const untouched = try outside_tmp.dir.readFileAlloc(testing.io, "secret.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(untouched);
        try testing.expectEqualStrings("TOP_SECRET", untouched);
    }
}

test "writeDepFileSafe supports relative nested overwrite and absolute paths while refusing symlink leaves and parents" {
    const testing = std.testing;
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

    // 1. Relative nested create + overwrite + bare leaf.
    try writeDepFileSafe(testing.io, out_tmp.dir, "nested/sub/embed.d", "first\n");
    try writeDepFileSafe(testing.io, out_tmp.dir, "nested/sub/embed.d", "second\n");
    const rel_got = try out_tmp.dir.readFileAlloc(testing.io, "nested/sub/embed.d", testing.allocator, .unlimited);
    defer testing.allocator.free(rel_got);
    try testing.expectEqualStrings("second\n", rel_got);

    try writeDepFileSafe(testing.io, out_tmp.dir, "bare.d", "bare\n");
    const bare_got = try out_tmp.dir.readFileAlloc(testing.io, "bare.d", testing.allocator, .unlimited);
    defer testing.allocator.free(bare_got);
    try testing.expectEqualStrings("bare\n", bare_got);

    try testing.expectError(error.InvalidPath, writeDepFileSafe(testing.io, out_tmp.dir, "", "x"));
    try testing.expectError(error.InvalidPath, writeDepFileSafe(testing.io, out_tmp.dir, "dir/", "x"));
    try testing.expectError(error.InvalidPath, writeDepFileSafe(testing.io, out_tmp.dir, "nested/..", "x"));

    // 2. Absolute path (as passed by `zig build`).
    var out_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_abs_len = try out_tmp.dir.realPath(testing.io, &out_abs_buf);
    const abs_dep = try std.fs.path.join(testing.allocator, &.{ out_abs_buf[0..out_abs_len], "abs", "o", "embed.d" });
    defer testing.allocator.free(abs_dep);
    try writeDepFileSafe(testing.io, Io.Dir.cwd(), abs_dep, "abs_deps\n");
    const abs_got = try out_tmp.dir.readFileAlloc(testing.io, "abs/o/embed.d", testing.allocator, .unlimited);
    defer testing.allocator.free(abs_got);
    try testing.expectEqualStrings("abs_deps\n", abs_got);

    // 3. Symlink leaf refused (outside target untouched).
    out_tmp.dir.symLink(testing.io, secret_abs, "leaf_link.d", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    try testing.expectError(error.SymlinkNotAllowed, writeDepFileSafe(testing.io, out_tmp.dir, "leaf_link.d", "pwned"));
    const untouched = try outside_tmp.dir.readFileAlloc(testing.io, "secret.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings("TOP_SECRET", untouched);

    // 4. Symlink parent refused (nothing written inside target dir).
    out_tmp.dir.symLink(testing.io, outside_dir_abs, "sym_parent", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    try testing.expectError(error.SymlinkNotAllowed, writeDepFileSafe(testing.io, out_tmp.dir, "sym_parent/embed.d", "pwned"));
    try testing.expectError(error.FileNotFound, outside_tmp.dir.access(testing.io, "embed.d", .{}));
}
