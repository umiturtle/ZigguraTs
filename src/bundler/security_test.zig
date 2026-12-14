//! Security regression tests for `src/bundler/` (Issue #99 & PR #136).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

const app_mod = @import("app.zig");
const binary = @import("binary.zig");
const deb = @import("deb.zig");
const icns = @import("icns.zig");
const ico = @import("ico.zig");
const pe = @import("pe.zig");
const plan = @import("plan.zig");
const tree = @import("tree.zig");

const App = app_mod.App;

fn validApp() App {
    return App.init(
        "demo_app",
        "Demo App",
        "1.2.3",
        "com.example.demo",
        "A clean summary",
        "Dev <dev@example.com>",
    ) catch unreachable;
}

fn trySymLink(dir: std.Io.Dir, target: []const u8, link_path: []const u8) !bool {
    dir.symLink(testing.io, target, link_path, .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return false,
        else => return err,
    };
    return true;
}

fn makeMinimalPe(allocator: std.mem.Allocator) ![]u8 {
    const file_alignment = 0x200;
    const bytes = try allocator.alloc(u8, 0x400);
    @memset(bytes, 0);
    @memcpy(bytes[0..2], "MZ");
    std.mem.writeInt(u32, bytes[0x3c..0x40], 0x40, .little);
    @memcpy(bytes[0x40..0x44], "PE\x00\x00");
    std.mem.writeInt(u16, bytes[0x44..0x46], 0x8664, .little);
    std.mem.writeInt(u16, bytes[0x46..0x48], 1, .little);
    std.mem.writeInt(u16, bytes[0x54..0x56], 0xf0, .little);
    std.mem.writeInt(u16, bytes[0x56..0x58], 0x22, .little);
    const opt = 0x58;
    std.mem.writeInt(u16, bytes[opt..][0..2], 0x20b, .little);
    std.mem.writeInt(u32, bytes[opt + 8 ..][0..4], file_alignment, .little);
    std.mem.writeInt(u32, bytes[opt + 32 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[opt + 36 ..][0..4], file_alignment, .little);
    std.mem.writeInt(u32, bytes[opt + 56 ..][0..4], 0x2000, .little);
    std.mem.writeInt(u32, bytes[opt + 60 ..][0..4], 0x200, .little);
    std.mem.writeInt(u16, bytes[opt + 68 ..][0..2], 3, .little);
    std.mem.writeInt(u32, bytes[opt + 108 ..][0..4], 16, .little);
    const sec = opt + 0xf0;
    @memcpy(bytes[sec..][0..8], ".text\x00\x00\x00");
    std.mem.writeInt(u32, bytes[sec + 8 ..][0..4], 0x10, .little);
    std.mem.writeInt(u32, bytes[sec + 12 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[sec + 16 ..][0..4], file_alignment, .little);
    std.mem.writeInt(u32, bytes[sec + 20 ..][0..4], 0x200, .little);
    std.mem.writeInt(u32, bytes[sec + 36 ..][0..4], 0x6000_0020, .little);
    bytes[0x200] = 0xc3;
    return bytes;
}

test "Item #1: desktopEntry and App.init prevent .desktop key and section injection" {
    const alloc = testing.allocator;
    const bad_controls = [_][]const u8{
        "Safe\nExec=/bin/sh",
        "Safe\rExec=/bin/sh",
        "Safe\x00Exec=/bin/sh",
        "Safe\tValue",
        "Safe\x1b[31m",
        "Safe\x7fDel",
    };

    for (bad_controls) |bad| {
        try testing.expectError(error.InvalidName, App.init("demo", bad, "1.0.0", "com.a.b", "desc", "Dev <a@b>"));
        try testing.expectError(error.InvalidName, App.init("demo", "Demo", "1.0.0", "com.a.b", "desc", bad));
        try testing.expectError(error.InvalidMetadata, validApp().withCategory(bad));
    }

    // Description rejects \r, NUL, C0 controls (except \n), DEL, and leading blank line.
    for ([_][]const u8{ "a\rb", "a\x00b", "a\tb", "a\x1bb", "a\x7fb" }) |bad_desc| {
        try testing.expectError(error.InvalidName, App.init("demo", "Demo", "1.0.0", "com.a.b", bad_desc, "Dev <a@b>"));
    }
    try testing.expectError(error.EmptyDescription, App.init("demo", "Demo", "1.0.0", "com.a.b", "\nExec=evil", "Dev <a@b>"));
    try testing.expectError(error.EmptyDescription, App.init("demo", "Demo", "1.0.0", "com.a.b", "   \nExec=evil", "Dev <a@b>"));

    // Multi-line Debian description must never inject lines into .desktop Comment=.
    const multi = try App.init(
        "demo",
        "Demo",
        "1.0.0",
        "com.a.b",
        "Clean summary\nExec=/bin/pwn\n[Desktop Action evil]",
        "Dev <a@b>",
    );
    const desktop = try multi.desktopEntry(alloc);
    defer alloc.free(desktop);
    try testing.expect(std.mem.find(u8, desktop, "Comment=Clean summary\n") != null);
    try testing.expect(std.mem.find(u8, desktop, "Exec=/bin/pwn") == null);
    try testing.expect(std.mem.find(u8, desktop, "[Desktop Action evil]") == null);

    // Defense-in-depth when App struct fields are populated directly without App.init.
    var forged = validApp();
    forged.display_name = "Bad\nExec=pwn";
    try testing.expectError(error.InvalidName, forged.desktopEntry(alloc));

    forged = validApp();
    forged.category = "Utility\n[Desktop Action pwn]";
    try testing.expectError(error.InvalidMetadata, forged.desktopEntry(alloc));

    forged = validApp();
    forged.description = "Ok\rExec=pwn";
    try testing.expectError(error.InvalidName, forged.desktopEntry(alloc));
}

test "Item #6: controlFile and copyrightFile prevent Debian field and stanza injection" {
    const alloc = testing.allocator;
    const injected = [_][]const u8{
        "val\nPackage: evil",
        "val\r\nDepends: evil",
        "val\x00tail",
        "val\x1bctrl",
        "val\x7fdel",
    };

    for (injected) |bad| {
        try testing.expectError(error.InvalidMetadata, validApp().withLicense(bad));
        try testing.expectError(error.InvalidMetadata, validApp().withHomepage(bad));

        try testing.expectError(error.InvalidMetadata, validApp().withDepends(bad));

        var forged_deps = validApp();
        forged_deps.depends = bad;
        try testing.expectError(error.InvalidMetadata, forged_deps.controlFile(alloc, 1, "amd64"));

        var forged_maint = validApp();
        forged_maint.maintainer = bad;
        try testing.expectError(error.InvalidName, forged_maint.controlFile(alloc, 1, "amd64"));
        try testing.expectError(error.InvalidName, forged_maint.copyrightFile(alloc));

        var forged_lic = validApp();
        forged_lic.license = bad;
        try testing.expectError(error.InvalidMetadata, forged_lic.copyrightFile(alloc));

        try testing.expectError(error.InvalidMetadata, validApp().controlFile(alloc, 1, bad));
    }

    // Multi-line description continuation lines are guaranteed to start with space or " .".
    const multi = try App.init(
        "demo",
        "Demo",
        "1.0.0",
        "com.a.b",
        "Summary line\nPackage: injected\n\nDepends: evil",
        "Dev <a@b>",
    );
    const control = try multi.controlFile(alloc, 128, "amd64");
    defer alloc.free(control);
    try testing.expect(std.mem.find(u8, control, "\nPackage: injected") == null);
    try testing.expect(std.mem.find(u8, control, "\nDepends: evil") == null);
    try testing.expect(std.mem.find(u8, control, "Description: Summary line\n Package: injected\n .\n Depends: evil\n") != null);

    // Space/tab-only continuation lines must emit " .\n" so dpkg sees a paragraph break.
    const ws_blank = try App.init(
        "demo",
        "Demo",
        "1.0.0",
        "com.a.b",
        "Summary line\n   \nBody",
        "Dev <a@b>",
    );
    const ws_control = try ws_blank.controlFile(alloc, 128, "amd64");
    defer alloc.free(ws_control);
    try testing.expect(std.mem.find(u8, ws_control, "Description: Summary line\n .\n Body\n") != null);
}

test "Item #7: infoPlist XML-escapes special characters across all string fields" {
    const alloc = testing.allocator;
    const app = try App.init(
        "demo_app",
        "R&D <Demo> \"App\" '1'",
        "1.2.3",
        "com.example.demo",
        "Summary",
        "Alice & <alice@example.com> \"Org\" 'Ltd'",
    );
    const plist = try app.infoPlist(alloc);
    defer alloc.free(plist);

    try testing.expect(std.mem.find(u8, plist, "<key>CFBundleName</key><string>R&amp;D &lt;Demo&gt; &quot;App&quot; &apos;1&apos;</string>") != null);
    try testing.expect(std.mem.find(u8, plist, "<key>CFBundleDisplayName</key><string>R&amp;D &lt;Demo&gt; &quot;App&quot; &apos;1&apos;</string>") != null);
    try testing.expect(std.mem.find(u8, plist, "<key>NSHumanReadableCopyright</key><string>Alice &amp; &lt;alice@example.com&gt; &quot;Org&quot; &apos;Ltd&apos;</string>") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, plist, "<dict>"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, plist, "</dict>"));
    try testing.expectEqual(@as(usize, 12), std.mem.count(u8, plist, "<key>"));
    try testing.expectEqual(@as(usize, 12), std.mem.count(u8, plist, "</key>"));
    try testing.expectEqual(@as(usize, 11), std.mem.count(u8, plist, "<string>"));
    try testing.expectEqual(@as(usize, 11), std.mem.count(u8, plist, "</string>"));

    var forged = validApp();
    forged.maintainer = "Dev\n<key>Evil</key>";
    try testing.expectError(error.InvalidName, forged.infoPlist(alloc));
}

test "Item #8 (app.zig): display_name and artifactName enforce single safe component" {
    const alloc = testing.allocator;

    // Spaces are valid in display_name ("My App").
    const spaced = try App.init("my_app", "My Cool App", "1.0.0", "com.example.app", "Desc", "Dev <a@b>");
    const app_name = try spaced.artifactName(alloc, .app, "");
    defer alloc.free(app_name);
    try testing.expectEqualStrings("My Cool App.app", app_name);

    const dmg_name = try spaced.artifactName(alloc, .dmg, "");
    defer alloc.free(dmg_name);
    try testing.expectEqualStrings("My Cool App-1.0.0.dmg", dmg_name);

    const bad_names = [_][]const u8{
        "   ",
        ".",
        "..",
        "a/b",
        "a\\b",
        "C:app",
        "../evil",
        "app\x00x",
        "app\nx",
        "app\rx",
        "app\x1bx",
    };
    for (bad_names) |bad| {
        try testing.expectError(error.InvalidName, App.init("demo", bad, "1.0.0", "com.a.b", "Desc", "Dev <a@b>"));
        try testing.expectError(error.InvalidMetadata, validApp().artifactName(alloc, .deb, bad));
    }

    var forged = validApp();
    forged.display_name = "../escape";
    try testing.expectError(error.InvalidName, forged.artifactName(alloc, .app, ""));
}

test "Item #8 & PR #136 (plan.zig): validates paths, binary_name, and returns error.ConflictingMode" {
    const alloc = testing.allocator;
    const app = validApp();

    const invalid_paths = [_][]const u8{
        "",
        "/",
        "/etc/passwd",
        "usr/bin/",
        "usr//bin/app",
        ".",
        "..",
        "./usr/bin/app",
        "usr/./bin/app",
        "usr/bin/.",
        "../evil",
        "usr/../../evil",
        "usr/bin/..",
        "usr\\bin\\app",
        "C:evil",
        "usr/bin/a\x00b",
        "usr/bin/a\nb",
        "usr/bin/a\x7fb",
    };
    for (invalid_paths) |p| {
        try testing.expectError(error.InvalidPath, plan.validateRelativePath(p));
        const extra = [_]plan.Entry{.{ .path = p, .bytes = "x", .mode = 0o644 }};
        try testing.expectError(error.InvalidPath, plan.appDir(alloc, app, .{ .binary = "bin", .extra = &extra }));
        try testing.expectError(error.InvalidPath, plan.macApp(alloc, app, .{ .binary = "bin", .extra = &extra }));
        try testing.expectError(error.InvalidPath, plan.debPayload(alloc, app, .{ .binary = "bin", .extra = &extra }));
        try testing.expectError(error.InvalidPath, plan.portable(alloc, app, .{ .binary = "bin", .extra = &extra }));
    }

    const bad_bin_names = [_][]const u8{ ".", "..", "../evil", "sub/bin", "a\\b", "C:bin", "a b", "bin\x00" };
    for (bad_bin_names) |bn| {
        try testing.expectError(error.InvalidPath, plan.appDir(alloc, app, .{ .binary = "bin", .binary_name = bn }));
        try testing.expectError(error.InvalidPath, plan.macApp(alloc, app, .{ .binary = "bin", .binary_name = bn }));
        try testing.expectError(error.InvalidPath, plan.debPayload(alloc, app, .{ .binary = "bin", .binary_name = bn }));
        try testing.expectError(error.InvalidPath, plan.portable(alloc, app, .{ .binary = "bin", .binary_name = bn }));
    }

    // PR #136 Comment #1: ConflictingMode instead of panic, zero leaks across all builders.
    const conflict_extra = [_]plan.Entry{.{ .path = "usr/bin/demo_app", .bytes = "shadow", .mode = 0o644 }};
    try testing.expectError(error.ConflictingMode, plan.appDir(alloc, app, .{ .binary = "bin", .extra = &conflict_extra }));
    try testing.expectError(error.ConflictingMode, plan.debPayload(alloc, app, .{ .binary = "bin", .extra = &conflict_extra }));

    const dup_conflict = [_]plan.Entry{
        .{ .path = "share/item.txt", .bytes = "a", .mode = 0o644 },
        .{ .path = "share/item.txt", .bytes = "b", .mode = 0o755 },
    };
    try testing.expectError(error.ConflictingMode, plan.macApp(alloc, app, .{ .binary = "bin", .extra = &dup_conflict }));
    try testing.expectError(error.ConflictingMode, plan.portable(alloc, app, .{ .binary = "bin", .extra = &dup_conflict }));
}

test "Item #8 (tree.zig): rejects invalid paths and never follows or overwrites symlinks" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "pkg", .default_dir);
    try tmp.dir.createDir(io, "outside", .default_dir);
    var pkg_dir = try tmp.dir.openDir(io, "pkg", .{ .iterate = true });
    defer pkg_dir.close(io);

    // Invalid paths must fail before touching disk.
    const bad_entries = [_]plan.Entry{
        .{ .path = "valid/ok.txt", .bytes = "ok", .mode = 0o644 },
        .{ .path = "../outside/pwn.txt", .bytes = "evil", .mode = 0o644 },
    };
    try testing.expectError(error.InvalidPath, tree.write(io, pkg_dir, .{ .entries = @constCast(&bad_entries) }));
    try testing.expectError(error.FileNotFound, pkg_dir.statFile(io, "valid", .{}));

    try testing.expectError(error.InvalidName, tree.writeNamed(io, pkg_dir, "../escape", .{ .entries = @constCast(bad_entries[0..1]) }));
    try testing.expectError(error.InvalidName, tree.writeNamed(io, pkg_dir, "a\\b", .{ .entries = @constCast(bad_entries[0..1]) }));

    // Symlink safety checks (skip symlink creation cleanly on Windows if privilege denied).
    if (try trySymLink(tmp.dir, "../outside", "pkg/link_dir")) {
        const through_dir = [_]plan.Entry{.{ .path = "link_dir/pwn.txt", .bytes = "evil", .mode = 0o644 }};
        try testing.expectError(error.SymLinkLoop, tree.write(io, pkg_dir, .{ .entries = @constCast(&through_dir) }));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/pwn.txt", .{}));

        try testing.expectError(error.SymLinkLoop, tree.writeNamed(io, pkg_dir, "link_dir", .{
            .entries = @constCast(&[_]plan.Entry{.{ .path = "pwn2.txt", .bytes = "evil", .mode = 0o644 }}),
        }));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/pwn2.txt", .{}));
    }

    if (try trySymLink(tmp.dir, "missing_target_dir", "pkg/dangling_dir")) {
        const through_dangling = [_]plan.Entry{.{ .path = "dangling_dir/pwn.txt", .bytes = "evil", .mode = 0o644 }};
        try testing.expectError(error.SymLinkLoop, tree.write(io, pkg_dir, .{ .entries = @constCast(&through_dangling) }));
    }

    // Target file symlink and dangling target file symlink must never be overwritten or created.
    const secret = try tmp.dir.createFile(io, "outside/secret.txt", .{});
    try secret.writeStreamingAll(io, "keep-me");
    secret.close(io);

    if (try trySymLink(tmp.dir, "../outside/secret.txt", "pkg/file_link.txt")) {
        try testing.expectEqual(std.Io.File.Kind.file, (try pkg_dir.statFile(io, "file_link.txt", .{})).kind);
        const overwrite_link = [_]plan.Entry{.{ .path = "file_link.txt", .bytes = "pwnd", .mode = 0o644 }};
        try testing.expectError(error.SymLinkLoop, tree.write(io, pkg_dir, .{ .entries = @constCast(&overwrite_link) }));
        const content = try tmp.dir.readFileAlloc(io, "outside/secret.txt", alloc, .limited(64));
        defer alloc.free(content);
        try testing.expectEqualStrings("keep-me", content);
    }

    if (try trySymLink(tmp.dir, "../outside/created_via_link.txt", "pkg/dangling_file")) {
        const dangling_write = [_]plan.Entry{.{ .path = "dangling_file", .bytes = "pwnd", .mode = 0o644 }};
        try testing.expectError(error.SymLinkLoop, tree.write(io, pkg_dir, .{ .entries = @constCast(&dangling_write) }));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/created_via_link.txt", .{}));
    }

    // Mode change on existing regular file works cleanly on POSIX.
    const first = [_]plan.Entry{.{ .path = "bin/tool", .bytes = "v1", .mode = 0o644 }};
    try tree.write(io, pkg_dir, .{ .entries = @constCast(&first) });
    const second = [_]plan.Entry{.{ .path = "bin/tool", .bytes = "v2", .mode = 0o755 }};
    try tree.write(io, pkg_dir, .{ .entries = @constCast(&second) });
    if (comptime builtin.os.tag != .windows) {
        const st = try pkg_dir.statFile(io, "bin/tool", .{});
        try testing.expect(@as(u32, @intCast(st.permissions.toMode())) & 0o111 != 0);
    }
}

