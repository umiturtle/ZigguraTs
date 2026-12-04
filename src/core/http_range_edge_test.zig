const std = @import("std");
const range = @import("http_range.zig");

test "reversed ranges are ignored while out-of-bounds ranges remain unsatisfiable" {
    const allocator = std.testing.allocator;
    const reversed = try allocator.dupe(u8, "bytes=9-2");
    defer allocator.free(reversed);
    try std.testing.expect(range.evaluate(reversed, 10) == .ignore);
    try std.testing.expect(range.evaluate("bytes=10-12", 10) == .unsatisfiable);
    try std.testing.expect(range.evaluate("bytes=18446744073709551615-", 10) == .unsatisfiable);
    try std.testing.expect(range.evaluate("bytes=0-18446744073709551615", 10) == .partial);
    try std.testing.expect(range.evaluate("bytes=18446744073709551616-", 10) == .ignore);
}
