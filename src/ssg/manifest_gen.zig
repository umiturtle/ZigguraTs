//! Inbound SSG Directory Scanner & Deterministic `@embedFile` Manifest Generator (`src/ssg/manifest_gen.zig`).
//!
//! Converts any frontend static build output directory (Astro `dist/`, Next.js `out/`,
//! SvelteKit `build/`, Vite `dist/`) into a reproducible, sorted Zig source module backed by
//! `@embedFile("files/...")` and `zts_web.Assets`.
//!
//! Why files are staged alongside `assets_manifest.zig` inside `out_dir`:
//! - Zig `0.17.0` strictly forbids `@embedFile` from escaping outside a module's directory root.
//! - Staging normalized POSIX paths into `out_dir/files/...` guarantees 100% cross-platform success
//!   across Linux, macOS, and Windows (drive letters & backslashes never leak into generated code!).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

/// What a manifest scan saw: how many files were embedded and how many bytes they add up to. Used
/// by `build.zig` to print the `files=… raw=… gzip=…` line CI asserts on.
pub const ManifestStats = struct {
    /// How many generated files the manifest lists.
    file_count: usize = 0,
    /// Their combined size.
    total_bytes: u64 = 0,
};

const ScannedEntry = struct {
    rel_posix: []u8, // e.g. `"index.html"`, `"docs/guide/index.html"`, `"_astro/app.js"`
    sha256_hex: [64]u8,
    size: u64,

    fn lessThan(_: void, a: ScannedEntry, b: ScannedEntry) bool {
        return std.mem.order(u8, a.rel_posix, b.rel_posix) == .lt;
    }
};

/// Validates a relative POSIX asset path, rejecting empty paths, leading/trailing slashes,
/// empty segments, `.` / `..` segments, `\`, `:`, NUL, DEL (`0x7F`), and ASCII control chars.
pub fn validateRelativeAssetPath(path: []const u8) error{InvalidPath}!void {
    if (path.len == 0) return error.InvalidPath;
    if (path[0] == '/' or path[path.len - 1] == '/') return error.InvalidPath;
    for (path) |b| {
        if (b < 0x20 or b == 0x7f or b == '\\' or b == ':') return error.InvalidPath;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return error.InvalidPath;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;
    }
}

/// Normalizes a walked relative path to POSIX `/` separators and validates it is strictly safe and relative.
pub fn walkedRelativePathAlloc(allocator: Allocator, raw_path: []const u8) ![]u8 {
    const norm = try allocator.dupe(u8, raw_path);
    errdefer allocator.free(norm);
    if (builtin.os.tag == .windows) {
        for (norm) |*ch| {
            if (ch.* == '/') return error.InvalidPath;
            if (ch.* == '\\') ch.* = '/';
        }
    }
    try validateRelativeAssetPath(norm);
    return norm;
}

/// Opens an existing relative directory path segment-by-segment without following symlinks.
pub fn openDirNoSymlinks(io: Io, root_dir: Io.Dir, sub_path: []const u8) !Io.Dir {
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
        if (owns_cur) cur.close(io);
        cur = opened;
        owns_cur = true;
    }
    return cur;
}

/// Opens or creates a relative directory path segment-by-segment without following symlinks.
pub fn openOrCreateDirNoSymlinks(io: Io, root_dir: Io.Dir, sub_path: []const u8) !Io.Dir {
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
        if (owns_cur) cur.close(io);
        cur = opened;
        owns_cur = true;
    }
    return cur;
}

