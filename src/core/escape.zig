//! Context-specific escaping and validation for generated text formats.

const std = @import("std");
const testing = std.testing;
const Writer = std.Io.Writer;

fn hasAsciiControl(text: []const u8) bool {
    for (text) |ch| if (ch < 0x20 or ch == 0x7f) return true;
    return false;
}

/// Requires a single UTF-8 Desktop Entry value without ASCII control characters.
pub fn validateDesktopValue(raw: []const u8) error{InvalidDesktopValue}!void {
    if (hasAsciiControl(raw) or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidDesktopValue;
}

/// Writes a validated Desktop Entry value, escaping backslashes and leading spaces.
/// Does not write a key or delimiter, or interpret list separators.
pub fn writeDesktopValue(w: *Writer, raw: []const u8) (Writer.Error || error{InvalidDesktopValue})!void {
    try validateDesktopValue(raw);
    const trimmed = std.mem.trimStart(u8, raw, " ");
    for (0..raw.len - trimmed.len) |_| try w.writeAll("\\s");
    var parts = std.mem.splitScalar(u8, trimmed, '\\');
    try w.writeAll(parts.first());
    while (parts.next()) |part| {
        try w.writeAll("\\\\");
        try w.writeAll(part);
    }
}

fn validControlValue(value: []const u8, multiline: bool) bool {
    for (value) |ch| {
        if (ch == '\r' or ch == 0 or (ch == '\n' and !multiline)) return false;
    }
    return true;
}

/// Writes one Debian control field (`Key: value\n`). Rejects invalid keys and CR, LF or NUL in values.
pub fn writeControlField(w: *Writer, key: []const u8, value: []const u8) (Writer.Error || error{InvalidControlField})!void {
    if (key.len == 0 or key[0] == '#' or key[0] == '-') return error.InvalidControlField;
    for (key) |ch| if (ch <= ' ' or ch >= 0x7f or ch == ':') return error.InvalidControlField;
    if (!validControlValue(value, false)) return error.InvalidControlField;
    try w.print("{s}: {s}\n", .{ key, value });
}

/// Writes a Debian `Description` with a nonblank synopsis and space-prefixed continuations.
/// Empty or whitespace-only continuations use Debian's ` .` spelling. CR and NUL are invalid.
pub fn writeControlDescription(w: *Writer, text: []const u8) (Writer.Error || error{InvalidControlField})!void {
    if (!validControlValue(text, true)) return error.InvalidControlField;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const synopsis = lines.first();
    if (std.mem.trim(u8, synopsis, " \t").len == 0) return error.InvalidControlField;
    try writeControlField(w, "Description", synopsis);
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t").len == 0) {
            try w.writeAll(" .\n");
        } else {
            try w.print(" {s}\n", .{line});
        }
    }
}

const Markup = enum { html, html_strict, xml };

fn writeMarkup(w: *Writer, text: []const u8, comptime format: Markup) Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        const entity: []const u8 = switch (ch) {
            '<' => "&lt;",
            '>' => "&gt;",
            '&' => "&amp;",
            '"' => "&quot;",
            '\'' => switch (format) {
                .html => continue,
                .html_strict => "&#39;",
                .xml => "&apos;",
            },
            else => continue,
        };
        if (i > start) try w.writeAll(text[start..i]);
        try w.writeAll(entity);
        start = i + 1;
    }
    if (start < text.len) try w.writeAll(text[start..]);
}

fn validateXmlText(text: []const u8) error{InvalidXmlText}!void {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidXmlText;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        '\t', '\n', '\r', 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff => {},
        else => return error.InvalidXmlText,
    };
}

/// Writes XML 1.0 text with all five predefined entities escaped. Rejects invalid XML characters.
pub fn writeXmlText(w: *Writer, text: []const u8) (Writer.Error || error{InvalidXmlText})!void {
    try validateXmlText(text);
    try writeMarkup(w, text, .xml);
}

