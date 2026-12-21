//! Capability Scope for `plugin:fs|*`: lexical normalization → symlink resolution → containment → FD-pinned walks.
//!
//! A web frontend is untrusted input. Every path that reaches `src/tauri/fs/commands.zig`
//! must pass through [`Scope.resolveAlloc`] **before** any syscall touches it:
//!
//! 1. **Lexical normalization** ([`path.normalizeWithStyle`]) collapses `.` / `..` so `../../etc`
//!    cannot climb above the application root.
//! 2. **Symlink resolution** ([`canonicalizeNormalizedAlloc`]) rewrites every symlink component
//!    incrementally in O(K+D), bounded by [`max_symlink_hops`], so a link *inside* the scope cannot
//!    point *outside* of it (`/allowed/link -> /etc` then `/allowed/link/passwd` is rejected).
//! 3. **Containment** ([`allowsPathCase`]) compares whole path components (never raw string
//!    prefixes), folding ASCII case on Windows (NTFS) and macOS (APFS) by default.
//! 4. **FD-pinned execution** ([`Scope.openPinnedParent`]) walks parent components one at a time
//!    with `.follow_symlinks = false` to close the post-resolve TOCTOU window.
//!
//! The resolver is pure Zig (`link_libc = false`) and takes an explicit `std.Io`, which keeps it
//! unit-testable against a temporary directory on every OS.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const path = @import("../path.zig");
const pinned = @import("pinned.zig");

/// Hard upper bound on chained symlink rewrites (`a -> b -> c -> ...`).
pub const max_symlink_hops: usize = 40;

/// Why a path could not be admitted. `OutOfScope` is the normal answer for `../../etc/passwd`;
/// `SymLinkLoop` and `CannotVerify` are the fail-closed cases — an unverifiable path is denied.
pub const ResolveError = Allocator.Error || error{
    /// The canonical path is outside every configured root.
    OutOfScope,
    /// Symlink chain exceeded [`max_symlink_hops`] (a loop, or a pathological layout).
    SymLinkLoop,
    /// A component exists but its metadata could not be read, so the scope cannot be verified.
    CannotVerify,
    /// The path is empty or otherwise unusable after normalization.
    InvalidPath,
};

/// Errors returned when walking or opening an FD-pinned directory handle.
pub const PinnedOpenError = Allocator.Error || Io.Dir.OpenError || Io.Dir.StatError || Io.Dir.RealPathError || error{ OutOfScope, InvalidPath, SymLinkLoop, CannotVerify };

/// Errors returned by [`PinnedTarget.createFileNoFollow`].
pub const PinnedCreateFileError = Io.File.OpenError || Io.File.StatError || Io.File.RealPathError || Io.File.SetLengthError || error{ OutOfScope, UnsupportedOperation, WouldBlock };

/// Errors returned by [`Scope.createDirPathPinned`].
pub const PinnedCreateDirError = PinnedOpenError || Io.Dir.CreateDirError;

/// Sealed descriptor capability for an opened directory.
pub const PinnedDir = pinned.PinnedDir;
/// Sealed descriptor capability for an entry and its pinned parent.
pub const PinnedTarget = pinned.PinnedTarget;
/// Compatibility alias for [`PinnedTarget`].
pub const PinnedEntry = pinned.PinnedEntry;
/// Compatibility alias for [`PinnedTarget`].
pub const PinnedParent = pinned.PinnedParent;

/// One allowed root. `recursive = false` admits only the root itself (a single file grant).
pub const Root = struct {
    /// Absolute root path, owned by the scope.
    path: []const u8,
    /// Whether everything below `path` is allowed, or only the path itself.
    recursive: bool = true,
};

/// Result of splitting an absolute normalized path into its root prefix and the rest.
pub const SplitRoot = struct {
    /// The root prefix (`/`, `C:\`, or the UNC share).
    root: []const u8,
    /// Everything after the root prefix.
    rest: []const u8,
};

/// Default case-insensitivity for `style`: Windows (NTFS) and macOS (APFS) fold ASCII case.
pub fn defaultCaseInsensitive(style: path.PathStyle) bool {
    return style == .windows or (style == .posix and builtin.os.tag == .macos);
}

