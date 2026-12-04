//! Markdown → HTML for one page: the directive preprocessor (`<!-- learn-path -->`,
//! `<!-- framework-picker -->`, `<!-- source: … -->`), the renderer entry point, the
//! "API mentioned on this page" footer and the small writers the generated pages share.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const markdown = @import("markdown.zig");
const xref_index = @import("links.zig");
const paths = @import("paths.zig");
const i18n = @import("i18n.zig");
const learn_path = @import("learn_path.zig");
const frameworks = @import("frameworks.zig");

/// Renders one source file into `out` (no link rewrites).
///
/// Two directives exist, both expanded *before* the Markdown renderer sees the page:
/// * `<!-- learn-path -->` → the five-step list from `learn_path.zig`;
/// * `<!-- framework-picker -->` → the bilingual library chooser from `frameworks.zig`;
/// * `<!-- source: path -->` → a localised "source" caption for the example snippet below it.
///
/// A line that is *only* the marker is replaced; a marker mentioned inline (inside backticks, in
/// prose) is left alone so the docs that describe this mechanism do not expand it. Pages without a
/// marker line are returned untouched (no copy), so the hot path is unchanged.
fn expandDirectives(arena: Allocator, bytes: []const u8, lang: i18n.Lang) ![]const u8 {
    const learn_marker = "<!-- learn-path -->";
    const picker_marker = "<!-- framework-picker -->";
    const source_prefix = "<!-- source:";
    var found_learn = false;
    var found_picker = false;
    var found_source = false;
    var probe = std.mem.splitScalar(u8, bytes, '\n');
    while (probe.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, learn_marker)) found_learn = true;
        if (std.mem.eql(u8, trimmed, picker_marker)) found_picker = true;
        if (std.mem.startsWith(u8, trimmed, source_prefix)) found_source = true;
    }
    if (!found_learn and !found_picker and !found_source) return bytes;

    const list = if (found_learn)
        try learn_path.markdownList(arena, switch (lang) {
            .ja => .ja,
            .en => .en,
        })
    else
        "";
    const picker = if (found_picker) try frameworks.pickerMarkdown(arena, lang) else "";

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writer.writeAll("\n");
        first = false;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, learn_marker)) {
            // `markdownList` ends each item with a newline; keep the blank line that preceded the
            // marker so the list stays a separate block.
            try out.writer.writeAll(list);
        } else if (std.mem.eql(u8, trimmed, picker_marker)) {
            try out.writer.writeAll(picker);
        } else if (std.mem.startsWith(u8, trimmed, source_prefix) and std.mem.endsWith(u8, trimmed, "-->")) {
            // `<!-- source: path -->` marks the fenced snippet that follows. check-docs.py rule 15
            // verifies that snippet against the committed example; the reader sees a caption
            // instead of an implementation detail. The trailing newline keeps the fence a
            // separate block.
            const inner = std.mem.trim(u8, trimmed[source_prefix.len .. trimmed.len - 3], " \t");
            const caption = if (lang == .ja) "出典" else "Source";
            try out.writer.print("> **{s}**: `{s}`\n", .{ caption, inner });
        } else {
            try out.writer.writeAll(line);
        }
    }
    return out.toOwnedSlice();
}

pub fn renderInto(arena: Allocator, cwd: Io.Dir, io: Io, out: anytype, index: *const xref_index.Index) !void {
    try renderIntoWithRewrites(arena, cwd, io, out, &.{}, index);
}

pub fn renderIntoWithRewrites(arena: Allocator, cwd: Io.Dir, io: Io, out: anytype, rewrites: []const markdown.Rewrite, index: *const xref_index.Index) !void {
    const bytes = cwd.readFileAlloc(io, out.source, arena, .limited(8 * 1024 * 1024)) catch |err| {
        std.debug.print("docsite: cannot read {s}: {t}\n", .{ out.source, err });
        return err;
    };

    // `<!-- learn-path -->` is the one directive a page may contain: the four beginner steps are
    // expanded from `learn_path.zig`, the same table the step rail renders. One edit to that table
    // moves both, and the links stay relative so the link checker verifies them like any other.
    const content = try expandDirectives(arena, bytes, out.lang);

    var xrefs: std.ArrayListUnmanaged(markdown.Xref) = .empty;
    const document = try markdown.render(arena, content, .{
        .page = out.href,
        .lang = out.lang,
        .rewrites = rewrites,
        .linker = index,
        .xrefs = &xrefs,
    });

    var toc_list: std.ArrayListUnmanaged(markdown.Heading) = .empty;
    for (document.headings) |heading| {
        if (heading.level == 2 or heading.level == 3) try toc_list.append(arena, heading);
    }

    out.title = try pageTitle(arena, document.headings, out.source);
    out.document = document;
    out.toc = try toc_list.toOwnedSlice(arena);
    out.xrefs = try xrefs.toOwnedSlice(arena);
}

