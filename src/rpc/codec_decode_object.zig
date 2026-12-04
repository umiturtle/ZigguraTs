//! JSON decoder for objects: plain structs and the four `union(enum)` wire styles
//! (`.internal` with an O(1) cursor rewind, `.adjacent`, `.external`, `.untagged`).
//!
//! Split out of `codec_decode.zig`; both recurse into each other through `decodeValue`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const naming = @import("naming.zig");
const scanner = @import("scanner.zig");
const types = @import("types.zig");
const codec_options = @import("codec_options.zig");
const codec_check = @import("codec_check.zig");
const codec_free = @import("codec_free.zig");
const codec_decode = @import("codec_decode.zig");

const Cursor = scanner.Cursor;
const DecodedString = scanner.DecodedString;
const StringDecodeMode = scanner.StringDecodeMode;
const DecodeError = codec_options.DecodeError;
const DecodeOptions = codec_options.DecodeOptions;
const DuplicateFieldBehavior = codec_options.DuplicateFieldBehavior;
const hasCustomJsonHook = codec_check.hasCustomJsonHook;
const freeDecoded = codec_free.freeDecoded;
const isSliceInsideInput = codec_free.isSliceInsideInput;
const decodeValue = codec_decode.decodeValue;

/// Decodes a JSON object into the plain struct `S`. `skip_tag_key` is the tag field of an
/// internally tagged union, which the caller has already consumed.
pub fn decodeStruct(
    comptime S: type,
    allocator: Allocator,
    cursor: *Cursor,
    options: DecodeOptions,
    skip_tag_key: ?[]const u8,
) DecodeError!S {
    const s_info = @typeInfo(S).@"struct";
    var obj = try cursor.beginObject(options.max_depth);
    defer cursor.leaveContainer();

    var result: S = undefined;
    var fields_seen: [s_info.field_types.len]bool = @splat(false);
    var skip_tag_seen = false;

    errdefer inline for (s_info.field_names, s_info.field_types, 0..) |f_name, FType, idx| {
        if (fields_seen[idx]) freeDecoded(FType, allocator, @field(result, f_name), cursor.input);
    };

    while (try obj.nextKey(allocator)) |key_tok| {
        defer key_tok.freeIfAllocated(allocator);

        if (skip_tag_key) |tag_k| {
            if (std.mem.eql(u8, key_tok.slice, tag_k)) {
                if (skip_tag_seen and options.duplicate_field_behavior == .@"error") return error.DuplicateField;
                skip_tag_seen = true;
                try cursor.skipValue(options.max_depth);
                continue;
            }
        }

        var matched = false;
        inline for (s_info.field_names, s_info.field_types, 0..) |f_name, FType, idx| {
            if (!matched and naming.matchesFieldName(f_name, key_tok.slice, options.allow_snake_case_fallback)) {
                matched = true;
                if (fields_seen[idx]) {
                    switch (options.duplicate_field_behavior) {
                        .@"error" => return error.DuplicateField,
                        .use_first => try cursor.skipValue(options.max_depth),
                        .use_last => {
                            freeDecoded(FType, allocator, @field(result, f_name), cursor.input);
                            fields_seen[idx] = false;
                            @field(result, f_name) = try decodeValue(FType, allocator, cursor, options);
                            fields_seen[idx] = true;
                        },
                    }
                } else {
                    @field(result, f_name) = try decodeValue(FType, allocator, cursor, options);
                    fields_seen[idx] = true;
                }
            }
        }

        if (!matched) {
            if (options.ignore_unknown_fields) {
                try cursor.skipValue(options.max_depth);
            } else return error.UnknownField;
        }
    }

    inline for (s_info.field_names, s_info.field_types, s_info.field_attrs, 0..) |f_name, FType, f_attr, idx| {
        if (!fields_seen[idx]) {
            if (f_attr.defaultValue(FType)) |def_val| {
                @field(result, f_name) = def_val;
            } else if (comptime types.isPatchType(FType)) {
                @field(result, f_name) = .unchanged;
            } else return error.MissingField;
        }
    }
    return result;
}

