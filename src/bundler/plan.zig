//! The virtual package (`M5-03`).
//!
//! A layout (AppDir, `.app`, `.deb` payload, portable tarball) is described as a sorted list of
//! [`Entry`] values before anything touches the filesystem. That is what makes packaging testable:
//! the `.deb` writer and the directory writer must agree on the same plan, and a missing
//! `.desktop` file is `expect(find(".desktop") != null)` rather than an inspection of a tarball.
//!
//! Every builder is deterministic — entries are sorted by path, mtimes are fixed at zero by the
//! writers — so packaging the same binary twice produces the same bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const app_mod = @import("app.zig");
const App = app_mod.App;

/// One file in a package. Paths are POSIX and relative to the package root; writers add whatever
/// prefix their format needs (`./` for tar, `Contents/` for the macOS bundle, …).
pub const Entry = struct {
    /// Package-relative POSIX path.
    path: []const u8,
    /// File payload bytes. Owned by the package unless `owns_bytes` is `false`.
    bytes: []const u8,
    /// POSIX permission bits. `0o755` for executables, `0o644` for everything else. Windows hosts
    /// ignore the executable bit; `tree.write` maps it onto the platform's permission type.
    mode: u32 = 0o644,
    /// Whether `Package.deinit` owns `bytes` and frees them (`false` for caller-borrowed slices such as `payload.binary`).
    owns_bytes: bool = true,

    /// Returns `true` when any POSIX execute bit is set in `mode`.
    pub fn isExecutable(self: Entry) bool {
        return self.mode & 0o111 != 0;
    }
};

/// A whole package. Owns every path in `entries`, and owns `entry.bytes` when `entry.owns_bytes`
/// is `true` (entries with `owns_bytes == false` borrow caller-owned or static slices).
pub const Package = struct {
    /// Sorted list of package entries.
    entries: []Entry,

    /// Frees every owned entry path, every owned `entry.bytes` slice, and the `entries` slice.
    pub fn deinit(self: Package, allocator: Allocator) void {
        for (self.entries) |entry| {
            allocator.free(entry.path);
            if (entry.owns_bytes) allocator.free(entry.bytes);
        }
        allocator.free(self.entries);
    }

    /// Payload size in bytes (uncompressed).
    pub fn totalBytes(self: Package) u64 {
        var sum: u64 = 0;
        for (self.entries) |entry| sum += entry.bytes.len;
        return sum;
    }

    /// What Debian's `Installed-Size:` field wants: KiB, rounded up, with one 4 KiB block of
    /// headroom per file for filesystem metadata (dpkg's own `du`-based estimate does the same).
    pub fn installedSizeKib(self: Package) u64 {
        var sum: u64 = 0;
        for (self.entries) |entry| {
            sum += std.math.divCeil(u64, entry.bytes.len, 4096) catch 1;
        }
        return sum * 4 + @as(u64, @intCast(self.entries.len)) * 4;
    }

    /// Returns the entry at `path`, or `null` if absent.
    pub fn find(self: Package, path: []const u8) ?Entry {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }

    /// The first icon-like entry (`.png` or the AppDir's `.DirIcon`).
    pub fn findIcon(self: Package) ?Entry {
        for (self.entries) |entry| {
            if (std.mem.endsWith(u8, entry.path, ".png") or std.mem.endsWith(u8, entry.path, ".DirIcon")) return entry;
        }
        return null;
    }

    /// The first `.desktop` entry.
    pub fn findDesktop(self: Package) ?Entry {
        for (self.entries) |entry| {
            if (std.mem.endsWith(u8, entry.path, ".desktop")) return entry;
        }
        return null;
    }
};

