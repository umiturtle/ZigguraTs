//! Boundary, regression and edge tests of the JSON codec: zero-copy strings, surrogates, `OsPath`,
//! `Bytes`, `Patch(T)`, the four union styles, key naming, non-finite floats, the 53-bit integer guard,
//! HTML-safe escaping, enums, handles, error handling, custom JSON hooks, tuples/arrays/vectors and
//! the parse-failure cleanup paths.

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

test "narrow floating-point overflow is rejected and all allocations are reclaimed" {
    try std.testing.expectError(error.NonFiniteFloat, codec.decode(f16, std.testing.allocator, "1e100"));
    var decoded = try codec.decode(f16, std.testing.allocator, "1.5");
    defer decoded.deinit();
    try std.testing.expectEqual(@as(f16, 1.5), decoded.value);
}