fn findTagFieldInObject(
    allocator: Allocator,
    cursor: *Cursor,
    tag_field: []const u8,
    options: DecodeOptions,
) DecodeError!DecodedString {
    var obj = try cursor.beginObject(options.max_depth);
    defer cursor.leaveContainer();

    var found_tag: ?DecodedString = null;
    errdefer if (found_tag) |t| t.freeIfAllocated(allocator);

    while (try obj.nextKey(allocator)) |key_tok| {
        defer key_tok.freeIfAllocated(allocator);
        if (std.mem.eql(u8, key_tok.slice, tag_field)) {
            if (found_tag != null) {
                switch (options.duplicate_field_behavior) {
                    .@"error" => return error.DuplicateField,
                    .use_first => try cursor.skipValue(options.max_depth),
                    .use_last => {
                        found_tag.?.freeIfAllocated(allocator);
                        found_tag = null;
                        found_tag = try cursor.readString(allocator, .alloc_if_needed, .strict_utf8);
                    },
                }
            } else {
                found_tag = try cursor.readString(allocator, .alloc_if_needed, .strict_utf8);
            }
        } else {
            try cursor.skipValue(options.max_depth);
        }
    }
    return found_tag orelse error.MissingField;
}

fn decodeContentFieldObject(
    comptime PayloadType: type,
    allocator: Allocator,
    cursor: *Cursor,
    tag_field: []const u8,
    content_field: []const u8,
    options: DecodeOptions,
) DecodeError!PayloadType {
    var obj = try cursor.beginObject(options.max_depth);
    defer cursor.leaveContainer();

    var payload_val: ?PayloadType = null;
    errdefer if (payload_val) |pv| freeDecoded(PayloadType, allocator, pv, cursor.input);

    while (try obj.nextKey(allocator)) |key_tok| {
        defer key_tok.freeIfAllocated(allocator);
        if (std.mem.eql(u8, key_tok.slice, tag_field)) {
            try cursor.skipValue(options.max_depth);
        } else if (std.mem.eql(u8, key_tok.slice, content_field)) {
            if (payload_val != null) {
                switch (options.duplicate_field_behavior) {
                    .@"error" => return error.DuplicateField,
                    .use_first => try cursor.skipValue(options.max_depth),
                    .use_last => {
                        freeDecoded(PayloadType, allocator, payload_val.?, cursor.input);
                        payload_val = null;
                        payload_val = try decodeValue(PayloadType, allocator, cursor, options);
                    },
                }
            } else {
                payload_val = try decodeValue(PayloadType, allocator, cursor, options);
            }
        } else if (options.ignore_unknown_fields) {
            try cursor.skipValue(options.max_depth);
        } else return error.UnknownField;
    }
    return payload_val orelse error.MissingField;
}

fn consumeVoidVariantObject(
    allocator: Allocator,
    cursor: *Cursor,
    tag_field: []const u8,
    content_field: ?[]const u8,
    options: DecodeOptions,
) DecodeError!void {
    var obj = try cursor.beginObject(options.max_depth);
    defer cursor.leaveContainer();

    while (try obj.nextKey(allocator)) |key_tok| {
        defer key_tok.freeIfAllocated(allocator);
        if (std.mem.eql(u8, key_tok.slice, tag_field)) {
            try cursor.skipValue(options.max_depth);
        } else if (content_field != null and std.mem.eql(u8, key_tok.slice, content_field.?)) {
            try cursor.readNull();
        } else if (options.ignore_unknown_fields) {
            try cursor.skipValue(options.max_depth);
        } else return error.UnknownField;
    }
}

