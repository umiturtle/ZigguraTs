const std = @import("std");
const codec = @import("codec.zig");

test "narrow floating-point overflow is rejected and all allocations are reclaimed" {
    try std.testing.expectError(error.NonFiniteFloat, codec.decode(f16, std.testing.allocator, "1e100"));
    var decoded = try codec.decode(f16, std.testing.allocator, "1.5");
    defer decoded.deinit();
    try std.testing.expectEqual(@as(f16, 1.5), decoded.value);
}
