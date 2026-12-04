//! JSON decoder of the Web ⇔ Zig codec: the public `decode*` entry points, scalars, sequences,
//! `Bytes` and `OsPath`. Objects and `union(enum)` live in `codec_decode_object.zig`.
//!
//! Re-exported through `codec.zig`. Unescaped strings are borrowed from the input
//! (`.alloc_if_needed`), so a typical request decodes without a single heap allocation.

const std = @import("std");
const Allocator = std.mem.Allocator;

const naming = @import("naming.zig");
const scanner = @import("scanner.zig");
const types = @import("types.zig");
const codec_options = @import("codec_options.zig");
const codec_check = @import("codec_check.zig");
const codec_free = @import("codec_free.zig");
const codec_decode_object = @import("codec_decode_object.zig");

const Cursor = scanner.Cursor;
const DecodedString = scanner.DecodedString;
const StringDecodeMode = scanner.StringDecodeMode;
const DecodeError = codec_options.DecodeError;
const DecodeOptions = codec_options.DecodeOptions;
const Parsed = codec_options.Parsed;
const assertValidRpcType = codec_check.assertValidRpcType;
const hasCustomJsonHook = codec_check.hasCustomJsonHook;
const freeDecoded = codec_free.freeDecoded;
const isSliceInsideInput = codec_free.isSliceInsideInput;
const decodeStruct = codec_decode_object.decodeStruct;
const decodeUnion = codec_decode_object.decodeUnion;

/// Decodes `input` into `T` and returns it inside a `Parsed(T)`, an arena that owns every string.
/// Call `parsed.deinit()`; the value must not outlive it. This is the form to use for a request.
pub fn decode(comptime T: type, allocator: Allocator, input: []const u8) DecodeError!Parsed(T) {
    return decodeWithOptions(T, allocator, input, .{});
}

/// `decode` with explicit options.
pub fn decodeWithOptions(
    comptime T: type,
    allocator: Allocator,
    input: []const u8,
    options: DecodeOptions,
) DecodeError!Parsed(T) {
    comptime assertValidRpcType(T);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const val = try decodeLeakyWithOptions(T, arena.allocator(), input, options);
    return .{ .arena = arena, .value = val };
}

/// Decodes into `T` using `allocator` directly, without an arena. Every string in the result is a
/// separate allocation, so `T.deinit(allocator)` (or a manual walk) is required — prefer `decode`
/// unless you are decoding into an arena you already own.
pub fn decodeLeaky(comptime T: type, allocator: Allocator, input: []const u8) DecodeError!T {
    return decodeLeakyWithOptions(T, allocator, input, .{});
}

/// `decodeLeaky` with explicit options.
pub fn decodeLeakyWithOptions(
    comptime T: type,
    allocator: Allocator,
    input: []const u8,
    options: DecodeOptions,
) DecodeError!T {
    comptime assertValidRpcType(T);
    var cursor = Cursor{ .input = input };
    const result = try decodeValue(T, allocator, &cursor, options);
    errdefer freeDecoded(T, allocator, result, input);
    cursor.skipWhitespace();
    if (cursor.pos != cursor.input.len) return error.SyntaxError;
    return result;
}

// ============================================================================
// Internal Zero-Allocation JSON Decoder Implementation
// ============================================================================

