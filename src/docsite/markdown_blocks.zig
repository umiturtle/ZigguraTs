//! Block-level Markdown: paragraphs, ATX headings, fenced code, block quotes (with GitHub-style
//! admonitions), GFM tables, nested/ordered/task lists and raw HTML blocks.
//!
//! Every function takes the shared [`Parser`] from `markdown_inline.zig` and renders inline content
//! through it; line classification comes from `markdown_syntax.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const syntax = @import("markdown_syntax.zig");
const escape = @import("escape.zig");
const Parser = @import("markdown_inline.zig").Parser;

const Error = syntax.Error;
const Align = syntax.Align;
const Fence = syntax.Fence;
const Entity = syntax.Entity;
const hard_break = syntax.hard_break;
const writeAlignClass = syntax.writeAlignClass;
const fenceOpen = syntax.fenceOpen;
const fenceClose = syntax.fenceClose;
const headingOf = syntax.headingOf;
const isRule = syntax.isRule;
const isBlank = syntax.isBlank;
const leadingSpaces = syntax.leadingSpaces;
const dedent = syntax.dedent;
const firstWord = syntax.firstWord;
const listMarker = syntax.listMarker;
const parseTaskBox = syntax.parseTaskBox;
const looksLikeTableRow = syntax.looksLikeTableRow;
const isDelimiterRow = syntax.isDelimiterRow;
const isRawHtmlBlock = syntax.isRawHtmlBlock;
const admonitionLabel = syntax.admonitionLabel;
const replaceEscapedPipes = syntax.replaceEscapedPipes;
const writeEscaped = escape.writeStrict;

/// Renders a sequence of lines as block-level HTML (the entry point of a document or a
/// container such as a quote or a list item).
pub fn renderBlocks(self: *Parser, out: *std.Io.Writer, lines: []const []const u8) Error!void {
    var i: usize = 0;
    while (i < lines.len) {
        const line = lines[i];
        if (isBlank(line)) {
            i += 1;
            continue;
        }

        if (fenceOpen(line)) |fence| {
            i = try renderCodeFence(self, out, lines, i, fence);
            continue;
        }

        if (headingOf(line)) |heading| {
            try renderHeading(self, out, heading);
            i += 1;
            continue;
        }

        if (isRule(line)) {
            try out.writeAll("<hr />\n");
            i += 1;
            continue;
        }

        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), ">")) {
            i = try renderBlockQuote(self, out, lines, i);
            continue;
        }

        if (renderTable(self, out, lines, i)) |result| {
            i = try result;
            continue;
        }

        if (listMarker(line) != null) {
            i = try renderList(self, out, lines, i);
            continue;
        }

        if (isRawHtmlBlock(line)) {
            i = try renderRawHtml(self, out, lines, i);
            continue;
        }

        i = try renderParagraph(self, out, lines, i);
    }
}

fn renderCodeFence(self: *Parser, out: *std.Io.Writer, lines: []const []const u8, start: usize, fence: Fence) Error!usize {
    const indent = fence.indent;
    var i = start + 1;
    var body: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer body.deinit(self.arena);

    while (i < lines.len) : (i += 1) {
        const line = lines[i];
        if (fenceClose(line, fence)) break;
        // Strip the fence's own indentation so indented fences stay readable.
        const dedented = if (line.len >= indent) line[@min(indent, line.len)..] else line;
        try body.append(self.arena, dedented);
    }
    // Consume the closing fence line itself.
    if (i < lines.len) i += 1;

    const language = std.mem.trim(u8, fence.info, " \t");
    if (language.len > 0) {
        try out.writeAll("<pre class=\"code\"><code class=\"language-");
        try writeEscaped(out, firstWord(language));
        try out.writeAll("\">");
    } else {
        try out.writeAll("<pre class=\"code\"><code>");
    }
    for (body.items, 0..) |line, index| {
        if (index > 0) try out.writeAll("\n");
        try writeEscaped(out, line);
    }
    try out.writeAll("</code></pre>\n");
    return i;
}

