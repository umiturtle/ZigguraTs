//! Boundary tests of the JSON codec: zero-copy strings, surrogates, `OsPath`, `Bytes`, `Patch(T)`,
//! the four union styles, key naming, non-finite floats and the 53-bit integer guard.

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

test "Boundary #1a: zero-copy string decoding (.alloc_if_needed) allocates 0 bytes on unescaped strings" {
    const UserMsg = struct {
        user_name: []const u8,
        greeting_text: []const u8,
        active: bool,
        retry_count: u16,
    };

    const json = "{\"userName\":\"umiturtle\",\"greetingText\":\"Hello, Z-Ts!\",\"active\":true,\"retryCount\":3}";

    const decoded = try decodeLeaky(UserMsg, testing.failing_allocator, json);
    try testing.expectEqualStrings("umiturtle", decoded.user_name);
    try testing.expectEqualStrings("Hello, Z-Ts!", decoded.greeting_text);
    try testing.expect(decoded.active);
    try testing.expectEqual(@as(u16, 3), decoded.retry_count);

    const json_start = @intFromPtr(json.ptr);
    try testing.expect(@intFromPtr(decoded.user_name.ptr) >= json_start and @intFromPtr(decoded.user_name.ptr) < json_start + json.len);

    const parsed = try decode(UserMsg, testing.failing_allocator, json);
    defer parsed.deinit();
    try testing.expectEqualStrings("umiturtle", parsed.value.user_name);
}

test "Boundary #1b: lone UTF-16 surrogates in JSON strings (reject, replace_with_fffd, and valid pairs)" {
    {
        const parsed = try decode([]const u8, testing.allocator, "\"launch \\uD83D\\uDE80!\"");
        defer parsed.deinit();
        try testing.expectEqualStrings("launch 🚀!", parsed.value);
    }

    try testing.expectError(error.LoneSurrogate, decode([]const u8, testing.allocator, "\"\\uD800\""));
    try testing.expectError(error.LoneSurrogate, decode([]const u8, testing.allocator, "\"\\uDC00\""));
    try testing.expectError(error.LoneSurrogate, decode([]const u8, testing.allocator, "\"prefix_\\uD800_suffix\""));
    try testing.expectError(error.LoneSurrogate, decode([]const u8, testing.allocator, "\"\\uDC00\\uD800\""));

    {
        const parsed = try decodeWithOptions(
            []const u8,
            testing.allocator,
            "\"lone:\\uD800 pair:\\uD83D\\uDE80 low:\\uDC00\"",
            .{ .surrogate_policy = .replace_with_fffd },
        );
        defer parsed.deinit();
        try testing.expectEqualStrings(
            "lone:" ++ types.utf8_replacement_char ++ " pair:🚀 low:" ++ types.utf8_replacement_char,
            parsed.value,
        );
    }

    const bad_utf8 = [_]u8{ 'a', 0xFF, 0xFE, 'b' };
    try testing.expectError(error.InvalidUtf8, encodeAlloc(testing.allocator, @as([]const u8, &bad_utf8)));
    const bad_json = [_]u8{ '"', 'a', 0xFF, '"' };
    try testing.expectError(error.InvalidUtf8, decode([]const u8, testing.allocator, &bad_json));
}

