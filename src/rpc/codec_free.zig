//! Release of values produced by `decodeLeaky`, aware of zero-copy slices borrowed from the input.
//!
//! Re-exported through `codec.zig` (`freeDecoded`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const types = @import("types.zig");
const codec_check = @import("codec_check.zig");

const hasCustomJsonHook = codec_check.hasCustomJsonHook;

/// Frees any heap allocations inside `value` produced by `decodeLeaky`, safely skipping
/// zero-copy slices borrowed directly from `input`.
pub fn freeDecoded(comptime T: type, allocator: Allocator, value: T, input: []const u8) void {
    switch (@typeInfo(T)) {
        .optional => if (value) |payload| freeDecoded(@typeInfo(T).optional.child, allocator, payload, input),
        .pointer => |ptr| switch (ptr.size) {
            .one => {
                freeDecoded(ptr.child, allocator, value.*, input);
                allocator.destroy(@constCast(value));
            },
            .slice => {
                if (ptr.child == u8) {
                    if (ptr.sentinel()) |s| {
                        const slice_z: [:s]const u8 = value;
                        allocator.free(slice_z);
                    } else if (!isSliceInsideInput(value, input)) {
                        allocator.free(value);
                    }
                } else {
                    for (value) |elem| freeDecoded(ptr.child, allocator, elem, input);
                    if (value.len > 0) allocator.free(value);
                }
            },
            else => {},
        },
        .array => |arr| for (value) |elem| freeDecoded(arr.child, allocator, elem, input),
        .@"struct" => |s| {
            if (comptime (types.isBigIntType(T) or T == types.SafeInt or types.isHandleType(T))) return;
            if (comptime T == types.Bytes) {
                if (!isSliceInsideInput(value.data, input)) allocator.free(value.data);
                return;
            }
            if (comptime T == types.OsPath) {
                if (value.display.len > 0 and value.display.ptr != value.raw.ptr and !isSliceInsideInput(value.display, input)) {
                    allocator.free(value.display);
                }
                if (!isSliceInsideInput(value.raw, input)) allocator.free(value.raw);
                return;
            }
            if (comptime T == types.RawJson) {
                if (!std.mem.eql(u8, value.raw, "null") and !isSliceInsideInput(value.raw, input)) {
                    allocator.free(value.raw);
                }
                return;
            }
            if (comptime types.isTaggedUnionWrapper(T)) {
                freeDecoded(T.InnerUnion, allocator, value.value, input);
                return;
            }
            if (comptime hasCustomJsonHook(T)) return;
            inline for (s.field_names, s.field_types) |f_name, FType| {
                freeDecoded(FType, allocator, @field(value, f_name), input);
            }
        },
        .@"union" => |u| {
            if (comptime types.isPatchType(T)) {
                if (value == .value) freeDecoded(T.Child, allocator, value.value, input);
                return;
            }
            if (comptime hasCustomJsonHook(T)) return;
            if (u.tag_type) |TagType| {
                const active: TagType = value;
                inline for (u.field_names, u.field_types) |v_name, PayloadType| {
                    if (active == @field(TagType, v_name)) {
                        freeDecoded(PayloadType, allocator, @field(value, v_name), input);
                        return;
                    }
                }
            }
        },
        else => {},
    }
}

/// `true` when `slice` points into `input` (a zero-copy borrow that must not be freed). An empty
/// slice counts as borrowed because it owns no allocation.
pub fn isSliceInsideInput(slice: []const u8, input: []const u8) bool {
    if (slice.len == 0) return true;
    if (input.len == 0) return false;
    const s_addr = @intFromPtr(slice.ptr);
    const in_start = @intFromPtr(input.ptr);
    return s_addr >= in_start and s_addr < in_start + input.len;
}
