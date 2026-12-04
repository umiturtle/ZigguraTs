//! Pure-Zig system opener using the host shell's standard URL/path handler.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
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

/// Builds shell-handler argv without spawning a process; available on every host OS.
pub fn buildCommand(target_os: TargetOs, target: []const u8) BuildError!Command {
    if (target.len == 0) return error.InvalidTarget;
    for (target) |c| {
        if (c == 0 or c == '\r' or c == '\n' or c < 0x20 or c == 0x7f) return error.InvalidTarget;
        if (target_os == .windows and std.mem.indexOfScalar(u8, "&|<>^%!\"", c) != null) return error.InvalidTarget;
    }
    const is_url = std.mem.indexOfScalar(u8, target, ':') != null;
    if (target_os != .windows and target[0] == '-' and !is_url) return error.InvalidTarget;
    if (target_os == .windows and target[0] == '/' and !is_url) return error.InvalidTarget;
    var cmd: Command = .{};
    switch (target_os) {
        .linux => {
            cmd.argv[0..3].* = .{ "xdg-open", if (target[0] == '-' and is_url) "--" else target, "" };
            cmd.len = if (target[0] == '-' and is_url) 3 else 2;
            if (cmd.len == 3) cmd.argv[2] = target;
        },
        .macos => {
            cmd.argv[0] = "open";
            if (target[0] == '-' and is_url) {
                cmd.argv[1] = "--";
                cmd.argv[2] = target;
                cmd.len = 3;
            } else {
                cmd.argv[1] = target;
                cmd.len = 2;
            }
        },
        .windows => {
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

test "portable opener argv and injection rejection" {
    const linux = try buildCommand(.linux, "https://example.test/a");
    try testing.expectEqualStrings("xdg-open", linux.slice()[0]);
    try testing.expectEqualStrings("https://example.test/a", linux.slice()[1]);
    const mac = try buildCommand(.macos, "/tmp/a b");
    try testing.expectEqualStrings("open", mac.slice()[0]);
    try testing.expectEqualStrings("/tmp/a b", mac.slice()[1]);
    const win = try buildCommand(.windows, "https://example.test/");
    try testing.expectEqualStrings("cmd", win.slice()[0]);
    try testing.expectEqualStrings("start", win.slice()[2]);
    try testing.expectEqualStrings("https://example.test/", win.slice()[4]);
    try testing.expectError(error.InvalidTarget, buildCommand(.linux, ""));
    try testing.expectError(error.InvalidTarget, buildCommand(.macos, "-rf"));
    try testing.expectError(error.InvalidTarget, buildCommand(.linux, "file\n://x"));
    try testing.expectError(error.InvalidTarget, buildCommand(.windows, "https://x/?a&b"));
    try testing.expectError(error.InvalidTarget, buildCommand(.windows, "C:\\bad%path"));
    try testing.expectError(error.InvalidTarget, buildCommand(.windows, "x\x00y"));
    try testing.expectError(error.InvalidTarget, buildCommand(.windows, "/D\\tmp"));
}
