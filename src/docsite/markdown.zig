//! `M5-06` documentation site — a self-contained Markdown renderer.
//!
//! The repository docs are the corpus: GFM-ish tables, nested lists, task lists, fenced code with
//! info strings, block quotes, rules and a handful of raw HTML blocks. This module renders exactly
//! that subset (plus the usual inline spans) into HTML and reports the headings/links it saw so the
//! site builder can build a table of contents and *verify* every internal link.
//!
//! Design rules:
//! * `std` only — the doc site is built by `./zigw build docs` on a cold container.
//! * No allocation outside the `arena` the caller passes in, so a page render never leaks.
//! * Everything is a pure function of the input bytes: the same Markdown always produces the same
//!   HTML (that is what makes the link check and the diff in CI meaningful).

const std = @import("std");
const Allocator = std.mem.Allocator;
const syntax = @import("markdown_syntax.zig");
const text_mod = @import("markdown_text.zig");
const types = @import("markdown_types.zig");
const inline_ = @import("markdown_inline.zig");
const blocks = @import("markdown_blocks.zig");

/// `std.Io.Writer.Allocating` reports an allocation failure as `error.WriteFailed`, so the internal
/// helpers declare it alongside `OutOfMemory`; [`render`] narrows it back to `OutOfMemory` (which is
/// what it really means) at the public boundary.
const Error = syntax.Error;

// The renderer is split by layer — `markdown_syntax.zig` (line predicates), `markdown_inline.zig`
// (renderer state + inline spans), `markdown_blocks.zig` (block structure), `markdown_text.zig`
// (slugs, escaping, plain text) — and `markdown_types.zig` holds the data types. This file is the
// public surface: the types are re-exported so every caller keeps writing `markdown.Heading`.

/// See [`markdown_types.RenderOptions`].
pub const RenderOptions = types.RenderOptions;
/// One resolved `` `Name` `` → `href` (site-relative) pair.
pub const Xref = types.Xref;
/// See [`markdown_types.Rewrite`].
pub const Rewrite = types.Rewrite;
/// See [`markdown_types.Heading`].
pub const Heading = types.Heading;
/// See [`markdown_types.Link`].
pub const Link = types.Link;
/// See [`markdown_types.Document`].
pub const Document = types.Document;
/// GitHub-style anchor: lowercase ASCII, spaces to `-`, drop punctuation, keep every non-ASCII byte.
pub const slugify = text_mod.slugify;
/// `text` with the HTML-significant characters replaced by entities, as a new slice.
pub const escapeHtml = text_mod.escapeHtml;

/// Renders one Markdown document. Every returned slice lives in `arena`.
pub fn render(arena: Allocator, source: []const u8, options: RenderOptions) Allocator.Error!Document {
    var parser: inline_.Parser = .{
        .arena = arena,
        .options = options,
        .headings = .empty,
        .links = .empty,
        .slugs = .empty,
    };

    const lines = splitLines(arena, source) catch return error.OutOfMemory;

    var html: std.Io.Writer.Allocating = .init(arena);
    defer html.deinit();
    {
        const out = &html.writer;
        // `Allocating` can only fail with `WriteFailed`, which *is* an allocation failure.
        blocks.renderBlocks(&parser, out, lines) catch return error.OutOfMemory;
    }

    const rendered = try html.toOwnedSlice();

    return .{
        .html = rendered,
        .headings = try parser.headings.toOwnedSlice(arena),
        .links = try parser.links.toOwnedSlice(arena),
        .plain = if (options.compute_plain) text_mod.plainText(arena, rendered) catch return error.OutOfMemory else "",
    };
}

fn splitLines(arena: Allocator, source: []const u8) Error![]const []const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| {
        const trimmed = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        try list.append(arena, trimmed);
    }
    return list.toOwnedSlice(arena);
}

test {
    _ = syntax;
    _ = text_mod;
    _ = types;
    _ = inline_;
    _ = blocks;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectRender(expected: []const u8, source: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try render(arena, source, .{});
    try testing.expectEqualStrings(expected, doc.html);
}

fn renderIn(arena: Allocator, source: []const u8) !Document {
    return render(arena, source, .{});
}

test "paragraphs, emphasis, code spans and escaping" {
    try expectRender(
        "<p>Hello <strong>bold</strong> and <em>italic</em> with <code>a &lt; b</code>.</p>\n",
        "Hello **bold** and *italic* with `a < b`.",
    );
    try expectRender("<p>5 &gt; 3 &amp; 2 &lt; 4</p>\n", "5 > 3 & 2 < 4");
}

test "headings get GitHub-compatible unique anchors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try renderIn(arena,
        \\# Top
        \\## `build.zig` ヘルパー
        \\## `build.zig` ヘルパー
        \\### 日本語 見出し
    );
    try testing.expectEqual(@as(usize, 4), doc.headings.len);
    try testing.expectEqual(@as(u8, 1), doc.headings[0].level);
    try testing.expectEqualStrings("top", doc.headings[0].id);
    try testing.expectEqualStrings("buildzig-ヘルパー", doc.headings[1].id);
    try testing.expectEqualStrings("buildzig-ヘルパー-1", doc.headings[2].id);
    try testing.expectEqualStrings("日本語-見出し", doc.headings[3].id);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<h2 id=\"top\"") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "id=\"buildzig-ヘルパー-1\"") != null);
}

test "fenced code keeps its bytes and reports the language" {
    try expectRender(
        "<pre class=\"code\"><code class=\"language-zig\">const a = 1 &lt; 2;\n\nline two</code></pre>\n",
        "```zig\nconst a = 1 < 2;\n\nline two\n```",
    );
    try expectRender(
        "<pre class=\"code\"><code>plain</code></pre>\n",
        "~~~\nplain\n~~~",
    );
}

