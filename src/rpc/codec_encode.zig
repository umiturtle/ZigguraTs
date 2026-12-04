//! JSON encoder of the Web ⇔ Zig codec: the public `encode*` entry points and the recursive writer.
//!
//! Re-exported through `codec.zig`. Strings go through `core.html_escape`, so the same encoder
//! produces payloads that are safe to inline into a `<script>` when `html_safe` is set.

const std = @import("std");
const Allocator = std.mem.Allocator;

const core = @import("zts_foundation");
const html_escape = core.html_escape;
const naming = @import("naming.zig");
const types = @import("types.zig");
const codec_options = @import("codec_options.zig");
const codec_check = @import("codec_check.zig");

const EncodeError = codec_options.EncodeError;
const EncodeOptions = codec_options.EncodeOptions;
const assertValidRpcType = codec_check.assertValidRpcType;
const hasCustomJsonHook = codec_check.hasCustomJsonHook;

// ============================================================================
// Public Encode & Decode APIs
// ============================================================================

/// Encodes `value` as JSON into `writer`, using the default `EncodeOptions`.
pub fn encode(writer: *std.Io.Writer, value: anytype) EncodeError!void {
    return encodeWithOptions(writer, value, .{});
}

/// Same as `encode`, with explicit options. Validates the type at compile time.
pub fn encodeWithOptions(writer: *std.Io.Writer, value: anytype, options: EncodeOptions) EncodeError!void {
    comptime assertValidRpcType(@TypeOf(value));
    try encodeValue(writer, value, options);
}

/// Encodes `value` into a freshly allocated slice — the caller owns it and must free it with the
/// same allocator. Convenient for tests and for `completeRequest()` bodies.
pub fn encodeAlloc(allocator: Allocator, value: anytype) EncodeError![]u8 {
    return encodeAllocWithOptions(allocator, value, .{});
}

