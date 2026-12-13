//! The client-side search index (`assets/search-index.js`): one JSON array assigned to
//! `window.ZTS_SEARCH`, generated from the same page list as the sidebar.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `std.Io.Writer.Allocating` reports allocation failure as `error.WriteFailed`.
const Error = Allocator.Error || error{WriteFailed};

/// One searchable page or declaration.
pub const SearchEntry = struct {
    /// Site-relative target of the hit (may carry a `#fragment`).
    href: []const u8,
    /// Title shown in the result list.
    title: []const u8,
    /// Sidebar group (or `API`) shown next to the title.
    group: []const u8,
    /// Tag-free text the query is matched against; capped at 4000 bytes in the output.
    text: []const u8,
    /// `ja` / `en`. The client sorts same-language hits first; without it, an English query
    /// would be buried under Japanese pages that happen to contain the same Latin word.
    lang: []const u8 = "ja",
};

/// A tiny client-side index: `window.ZTS_SEARCH = [...]`. No server, no dependency, ~1 byte per
/// character and it works from `file://` as well (see `docs/` previews).
pub fn renderSearchIndex(arena: Allocator, entries: []const SearchEntry) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();

    try out.writer.writeAll("window.ZTS_SEARCH=");
    try out.writer.writeAll("[");
    for (entries, 0..) |entry, index| {
        if (index > 0) try out.writer.writeAll(",");
        try out.writer.writeAll("{\"u\":\"");
        try writeJsString(&out.writer, entry.href);
        try out.writer.writeAll("\",\"t\":\"");
        try writeJsString(&out.writer, entry.title);
        try out.writer.writeAll("\",\"g\":\"");
        try writeJsString(&out.writer, entry.group);
        try out.writer.writeAll("\",\"l\":\"");
        try writeJsString(&out.writer, entry.lang);
        try out.writer.writeAll("\",\"x\":\"");
        // Cap the body: the index is shipped to every visitor.
        try writeJsString(&out.writer, truncate(entry.text, 4000));
        try out.writer.writeAll("\"}");
    }
    try out.writer.writeAll("];");
    return out.toOwnedSlice();
}

fn truncate(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var cut = max;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1; // do not split a UTF-8 sequence
    return text[0..cut];
}

fn writeJsString(writer: *std.Io.Writer, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        const replacement: ?[]const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "",
            '\t' => "\\t",
            '<' => "\\u003c",
            '>' => "\\u003e",
            '&' => "\\u0026",
            else => if (ch < 0x20) null else continue,
        };
        if (i > start) try writer.writeAll(text[start..i]);
        if (replacement) |rep| {
            if (rep.len > 0) try writer.writeAll(rep);
        } else {
            try writer.print("\\u{x:0>4}", .{ch});
        }
        start = i + 1;
    }
    if (start < text.len) try writer.writeAll(text[start..]);
}

const testing = std.testing;

test "search index is valid-ish JSON with escaped payloads" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = [_]SearchEntry{
        .{ .href = "docs/a.html", .title = "A \"quoted\" title", .group = "Tasks", .text = "line one\r\n\t\\line <two> & three\x07" },
    };
    const json = try renderSearchIndex(arena, &entries);
    try testing.expect(std.mem.startsWith(u8, json, "window.ZTS_SEARCH=[{\"u\":\"docs/a.html\",\"t\":\"A \\\"quoted\\\" title\""));
    try testing.expect(std.mem.indexOf(u8, json, "line one\\n\\t\\\\line \\u003ctwo\\u003e \\u0026 three\\u0007") != null);
    try testing.expect(std.mem.endsWith(u8, json, "];"));
}

test "truncate never splits a UTF-8 sequence" {
    const text = "あああ"; // 9 bytes
    const cut = truncate(text, 5);
    try testing.expectEqual(@as(usize, 3), cut.len);
    try testing.expectEqualStrings("あ", cut);
    try testing.expectEqualStrings("ああ", truncate(text, 6));
}
