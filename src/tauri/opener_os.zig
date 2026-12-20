//! Pure-Zig system opener using the host shell's standard URL/path handler.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const acl = @import("acl.zig");
const acl_scope = @import("acl_scope.zig");
const fs_scope = @import("fs/scope.zig");
const path_mod = @import("path.zig");
const plugins = @import("plugins.zig");
const testing = std.testing;

/// OS choices accepted by the portable command builder.
pub const TargetOs = enum { linux, macos, windows };

/// An argv vector suitable for `std.process.run`; entries borrow `target`.
pub const Command = struct {
    /// Argument vector passed directly to the process API.
    argv: [5][]const u8 = undefined,
    /// Number of initialized arguments in `argv`.
    len: usize = 0,

    /// Returns the initialized argument slice.
    pub fn slice(self: *const Command) []const []const u8 {
        return self.argv[0..self.len];
    }
};

/// Errors returned when a target cannot be safely passed to the OS opener.
pub const BuildError = error{InvalidTarget};

/// Returns `true` when `target` begins with two forward or back slashes (blocking UNC paths,
/// Windows device namespaces, and scheme-relative paths such as `\\host\share`, `\\?\...`,
/// `\\.\...`, `//host/share`, `\/host\share`, and `/\host\share`).
pub fn isUncPath(target: []const u8) bool {
    return target.len >= 2 and (target[0] == '\\' or target[0] == '/') and (target[1] == '\\' or target[1] == '/');
}

/// Returns `true` when `target` starts with an RFC 3986 URI scheme of length `>= 2`
/// (`[A-Za-z][A-Za-z0-9+.-]+:`). Single-letter Windows drive prefixes like `C:\Users` or
/// `D:/foo` return `false`, whereas `http:`, `https:`, `file:`, `smb:`, `javascript:`, and
/// `ms-msdt:` return `true`.
pub fn hasUriScheme(target: []const u8) bool {
    if (target.len < 3 or !std.ascii.isAlphabetic(target[0])) return false;
    for (target[1..], 1..) |c, i| {
        if (c == ':') return i >= 2;
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '.' and c != '-') return false;
    }
    return false;
}

/// Returns `true` when `target` contains NUL, C0 control characters (`< 0x20`), or DEL (`0x7f`).
pub fn hasControlChar(target: []const u8) bool {
    for (target) |c| {
        if (c == 0 or c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

/// Returns `true` when `p` must be rejected by `plugin:opener|open_path` (both before and after
/// normalization): empty, control chars, leading `-`, UNC/device prefixes, URI schemes,
/// climbing `..` paths, or Windows root-relative and drive-relative (`C:..`) paths.
pub fn isUnsafeOpenPath(style: path_mod.PathStyle, p: []const u8) bool {
    if (p.len == 0 or hasControlChar(p) or p[0] == '-' or isUncPath(p) or hasUriScheme(p)) return true;
    if (std.mem.eql(u8, p, "..") or std.mem.startsWith(u8, p, "../") or std.mem.startsWith(u8, p, "..\\")) return true;
    if (style == .windows) {
        if (p[0] == '/' or p[0] == '\\') return true;
        if (p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p.len < 3 or (p[2] != '\\' and p[2] != '/'))) return true;
    }
    return false;
}

/// Validates a URL before applying the opener's ACL scopes.
pub fn isSafeOpenUrl(url: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(url, "mailto:")) return acl_scope.isValidMailtoUrl(url);
    const scheme_len: usize = if (std.ascii.startsWithIgnoreCase(url, "https://")) 8 else if (std.ascii.startsWithIgnoreCase(url, "http://")) 7 else return false;
    return url.len > scheme_len and !hasControlChar(url) and std.mem.indexOfScalar(u8, url, '\\') == null;
}

/// Returns an owned absolute path for the ACL check and OS opener after resolving existing
/// symlink/reparse components. Relative paths are anchored to the current working directory.
/// This does not pin the target against subsequent filesystem changes by another process.
pub fn resolveOpenPathAlloc(io: Io, scratch: Allocator, style: path_mod.PathStyle, raw_path: []const u8) (Allocator.Error || error{InvalidValue})![]u8 {
    if (isUnsafeOpenPath(style, raw_path)) return error.InvalidValue;
    const normalized = try path_mod.normalizeWithStyle(scratch, style, raw_path);
    defer scratch.free(normalized);
    if (isUnsafeOpenPath(style, normalized)) return error.InvalidValue;

    const anchored = if (path_mod.isAbsoluteWithStyle(style, normalized)) null else blk: {
        const cwd = std.process.currentPathAlloc(io, scratch) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidValue,
        };
        defer scratch.free(cwd);
        break :blk try path_mod.joinWithStyle(scratch, style, &.{ cwd, normalized });
    };
    defer if (anchored) |owned| scratch.free(owned);
    const abs = anchored orelse normalized;
    if (isUnsafeOpenPath(style, abs)) return error.InvalidValue;

    const canonical = fs_scope.canonicalizeNormalizedAlloc(io, scratch, style, abs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidValue,
    };
    errdefer scratch.free(canonical);
    if (isUnsafeOpenPath(style, canonical)) return error.InvalidValue;
    return canonical;
}