test "Boundary #1c: OsPath roundtrips valid UTF-8, non-UTF-8 POSIX bytes, and Windows WTF-8 surrogates losslessly" {
    {
        const orig = types.OsPath.fromUtf8("/home/user/プロジェクト/main.zig");
        const json = try encodeAlloc(testing.allocator, orig);
        defer testing.allocator.free(json);
        try testing.expectEqualStrings("\"/home/user/プロジェクト/main.zig\"", json);

        const parsed = try decode(types.OsPath, testing.failing_allocator, json);
        defer parsed.deinit();
        try testing.expect(orig.eql(parsed.value));
        try testing.expectEqualStrings("/home/user/プロジェクト/main.zig", parsed.value.display);
    }

    {
        const raw_posix = "/tmp/icon_\xff\xfe\x80.png";
        const orig = types.OsPath.fromRawBorrowed(raw_posix);
        const json = try encodeAlloc(testing.allocator, orig);
        defer testing.allocator.free(json);
        try testing.expect(std.unicode.utf8ValidateSlice(json));

        const parsed = try decode(types.OsPath, testing.allocator, json);
        defer parsed.deinit();
        try testing.expectEqualSlices(u8, raw_posix, parsed.value.asSlice());
        try testing.expect(std.unicode.utf8ValidateSlice(parsed.value.display));
    }

    {
        const raw_wtf8 = "C:\\Users\\dev\\file_" ++ [3]u8{ 0xED, 0xA0, 0x80 } ++ ".dat";
        const orig = try types.OsPath.init(testing.allocator, raw_wtf8);
        defer orig.deinitDisplayIfAllocated(testing.allocator);

        const json = try encodeAlloc(testing.allocator, orig);
        defer testing.allocator.free(json);

        const parsed = try decode(types.OsPath, testing.allocator, json);
        defer parsed.deinit();
        try testing.expectEqualSlices(u8, raw_wtf8, parsed.value.asSlice());
        try testing.expectEqualStrings("C:\\Users\\dev\\file_" ++ types.utf8_replacement_char ++ ".dat", parsed.value.display);
    }

    {
        const parsed = try decode(types.OsPath, testing.allocator, "\"C:\\\\dir\\\\unpaired_\\uD800.txt\"");
        defer parsed.deinit();
        const expected_wtf8 = "C:\\dir\\unpaired_" ++ [3]u8{ 0xED, 0xA0, 0x80 } ++ ".txt";
        try testing.expectEqualSlices(u8, expected_wtf8, parsed.value.asSlice());
        try testing.expectEqualStrings("C:\\dir\\unpaired_" ++ types.utf8_replacement_char ++ ".txt", parsed.value.display);
    }
}

test "Boundary #1d: Bytes roundtrips binary data via Base64 and via number array" {
    const raw_bin = [_]u8{ 0x00, 0x01, 0x02, 0x7F, 0x80, 0xFE, 0xFF };
    const payload = struct { id: u32, chunk: types.Bytes }{ .id = 7, .chunk = types.Bytes.init(&raw_bin) };

    {
        const json = try encodeAlloc(testing.allocator, payload);
        defer testing.allocator.free(json);
        try testing.expectEqualStrings("{\"id\":7,\"chunk\":\"AAECf4D+/w==\"}", json);

        const parsed = try decode(@TypeOf(payload), testing.allocator, json);
        defer parsed.deinit();
        try testing.expectEqualSlices(u8, &raw_bin, parsed.value.chunk.slice());
    }

    {
        const json = try encodeAllocWithOptions(testing.allocator, payload, .{ .bytes_format = .array });
        defer testing.allocator.free(json);
        try testing.expectEqualStrings("{\"id\":7,\"chunk\":[0,1,2,127,128,254,255]}", json);

        const parsed = try decode(@TypeOf(payload), testing.allocator, json);
        defer parsed.deinit();
        try testing.expectEqualSlices(u8, &raw_bin, parsed.value.chunk.slice());
    }
}

test "Boundary #2: Patch(T) 3-state semantics (omitted vs null vs value) and optional field rules" {
    const UpdateProfile = struct {
        user_id: u53,
        display_name: types.Patch([]const u8) = .unchanged,
        bio: types.Patch([]const u8) = .unchanged,
        age: types.Patch(u8) = .unchanged,
    };

    {
        const p1 = try decode(UpdateProfile, testing.failing_allocator, "{\"userId\":100}");
        defer p1.deinit();
        try testing.expect(p1.value.display_name == .unchanged and p1.value.bio == .unchanged and p1.value.age == .unchanged);

        const json1 = try encodeAlloc(testing.allocator, p1.value);
        defer testing.allocator.free(json1);
        try testing.expectEqualStrings("{\"userId\":100}", json1);
    }

    {
        const input = "{\"userId\":100,\"displayName\":\"Alice\",\"bio\":null}";
        const p2 = try decode(UpdateProfile, testing.failing_allocator, input);
        defer p2.deinit();
        try testing.expectEqualStrings("Alice", p2.value.display_name.getValue().?);
        try testing.expect(p2.value.bio == .null and p2.value.age == .unchanged);

        const json2 = try encodeAlloc(testing.allocator, p2.value);
        defer testing.allocator.free(json2);
        try testing.expectEqualStrings(input, json2);
    }

    const StrictOpts = struct { req_nullable: ?i32, opt_nullable: ?i32 = null, opt_with_default: i32 = 42 };
    try testing.expectError(error.MissingField, decode(StrictOpts, testing.allocator, "{}"));
    {
        const parsed = try decode(StrictOpts, testing.failing_allocator, "{\"reqNullable\":null}");
        defer parsed.deinit();
        try testing.expectEqual(@as(?i32, null), parsed.value.req_nullable);
        try testing.expectEqual(@as(i32, 42), parsed.value.opt_with_default);
    }
}

