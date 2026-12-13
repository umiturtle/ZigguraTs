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

const EntityMatch = struct {
    byte: u8,
    len: usize,
};

fn matchEntity(rest: []const u8) ?EntityMatch {
    if (std.mem.startsWith(u8, rest, "&amp;")) return .{ .byte = '&', .len = 5 };
    if (std.mem.startsWith(u8, rest, "&lt;")) return .{ .byte = '<', .len = 4 };
    if (std.mem.startsWith(u8, rest, "&gt;")) return .{ .byte = '>', .len = 4 };
    if (std.mem.startsWith(u8, rest, "&quot;")) return .{ .byte = '"', .len = 6 };
    if (std.mem.startsWith(u8, rest, "&#39;")) return .{ .byte = '\'', .len = 5 };
    return null;
}

/// Reverses the five entities [`escapeHtml`] produces (link labels are stored as plain text).
pub fn decodeEntities(arena: Allocator, text: []const u8) Error![]const u8 {
    const first_amp = std.mem.indexOfScalar(u8, text, '&') orelse return arena.dupe(u8, text);
    var out: std.Io.Writer.Allocating = try .initCapacity(arena, text.len);
    defer out.deinit();

    var copy_from: usize = 0;
    var pos: usize = first_amp;
    while (true) {
        if (matchEntity(text[pos..])) |ent| {
            if (pos > copy_from) try out.writer.writeAll(text[copy_from..pos]);
            try out.writer.writeByte(ent.byte);
            pos += ent.len;
            copy_from = pos;
        } else {
            pos += 1;
        }
        pos = std.mem.indexOfScalarPos(u8, text, pos, '&') orelse break;
    }
    if (copy_from < text.len) try out.writer.writeAll(text[copy_from..]);
    return out.toOwnedSlice();
}

/// Tag-free text of rendered HTML for the search index and word counts: block tags become a
/// space, whitespace collapses and the entities are decoded.
pub fn plainText(arena: Allocator, html: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();

    var in_tag = false;
    var last_space = true;
    var tag_buf: [32]u8 = undefined;
    var tag_len: usize = 0;
    var tag_overflow = false;

    var i: usize = 0;
    while (i < html.len) {
        if (in_tag) {
            if (html[i] == '<') {
                tag_len = 0;
                tag_overflow = false;
                i += 1;
                continue;
            }
            if (html[i] == '>') {
                in_tag = false;
                if (!tag_overflow) {
                    const name = std.mem.trimStart(u8, std.mem.trimEnd(u8, tag_buf[0..tag_len], "/"), " ");
                    if (isBlockTag(name)) {
                        if (!last_space) try out.writer.writeByte(' ');
                        last_space = true;
                    }
                }
                i += 1;
                continue;
            }
            const start = i;
            while (i < html.len and html[i] != '<' and html[i] != '>') : (i += 1) {}
            const chunk = html[start..i];
            if (!tag_overflow) {
                if (tag_len + chunk.len <= tag_buf.len) {
                    @memcpy(tag_buf[tag_len..][0..chunk.len], chunk);
                    tag_len += chunk.len;
                } else {
                    tag_overflow = true;
                }
            }
            continue;
        }

        const ch = html[i];
        if (ch == '<') {
            in_tag = true;
            tag_len = 0;
            tag_overflow = false;
            i += 1;
            continue;
        }
        if (ch == '>') {
            if (!tag_overflow) {
                const name = std.mem.trimStart(u8, std.mem.trimEnd(u8, tag_buf[0..tag_len], "/"), " ");
                if (isBlockTag(name)) {
                    if (!last_space) try out.writer.writeByte(' ');
                    last_space = true;
                }
            }
            i += 1;
            continue;
        }
        if (std.ascii.isWhitespace(ch)) {
            if (!last_space) try out.writer.writeByte(' ');
            last_space = true;
            i += 1;
            while (i < html.len and std.ascii.isWhitespace(html[i])) : (i += 1) {}
            continue;
        }
        if (ch == '&') {
            if (matchEntity(html[i..])) |ent| {
                try out.writer.writeByte(ent.byte);
                last_space = false;
                i += ent.len;
                continue;
            }
            try out.writer.writeByte('&');
            last_space = false;
            i += 1;
            continue;
        }
        const start = i;
        i += 1;
        while (i < html.len) : (i += 1) {
            const c = html[i];
            if (c == '<' or c == '>' or c == '&' or std.ascii.isWhitespace(c)) break;
        }
        try out.writer.writeAll(html[start..i]);
        last_space = false;
    }

    const result = try out.toOwnedSlice();
    return std.mem.trim(u8, result, " ");
}

test "escapeHtml and decodeEntities round-trip" {
    const escaped = try escapeHtml(std.testing.allocator, "<a href=\"x\">it's & done</a>");
    defer std.testing.allocator.free(escaped);
    try std.testing.expectEqualStrings("&lt;a href=&quot;x&quot;&gt;it&#39;s &amp; done&lt;/a&gt;", escaped);
    const decoded = try decodeEntities(std.testing.allocator, escaped);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("<a href=\"x\">it's & done</a>", decoded);

    const plain = try decodeEntities(std.testing.allocator, "no entities here");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("no entities here", plain);

    const mixed = try decodeEntities(std.testing.allocator, "&unknown;&&amp;");
    defer std.testing.allocator.free(mixed);
    try std.testing.expectEqualStrings("&unknown;&&", mixed);
}

test "plainText turns block tags into single spaces" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const plain = try plainText(arena_state.allocator(), "<h1>Title</h1>\n<p>one <b>two</b></p><ul><li>a &amp; b</li></ul>");
    try std.testing.expectEqualStrings("Title one two a & b", plain);

    const long_tag = try plainText(
        arena_state.allocator(),
        "<blockquote class=\"admonition-extra-long-class-name\"><code>&lt;div&gt;</code> &amp; &quot;hi&#39;</blockquote>\n",
    );
    try std.testing.expectEqualStrings("<div> & \"hi'", long_tag);
}
