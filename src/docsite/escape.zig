//! HTML escaping shared by the site generator's modules.
//!
//! Two flavours exist on purpose, and both are kept byte-for-byte compatible with the copies they
//! replaced so a refactor cannot change a single published page:
//! * [`writeText`] escapes `<`, `>`, `&` and `"` — the page shell, the landing page and every
//!   generated listing use it;
//! * [`writeStrict`] additionally escapes `'` as `&#39;` — the Markdown renderer and the API
//!   reference use it, because their output lands inside single-quoted contexts too.

const std = @import("std");

/// Writes `text` with `<`, `>`, `&` and `"` replaced by their entities.
pub fn writeText(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        const entity: []const u8 = switch (ch) {
            '<' => "&lt;",
            '>' => "&gt;",
            '&' => "&amp;",
            '"' => "&quot;",
            else => continue,
        };
        if (i > start) try writer.writeAll(text[start..i]);
        try writer.writeAll(entity);
        start = i + 1;
    }
    if (start < text.len) try writer.writeAll(text[start..]);
}

/// Like [`writeText`], and also turns `'` into `&#39;`.
pub fn writeStrict(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        const entity: []const u8 = switch (ch) {
            '<' => "&lt;",
            '>' => "&gt;",
            '&' => "&amp;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        if (i > start) try writer.writeAll(text[start..i]);
        try writer.writeAll(entity);
        start = i + 1;
    }
    if (start < text.len) try writer.writeAll(text[start..]);
}

test "writeText escapes the four markup characters and keeps apostrophes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeText(&out.writer, "<a href=\"x\">Tom & Jerry's</a>");
    try std.testing.expectEqualStrings("&lt;a href=&quot;x&quot;&gt;Tom &amp; Jerry's&lt;/a&gt;", out.written());
}

test "writeStrict escapes apostrophes as well" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeStrict(&out.writer, "it's <b>&\"");
    try std.testing.expectEqualStrings("it&#39;s &lt;b&gt;&amp;&quot;", out.written());
}

test "both escapers pass multi-byte text through untouched" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeText(&out.writer, "日本語");
    try writeStrict(&out.writer, "テキスト");
    try std.testing.expectEqualStrings("日本語テキスト", out.written());
}