/// Writes one escaped `<key>…</key><string>…</string>` plist entry, indented and LF-terminated.
pub fn writePlistString(w: *Writer, key: []const u8, value: []const u8) (Writer.Error || error{InvalidXmlText})!void {
    try validateXmlText(key);
    try validateXmlText(value);
    try w.writeAll("  <key>");
    try writeMarkup(w, key, .xml);
    try w.writeAll("</key><string>");
    try writeMarkup(w, value, .xml);
    try w.writeAll("</string>\n");
}

/// Validates single-line UTF-8 input to [`writeZigString`] without writing it.
pub fn validateZigString(raw: []const u8) error{InvalidZigString}!void {
    if (hasAsciiControl(raw) or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidZigString;
}

/// Writes a quoted Zig/ZON literal, escaping quotes and backslashes. Rejects ASCII controls and invalid UTF-8.
pub fn writeZigString(w: *Writer, raw: []const u8) (Writer.Error || error{InvalidZigString})!void {
    try validateZigString(raw);
    try w.writeByte('"');
    try writeZigContent(w, raw);
    try w.writeByte('"');
}

/// Writes escaped Zig literal contents when the caller already supplies the surrounding quotes.
pub fn writeZigStringContent(w: *Writer, raw: []const u8) (Writer.Error || error{InvalidZigString})!void {
    try validateZigString(raw);
    try writeZigContent(w, raw);
}

fn writeZigContent(w: *Writer, raw: []const u8) Writer.Error!void {
    for (raw) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        else => try w.writeByte(ch),
    };
}

/// Writes HTML text with `<`, `>`, `&` and `"` escaped.
pub fn writeHtmlText(w: *Writer, text: []const u8) Writer.Error!void {
    try writeMarkup(w, text, .html);
}

/// Writes HTML text as in [`writeHtmlText`], additionally escaping apostrophes.
pub fn writeHtmlStrict(w: *Writer, text: []const u8) Writer.Error!void {
    try writeMarkup(w, text, .html_strict);
}

/// Writes the contents of a quoted HTML attribute, escaping both kinds of quotes and markup.
pub fn writeHtmlAttr(w: *Writer, text: []const u8) Writer.Error!void {
    try writeHtmlStrict(w, text);
}

/// Writes a quoted URL attribute's contents. Rejects ASCII controls and the `javascript:`,
/// `vbscript:` and `data:` schemes, ignoring ASCII case and leading spaces.
/// This is attribute escaping, not a navigation allowlist or a network URL validator.
pub fn writeUrlAttr(w: *Writer, url: []const u8) (Writer.Error || error{UnsafeUrl})!void {
    // Browsers can strip controls and leading spaces before recognizing a scheme.
    if (hasAsciiControl(url)) return error.UnsafeUrl;
    const trimmed = std.mem.trimStart(u8, url, " ");
    for ([_][]const u8{ "javascript:", "vbscript:", "data:" }) |scheme| {
        if (trimmed.len >= scheme.len and std.ascii.eqlIgnoreCase(trimmed[0..scheme.len], scheme)) return error.UnsafeUrl;
    }
    try writeHtmlAttr(w, url);
}

test "desktop values preserve Unicode, escape backslashes and leading spaces, and reject controls" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeDesktopValue(&out.writer, "  日本語\\n=ok");
    try testing.expectEqualStrings("\\s\\s日本語\\\\n=ok", out.written());
    for ([_][]const u8{ "\n", "\r", "\x00", "\t", "\x7f", "\xff" }) |bad| {
        try testing.expectError(error.InvalidDesktopValue, validateDesktopValue(bad));
        try testing.expectError(error.InvalidDesktopValue, writeDesktopValue(&out.writer, bad));
    }
    try testing.expectEqualStrings("\\s\\s日本語\\\\n=ok", out.written());
}