/// The executable and optional icons every layout needs.
///
/// Zero-copy borrow contract: [`appDir`], [`macApp`], [`debPayload`], and [`portable`] borrow
/// `binary`, `icon_png`, and `extra[*].bytes` into [`Package`] entries with `owns_bytes = false`.
/// Callers must keep those slices alive and unmodified until `Package.deinit` is called.
pub const Payload = struct {
    /// File name under `usr/bin` / `Contents/MacOS`. Defaults to `app.name`.
    binary_name: []const u8 = "",
    /// The executable itself. Borrowed zero-copy (`owns_bytes = false`) until `Package.deinit`.
    binary: []const u8,
    /// 256×256 (or any square) PNG used by the AppDir, the `.deb` and the dock. Borrowed
    /// zero-copy (`owns_bytes = false`) until `Package.deinit`.
    icon_png: ?[]const u8 = null,
    /// Multi-size `.ico` for the Windows executable.
    icon_ico: ?[]const u8 = null,
    /// Files to append verbatim (`web/dist` payloads, licences, …). Paths are package-relative;
    /// each `entry.bytes` slice is borrowed zero-copy (`owns_bytes = false`) until `Package.deinit`.
    extra: []const Entry = &.{},
};

pub const PlanError = app_mod.RenderError || error{
    InvalidPath,
    ConflictingMode,
};

/// Validates a strictly relative POSIX archive/tree path:
/// - non-empty
/// - no leading or trailing `/`
/// - no `\`, `:`, NUL, or ASCII control characters (`< 0x20` or `0x7f`)
/// - no empty segments (`//`), `.`, or `..` segments
pub fn validateRelativePath(path: []const u8) error{InvalidPath}!void {
    if (path.len == 0) return error.InvalidPath;
    if (path[0] == '/' or path[path.len - 1] == '/') return error.InvalidPath;
    for (path) |ch| {
        if (ch == '\\' or ch == ':') return error.InvalidPath;
        if (ch < 0x20 or ch == 0x7f) return error.InvalidPath;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return error.InvalidPath;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;
    }
}

fn effectiveName(payload: Payload, app: App) PlanError![]const u8 {
    try app.validate();
    if (payload.binary_name.len > 0) {
        app_mod.validateSingleComponent(payload.binary_name, false) catch return error.InvalidPath;
        try validateRelativePath(payload.binary_name);
        return payload.binary_name;
    }
    return app.name;
}

/// Linux AppDir: the layout AppImage tooling consumes (`AppRun`, root `.desktop`, `.DirIcon`).
/// Borrows `payload.binary`, `payload.icon_png`, and `payload.extra[*].bytes` zero-copy; callers
/// must not free or mutate those buffers until the returned [`Package`] is freed with `deinit`.
pub fn appDir(allocator: Allocator, app: App, payload: Payload) PlanError!Package {
    const name = try effectiveName(payload, app);

    var builder = Builder.init(allocator);
    errdefer builder.deinit();

    const bin_path = try std.fmt.allocPrint(allocator, "usr/bin/{s}", .{name});
    try builder.addOwnedPathBorrowed(bin_path, payload.binary, 0o755);

    const desktop = try app.desktopEntry(allocator);
    {
        errdefer allocator.free(desktop);
        // The AppImage spec wants a copy at the root and a `.DirIcon` beside it.
        const root_desktop = try std.fmt.allocPrint(allocator, "{s}.desktop", .{name});
        const desktop_copy = allocator.dupe(u8, desktop) catch |err| {
            allocator.free(root_desktop);
            return err;
        };
        try builder.addOwned(root_desktop, desktop_copy, 0o644);
    }
    const desktop_path = std.fmt.allocPrint(allocator, "usr/share/applications/{s}.desktop", .{name}) catch |err| {
        allocator.free(desktop);
        return err;
    };
    try builder.addOwned(desktop_path, desktop, 0o644);

    const app_run = try app.appRunScript(allocator);
    const app_run_path = allocator.dupe(u8, "AppRun") catch |err| {
        allocator.free(app_run);
        return err;
    };
    try builder.addOwned(app_run_path, app_run, 0o755);

    if (payload.icon_png) |png| {
        const icon_path = try std.fmt.allocPrint(allocator, "usr/share/icons/hicolor/128x128/apps/{s}.png", .{name});
        try builder.addOwnedPathBorrowed(icon_path, png, 0o644);
        try builder.addBorrowed(".DirIcon", png, 0o644);
    }

    for (payload.extra) |entry| try builder.addBorrowed(entry.path, entry.bytes, entry.mode);
    return builder.finish();
}