/// Opens an existing regular file at `norm_path` without following symlinks on parent dirs or leaf.
pub fn openRegularFileNoSymlink(io: Io, root_dir: Io.Dir, norm_path: []const u8) !Io.File {
    try validateRelativeAssetPath(norm_path);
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
    errdefer file.close(io);

    const st_fd = try file.stat(io);
    if (st_fd.kind != .file) return error.InvalidPath;
    return file;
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

/// Creates a fresh writable regular file at `rel_path`, replacing any prior non-symlink file safely.
pub fn createWritableFileNoSymlink(io: Io, root_dir: Io.Dir, rel_path: []const u8) !Io.File {
    try validateRelativeAssetPath(rel_path);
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

    return try parent.createFile(io, leaf, .{
        .exclusive = true,
        .permissions = .default_file,
    });
}

fn readFileNoSymlinkAlloc(io: Io, root_dir: Io.Dir, norm_path: []const u8, allocator: Allocator) ![]u8 {
    const file = try openRegularFileNoSymlink(io, root_dir, norm_path);
    defer file.close(io);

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

/// Writes `bytes` to `rel_path` inside `root_dir`, creating a writable file without following symlinks.
pub fn writeFileNoSymlinks(io: Io, root_dir: Io.Dir, rel_path: []const u8, bytes: []const u8) !void {
    const file = try createWritableFileNoSymlink(io, root_dir, rel_path);
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

/// Recursively walks `src_dir`, copies every file cleanly into `out_dir/files/<rel_posix>`,
/// and emits a deterministic `out_dir/assets_manifest.zig` exposing:
/// - `pub const entries: []const web.StaticAsset`
/// - `pub const sha256_digests: []const []const u8` (SHA-256 hex digests per entry)
/// - `pub const assets: web.Assets`
pub fn buildEmbeddedFrontendDir(
    allocator: Allocator,
    io: Io,
    src_dir: Io.Dir,
    out_dir: Io.Dir,
) !ManifestStats {
    var list: std.ArrayList(ScannedEntry) = .empty;
    defer {
        for (list.items) |it| allocator.free(it.rel_posix);
        list.deinit(allocator);
    }

    var total_bytes: u64 = 0;

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind == .sym_link) return error.SymlinkNotAllowed;
        if (entry.kind != .file) continue;

        const norm = try walkedRelativePathAlloc(allocator, entry.path);
        errdefer allocator.free(norm);

        const bytes = try readFileNoSymlinkAlloc(io, src_dir, norm, allocator);
        defer allocator.free(bytes);

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);

        // Stage into `out_dir/files/<norm>` without following symlinks.
        const staged_rel = try std.fmt.allocPrint(allocator, "files/{s}", .{norm});
        defer allocator.free(staged_rel);

        try writeFileNoSymlinks(io, out_dir, staged_rel, bytes);

        total_bytes += bytes.len;
        try list.append(allocator, .{
            .rel_posix = norm,
            .sha256_hex = hex,
            .size = bytes.len,
        });
    }

    // Sort lexicographically so output `assets_manifest.zig` is 100% deterministic across OS filesystems!
    std.mem.sort(ScannedEntry, list.items, {}, ScannedEntry.lessThan);
    if (list.items.len > 1) {
        for (list.items[1..], list.items[0 .. list.items.len - 1]) |cur, prev| {
            if (std.mem.eql(u8, prev.rel_posix, cur.rel_posix)) return error.DuplicatePath;
        }
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll(
        \\// Auto-generated by Z-Ts `zts_ssg` (`embedFrontendDir`) — DO NOT EDIT MANUALLY.
        \\const web = @import("zts_web");
        \\
        \\pub const entries: []const web.StaticAsset = &.{
        \\
    );

    for (list.items) |item| {
        const route = try std.fmt.allocPrint(allocator, "/{s}", .{item.rel_posix});
        defer allocator.free(route);
        const embed_rel = try std.fmt.allocPrint(allocator, "files/{s}", .{item.rel_posix});
        defer allocator.free(embed_rel);

        try w.writeAll("    .{ .path = ");
        try writeZigStringLiteral(w, route);
        try w.writeAll(", .bytes = @embedFile(");
        try writeZigStringLiteral(w, embed_rel);
        try w.writeAll(") },\n");
    }

    try w.writeAll(
        \\};
        \\
        \\pub const sha256_digests: []const []const u8 = &.{
        \\
    );
    for (list.items) |item| {
        try w.writeAll("    \"");
        try w.writeAll(&item.sha256_hex);
        try w.writeAll("\",\n");
    }
    try w.writeAll(
        \\};
        \\
        \\pub const assets: web.Assets = .{
        \\    .entries = entries,
        \\};
        \\
    );

    try writeFileNoSymlinks(io, out_dir, "assets_manifest.zig", aw.written());

    return .{
        .file_count = list.items.len,
        .total_bytes = total_bytes,
    };
}

/// Writes `s` as a valid Zig string literal, escaping quotes, backslashes, ASCII control chars
/// (`< 0x20`), DEL (`0x7F`), and any non-ASCII/invalid-UTF-8 bytes (`>= 0x80`) via `\xNN`.
pub fn writeZigStringLiteral(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '\\' => try writer.writeAll("\\\\"),
            '"' => try writer.writeAll("\\\""),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20 or c >= 0x7f) {
                    var buf: [4]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{c}) catch unreachable;
                    try writer.writeAll(esc);
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

test "buildEmbeddedFrontendDir deterministically sorts multi-page SSG trees and stages files" {
    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    var out_tmp = testing.tmpDir(.{});
    defer out_tmp.cleanup();

    try src_tmp.dir.createDirPath(testing.io, "_astro");
    try src_tmp.dir.createDirPath(testing.io, "docs/guide");
    try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "docs/guide/index.html", .data = "<h1>Guide</h1>" });
    try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "_astro/main.js", .data = "console.log(1);" });
    try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "index.html", .data = "<h1>Home</h1>" });

    // `testing.tmpDir` opens non-iterable; reopen with `iterate = true` before walking.
    const src_dir = try src_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer src_dir.close(testing.io);

    const stats = try buildEmbeddedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir);
    try testing.expectEqual(@as(usize, 3), stats.file_count);

    const manifest = try out_tmp.dir.readFileAlloc(testing.io, "assets_manifest.zig", testing.allocator, .unlimited);
    defer testing.allocator.free(manifest);

    // Must appear in strict lexicographical order regardless of creation/inode order:
    // 1. `/_astro/main.js`, 2. `/docs/guide/index.html`, 3. `/index.html`
    const p1 = std.mem.indexOf(u8, manifest, ".path = \"/_astro/main.js\"").?;
    const p2 = std.mem.indexOf(u8, manifest, ".path = \"/docs/guide/index.html\"").?;
    const p3 = std.mem.indexOf(u8, manifest, ".path = \"/index.html\"").?;
    try testing.expect(p1 < p2 and p2 < p3);
}