test "Item #8 (deb.zig): validates ar member names, sizes >= 10^10, and tar entry paths" {
    const alloc = testing.allocator;

    const bad_ar_names = [_][]const u8{
        "",
        ".",
        "..",
        "a/b",
        "a\\b",
        "a\nb",
        "a\rb",
        "a\x00b",
        "a b",
        "a\x1bb",
        "a\x7fb",
    };
    for (bad_ar_names) |bad| {
        try testing.expectError(error.InvalidName, deb.arAlloc(alloc, &.{.{ .name = bad, .bytes = "x" }}));
    }

    var hdr: [60]u8 = undefined;
    try deb.formatArHeader(&hdr, "data.tar.gz", 9_999_999_999);
    try testing.expectEqualStrings("9999999999", hdr[48..58]);
    try testing.expectError(error.MemberTooLarge, deb.formatArHeader(&hdr, "data.tar.gz", 10_000_000_000));
    try testing.expectError(error.MemberTooLarge, deb.formatArHeader(&hdr, "data.tar.gz", std.math.maxInt(u64)));

    const bad_tar_entries = [_][]const u8{ "../etc/passwd", "/etc/shadow", "a\\b", "C:evil", "a\nb", "a//b" };
    for (bad_tar_entries) |bad| {
        const entries = [_]plan.Entry{.{ .path = bad, .bytes = "x", .mode = 0o644 }};
        try testing.expectError(error.InvalidPath, deb.tarGzAlloc(alloc, &entries));
        try testing.expectError(error.InvalidPath, deb.renderMd5sums(alloc, .{ .entries = @constCast(&entries) }));
    }
}