pub fn renderRelatedApi(arena: Allocator, page_href: []const u8, lang: i18n.Lang, xrefs: []const markdown.Xref) ![]const u8 {
    if (xrefs.len == 0) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;
    const title = switch (lang) {
        .ja => "このページに出てくる API",
        .en => "API mentioned on this page",
    };
    try w.print("<aside class=\"related\"><h2>{s}</h2><ul>", .{title});
    var seen: usize = 0;
    outer: for (xrefs) |xref| {
        for (xrefs[0..seen]) |earlier| {
            if (std.mem.eql(u8, earlier.href, xref.href)) continue :outer;
        }
        seen += 1;
        try w.print("<li><a href=\"{s}\"><code>{s}</code></a></li>", .{
            try paths.relativeHref(arena, page_href, xref.href),
            xref.name,
        });
        if (seen >= 24) break;
    }
    try w.writeAll("</ul></aside>\n");
    return out.toOwnedSlice();
}

fn pageTitle(arena: Allocator, headings: []const markdown.Heading, source_path: []const u8) ![]const u8 {
    for (headings) |heading| {
        if (heading.level == 1) return heading.text;
    }
    // Fall back to the file name so the sidebar always has something readable.
    const base = std.fs.path.basename(source_path);
    return arena.dupe(u8, base[0 .. base.len - 3]);
}

pub fn countWords(plain: []const u8) usize {
    var words: usize = 0;
    var in_word = false;
    for (plain) |ch| {
        if (ch < 0x80 and std.ascii.isWhitespace(ch)) {
            if (in_word) words += 1;
            in_word = false;
            continue;
        }
        if (ch >= 0x80) {
            // CJK: every multi-byte character counts as one word.
            if (in_word) words += 1;
            in_word = false;
            words += 1;
            continue;
        }
        in_word = true;
    }
    if (in_word) words += 1;
    return words;
}

pub fn writeInDir(io: Io, arena: Allocator, dir: Io.Dir, sub_path: []const u8, data: []const u8) !void {
    if (std.mem.lastIndexOfScalar(u8, sub_path, '/')) |slash| {
        if (slash > 0) try dir.createDirPath(io, sub_path[0..slash]);
    }
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
    _ = arena;
}

pub fn writeEscaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '&' => try w.writeAll("&amp;"),
            '"' => try w.writeAll("&quot;"),
            else => try w.writeByte(ch),
        }
    }
}

test "the learn-path directive expands only on its own line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A marker alone on a line becomes the step list.
    const expanded = try expandDirectives(arena, "# Hub\n\n<!-- learn-path -->\n\nDone.\n", .ja);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "1. **[はじめての ziggurats](start.html)**") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "<!-- learn-path -->") == null);

    // A marker quoted inline (as the writing guide does) is left verbatim.
    const quoted = "Write `<!-- learn-path -->` on its own line.\n";
    try std.testing.expectEqualStrings(quoted, try expandDirectives(arena, quoted, .en));

    // No marker at all: the input slice is returned as-is, not copied.
    const plain = "# No marker\n";
    const same = try expandDirectives(arena, plain, .ja);
    try std.testing.expect(same.ptr == plain.ptr);
}

test "the framework-picker directive expands to a bilingual ten-row chooser" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ja = try expandDirectives(arena, "# Hub\n\n<!-- framework-picker -->\n\nDone.\n", .ja);
    try std.testing.expect(std.mem.indexOf(u8, ja, "<!-- framework-picker -->") == null);
    try std.testing.expect(std.mem.indexOf(u8, ja, "ライブラリ") != null);
    try std.testing.expect(std.mem.indexOf(u8, ja, "counter-solidstart.md") != null);
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, ja, "]("));

    const en = try expandDirectives(arena, "# Hub\n\n<!-- framework-picker -->\n\nDone.\n", .en);
    try std.testing.expect(std.mem.indexOf(u8, en, "| Library | Version | Build | State |") != null);
    try std.testing.expect(std.mem.indexOf(u8, en, "No framework (plain JS)") != null);
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, en, "]("));

    // Both directives can live on the same page, and an inline mention stays verbatim.
    const both = try expandDirectives(arena, "<!-- learn-path -->\n\n<!-- framework-picker -->\n\nWrite `<!-- framework-picker -->` on its own line.\n", .ja);
    try std.testing.expect(std.mem.indexOf(u8, both, "**[はじめての ziggurats](start.html)**") != null);
    try std.testing.expect(std.mem.indexOf(u8, both, "counter-react.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, both, "Write `<!-- framework-picker -->`") != null);
}

test "a source marker becomes a localised caption and keeps the following fence separated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ja = try expandDirectives(arena, "<!-- source: examples/frameworks/react/src/main.jsx -->\n```jsx\nconst a = 1;\n```\n", .ja);
    try std.testing.expect(std.mem.indexOf(u8, ja, "> **出典**: `examples/frameworks/react/src/main.jsx`") != null);
    try std.testing.expect(std.mem.indexOf(u8, ja, "<!-- source:") == null);
    try std.testing.expect(std.mem.indexOf(u8, ja, "```jsx\nconst a = 1;") != null);

    const en = try expandDirectives(arena, "<!-- source: examples/frameworks/react/src/main.jsx -->\n```jsx\nconst a = 1;\n```\n", .en);
    try std.testing.expect(std.mem.indexOf(u8, en, "> **Source**: `examples/frameworks/react/src/main.jsx`") != null);
}