test "Debian fields validate names and cannot inject new lines or stanzas" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeControlField(&out.writer, "X-Test", "a:b");
    for ([_][]const u8{ "", "A B", "Bad:Key", "X\nField", "#Comment", "-Field", "X\x7f" }) |bad| {
        try testing.expectError(error.InvalidControlField, writeControlField(&out.writer, bad, "ok"));
    }
    for ([_][]const u8{ "ok\nNext: bad", "ok\rNext: bad", "ok\x00bad" }) |bad| {
        try testing.expectError(error.InvalidControlField, writeControlField(&out.writer, "Name", bad));
    }
    try testing.expectEqualStrings("X-Test: a:b\n", out.written());
}

test "Debian descriptions pad continuations and mark blank lines" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeControlDescription(&out.writer, "short\nName: text\n\n \t\n last\n");
    try testing.expectError(error.InvalidControlField, writeControlDescription(&out.writer, "ok\nbad\x00"));
    try testing.expectError(error.InvalidControlField, writeControlDescription(&out.writer, "ok\nbad\r"));
    try testing.expectEqualStrings("Description: short\n Name: text\n .\n .\n  last\n .\n", out.written());
}

test "plist escapes both key and value and rejects malformed XML text" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writePlistString(&out.writer, "k<>", "日本語&\"'\t");
    for ([_][]const u8{ "bad\x00", "bad\x1b", "\xff", "\u{fffe}", "\u{ffff}" }) |bad| {
        try testing.expectError(error.InvalidXmlText, writeXmlText(&out.writer, bad));
        try testing.expectError(error.InvalidXmlText, writePlistString(&out.writer, "ok", bad));
    }
    try testing.expectEqualStrings("  <key>k&lt;&gt;</key><string>日本語&amp;&quot;&apos;\t</string>\n", out.written());
}

test "Zig literal writer quotes safely, preserves UTF-8, and rejects controls" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeZigString(&out.writer, "a\"日本語\\");
    for ([_][]const u8{ "bad\n", "bad\r", "bad\x00", "\x7f", "\xff" }) |bad| {
        try testing.expectError(error.InvalidZigString, writeZigString(&out.writer, bad));
    }
    try testing.expectEqualStrings("\"a\\\"日本語\\\\\"", out.written());
}

test "HTML text, strict text and quoted attributes keep distinct escaping contracts" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeHtmlText(&out.writer, "<&>\"'日本語");
    try writeHtmlStrict(&out.writer, "<&>\"'日本語");
    try writeHtmlAttr(&out.writer, "<&>\"'日本語");
    const strict = "&lt;&amp;&gt;&quot;&#39;日本語";
    try testing.expectEqualStrings("&lt;&amp;&gt;&quot;'日本語" ++ strict ++ strict, out.written());
}

test "URL attributes reject script schemes and browser-stripped control bytes" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for ([_][]const u8{ "JaVaScRiPt:x", "  vBsCrIpT:x", "DATA:text/html,x", "java\tscript:x", "\x00javascript:x", "java\nscript:x" }) |bad| {
        try testing.expectError(error.UnsafeUrl, writeUrlAttr(&out.writer, bad));
    }
    try testing.expectEqualStrings("", out.written());
    try writeUrlAttr(&out.writer, "a.html?x=1&y=\"a'b\"");
    try writeUrlAttr(&out.writer, "https://example.org/data:ok");
    try writeUrlAttr(&out.writer, "java&#115;cript:x");
    try testing.expectEqualStrings("a.html?x=1&amp;y=&quot;a&#39;b&quot;https://example.org/data:okjava&amp;#115;cript:x", out.written());
}

test "writers propagate output errors" {
    var buf: [0]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try testing.expectError(error.WriteFailed, writeDesktopValue(&w, "a"));
    try testing.expectError(error.WriteFailed, writeControlField(&w, "Name", "a"));
    try testing.expectError(error.WriteFailed, writeControlDescription(&w, "a"));
    try testing.expectError(error.WriteFailed, writePlistString(&w, "Name", "a"));
    try testing.expectError(error.WriteFailed, writeZigString(&w, "a"));
    try testing.expectError(error.WriteFailed, writeUrlAttr(&w, "a"));
}