fn isSep(style: path.PathStyle, c: u8) bool {
    return switch (style) {
        .posix => c == '/',
        .windows => c == '\\' or c == '/',
    };
}

/// Path equality with explicit case-folding control.
pub fn pathEqlCase(case_insensitive: bool, a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const eq = if (case_insensitive) std.ascii.toLower(ca) == std.ascii.toLower(cb) else ca == cb;
        if (!eq) return false;
    }
    return true;
}

/// Component-wise path equality (ASCII case-folded on Windows).
pub fn pathEql(style: path.PathStyle, a: []const u8, b: []const u8) bool {
    return pathEqlCase(style == .windows, a, b);
}

/// Splits `abs` (already normalized & absolute) into the OS root prefix and the remaining path.
///
/// - POSIX: `/` + `usr/bin`
/// - Windows drive: `C:\` + `Users\me`
/// - Windows UNC: `\\server\share` + `dir\file`
pub fn splitRoot(style: path.PathStyle, abs: []const u8) SplitRoot {
    switch (style) {
        .posix => {
            if (abs.len == 0 or abs[0] != '/') return .{ .root = "", .rest = abs };
            return .{ .root = abs[0..1], .rest = abs[1..] };
        },
        .windows => {
            if (abs.len >= 3 and std.ascii.isAlphabetic(abs[0]) and abs[1] == ':' and isSep(.windows, abs[2])) {
                return .{ .root = abs[0..3], .rest = abs[3..] };
            }
            if (abs.len >= 2 and isSep(.windows, abs[0]) and isSep(.windows, abs[1])) {
                var i: usize = 2;
                var seen: usize = 0;
                while (i < abs.len) : (i += 1) {
                    if (isSep(.windows, abs[i])) {
                        seen += 1;
                        if (seen == 2) return .{ .root = abs[0..i], .rest = abs[i + 1 ..] };
                    }
                }
                return .{ .root = abs, .rest = abs[abs.len..] };
            }
            return .{ .root = "", .rest = abs };
        },
    }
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

fn appendNormalizedRoot(resolved: *std.ArrayList(u8), allocator: Allocator, style: path.PathStyle, root_prefix: []const u8) Allocator.Error!void {
    for (root_prefix) |c| {
        try resolved.append(allocator, if (isSep(style, c)) style.sep() else c);
    }
}

fn pushComponentsReverse(pending: *std.ArrayList([]const u8), allocator: Allocator, style: path.PathStyle, rest: []const u8) Allocator.Error!void {
    var end = rest.len;
    while (end > 0) {
        while (end > 0 and isSep(style, rest[end - 1])) : (end -= 1) {}
        if (end == 0) break;
        var start = end;
        while (start > 0 and !isSep(style, rest[start - 1])) : (start -= 1) {}
        try pending.append(allocator, rest[start..end]);
        end = start;
    }
}

/// Resolves a Windows drive-less root-relative symlink target against `current_path`'s drive root.
/// UNC and drive-qualified targets are returned unchanged; relative targets retain link-parent semantics.
pub fn resolveWindowsLinkTargetAlloc(allocator: Allocator, current_path: []const u8, target: []const u8) (Allocator.Error || error{InvalidPath})![]u8 {
    if (target.len == 0 or !isSep(.windows, target[0])) return allocator.dupe(u8, target);
    if (target.len >= 2 and isSep(.windows, target[1])) return allocator.dupe(u8, target);
    if (target.len >= 2 and std.ascii.isAlphabetic(target[0]) and target[1] == ':') return allocator.dupe(u8, target);

    const parts = splitRoot(.windows, current_path);
    if (parts.root.len != 3 or !std.ascii.isAlphabetic(parts.root[0]) or parts.root[1] != ':') return error.InvalidPath;
    var start: usize = 0;
    while (start < target.len and isSep(.windows, target[start])) : (start += 1) {}
    return path.joinWithStyle(allocator, .windows, &.{ parts.root, target[start..] });
}

/// Resolves every symlink component of an already-normalized absolute path in O(K+D) without
/// restarting from the filesystem root on relative links.
pub fn canonicalizeNormalizedAlloc(io: Io, allocator: Allocator, style: path.PathStyle, normalized_abs: []const u8) ResolveError![]u8 {
    if (normalized_abs.len == 0) return error.InvalidPath;
    const init_parts = splitRoot(style, normalized_abs);
    if (init_parts.root.len == 0) return error.InvalidPath;

    const dir = Io.Dir.cwd();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var resolved: std.ArrayList(u8) = .empty;
    errdefer resolved.deinit(allocator);
    try appendNormalizedRoot(&resolved, allocator, style, init_parts.root);

    var seg_starts: std.ArrayList(usize) = .empty;
    defer seg_starts.deinit(allocator);
    var pending: std.ArrayList([]const u8) = .empty;
    defer pending.deinit(allocator);
    try pushComponentsReverse(&pending, allocator, style, init_parts.rest);

    var nonexistent_depth: usize = 0;
    var hops: usize = 0;

    while (pending.pop()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (nonexistent_depth > 0) nonexistent_depth -= 1;
            if (seg_starts.pop()) |prev_len| resolved.items.len = prev_len;
            continue;
        }

        const prev_len = resolved.items.len;
        if (resolved.items.len > 0 and !isSep(style, resolved.items[resolved.items.len - 1])) {
            try resolved.append(allocator, style.sep());
        }
        try resolved.appendSlice(allocator, comp);
        try seg_starts.append(allocator, prev_len);

        if (nonexistent_depth > 0) {
            nonexistent_depth += 1;
            continue;
        }

        const stat = dir.statFile(io, resolved.items, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                nonexistent_depth += 1;
                continue;
            },
            error.SymLinkLoop => return error.SymLinkLoop,
            else => return error.CannotVerify,
        };
        if (stat.kind != .sym_link) continue;

        if (hops >= max_symlink_hops) return error.SymLinkLoop;
        hops += 1;

        var link_buf: [4096]u8 = undefined;
        const n = dir.readLink(io, resolved.items, &link_buf) catch return error.CannotVerify;
        const raw_target = if (style == .windows) normalizeWinExtendedPath(&link_buf, n) else link_buf[0..n];
        if (raw_target.len == 0) return error.CannotVerify;

        const target = if (style == .windows)
            resolveWindowsLinkTargetAlloc(arena, resolved.items, raw_target) catch return error.CannotVerify
        else
            try arena.dupe(u8, raw_target);
        if (path.isAbsoluteWithStyle(style, target)) {
            const t_parts = splitRoot(style, target);
            if (t_parts.root.len == 0) return error.CannotVerify;
            resolved.clearRetainingCapacity();
            try appendNormalizedRoot(&resolved, allocator, style, t_parts.root);
            seg_starts.clearRetainingCapacity();
            nonexistent_depth = 0;
            try pushComponentsReverse(&pending, allocator, style, t_parts.rest);
        } else {
            resolved.items.len = seg_starts.pop().?;
            try pushComponentsReverse(&pending, allocator, style, target);
        }
    }

    return resolved.toOwnedSlice(allocator);
}

