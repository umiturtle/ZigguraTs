//! Regression tests of the JSON codec: HTML-safe escaping, enums, handles, error handling, custom
//! JSON hooks, tuples/arrays/vectors and the parse-failure cleanup paths.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("zts_foundation");
const codec = @import("codec.zig");
const naming = codec.naming;
const scanner = codec.scanner;
const types = codec.types;

const decode = codec.decode;
const decodeWithOptions = codec.decodeWithOptions;
const decodeLeaky = codec.decodeLeaky;
const decodeLeakyWithOptions = codec.decodeLeakyWithOptions;
const encode = codec.encode;
const encodeWithOptions = codec.encodeWithOptions;
const encodeAlloc = codec.encodeAlloc;
const encodeAllocWithOptions = codec.encodeAllocWithOptions;
const freeDecoded = codec.freeDecoded;
const isValidRpcType = codec.isValidRpcType;
const checkRpcType = codec.checkRpcType;
const parseJsonInt = @import("codec_decode.zig").parseJsonInt;

test "Boundary #8 & #9 & #10: HTML-safe JSON escaping, Enum string literals, and unified Handle(.window) roundtrip" {
    const WindowHandle = core.Handle(.window);
    // Compile-time proof that `types.Handle(.window)` and `foundation.Handle(.window)` are the EXACT same Zig type!
    comptime std.debug.assert(types.Handle(.window) == WindowHandle);

    const Theme = enum { light, dark, high_contrast };
    const NonExhaustiveAction = enum(u8) { open = 1, close = 2, _ };

    const Payload = struct {
        window: WindowHandle,
        theme: Theme,
        action: NonExhaustiveAction,
        signed_safe: types.SafeInt,
        xss_snippet: []const u8,
    };

    const orig = Payload{
        .window = .{ .index = 42, .generation = 7 },
        .theme = .high_contrast,
        .action = .open,
        .signed_safe = try types.SafeInt.init(-9007199254740991),
        .xss_snippet = "</script><script>alert(1)&</script>\u{2028}\u{2029}",
    };

    const html_safe_json = try encodeAllocWithOptions(testing.allocator, orig, .{ .html_safe = true });
    defer testing.allocator.free(html_safe_json);

    try testing.expect(std.mem.indexOf(u8, html_safe_json, "</script>") == null);
    try testing.expect(std.mem.indexOf(u8, html_safe_json, "\\u003c/script\\u003e") != null);
    try testing.expect(std.mem.indexOf(u8, html_safe_json, "\\u0026") != null);
    try testing.expect(std.mem.indexOf(u8, html_safe_json, "\\u2028\\u2029") != null);

    // Unnamed/unknown non-exhaustive enum integer tag is safely rejected with error.InvalidEnumTag
    try testing.expectError(error.InvalidEnumTag, encodeAlloc(testing.allocator, @as(NonExhaustiveAction, @fromBackingInt(@intCast(99)))));

    // Invalid generation-0 handle & out-of-range SafeInt are rejected on decode
    try testing.expectError(error.InvalidHandle, decode(WindowHandle, testing.failing_allocator, "0"));
    try testing.expectError(error.Overflow, decode(types.SafeInt, testing.failing_allocator, "-9007199254740992"));

    const parsed = try decode(Payload, testing.allocator, html_safe_json);
    defer parsed.deinit();
    try testing.expect(orig.window.eql(parsed.value.window));
    try testing.expectEqual(Theme.high_contrast, parsed.value.theme);
    try testing.expectEqual(NonExhaustiveAction.open, parsed.value.action);
    try testing.expectEqual(@as(i64, -9007199254740991), parsed.value.signed_safe.get());
    try testing.expectEqualStrings(orig.xss_snippet, parsed.value.xss_snippet);
}