/// Builds shell-handler argv without spawning a process; available on every host OS.
pub fn buildCommand(target_os: TargetOs, target: []const u8) BuildError!Command {
    if (target.len == 0 or isUncPath(target) or hasControlChar(target)) return error.InvalidTarget;
    var cmd: Command = .{};
    switch (target_os) {
        .linux => {
            if (target[0] == '-') return error.InvalidTarget;
            cmd.argv[0..2].* = .{ "xdg-open", target };
            cmd.len = 2;
        },
        .macos => {
            if (target[0] == '-') return error.InvalidTarget;
            cmd.argv[0..2].* = .{ "open", target };
            cmd.len = 2;
        },
        .windows => {
            if (target[0] == '/') return error.InvalidTarget;
            for (target) |c| {
                if (std.mem.indexOfScalar(u8, "&|<>^%!\"", c) != null) return error.InvalidTarget;
            }
            cmd.argv[0..5].* = .{ "cmd", "/c", "start", "", target };
            cmd.len = 5;
        },
    }
    return cmd;
}

/// OS opener bound to the caller's IO reactor.
pub const OsOpener = struct {
    /// Allocator used to collect standard-opener output.
    allocator: Allocator,
    /// IO reactor used to spawn the shell handler.
    io: Io,

    /// Creates a provider that launches the current platform's standard opener.
    pub fn init(allocator: Allocator, io: Io) OsOpener {
        return .{ .allocator = allocator, .io = io };
    }

    /// Returns a provider usable by `plugins.PluginState.Options.opener`.
    pub fn provider(self: *OsOpener) plugins.OpenerProvider {
        return .{ .ctx = self, .open = openCallback };
    }

    fn openCallback(ctx: ?*anyopaque, target: []const u8) void {
        const self: *OsOpener = @ptrCast(@alignCast(ctx.?));
        const os: TargetOs = switch (@import("builtin").os.tag) {
            .macos => .macos,
            .windows => .windows,
            else => .linux,
        };
        const command = buildCommand(os, target) catch return;
        const result = std.process.run(self.allocator, self.io, .{ .argv = command.slice() }) catch return;
        self.allocator.free(result.stdout);
        self.allocator.free(result.stderr);
    }
};

const OpenerTestSchema = rpc.Schema(.{ .opener = plugins.OpenerCommands });

const SpyOpener = struct {
    calls: usize = 0,
    last_buf: [512]u8 = undefined,
    last_len: usize = 0,

    fn provider(self: *SpyOpener) plugins.OpenerProvider {
        return .{ .ctx = self, .open = onOpen };
    }

    fn onOpen(ud: ?*anyopaque, target: []const u8) void {
        const self: *SpyOpener = @ptrCast(@alignCast(ud.?));
        self.calls += 1;
        const n = @min(target.len, self.last_buf.len);
        @memcpy(self.last_buf[0..n], target[0..n]);
        self.last_len = n;
    }

    fn lastTarget(self: *const SpyOpener) []const u8 {
        return self.last_buf[0..self.last_len];
    }
};

