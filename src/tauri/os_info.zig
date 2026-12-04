//! Opt-in host process and locale information for Tauri's OS and process plugins.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Returns the current process identifier without depending on libc.
pub fn pid() u32 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .windows => win32.GetCurrentProcessId(),
        .macos => macosPid(),
        else => 0,
    };
}

const win32 = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
} else struct {};

fn macosPid() u32 {
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> u32),
            : [number] "{rax}" (0x2000000 | 20),
            : .{ .rcx = true, .r11 = true, .memory = true }),
        .aarch64 => asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> u32),
            : [number] "{x16}" (0x2000000 | 20),
            : .{ .memory = true }),
        else => 0,
    };
}

/// Converts an environment locale spelling such as `ja_JP.UTF-8` to `ja-JP`.
pub fn normalizeLocale(allocator: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    if (raw.len == 0) return null;
    const stop = std.mem.indexOfAny(u8, raw, ".@") orelse raw.len;
    const base = raw[0..stop];
    if (base.len == 0 or std.ascii.eqlIgnoreCase(base, "C") or std.ascii.eqlIgnoreCase(base, "POSIX")) return try allocator.dupe(u8, "en-US");
    const out = try allocator.dupe(u8, base);
    const separator = std.mem.indexOfAny(u8, out, "_-");
    for (out, 0..) |*c, i| {
        if (c.* == '_') c.* = '-';
        if (separator) |split| {
            if (i < split) c.* = std.ascii.toLower(c.*) else if (i > split and i <= split + 2) c.* = std.ascii.toUpper(c.*);
        } else c.* = std.ascii.toLower(c.*);
    }
    return out;
}

/// Reads and normalizes LC_ALL, LC_MESSAGES, or LANG from the inherited process environment.
pub fn localeAlloc(allocator: Allocator, io: Io) Allocator.Error!?[]u8 {
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd", "/c", "set" } else &.{"env"};
    const result = std.process.run(allocator, io, .{ .argv = argv, .stdout_limit = .limited(1024 * 1024), .stderr_limit = .limited(4096) }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const names = [_][]const u8{ "LC_ALL=", "LC_MESSAGES=", "LANG=" };
    for (names) |name| {
        var entries = std.mem.splitScalar(u8, result.stdout, '\n');
        while (entries.next()) |entry| if (std.mem.startsWith(u8, entry, name)) {
            const raw = std.mem.trimEnd(u8, entry[name.len..], "\r");
            return normalizeLocale(allocator, raw);
        };
    }
    return null;
}

/// Reads a kernel or platform version using Zig syscalls or the host version command.
pub fn versionAlloc(allocator: Allocator, io: Io) Allocator.Error!?[]u8 {
    if (builtin.os.tag == .linux) {
        var uts: std.os.linux.utsname = undefined;
        if (std.os.linux.uname(&uts) != 0) return null;
        const release = std.mem.sliceTo(&uts.release, 0);
        if (release.len == 0) return null;
        const value = try allocator.dupe(u8, release);
        return value;
    }
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "sw_vers", "-productVersion" },
        .windows => &.{ "cmd", "/c", "ver" },
        else => return null,
    };
    const result = std.process.run(allocator, io, .{ .argv = argv, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const version = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (version.len == 0) return null;
    return try allocator.dupe(u8, version);
}

test "locale normalization strips encoding and normalizes region separators" {
    const alloc = testing.allocator;
    const a = (try normalizeLocale(alloc, "ja_JP.UTF-8")).?;
    defer alloc.free(a);
    try testing.expectEqualStrings("ja-JP", a);
    const b = (try normalizeLocale(alloc, "en_US@euro")).?;
    defer alloc.free(b);
    try testing.expectEqualStrings("en-US", b);
    const c = (try normalizeLocale(alloc, "C")).?;
    defer alloc.free(c);
    try testing.expectEqualStrings("en-US", c);
}

test "live host process identifier and kernel version are available on Linux" {
    if (builtin.os.tag == .linux) {
        try testing.expect(pid() != 0);
        const version = (try versionAlloc(testing.allocator, testing.io)).?;
        defer testing.allocator.free(version);
        try testing.expect(version.len != 0);
        if (try localeAlloc(testing.allocator, testing.io)) |locale| {
            defer testing.allocator.free(locale);
            try testing.expect(locale.len != 0);
        }
    }
}