test "Error handling: duplicate fields, unknown fields, trailing garbage, and allocation failure" {
    const Item = struct { item_id: u32, tags: []const []const u8 };

    try testing.expectError(error.UnknownField, decode(Item, testing.allocator, "{\"itemId\":1,\"tags\":[],\"extra\":[1,2,{\"nested\":true}]}"));
    {
        const p = try decodeWithOptions(Item, testing.allocator, "{\"itemId\":1,\"extra\":[1,2,{\"nested\":true}],\"tags\":[\"a\",\"b\"]}", .{ .ignore_unknown_fields = true });
        defer p.deinit();
        try testing.expectEqual(@as(usize, 2), p.value.tags.len);
    }

    try testing.expectError(error.DuplicateField, decode(Item, testing.allocator, "{\"itemId\":1,\"itemId\":2,\"tags\":[]}"));
    try testing.expectError(error.SyntaxError, decode(u32, testing.allocator, "42 trailing"));

    const alloc_test_fn = struct {
        fn run(gpa: Allocator) !void {
            const p = try decode(Item, gpa, "{\"itemId\":99,\"tags\":[\"escaped\\nstr\",\"second\\tstr\"]}");
            defer p.deinit();
            const out = try encodeAlloc(gpa, p.value);
            defer gpa.free(out);
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, alloc_test_fn, .{});
}

test "Untagged union backtracking with escaped strings and decodeLeaky error cleanup (0 leaks)" {
    const UntaggedEvent = union(enum) {
        mouse: struct { label: []const u8, x: i32, y: i32 },
        keyboard: struct { label: []const u8, key_code: u32 },
        pub const json_union = types.UnionStyle.untagged;
    };

    const input = "{\"label\":\"line1\\nline2\",\"keyCode\":27}";
    const ev = try decodeLeaky(UntaggedEvent, testing.allocator, input);
    defer freeDecoded(UntaggedEvent, testing.allocator, ev, input);

    try testing.expect(ev == .keyboard);
    try testing.expectEqualStrings("line1\nline2", ev.keyboard.label);

    const bad_input = "{\"label\":\"escaped\\tallocated\",\"x\":\"not_an_int\",\"y\":0}";
    try testing.expectError(error.UnexpectedToken, decodeLeaky(UntaggedEvent, testing.allocator, bad_input));
}

test "Custom jsonParse/jsonStringify hooks allow internal runtime pointers & usize fields (Channel compatibility)" {
    const StatefulChannel = struct {
        id: u53,
        // Internal runtime-only fields (`?*anyopaque`, `usize`) must NOT trigger checkRpcType errors!
        host_ctx: ?*anyopaque = null,
        seq_counter: usize = 0,

        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            try jw.print("\"__CHANNEL__:{d}\"", .{self.id});
        }

        pub fn jsonParse(
            allocator: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) !@This() {
            const tok = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len orelse 1024);
            defer switch (tok) {
                .allocated_number, .allocated_string => |s| allocator.free(s),
                else => {},
            };
            switch (tok) {
                .number, .allocated_number => |s| return .{ .id = std.fmt.parseInt(u53, s, 10) catch return error.InvalidNumber },
                .string, .allocated_string => |s| {
                    const prefix = "__CHANNEL__:";
                    if (!std.mem.startsWith(u8, s, prefix)) return error.UnexpectedToken;
                    return .{ .id = std.fmt.parseInt(u53, s[prefix.len..], 10) catch return error.InvalidNumber };
                },
                else => return error.UnexpectedToken,
            }
        }
    };

    const CmdArgs = struct { on_progress: StatefulChannel };

    {
        const p = try decode(CmdArgs, testing.allocator, "{\"onProgress\":\"__CHANNEL__:42\"}");
        defer p.deinit();
        try testing.expectEqual(@as(u53, 42), p.value.on_progress.id);

        const encoded = try encodeAlloc(testing.allocator, p.value);
        defer testing.allocator.free(encoded);
        try testing.expectEqualStrings("{\"onProgress\":\"__CHANNEL__:42\"}", encoded);
    }

    {
        const p = try decode(CmdArgs, testing.allocator, "{\"onProgress\":77}");
        defer p.deinit();
        try testing.expectEqual(@as(u53, 77), p.value.on_progress.id);
    }
}