fn renderHeading(self: *Parser, out: *std.Io.Writer, heading: Entity) Error!void {
    const text = std.mem.trim(u8, heading.text, " \t");
    if (text.len == 0) return;

    const plain = try self.plainInline(text);
    const id = try self.uniqueSlug(plain);
    try self.headings.append(self.arena, .{ .level = heading.level, .id = id, .text = plain });

    try out.print("<h{d} id=\"", .{heading.level});
    try writeEscaped(out, id);
    try out.writeAll("\"><a class=\"anchor\" href=\"#");
    try writeEscaped(out, id);
    try out.writeAll("\" aria-label=\"permalink\"></a>");
    self.no_xref += 1;
    defer self.no_xref -= 1;
    try self.renderInline(out, text);
    try out.print("</h{d}>\n", .{heading.level});
}

fn renderBlockQuote(self: *Parser, out: *std.Io.Writer, lines: []const []const u8, start: usize) Error!usize {
    var inner: std.ArrayListUnmanaged([]const u8) = .empty;
    var i = start;
    while (i < lines.len) : (i += 1) {
        const trimmed = std.mem.trimStart(u8, lines[i], " \t");
        if (std.mem.startsWith(u8, trimmed, ">")) {
            var rest = trimmed[1..];
            if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
            try inner.append(self.arena, rest);
        } else if (isBlank(lines[i])) {
            // A blank line ends the quote unless the next line continues it.
            if (i + 1 < lines.len and std.mem.startsWith(u8, std.mem.trimStart(u8, lines[i + 1], " \t"), ">")) {
                try inner.append(self.arena, "");
                continue;
            }
            break;
        } else break;
    }

    // GitHub-style admonitions: `> [!NOTE]` / `[!TIP]` / `[!WARNING]` / `[!IMPORTANT]`.
    // The marker line is dropped and the block gets a class, so the same Markdown is readable
    // on GitHub and visually distinct on the site. Any other quote is untouched.
    var kind: ?[]const u8 = null;
    if (inner.items.len > 0) {
        const first = std.mem.trim(u8, inner.items[0], " \t");
        if (std.mem.eql(u8, first, "[!NOTE]")) {
            kind = "NOTE";
        } else if (std.mem.eql(u8, first, "[!TIP]")) {
            kind = "TIP";
        } else if (std.mem.eql(u8, first, "[!WARNING]")) {
            kind = "WARNING";
        } else if (std.mem.eql(u8, first, "[!IMPORTANT]")) {
            kind = "IMPORTANT";
        }
        if (kind != null) inner.items = inner.items[1..];
    }

    if (kind) |k| {
        try out.writeAll("<blockquote class=\"admonition\" data-kind=\"");
        try writeEscaped(out, k);
        try out.writeAll("\">\n");
        try out.print("<p class=\"admonition-title\">{s}</p>\n", .{admonitionLabel(k, self.options.lang)});
    } else {
        try out.writeAll("<blockquote>\n");
    }
    try renderBlocks(self, out, inner.items);
    try out.writeAll("</blockquote>\n");
    return i;
}

fn renderTable(self: *Parser, out: *std.Io.Writer, lines: []const []const u8, start: usize) ?Error!usize {
    if (start + 1 >= lines.len) return null;
    if (!looksLikeTableRow(lines[start])) return null;
    if (!isDelimiterRow(lines[start + 1])) return null;

    const header = try splitCells(self, lines[start]);
    const aligns = try parseAlignments(self, lines[start + 1]);
    if (header.len != aligns.len) return null;

    try out.writeAll("<div class=\"table-wrap\"><table>\n<thead><tr>");
    for (header, aligns) |cell, alignment| {
        try out.writeAll("<th");
        try writeAlignClass(out, alignment);
        try out.writeAll(">");
        try self.renderInline(out, std.mem.trim(u8, cell, " \t"));
        try out.writeAll("</th>");
    }
    try out.writeAll("</tr></thead>\n<tbody>\n");

    var i = start + 2;
    while (i < lines.len and looksLikeTableRow(lines[i])) : (i += 1) {
        const cells = try splitCells(self, lines[i]);
        try out.writeAll("<tr>");
        for (0..aligns.len) |index| {
            const cell = if (index < cells.len) cells[index] else "";
            try out.writeAll("<td");
            try writeAlignClass(out, aligns[index]);
            try out.writeAll(">");
            try self.renderInline(out, std.mem.trim(u8, cell, " \t"));
            try out.writeAll("</td>");
        }
        try out.writeAll("</tr>\n");
    }
    try out.writeAll("</tbody></table></div>\n");
    return i;
}