fn dispatchOpenerJson(
    handler: *rpc.Handler,
    scratch: Allocator,
    cmd: []const u8,
    args: anytype,
    want_http: u16,
    want_code: ?[]const u8,
) !void {
    const payload = try std.json.Stringify.valueAlloc(scratch, args, .{});
    defer scratch.free(payload);
    var ctx = rpc.Ctx.init(testing.io, scratch);
    ctx.origin = "tauri://localhost";
    var resp = handler.dispatch(testing.allocator, &ctx, cmd, payload);
    defer resp.deinit();
    try testing.expectEqual(want_http, resp.http_code);
    if (want_code) |code| {
        try testing.expectEqual(core.IpcStatus.err, resp.status);
        var buf: [96]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buf, "{{\"code\":\"{s}\"}}", .{code});
        try testing.expectEqualStrings(expected, resp.body.slice());
    } else {
        try testing.expectEqual(core.IpcStatus.ok, resp.status);
    }
}

test "isUncPath and hasUriScheme distinguish UNC/scheme prefixes from Windows drives" {
    const unc_cases = [_][]const u8{
        "\\\\host\\share",
        "\\\\?\\UNC\\host\\share",
        "\\\\.\\pipe\\x",
        "//host/share",
        "\\/host\\share",
        "/\\host\\share",
        "\\\\",
        "//",
    };
    for (unc_cases) |c| try testing.expect(isUncPath(c));

    const non_unc = [_][]const u8{ "", "/", "\\", "/tmp/a", "C:\\Users", "https://example.com", "a//b" };
    for (non_unc) |c| try testing.expect(!isUncPath(c));

    const scheme_cases = [_][]const u8{
        "http://example.com",
        "https://example.com",
        "http:",
        "https:",
        "file:///etc/passwd",
        "smb://evil/share",
        "javascript:alert(1)",
        "ms-msdt:/id",
        "mailto:user@example.com",
        "a+b.c-1:foo",
        "ab:",
    };
    for (scheme_cases) |c| try testing.expect(hasUriScheme(c));

    const non_scheme = [_][]const u8{
        "",
        "a:",
        "C:\\Users",
        "D:/foo",
        "c:rel",
        "/tmp/notes:2026.txt",
        "1a:foo",
        ":foo",
        "a_b:foo",
        "http",
        "foo/bar:baz",
    };
    for (non_scheme) |c| try testing.expect(!hasUriScheme(c));
}