/// macOS `.app` bundle (without the `.dmg` wrapper, which needs `hdiutil` and is a CLI concern).
/// Borrows `payload.binary`, `payload.icon_png`, and `payload.extra[*].bytes` zero-copy; callers
/// must not free or mutate those buffers until the returned [`Package`] is freed with `deinit`.
pub fn macApp(allocator: Allocator, app: App, payload: Payload) PlanError!Package {
    const name = try effectiveName(payload, app);

    var builder = Builder.init(allocator);
    errdefer builder.deinit();

    const plist = try app.infoPlist(allocator);
    const plist_path = allocator.dupe(u8, "Contents/Info.plist") catch |err| {
        allocator.free(plist);
        return err;
    };
    try builder.addOwned(plist_path, plist, 0o644);
    try builder.addBorrowed("Contents/PkgInfo", "APPL????", 0o644);

    const bin_path = try std.fmt.allocPrint(allocator, "Contents/MacOS/{s}", .{name});
    try builder.addOwnedPathBorrowed(bin_path, payload.binary, 0o755);

    if (payload.icon_png) |png| {
        // `.icns` conversion needs Apple's `iconutil`, so a PNG is placed under the name macOS
        // reads for non-retina development builds; `--icon` documentation says so.
        const icon_path = try std.fmt.allocPrint(allocator, "Contents/Resources/{s}.png", .{name});
        try builder.addOwnedPathBorrowed(icon_path, png, 0o644);
    }

    for (payload.extra) |entry| try builder.addBorrowed(entry.path, entry.bytes, entry.mode);
    return builder.finish();
}

/// The files a `.deb`'s `data.tar` carries. `usr/share/doc/<pkg>/copyright` is the only file
/// Debian policy requires beyond the payload itself. Borrows `payload.binary`, `payload.icon_png`,
/// and `payload.extra[*].bytes` zero-copy; keep those buffers alive and immutable until [`Package`] `deinit`.
pub fn debPayload(allocator: Allocator, app: App, payload: Payload) PlanError!Package {
    const name = try effectiveName(payload, app);

    var builder = Builder.init(allocator);
    errdefer builder.deinit();

    const bin_path = try std.fmt.allocPrint(allocator, "usr/bin/{s}", .{name});
    try builder.addOwnedPathBorrowed(bin_path, payload.binary, 0o755);

    const desktop = try app.desktopEntry(allocator);
    const desktop_path = std.fmt.allocPrint(allocator, "usr/share/applications/{s}.desktop", .{name}) catch |err| {
        allocator.free(desktop);
        return err;
    };
    try builder.addOwned(desktop_path, desktop, 0o644);

    if (payload.icon_png) |png| {
        const icon_path = try std.fmt.allocPrint(allocator, "usr/share/icons/hicolor/128x128/apps/{s}.png", .{name});
        try builder.addOwnedPathBorrowed(icon_path, png, 0o644);
    }

    const copyright = try app.copyrightFile(allocator);
    const copyright_path = blk: {
        errdefer allocator.free(copyright);
        const deb_name = try app.debName(allocator);
        defer allocator.free(deb_name);
        break :blk try std.fmt.allocPrint(allocator, "usr/share/doc/{s}/copyright", .{deb_name});
    };
    try builder.addOwned(copyright_path, copyright, 0o644);

    for (payload.extra) |entry| try builder.addBorrowed(entry.path, entry.bytes, entry.mode);
    return builder.finish();
}

/// Portable `<name>-<version>/` tree for hosts that cannot build the platform package (and for
/// users who just want an archive). Borrows `payload.binary`, `payload.icon_png`, and
/// `payload.extra[*].bytes` zero-copy; keep those buffers alive and immutable until [`Package`] `deinit`.
pub fn portable(allocator: Allocator, app: App, payload: Payload) PlanError!Package {
    const name = try effectiveName(payload, app);

    var builder = Builder.init(allocator);
    errdefer builder.deinit();

    const bin_path = try std.fmt.allocPrint(allocator, "{s}-{s}/{s}", .{ name, app.version, name });
    try builder.addOwnedPathBorrowed(bin_path, payload.binary, 0o755);

    const desktop = try app.desktopEntry(allocator);
    const desktop_path = std.fmt.allocPrint(allocator, "{s}-{s}/{s}.desktop", .{ name, app.version, name }) catch |err| {
        allocator.free(desktop);
        return err;
    };
    try builder.addOwned(desktop_path, desktop, 0o644);

    if (payload.icon_png) |png| {
        const icon_path = try std.fmt.allocPrint(allocator, "{s}-{s}/{s}.png", .{ name, app.version, name });
        try builder.addOwnedPathBorrowed(icon_path, png, 0o644);
    }

    for (payload.extra) |entry| try builder.addBorrowed(entry.path, entry.bytes, entry.mode);
    return builder.finish();
}

