//! Renderer state and inline spans: the [`Parser`] that `markdown.render` drives, with everything
//! that happens *inside* a block — emphasis, code spans (and their promotion to cross-reference
//! links), links, images, autolinks, safe inline HTML and heading slugs.
//!
//! The block-level structure (paragraphs, lists, tables, fences, quotes) lives in
//! `markdown_blocks.zig` and calls into this file; nothing here calls back, which keeps the import
//! graph a DAG.

const std = @import("std");
const Allocator = std.mem.Allocator;
const paths = @import("paths.zig");
const syntax = @import("markdown_syntax.zig");
const text_mod = @import("markdown_text.zig");
const types = @import("markdown_types.zig");
const escape = @import("escape.zig");

const Error = syntax.Error;
const RenderOptions = types.RenderOptions;
const Heading = types.Heading;
const Link = types.Link;
const hard_break = syntax.hard_break;
const countRun = syntax.countRun;
const trimCodeSpan = syntax.trimCodeSpan;
const isSafeInlineHtml = syntax.isSafeInlineHtml;
const isAutolink = syntax.isAutolink;
const isExternal = syntax.isExternal;
const findClosingBracket = syntax.findClosingBracket;
const slugify = text_mod.slugify;
const decodeEntities = text_mod.decodeEntities;
const writeEscaped = escape.writeStrict;