/// `encodeAlloc` with explicit options.
pub fn encodeAllocWithOptions(allocator: Allocator, value: anytype, options: EncodeOptions) EncodeError![]u8 {
    comptime assertValidRpcType(@TypeOf(value));
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    encodeValue(&aw.writer, value, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return aw.toOwnedSlice();
}

// ============================================================================
// Internal JSON Encoder Implementation
// ============================================================================

fn encodeValue(writer: *std.Io.Writer, value: anytype, options: EncodeOptions) EncodeError!void {
    const T = @TypeOf(value);

    switch (@typeInfo(T)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .null, .void => try writer.writeAll("null"),
        .int => try writer.print("{d}", .{value}),
        .comptime_int => {
            if (value < types.min_safe_int or value > types.max_safe_int) {
                @compileError("zts_rpc: comptime_int exceeds IEEE 754 53-bit safe integer range");
            }
            try writer.print("{d}", .{@as(i64, value)});
        },
        .float, .comptime_float => {
            const f: f64 = @floatCast(value);
            if (!std.math.isFinite(f)) return error.NonFiniteFloat;
            try writer.print("{d}", .{if (f == 0.0) @as(f64, 0.0) else f});
        },
        .optional => if (value) |payload| try encodeValue(writer, payload, options) else try writer.writeAll("null"),
        .@"enum" => |enum_info| {
            if (enum_info.mode == .nonexhaustive) {
                inline for (enum_info.field_names) |f_name| {
                    if (value == @field(T, f_name)) {
                        try html_escape.writeJsonString(writer, f_name, options.html_safe);
                        return;
                    }
                }
                return error.InvalidEnumTag;
            }
            try html_escape.writeJsonString(writer, @tagName(value), options.html_safe);
        },
        .enum_literal => try html_escape.writeJsonString(writer, @tagName(value), options.html_safe),
        .error_set => try html_escape.writeJsonString(writer, @errorName(value), options.html_safe),
        .pointer => |ptr_info| switch (ptr_info.size) {
            .one => switch (@typeInfo(ptr_info.child)) {
                .array => |arr_info| if (arr_info.child == u8) {
                    const slice: []const u8 = value[0..];
                    if (!std.unicode.utf8ValidateSlice(slice)) return error.InvalidUtf8;
                    try html_escape.writeJsonString(writer, slice, options.html_safe);
                } else try encodeSlice(writer, value[0..], options),
                else => try encodeValue(writer, value.*, options),
            },
            .slice => if (ptr_info.child == u8) {
                if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
                try html_escape.writeJsonString(writer, value, options.html_safe);
            } else try encodeSlice(writer, value, options),
            else => unreachable,
        },
        .array => try encodeSlice(writer, value[0..], options),
        .vector => |vec_info| {
            const arr: [vec_info.len]vec_info.child = value;
            try encodeSlice(writer, arr[0..], options);
        },
        .@"struct" => |s_info| {
            if (comptime T == types.SafeInt) {
                if (value.value < types.min_safe_int or value.value > types.max_safe_int) return error.Overflow;
                try writer.print("{d}", .{value.value});
                return;
            }
            if (comptime types.isHandleType(T)) {
                try writer.print("{d}", .{value.toU53()});
                return;
            }
            if (comptime types.isBigIntType(T)) {
                try writer.print("\"{d}\"", .{value.get()});
                return;
            }
            if (comptime T == types.Bytes) {
                switch (options.bytes_format) {
                    .base64 => {
                        try writer.writeByte('"');
                        try value.writeBase64(writer);
                        try writer.writeByte('"');
                    },
                    .array => try encodeSlice(writer, value.data, options),
                }
                return;
            }
            if (comptime T == types.OsPath) {
                try encodeOsPath(writer, value, options.html_safe);
                return;
            }
            if (comptime T == types.RawJson) {
                try writer.writeAll(if (value.raw.len == 0) "null" else value.raw);
                return;
            }
            if (comptime types.isTaggedUnionWrapper(T)) {
                try encodeUnion(writer, T.InnerUnion, value.value, T.union_config, options);
                return;
            }
            if (comptime std.meta.hasFn(T, "writeJson")) {
                try value.writeJson(writer);
                return;
            }
            if (comptime std.meta.hasFn(T, "jsonStringify")) {
                var jw: std.json.Stringify = .{ .writer = writer };
                value.jsonStringify(&jw) catch return error.WriteFailed;
                return;
            }
            if (s_info.is_tuple) {
                try writer.writeByte('[');
                inline for (s_info.field_names, 0..) |f_name, i| {
                    if (i > 0) try writer.writeByte(',');
                    try encodeValue(writer, @field(value, f_name), options);
                }
                try writer.writeByte(']');
                return;
            }
            try writer.writeByte('{');
            _ = try encodeStructFields(writer, T, value, options, false);
            try writer.writeByte('}');
        },
        .@"union" => {
            if (comptime types.isPatchType(T)) {
                switch (value) {
                    .unchanged, .null => try writer.writeAll("null"),
                    .value => |v| try encodeValue(writer, v, options),
                }
                return;
            }
            if (comptime std.meta.hasFn(T, "jsonStringify")) {
                var jw: std.json.Stringify = .{ .writer = writer };
                value.jsonStringify(&jw) catch return error.WriteFailed;
                return;
            }
            try encodeUnion(writer, T, value, types.resolveUnionConfig(T, options.default_union_style), options);
        },
        else => unreachable,
    }
}

fn encodeSlice(writer: *std.Io.Writer, slice: anytype, options: EncodeOptions) EncodeError!void {
    try writer.writeByte('[');
    for (slice, 0..) |item, i| {
        if (i > 0) try writer.writeByte(',');
        try encodeValue(writer, item, options);
    }
    try writer.writeByte(']');
}

fn encodeStructFields(
    writer: *std.Io.Writer,
    comptime S: type,
    value: S,
    options: EncodeOptions,
    already_wrote_field: bool,
) EncodeError!bool {
    var wrote_any = already_wrote_field;
    const s_info = @typeInfo(S).@"struct";

    inline for (s_info.field_names, s_info.field_types) |f_name, FType| {
        if (comptime FType == void) continue;
        const field_val = @field(value, f_name);
        const wire_key = comptime naming.snakeToCamel(f_name);

        if (comptime types.isPatchType(FType)) {
            switch (field_val) {
                .unchanged => {},
                .null => {
                    if (wrote_any) try writer.writeByte(',');
                    try html_escape.writeJsonString(writer, wire_key, options.html_safe);
                    try writer.writeAll(":null");
                    wrote_any = true;
                },
                .value => |v| {
                    if (wrote_any) try writer.writeByte(',');
                    try html_escape.writeJsonString(writer, wire_key, options.html_safe);
                    try writer.writeByte(':');
                    try encodeValue(writer, v, options);
                    wrote_any = true;
                },
            }
        } else if (comptime @typeInfo(FType) == .optional) {
            if (field_val != null or options.emit_null_optional_fields) {
                if (wrote_any) try writer.writeByte(',');
                try html_escape.writeJsonString(writer, wire_key, options.html_safe);
                try writer.writeByte(':');
                try encodeValue(writer, field_val, options);
                wrote_any = true;
            }
        } else {
            if (wrote_any) try writer.writeByte(',');
            try html_escape.writeJsonString(writer, wire_key, options.html_safe);
            try writer.writeByte(':');
            try encodeValue(writer, field_val, options);
            wrote_any = true;
        }
    }
    return wrote_any;
}

fn encodeUnion(
    writer: *std.Io.Writer,
    comptime U: type,
    value: U,
    cfg: types.UnionConfig,
    options: EncodeOptions,
) EncodeError!void {
    const u_info = @typeInfo(U).@"union";
    const TagType = u_info.tag_type.?;
    const active_tag: TagType = value;

    inline for (u_info.field_names, u_info.field_types) |variant_name, PayloadType| {
        if (active_tag == @field(TagType, variant_name)) {
            const payload = @field(value, variant_name);
            switch (cfg.style) {
                .internal => {
                    try writer.writeByte('{');
                    try html_escape.writeJsonString(writer, cfg.tag_field, options.html_safe);
                    try writer.writeByte(':');
                    try html_escape.writeJsonString(writer, variant_name, options.html_safe);
                    if (PayloadType != void) {
                        if (@typeInfo(PayloadType) == .@"struct" and !@typeInfo(PayloadType).@"struct".is_tuple and
                            !types.isBigIntType(PayloadType) and PayloadType != types.SafeInt and
                            PayloadType != types.Bytes and PayloadType != types.OsPath and
                            !types.isHandleType(PayloadType) and !types.isTaggedUnionWrapper(PayloadType) and
                            !hasCustomJsonHook(PayloadType))
                        {
                            _ = try encodeStructFields(writer, PayloadType, payload, options, true);
                        } else {
                            try writer.writeByte(',');
                            try html_escape.writeJsonString(writer, cfg.content_field, options.html_safe);
                            try writer.writeByte(':');
                            try encodeValue(writer, payload, options);
                        }
                    }
                    try writer.writeByte('}');
                },
                .adjacent => {
                    try writer.writeByte('{');
                    try html_escape.writeJsonString(writer, cfg.tag_field, options.html_safe);
                    try writer.writeByte(':');
                    try html_escape.writeJsonString(writer, variant_name, options.html_safe);
                    if (PayloadType != void) {
                        try writer.writeByte(',');
                        try html_escape.writeJsonString(writer, cfg.content_field, options.html_safe);
                        try writer.writeByte(':');
                        try encodeValue(writer, payload, options);
                    }
                    try writer.writeByte('}');
                },
                .external => {
                    if (PayloadType == void) {
                        try html_escape.writeJsonString(writer, variant_name, options.html_safe);
                    } else {
                        try writer.writeByte('{');
                        try html_escape.writeJsonString(writer, variant_name, options.html_safe);
                        try writer.writeByte(':');
                        try encodeValue(writer, payload, options);
                        try writer.writeByte('}');
                    }
                },
                .untagged => try encodeValue(writer, payload, options),
            }
            return;
        }
    }
    unreachable;
}

fn encodeOsPath(writer: *std.Io.Writer, path: types.OsPath, html_safe: bool) EncodeError!void {
    if (std.unicode.utf8ValidateSlice(path.raw)) {
        try html_escape.writeJsonString(writer, path.raw, html_safe);
        return;
    }
    try writer.writeAll("{\"display\":");
    if (path.display.len > 0 and std.unicode.utf8ValidateSlice(path.display)) {
        try html_escape.writeJsonString(writer, path.display, html_safe);
    } else {
        try writeLossyJsonString(writer, path.raw, html_safe);
    }
    try writer.writeAll(",\"rawToken\":\"");
    try types.Bytes.init(path.raw).writeBase64(writer);
    try writer.writeAll("\"}");
}

fn writeLossyJsonString(writer: *std.Io.Writer, raw_bytes: []const u8, html_safe: bool) EncodeError!void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < raw_bytes.len) {
        const b = raw_bytes[i];
        if (b < 0x80) {
            switch (b) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                '<' => if (html_safe) try writer.writeAll("\\u003c") else try writer.writeByte('<'),
                '>' => if (html_safe) try writer.writeAll("\\u003e") else try writer.writeByte('>'),
                '&' => if (html_safe) try writer.writeAll("\\u0026") else try writer.writeByte('&'),
                0x00...0x07, 0x0B, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{b}),
                else => try writer.writeByte(b),
            }
            i += 1;
            continue;
        }
        if (types.wtf8DecodeSurrogatePrefix(raw_bytes[i..])) |_| {
            try writer.writeAll(types.utf8_replacement_char);
            i += 3;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            try writer.writeAll(types.utf8_replacement_char);
            i += 1;
            continue;
        };
        if (i + seq_len > raw_bytes.len) {
            try writer.writeAll(types.utf8_replacement_char);
            break;
        }
        if (std.unicode.utf8Decode(raw_bytes[i .. i + seq_len])) |cp| {
            if (html_safe and (cp == 0x2028 or cp == 0x2029)) {
                try writer.writeAll(if (cp == 0x2028) "\\u2028" else "\\u2029");
            } else {
                try writer.writeAll(raw_bytes[i .. i + seq_len]);
            }
            i += seq_len;
        } else |_| {
            try writer.writeAll(types.utf8_replacement_char);
            i += 1;
        }
    }
    try writer.writeByte('"');
}
