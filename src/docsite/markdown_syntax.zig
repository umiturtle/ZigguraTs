//! Line-level Markdown syntax: the pure predicates the block renderer uses to classify a line
//! (fence, heading, list marker, table row, …) and a few small text helpers they share with the
//! inline renderer. No allocation except in [`replaceEscapedPipes`], no renderer state.

const std = @import("std");
const Allocator = std.mem.Allocator;
const i18n = @import("i18n.zig");

/// `std.Io.Writer.Allocating` reports an allocation failure as `error.WriteFailed`, so the internal
/// helpers declare it alongside `OutOfMemory`; `markdown.render` narrows it back to `OutOfMemory`
/// (which is what it really means) at the public boundary.
pub const Error = Allocator.Error || error{WriteFailed};

/// Joins the source lines of one paragraph (or one tight list item) into the single string that
/// inline parsing needs. A trailing `\\` is the author's hard break: it becomes `hard_break` and
/// the inline renderer turns that into `<br />`.
pub const hard_break = '\x01';

/// Column alignment parsed from a table delimiter row.
pub const Align = enum {
    /// No colon: the browser default.
    none,
    /// `:---`
    left,
    /// `:---:`
    center,
    /// `---:`
    right,
};

/// Writes the inline `style` attribute of a table cell for `alignment` (nothing for `.none`).
pub fn writeAlignClass(out: *std.Io.Writer, alignment: Align) !void {
    switch (alignment) {
        .none => {},
        .left => try out.writeAll(" style=\"text-align:left\""),
        .center => try out.writeAll(" style=\"text-align:center\""),
        .right => try out.writeAll(" style=\"text-align:right\""),
    }
}

/// An open code fence.
pub const Fence = struct {
    /// `` ` `` or `~`.
    char: u8,
    /// Length of the opening run; the closing fence must be at least as long.
    length: usize,
    /// Indentation of the opening fence, stripped from every body line.
    indent: usize,
    /// Info string after the fence (`zig`, `jsx title=…`).
    info: []const u8,
};

/// Recognises an opening code fence (```` ``` ```` or `~~~`, at most three spaces of indent).
pub fn fenceOpen(line: []const u8) ?Fence {
    const indent = leadingSpaces(line);
    if (indent > 3) return null;
    const rest = line[indent..];
    if (rest.len < 3) return null;
    const ch = rest[0];
    if (ch != '`' and ch != '~') return null;
    const run = countRun(rest, 0, ch);
    if (run < 3) return null;
    if (ch == '`' and std.mem.indexOfScalar(u8, rest[run..], '`') != null) return null;
    return .{ .char = ch, .length = run, .indent = indent, .info = rest[run..] };
}

/// True when `line` closes `fence`: same character, at least as long, nothing after it.
pub fn fenceClose(line: []const u8, fence: Fence) bool {
    const indent = leadingSpaces(line);
    if (indent > 3) return false;
    const rest = line[indent..];
    if (rest.len == 0 or rest[0] != fence.char) return false;
    const run = countRun(rest, 0, fence.char);
    if (run < fence.length) return false;
    return std.mem.trim(u8, rest[run..], " \t").len == 0;
}

/// A heading line: its level and raw (still inline-marked-up) text.
pub const Entity = struct {
    /// 1 to 6.
    level: u8,
    /// Heading text without the `#` markers.
    text: []const u8,
};

/// Recognises an ATX heading (`#` … `######` followed by a space), minus optional closing hashes.
pub fn headingOf(line: []const u8) ?Entity {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    var level: u8 = 0;
    while (level < trimmed.len and trimmed[level] == '#') : (level += 1) {}
    if (level == 0 or level > 6) return null;
    if (level >= trimmed.len) return null;
    if (trimmed[level] != ' ') return null;

    var text = std.mem.trim(u8, trimmed[level..], " \t");
    // Optional closing hashes (`## Title ##`).
    var end = text.len;
    while (end > 0 and text[end - 1] == '#') end -= 1;
    if (end != text.len) {
        const candidate = std.mem.trimEnd(u8, text[0..end], " \t");
        if (candidate.len > 0) text = candidate;
    }
    return .{ .level = level, .text = text };
}

/// A thematic break: three or more of the same `-`, `*` or `_` and nothing else.
pub fn isRule(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len < 3) return false;
    const ch = trimmed[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    for (trimmed) |c| if (c != ch) return false;
    return true;
}

/// True for an empty line or one that holds only spaces and tabs.
pub fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

/// Number of leading space characters (tabs are not expanded).
pub fn leadingSpaces(line: []const u8) usize {
    var count: usize = 0;
    while (count < line.len and line[count] == ' ') : (count += 1) {}
    return count;
}

