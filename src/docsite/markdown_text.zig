//! Text-level helpers of the Markdown renderer: heading slugs, HTML escaping and the plain-text
//! extraction the search index is built from. Pure functions of their input.

const std = @import("std");
const Allocator = std.mem.Allocator;
const escape = @import("escape.zig");
const Error = @import("markdown_syntax.zig").Error;

const writeEscaped = escape.writeStrict;

/// GitHub-style anchor: lowercase ASCII, spaces to `-`, drop punctuation, keep every non-ASCII
/// byte (the docs are Japanese, and CJK anchors must survive).
pub fn slugify(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();

    var pending_dash = false;
    for (text) |ch| {
        if (ch >= 0x80) {
            if (pending_dash and out.written().len > 0) {
                try out.writer.writeByte('-');
                pending_dash = false;
            }
            try out.writer.writeByte(ch);
            continue;
        }
        switch (ch) {
            'A'...'Z' => {
                if (pending_dash and out.written().len > 0) {
                    try out.writer.writeByte('-');
                    pending_dash = false;
                }
                try out.writer.writeByte(ch + ('a' - 'A'));
            },
            'a'...'z', '0'...'9', '_' => {
                if (pending_dash and out.written().len > 0) {
                    try out.writer.writeByte('-');
                    pending_dash = false;
                }
                try out.writer.writeByte(ch);
            },
            '-', ' ' => pending_dash = true,
            else => {},
        }
    }
    const slug = try out.toOwnedSlice();
    if (slug.len == 0) return "section";
    return slug;
}

/// `text` with `<`, `>`, `&`, `"` and `'` replaced by their entities, as a new slice.
pub fn escapeHtml(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try writeEscaped(&out.writer, text);
    return out.toOwnedSlice();
}

fn isBlockTag(name: []const u8) bool {
    for ([_][]const u8{ "p", "div", "br", "li", "ul", "ol", "table", "tr", "td", "th", "thead", "tbody", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "details", "summary", "section", "hr" }) |tag| {
        if (std.mem.eql(u8, name, tag)) return true;
    }
    return false;
}

/// Reverses the five entities [`escapeHtml`] produces (link labels are stored as plain text).
pub fn decodeEntities(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '&') {
            const pairs = [_]struct { from: []const u8, to: u8 }{
                .{ .from = "&amp;", .to = '&' },
                .{ .from = "&lt;", .to = '<' },
                .{ .from = "&gt;", .to = '>' },
                .{ .from = "&quot;", .to = '"' },
                .{ .from = "&#39;", .to = '\'' },
            };
            var matched = false;
            for (pairs) |pair| {
                if (std.mem.startsWith(u8, text[i..], pair.from)) {
                    try out.writer.writeByte(pair.to);
                    i += pair.from.len - 1;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
        }
        try out.writer.writeByte(text[i]);
    }
    return out.toOwnedSlice();
}

/// Tag-free text of rendered HTML for the search index and word counts: block tags become a
/// space, whitespace collapses and the entities are decoded.
pub fn plainText(arena: Allocator, html: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();

    var in_tag = false;
    var last_space = true;
    var tag: std.Io.Writer.Allocating = .init(arena);
    defer tag.deinit();
    for (html) |ch| {
        if (ch == '<') {
            in_tag = true;
            tag.clearRetainingCapacity();
            continue;
        }
        if (ch == '>') {
            in_tag = false;
            const name = std.mem.trimStart(u8, std.mem.trimEnd(u8, tag.written(), "/"), " ");
            if (isBlockTag(name)) {
                if (!last_space) try out.writer.writeByte(' ');
                last_space = true;
            }
            continue;
        }
        if (in_tag) {
            try tag.writer.writeByte(ch);
            continue;
        }
        if (std.ascii.isWhitespace(ch)) {
            if (!last_space) try out.writer.writeByte(' ');
            last_space = true;
            continue;
        }
        try out.writer.writeByte(ch);
        last_space = false;
    }

    const raw = try out.toOwnedSlice();
    // Collapse `&amp;` / `&lt;` back so the search index does not show entities.
    var fixed: std.Io.Writer.Allocating = .init(arena);
    defer fixed.deinit();
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '&') {
            const rest = raw[i..];
            const pairs = [_]struct { from: []const u8, to: u8 }{
                .{ .from = "&amp;", .to = '&' },
                .{ .from = "&lt;", .to = '<' },
                .{ .from = "&gt;", .to = '>' },
                .{ .from = "&quot;", .to = '"' },
                .{ .from = "&#39;", .to = '\'' },
            };
            var matched = false;
            for (pairs) |pair| {
                if (std.mem.startsWith(u8, rest, pair.from)) {
                    try fixed.writer.writeByte(pair.to);
                    i += pair.from.len - 1;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
        }
        try fixed.writer.writeByte(raw[i]);
    }
    return std.mem.trim(u8, try fixed.toOwnedSlice(), " ");
}

test "escapeHtml and decodeEntities round-trip" {
    const escaped = try escapeHtml(std.testing.allocator, "<a href=\"x\">it's & done</a>");
    defer std.testing.allocator.free(escaped);
    try std.testing.expectEqualStrings("&lt;a href=&quot;x&quot;&gt;it&#39;s &amp; done&lt;/a&gt;", escaped);
    const decoded = try decodeEntities(std.testing.allocator, escaped);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("<a href=\"x\">it's & done</a>", decoded);
}

test "plainText turns block tags into single spaces" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const plain = try plainText(arena_state.allocator(), "<h1>Title</h1>\n<p>one <b>two</b></p><ul><li>a &amp; b</li></ul>");
    try std.testing.expectEqualStrings("Title one two a & b", plain);
}