/// Resolves every symlink component of `abs` and returns the canonical absolute path.
///
/// Caller owns the returned slice. `abs` is normalized once before symlink resolution.
pub fn canonicalizeAlloc(io: Io, allocator: Allocator, style: path.PathStyle, abs: []const u8) ResolveError![]u8 {
    if (abs.len == 0) return error.InvalidPath;
    const normalized = try path.normalizeWithStyle(allocator, style, abs);
    defer allocator.free(normalized);
    return canonicalizeNormalizedAlloc(io, allocator, style, normalized);
}

/// Pure containment test with explicit case-sensitivity control.
pub fn allowsPathCase(style: path.PathStyle, roots: []const Root, canonical: []const u8, case_insensitive: bool) bool {
    if (canonical.len == 0) return false;
    for (roots) |root| {
        if (root.path.len == 0) continue;
        if (pathEqlCase(case_insensitive, canonical, root.path)) return true;
        if (!root.recursive or canonical.len <= root.path.len) continue;
        if (!pathEqlCase(case_insensitive, canonical[0..root.path.len], root.path)) continue;
        if (isSep(style, root.path[root.path.len - 1]) or isSep(style, canonical[root.path.len])) return true;
    }
    return false;
}

/// Pure containment test: is `canonical` inside one of `roots`?
///
/// Comparison is component-wise (`/a/b` never covers `/a/bc`) and case-folded on Windows.
pub fn allowsPath(style: path.PathStyle, roots: []const Root, canonical: []const u8) bool {
    return allowsPathCase(style, roots, canonical, style == .windows);
}