test "Item #15: manifest_gen validates relative paths and escapes 0x7F, control chars, and non-UTF8 bytes" {
    const invalid = [_][]const u8{
        "",
        "/",
        "a/",
        "/etc/passwd",
        "../secret.js",
        "a/../b.js",
        ".",
        "./index.html",
        "a/./b.js",
        "a//b.js",
        "a\\b.js",
        "C:foo.js",
        "a\x00b.js",
        "a\x7fb.js",
    };
    for (invalid) |bad| {
        try testing.expectError(error.InvalidPath, validateRelativeAssetPath(bad));
    }

    const raw = "a\x00\x01\x1f\n\r\t\"\\\x7f\x80\xfe\xffz";
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeZigStringLiteral(&aw.writer, raw);
    const lit = aw.written();
    for (lit) |b| try testing.expect(b >= 0x20 and b < 0x7f);
    try testing.expect(std.mem.indexOf(u8, lit, "\\x7f") != null);
    try testing.expect(std.mem.indexOf(u8, lit, "\\xff") != null);

    const decoded = try std.zig.string_literal.parseAlloc(testing.allocator, lit);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings(raw, decoded);
}

test "Item #15: buildEmbeddedFrontendDir refuses symlinks in src_dir and out_dir" {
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
        try testing.expectError(error.SymlinkNotAllowed, buildEmbeddedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir));
    }

    // 2. Symlink directory in src_dir
    {
        var src_tmp = testing.tmpDir(.{});
        defer src_tmp.cleanup();
        var out_tmp = testing.tmpDir(.{});
        defer out_tmp.cleanup();
        var ext_dir = testing.tmpDir(.{});
        defer ext_dir.cleanup();

        var ext_buf: [std.fs.max_path_bytes]u8 = undefined;
        const ext_len = try ext_dir.dir.realPath(testing.io, &ext_buf);
        src_tmp.dir.symLink(testing.io, ext_buf[0..ext_len], "linked_dir", .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        const src_dir = try src_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer src_dir.close(testing.io);
        try testing.expectError(error.SymlinkNotAllowed, buildEmbeddedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir));
    }

    // 3. Symlink intermediate directory (`files`) in out_dir
    {
        var src_tmp = testing.tmpDir(.{});
        defer src_tmp.cleanup();
        var out_tmp = testing.tmpDir(.{});
        defer out_tmp.cleanup();
        var ext_dir = testing.tmpDir(.{});
        defer ext_dir.cleanup();

        var ext_buf: [std.fs.max_path_bytes]u8 = undefined;
        const ext_len = try ext_dir.dir.realPath(testing.io, &ext_buf);
        out_tmp.dir.symLink(testing.io, ext_buf[0..ext_len], "files", .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        try src_tmp.dir.writeFile(testing.io, .{ .sub_path = "index.html", .data = "<h1>hi</h1>" });
        const src_dir = try src_tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer src_dir.close(testing.io);
        try testing.expectError(error.SymlinkNotAllowed, buildEmbeddedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir));
    }

    // 4. Symlink target file (`assets_manifest.zig`) in out_dir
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
        try testing.expectError(error.SymlinkNotAllowed, buildEmbeddedFrontendDir(testing.allocator, testing.io, src_dir, out_tmp.dir));
        const untouched = try outside_tmp.dir.readFileAlloc(testing.io, "secret.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(untouched);
        try testing.expectEqualStrings("TOP_SECRET", untouched);
    }
}

test "Windows FILE_ATTRIBUTE_READONLY: clearWindowsReadOnlyNoSymlink clears READONLY, writeFileNoSymlinks overwrites, and symlink keeps target READONLY" {
    if (comptime builtin.os.tag != .windows) return;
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