test "Boundary #3: union(enum) 4 representation modes (.internal, .adjacent, .external, .untagged)" {
    const Shape = union(enum) {
        circle: struct { radius: f64 },
        rect: struct { width: f64, height: f64, border_width: u16 = 1 },
        label: []const u8,
        point: void,
    };

    {
        const s_circle = Shape{ .circle = .{ .radius = 12.5 } };
        const json_circle = try encodeAlloc(testing.allocator, s_circle);
        defer testing.allocator.free(json_circle);
        try testing.expectEqualStrings("{\"kind\":\"circle\",\"radius\":12.5}", json_circle);

        const d_circle = try decode(Shape, testing.failing_allocator, json_circle);
        try testing.expectEqual(@as(f64, 12.5), d_circle.value.circle.radius);

        const d_rect = try decode(Shape, testing.failing_allocator, "{\"width\":100,\"height\":200,\"kind\":\"rect\"}");
        try testing.expectEqual(@as(f64, 100), d_rect.value.rect.width);
        try testing.expectEqual(@as(u16, 1), d_rect.value.rect.border_width);

        const json_point = try encodeAlloc(testing.allocator, @as(Shape, .point));
        defer testing.allocator.free(json_point);
        try testing.expectEqualStrings("{\"kind\":\"point\"}", json_point);
        try testing.expect((try decode(Shape, testing.failing_allocator, json_point)).value == .point);

        const json_label = try encodeAlloc(testing.allocator, Shape{ .label = "center" });
        defer testing.allocator.free(json_label);
        try testing.expectEqualStrings("{\"kind\":\"label\",\"value\":\"center\"}", json_label);
        try testing.expectEqualStrings("center", (try decode(Shape, testing.failing_allocator, json_label)).value.label);
    }

    {
        const AdjacentShape = types.TaggedUnion(Shape, .{ .style = .adjacent, .tag_field = "type", .content_field = "data" });
        const json = try encodeAlloc(testing.allocator, AdjacentShape.init(.{ .circle = .{ .radius = 5.0 } }));
        defer testing.allocator.free(json);
        try testing.expectEqualStrings("{\"type\":\"circle\",\"data\":{\"radius\":5}}", json);
        try testing.expectEqual(@as(f64, 9.0), (try decode(AdjacentShape, testing.failing_allocator, "{\"data\":{\"radius\":9},\"type\":\"circle\"}")).value.get().circle.radius);
    }

    {
        const ExternalShape = types.TaggedUnion(Shape, .{ .style = .external });
        const json = try encodeAlloc(testing.allocator, ExternalShape.init(.{ .circle = .{ .radius = 8.0 } }));
        defer testing.allocator.free(json);
        try testing.expectEqualStrings("{\"circle\":{\"radius\":8}}", json);
        try testing.expectEqual(@as(f64, 8.0), (try decode(ExternalShape, testing.failing_allocator, json)).value.get().circle.radius);

        const json_pt = try encodeAlloc(testing.allocator, ExternalShape.init(.point));
        defer testing.allocator.free(json_pt);
        try testing.expectEqualStrings("\"point\"", json_pt);
        try testing.expect((try decode(ExternalShape, testing.failing_allocator, json_pt)).value.get() == .point);
    }

    {
        const CssSize = union(enum) {
            px: f64,
            keyword: []const u8,
            flag: bool,
            pub const json_union = types.UnionStyle.untagged;
        };
        try testing.expectEqual(@as(f64, 42.0), (try decode(CssSize, testing.failing_allocator, "42")).value.px);
        try testing.expectEqualStrings("42", (try decode(CssSize, testing.failing_allocator, "\"42\"")).value.keyword);
        try testing.expectEqual(true, (try decode(CssSize, testing.failing_allocator, "true")).value.flag);
    }
}