/// Collects entries and keeps them sorted. Internal: callers get a [`Package`].
const Builder = struct {
    allocator: Allocator,
    list: std.ArrayListUnmanaged(Entry) = .empty,
    seen: std.StringHashMapUnmanaged(u32) = .empty,

    fn init(allocator: Allocator) Builder {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *Builder) void {
        self.seen.deinit(self.allocator);
        self.seen = .empty;
        for (self.list.items) |entry| {
            self.allocator.free(entry.path);
            if (entry.owns_bytes) self.allocator.free(entry.bytes);
        }
        self.list.deinit(self.allocator);
    }

    fn add(self: *Builder, path: []const u8, bytes: []const u8, mode: u32) PlanError!void {
        try validateRelativePath(path);
        if (self.seen.get(path)) |existing| {
            if (existing != mode) return error.ConflictingMode;
            return;
        }
        const owned_path = try self.allocator.dupe(u8, path);
        const owned_bytes = self.allocator.dupe(u8, bytes) catch |err| {
            self.allocator.free(owned_path);
            return err;
        };
        return self.addOwned(owned_path, owned_bytes, mode);
    }

    fn addOwned(self: *Builder, owned_path: []u8, owned_bytes: []u8, mode: u32) PlanError!void {
        return self.insertOwned(owned_path, owned_bytes, true, mode);
    }

    fn addBorrowed(self: *Builder, path: []const u8, bytes: []const u8, mode: u32) PlanError!void {
        try validateRelativePath(path);
        if (self.seen.get(path)) |existing| {
            if (existing != mode) return error.ConflictingMode;
            return;
        }
        const owned_path = try self.allocator.dupe(u8, path);
        return self.addOwnedPathBorrowed(owned_path, bytes, mode);
    }

    fn addOwnedPathBorrowed(self: *Builder, owned_path: []u8, bytes: []const u8, mode: u32) PlanError!void {
        return self.insertOwned(owned_path, bytes, false, mode);
    }

    fn insertOwned(
        self: *Builder,
        owned_path: []u8,
        bytes: []const u8,
        owns_bytes: bool,
        mode: u32,
    ) PlanError!void {
        validateRelativePath(owned_path) catch |err| {
            self.allocator.free(owned_path);
            if (owns_bytes) self.allocator.free(bytes);
            return err;
        };
        if (self.seen.get(owned_path)) |existing| {
            self.allocator.free(owned_path);
            if (owns_bytes) self.allocator.free(bytes);
            if (existing != mode) return error.ConflictingMode;
            return;
        }
        errdefer {
            self.allocator.free(owned_path);
            if (owns_bytes) self.allocator.free(bytes);
        }
        try self.list.ensureUnusedCapacity(self.allocator, 1);
        try self.seen.putNoClobber(self.allocator, owned_path, mode);
        self.list.appendAssumeCapacity(.{
            .path = owned_path,
            .bytes = bytes,
            .mode = mode,
            .owns_bytes = owns_bytes,
        });
    }

    fn finish(self: *Builder) Allocator.Error!Package {
        std.mem.sort(Entry, self.list.items, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.order(u8, a.path, b.path) == .lt;
            }
        }.lessThan);
        const entries = try self.list.toOwnedSlice(self.allocator);
        self.seen.deinit(self.allocator);
        self.seen = .empty;
        return .{ .entries = entries };
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

fn sampleApp() App {
    return App.init(
        "demo_app",
        "Demo App",
        "1.2.3",
        "com.example.demo",
        "A demo application",
        "Dev <dev@example.com>",
    ) catch unreachable;
}

const fake_binary = "\x7fELF fake executable payload";