fn renderList(self: *Parser, out: *std.Io.Writer, lines: []const []const u8, start: usize) Error!usize {
    const first = listMarker(lines[start]) orelse unreachable;
    const tag = if (first.ordered) "ol" else "ul";

    try out.print("<{s}", .{tag});
    if (first.ordered and first.number != 1) try out.print(" start=\"{d}\"", .{first.number});
    try out.writeAll(">\n");

    var i = start;
    while (i < lines.len) {
        const marker = listMarker(lines[i]) orelse break;
        if (marker.ordered != first.ordered or marker.indent != first.indent) break;

        // Gather this item: the marker line plus every continuation line indented past it.
        var body: std.ArrayListUnmanaged([]const u8) = .empty;
        var task: ?bool = null;
        var content = marker.rest;
        if (parseTaskBox(content)) |box| {
            task = box.done;
            content = box.rest;
        }
        try body.append(self.arena, content);
        i += 1;

        while (i < lines.len) {
            const line = lines[i];
            if (isBlank(line)) {
                // Keep blank lines only when the item continues afterwards.
                var j = i + 1;
                while (j < lines.len and isBlank(lines[j])) j += 1;
                if (j < lines.len and leadingSpaces(lines[j]) > marker.indent) {
                    try body.append(self.arena, "");
                    i += 1;
                    continue;
                }
                break;
            }
            if (leadingSpaces(line) <= marker.indent and listMarker(line) != null) break;
            if (leadingSpaces(line) <= marker.indent) break;

            try body.append(self.arena, dedent(line, marker.indent + 2));
            i += 1;
        }

        try out.writeAll("<li");
        if (task != null) try out.writeAll(" class=\"task\"");
        try out.writeAll(">");
        if (task) |done| {
            try out.writeAll(if (done)
                "<input type=\"checkbox\" disabled checked aria-label=\"done\" /> "
            else
                "<input type=\"checkbox\" disabled aria-label=\"todo\" /> ");
        }
        try renderItemBody(self, out, body.items);
        try out.writeAll("</li>\n");

        // Skip the blank separator lines between the items.
        var k = i;
        while (k < lines.len and isBlank(lines[k])) k += 1;
        if (k < lines.len) {
            if (listMarker(lines[k])) |next| {
                if (next.ordered == first.ordered and next.indent == first.indent) i = k;
            }
        }
    }
    try out.print("</{s}>\n", .{tag});
    return i;
}

/// A single-paragraph item is rendered inline (`<li>text</li>`) so tight lists do not gain
/// stray `<p>` margins; anything richer goes through the block renderer.
fn renderItemBody(self: *Parser, out: *std.Io.Writer, body: []const []const u8) Error!void {
    var paragraph_end: usize = 0;
    while (paragraph_end < body.len and !isBlank(body[paragraph_end])) paragraph_end += 1;
    var simple = paragraph_end == body.len;
    for (body) |line| {
        if (listMarker(line) != null or headingOf(line) != null or fenceOpen(line) != null or
            isRule(line) or std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), ">")) simple = false;
    }

    if (simple) {
        try out.writeAll("<span class=\"li-text\">");
        try self.renderInline(out, try joinInline(self.arena, body));
        try out.writeAll("</span>");
        return;
    }
    try out.writeAll("\n");
    try renderBlocks(self, out, body);
}

fn renderRawHtml(self: *Parser, out: *std.Io.Writer, lines: []const []const u8, start: usize) Error!usize {
    _ = self;
    var i = start;
    while (i < lines.len and !isBlank(lines[i])) : (i += 1) {
        try syntax.writeSanitizedHtmlLine(out, lines[i]);
        try out.writeAll("\n");
    }
    return i;
}