/// Opens a direct child directory `comp` without dereferencing symlinks or reparse points.
pub fn openDirComponentNoFollow(dir: Io.Dir, io: Io, comp: []const u8, iterate: bool) Io.Dir.OpenError!Io.Dir {
    const opened = dir.openDir(io, comp, .{ .access_sub_paths = true, .iterate = iterate, .follow_symlinks = false }) catch |err| switch (err) {
        error.NotDir => {
            if (dir.statFile(io, comp, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .sym_link) return error.SymLinkLoop;
            } else |_| {}
            return error.NotDir;
        },
        else => return err,
    };
    if (builtin.os.tag == .windows) {
        errdefer opened.close(io);
        const st = opened.stat(io) catch return error.AccessDenied;
        if (st.kind == .sym_link) return error.SymLinkLoop;
    }
    return opened;
}

/// The allow-list of directories a `plugin:fs` call may touch, plus the runtime grants that
/// `plugin:dialog` appends when the user picks a file. Every command resolves its path through this
/// type before opening anything.
pub const Scope = struct {
    /// Allocator that owns `roots` and their paths.
    allocator: Allocator,
    /// Path conventions used when comparing (`/` vs `\`).
    style: path.PathStyle,
    /// Whether root comparisons fold ASCII case (Windows + macOS APFS by default).
    case_insensitive: bool = defaultCaseInsensitive(path.PathStyle.current()),
    /// Growable: `plugin:dialog` appends a grant for every path the user picks (upstream
    /// `tauri-plugin-fs` scope behaviour), so a dialog result can be read with `plugin:fs|*`.
    roots: std.ArrayListUnmanaged(Root) = .empty,

    /// Builds a scope from raw root strings. Roots are lexically normalized only; pass them
    /// through [`initCanonical`] when the roots themselves may contain symlinks.
    pub fn init(allocator: Allocator, style: path.PathStyle, specs: []const Root) Allocator.Error!Scope {
        var self: Scope = .{ .allocator = allocator, .style = style, .case_insensitive = defaultCaseInsensitive(style) };
        errdefer self.deinit();
        try self.roots.ensureTotalCapacity(allocator, specs.len);
        for (specs) |spec| {
            if (!path.isAbsoluteWithStyle(style, spec.path)) return error.OutOfMemory;
            const norm = try path.normalizeWithStyle(allocator, style, spec.path);
            errdefer allocator.free(norm);
            try self.insertOrUpgradeRoot(norm, spec.recursive);
        }
        return self;
    }

    /// Builds a scope whose roots are fully canonicalized (symlinks resolved) exactly once.
    pub fn initCanonical(allocator: Allocator, io: Io, style: path.PathStyle, specs: []const Root) ResolveError!Scope {
        var self: Scope = .{ .allocator = allocator, .style = style, .case_insensitive = defaultCaseInsensitive(style) };
        errdefer self.deinit();
        try self.roots.ensureTotalCapacity(allocator, specs.len);
        for (specs) |spec| {
            if (!path.isAbsoluteWithStyle(style, spec.path)) return error.InvalidPath;
            const canonical = try self.canonicalRootAlloc(io, spec.path);
            errdefer allocator.free(canonical);
            try self.insertOrUpgradeRoot(canonical, spec.recursive);
        }
        return self;
    }

    fn insertOrUpgradeRoot(self: *Scope, owned_path: []const u8, recursive: bool) Allocator.Error!void {
        for (self.roots.items) |*r| {
            if (pathEqlCase(self.case_insensitive, r.path, owned_path)) {
                r.recursive = r.recursive or recursive;
                self.allocator.free(owned_path);
                return;
            }
        }
        try self.roots.append(self.allocator, .{ .path = owned_path, .recursive = recursive });
    }

    fn canonicalRootAlloc(self: *Scope, io: Io, raw: []const u8) ResolveError![]u8 {
        const normalized = try path.normalizeWithStyle(self.allocator, self.style, raw);
        defer self.allocator.free(normalized);
        return canonicalizeNormalizedAlloc(io, self.allocator, self.style, normalized);
    }

    /// Frees every root and poisons the value.
    pub fn deinit(self: *Scope) void {
        for (self.roots.items) |root| self.allocator.free(root.path);
        self.roots.deinit(self.allocator);
        self.* = undefined;
    }

    /// Grants `raw` at runtime (e.g. a path the user just picked in a native file dialog).
    ///
    /// The path is canonicalized first, so the grant names the real target rather than a symlink.
    /// Duplicate roots reuse the existing entry and upgrade `recursive` (never downgrade).
    pub fn addRoot(self: *Scope, io: Io, raw: []const u8, recursive: bool) ResolveError!void {
        if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidPath;
        if (!path.isAbsoluteWithStyle(self.style, raw)) return error.InvalidPath;

        const canonical = try self.canonicalRootAlloc(io, raw);
        errdefer self.allocator.free(canonical);
        try self.insertOrUpgradeRoot(canonical, recursive);
    }

    /// Whether an already-canonical path falls inside one of the roots.
    pub fn allowsCanonical(self: *const Scope, canonical: []const u8) bool {
        return allowsPathCase(self.style, self.roots.items, canonical, self.case_insensitive);
    }

    /// True if any `recursive` root covers `canonical` (so every direct child under `canonical`
    /// is covered too).
    pub fn hasRecursiveRootCovering(self: *const Scope, canonical: []const u8) bool {
        for (self.roots.items) |root| {
            if (root.recursive and allowsPathCase(self.style, &.{root}, canonical, self.case_insensitive)) return true;
        }
        return false;
    }

    /// Turns an untrusted `raw` path into a canonical, in-scope absolute path owned by `allocator`.
    ///
    /// Relative paths are resolved against `cwd` (the application working directory), mirroring
    /// `plugin:path|resolve`. Everything outside the scope returns `error.OutOfScope`.
    pub fn resolveAlloc(self: *const Scope, io: Io, allocator: Allocator, raw: []const u8, cwd: []const u8) ResolveError![]u8 {
        if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidPath;

        const absolute = if (path.isAbsoluteWithStyle(self.style, raw))
            try path.normalizeWithStyle(allocator, self.style, raw)
        else
            try path.joinWithStyle(allocator, self.style, &.{ cwd, raw });
        defer allocator.free(absolute);

        const canonical = try canonicalizeNormalizedAlloc(io, allocator, self.style, absolute);
        errdefer allocator.free(canonical);

        if (!self.allowsCanonical(canonical)) return error.OutOfScope;
        return canonical;
    }

    /// Walks parent components of `canonical` from the OS root one at a time using
    /// `.follow_symlinks = false`, closing each intermediate handle immediately.
    pub fn openPinnedParent(self: *const Scope, io: Io, canonical: []const u8) PinnedOpenError!pinned.PinnedTarget {
        return pinned.openPinnedParent(self, io, canonical);
    }

    /// Creates a sealed target capability for an already-canonical path.
    pub fn pinTarget(self: *const Scope, io: Io, canonical: []const u8) PinnedOpenError!pinned.PinnedTarget {
        return pinned.pinTarget(self, io, canonical);
    }

    /// Opens an existing canonical directory as a sealed capability.
    pub fn openPinnedDir(self: *const Scope, io: Io, canonical: []const u8, iterate: bool) PinnedOpenError!pinned.PinnedDir {
        return pinned.openPinnedDir(self, io, canonical, iterate);
    }

    /// Creates a sealed directory capability for an existing canonical directory.
    pub fn pinDir(self: *const Scope, io: Io, canonical: []const u8, iterate: bool) PinnedOpenError!pinned.PinnedDir {
        return pinned.pinDir(self, io, canonical, iterate);
    }

    /// Creates `canonical` and missing ancestors component-by-component with `.follow_symlinks = false`.
    pub fn createDirPathPinned(self: *const Scope, io: Io, canonical: []const u8) PinnedCreateDirError!void {
        return pinned.createDirPathPinned(self, io, canonical);
    }
};

