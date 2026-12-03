//! Line-level lexing for the API reference: brace/paren depth that ignores strings, chars and
//! comments, declaration and field headers, and signature extraction. Deliberately not a Zig parser
//! — only the shape of a declaration is needed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("apidoc_model.zig");

const Error = model.Error;
const Kind = model.Kind;

/// Splits `text` on `\n`, dropping a trailing `\r` from every line.
pub fn splitLines(arena: Allocator, text: []const u8) Error![][]const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try list.append(arena, if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line);
    }
    return list.toOwnedSlice(arena);
}

/// Net paren/bracket change of one source line, ignoring string literals, character literals and
/// comments. Used to keep multi-line parameter lists from looking like struct fields: inside
///
/// ```zig
/// pub fn setTitle(
///     ctx: *Ctx,
///     args: struct { label: []const u8 },
/// ) void
/// ```
///
/// `ctx: *Ctx,` sits at brace depth 1, exactly like a real field. The paren counter is what tells
/// the two apart.
pub fn parenDelta(line: []const u8) i32 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0) return 0;
    if (std.mem.startsWith(u8, trimmed, "//")) return 0;
    if (std.mem.startsWith(u8, trimmed, "\\\\")) return 0;

    const State = enum { code, string, char };
    var state: State = .code;
    var escaped = false;
    var delta: i32 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        switch (state) {
            .string => {
                if (escaped) {
                    escaped = false;
                } else if (ch == '\\') {
                    escaped = true;
                } else if (ch == '"') {
                    state = .code;
                }
            },
            .char => {
                if (escaped) {
                    escaped = false;
                } else if (ch == '\\') {
                    escaped = true;
                } else if (ch == '\'') {
                    state = .code;
                }
            },
            .code => switch (ch) {
                '"' => state = .string,
                '\'' => state = .char,
                '/' => {
                    if (i + 1 < line.len and line[i + 1] == '/') return delta;
                },
                '(', '[' => delta += 1,
                ')', ']' => delta -= 1,
                else => {},
            },
        }
    }
    return delta;
}

/// Net brace change of one source line, ignoring string literals, character literals and comments.
pub fn braceDelta(line: []const u8) i32 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0) return 0;
    if (std.mem.startsWith(u8, trimmed, "//")) return 0;
    // Continuation lines of a multi-line string literal start with `\\`.
    if (std.mem.startsWith(u8, trimmed, "\\\\")) return 0;

    const State = enum { code, string, char };
    var state: State = .code;
    var escaped = false;
    var delta: i32 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        switch (state) {
            .string => {
                if (escaped) {
                    escaped = false;
                } else if (ch == '\\') {
                    escaped = true;
                } else if (ch == '"') {
                    state = .code;
                }
            },
            .char => {
                if (escaped) {
                    escaped = false;
                } else if (ch == '\\') {
                    escaped = true;
                } else if (ch == '\'') {
                    state = .code;
                }
            },
            .code => switch (ch) {
                '"' => state = .string,
                '\'' => state = .char,
                '/' => {
                    if (i + 1 < line.len and line[i + 1] == '/') return delta;
                },
                '{' => delta += 1,
                '}' => delta -= 1,
                else => {},
            },
        }
    }
    return delta;
}

/// The kind and name of a declaration header.
pub const DeclStart = struct {
    /// What the header declares.
    kind: Kind,
    /// The declared identifier.
    name: []const u8,
};

