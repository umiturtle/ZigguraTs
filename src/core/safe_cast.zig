//! Checked numeric conversions with precise integer bounds.

const std = @import("std");
const testing = std.testing;

/// A float was non-finite, fractional, or outside the destination integer's range.
pub const CastError = error{ NotFinite, NotInteger, Overflow, Underflow };

/// Converts a finite, already integral number to `T` without rounding or saturation.
pub fn safeFloatToInt(comptime T: type, f: f64) CastError!T {
    if (!std.math.isFinite(f)) return error.NotFinite;
    if (@trunc(f) != f) return error.NotInteger;
    return castIntegralFloat(T, f);
}

/// Truncates a finite float toward zero, then checks that the resulting integer fits `T`.
pub fn safeFloatToIntTrunc(comptime T: type, f: f64) CastError!T {
    if (!std.math.isFinite(f)) return error.NotFinite;
    return castIntegralFloat(T, @trunc(f));
}

fn castIntegralFloat(comptime T: type, f: f64) CastError!T {
    const info = @typeInfo(T).int;
    if (info.bits == 0) {
        if (f < 0.0) return error.Underflow;
        if (f > 0.0) return error.Overflow;
        return 0;
    }
    const signed = info.signedness == .signed;
    const value_bits = info.bits - @intFromBool(signed);
    // maxInt(T) may round *up* to this boundary in f64 (e.g. i64 and u64).
    // Use the exclusive power of two instead; powers beyond f64's range bound all finite inputs.
    const upper: f64 = if (value_bits >= 1024) std.math.inf(f64) else @floatFromInt(@as(comptime_int, 1) << value_bits);
    if (f < (if (signed) -upper else 0.0)) return error.Underflow;
    if (f >= upper) return error.Overflow;
    return @intFromFloat(f);
}

/// Converts a runtime or comptime integer to `T`, distinguishing values above and below its range.
pub fn safeIntCast(comptime T: type, val: anytype) error{ Overflow, Underflow }!T {
    return std.math.cast(T, val) orelse if (val < 0) error.Underflow else error.Overflow;
}

test "exact cast rejects non-finite and fractional numbers" {
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |f| {
        try testing.expectError(error.NotFinite, safeFloatToInt(i64, f));
        try testing.expectError(error.NotFinite, safeFloatToIntTrunc(i64, f));
    }
    try testing.expectError(error.NotInteger, safeFloatToInt(u8, 0.5));
    try testing.expectError(error.NotInteger, safeFloatToInt(i32, -1.5));
    try testing.expectEqual(@as(u8, 0), try safeFloatToInt(u8, -0.0));
}

test "exact cast handles f64 rounding at the i64 and u64 boundaries" {
    try testing.expectError(error.Overflow, safeFloatToInt(i64, 9223372036854775808.0));
    try testing.expectError(error.Overflow, safeFloatToInt(u64, 18446744073709551616.0));
    try testing.expectError(error.Underflow, safeFloatToInt(i64, -0x1p63 - 2048.0));
    try testing.expectEqual(std.math.minInt(i64), try safeFloatToInt(i64, -0x1p63));
    try testing.expectEqual(@as(i64, 9223372036854774784), try safeFloatToInt(i64, 0x1p63 - 1024.0));
    try testing.expectEqual(@as(u64, 18446744073709549568), try safeFloatToInt(u64, 0x1p64 - 2048.0));
}

test "exact cast covers narrow, pointer-sized and zero-bit integers" {
    inline for (.{ u53, i53, i32, u8, usize, isize, i1 }) |T| {
        const info = @typeInfo(T).int;
        const value_bits = info.bits - @intFromBool(info.signedness == .signed);
        const upper: f64 = @floatFromInt(@as(comptime_int, 1) << value_bits);
        const lower: f64 = if (info.signedness == .signed) -upper else 0.0;
        try testing.expectEqual(std.math.minInt(T), try safeFloatToInt(T, lower));
        try testing.expectError(error.Overflow, safeFloatToInt(T, upper));
        if (value_bits <= 53) {
            try testing.expectEqual(std.math.maxInt(T), try safeFloatToInt(T, upper - 1.0));
            try testing.expectError(error.Underflow, safeFloatToInt(T, lower - 1.0));
        }
    }
    try testing.expectEqual(@as(u0, 0), try safeFloatToInt(u0, 0.0));
    try testing.expectError(error.Overflow, safeFloatToInt(u0, 1.0));
    try testing.expectError(error.Underflow, safeFloatToInt(u0, -1.0));
}

test "truncating cast checks the boundaries after truncation toward zero" {
    try testing.expectEqual(@as(u8, 255), try safeFloatToIntTrunc(u8, 255.9));
    try testing.expectEqual(@as(u8, 0), try safeFloatToIntTrunc(u8, -0.9));
    try testing.expectEqual(@as(i8, -128), try safeFloatToIntTrunc(i8, -128.9));
    try testing.expectError(error.Overflow, safeFloatToIntTrunc(u8, 256.0));
    try testing.expectError(error.Underflow, safeFloatToIntTrunc(u8, -1.0));
    try testing.expectError(error.Underflow, safeFloatToIntTrunc(i8, -129.0));
    try testing.expectEqual(@as(i95, 123), try safeFloatToIntTrunc(i95, 123.9));
    try testing.expectError(error.Overflow, safeFloatToIntTrunc(i95, 0x1p94));
}

test "integer casts preserve sign and report which bound was exceeded" {
    try testing.expectEqual(@as(u8, 255), try safeIntCast(u8, @as(u16, 255)));
    try testing.expectEqual(@as(i8, -128), try safeIntCast(i8, @as(i64, -128)));
    try testing.expectError(error.Underflow, safeIntCast(u8, @as(i8, -1)));
    try testing.expectError(error.Underflow, safeIntCast(i8, -129));
    try testing.expectError(error.Overflow, safeIntCast(i8, @as(u8, 128)));
    try testing.expectError(error.Overflow, safeIntCast(u64, 1 << 64));
    try testing.expectEqual(std.math.maxInt(u64), try safeIntCast(u64, std.math.maxInt(u64)));
}
