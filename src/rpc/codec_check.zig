//! Compile-time validation of the types that may cross the Web/JSON boundary.
//!
//! Re-exported through `codec.zig` (`checkRpcType`, `isValidRpcType`, `assertValidRpcType`). Every
//! public encode/decode entry point calls `assertValidRpcType`, so a JavaScript-hostile signature
//! fails at the first instantiation instead of at runtime.

const std = @import("std");

const naming = @import("naming.zig");
const types = @import("types.zig");

// ============================================================================
// Compile-time Type Validation
// ============================================================================

/// Returns `null` when `T` may cross the Web/JSON boundary, or a human-readable reason why not.
///
/// This is the compile-time guard that keeps `usize`, `i64`, bare untagged unions and other
/// JavaScript-hostile types out of a command signature: `usize` is 64-bit on the host but a JS
/// `number` only holds 53 bits of integer, so a value would silently change. Use `u53` / `i53` /
/// `types.BigInt(T)` instead. Called from `assertValidRpcType` at every encode/decode entry point.
pub fn checkRpcType(comptime T: type) ?[]const u8 {
    return checkRpcTypeInner(T);
}

/// `true` when `T` brings its own JSON wire format (`jsonStringify`, `jsonParse` or
/// `decodeZtsJson`); such types skip the structural checks and are encoded through the hook.
pub fn hasCustomJsonHook(comptime T: type) bool {
    return std.meta.hasFn(T, "jsonStringify") or
        std.meta.hasFn(T, "jsonParse") or
        std.meta.hasFn(T, "decodeZtsJson");
}

fn checkRpcTypeInner(comptime T: type) ?[]const u8 {
    if (T == usize or T == isize) {
        return "zts_rpc: Raw '" ++ @typeName(T) ++ "' is forbidden at the Web/JSON boundary because it is platform-dependent and exceeds IEEE 754 53-bit safe integer precision on 64-bit targets. Use 'u53' / 'i53' / 'SafeInt' for JS 'number', or 'zts_rpc.types.BigInt(" ++ @typeName(T) ++ ")' for JS 'bigint'.";
    }

    switch (@typeInfo(T)) {
        .bool, .void, .null, .@"enum", .enum_literal, .error_set, .float, .comptime_float, .comptime_int => return null,
        .int => |info| {
            if (info.bits > 53) {
                return "zts_rpc: Raw integer type '" ++ @typeName(T) ++ "' (> 53 bits) is forbidden at the Web/JSON boundary because JavaScript IEEE 754 numbers silently lose precision above 2^53 - 1. Use 'u53' / 'i53' / 'SafeInt' for JS 'number', or 'zts_rpc.types.BigInt(" ++ @typeName(T) ++ ")' for string-encoded JS 'bigint'.";
            }
            return null;
        },
        .optional => |opt| return checkRpcTypeInner(opt.child),
        .array => |arr| return checkRpcTypeInner(arr.child),
        .vector => |vec| return checkRpcTypeInner(vec.child),
        .pointer => |ptr| switch (ptr.size) {
            .one, .slice => return checkRpcTypeInner(ptr.child),
            else => return "zts_rpc: Unsupported pointer type '" ++ @typeName(T) ++ "'",
        },
        .@"struct" => |s| {
            if (comptime (types.isBigIntType(T) or T == types.SafeInt or T == types.Bytes or T == types.OsPath or types.isHandleType(T))) {
                return null;
            }
            if (comptime types.isTaggedUnionWrapper(T)) {
                return checkUnionType(T.InnerUnion, T.union_config);
            }
            // Custom wire types (e.g. `Channel(T)` carrying runtime `*anyopaque` / `usize` handles) manage their own JSON wire representation!
            if (comptime hasCustomJsonHook(T)) {
                return null;
            }
            inline for (s.field_types) |FieldType| {
                if (checkRpcTypeInner(FieldType)) |err_msg| return err_msg;
            }
            return null;
        },
        .@"union" => |u| {
            if (comptime types.isPatchType(T)) {
                return checkRpcTypeInner(T.Child);
            }
            if (comptime hasCustomJsonHook(T)) {
                return null;
            }
            if (u.tag_type == null) {
                return "zts_rpc: Bare untagged union '" ++ @typeName(T) ++ "' cannot be serialized; use 'union(enum)' (with 'pub const json_union = .untagged' if untagged wire format is desired).";
            }
            return checkUnionType(T, comptime types.resolveUnionConfig(T, .internal));
        },
        else => return "zts_rpc: Unsupported type '" ++ @typeName(T) ++ "' at RPC boundary.",
    }
}

fn checkUnionType(comptime U: type, comptime cfg: types.UnionConfig) ?[]const u8 {
    const u = @typeInfo(U).@"union";
    inline for (u.field_names, u.field_types) |variant_name, PayloadType| {
        if (checkRpcTypeInner(PayloadType)) |err_msg| return err_msg;
        if (cfg.style == .internal and @typeInfo(PayloadType) == .@"struct" and !@typeInfo(PayloadType).@"struct".is_tuple) {
            if (!types.isBigIntType(PayloadType) and PayloadType != types.SafeInt and PayloadType != types.Bytes and
                PayloadType != types.OsPath and !types.isHandleType(PayloadType) and
                !types.isTaggedUnionWrapper(PayloadType) and !hasCustomJsonHook(PayloadType))
            {
                inline for (@typeInfo(PayloadType).@"struct".field_names) |f_name| {
                    if (comptime std.mem.eql(u8, naming.snakeToCamel(f_name), cfg.tag_field)) {
                        return "zts_rpc: Internally tagged union '" ++ @typeName(U) ++ "' variant '" ++ variant_name ++ "' has a field '" ++ f_name ++ "' that collides with union tag_field '" ++ cfg.tag_field ++ "'.";
                    }
                }
            }
        }
    }
    return null;
}

/// `true` when `checkRpcType(T) == null` — usable in `comptime if` to branch a generic API.
pub fn isValidRpcType(comptime T: type) bool {
    return checkRpcType(T) == null;
}

/// `@compileError`s with the explanation from `checkRpcType`. Called by every public encode/decode
/// function, so an invalid signature fails at the first instantiation rather than at runtime.
pub fn assertValidRpcType(comptime T: type) void {
    if (comptime checkRpcType(T)) |err_msg| @compileError(err_msg);
}