/// Recognises a `pub …` declaration header. `trimmed` must be left-trimmed.
pub fn declStart(trimmed: []const u8) ?DeclStart {
    if (!std.mem.startsWith(u8, trimmed, "pub ")) return null;
    var rest = std.mem.trimStart(u8, trimmed["pub ".len..], " \t");

    const modifiers = [_][]const u8{ "inline ", "extern ", "export ", "threadlocal ", "comptime " };
    var changed = true;
    while (changed) {
        changed = false;
        for (modifiers) |modifier| {
            if (std.mem.startsWith(u8, rest, modifier)) {
                rest = std.mem.trimStart(u8, rest[modifier.len..], " \t");
                changed = true;
            }
        }
    }

    if (std.mem.startsWith(u8, rest, "usingnamespace")) {
        return .{ .kind = .namespace, .name = "usingnamespace" };
    }

    const record_test = struct {
        fn take(rest_in: []const u8, keyword: []const u8) ?[]const u8 {
            if (!std.mem.startsWith(u8, rest_in, keyword)) return null;
            const after = rest_in[keyword.len..];
            if (after.len == 0) return null;
            const first = after[0];
            if (first != ' ' and first != '\t') return null;
            const t = std.mem.trimStart(u8, after, " \t");
            if (t.len == 0) return null;
            var end: usize = 0;
            if (t[0] == '@') {
                // Quoted identifier: `@"type"`.
                end = 1;
                if (end < t.len and t[end] == '"') {
                    if (std.mem.findScalarPos(u8, t, end + 1, '"')) |close| {
                        end = close + 1;
                    } else return null;
                } else return null;
            } else {
                while (end < t.len and isIdentChar(t[end])) end += 1;
                if (end == 0) return null;
            }
            return t[0..end];
        }
    };

    if (record_test.take(rest, "fn")) |name| return .{ .kind = .function, .name = name };
    if (record_test.take(rest, "var")) |name| return .{ .kind = .variable, .name = name };
    if (record_test.take(rest, "const")) |name| {
        // `pub const X = struct { … }` (and friends) is a type; anything else is a value.
        // `name` points into `rest` after `const`, so locate it again instead of assuming an
        // offset (the keyword is followed by at least one space).
        const after_keyword = rest["const".len..];
        const offset = std.mem.find(u8, after_keyword, name) orelse return .{ .kind = .constant, .name = name };
        var tail = std.mem.trimStart(u8, after_keyword[offset + name.len ..], " \t");
        if (tail.len > 0 and tail[0] == '=') {
            tail = std.mem.trimStart(u8, tail[1..], " \t");
            for ([_][]const u8{ "struct", "enum", "union", "opaque" }) |container| {
                if (!std.mem.startsWith(u8, tail, container)) continue;
                // `structOf(…)` is a function call, not a container declaration.
                if (tail.len > container.len and isIdentChar(tail[container.len])) continue;
                return .{ .kind = .type_, .name = name };
            }
        }
        return .{ .kind = .constant, .name = name };
    }
    return null;
}

/// `name: Type = default,` (struct/union field) or `name = value,` / `name,` (enum case).
/// Struct fields have no `pub` keyword in Zig, so the reference has to pick them up separately
/// from declarations.
pub fn fieldStart(trimmed: []const u8) ?DeclStart {
    if (trimmed.len == 0) return null;
    if (std.mem.startsWith(u8, trimmed, "//")) return null;
    if (std.mem.startsWith(u8, trimmed, "pub ")) return null;

    var end: usize = 0;
    if (trimmed[0] == '@') {
        if (trimmed.len < 2 or trimmed[1] != '"') return null;
        if (std.mem.findScalarPos(u8, trimmed, 2, '"')) |close| {
            end = close + 1;
        } else return null;
    } else {
        if (!isIdentChar(trimmed[0]) or std.ascii.isDigit(trimmed[0])) return null;
        while (end < trimmed.len and isIdentChar(trimmed[end])) end += 1;
    }
    const name = trimmed[0..end];

    const rest = std.mem.trimStart(u8, trimmed[end..], " \t");
    if (rest.len == 0) return null;
    switch (rest[0]) {
        // A field type: `count: u32 = 0,`
        ':', ',' => return .{ .kind = .field, .name = name },
        // An enum case with an explicit value: `Fast = 3,`
        '=' => return .{ .kind = .field, .name = name },
        else => return null,
    }
}

/// `[A-Za-z_]`.
pub fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