test "portable opener argv and injection rejection" {
    // Windows accepts safe drive paths and URLs.
    const win_drive = try buildCommand(.windows, "C:\\Users\\app\\doc.pdf");
    try testing.expectEqual(@as(usize, 5), win_drive.len);
    try testing.expectEqualStrings("cmd", win_drive.slice()[0]);
    try testing.expectEqualStrings("/c", win_drive.slice()[1]);
    try testing.expectEqualStrings("start", win_drive.slice()[2]);
    try testing.expectEqualStrings("", win_drive.slice()[3]);
    try testing.expectEqualStrings("C:\\Users\\app\\doc.pdf", win_drive.slice()[4]);

    const win_url = try buildCommand(.windows, "https://example.test/");
    try testing.expectEqual(@as(usize, 5), win_url.len);
    try testing.expectEqualStrings("https://example.test/", win_url.slice()[4]);

    // Windows rejects slash-prefixed options (including with colons), UNC/device paths, empty, ctrl, cmd metachars.
    const win_rejected = [_][]const u8{
        "",
        "/D:C:\\Windows",
        "/WAIT:1",
        "/B:foo",
        "/D\\tmp",
        "\\\\host\\share\\a.exe",
        "\\\\?\\UNC\\host\\share",
        "\\\\.\\pipe\\x",
        "\\/host\\share",
        "//host/share",
        "/\\host\\share",
        "x\x00y",
        "a\rb",
        "a\nb",
        "a\x1fb",
        "a\x7fb",
        "https://x/?a&b",
        "a|b",
        "a<b",
        "a>b",
        "a^b",
        "C:\\bad%path",
        "a!b",
        "a\"b",
    };
    for (win_rejected) |bad| {
        try testing.expectError(error.InvalidTarget, buildCommand(.windows, bad));
    }

    // Linux & macOS accept safe paths/URLs and never emit `--`.
    const linux_url = try buildCommand(.linux, "https://example.test/a");
    try testing.expectEqual(@as(usize, 2), linux_url.len);
    try testing.expectEqualStrings("xdg-open", linux_url.slice()[0]);
    try testing.expectEqualStrings("https://example.test/a", linux_url.slice()[1]);

    const linux_colon = try buildCommand(.linux, "/tmp/notes:2026.txt");
    try testing.expectEqual(@as(usize, 2), linux_colon.len);
    try testing.expectEqualStrings("xdg-open", linux_colon.slice()[0]);
    try testing.expectEqualStrings("/tmp/notes:2026.txt", linux_colon.slice()[1]);

    const mac_space = try buildCommand(.macos, "/tmp/a b");
    try testing.expectEqual(@as(usize, 2), mac_space.len);
    try testing.expectEqualStrings("open", mac_space.slice()[0]);
    try testing.expectEqualStrings("/tmp/a b", mac_space.slice()[1]);

    const mac_url = try buildCommand(.macos, "https://example.test/a");
    try testing.expectEqual(@as(usize, 2), mac_url.len);
    try testing.expectEqualStrings("open", mac_url.slice()[0]);
    try testing.expectEqualStrings("https://example.test/a", mac_url.slice()[1]);

    // Linux & macOS reject leading `-` (even with `:`), UNC paths, empty, and control chars.
    const posix_rejected = [_][]const u8{
        "",
        "-a:foo",
        "--help",
        "--help:1",
        "-rf",
        "//host/share",
        "\\\\host\\share",
        "\\/host\\share",
        "/\\host\\share",
        "file\n://x",
        "x\x00y",
        "x\ry",
        "x\x7fy",
    };
    for (posix_rejected) |bad| {
        try testing.expectError(error.InvalidTarget, buildCommand(.linux, bad));
        try testing.expectError(error.InvalidTarget, buildCommand(.macos, bad));
    }
}