/// Recursive decoder behind every public `decode*` function. `codec_decode_object.zig` calls back
/// into it for struct fields and union payloads; applications use `decode` / `decodeLeaky` instead.
pub fn decodeValue(
    comptime T: type,
    allocator: Allocator,
    cursor: *Cursor,
    options: DecodeOptions,
) DecodeError!T {
    switch (@typeInfo(T)) {
        .bool => return cursor.readBool(),
        .void, .null => {
            try cursor.readNull();
            return if (T == void) {} else null;
        },
        .int => return parseJsonInt(T, try cursor.readNumberToken()),
        .float => |float_info| {
            const tok = try cursor.readNumberToken();
            const f = std.fmt.parseFloat(f64, tok.slice) catch return error.InvalidNumber;
            if (!std.math.isFinite(f)) return error.NonFiniteFloat;
            if (float_info.bits == 32) {
                const f32_val: f32 = @floatCast(f);
                if (!std.math.isFinite(f32_val)) return error.NonFiniteFloat;
                return if (f32_val == 0.0) 0.0 else f32_val;
            }
            const cast_val: T = @floatCast(f);
            return if (cast_val == 0.0) 0.0 else cast_val;
        },
        .optional => |opt_info| {
            if (try cursor.peekKind() == .null) {
                cursor.pos += 4;
                if (cursor.pos > cursor.input.len or !std.mem.eql(u8, cursor.input[cursor.pos - 4 .. cursor.pos], "null")) {
                    cursor.pos -= 4;
                    try cursor.readNull();
                }
                return null;
            }
            return try decodeValue(opt_info.child, allocator, cursor, options);
        },
        .@"enum" => {
            const str_mode: StringDecodeMode = if (options.surrogate_policy == .replace_with_fffd) .lossy_utf8 else .strict_utf8;
            const decoded = try cursor.readString(allocator, .alloc_if_needed, str_mode);
            defer decoded.freeIfAllocated(allocator);
            return std.meta.stringToEnum(T, decoded.slice) orelse error.InvalidEnumTag;
        },
        .error_set => |err_info| {
            const str_mode: StringDecodeMode = if (options.surrogate_policy == .replace_with_fffd) .lossy_utf8 else .strict_utf8;
            const decoded = try cursor.readString(allocator, .alloc_if_needed, str_mode);
            defer decoded.freeIfAllocated(allocator);
            if (err_info) |errors| {
                inline for (errors) |e| {
                    if (std.mem.eql(u8, decoded.slice, e.name)) return @field(T, e.name);
                }
            }
            return error.InvalidEnumTag;
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .one => {
                const ptr = try allocator.create(ptr_info.child);
                errdefer allocator.destroy(ptr);
                ptr.* = try decodeValue(ptr_info.child, allocator, cursor, options);
                return ptr;
            },
            .slice => {
                if (ptr_info.child == u8) {
                    const str_mode: StringDecodeMode = if (options.surrogate_policy == .replace_with_fffd) .lossy_utf8 else .strict_utf8;
                    const alloc_mode: std.json.AllocWhen = if (ptr_info.attrs.@"const" and ptr_info.sentinel() == null)
                        options.allocate
                    else
                        .alloc_always;

                    const decoded = try cursor.readString(allocator, alloc_mode, str_mode);
                    if (ptr_info.sentinel()) |s| {
                        defer decoded.freeIfAllocated(allocator);
                        return try allocator.dupeSentinel(u8, decoded.slice, s);
                    }
                    if (!ptr_info.attrs.@"const") return @constCast(decoded.slice);
                    return decoded.slice;
                }
                return decodeSlice(T, ptr_info.child, allocator, cursor, options);
            },
            else => unreachable,
        },
        .array => |arr_info| return decodeFixedArray(arr_info.len, arr_info.child, allocator, cursor, options),
        .vector => |vec_info| return awaitVector(vec_info.len, vec_info.child, allocator, cursor, options),
        .@"struct" => |s_info| {
            if (comptime T == types.SafeInt) {
                const raw = try parseJsonInt(i64, try cursor.readNumberToken());
                return types.SafeInt.init(raw) catch error.Overflow;
            }
            if (comptime types.isHandleType(T)) {
                const raw = try parseJsonInt(u53, try cursor.readNumberToken());
                return T.fromU53(raw) catch error.InvalidHandle;
            }
            if (comptime types.isBigIntType(T)) {
                const decoded = try cursor.readString(allocator, .alloc_if_needed, .strict_utf8);
                defer decoded.freeIfAllocated(allocator);
                return T.parseDecimalSlice(decoded.slice) catch |err| switch (err) {
                    error.Overflow => error.Overflow,
                    error.InvalidNumber => error.InvalidNumber,
                };
            }
            if (comptime T == types.Bytes) return decodeBytes(allocator, cursor, options);
            if (comptime T == types.OsPath) return decodeOsPath(allocator, cursor, options);
            if (comptime T == types.RawJson) {
                cursor.skipWhitespace();
                const start_pos = cursor.pos;
                try cursor.skipValue(options.max_depth);
                const slice = cursor.input[start_pos..cursor.pos];
                return .{ .raw = if (options.allocate == .alloc_always) try allocator.dupe(u8, slice) else slice };
            }
            if (comptime types.isTaggedUnionWrapper(T)) {
                return T.init(try decodeUnion(T.InnerUnion, allocator, cursor, T.union_config, options));
            }
            if (comptime std.meta.hasFn(T, "decodeZtsJson")) {
                cursor.skipWhitespace();
                const start_pos = cursor.pos;
                try cursor.skipValue(options.max_depth);
                return T.decodeZtsJson(allocator, cursor.input[start_pos..cursor.pos]);
            }
            if (comptime std.meta.hasFn(T, "jsonParse")) {
                return decodeCustomJsonParse(T, allocator, cursor, options);
            }
            if (s_info.is_tuple) return decodeTuple(T, allocator, cursor, options);
            return decodeStruct(T, allocator, cursor, options, null);
        },
        .@"union" => {
            if (comptime types.isPatchType(T)) {
                if (try cursor.peekKind() == .null) {
                    try cursor.readNull();
                    return .null;
                }
                return .{ .value = try decodeValue(T.Child, allocator, cursor, options) };
            }
            if (comptime std.meta.hasFn(T, "jsonParse")) {
                return decodeCustomJsonParse(T, allocator, cursor, options);
            }
            return decodeUnion(T, allocator, cursor, types.resolveUnionConfig(T, options.default_union_style), options);
        },
        else => unreachable,
    }
}