test "Tuples, fixed arrays, vectors, sentinel strings, negative zero normalization, and MaxDepthExceeded" {
    const Complex = struct {
        coords: [3]i32,
        pair: struct { []const u8, bool },
        vec: @Vector(2, f64),
        c_str: [:0]const u8,
    };

    const orig = Complex{
        .coords = .{ 10, 20, 30 },
        .pair = .{ "ok", true },
        .vec = .{ -0.0, 3.5 },
        .c_str = "hello",
    };

    const json = try encodeAlloc(testing.allocator, orig);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"coords\":[10,20,30],\"pair\":[\"ok\",true],\"vec\":[0,3.5],\"cStr\":\"hello\"}", json);

    const parsed = try decode(Complex, testing.allocator, json);
    defer parsed.deinit();
    try testing.expectEqualSlices(i32, &orig.coords, &parsed.value.coords);
    try testing.expectEqualStrings("ok", parsed.value.pair[0]);
    try testing.expectEqualStrings("hello", parsed.value.c_str);
    try testing.expectEqual(@as(u8, 0), parsed.value.c_str[parsed.value.c_str.len]);

    try testing.expectError(error.LengthMismatch, decode([3]i32, testing.allocator, "[1,2]"));
    try testing.expectError(error.LengthMismatch, decode([3]i32, testing.allocator, "[1,2,3,4]"));
    try testing.expectError(error.MaxDepthExceeded, decodeWithOptions([]const []const []const u8, testing.allocator, "[[\"deep\"]]", .{ .max_depth = 1 }));

    const CollidingUnion = union(enum) { bad: struct { kind: []const u8 } };
    try testing.expect(!isValidRpcType(CollidingUnion));
}

test "P0 regression: SafeInt and parseJsonInt reject 2^63 / 2^64 floats cleanly without panicking" {
    // 2^63 = 9223372036854775808.0 previously bypassed `f > @floatFromInt(maxInt(i64))` and panicked in `@intFromFloat`.
    try testing.expectError(error.Overflow, decode(types.SafeInt, testing.allocator, "9223372036854775808.0"));
    try testing.expectError(error.Overflow, decode(types.SafeInt, testing.allocator, "9223372036854775807.0"));
    try testing.expectError(error.Overflow, decode(types.SafeInt, testing.allocator, "-9223372036854775809.0"));
    try testing.expectError(error.Overflow, decode(types.SafeInt, testing.allocator, "1e30"));

    // Direct parseJsonInt checks on i64 and u64 boundaries.
    try testing.expectError(error.Overflow, parseJsonInt(i64, .{ .slice = "9223372036854775808.0", .is_float_syntax = true }));
    try testing.expectError(error.Overflow, parseJsonInt(i64, .{ .slice = "9223372036854775807.0", .is_float_syntax = true }));
    try testing.expectEqual(std.math.minInt(i64), try parseJsonInt(i64, .{ .slice = "-9223372036854775808.0", .is_float_syntax = true }));
    try testing.expectError(error.Overflow, parseJsonInt(i64, .{ .slice = "-9223372036854777856.0", .is_float_syntax = true }));

    try testing.expectError(error.Overflow, parseJsonInt(u64, .{ .slice = "18446744073709551616.0", .is_float_syntax = true }));
    try testing.expectError(error.Overflow, parseJsonInt(u64, .{ .slice = "18446744073709551615.0", .is_float_syntax = true }));
    try testing.expectError(error.Overflow, parseJsonInt(u64, .{ .slice = "-1.0", .is_float_syntax = true }));
    try testing.expectEqual(@as(u64, 0), try parseJsonInt(u64, .{ .slice = "-0.0", .is_float_syntax = true }));
}

test "P0 regression: malformed slice and duplicate union tag parse error have zero leaks and no double-free" {
    // 1. Escaped element allocates via testing.allocator; trailing invalid token must NOT double-free elem.
    try testing.expectError(
        error.SyntaxError,
        decodeLeaky([]const []const u8, testing.allocator, "[\"a\\nb\" INVALID]"),
    );
    try testing.expectError(
        error.UnexpectedEndOfInput,
        decodeLeaky([]const []const u8, testing.allocator, "[\"a\\nb\""),
    );

    // 2. Duplicate internally-tagged union tag with `.use_last`: first tag allocates (escaped),
    // second tag fails to parse as string -> must NOT double-free the freed first tag.
    const Tagged = union(enum) {
        ping: struct { id: i32 },
        pong: struct { id: i32 },
    };
    try testing.expectError(
        error.UnexpectedToken,
        decodeLeakyWithOptions(
            Tagged,
            testing.allocator,
            "{\"kind\":\"a\\nb\",\"kind\":123}",
            .{ .duplicate_field_behavior = .use_last },
        ),
    );
}