test "plugin:opener|open_url enforces ACL scopes, deny rules, and URL validation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var spy: SpyOpener = .{};
    var state = try plugins.PluginState.init(testing.allocator, testing.io, .{ .opener = spy.provider() });
    defer state.deinit();

    // 1. Scoped allow + deny.
    var scoped_policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "opener-url.json",
            .json =
            \\{"identifier":"opener-url","permissions":[
            \\  {"identifier":"opener:allow-open-url",
            \\   "allow":[{"url":"https://allowed.example/**"},{"url":"http://allowed.example/**"},{"url":"mailto:*@allowed.example"}],
            \\   "deny":[{"url":"https://allowed.example/admin/**"},{"url":"mailto:admin@allowed.example"}]}
            \\]}
            ,
        }},
    });
    defer scoped_policy.deinit();

    var bound = OpenerTestSchema.bind(.{ .opener = &state }).withAuthCtx(scoped_policy.context(), acl.Policy.authorizeCtx);
    var handler = bound.handler();

    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = "https://allowed.example/docs" }, 200, null);
    try testing.expectEqual(@as(usize, 1), spy.calls);
    try testing.expectEqualStrings("https://allowed.example/docs", spy.lastTarget());

    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = "http://allowed.example/info" }, 200, null);
    try testing.expectEqual(@as(usize, 2), spy.calls);
    try testing.expectEqualStrings("http://allowed.example/info", spy.lastTarget());

    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = "https://evil.example/x" }, 400, "OutOfScope");
    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = "https://allowed.example/admin/panel" }, 400, "OutOfScope");
    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = "mailto:admin@allowed.example" }, 400, "OutOfScope");
    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = "mailto:user@allowed.example.evil.test" }, 400, "OutOfScope");
    const allowed_mailto = "mailto:team@allowed.example?subject=Hi";
    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = allowed_mailto }, 200, null);
    try testing.expectEqualStrings(allowed_mailto, spy.lastTarget());
    try testing.expectEqual(@as(usize, 3), spy.calls);

    const invalid_urls = [_][]const u8{
        "javascript:alert(1)",
        "file:///etc/passwd",
        "https://",
        "http://",
        "mailto:",
        "mailto:team@allowed.example\\",
        "mailto:team@allowed.example\r\n",
        "mailto:team@allowed.example?cc=extra@evil.test",
        "https://allowed.example\r\n",
        "https://allowed.example\x00",
        "https://allowed.example\x7f",
    };
    for (invalid_urls) |bad| {
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_url", .{ .url = bad }, 400, "InvalidValue");
    }
    try testing.expectEqual(@as(usize, 3), spy.calls);

    // 2. Wildcard allow + deny blocks denied URLs without invoking provider.
    var wildcard_policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "opener-wild.json",
            .json =
            \\{"identifier":"opener-wild","permissions":[
            \\  {"identifier":"opener:allow-open-url",
            \\   "allow":[{"url":"https://*/**"}],
            \\   "deny":[{"url":"https://blocked.example/**"}]}
            \\]}
            ,
        }},
    });
    defer wildcard_policy.deinit();

    var wild_bound = OpenerTestSchema.bind(.{ .opener = &state }).withAuthCtx(wildcard_policy.context(), acl.Policy.authorizeCtx);
    var wild_handler = wild_bound.handler();
    try dispatchOpenerJson(&wild_handler, scratch, "plugin:opener|open_url", .{ .url = "https://partner.example/ok" }, 200, null);
    try testing.expectEqual(@as(usize, 4), spy.calls);
    try dispatchOpenerJson(&wild_handler, scratch, "plugin:opener|open_url", .{ .url = "https://blocked.example/secret" }, 400, "OutOfScope");
    try testing.expectEqual(@as(usize, 4), spy.calls);

    // 3. Unscoped grant permits mailto: with a non-empty body and fails on missing permission.
    var unscoped_policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "opener-mailto.json",
            .json = "{\"identifier\":\"unscoped\",\"permissions\":[\"opener:allow-open-url\"]}",
        }},
    });
    defer unscoped_policy.deinit();
    var unscoped_bound = OpenerTestSchema.bind(.{ .opener = &state }).withAuthCtx(unscoped_policy.context(), acl.Policy.authorizeCtx);
    var unscoped_handler = unscoped_bound.handler();
    try dispatchOpenerJson(&unscoped_handler, scratch, "plugin:opener|open_url", .{ .url = "mailto:team@example.com" }, 200, null);
    try testing.expectEqual(@as(usize, 5), spy.calls);

    var empty_policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "no-opener.json",
            .json = "{\"identifier\":\"none\",\"permissions\":[\"opener:default\"]}",
        }},
    });
    defer empty_policy.deinit();
    var denied_bound = OpenerTestSchema.bind(.{ .opener = &state }).withAuthCtx(empty_policy.context(), acl.Policy.authorizeCtx);
    var denied_handler = denied_bound.handler();
    try dispatchOpenerJson(&denied_handler, scratch, "plugin:opener|open_url", .{ .url = "https://allowed.example/docs" }, 403, "Forbidden");
    try testing.expectEqual(@as(usize, 5), spy.calls);
}