fn awaitVector(
    comptime len: usize,
    comptime Child: type,
    allocator: Allocator,
    cursor: *Cursor,
    options: DecodeOptions,
) DecodeError!@Vector(len, Child) {
    const arr = try decodeFixedArray(len, Child, allocator, cursor, options);
    return arr;
}

fn pow2F64(comptime exp: comptime_int) f64 {
    if (exp >= 1024) return std.math.inf(f64);
    const biased: u64 = @intCast(exp + 1023);
    return @bitCast(biased << 52);
}

/// Parses a JSON number token into the integer type `T`. Float syntax (`1e3`, `2.0`) is accepted
/// only when the value is integral and inside `T`, checked against exact powers of two so the
/// 2^63 / 2^64 boundaries fail with `error.Overflow` instead of tripping `@intFromFloat`.
pub fn parseJsonInt(comptime T: type, tok: scanner.NumberToken) DecodeError!T {
    if (!tok.is_float_syntax) {
        return std.fmt.parseInt(T, tok.slice, 10) catch |err| switch (err) {
            error.Overflow => error.Overflow,
            error.InvalidCharacter => error.InvalidNumber,
        };
    }
    const f = std.fmt.parseFloat(f64, tok.slice) catch return error.InvalidNumber;
    if (!std.math.isFinite(f)) return error.NonFiniteFloat;
    if (@trunc(f) != f) return error.InvalidNumber;

    const info = @typeInfo(T).int;
    if (info.bits == 0) {
        if (f != 0.0) return error.Overflow;
        return 0;
    }
    // For any integer width >= 54 (e.g. i64, u64), `@floatFromInt(maxInt(T))` rounds UP in IEEE 754
    // f64 to 2^(bits-1) or 2^bits, so `f > @floatFromInt(maxInt(T))` misses the rounded boundary
    // (such as 9223372036854775808.0 for i64) and panics in `@intFromFloat`. Checking against the
    // exact power-of-two exclusive upper bound avoids rounding errors for every bit width.
    const min_inclusive: f64 = if (info.signedness == .signed) -comptime pow2F64(info.bits - 1) else 0.0;
    const max_exclusive: f64 = if (info.signedness == .signed) comptime pow2F64(info.bits - 1) else comptime pow2F64(info.bits);
    if (f < min_inclusive or f >= max_exclusive) {
        return error.Overflow;
    }
    return @intFromFloat(f);
}

fn decodeCustomJsonParse(
    comptime T: type,
    allocator: Allocator,
    cursor: *Cursor,
    options: DecodeOptions,
) DecodeError!T {
    const start_pos = cursor.pos;
    try cursor.skipValue(options.max_depth);
    const value_slice = cursor.input[start_pos..cursor.pos];

    var std_scanner = std.json.Scanner.initCompleteInput(allocator, value_slice);
    defer std_scanner.deinit();

    return T.jsonParse(allocator, &std_scanner, .{
        .allocate = options.allocate,
        .ignore_unknown_fields = options.ignore_unknown_fields,
        .max_value_len = value_slice.len + 64,
    }) catch |err| switch (@as(anyerror, err)) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError => error.SyntaxError,
        error.UnexpectedEndOfInput => error.UnexpectedEndOfInput,
        error.Overflow => error.Overflow,
        error.InvalidNumber => error.InvalidNumber,
        error.InvalidEnumTag => error.InvalidEnumTag,
        error.DuplicateField => error.DuplicateField,
        error.UnknownField => error.UnknownField,
        error.MissingField => error.MissingField,
        error.LengthMismatch => error.LengthMismatch,
        else => error.UnexpectedToken,
    };
}