/// Per-render state. One parser renders one document; every allocation goes to `arena`.
pub const Parser = struct {
    /// Owns every slice the render produces.
    arena: Allocator,
    /// The caller's [`RenderOptions`].
    options: RenderOptions,
    /// Headings seen so far, in document order.
    headings: std.ArrayListUnmanaged(Heading),
    /// Links seen so far, in document order.
    links: std.ArrayListUnmanaged(Link),
    /// Slug → number of times it was used, for unique heading ids.
    slugs: std.StringHashMapUnmanaged(usize),
    /// Names already linked on this page (`repeat_xrefs` aside).
    linked: std.StringHashMapUnmanaged(void) = .empty,
    /// Non-zero while rendering a heading: a link inside `<h2>` would nest an anchor in the
    /// permalink and read badly in the table of contents.
    no_xref: u32 = 0,

    fn isInlineTrigger(ch: u8) bool {
        return switch (ch) {
            hard_break, '\\', '`', '!', '[', '<', '*', '_', '~' => true,
            else => false,
        };
    }

    /// Renders inline spans (emphasis, code, links, images, autolinks, safe inline HTML) of `text`.
    pub fn renderInline(self: *Parser, out: *std.Io.Writer, text: []const u8) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            const ch = text[i];

            if (!isInlineTrigger(ch)) {
                var end = i + 1;
                while (end < text.len and !isInlineTrigger(text[end])) : (end += 1) {}
                try writeEscaped(out, text[i..end]);
                i = end;
                continue;
            }

            if (ch == hard_break) {
                try out.writeAll("<br />");
                i += 1;
                continue;
            }

            if (ch == '\\' and i + 1 < text.len) {
                try writeEscaped(out, text[i + 1 .. i + 2]);
                i += 2;
                continue;
            }

            if (ch == '`') {
                const run = countRun(text, i, '`');
                if (std.mem.indexOfPos(u8, text, i + run, text[i .. i + run])) |end| {
                    const body = text[i + run .. end];
                    try self.writeCodeSpan(out, trimCodeSpan(body));
                    i = end + run;
                    continue;
                }
            }

            if (ch == '!' and i + 1 < text.len and text[i + 1] == '[') {
                if (try self.tryLink(out, text, i, true)) |next| {
                    i = next;
                    continue;
                }
            }

            if (ch == '[') {
                if (try self.tryLink(out, text, i, false)) |next| {
                    i = next;
                    continue;
                }
            }

            if (ch == '<') {
                if (std.mem.indexOfScalarPos(u8, text, i + 1, '>')) |close| {
                    const inner = text[i + 1 .. close];
                    if (isSafeInlineHtml(inner)) {
                        try out.writeAll(text[i .. close + 1]);
                        i = close + 1;
                        continue;
                    }
                    if (isAutolink(inner)) {
                        try out.writeAll("<a href=\"");
                        try writeEscaped(out, inner);
                        try out.writeAll("\" target=\"_blank\" rel=\"noopener\">");
                        try writeEscaped(out, inner);
                        try out.writeAll("</a>");
                        try self.recordLink(inner, inner);
                        i = close + 1;
                        continue;
                    }
                }
            }

            if (std.mem.startsWith(u8, text[i..], "**") or std.mem.startsWith(u8, text[i..], "__")) {
                const delim = text[i .. i + 2];
                if (std.mem.indexOfPos(u8, text, i + 2, delim)) |end| {
                    if (end > i + 2) {
                        try out.writeAll("<strong>");
                        try self.renderInline(out, text[i + 2 .. end]);
                        try out.writeAll("</strong>");
                        i = end + 2;
                        continue;
                    }
                }
            }

            if (std.mem.startsWith(u8, text[i..], "~~")) {
                if (std.mem.indexOfPos(u8, text, i + 2, "~~")) |end| {
                    if (end > i + 2) {
                        try out.writeAll("<del>");
                        try self.renderInline(out, text[i + 2 .. end]);
                        try out.writeAll("</del>");
                        i = end + 2;
                        continue;
                    }
                }
            }

            if (ch == '*' or ch == '_') {
                const run = countRun(text, i, ch);
                if (run == 1) {
                    if (std.mem.indexOfScalarPos(u8, text, i + 1, ch)) |end| {
                        if (end > i + 1 and !std.ascii.isWhitespace(text[i + 1])) {
                            try out.writeAll("<em>");
                            try self.renderInline(out, text[i + 1 .. end]);
                            try out.writeAll("</em>");
                            i = end + 1;
                            continue;
                        }
                    }
                }
            }

            try writeEscaped(out, text[i .. i + 1]);
            i += 1;
        }
    }

    /// A code span, promoted to a link when the cross-reference index knows the name.
    ///
    /// Only exact, whole-span names are considered: `` `Engine` `` links, `` `Engine.run()` `` does
    /// not (the call would have to be stripped, and a wrong link is worse than no link). That keeps
    /// the rule explainable in one sentence, which is what makes it safe to enable everywhere.
    pub fn writeCodeSpan(self: *Parser, out: *std.Io.Writer, text: []const u8) Error!void {
        if (self.no_xref == 0 and text.len > 1 and text.len < 96) {
            if (self.options.linker) |ix| {
                if (ix.resolve(text)) |target| {
                    if (self.options.repeat_xrefs or !self.linked.contains(text)) {
                        try self.linked.put(self.arena, text, {});
                        const href = try paths.relativeHref(self.arena, self.options.page, target);
                        try out.writeAll("<a class=\"xref\" href=\"");
                        try writeEscaped(out, href);
                        try out.writeAll("\"><code>");
                        try writeEscaped(out, text);
                        try out.writeAll("</code></a>");
                        if (self.options.xrefs) |list| try list.append(self.arena, .{ .name = text, .href = target });
                        return;
                    }
                }
            }
        }
        try out.writeAll("<code>");
        try writeEscaped(out, text);
        try out.writeAll("</code>");
    }

    /// `[text](href)` / `![alt](src)` → returns the index just past the closing paren.
    pub fn tryLink(self: *Parser, out: *std.Io.Writer, text: []const u8, start: usize, image: bool) Error!?usize {
        const open = if (image) start + 1 else start;
        if (open >= text.len or text[open] != '[') return null;

        const close_bracket = findClosingBracket(text, open) orelse return null;
        if (close_bracket + 1 >= text.len or text[close_bracket + 1] != '(') return null;
        const close_paren = std.mem.indexOfScalarPos(u8, text, close_bracket + 2, ')') orelse return null;

        const label = text[open + 1 .. close_bracket];
        const target = std.mem.trim(u8, text[close_bracket + 2 .. close_paren], " \t");
        if (target.len == 0) return null;

        if (image) {
            if (!syntax.isSafeUrl(target, false)) {
                try writeEscaped(out, label);
                return close_paren + 1;
            }
            try out.writeAll("<img src=\"");
            try writeEscaped(out, target);
            try out.writeAll("\" alt=\"");
            try writeEscaped(out, label);
            try out.writeAll("\" loading=\"lazy\" />");
        } else {
            const target_safe = syntax.isSafeUrl(target, true);
            const href = try self.rewriteHref(target);
            if (!target_safe or !syntax.isSafeUrl(href, true)) {
                try self.renderInline(out, label);
                return close_paren + 1;
            }
            try out.writeAll("<a href=\"");
            try writeEscaped(out, href);
            try out.writeAll("\"");
            if (self.options.external_blank and isExternal(href)) {
                try out.writeAll(" target=\"_blank\" rel=\"noopener\"");
            }
            try out.writeAll(">");
            try self.renderInline(out, label);
            try out.writeAll("</a>");
            try self.recordLink(href, label);
        }
        return close_paren + 1;
    }

    /// Applies the page's rewrite rules, then `.md` → `.html` for relative links.
    pub fn rewriteHref(self: *Parser, href: []const u8) Error![]const u8 {
        for (self.options.rewrites) |rule| {
            if (!std.mem.eql(u8, rule.page, self.options.page)) continue;
            if (std.mem.eql(u8, rule.href, href)) return rule.to;
        }
        if (!self.options.rewrite_md_links) return href;
        if (isExternal(href) or href.len == 0 or href[0] == '#') return href;

        const hash_at = std.mem.indexOfScalar(u8, href, '#');
        const path_end = hash_at orelse href.len;
        if (!std.mem.endsWith(u8, href[0..path_end], ".md")) return href;

        return std.fmt.allocPrint(self.arena, "{s}.html{s}", .{ href[0 .. path_end - 3], href[path_end..] });
    }

    /// Remembers a link for the site-wide link check, with its label rendered to plain text.
    pub fn recordLink(self: *Parser, href: []const u8, label: []const u8) Error!void {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        defer out.deinit();
        try self.renderInline(&out.writer, label);
        const text = try out.toOwnedSlice();
        try self.links.append(self.arena, .{ .href = href, .text = try decodeEntities(self.arena, text) });
    }

    /// GitHub-compatible anchor for `text`, suffixed `-1`, `-2`, … when the page already used it.
    pub fn uniqueSlug(self: *Parser, text: []const u8) Error![]const u8 {
        const base = try slugify(self.arena, text);
        const entry = try self.slugs.getOrPut(self.arena, base);
        if (!entry.found_existing) {
            entry.value_ptr.* = 0;
            return base;
        }
        entry.value_ptr.* += 1;
        return std.fmt.allocPrint(self.arena, "{s}-{d}", .{ base, entry.value_ptr.* });
    }

    /// Renders inline markup away, for slugs and the table of contents.
    pub fn plainInline(self: *Parser, text: []const u8) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        defer out.deinit();

        var i: usize = 0;
        while (i < text.len) {
            const ch = text[i];
            if (ch == '`') {
                const run = countRun(text, i, '`');
                if (std.mem.indexOfPos(u8, text, i + run, text[i .. i + run])) |end| {
                    try out.writer.writeAll(trimCodeSpan(text[i + run .. end]));
                    i = end + run;
                    continue;
                }
            }
            if ((ch == '*' or ch == '_' or ch == '~') and i + 1 < text.len and text[i + 1] == ch) {
                i += 2;
                continue;
            }
            if (ch == '*' or ch == '_' or ch == '~') {
                i += 1;
                continue;
            }
            if (ch == '\\' and i + 1 < text.len) {
                try out.writer.writeAll(text[i + 1 .. i + 2]);
                i += 2;
                continue;
            }
            if (ch == '[') {
                if (findClosingBracket(text, i)) |close| {
                    if (close + 1 < text.len and text[close + 1] == '(') {
                        if (std.mem.indexOfScalarPos(u8, text, close + 2, ')')) |paren| {
                            try out.writer.writeAll(try self.plainInline(text[i + 1 .. close]));
                            i = paren + 1;
                            continue;
                        }
                    }
                }
            }
            try out.writer.writeAll(text[i .. i + 1]);
            i += 1;
        }
        const result = try out.toOwnedSlice();
        return std.mem.trim(u8, result, " \t");
    }
};

