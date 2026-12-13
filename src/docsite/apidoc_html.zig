//! HTML building blocks of the API reference: signature colouring, inline-code blurbs, doc-comment
//! Markdown (with links to source files pointed at GitHub) and the small path/text helpers the
//! page builder shares with the site generator.

const std = @import("std");
const Allocator = std.mem.Allocator;
const markdown = @import("markdown.zig");
const xref_index = @import("links.zig");
const escape = @import("escape.zig");
const model = @import("apidoc_model.zig");
const lex = @import("apidoc_lex.zig");
const scan = @import("apidoc_scan.zig");

const Error = model.Error;
const repo_blob_base = model.repo_blob_base;
const isIdentChar = lex.isIdentChar;
const joinPath = scan.joinPath;
const writeEscaped = escape.writeStrict;

const keywords = std.StaticStringMap(void).initComptime(.{
    .{"pub"},      .{"fn"},        .{"const"},    .{"var"},         .{"struct"},  .{"enum"},
    .{"union"},    .{"opaque"},    .{"inline"},   .{"extern"},      .{"export"},  .{"threadlocal"},
    .{"comptime"}, .{"error"},     .{"anytype"},  .{"noreturn"},    .{"type"},    .{"callconv"},
    .{"align"},    .{"allowzero"}, .{"volatile"}, .{"linksection"}, .{"noalias"}, .{"usingnamespace"},
});

const primitives = std.StaticStringMap(void).initComptime(.{
    .{"void"},   .{"bool"},    .{"usize"},  .{"isize"},        .{"anyopaque"},      .{"c_int"}, .{"c_uint"},
    .{"u8"},     .{"u16"},     .{"u32"},    .{"u64"},          .{"u128"},           .{"i8"},    .{"i16"},
    .{"i32"},    .{"i64"},     .{"i128"},   .{"f16"},          .{"f32"},            .{"f64"},   .{"f128"},
    .{"c_long"}, .{"c_ulong"}, .{"c_char"}, .{"comptime_int"}, .{"comptime_float"},
});

/// Zig-doc-ish colouring: keywords, primitives and `CamelCase` type names stand out, everything
/// else stays plain. Purely presentational — the escaped text is the source text, byte for byte.
pub fn writeSignature(writer: *std.Io.Writer, signature: []const u8) !void {
    var i: usize = 0;
    while (i < signature.len) {
        const ch = signature[i];
        if (isIdentChar(ch) and !std.ascii.isDigit(ch)) {
            var end = i;
            while (end < signature.len and isIdentChar(signature[end])) end += 1;
            const word = signature[i..end];
            const class: ?[]const u8 = if (keywords.has(word))
                "k"
            else if (primitives.has(word))
                "t"
            else if (std.ascii.isUpper(word[0]))
                "t"
            else
                null;
            if (class) |cls| {
                try writer.print("<span class=\"zk-{s}\">{s}</span>", .{ cls, word });
            } else {
                try writeEscaped(writer, word);
            }
            i = end;
            continue;
        }
        if (std.ascii.isDigit(ch)) {
            var end = i;
            while (end < signature.len and (std.ascii.isAlphanumeric(signature[end]) or signature[end] == '_' or signature[end] == '.')) end += 1;
            try writer.print("<span class=\"zk-n\">{s}</span>", .{signature[i..end]});
            i = end;
            continue;
        }
        try writeEscaped(writer, signature[i .. i + 1]);
        i += 1;
    }
}

/// Documentation comments are written next to the code, so they link to *files* (`codec.zig`,
/// `linux.zig`) rather than to pages of the site. Those links are resolved against the source file
/// that contains the comment and pointed at GitHub; everything else is left to the site-wide link
/// check.
fn sourceLinkTarget(arena: Allocator, source_path: []const u8, href: []const u8) Error!?[]const u8 {
    if (href.len == 0) return null;
    if (href[0] == '#') return null;
    if (std.mem.startsWith(u8, href, "http://") or std.mem.startsWith(u8, href, "https://")) return null;
    if (std.mem.startsWith(u8, href, "mailto:") or std.mem.startsWith(u8, href, "//")) return null;

    const ext = std.fs.path.extension(href);
    const known = [_][]const u8{ ".zig", ".m", ".h", ".c", ".zon", ".json", ".ts", ".js", ".css", ".md", ".txt", ".sh" };
    var rewrite = false;
    for (known) |candidate| {
        if (std.mem.eql(u8, ext, candidate)) rewrite = true;
    }
    if (!rewrite) return null;

    const dir = std.fs.path.dirname(source_path) orelse "";
    const resolved = try joinPath(arena, dir, href);
    return try std.fmt.allocPrint(arena, "{s}{s}", .{ repo_blob_base, resolved });
}