fn decodeSlice(
    comptime SliceType: type,
    comptime Child: type,
    allocator: Allocator,
    cursor: *Cursor,
    options: DecodeOptions,
) DecodeError!SliceType {
    const kind = try cursor.peekKind();
    if (kind != .array_begin) return if (kind == .eof) error.UnexpectedEndOfInput else error.UnexpectedToken;
    try cursor.enterContainer(options.max_depth);
    defer cursor.leaveContainer();
    cursor.pos += 1;

    var list: std.ArrayList(Child) = .empty;
    errdefer {
        for (list.items) |elem| freeDecoded(Child, allocator, elem, cursor.input);
        list.deinit(allocator);
    }

    if (try cursor.peekKind() == .array_end) {
        cursor.pos += 1;
        return try list.toOwnedSlice(allocator);
    }

    while (true) {
        {
            const elem = try decodeValue(Child, allocator, cursor, options);
            errdefer freeDecoded(Child, allocator, elem, cursor.input);
            try list.append(allocator, elem);
        }

        cursor.skipWhitespace();
        if (cursor.pos >= cursor.input.len) return error.UnexpectedEndOfInput;
        switch (cursor.input[cursor.pos]) {
            ',' => cursor.pos += 1,
            ']' => {
                cursor.pos += 1;
                return try list.toOwnedSlice(allocator);
            },
            else => return error.SyntaxError,
        }
    }
}

fn decodeFixedArray(
    comptime len: usize,
    comptime Child: type,
    allocator: Allocator,
    cursor: *Cursor,
    options: DecodeOptions,
) DecodeError![len]Child {
    const kind = try cursor.peekKind();
    if (kind != .array_begin) return if (kind == .eof) error.UnexpectedEndOfInput else error.UnexpectedToken;
    try cursor.enterContainer(options.max_depth);
    defer cursor.leaveContainer();
    cursor.pos += 1;

    var result: [len]Child = undefined;
    if (len == 0) {
        if (try cursor.peekKind() != .array_end) return error.LengthMismatch;
        cursor.pos += 1;
        return result;
    }
    if (try cursor.peekKind() == .array_end) return error.LengthMismatch;

    var initialized_count: usize = 0;
    errdefer for (0..initialized_count) |idx| freeDecoded(Child, allocator, result[idx], cursor.input);

    for (0..len) |i| {
        if (i > 0) {
            cursor.skipWhitespace();
            if (cursor.pos >= cursor.input.len) return error.UnexpectedEndOfInput;
            if (cursor.input[cursor.pos] == ']') return error.LengthMismatch;
            if (cursor.input[cursor.pos] != ',') return error.SyntaxError;
            cursor.pos += 1;
        }
        result[i] = try decodeValue(Child, allocator, cursor, options);
        initialized_count = i + 1;
    }

    cursor.skipWhitespace();
    if (cursor.pos >= cursor.input.len) return error.UnexpectedEndOfInput;
    if (cursor.input[cursor.pos] == ',') return error.LengthMismatch;
    if (cursor.input[cursor.pos] != ']') return error.SyntaxError;
    cursor.pos += 1;
    return result;
}

fn decodeTuple(
    comptime TupleType: type,
    allocator: Allocator,
    cursor: *Cursor,
    options: DecodeOptions,
) DecodeError!TupleType {
    const s_info = @typeInfo(TupleType).@"struct";
    const kind = try cursor.peekKind();
    if (kind != .array_begin) return if (kind == .eof) error.UnexpectedEndOfInput else error.UnexpectedToken;
    try cursor.enterContainer(options.max_depth);
    defer cursor.leaveContainer();
    cursor.pos += 1;

    var result: TupleType = undefined;
    if (s_info.field_types.len == 0) {
        if (try cursor.peekKind() != .array_end) return error.LengthMismatch;
        cursor.pos += 1;
        return result;
    }
    if (try cursor.peekKind() == .array_end) return error.LengthMismatch;

    var fields_done: [s_info.field_types.len]bool = @splat(false);
    errdefer inline for (s_info.field_names, s_info.field_types, 0..) |f_name, FType, idx| {
        if (fields_done[idx]) freeDecoded(FType, allocator, @field(result, f_name), cursor.input);
    };

    inline for (s_info.field_names, s_info.field_types, 0..) |f_name, FType, i| {
        if (i > 0) {
            cursor.skipWhitespace();
            if (cursor.pos >= cursor.input.len) return error.UnexpectedEndOfInput;
            if (cursor.input[cursor.pos] == ']') return error.LengthMismatch;
            if (cursor.input[cursor.pos] != ',') return error.SyntaxError;
            cursor.pos += 1;
        }
        @field(result, f_name) = try decodeValue(FType, allocator, cursor, options);
        fields_done[i] = true;
    }

    cursor.skipWhitespace();
    if (cursor.pos >= cursor.input.len) return error.UnexpectedEndOfInput;
    if (cursor.input[cursor.pos] == ',') return error.LengthMismatch;
    if (cursor.input[cursor.pos] != ']') return error.SyntaxError;
    cursor.pos += 1;
    return result;
}