test "plugin:opener|open_path enforces normalization, UNC/scheme rejection, and ACL scopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var spy: SpyOpener = .{};
    var state = try plugins.PluginState.init(testing.allocator, testing.io, .{ .opener = spy.provider() });
    defer state.deinit();

    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "opener-path.json",
            .json =
            \\{"identifier":"opener-path","permissions":[
            \\  {"identifier":"opener:allow-open-path",
            \\   "allow":[{"path":"/app/**"},{"path":"C:/Users/app/**"}],
            \\   "deny":[{"path":"/app/secret/**"},{"path":"C:/Users/app/secret/**"}]}
            \\]}
            ,
        }},
    });
    defer policy.deinit();

    var bound = OpenerTestSchema.bind(.{ .opener = &state }).withAuthCtx(policy.context(), acl.Policy.authorizeCtx);
    var handler = bound.handler();

    if (path_mod.PathStyle.current() == .windows) {
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "C:\\Users\\app\\docs\\..\\note.txt" }, 200, null);
        try testing.expectEqual(@as(usize, 1), spy.calls);
        try testing.expectEqualStrings("C:\\Users\\app\\note.txt", spy.lastTarget());

        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "C:\\Users\\app\\..\\..\\Windows\\win.ini" }, 400, "OutOfScope");
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "C:\\Users\\app\\secret\\key.txt" }, 400, "OutOfScope");
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "/D:C:\\Windows" }, 400, "InvalidValue");
    } else {
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "/app/docs/./sub/../guide.txt" }, 200, null);
        try testing.expectEqual(@as(usize, 1), spy.calls);
        try testing.expectEqualStrings("/app/docs/guide.txt", spy.lastTarget());

        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "/app/docs/../../etc/passwd" }, 400, "OutOfScope");
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "/app/secret/key.txt" }, 400, "OutOfScope");
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "/D:C:\\Windows" }, 400, "OutOfScope");

        // On POSIX a drive-looking path is still relative and is scoped after anchoring to cwd.
        try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = "C:\\Users\\app\\note.txt" }, 400, "OutOfScope");
    }

    const calls_before_invalid = spy.calls;
    const invalid_paths = [_][]const u8{
        "",
        "-rf",
        "./-rf",
        "\\\\evil\\share\\x",
        "//evil/share/x",
        "\\/evil\\share",
        "/\\evil\\share",
        "file:///etc/passwd",
        "a/../file:///etc/passwd",
        "smb://evil/share",
        "./smb://evil/share",
        "ms-msdt:/id",
        "./ms-msdt:/id",
        "./javascript:alert(1)",
        "a/../javascript:alert(1)",
        "../secret.txt",
        "..\\secret.txt",
        "..",
        "foo/../..",
        "a\nb",
        "a\x00b",
        "a\x7fb",
    };
    const os_specific_invalid: []const []const u8 = if (path_mod.PathStyle.current() == .windows)
        &.{ "C:..\\secret.txt", "C:..", "a\\..\\C:..\\secret.txt", "./C:secret.txt" }
    else
        &.{ "./\\\\evil\\share", "a/../\\\\evil\\share" };

    var unscoped_bound = OpenerTestSchema.bind(.{ .opener = &state });
    var unscoped_handler = unscoped_bound.handler();
    for (&[_]*rpc.Handler{ &handler, &unscoped_handler }) |h_ptr| {
        for (invalid_paths) |bad| {
            try dispatchOpenerJson(h_ptr, scratch, "plugin:opener|open_path", .{ .path = bad }, 400, "InvalidValue");
        }
        for (os_specific_invalid) |bad| {
            try dispatchOpenerJson(h_ptr, scratch, "plugin:opener|open_path", .{ .path = bad }, 400, "InvalidValue");
        }
    }
    try testing.expectEqual(calls_before_invalid, spy.calls);

    // Host-independent post-normalization smuggling & Windows drive-relative checks for both OS styles.
    try testing.expect(isUnsafeOpenPath(.windows, "C:..\\secret.txt"));
    try testing.expect(isUnsafeOpenPath(.windows, "C:.."));
    try testing.expect(isUnsafeOpenPath(.windows, "C:rel"));
    try testing.expect(!isUnsafeOpenPath(.windows, "C:\\Users\\app\\note.txt"));
    try testing.expect(!isUnsafeOpenPath(.windows, "C:/Users/app/note.txt"));
    try testing.expect(isUnsafeOpenPath(.posix, try path_mod.normalizeWithStyle(scratch, .posix, "./\\\\evil\\share")));
    try testing.expect(isUnsafeOpenPath(.windows, try path_mod.normalizeWithStyle(scratch, .windows, "a\\..\\C:..\\secret.txt")));
    try testing.expect(isUnsafeOpenPath(.windows, try path_mod.normalizeWithStyle(scratch, .windows, "./C:secret.txt")));

    // Windows case-folded deny rule blocks case variants without invoking provider.
    policy.withPlatform(.windows);
    const case_variant = if (path_mod.PathStyle.current() == .windows) "C:\\Users\\app\\SECRET\\key.txt" else "/app/SECRET/key.txt";
    try dispatchOpenerJson(&handler, scratch, "plugin:opener|open_path", .{ .path = case_variant }, 400, "OutOfScope");
    try testing.expectEqual(calls_before_invalid, spy.calls);

    // Direct call with `testing.allocator` as `ctx.scratch` leaks 0 bytes.
    var direct_ctx = rpc.Ctx.init(testing.io, testing.allocator);
    direct_ctx.acl_scope_json = "[{\"allow\":[{\"path\":\"/app/**\"}]}]";
    if (path_mod.PathStyle.current() != .windows) {
        try plugins.OpenerCommands.open_path(&direct_ctx, &state, .{ .path = "/app/docs/./direct.txt" });
        try testing.expectEqual(calls_before_invalid + 1, spy.calls);
        try testing.expectEqualStrings("/app/docs/direct.txt", spy.lastTarget());
        try testing.expectError(error.OutOfScope, plugins.OpenerCommands.open_path(&direct_ctx, &state, .{ .path = "/app/docs/../../etc/passwd" }));
    }
}