/// Drops up to `amount` leading spaces.
pub fn dedent(line: []const u8, amount: usize) []const u8 {
    var drop: usize = 0;
    while (drop < amount and drop < line.len and line[drop] == ' ') : (drop += 1) {}
    return line[drop..];
}

/// Length of the run of `ch` starting at `start`.
pub fn countRun(text: []const u8, start: usize, ch: u8) usize {
    var run: usize = 0;
    while (start + run < text.len and text[start + run] == ch) : (run += 1) {}
    return run;
}

/// CommonMark code-span rule: one leading and one trailing space are stripped together.
pub fn trimCodeSpan(body: []const u8) []const u8 {
    if (body.len >= 2 and body[0] == ' ' and body[body.len - 1] == ' ') return body[1 .. body.len - 1];
    return body;
}

/// The text up to the first whitespace character (a fence info string's language).
pub fn firstWord(text: []const u8) []const u8 {
    var end: usize = 0;
    while (end < text.len and !std.ascii.isWhitespace(text[end])) : (end += 1) {}
    return text[0..end];
}

/// A list item marker and what follows it on the same line.
pub const ListMarker = struct {
    /// Spaces before the marker; items of one list share it.
    indent: usize,
    /// `1.` rather than `-`.
    ordered: bool,
    /// The number of an ordered marker (`0` for bullets).
    number: usize,
    /// The item text after the marker.
    rest: []const u8,
};

/// Recognises a bullet (`-`, `*`, `+`) or ordered (`1.`) list item marker.
pub fn listMarker(line: []const u8) ?ListMarker {
    const indent = leadingSpaces(line);
    if (indent > 8) return null;
    if (indent >= line.len) return null;

    const rest = line[indent..];
    if (rest.len >= 2 and (rest[0] == '-' or rest[0] == '*' or rest[0] == '+') and rest[1] == ' ') {
        return .{ .indent = indent, .ordered = false, .number = 0, .rest = rest[2..] };
    }

    var digits: usize = 0;
    while (digits < rest.len and std.ascii.isDigit(rest[digits])) : (digits += 1) {}
    if (digits == 0 or digits + 1 >= rest.len) return null;
    if (rest[digits] != '.' or rest[digits + 1] != ' ') return null;
    const number = std.fmt.parseInt(usize, rest[0..digits], 10) catch return null;
    return .{ .indent = indent, .ordered = true, .number = number, .rest = rest[digits + 2 ..] };
}

/// A GFM task-list checkbox.
pub const TaskBox = struct {
    /// `[x]` rather than `[ ]`.
    done: bool,
    /// The item text after the checkbox.
    rest: []const u8,
};

/// Recognises the `[ ] ` / `[x] ` checkbox at the start of a list item.
pub fn parseTaskBox(content: []const u8) ?TaskBox {
    if (content.len < 4) return null;
    if (content[0] != '[' or content[2] != ']' or content[3] != ' ') return null;
    const done = switch (content[1]) {
        ' ' => false,
        'x', 'X' => true,
        else => return null,
    };
    return .{ .done = done, .rest = content[4..] };
}

/// A candidate GFM table row: a non-blank line containing a pipe.
pub fn looksLikeTableRow(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    return trimmed.len > 0 and std.mem.indexOfScalar(u8, trimmed, '|') != null and !isBlank(trimmed);
}

/// The `| --- | :-: |` row under a table header.
pub fn isDelimiterRow(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, '-') == null) return false;
    for (trimmed) |ch| {
        switch (ch) {
            '-', '|', ':', ' ' => {},
            else => return false,
        }
    }
    return true;
}

/// A line that opens one of the raw HTML blocks the corpus uses (`<details>`, `<div>`, …).
pub fn isRawHtmlBlock(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    const tags = [_][]const u8{ "<details", "<summary", "<div", "<table", "<video", "<picture", "<figure", "<iframe", "<p", "<section" };
    for (tags) |tag| if (std.mem.startsWith(u8, trimmed, tag)) return true;
    return false;
}

/// Localised title of a `> [!NOTE]`-style admonition.
pub fn admonitionLabel(kind: []const u8, lang: i18n.Lang) []const u8 {
    return switch (lang) {
        .ja => if (std.mem.eql(u8, kind, "NOTE"))
            "注記"
        else if (std.mem.eql(u8, kind, "TIP"))
            "ヒント"
        else if (std.mem.eql(u8, kind, "WARNING"))
            "注意"
        else
            "重要",
        .en => if (std.mem.eql(u8, kind, "NOTE"))
            "Note"
        else if (std.mem.eql(u8, kind, "TIP"))
            "Tip"
        else if (std.mem.eql(u8, kind, "WARNING"))
            "Warning"
        else
            "Important",
    };
}