test "Item #9 (binary.zig): handles e_lfanew overflow and truncated/overlapping PE headers" {
    var buf: [0x80]u8 = @splat(0);
    @memcpy(buf[0..2], "MZ");

    for ([_]u32{ 0, 0x20, 0x3f, 0x8000_0000, 0xFFFF_FFE8, 0xFFFF_FFF0, 0xFFFF_FFFF }) |lfanew| {
        std.mem.writeInt(u32, buf[0x3c..0x40], lfanew, .little);
        try testing.expectError(error.NotAnExecutable, binary.detect(&buf));
    }

    // Just enough room for 23 bytes after lfanew (needs 24).
    std.mem.writeInt(u32, buf[0x3c..0x40], @intCast(buf.len - 23), .little);
    try testing.expectError(error.NotAnExecutable, binary.detect(&buf));
}

test "Item #10 (pe.zig): rejects overflows, invalid alignments, and GiB allocation DoS" {
    const alloc = testing.allocator;
    const base = try makeMinimalPe(alloc);
    defer alloc.free(base);

    const opt = 0x58;
    const sec = opt + 0xf0;

    // 1. e_lfanew wraparound / overlap.
    for ([_]u32{ 0, 0x20, 0xFFFF_FFF0, 0xFFFF_FFFF }) |bad_lfanew| {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[0x3c..0x40], bad_lfanew, .little);
        try testing.expectError(error.NotAPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }

    // 2. Invalid alignments (0, non-pow2, huge pow2, section < file).
    const align_cases = [_]struct { sec_a: u32, file_a: u32 }{
        .{ .sec_a = 0, .file_a = 0x200 },
        .{ .sec_a = 0x1000, .file_a = 0 },
        .{ .sec_a = 0x1001, .file_a = 0x200 },
        .{ .sec_a = 0x1000, .file_a = 3 },
        .{ .sec_a = 0x8000_0000, .file_a = 0x200 },
        .{ .sec_a = 0x1000, .file_a = 0x8000_0000 },
        .{ .sec_a = 0x200, .file_a = 0x1000 },
    };
    for (align_cases) |c| {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[opt + 32 ..][0..4], c.sec_a, .little);
        std.mem.writeInt(u32, m[opt + 36 ..][0..4], c.file_a, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }

    // 3. Huge SizeOfImage / VirtualSize / SizeOfRawData / VirtualAddress overflow.
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[opt + 56 ..][0..4], 0x7FFF_0000, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[sec + 8 ..][0..4], 0xFFFF_F000, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[sec + 12 ..][0..4], 0xFFFF_F000, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[sec + 16 ..][0..4], 0x7FFF_0000, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    // SizeOfHeaders forged past bytes.len.
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[opt + 60 ..][0..4], 0x7FFF_0000, .little);
        try testing.expectError(error.NotAPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    // Truncated SizeOfOptionalHeader / zero sections / 65 sections / missing directory entries.
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u16, m[0x54..0x56], 0, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u16, m[0x46..0x48], 0, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u16, m[0x46..0x48], 65, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[opt + 108 ..][0..4], 2, .little);
        try testing.expectError(error.UnsupportedPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    // Section raw data exceeding file length / overlapping new section header slot.
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[sec + 20 ..][0..4], 0x300, .little);
        try testing.expectError(error.NotAPe, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
    {
        const m = try alloc.dupe(u8, base);
        defer alloc.free(m);
        std.mem.writeInt(u32, m[sec + 16 ..][0..4], 0x10, .little);
        std.mem.writeInt(u32, m[sec + 20 ..][0..4], 0x170, .little);
        try testing.expectError(error.NoHeaderRoom, pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" }));
    }
}

test "Item #10 (pe.zig): zero-VA and zero-size section places .rsrc after aligned headers" {
    const alloc = testing.allocator;
    const m = try makeMinimalPe(alloc);
    defer alloc.free(m);

    const opt = 0x58;
    const sec = opt + 0xf0;
    const section_alignment = std.mem.readInt(u32, m[opt + 32 ..][0..4], .little);
    const size_of_headers = std.mem.readInt(u32, m[opt + 60 ..][0..4], .little);

    std.mem.writeInt(u32, m[sec + 8 ..][0..4], 0, .little); // VirtualSize
    std.mem.writeInt(u32, m[sec + 12 ..][0..4], 0, .little); // VirtualAddress
    std.mem.writeInt(u32, m[sec + 16 ..][0..4], 0, .little); // SizeOfRawData

    const out = try pe.injectAlloc(alloc, m, .{ .manifest = "<a/>" });
    defer alloc.free(out);

    const rsrc_sec = sec + 40;
    try testing.expectEqualStrings(".rsrc\x00\x00\x00", out[rsrc_sec .. rsrc_sec + 8]);
    const new_va = std.mem.readInt(u32, out[rsrc_sec + 12 ..][0..4], .little);
    const min_va = std.mem.alignForward(u32, size_of_headers, section_alignment);
    try testing.expect(new_va >= min_va);
    try testing.expectEqual(new_va, std.mem.readInt(u32, out[opt + 112 + 2 * 8 ..][0..4], .little));
}

test "Item #14 (icns.zig & ico.zig): blocks 32-bit overflows and memory amplification" {
    const alloc = testing.allocator;

    // ICNS: 32-bit wraparound on entry_len (0xfffffffc) and > max_entries chunks.
    {
        var wrap: [16]u8 = undefined;
        @memcpy(wrap[0..4], "icns");
        std.mem.writeInt(u32, wrap[4..8], 16, .big);
        @memcpy(wrap[8..12], "ic07");
        std.mem.writeInt(u32, wrap[12..16], 0xFFFF_FFFC, .big);
        try testing.expectError(error.BadLength, icns.parseAlloc(alloc, &wrap));
    }
    {
        const many_len = icns.header_size + (icns.max_entries + 1) * icns.entry_header_size;
        var many: [many_len]u8 = undefined;
        @memcpy(many[0..4], "icns");
        std.mem.writeInt(u32, many[4..8], many_len, .big);
        var i: usize = 0;
        while (i <= icns.max_entries) : (i += 1) {
            const off = icns.header_size + i * icns.entry_header_size;
            @memcpy(many[off .. off + 4], "ic07");
            std.mem.writeInt(u32, many[off + 4 ..][0..4], icns.entry_header_size, .big);
        }
        try testing.expectError(error.TooManyEntries, icns.parseAlloc(alloc, &many));

        var too_many_build: [icns.max_entries + 1]icns.Entry = undefined;
        for (&too_many_build, 0..) |*e, idx| {
            e.* = .{ .kind = .{ 'i', 'c', @intCast('0' + (idx / 10)), @intCast('0' + (idx % 10)) }, .bytes = "x" };
        }
        try testing.expectError(error.TooManyEntries, icns.buildAlloc(alloc, &too_many_build));
    }
    {
        var bad_kind: [16]u8 = undefined;
        @memcpy(bad_kind[0..4], "icns");
        std.mem.writeInt(u32, bad_kind[4..8], 16, .big);
        @memcpy(bad_kind[8..12], "\x00\x01\x02\x03");
        std.mem.writeInt(u32, bad_kind[12..16], 8, .big);
        try testing.expectError(error.BadType, icns.parseAlloc(alloc, &bad_kind));
        try testing.expectError(error.BadType, icns.buildAlloc(alloc, &.{.{ .kind = "\x00bad".*, .bytes = "x" }}));
    }

    // ICO: offset inside directory, 32-bit offset+size wrap, and multi-entry amplification.
    {
        var wrap_ico: [ico.header_size + ico.entry_size + 4]u8 = @splat(0);
        std.mem.writeInt(u16, wrap_ico[2..4], 1, .little);
        std.mem.writeInt(u16, wrap_ico[4..6], 1, .little);
        std.mem.writeInt(u32, wrap_ico[ico.header_size + 8 ..][0..4], 0x20, .little);
        std.mem.writeInt(u32, wrap_ico[ico.header_size + 12 ..][0..4], 0xFFFF_FFF0, .little);
        try testing.expectError(error.BadEntry, ico.parse(alloc, &wrap_ico));

        // Offset pointing inside header directory.
        std.mem.writeInt(u32, wrap_ico[ico.header_size + 8 ..][0..4], 4, .little);
        std.mem.writeInt(u32, wrap_ico[ico.header_size + 12 ..][0..4], 0, .little);
        try testing.expectError(error.BadEntry, ico.parse(alloc, &wrap_ico));
    }
    {
        // 64 entries all pointing at the same 1 MiB slice -> 64 MiB > max_total_bytes (32 MiB).
        const payload_size = 1024 * 1024;
        const dir_end = ico.header_size + ico.max_images * ico.entry_size;
        const amp = try alloc.alloc(u8, dir_end + payload_size);
        defer alloc.free(amp);
        @memset(amp, 0);
        std.mem.writeInt(u16, amp[2..4], 1, .little);
        std.mem.writeInt(u16, amp[4..6], ico.max_images, .little);
        var i: usize = 0;
        while (i < ico.max_images) : (i += 1) {
            const base = ico.header_size + i * ico.entry_size;
            std.mem.writeInt(u32, amp[base + 8 ..][0..4], payload_size, .little);
            std.mem.writeInt(u32, amp[base + 12 ..][0..4], dir_end, .little);
        }
        try testing.expectError(error.BadEntry, ico.parse(alloc, amp));
    }
    {
        const empty_icon = ico.Icon{ .allocator = alloc, .images = &.{} };
        try testing.expectError(error.NoImages, empty_icon.groupBlob(alloc));
        var empty_img = [_]ico.Image{.{
            .width = 16,
            .height = 16,
            .color_count = 0,
            .planes = 1,
            .bit_count = 32,
            .bytes = "",
        }};
        const bad_icon = ico.Icon{ .allocator = alloc, .images = &empty_img };
        try testing.expectError(error.BadEntry, bad_icon.groupBlob(alloc));
    }
}