fn decodeBytes(allocator: Allocator, cursor: *Cursor, options: DecodeOptions) DecodeError!types.Bytes {
    return switch (try cursor.peekKind()) {
        .string => blk: {
            const str_tok = try cursor.readString(allocator, .alloc_if_needed, .strict_utf8);
            defer str_tok.freeIfAllocated(allocator);
            break :blk types.Bytes.decodeBase64Alloc(allocator, str_tok.slice) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidBase64,
            };
        },
        .array_begin => types.Bytes.init(try decodeSlice([]const u8, u8, allocator, cursor, options)),
        .eof => error.UnexpectedEndOfInput,
        else => error.UnexpectedToken,
    };
}

fn decodeOsPath(allocator: Allocator, cursor: *Cursor, options: DecodeOptions) DecodeError!types.OsPath {
    switch (try cursor.peekKind()) {
        .string => {
            const decoded = try cursor.readString(allocator, options.allocate, .wtf8);
            if (!decoded.had_wtf8_surrogate) return .{ .raw = decoded.slice, .display = decoded.slice };
            errdefer decoded.freeIfAllocated(allocator);
            return .{ .raw = decoded.slice, .display = try types.allocLossyUtf8(allocator, decoded.slice) };
        },
        .object_begin => {
            var obj = try cursor.beginObject(options.max_depth);
            defer cursor.leaveContainer();

            var display_tok: ?DecodedString = null;
            errdefer if (display_tok) |dt| dt.freeIfAllocated(allocator);
            var raw_token_opt: ?[]const u8 = null;
            errdefer if (raw_token_opt) |rt| if (!isSliceInsideInput(rt, cursor.input)) allocator.free(rt);
            var seen_display = false;
            var seen_raw_token = false;

            while (try obj.nextKey(allocator)) |key_tok| {
                defer key_tok.freeIfAllocated(allocator);

                if (std.mem.eql(u8, key_tok.slice, "display")) {
                    if (seen_display and options.duplicate_field_behavior == .@"error") return error.DuplicateField;
                    seen_display = true;
                    const d_tok = try cursor.readString(allocator, options.allocate, .strict_utf8);
                    if (display_tok == null) {
                        display_tok = d_tok;
                    } else if (options.duplicate_field_behavior == .use_last) {
                        display_tok.?.freeIfAllocated(allocator);
                        display_tok = d_tok;
                    } else d_tok.freeIfAllocated(allocator);
                } else if (std.mem.eql(u8, key_tok.slice, "rawToken") or std.mem.eql(u8, key_tok.slice, "raw_token")) {
                    if (seen_raw_token and options.duplicate_field_behavior == .@"error") return error.DuplicateField;
                    seen_raw_token = true;
                    if (try cursor.peekKind() == .null) {
                        try cursor.readNull();
                        if (raw_token_opt) |rt| if (options.duplicate_field_behavior == .use_last) {
                            if (!isSliceInsideInput(rt, cursor.input)) allocator.free(rt);
                            raw_token_opt = null;
                        };
                    } else {
                        const tok_str = try cursor.readString(allocator, .alloc_if_needed, .strict_utf8);
                        defer tok_str.freeIfAllocated(allocator);
                        const decoded_raw = (types.Bytes.decodeBase64Alloc(allocator, tok_str.slice) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return error.InvalidBase64,
                        }).data;
                        if (raw_token_opt == null) {
                            raw_token_opt = decoded_raw;
                        } else if (options.duplicate_field_behavior == .use_last) {
                            if (!isSliceInsideInput(raw_token_opt.?, cursor.input)) allocator.free(raw_token_opt.?);
                            raw_token_opt = decoded_raw;
                        } else allocator.free(decoded_raw);
                    }
                } else if (options.ignore_unknown_fields) {
                    try cursor.skipValue(options.max_depth);
                } else return error.UnknownField;
            }

            const final_display = display_tok orelse return error.MissingField;
            return .{
                .raw = raw_token_opt orelse final_display.slice,
                .display = final_display.slice,
            };
        },
        .eof => return error.UnexpectedEndOfInput,
        else => return error.UnexpectedToken,
    }
}