/// Joins the source lines of one paragraph (or one tight list item) into the single string that
/// inline parsing needs. CommonMark lets emphasis, code spans and links span a line break, so
/// hard-wrapping the prose must not leak literal `**` into the page. A trailing `\\` is the
/// author's hard break: it becomes `hard_break` and `renderInline` turns that into `<br />`.
fn joinInline(arena: Allocator, lines: []const []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var after_break = false;
    for (lines, 0..) |raw, index| {
        const line = std.mem.trim(u8, raw, " \t");
        if (index > 0 and !after_break) try out.writer.writeAll(" ");
        after_break = false;
        if (std.mem.endsWith(u8, line, "\\")) {
            try out.writer.writeAll(line[0 .. line.len - 1]);
            try out.writer.writeAll(&.{hard_break});
            after_break = true;
        } else {
            try out.writer.writeAll(line);
        }
    }
    return out.toOwnedSlice();
}

fn renderParagraph(self: *Parser, out: *std.Io.Writer, lines: []const []const u8, start: usize) Error!usize {
    var i = start;
    var out_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    while (i < lines.len) : (i += 1) {
        const line = lines[i];
        if (isBlank(line)) break;
        if (i > start) {
            if (fenceOpen(line) != null) break;
            if (headingOf(line) != null) break;
            if (isRule(line)) break;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), ">")) break;
            if (listMarker(line) != null) break;
        }
        try out_lines.append(self.arena, std.mem.trim(u8, line, " \t"));
    }

    try out.writeAll("<p>");
    try self.renderInline(out, try joinInline(self.arena, out_lines.items));
    try out.writeAll("</p>\n");
    return i;
}

fn splitCells(self: *Parser, line: []const u8) Error![]const []const u8 {
    var cells: std.ArrayListUnmanaged([]const u8) = .empty;
    var trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len > 0 and trimmed[0] == '|') trimmed = trimmed[1..];
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '|') {
        // Keep a trailing escaped pipe (`\|`) out of the trim.
        if (trimmed.len < 2 or trimmed[trimmed.len - 2] != '\\') trimmed = trimmed[0 .. trimmed.len - 1];
    }

    var start: usize = 0;
    var in_code = false;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const ch = trimmed[i];
        if (ch == '\\' and i + 1 < trimmed.len) {
            i += 1;
            continue;
        }
        if (ch == '`') {
            in_code = !in_code;
            continue;
        }
        if (ch == '|' and !in_code) {
            try cells.append(self.arena, replaceEscapedPipes(self.arena, trimmed[start..i]) catch return error.OutOfMemory);
            start = i + 1;
        }
    }
    try cells.append(self.arena, try replaceEscapedPipes(self.arena, trimmed[start..]));
    return cells.toOwnedSlice(self.arena);
}

fn parseAlignments(self: *Parser, line: []const u8) Error![]const Align {
    const cells = try splitCells(self, line);
    const alignments = try self.arena.alloc(Align, cells.len);
    for (cells, alignments) |cell, *alignment| {
        const value = std.mem.trim(u8, cell, " \t");
        const left = value.len > 0 and value[0] == ':';
        const right = value.len > 0 and value[value.len - 1] == ':';
        alignment.* = if (left and right) .center else if (right) .right else if (left) .left else .none;
    }
    return alignments;
}

test "joinInline turns a trailing backslash into the hard-break marker" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const joined = try joinInline(arena_state.allocator(), &.{ "one\\", "  two  ", "three" });
    try std.testing.expectEqualStrings("one\x01two three", joined);
}

test "splitCells keeps pipes inside code spans and escaped pipes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var parser: Parser = .{ .arena = arena_state.allocator(), .options = .{}, .headings = .empty, .links = .empty, .slugs = .empty };
    const cells = try splitCells(&parser, "| `a|b` | c\\|d | e |");
    try std.testing.expectEqual(@as(usize, 3), cells.len);
    try std.testing.expectEqualStrings(" `a|b` ", cells[0]);
    try std.testing.expectEqualStrings(" c|d ", cells[1]);
    const aligns = try parseAlignments(&parser, "| :-- | --: | :-: | --- |");
    try std.testing.expectEqualSlices(Align, &.{ .left, .right, .center, .none }, aligns);
}