/// `[A-Za-z0-9_]`.
pub fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Collects the declaration header starting at `start`, stopping at the body (`{` / `;`) at
/// bracket depth zero, and collapses it onto one line.
pub fn signatureOf(arena: Allocator, lines: []const []const u8, start: usize, limit: usize) Error![]const u8 {
    var raw: std.Io.Writer.Allocating = .init(arena);
    defer raw.deinit();
    const writer = &raw.writer;

    const State = enum { code, string, char };
    var state: State = .code;
    var escaped = false;
    var parens: i32 = 0;
    var brackets: i32 = 0;
    var braces: i32 = 0;
    var done = false;

    var li = start;
    while (li < lines.len and li < start + limit and !done) : (li += 1) {
        const line = lines[li];
        if (li != start) try writer.writeByte(' ');
        var i: usize = 0;
        // A `//` comment ends the *line*, not the declaration: parameters continue below it.
        var skip_line = false;
        while (i < line.len and !done and !skip_line) : (i += 1) {
            const ch = line[i];
            switch (state) {
                .string => {
                    if (escaped) {
                        escaped = false;
                    } else if (ch == '\\') {
                        escaped = true;
                    } else if (ch == '"') {
                        state = .code;
                    }
                    try writer.writeByte(ch);
                },
                .char => {
                    if (escaped) {
                        escaped = false;
                    } else if (ch == '\\') {
                        escaped = true;
                    } else if (ch == '\'') {
                        state = .code;
                    }
                    try writer.writeByte(ch);
                },
                .code => switch (ch) {
                    '"' => {
                        state = .string;
                        try writer.writeByte(ch);
                    },
                    '\'' => {
                        state = .char;
                        try writer.writeByte(ch);
                    },
                    '/' => {
                        if (i + 1 < line.len and line[i + 1] == '/') {
                            skip_line = true;
                        } else {
                            try writer.writeByte(ch);
                        }
                    },
                    '(' => {
                        parens += 1;
                        try writer.writeByte(ch);
                    },
                    ')' => {
                        parens -= 1;
                        try writer.writeByte(ch);
                    },
                    '[' => {
                        brackets += 1;
                        try writer.writeByte(ch);
                    },
                    ']' => {
                        brackets -= 1;
                        try writer.writeByte(ch);
                    },
                    '{' => {
                        if (parens == 0 and brackets == 0 and braces == 0) {
                            done = true; // the body starts: the header is complete
                        } else {
                            braces += 1;
                            try writer.writeByte(ch);
                        }
                    },
                    '}' => {
                        braces -= 1;
                        try writer.writeByte(ch);
                    },
                    ';' => {
                        if (parens == 0 and brackets == 0 and braces == 0) {
                            done = true;
                        } else {
                            try writer.writeByte(ch);
                        }
                    },
                    else => try writer.writeByte(ch),
                },
            }
        }
    }

    return collapseWhitespace(arena, raw.written());
}

/// `count: u32 = 0,` -> `count: u32 = 0` (one line, trailing comma dropped).
pub fn fieldSignature(arena: Allocator, trimmed: []const u8) Error![]const u8 {
    var line = trimmed;
    if (std.mem.findScalarPos(u8, line, 0, ';')) |semi| line = line[0..semi];
    if (std.mem.findScalarPos(u8, line, 0, '/')) |slash| {
        if (slash + 1 < line.len and line[slash + 1] == '/') line = line[0..slash];
    }
    line = std.mem.trimEnd(u8, line, " \t\r");
    if (line.len > 0 and line[line.len - 1] == ',') line = line[0 .. line.len - 1];
    return collapseWhitespace(arena, line);
}

/// Collapses every run of whitespace to one space and trims both ends.
pub fn collapseWhitespace(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const writer = &out.writer;
    var pending_space = false;
    for (text) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
            pending_space = out.written().len > 0 or pending_space;
            continue;
        }
        if (pending_space and out.written().len > 0) try writer.writeByte(' ');
        pending_space = false;
        try writer.writeByte(ch);
    }
    return out.toOwnedSlice();
}

const testing = std.testing;

test "braceDelta ignores braces inside strings, chars and comments" {
    try testing.expectEqual(@as(i32, 1), braceDelta("pub const X = struct {"));
    try testing.expectEqual(@as(i32, -1), braceDelta("};"));
    try testing.expectEqual(@as(i32, 0), braceDelta("const s = \"{{{\";"));
    try testing.expectEqual(@as(i32, 0), braceDelta("// }}}}"));
    try testing.expectEqual(@as(i32, 0), braceDelta("/// pub fn f() void {}"));
    try testing.expectEqual(@as(i32, 0), braceDelta("    \\\\ text } with a brace"));
    try testing.expectEqual(@as(i32, 0), braceDelta("const c = '{';"));
}