test "uniqueSlug numbers repeated headings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var parser: Parser = .{ .arena = arena_state.allocator(), .options = .{}, .headings = .empty, .links = .empty, .slugs = .empty };
    try std.testing.expectEqualStrings("intro", try parser.uniqueSlug("Intro"));
    try std.testing.expectEqualStrings("intro-1", try parser.uniqueSlug("Intro"));
    try std.testing.expectEqualStrings("intro-2", try parser.uniqueSlug("intro"));
}

test "plainInline strips emphasis, code ticks and link targets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var parser: Parser = .{ .arena = arena_state.allocator(), .options = .{}, .headings = .empty, .links = .empty, .slugs = .empty };
    try std.testing.expectEqualStrings("Use Engine and the guide", try parser.plainInline("Use **`Engine`** and [the *guide*](g.md)"));
}

test "rewriteHref applies page rules before the .md rewrite" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rules = [_]types.Rewrite{.{ .page = "a.html", .href = "x.md", .to = "https://example.com/x" }};
    var parser: Parser = .{ .arena = arena_state.allocator(), .options = .{ .page = "a.html", .rewrites = &rules }, .headings = .empty, .links = .empty, .slugs = .empty };
    try std.testing.expectEqualStrings("https://example.com/x", try parser.rewriteHref("x.md"));
    try std.testing.expectEqualStrings("y.html#top", try parser.rewriteHref("y.md#top"));
    try std.testing.expectEqualStrings("#local", try parser.rewriteHref("#local"));
}