fn touchFile(dir: Io.Dir, sub: []const u8) !void {
    const f = try dir.createFile(testing.io, sub, .{});
    f.close(testing.io);
}

fn trySymLink(dir: Io.Dir, target: []const u8, link_path: []const u8) !bool {
    dir.symLink(testing.io, target, link_path, .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return false,
        else => return err,
    };
    return true;
}

test "allowsPath, allowsPathCase, hasRecursiveRootCovering, and splitRoot" {
    const roots = [_]Root{ .{ .path = "/srv/app", .recursive = true }, .{ .path = "/srv/single.txt", .recursive = false } };
    try testing.expect(allowsPath(.posix, &roots, "/srv/app"));
    try testing.expect(allowsPath(.posix, &roots, "/srv/app/a/b"));
    try testing.expect(!allowsPath(.posix, &roots, "/srv/app-evil/file.txt"));
    try testing.expect(!allowsPath(.posix, &roots, "/"));
    try testing.expect(!allowsPath(.posix, &roots, ""));
    try testing.expect(allowsPath(.posix, &roots, "/srv/single.txt"));
    try testing.expect(!allowsPath(.posix, &roots, "/srv/single.txt/below"));
    try testing.expect(allowsPath(.posix, &.{.{ .path = "/" }}, "/etc/passwd"));

    const win = [_]Root{.{ .path = "C:\\Users\\App\\Data" }};
    try testing.expect(allowsPath(.windows, &win, "c:\\users\\app\\data\\a.txt"));
    try testing.expect(!allowsPath(.windows, &win, "C:\\Users\\App\\Data2\\a.txt"));
    try testing.expect(!allowsPath(.posix, &[_]Root{.{ .path = "/Data" }}, "/data/x"));
    const apfs = [_]Root{ .{ .path = "/Users/Alice/AppData", .recursive = true }, .{ .path = "/Users/Alice/single", .recursive = false } };
    try testing.expect(allowsPathCase(.posix, &apfs, "/users/alice/appdata/save.dat", true));
    try testing.expect(!allowsPathCase(.posix, &apfs, "/users/alice/appdata/save.dat", false));
    try testing.expect(allowsPathCase(.posix, &apfs, "/USERS/ALICE/SINGLE", true));
    try testing.expect(!allowsPathCase(.posix, &apfs, "/USERS/ALICE/SINGLE/x", true));

    var scope = try Scope.init(testing.allocator, .posix, &apfs);
    defer scope.deinit();
    scope.case_insensitive = true;
    try testing.expect(scope.allowsCanonical("/users/alice/appdata/sub"));
    try testing.expect(scope.hasRecursiveRootCovering("/USERS/ALICE/APPDATA"));
    try testing.expect(!scope.hasRecursiveRootCovering("/users/alice/single"));
    try testing.expect(!scope.hasRecursiveRootCovering("/users/alice"));
    try testing.expectEqualStrings("/", splitRoot(.posix, "/usr/bin").root);
    try testing.expectEqualStrings("C:\\", splitRoot(.windows, "C:\\Users\\me").root);
    try testing.expectEqualStrings("\\\\server\\share", splitRoot(.windows, "\\\\server\\share\\dir\\f.txt").root);
}