/// True for the small allow-list of inline tags (`<kbd>`, `<br>`, `<a>`, …) passed through verbatim.
pub fn isSafeInlineHtml(inner: []const u8) bool {
    if (inner.len == 0) return false;
    if (std.mem.startsWith(u8, inner, "http://") or std.mem.startsWith(u8, inner, "https://")) return false;
    if (inner[0] == '@') return false; // `@import("…")` style prose, not a tag
    if (!std.ascii.isAlphabetic(inner[0]) and inner[0] != '/') return false;

    const tags = [_][]const u8{ "br", "kbd", "sub", "sup", "b", "i", "em", "strong", "code", "span", "mark", "small", "a", "img", "wbr", "/a", "/span", "/code", "/b", "/i", "/em", "/strong", "/kbd" };
    var name_end: usize = if (inner[0] == '/') 1 else 0;
    while (name_end < inner.len and (std.ascii.isAlphanumeric(inner[name_end]))) : (name_end += 1) {}
    const name = inner[0..name_end];
    for (tags) |tag| if (std.mem.eql(u8, name, tag)) return true;
    return false;
}

/// True for `<https://…>` autolinks.
pub fn isAutolink(inner: []const u8) bool {
    return std.mem.startsWith(u8, inner, "http://") or std.mem.startsWith(u8, inner, "https://");
}

/// Absolute `http(s)` or `mailto:` link.
pub fn isExternal(href: []const u8) bool {
    return std.mem.startsWith(u8, href, "http://") or std.mem.startsWith(u8, href, "https://") or
        std.mem.startsWith(u8, href, "mailto:");
}

/// Index of the `]` matching the `[` at `open`, honouring nesting and backslash escapes.
pub fn findClosingBracket(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] == '[') depth += 1;
        if (text[i] == ']') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// Turns `\|` inside a table cell back into a literal pipe.
pub fn replaceEscapedPipes(arena: Allocator, cell: []const u8) Error![]const u8 {
    if (std.mem.indexOf(u8, cell, "\\|") == null) return cell;
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var i: usize = 0;
    while (i < cell.len) : (i += 1) {
        if (cell[i] == '\\' and i + 1 < cell.len and cell[i + 1] == '|') {
            try out.writer.writeByte('|');
            i += 1;
            continue;
        }
        try out.writer.writeByte(cell[i]);
    }
    return out.toOwnedSlice();
}

test "fences open and close on matching runs only" {
    const fence = fenceOpen("  ```zig title").?;
    try std.testing.expectEqual(@as(u8, '`'), fence.char);
    try std.testing.expectEqual(@as(usize, 3), fence.length);
    try std.testing.expectEqual(@as(usize, 2), fence.indent);
    try std.testing.expectEqualStrings("zig", firstWord(std.mem.trim(u8, fence.info, " ")));
    try std.testing.expect(fenceClose("```", fence));
    try std.testing.expect(fenceClose("`````  ", fence));
    try std.testing.expect(!fenceClose("~~~", fence));
    try std.testing.expect(!fenceClose("``` x", fence));
    // An inline code span is not a fence, and four spaces of indent is code, not a fence.
    try std.testing.expect(fenceOpen("```a` b```") == null);
    try std.testing.expect(fenceOpen("    ```") == null);
}

test "list markers, task boxes and headings are recognised" {
    const bullet = listMarker("  - item").?;
    try std.testing.expect(!bullet.ordered);
    try std.testing.expectEqual(@as(usize, 2), bullet.indent);
    try std.testing.expectEqualStrings("item", bullet.rest);
    const ordered = listMarker("12. twelfth").?;
    try std.testing.expect(ordered.ordered);
    try std.testing.expectEqual(@as(usize, 12), ordered.number);
    try std.testing.expect(listMarker("-not a list") == null);

    try std.testing.expect(parseTaskBox("[x] done").?.done);
    try std.testing.expect(!parseTaskBox("[ ] todo").?.done);
    try std.testing.expect(parseTaskBox("[?] odd") == null);

    const h = headingOf("## Title ##").?;
    try std.testing.expectEqual(@as(u8, 2), h.level);
    try std.testing.expectEqualStrings("Title", h.text);
    try std.testing.expect(headingOf("#hashtag") == null);
    try std.testing.expect(headingOf("####### seven") == null);
}

test "replaceEscapedPipes only allocates when there is something to replace" {
    const plain = "a b";
    try std.testing.expect((try replaceEscapedPipes(std.testing.allocator, plain)).ptr == plain.ptr);
    const fixed = try replaceEscapedPipes(std.testing.allocator, "a\\|b");
    defer std.testing.allocator.free(fixed);
    try std.testing.expectEqualStrings("a|b", fixed);
}