test "GFM tables honour alignment and escaped pipes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try renderIn(arena,
        \\| Name | Value | Note |
        \\| :--- | ---: | :-: |
        \\| `a\|b` | 1 | plain |
    );
    try testing.expect(std.mem.indexOf(u8, doc.html, "<th style=\"text-align:left\">Name</th>") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<th style=\"text-align:right\">Value</th>") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<th style=\"text-align:center\">Note</th>") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<code>a|b</code>") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<td style=\"text-align:right\">1</td>") != null);
}

test "nested lists, ordered lists and task list checkboxes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try renderIn(arena,
        \\- parent
        \\  - child
        \\- [x] done
        \\- [ ] todo
        \\
        \\1. first
        \\2. second
    );
    try testing.expect(std.mem.indexOf(u8, doc.html, "<li>\n<p>parent</p>\n<ul>\n<li><span class=\"li-text\">child</span></li>\n</ul>\n</li>") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<input type=\"checkbox\" disabled checked") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<input type=\"checkbox\" disabled aria-label=\"todo\"") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<ol>\n<li><span class=\"li-text\">first</span></li>") != null);
}

test "block quotes, rules and raw HTML blocks" {
    try expectRender(
        "<blockquote>\n<p>quoted <em>text</em></p>\n</blockquote>\n<hr />\n",
        "> quoted *text*\n\n---",
    );
    try expectRender(
        "<details>\n<summary>more</summary>\nbody\n</details>\n",
        "<details>\n<summary>more</summary>\nbody\n</details>",
    );
}

test "relative .md links become .html and external links open in a new tab" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try renderIn(arena,
        \\See [the ADR](../decisions/0017-build-tools.md#4-結果) and [Tauri](https://tauri.app).
    );
    try testing.expect(std.mem.indexOf(u8, doc.html, "href=\"../decisions/0017-build-tools.html#4-結果\"") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "href=\"https://tauri.app\" target=\"_blank\" rel=\"noopener\"") != null);

    try testing.expectEqual(@as(usize, 2), doc.links.len);
    try testing.expectEqualStrings("../decisions/0017-build-tools.html#4-結果", doc.links[0].href);
    try testing.expectEqualStrings("https://tauri.app", doc.links[1].href);
}

test "images, autolinks and inline HTML pass through" {
    try expectRender(
        "<p><img src=\"a.png\" alt=\"alt text\" loading=\"lazy\" /> and <kbd>Ctrl</kbd> plus <a href=\"https://x.dev\" target=\"_blank\" rel=\"noopener\">https://x.dev</a></p>\n",
        "![alt text](a.png) and <kbd>Ctrl</kbd> plus <https://x.dev>",
    );
}

test "emphasis may span a line break" {
    // Hard-wrapped prose is the normal case in this repository; GitHub lets `**` close on the next
    // line, and so must the site.
    try expectRender("<p><strong>bold text</strong></p>\n", "**bold\ntext**");
    try expectRender("<p>a <strong>bold span</strong></p>\n", "a **bold\nspan**");
    try expectRender("<p>a <code>x y</code> span</p>\n", "a `x\ny` span");
    // A bullet that wraps keeps its emphasis too.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const doc = try render(arena_state.allocator(), "- one **two\n  three** four\n", .{});
    try std.testing.expect(std.mem.indexOf(u8, doc.html, "<strong>two three</strong>") != null);
}

test "hard breaks with a trailing backslash" {
    try expectRender("<p>line one<br />line two</p>\n", "line one\\\nline two");
}

test "plain text strips markup for the search index" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try renderIn(arena, "# Title\n\nSome **bold** text & a [link](x.md).\n");
    try testing.expect(std.mem.indexOf(u8, doc.plain, "Title") != null);
    try testing.expect(std.mem.indexOf(u8, doc.plain, "Title Some bold text & a link.") != null);
    try testing.expect(std.mem.indexOf(u8, doc.plain, "<") == null);
}

test "slugify keeps CJK and folds ASCII punctuation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "Hello World", .expected = "hello-world" },
        .{ .input = "`a/b` and (c)", .expected = "ab-and-c" },
        .{ .input = "決定事項 2.1", .expected = "決定事項-21" },
        .{ .input = "---", .expected = "section" },
    };
    for (cases) |case| {
        const slug = try slugify(arena, case.input);
        try testing.expectEqualStrings(case.expected, slug);
    }
}

test "render is deterministic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "# A\n\n- one\n- two\n\n| a | b |\n|---|---|\n| 1 | 2 |\n";
    const first = try renderIn(arena, source);
    const second = try renderIn(arena, source);
    try testing.expectEqualStrings(first.html, second.html);
}

test "blockquote admonitions keep the marker out of the text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try render(arena, "> [!NOTE]\n> ここに注意。\n", .{});
    // The label is chrome, not prose: it follows the page's language, not the source text's.
    const en = try render(arena, "> [!TIP]\n> Read this.\n", .{ .lang = .en });
    try testing.expect(std.mem.indexOf(u8, en.html, ">Tip<") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.html, "class=\"admonition\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc.html, "[!NOTE]") == null);
    try std.testing.expect(std.mem.indexOf(u8, doc.html, "ここに注意。") != null);
}

test "compute_plain = false skips plain text while keeping html, headings and links" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = try render(arena, "# Title\n\nSome **bold** text and [a link](x.md).\n", .{ .compute_plain = false });
    try testing.expectEqualStrings("", doc.plain);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<strong>bold</strong>") != null);
    try testing.expectEqual(@as(usize, 1), doc.headings.len);
    try testing.expectEqualStrings("Title", doc.headings[0].text);
    try testing.expectEqual(@as(usize, 1), doc.links.len);
    try testing.expectEqualStrings("x.html", doc.links[0].href);
}
