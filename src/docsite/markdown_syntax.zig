//! Line-level Markdown syntax: the pure predicates the block renderer uses to classify a line
//! (fence, heading, list marker, table row, …) and a few small text helpers they share with the
//! inline renderer. No allocation except in [`replaceEscapedPipes`], no renderer state.

const std = @import("std");
const Allocator = std.mem.Allocator;
const i18n = @import("i18n.zig");
const escape = @import("escape.zig");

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

const inline_open_tags = [_][]const u8{ "br", "wbr", "kbd", "sub", "sup", "b", "i", "em", "strong", "code", "span", "mark", "small", "a", "img" };
const inline_close_tags = [_][]const u8{ "a", "span", "code", "b", "i", "em", "strong", "kbd", "sub", "sup", "mark", "small" };
const block_html_tags = [_][]const u8{ "details", "summary", "div", "table", "thead", "tbody", "tr", "th", "td", "picture", "figure", "figcaption", "p", "section" };

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn isLowerAscii(ch: u8) bool {
    return ch >= 'a' and ch <= 'z';
}

fn isSpaceOrTab(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn trimSpacesTabs(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

fn isAttrNameChar(ch: u8) bool {
    return isLowerAscii(ch) or ch == '-';
}

fn hasTag(list: []const []const u8, name: []const u8) bool {
    for (list) |tag| if (std.mem.eql(u8, tag, name)) return true;
    return false;
}

fn isCleanClosingTag(after_slash: []const u8, allowed: []const []const u8) bool {
    if (after_slash.len == 0 or !isLowerAscii(after_slash[0])) return false;
    var name_end: usize = 1;
    while (name_end < after_slash.len and (isLowerAscii(after_slash[name_end]) or std.ascii.isDigit(after_slash[name_end]))) : (name_end += 1) {}
    if (!hasTag(allowed, after_slash[0..name_end])) return false;
    for (after_slash[name_end..]) |ch| {
        if (!isSpaceOrTab(ch)) return false;
    }
    return true;
}

fn isDigitsOnly(val: []const u8) bool {
    if (val.len == 0) return false;
    for (val) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn isAllowedRel(val: []const u8) bool {
    var i: usize = 0;
    var count: usize = 0;
    while (i < val.len) {
        while (i < val.len and isSpaceOrTab(val[i])) : (i += 1) {}
        if (i >= val.len) break;
        const start = i;
        while (i < val.len and !isSpaceOrTab(val[i])) : (i += 1) {}
        const tok = val[start..i];
        if (!std.mem.eql(u8, tok, "noopener") and
            !std.mem.eql(u8, tok, "noreferrer") and
            !std.mem.eql(u8, tok, "nofollow"))
        {
            return false;
        }
        count += 1;
    }
    return count > 0;
}

fn isGlobalSafeAttr(attr: []const u8) bool {
    return std.mem.eql(u8, attr, "class") or
        std.mem.eql(u8, attr, "id") or
        std.mem.eql(u8, attr, "title") or
        std.mem.eql(u8, attr, "lang") or
        std.mem.eql(u8, attr, "dir");
}

fn isAllowedAttribute(tag: []const u8, attr: []const u8, val: []const u8) bool {
    if (isGlobalSafeAttr(attr)) return true;
    if (std.mem.eql(u8, tag, "a")) {
        if (std.mem.eql(u8, attr, "href")) {
            if (std.mem.indexOfScalar(u8, val, '&') != null) return false;
            return isSafeUrl(val, true);
        }
        if (std.mem.eql(u8, attr, "target")) {
            return std.mem.eql(u8, val, "_blank") or std.mem.eql(u8, val, "_self");
        }
        if (std.mem.eql(u8, attr, "rel")) return isAllowedRel(val);
        return false;
    }
    if (std.mem.eql(u8, tag, "img")) {
        if (std.mem.eql(u8, attr, "src")) {
            if (std.mem.indexOfScalar(u8, val, '&') != null) return false;
            return isSafeUrl(val, false);
        }
        if (std.mem.eql(u8, attr, "alt")) return true;
        if (std.mem.eql(u8, attr, "width") or std.mem.eql(u8, attr, "height")) return isDigitsOnly(val);
        if (std.mem.eql(u8, attr, "loading")) {
            return std.mem.eql(u8, val, "lazy") or std.mem.eql(u8, val, "eager");
        }
        return false;
    }
    if (std.mem.eql(u8, tag, "th") or std.mem.eql(u8, tag, "td")) {
        if (std.mem.eql(u8, attr, "colspan") or std.mem.eql(u8, attr, "rowspan")) return isDigitsOnly(val);
        if (std.mem.eql(u8, attr, "align")) {
            return std.mem.eql(u8, val, "left") or
                std.mem.eql(u8, val, "center") or
                std.mem.eql(u8, val, "right");
        }
        return false;
    }
    if (std.mem.eql(u8, tag, "details")) {
        if (std.mem.eql(u8, attr, "open")) {
            return std.mem.eql(u8, val, "open") or val.len == 0;
        }
        return false;
    }
    return false;
}

fn validateTagAttributes(tag: []const u8, rest_in: []const u8, allow_open_bool: bool) bool {
    var rest = trimSpacesTabs(rest_in);
    if (rest.len > 0 and rest[rest.len - 1] == '/') {
        rest = trimSpacesTabs(rest[0 .. rest.len - 1]);
    }
    var i: usize = 0;
    while (i < rest.len) {
        while (i < rest.len and isSpaceOrTab(rest[i])) : (i += 1) {}
        if (i >= rest.len) break;

        const name_start = i;
        while (i < rest.len and isAttrNameChar(rest[i])) : (i += 1) {}
        if (i == name_start) return false;
        const attr_name = rest[name_start..i];

        if (allow_open_bool and std.mem.eql(u8, attr_name, "open")) {
            if (i == rest.len) break;
            if (isSpaceOrTab(rest[i])) {
                while (i < rest.len and isSpaceOrTab(rest[i])) : (i += 1) {}
                if (i == rest.len) break;
                if (rest[i] != '=') continue;
            }
        }

        while (i < rest.len and isSpaceOrTab(rest[i])) : (i += 1) {}
        if (i >= rest.len or rest[i] != '=') return false;
        i += 1;
        while (i < rest.len and isSpaceOrTab(rest[i])) : (i += 1) {}
        if (i >= rest.len) return false;

        const quote = rest[i];
        if (quote != '"' and quote != '\'') return false;
        i += 1;

        const val_start = i;
        while (i < rest.len and rest[i] != quote) : (i += 1) {
            const ch = rest[i];
            if (ch < 0x20 or ch == 0x7f or ch == '<' or ch == '>' or ch == '`') return false;
        }
        if (i >= rest.len) return false;
        const val = rest[val_start..i];
        i += 1;
        if (i < rest.len and !isSpaceOrTab(rest[i])) return false;
        if (!isAllowedAttribute(tag, attr_name, val)) return false;
    }
    return true;
}

fn isAllowedOpenTag(inner: []const u8, allowed: []const []const u8, is_block: bool) bool {
    if (inner.len == 0 or !isLowerAscii(inner[0])) return false;
    var name_end: usize = 1;
    while (name_end < inner.len and (isLowerAscii(inner[name_end]) or std.ascii.isDigit(inner[name_end]))) : (name_end += 1) {}
    const tag = inner[0..name_end];
    if (!hasTag(allowed, tag)) return false;
    const rest = inner[name_end..];
    if (rest.len > 0) {
        if (rest[0] == '/') return trimSpacesTabs(rest[1..]).len == 0;
        if (!isSpaceOrTab(rest[0])) return false;
    }
    if (!is_block and (std.mem.eql(u8, tag, "br") or std.mem.eql(u8, tag, "wbr"))) {
        var trimmed = trimSpacesTabs(rest);
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
            trimmed = trimSpacesTabs(trimmed[0 .. trimmed.len - 1]);
        }
        return trimmed.len == 0;
    }
    const allow_open_bool = is_block and std.mem.eql(u8, tag, "details");
    return validateTagAttributes(tag, rest, allow_open_bool);
}

/// True when `raw` is a relative/fragment/query URL or uses `http://`, `https://`, or (when
/// `allow_mailto` is set) `mailto:`. Rejects control bytes, `\\`, and unsafe schemes.
pub fn isSafeUrl(raw: []const u8, allow_mailto: bool) bool {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return false;

    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    if (s[0] == '\\') return false;

    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (ch == ':') {
            const scheme = s[0..i];
            if (asciiEqlIgnoreCase(scheme, "http") or asciiEqlIgnoreCase(scheme, "https")) {
                return std.mem.startsWith(u8, s[i..], "://");
            }
            if (asciiEqlIgnoreCase(scheme, "mailto")) {
                return allow_mailto;
            }
            return false;
        }
        if (ch == '/' or ch == '?' or ch == '#') {
            if (ch == '#' and i > 0 and s[i - 1] == '&') return false;
            return true;
        }
        if (ch == '&') return false;
    }
    return true;
}

/// A line that opens or closes one of the structural raw HTML blocks the corpus uses
/// (`<details>`, `<summary>`, `<table>`, …).
pub fn isRawHtmlBlock(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len < 2 or trimmed[0] != '<') return false;
    const start: usize = if (trimmed[1] == '/') 2 else 1;
    if (start >= trimmed.len or !isLowerAscii(trimmed[start])) return false;
    var end: usize = start + 1;
    while (end < trimmed.len and (isLowerAscii(trimmed[end]) or std.ascii.isDigit(trimmed[end]))) : (end += 1) {}
    if (!hasTag(&block_html_tags, trimmed[start..end])) return false;
    if (end == trimmed.len) return true;
    const next = trimmed[end];
    return next == '>' or next == ' ' or next == '\t';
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

/// True for the small allow-list of inline tags (`<kbd>`, `<br>`, `<a>`, …) with validated
/// attributes passed through verbatim.
pub fn isSafeInlineHtml(inner: []const u8) bool {
    if (inner.len == 0) return false;
    if (inner[0] == '/') return isCleanClosingTag(inner[1..], &inline_close_tags);
    return isAllowedOpenTag(inner, &inline_open_tags, false);
}

/// True for a safe inline tag or a safe structural block open/close tag (`<details>`, `<table>`, …).
pub fn isSafeHtmlTag(inner: []const u8) bool {
    if (isSafeInlineHtml(inner)) return true;
    if (inner.len == 0) return false;
    if (inner[0] == '/') return isCleanClosingTag(inner[1..], &block_html_tags);
    return isAllowedOpenTag(inner, &block_html_tags, true);
}

/// Writes one raw-HTML block line, keeping allow-listed tags with safe attributes and escaping
/// everything else (`<script>`, `<iframe>`, event handlers, stray brackets, multi-line tags).
pub fn writeSanitizedHtmlLine(out: *std.Io.Writer, line: []const u8) Error!void {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '<') {
            if (std.mem.indexOfScalarPos(u8, line, i + 1, '>')) |close| {
                const inner = line[i + 1 .. close];
                if (isSafeHtmlTag(inner)) {
                    try out.writeAll(line[i .. close + 1]);
                    i = close + 1;
                    continue;
                }
                try escape.writeStrict(out, line[i .. close + 1]);
                i = close + 1;
                continue;
            }
            try out.writeAll("&lt;");
            i += 1;
            continue;
        }
        if (line[i] == '>') {
            try out.writeAll("&gt;");
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < line.len and line[end] != '<' and line[end] != '>') : (end += 1) {}
        try out.writeAll(line[i..end]);
        i = end;
    }
}

/// True for `<https://…>` autolinks without whitespace, quotes, or angle brackets.
pub fn isAutolink(inner: []const u8) bool {
    if (!std.mem.startsWith(u8, inner, "http://") and !std.mem.startsWith(u8, inner, "https://")) return false;
    for (inner) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == '"' or ch == '\'' or ch == '<' or ch == '>') return false;
    }
    return isSafeUrl(inner, false);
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