test "opener resolves symlink components before applying ACL and refuses loops" {
    const alloc = testing.allocator;
    const io = testing.io;
    const style = path_mod.PathStyle.current();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "allowed", .default_dir);
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/note.txt", .data = "outside" });
    try tmp.dir.writeFile(io, .{ .sub_path = "allowed/ok.txt", .data = "inside" });
    tmp.dir.symLink(io, "../outside", "allowed/escape", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => if (style == .windows) return error.SkipZigTest else return err,
        else => return err,
    };
    try tmp.dir.symLink(io, "loop", "allowed/loop", .{});
    try tmp.dir.symLink(io, "ok.txt", "allowed/inside", .{});

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const escaped = try path_mod.joinWithStyle(alloc, style, &.{ root, "allowed/escape/note.txt" });
    defer alloc.free(escaped);
    const outside = try path_mod.joinWithStyle(alloc, style, &.{ root, "outside/note.txt" });
    defer alloc.free(outside);
    const canonical = try resolveOpenPathAlloc(io, alloc, style, escaped);
    defer alloc.free(canonical);
    try testing.expectEqualStrings(outside, canonical);

    const pattern = try path_mod.joinWithStyle(alloc, style, &.{ root, "allowed/**" });
    defer alloc.free(pattern);
    const scope = try std.json.Stringify.valueAlloc(alloc, .{.{ .allow = .{.{ .path = pattern }} }}, .{});
    defer alloc.free(scope);
    var ctx = rpc.Ctx.init(io, alloc);
    ctx.acl_scope_json = scope;
    try testing.expect(acl.scopeAllowsPath(&ctx, escaped));
    try testing.expect(!acl.scopeAllowsPath(&ctx, canonical));

    var spy: SpyOpener = .{};
    var state = try plugins.PluginState.init(alloc, io, .{ .opener = spy.provider() });
    defer state.deinit();
    try testing.expectError(error.OutOfScope, plugins.OpenerCommands.open_path(&ctx, &state, .{ .path = escaped }));
    const loop = try path_mod.joinWithStyle(alloc, style, &.{ root, "allowed/loop" });
    defer alloc.free(loop);
    try testing.expectError(error.InvalidValue, plugins.OpenerCommands.open_path(&ctx, &state, .{ .path = loop }));
    if (style == .posix) {
        try tmp.dir.symLink(io, "bad\nname", "allowed/unsafe", .{});
        const unsafe_target = try path_mod.joinWithStyle(alloc, style, &.{ root, "allowed/unsafe" });
        defer alloc.free(unsafe_target);
        try testing.expectError(error.InvalidValue, resolveOpenPathAlloc(io, alloc, style, unsafe_target));
    }
    try testing.expectEqual(@as(usize, 0), spy.calls);

    const inside = try path_mod.joinWithStyle(alloc, style, &.{ root, "allowed/inside" });
    defer alloc.free(inside);
    const ok = try path_mod.joinWithStyle(alloc, style, &.{ root, "allowed/ok.txt" });
    defer alloc.free(ok);
    try plugins.OpenerCommands.open_path(&ctx, &state, .{ .path = inside });
    try testing.expectEqual(@as(usize, 1), spy.calls);
    try testing.expectEqualStrings(ok, spy.lastTarget());
}