test "every layout is sorted, executable where it matters and carries the payload" {
    const alloc = testing.allocator;
    const app = sampleApp();
    const png = "\x89PNG fake";

    const layouts = .{
        .{ .plan = try appDir(alloc, app, .{ .binary = fake_binary, .icon_png = png }), .bin = "usr/bin/demo_app", .apprun = true, .desktop = true },
        .{ .plan = try macApp(alloc, app, .{ .binary = fake_binary, .icon_png = png }), .bin = "Contents/MacOS/demo_app", .apprun = false, .desktop = false },
        .{ .plan = try debPayload(alloc, app, .{ .binary = fake_binary, .icon_png = png }), .bin = "usr/bin/demo_app", .apprun = false, .desktop = true },
        .{ .plan = try portable(alloc, app, .{ .binary = fake_binary, .icon_png = png }), .bin = "demo_app-1.2.3/demo_app", .apprun = false, .desktop = true },
    };

    inline for (layouts) |layout| {
        var package = layout.plan;
        defer package.deinit(alloc);

        try testing.expect(package.entries.len >= 3);
        // Sorted by path.
        var index: usize = 1;
        while (index < package.entries.len) : (index += 1) {
            try testing.expect(std.mem.order(u8, package.entries[index - 1].path, package.entries[index].path) == .lt);
        }
        // The binary is executable, byte-identical, and zero-copy borrowed.
        const bin = package.find(layout.bin) orelse return error.TestUnexpectedResult;
        try testing.expect(bin.isExecutable());
        try testing.expectEqualStrings(fake_binary, bin.bytes);
        try testing.expectEqual(fake_binary.ptr, bin.bytes.ptr);
        try testing.expect(!bin.owns_bytes);
        // The icon travelled along without copying.
        const icon = package.findIcon() orelse return error.TestUnexpectedResult;
        try testing.expectEqual(png.ptr, icon.bytes.ptr);
        try testing.expect(!icon.owns_bytes);

        // A `.desktop` entry is a Linux concept: the macOS bundle must not have one.
        if (layout.desktop) {
            const desktop = package.findDesktop() orelse return error.TestUnexpectedResult;
            try testing.expect(std.mem.find(u8, desktop.bytes, "Exec=demo_app %U\n") != null);
            try testing.expect(desktop.owns_bytes);
        } else {
            try testing.expect(package.findDesktop() == null);
            const plist = package.find("Contents/Info.plist") orelse return error.TestUnexpectedResult;
            try testing.expect(plist.owns_bytes);
            const pkg_info = package.find("Contents/PkgInfo") orelse return error.TestUnexpectedResult;
            try testing.expect(!pkg_info.owns_bytes);
        }

        if (layout.apprun) {
            const app_run = package.find("AppRun") orelse return error.TestUnexpectedResult;
            try testing.expect(app_run.isExecutable());
            try testing.expect(app_run.owns_bytes);
        }
    }
}

test "debPayload ships the Debian copyright file under the package name" {
    const alloc = testing.allocator;
    var package = try debPayload(alloc, sampleApp(), .{ .binary = fake_binary });
    defer package.deinit(alloc);

    try testing.expect(package.find("usr/share/doc/demo-app/copyright") != null);
    try testing.expect(package.findDesktop() != null);
    try testing.expect(package.findIcon() == null);
}

test "installedSizeKib rounds up per file" {
    const alloc = testing.allocator;
    var package = try appDir(alloc, sampleApp(), .{ .binary = fake_binary });
    defer package.deinit(alloc);
    // Every entry is smaller than one 4 KiB block, so the estimate is 4 KiB per file.
    try testing.expectEqual(@as(u64, 4 * package.entries.len * 2), package.installedSizeKib());
}

test "extra entries are carried verbatim and never duplicated" {
    const alloc = testing.allocator;
    const extra = [_]Entry{.{ .path = "usr/share/demo/data.json", .bytes = "{}", .mode = 0o600 }};
    var package = try debPayload(alloc, sampleApp(), .{ .binary = fake_binary, .extra = &extra });
    defer package.deinit(alloc);
    const data = package.find("usr/share/demo/data.json") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0o600), data.mode);
    try testing.expect(!data.owns_bytes);
}