/// Escapes text but turns `` `x` `` into `<code>x</code>`: the package blurbs are one-liners in the
/// source, not full Markdown documents, and they must not render raw backticks.
pub fn writeInlineCode(writer: *std.Io.Writer, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '`') {
            const close = std.mem.findScalarPos(u8, text, i + 1, '`') orelse {
                try writeEscaped(writer, text[i..]);
                return;
            };
            try writer.writeAll("<code>");
            try writeEscaped(writer, text[i + 1 .. close]);
            try writer.writeAll("</code>");
            i = close + 1;
            continue;
        }
        var end = i;
        while (end < text.len and text[end] != '`') end += 1;
        try writeEscaped(writer, text[i..end]);
        i = end;
    }
}

/// Renders a `///` / `//!` blob as Markdown for `page`, pointing links to source files at GitHub and
/// recording every link in `link_list` for the site-wide link check.
pub fn renderDocMarkdown(
    arena: Allocator,
    text: []const u8,
    page: []const u8,
    source_path: []const u8,
    link_list: *std.ArrayListUnmanaged(markdown.Link),
    index: *const xref_index.Index,
) Error![]const u8 {
    if (text.len == 0) return "";
    const first = try markdown.render(arena, text, .{ .page = page, .linker = index, .compute_plain = false });

    var rewrites: std.ArrayListUnmanaged(markdown.Rewrite) = .empty;
    for (first.links) |link| {
        if (try sourceLinkTarget(arena, source_path, link.href)) |target| {
            try rewrites.append(arena, .{ .page = page, .href = link.href, .to = target });
        }
    }

    if (rewrites.items.len == 0) {
        for (first.links) |link| try link_list.append(arena, link);
        return first.html;
    }

    const second = try markdown.render(arena, text, .{ .page = page, .rewrites = rewrites.items, .linker = index, .compute_plain = false });
    for (second.links) |link| try link_list.append(arena, link);
    return second.html;
}

/// First paragraph of a Markdown blob, used as a one-line module summary.
pub fn firstParagraph(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const writer = &out.writer;
    var started = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) {
            if (started) break;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "#")) continue;
        if (started) try writer.writeByte(' ');
        try writer.writeAll(trimmed);
        started = true;
    }
    return out.toOwnedSlice();
}

/// `../../` prefix for a site-relative path (`docs/api/x.html` → `../../`).
pub fn relativePrefix(arena: Allocator, href: []const u8) Error![]const u8 {
    var depth: usize = 0;
    for (href) |ch| if (ch == '/') {
        depth += 1;
    };
    if (depth == 0) return "";
    const out = try arena.alloc(u8, depth * 3);
    for (0..depth) |i| @memcpy(out[i * 3 ..][0..3], "../");
    return out;
}

const testing = std.testing;

test "firstParagraph stops at the first blank line and skips headings" {
    const text =
        \\# Title
        \\
        \\First paragraph
        \\ continues here.
        \\
        \\Second paragraph.
    ;
    const summary = try firstParagraph(testing.allocator, text);
    defer testing.allocator.free(summary);
    try testing.expectEqualStrings("First paragraph continues here.", summary);
}

test "relativePrefix matches the page depth" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("../../", try relativePrefix(arena, "docs/api/index.html"));
    try testing.expectEqualStrings("../../../", try relativePrefix(arena, "docs/api/zts_rpc/mod.html"));
    try testing.expectEqualStrings("", try relativePrefix(arena, "index.html"));
}

test "writeSignature colours keywords, types and numbers and escapes the rest" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSignature(&out.writer, "pub fn f(a: u8) ?*Ctx<2>");
    try testing.expectEqualStrings(
        "<span class=\"zk-k\">pub</span> <span class=\"zk-k\">fn</span> f(a: <span class=\"zk-t\">u8</span>) ?*<span class=\"zk-t\">Ctx</span>&lt;<span class=\"zk-n\">2</span>&gt;",
        out.written(),
    );
}

test "writeInlineCode turns backticks into code and keeps an unmatched one literal" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeInlineCode(&out.writer, "use `Engine` & `oops");
    try testing.expectEqualStrings("use <code>Engine</code> &amp; `oops", out.written());
}

test "sourceLinkTarget sends source files to GitHub and leaves pages alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        repo_blob_base ++ "src/rpc/codec.zig",
        (try sourceLinkTarget(arena, "src/rpc/mod.zig", "codec.zig")).?,
    );
    try testing.expectEqual(@as(?[]const u8, null), try sourceLinkTarget(arena, "src/rpc/mod.zig", "../guide.html"));
    try testing.expectEqual(@as(?[]const u8, null), try sourceLinkTarget(arena, "src/rpc/mod.zig", "https://x.dev/a.zig"));
    try testing.expectEqual(@as(?[]const u8, null), try sourceLinkTarget(arena, "src/rpc/mod.zig", "#Schema"));
}
