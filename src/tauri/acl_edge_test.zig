const std = @import("std");
const acl = @import("acl.zig");

test "local origin matching rejects hostile authority suffixes" {
    try std.testing.expect(acl.isLocalOrigin("tauri://localhost"));
    try std.testing.expect(acl.isLocalOrigin("HTTP://TAURI.LOCALHOST:1420/path"));
    try std.testing.expect(!acl.isLocalOrigin("http://tauri.localhost.evil.example"));
    try std.testing.expect(!acl.isLocalOrigin("tauri://localhost.evil"));
    try std.testing.expect(!acl.isLocalOrigin("asset://localhost.evil"));
}

test "a deny in a later capability overrides an earlier grant in diagnostics" {
    var policy = try acl.Policy.init(std.testing.allocator, .{
        .files = &.{.{ .file_name = "precedence.json", .json =
        \\[
        \\  {"identifier":"grant","permissions":["fs:allow-read-text-file"]},
        \\  {"identifier":"deny","permissions":["fs:deny-read-text-file"]}
        \\]
        }},
    });
    defer policy.deinit();
    try std.testing.expect(!policy.allows("plugin:fs|read_text_file", "main", "tauri://localhost"));
    try std.testing.expect(policy.grantingCapability("plugin:fs|read_text_file", "main", "tauri://localhost") == null);
}

test "glob matcher bounds adversarial backtracking and releases generated inputs" {
    const allocator = std.testing.allocator;
    const pattern = try allocator.alloc(u8, 258);
    defer allocator.free(pattern);
    pattern[0] = '*';
    @memset(pattern[1..257], 'a');
    pattern[257] = 'b';
    const text = try allocator.alloc(u8, 20_000);
    defer allocator.free(text);
    @memset(text, 'a');
    try std.testing.expect(!acl.globMatch(pattern, text));
}