test "Package.deinit leaves borrowed memory intact and frees owned entries with zero leaks" {
    const alloc = testing.allocator;
    const app = sampleApp();
    const borrowed_bin = try alloc.dupe(u8, fake_binary);
    defer alloc.free(borrowed_bin);
    const borrowed_png = try alloc.dupe(u8, "\x89PNG heap borrowed");
    defer alloc.free(borrowed_png);
    const borrowed_extra = try alloc.dupe(u8, "{\"k\":1}");
    defer alloc.free(borrowed_extra);
    const extra = [_]Entry{.{ .path = "share/config.json", .bytes = borrowed_extra, .mode = 0o644 }};

    var package = try appDir(alloc, app, .{
        .binary = borrowed_bin,
        .icon_png = borrowed_png,
        .extra = &extra,
    });

    const bin = package.find("usr/bin/demo_app") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(borrowed_bin.ptr, bin.bytes.ptr);
    try testing.expect(!bin.owns_bytes);
    const cfg = package.find("share/config.json") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(borrowed_extra.ptr, cfg.bytes.ptr);
    try testing.expect(!cfg.owns_bytes);

    package.deinit(alloc);

    // Caller-borrowed buffers remain valid and uncorrupted after Package.deinit.
    try testing.expectEqualStrings(fake_binary, borrowed_bin);
    try testing.expectEqualStrings("\x89PNG heap borrowed", borrowed_png);
    try testing.expectEqualStrings("{\"k\":1}", borrowed_extra);
}

test "Builder deduplicates duplicate paths in O(1) across all add helpers without leaks" {
    const alloc = testing.allocator;
    var builder = Builder.init(alloc);
    errdefer builder.deinit();

    try builder.add("owned/a.txt", "first", 0o644);
    try builder.add("owned/a.txt", "ignored-dup", 0o644);

    try builder.addOwned(try alloc.dupe(u8, "owned/b.txt"), try alloc.dupe(u8, "owned-b"), 0o644);
    try builder.addOwned(try alloc.dupe(u8, "owned/b.txt"), try alloc.dupe(u8, "dup-b"), 0o644);

    try builder.addBorrowed("borrowed/c.txt", fake_binary, 0o755);
    try builder.addBorrowed("borrowed/c.txt", "dup-c", 0o755);

    try builder.addOwnedPathBorrowed(try alloc.dupe(u8, "borrowed/d.txt"), fake_binary, 0o755);
    try builder.addOwnedPathBorrowed(try alloc.dupe(u8, "borrowed/d.txt"), "dup-d", 0o755);

    // Also deduplicate via Payload.extra against both binary and earlier extra entries.
    var package = try builder.finish();
    defer package.deinit(alloc);
    try testing.expectEqual(@as(usize, 4), package.entries.len);
    try testing.expectEqualStrings("first", package.find("owned/a.txt").?.bytes);
    try testing.expectEqualStrings("owned-b", package.find("owned/b.txt").?.bytes);
    try testing.expectEqual(fake_binary.ptr, package.find("borrowed/c.txt").?.bytes.ptr);
    try testing.expectEqual(fake_binary.ptr, package.find("borrowed/d.txt").?.bytes.ptr);

    const extra = [_]Entry{
        .{ .path = "usr/bin/demo_app", .bytes = "shadow", .mode = 0o755 },
        .{ .path = "assets/item.txt", .bytes = "one", .mode = 0o644 },
        .{ .path = "assets/item.txt", .bytes = "two", .mode = 0o644 },
    };
    var pkg2 = try debPayload(alloc, sampleApp(), .{ .binary = fake_binary, .extra = &extra });
    defer pkg2.deinit(alloc);
    const bin = pkg2.find("usr/bin/demo_app") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(fake_binary.ptr, bin.bytes.ptr);
    const item = pkg2.find("assets/item.txt") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("one", item.bytes);
}

fn planOomScenario(alloc: Allocator) !void {
    const app = sampleApp();
    const extra = [_]Entry{.{ .path = "assets/a.txt", .bytes = "payload", .mode = 0o644 }};
    const payload = Payload{ .binary = fake_binary, .icon_png = "\x89PNG", .extra = &extra };
    var p1 = try appDir(alloc, app, payload);
    p1.deinit(alloc);
    var p2 = try macApp(alloc, app, payload);
    p2.deinit(alloc);
    var p3 = try debPayload(alloc, app, payload);
    p3.deinit(alloc);
    var p4 = try portable(alloc, app, payload);
    p4.deinit(alloc);
}

test "all plan builders handle OutOfMemory cleanly with zero leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, planOomScenario, .{});
}