test "declStart classifies functions, values and types" {
    const fn_decl = declStart("pub fn setTitle(ctx: *Ctx) !void {").?;
    try testing.expectEqual(Kind.function, fn_decl.kind);
    try testing.expectEqualStrings("setTitle", fn_decl.name);

    const inline_fn = declStart("pub inline fn add(a: u8, b: u8) u8 {").?;
    try testing.expectEqual(Kind.function, inline_fn.kind);
    try testing.expectEqualStrings("add", inline_fn.name);

    const type_decl = declStart("pub const Options = struct {").?;
    try testing.expectEqual(Kind.type_, type_decl.kind);
    try testing.expectEqualStrings("Options", type_decl.name);

    // A constant that happens to start with `struct…` in its value is still a constant.
    const value = declStart("pub const schema = structOf(.{});").?;
    try testing.expectEqual(Kind.constant, value.kind);

    try testing.expectEqual(Kind.variable, declStart("pub var counter: u32 = 0;").?.kind);
    try testing.expectEqual(Kind.constant, declStart("pub const version = \"1.0\";").?.kind);
    try testing.expectEqual(Kind.namespace, declStart("pub usingnamespace @import(\"x.zig\");").?.kind);

    // Not public ⇒ invisible to the reference.
    try testing.expect(declStart("fn hidden() void {}") == null);
    try testing.expect(declStart("pub fn") == null);
}

test "signatureOf stops at the body and collapses multi-line parameter lists" {
    const source =
        \\/// Doc.
        \\pub fn connect(
        \\    allocator: Allocator,
        \\    options: Options, // trailing comment
        \\) ConnectError!Connection {
        \\    return undefined;
        \\}
    ;
    const lines = try splitLines(testing.allocator, source);
    defer testing.allocator.free(lines);

    const sig = try signatureOf(testing.allocator, lines, 1, 24);
    defer testing.allocator.free(sig);
    try testing.expectEqualStrings("pub fn connect( allocator: Allocator, options: Options, ) ConnectError!Connection", sig);
}

test "fieldStart recognises struct fields and enum cases but not code" {
    try testing.expectEqualStrings("count", fieldStart("count: u32 = 0,").?.name);
    try testing.expectEqual(Kind.field, fieldStart("count: u32 = 0,").?.kind);
    try testing.expectEqualStrings("Fast", fieldStart("Fast = 3,").?.name);
    try testing.expectEqualStrings("Slow", fieldStart("Slow,").?.name);
    try testing.expectEqualStrings("@\"item\"", fieldStart("@\"item\": []const u8,").?.name);

    try testing.expect(fieldStart("const Self = @This();") == null);
    try testing.expect(fieldStart("fn init() void {}") == null);
    try testing.expect(fieldStart("};") == null);
    try testing.expect(fieldStart("// count: u32 = 0,") == null);
}

test "fieldSignature drops the trailing comma and keeps the default" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("count: u32 = 0", try fieldSignature(arena_state.allocator(), "count: u32 = 0,"));
    try testing.expectEqualStrings("name: []const u8", try fieldSignature(arena_state.allocator(), "name: []const u8, // the label"));
}

test "parenDelta keeps multi-line parameter lists out of the field list" {
    try std.testing.expectEqual(@as(i32, 1), parenDelta("    pub fn setTitle("));
    try std.testing.expectEqual(@as(i32, 0), parenDelta("    ctx: *Ctx,"));
    // Braces do not count, and an argument line usually has no brackets of its own.
    try std.testing.expectEqual(@as(i32, 0), parenDelta("    args: struct { label: []const u8 },"));
    try std.testing.expectEqual(@as(i32, -1), parenDelta("    ) void {"));
    // Braces and strings are not parens.
    try std.testing.expectEqual(@as(i32, 0), parenDelta("pub const x = \"(\";"));
    try std.testing.expectEqual(@as(i32, 0), parenDelta("// ( unbalanced in a comment"));
    try std.testing.expectEqual(@as(i32, 0), parenDelta("pub const list = .{ 1, 2 };"));
}