test "Windows root-relative symlink target resolves from the drive root on any host" {
    const resolved = try resolveWindowsLinkTargetAlloc(testing.allocator, "C:\\app\\links\\alias", "\\Windows\\System32");
    defer testing.allocator.free(resolved);
    try testing.expectEqualStrings("C:\\Windows\\System32", resolved);

    const unc = try resolveWindowsLinkTargetAlloc(testing.allocator, "C:\\app\\alias", "\\\\server\\share\\file");
    defer testing.allocator.free(unc);
    try testing.expectEqualStrings("\\\\server\\share\\file", unc);

    const relative = try resolveWindowsLinkTargetAlloc(testing.allocator, "C:\\app\\alias", "..\\data");
    defer testing.allocator.free(relative);
    try testing.expectEqualStrings("..\\data", relative);
}

fn jpath(a: Allocator, style: path.PathStyle, parts: []const []const u8) ![]u8 {
    return path.joinWithStyle(a, style, parts);
}

test "Scope.addRoot: deduplicates roots and upgrades recursive without downgrading" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDir(io, "sub", .default_dir);
    const sub_abs = try jpath(arena.allocator(), path.PathStyle.current(), &.{ root_path, "sub" });

    var scope = try Scope.initCanonical(testing.allocator, io, path.PathStyle.current(), &.{
        .{ .path = sub_abs, .recursive = false }, .{ .path = sub_abs, .recursive = false },
    });
    defer scope.deinit();
    try testing.expectEqual(@as(usize, 1), scope.roots.items.len);
    try testing.expect(!scope.roots.items[0].recursive);
    if (try trySymLink(tmp.dir, "sub", "alias")) {
        try scope.addRoot(io, try jpath(arena.allocator(), path.PathStyle.current(), &.{ root_path, "alias" }), true);
    } else try scope.addRoot(io, sub_abs, true);
    try testing.expectEqual(@as(usize, 1), scope.roots.items.len);
    try testing.expect(scope.roots.items[0].recursive);
    try scope.addRoot(io, sub_abs, false);
    try testing.expectEqual(@as(usize, 1), scope.roots.items.len);
    try testing.expect(scope.roots.items[0].recursive);
}