test "Boundary #4: snake_case <-> camelCase conversion and hyphenated HTML/CSS attributes preserved" {
    const DomProps = struct {
        tab_index: i32,
        is_disabled: bool,
        @"aria-label": []const u8,
        @"data-test-id": []const u8,
        @"--theme-bg": []const u8,
    };
    const props = DomProps{
        .tab_index = 0,
        .is_disabled = false,
        .@"aria-label" = "Close window",
        .@"data-test-id" = "close-btn",
        .@"--theme-bg" = "#1a1a1a",
    };

    const json = try encodeAlloc(testing.allocator, props);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"tabIndex\":0,\"isDisabled\":false,\"aria-label\":\"Close window\",\"data-test-id\":\"close-btn\",\"--theme-bg\":\"#1a1a1a\"}",
        json,
    );

    const parsed = try decode(DomProps, testing.failing_allocator, json);
    defer parsed.deinit();
    try testing.expectEqualStrings("Close window", parsed.value.@"aria-label");
    try testing.expectEqualStrings("#1a1a1a", parsed.value.@"--theme-bg");
}

test "Boundary #5: NaN and +-Infinity are strictly rejected on both encode and decode" {
    const Metrics = struct { fps: f64, scale: f32 = 1.0 };

    try testing.expectError(error.NonFiniteFloat, encodeAlloc(testing.allocator, std.math.nan(f64)));
    try testing.expectError(error.NonFiniteFloat, encodeAlloc(testing.allocator, std.math.inf(f64)));
    try testing.expectError(error.NonFiniteFloat, encodeAlloc(testing.allocator, -std.math.inf(f64)));
    try testing.expectError(error.NonFiniteFloat, encodeAlloc(testing.allocator, Metrics{ .fps = 60.0, .scale = std.math.nan(f32) }));

    try testing.expectError(error.NonFiniteFloat, decode(f64, testing.allocator, "NaN"));
    try testing.expectError(error.NonFiniteFloat, decode(f64, testing.allocator, "Infinity"));
    try testing.expectError(error.NonFiniteFloat, decode(f64, testing.allocator, "-Infinity"));
    try testing.expectError(error.NonFiniteFloat, decode(f64, testing.allocator, "1e500"));
    try testing.expectError(error.NonFiniteFloat, decode(f32, testing.allocator, "1e50"));
    try testing.expectError(error.UnexpectedToken, decode(f64, testing.allocator, "null"));
}

test "Boundary #6 (53-bit integer guard & BigInt): compile-time rejection of raw i64/u64/usize and BigInt roundtrip" {
    try testing.expect(!isValidRpcType(i64));
    try testing.expect(!isValidRpcType(u64));
    try testing.expect(!isValidRpcType(i128));
    try testing.expect(!isValidRpcType(u128));
    try testing.expect(!isValidRpcType(usize));
    try testing.expect(!isValidRpcType(isize));
    try testing.expect(!isValidRpcType(i54));
    try testing.expect(!isValidRpcType(u54));
    try testing.expect(!isValidRpcType(struct { bad_field: u64 }));
    try testing.expect(!isValidRpcType(types.Patch(i64)));

    try testing.expect(isValidRpcType(i53));
    try testing.expect(isValidRpcType(u53));
    try testing.expect(isValidRpcType(types.SafeInt));
    try testing.expect(isValidRpcType(types.BigInt(i64)));
    try testing.expect(isValidRpcType(types.BigInt(u64)));
    try testing.expect(isValidRpcType(types.BigInt(i128)));

    {
        const max_u53: u53 = std.math.maxInt(u53);
        const json = try encodeAlloc(testing.allocator, max_u53);
        defer testing.allocator.free(json);
        try testing.expectEqualStrings("9007199254740991", json);
        try testing.expectEqual(max_u53, (try decode(u53, testing.failing_allocator, json)).value);
        try testing.expectError(error.Overflow, decode(u53, testing.allocator, "9007199254740992"));
    }

    {
        const LedgerEntry = struct {
            tx_id: types.BigInt(u64),
            balance_delta: types.BigInt(i64),
            huge_nonce: types.BigInt(i128),
        };
        const entry = LedgerEntry{
            .tx_id = .init(18446744073709551615),
            .balance_delta = .init(-9007199254740993),
            .huge_nonce = .init(170141183460469231731687303715884105727),
        };

        const json = try encodeAlloc(testing.allocator, entry);
        defer testing.allocator.free(json);
        const parsed = try decode(LedgerEntry, testing.failing_allocator, json);
        try testing.expect(entry.tx_id.eql(parsed.value.tx_id));
        try testing.expect(entry.balance_delta.eql(parsed.value.balance_delta));
        try testing.expect(entry.huge_nonce.eql(parsed.value.huge_nonce));
        try testing.expectError(error.UnexpectedToken, decode(types.BigInt(i64), testing.allocator, "9007199254740993"));
    }
}