/// Decodes a `union(enum)` in the wire style resolved from `cfg` (`.internal`, `.adjacent`,
/// `.external` or `.untagged`; the untagged style backtracks with a cursor rewind).
pub fn decodeUnion(
    comptime U: type,
    allocator: Allocator,
    cursor: *Cursor,
    cfg: types.UnionConfig,
    options: DecodeOptions,
) DecodeError!U {
    const u_info = @typeInfo(U).@"union";

    switch (cfg.style) {
        .internal => {
            const saved = cursor.*;
            var probe = saved;
            const tag_tok = try findTagFieldInObject(allocator, &probe, cfg.tag_field, options);
            defer tag_tok.freeIfAllocated(allocator);

            inline for (u_info.field_names, u_info.field_types) |v_name, PayloadType| {
                if (std.mem.eql(u8, tag_tok.slice, v_name)) {
                    cursor.* = saved;
                    if (PayloadType == void) {
                        try consumeVoidVariantObject(allocator, cursor, cfg.tag_field, null, options);
                        return @unionInit(U, v_name, {});
                    }
                    if (@typeInfo(PayloadType) == .@"struct" and !@typeInfo(PayloadType).@"struct".is_tuple and
                        !types.isBigIntType(PayloadType) and PayloadType != types.SafeInt and
                        PayloadType != types.Bytes and PayloadType != types.OsPath and
                        !types.isHandleType(PayloadType) and !types.isTaggedUnionWrapper(PayloadType) and
                        !hasCustomJsonHook(PayloadType))
                    {
                        return @unionInit(U, v_name, try decodeStruct(PayloadType, allocator, cursor, options, cfg.tag_field));
                    }
                    return @unionInit(U, v_name, try decodeContentFieldObject(PayloadType, allocator, cursor, cfg.tag_field, cfg.content_field, options));
                }
            }
            return error.InvalidEnumTag;
        },
        .adjacent => {
            const saved = cursor.*;
            var probe = saved;
            const tag_tok = try findTagFieldInObject(allocator, &probe, cfg.tag_field, options);
            defer tag_tok.freeIfAllocated(allocator);

            inline for (u_info.field_names, u_info.field_types) |v_name, PayloadType| {
                if (std.mem.eql(u8, tag_tok.slice, v_name)) {
                    cursor.* = saved;
                    if (PayloadType == void) {
                        try consumeVoidVariantObject(allocator, cursor, cfg.tag_field, cfg.content_field, options);
                        return @unionInit(U, v_name, {});
                    }
                    return @unionInit(U, v_name, try decodeContentFieldObject(PayloadType, allocator, cursor, cfg.tag_field, cfg.content_field, options));
                }
            }
            return error.InvalidEnumTag;
        },
        .external => {
            switch (try cursor.peekKind()) {
                .string => {
                    const tag_tok = try cursor.readString(allocator, .alloc_if_needed, .strict_utf8);
                    defer tag_tok.freeIfAllocated(allocator);
                    inline for (u_info.field_names, u_info.field_types) |v_name, PayloadType| {
                        if (PayloadType == void and std.mem.eql(u8, tag_tok.slice, v_name)) {
                            return @unionInit(U, v_name, {});
                        }
                    }
                    return error.InvalidEnumTag;
                },
                .object_begin => {
                    var obj = try cursor.beginObject(options.max_depth);
                    defer cursor.leaveContainer();

                    const key_tok = (try obj.nextKey(allocator)) orelse return error.MissingField;
                    defer key_tok.freeIfAllocated(allocator);

                    var decoded_union: ?U = null;
                    errdefer if (decoded_union) |du| freeDecoded(U, allocator, du, cursor.input);

                    inline for (u_info.field_names, u_info.field_types) |v_name, PayloadType| {
                        if (decoded_union == null and std.mem.eql(u8, key_tok.slice, v_name)) {
                            if (PayloadType == void) {
                                switch (try cursor.peekKind()) {
                                    .null => try cursor.readNull(),
                                    .object_begin => {
                                        var inner = try cursor.beginObject(options.max_depth);
                                        defer cursor.leaveContainer();
                                        if (try inner.nextKey(allocator)) |k| {
                                            k.freeIfAllocated(allocator);
                                            return error.UnexpectedToken;
                                        }
                                    },
                                    else => return error.UnexpectedToken,
                                }
                                decoded_union = @unionInit(U, v_name, {});
                            } else {
                                decoded_union = @unionInit(U, v_name, try decodeValue(PayloadType, allocator, cursor, options));
                            }
                        }
                    }
                    if (decoded_union == null) return error.InvalidEnumTag;

                    // Must be a single-key object `{ "<variant>": <payload> }`
                    if (try obj.nextKey(allocator)) |extra_k| {
                        extra_k.freeIfAllocated(allocator);
                        return error.SyntaxError;
                    }
                    return decoded_union.?;
                },
                .eof => return error.UnexpectedEndOfInput,
                else => return error.UnexpectedToken,
            }
        },
        .untagged => {
            const saved = cursor.*;
            inline for (u_info.field_names, u_info.field_types) |v_name, PayloadType| {
                cursor.* = saved;
                if (decodeValue(PayloadType, allocator, cursor, options)) |payload| {
                    return @unionInit(U, v_name, payload);
                } else |err| switch (err) {
                    error.OutOfMemory, error.SyntaxError, error.UnexpectedEndOfInput, error.MaxDepthExceeded, error.NonFiniteFloat, error.LoneSurrogate => return err,
                    else => {},
                }
            }
            return error.UnexpectedToken;
        },
    }
}