test "Scope.resolveAlloc & canonicalizeAlloc: traversal, chained symlinks, nonexistent/../link, and loop" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.createDirPath(io, "root/deep/sub");
    try tmp.dir.createDir(io, "root/real", .default_dir);
    try touchFile(tmp.dir, "outside/secret.txt");
    try touchFile(tmp.dir, "root/real/data.txt");
    const root_spec = try jpath(aa, path.PathStyle.current(), &.{ root_path, "root" });

    var scope = try Scope.initCanonical(testing.allocator, io, path.PathStyle.current(), &.{.{ .path = root_spec }});
    defer scope.deinit();
    const inside = try scope.resolveAlloc(io, testing.allocator, "sub/../file.txt", root_spec);
    defer testing.allocator.free(inside);
    try testing.expect(std.mem.endsWith(u8, inside, "file.txt"));
    try testing.expectError(error.OutOfScope, scope.resolveAlloc(io, testing.allocator, "../../etc/passwd", root_spec));
    const outside_abs = if (path.PathStyle.current() == .windows) "C:\\Windows\\System32\\drivers\\etc\\hosts" else "/etc/passwd";
    try testing.expectError(error.OutOfScope, scope.resolveAlloc(io, testing.allocator, outside_abs, root_spec));
    try testing.expectError(error.InvalidPath, scope.resolveAlloc(io, testing.allocator, "", root_spec));

    if (path.PathStyle.current() == .posix and try trySymLink(tmp.dir, "../outside", "root/esc")) {
        const abs_real = try jpath(aa, .posix, &.{ root_spec, "real" });
        try tmp.dir.symLink(io, abs_real, "root/deep/sub/mid", .{});
        try tmp.dir.symLink(io, "deep/sub/mid", "root/alias", .{});
        try tmp.dir.symLink(io, "missing/../esc", "root/back", .{});
        try testing.expectError(error.OutOfScope, scope.resolveAlloc(io, testing.allocator, "esc/secret.txt", root_spec));
        try testing.expectError(error.OutOfScope, scope.resolveAlloc(io, testing.allocator, "back/secret.txt", root_spec));
        const resolved = try scope.resolveAlloc(io, testing.allocator, "alias/data.txt", root_spec);
        defer testing.allocator.free(resolved);
        try testing.expectEqualStrings(try jpath(aa, .posix, &.{ abs_real, "data.txt" }), resolved);
        try tmp.dir.symLink(io, "b", "root/a", .{});
        try tmp.dir.symLink(io, "a", "root/b", .{});
        const loop_abs = try jpath(aa, .posix, &.{ root_spec, "a" });
        try testing.expectError(error.SymLinkLoop, canonicalizeAlloc(io, testing.allocator, .posix, loop_abs));
        try testing.expectError(error.SymLinkLoop, scope.resolveAlloc(io, testing.allocator, "a", root_spec));
    }
}

test "PinnedParent: rejects parent/leaf symlink TOCTOU and preserves FileNotFound/NotDir" {
    if (path.PathStyle.current() != .posix) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.createDirPath(io, "root/dir");
    try touchFile(tmp.dir, "root/dir/leaf.txt");
    try touchFile(tmp.dir, "root/regular");
    const root_spec = try jpath(aa, .posix, &.{ root_path, "root" });

    var scope = try Scope.initCanonical(testing.allocator, io, .posix, &.{.{ .path = root_spec }});
    defer scope.deinit();
    const resolved = try scope.resolveAlloc(io, aa, "dir/leaf.txt", root_spec);

    try tmp.dir.deleteFile(io, "root/dir/leaf.txt");
    try tmp.dir.symLink(io, "../../outside/evil.txt", "root/dir/leaf.txt", .{});
    {
        var p = try scope.openPinnedParent(io, resolved);
        defer p.close(io);
        try testing.expectError(error.SymLinkLoop, p.openFileNoFollow(io, .{}));
        try testing.expectError(error.SymLinkLoop, p.createFileNoFollow(io, .{ .truncate = true }));
        try testing.expectError(error.SymLinkLoop, p.openDirNoFollow(io, false));
        try testing.expectEqual(Io.File.Kind.sym_link, (try p.statFileNoFollow(io)).kind);
    }
    try tmp.dir.deleteTree(io, "root/dir");
    try tmp.dir.symLink(io, "../outside", "root/dir", .{});
    try testing.expectError(error.SymLinkLoop, scope.openPinnedParent(io, resolved));
    try testing.expectError(error.FileNotFound, scope.openPinnedParent(io, try scope.resolveAlloc(io, aa, "missing/x.txt", root_spec)));
    try testing.expectError(error.NotDir, scope.openPinnedParent(io, try scope.resolveAlloc(io, aa, "regular/x.txt", root_spec)));
    var uncreated = try Scope.init(testing.allocator, .posix, &.{.{ .path = try jpath(aa, .posix, &.{ root_path, "missing_parent", "scoped" }) }});
    defer uncreated.deinit();
    try testing.expectError(error.OutOfScope, uncreated.createDirPathPinned(io, try jpath(aa, .posix, &.{ root_path, "missing_parent", "scoped", "sub" })));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "missing_parent", .{ .follow_symlinks = false }));
}

test "sealed target rejects an invalid seal and no-follow methods reject symlink leaves" {
    if (path.PathStyle.current() != .posix) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "outside", .default_dir);
    const file = try tmp.dir.createFile(io, "outside/secret", .{});
    file.close(io);
    try tmp.dir.symLink(io, "../outside/secret", "root/link", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const root_path = try std.fs.path.join(testing.allocator, &.{ root, "root" });
    defer testing.allocator.free(root_path);
    const link_path = try std.fs.path.join(testing.allocator, &.{ root_path, "link" });
    defer testing.allocator.free(link_path);
    var scope = try Scope.init(testing.allocator, .posix, &.{.{ .path = root_path }});
    defer scope.deinit();
    var target = try pinned.pinTarget(&scope, io, link_path);
    defer target.close(io);
    try testing.expectError(error.SymLinkLoop, target.openFileNoFollow(io, .{}));
    var forged = target;
    var invalid_seal: u8 = 0;
    forged._seal = @ptrCast(&invalid_seal);
    try testing.expectError(error.OutOfScope, forged.statFileNoFollow(io));
}

test "deleteTreeNoFollow unlinks a directory symlink without touching its outside target" {
    if (path.PathStyle.current() != .posix) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.createDir(io, "inside", .default_dir);
    const sentinel = try tmp.dir.createFile(io, "outside/sentinel.txt", .{ .read = true });
    defer sentinel.close(io);
    try sentinel.writeStreamingAll(io, "outside intact");
    try tmp.dir.symLink(io, "../outside", "inside/link", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const inside_path = try std.fs.path.join(testing.allocator, &.{ root, "inside" });
    defer testing.allocator.free(inside_path);
    var scope = try Scope.initCanonical(testing.allocator, io, .posix, &.{.{ .path = root }});
    defer scope.deinit();
    var target = try scope.pinTarget(io, inside_path);
    defer target.close(io);
    try target.deleteTreeNoFollow(io);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "inside", .{ .follow_symlinks = false }));
    var bytes: [32]u8 = undefined;
    const n = try sentinel.readPositionalAll(io, &bytes, 0);
    try testing.expectEqualStrings("outside intact", bytes[0..n]);
}
