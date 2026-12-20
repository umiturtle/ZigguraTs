//! Adversarial security regression tests for the docsite Markdown renderer, raw HTML sanitizer,
//! API doc generator, page shell, sitemap/error pages, and search index.

const std = @import("std");
const testing = std.testing;
const syntax = @import("markdown_syntax.zig");
const markdown = @import("markdown.zig");
const scan = @import("apidoc_scan.zig");
const model = @import("apidoc_model.zig");
const xref_index = @import("links.zig");
const apidoc_pages = @import("apidoc_pages.zig");
const main_render = @import("main_render.zig");
const main_pages = @import("main_pages.zig");
const site = @import("site.zig");
const site_search = @import("site_search.zig");

test "isSafeUrl rejects dangerous schemes, control bytes, entities and UNC paths" {
    // Allowed URLs
    try testing.expect(syntax.isSafeUrl("https://example.com/path?a=1&b=2#sec", false));
    try testing.expect(syntax.isSafeUrl("HTTPS://example.com", false));
    try testing.expect(syntax.isSafeUrl("http://localhost:8080/docs", false));
    try testing.expect(syntax.isSafeUrl("guide/start.html#top", false));
    try testing.expect(syntax.isSafeUrl("/docs/api/index.html", false));
    try testing.expect(syntax.isSafeUrl("#heading-1", false));
    try testing.expect(syntax.isSafeUrl("?q=zig&lang=en", false));
    try testing.expect(syntax.isSafeUrl("mailto:team@example.com", true));
    try testing.expect(syntax.isSafeUrl("MAILTO:team@example.com", true));

    // Rejected URLs
    try testing.expect(!syntax.isSafeUrl("", false));
    try testing.expect(!syntax.isSafeUrl("   \t\n ", false));
    try testing.expect(!syntax.isSafeUrl("mailto:team@example.com", false));
    try testing.expect(!syntax.isSafeUrl("javascript:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("JaVaScRiPt:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("java\tscript:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("java\nscript:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("\x01javascript:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("\x00https://example.com", true));
    try testing.expect(!syntax.isSafeUrl("\nhttps://example.com", true));
    try testing.expect(!syntax.isSafeUrl("javascript\x7f:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("data:text/html,<script>alert(1)</script>", true));
    try testing.expect(!syntax.isSafeUrl("data:image/svg+xml,<svg onload=alert(1)>", false));
    try testing.expect(!syntax.isSafeUrl("vbscript:msgbox(1)", true));
    try testing.expect(!syntax.isSafeUrl("blob:https://example.com/123", true));
    try testing.expect(!syntax.isSafeUrl("file:///etc/passwd", true));
    try testing.expect(!syntax.isSafeUrl("http:example.com", true));
    try testing.expect(!syntax.isSafeUrl("https:/example.com", true));
    try testing.expect(!syntax.isSafeUrl("&#106;avascript:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("jav&#x09;ascript:alert(1)", true));
    try testing.expect(!syntax.isSafeUrl("\\\\evil.example\\share", true));
}

test "isAutolink rejects whitespace, quotes, angle brackets and unsafe schemes" {
    try testing.expect(syntax.isAutolink("https://example.com/a?x=1&y=2#z"));
    try testing.expect(syntax.isAutolink("http://example.com"));
    try testing.expect(!syntax.isAutolink("https://example.com onclick=alert(1)"));
    try testing.expect(!syntax.isAutolink("https://example.com\"onclick=\"1"));
    try testing.expect(!syntax.isAutolink("https://example.com'onclick='1"));
    try testing.expect(!syntax.isAutolink("https://example.com<script>"));
    try testing.expect(!syntax.isAutolink("https://example.com\t"));
    try testing.expect(!syntax.isAutolink("javascript:alert(1)"));
}

test "isSafeInlineHtml strictly validates tags and attributes" {
    // Allowed inline HTML
    try testing.expect(syntax.isSafeInlineHtml("kbd"));
    try testing.expect(syntax.isSafeInlineHtml("/kbd"));
    try testing.expect(syntax.isSafeInlineHtml("br"));
    try testing.expect(syntax.isSafeInlineHtml("br/"));
    try testing.expect(syntax.isSafeInlineHtml("br /"));
    try testing.expect(syntax.isSafeInlineHtml("wbr /"));
    try testing.expect(syntax.isSafeInlineHtml("a href=\"https://example.com\" rel=\"noopener noreferrer\" target=\"_blank\""));
    try testing.expect(syntax.isSafeInlineHtml("a href=\"mailto:a@b.com\" class=\"mail\""));
    try testing.expect(syntax.isSafeInlineHtml("img src=\"assets/logo.png\" alt=\"Logo\" width=\"64\" height=\"64\" loading=\"lazy\" /"));
    try testing.expect(syntax.isSafeInlineHtml("/a"));
    try testing.expect(syntax.isSafeInlineHtml("/span "));

    // Rejected inline HTML
    try testing.expect(!syntax.isSafeInlineHtml("img src=x onerror=alert(1)"));
    try testing.expect(!syntax.isSafeInlineHtml("img src=\"x\" onerror=\"alert(1)\""));
    try testing.expect(!syntax.isSafeInlineHtml("img src=\"data:image/svg+xml,<svg>\""));
    try testing.expect(!syntax.isSafeInlineHtml("img src=\"mailto:a@b.com\""));
    try testing.expect(!syntax.isSafeInlineHtml("img src=\"a.png\" width=\"64px\""));
    try testing.expect(!syntax.isSafeInlineHtml("a href=\"javascript:alert(1)\""));
    try testing.expect(!syntax.isSafeInlineHtml("a href=\"&#106;avascript:alert(1)\""));
    try testing.expect(!syntax.isSafeInlineHtml("a href=\"https://example.com\"onclick=\"alert(1)\""));
    try testing.expect(!syntax.isSafeInlineHtml("a href=\"https://example.com\" rel=\"opener\""));
    try testing.expect(!syntax.isSafeInlineHtml("span onclick=\"alert(1)\""));
    try testing.expect(!syntax.isSafeInlineHtml("span style=\"background:url(x)\""));
    try testing.expect(!syntax.isSafeInlineHtml("br/onload=1"));
    try testing.expect(!syntax.isSafeInlineHtml("br class=\"x\""));
    try testing.expect(!syntax.isSafeInlineHtml("/a onclick=1"));
    try testing.expect(!syntax.isSafeInlineHtml("script"));
    try testing.expect(!syntax.isSafeInlineHtml("A href=\"https://example.com\""));
}

test "writeSanitizedHtmlLine strips dangerous blocks, handlers and multi-line tags" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try syntax.writeSanitizedHtmlLine(&out.writer, "<details open><summary>ok</summary><script>x</script><iframe src=\"a\"></iframe><details");
    try testing.expectEqualStrings(
        "<details open><summary>ok</summary>&lt;script&gt;x&lt;/script&gt;&lt;iframe src=&quot;a&quot;&gt;&lt;/iframe&gt;&lt;details",
        out.written(),
    );
}

test "markdown renderer neutralizes unsafe link/image URLs and raw HTML payloads" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const md =
        "[js](javascript:alert(1))\n" ++
        "[JS](JaVaScRiPt:alert(1))\n" ++
        "[tab](java\tscript:alert(1))\n" ++
        "[ctrl](\x01javascript:alert(1))\n" ++
        "[data](data:text/html,<script>alert(1)</script>)\n" ++
        "[vbs](vbscript:msgbox(1))\n" ++
        "[mail](mailto:hi@example.com)\n" ++
        "![badimg](mailto:hi@example.com)\n" ++
        "![svg](data:image/svg+xml,<svg onload=1>)\n" ++
        "<img src=x onerror=alert(1)>\n" ++
        "<a href=\"javascript:alert(1)\">bad</a>\n" ++
        "<a href=\"&#106;avascript:alert(1)\">ent</a>\n" ++
        "<span onclick=\"alert(1)\">bad</span>\n" ++
        "<br/onload=1>\n" ++
        "</a onclick=1>\n" ++
        "<kbd>Ctrl</kbd> <br /> <a href=\"https://example.com\" rel=\"noopener\">ok</a>\n\n" ++
        "<iframe src=\"javascript:alert(1)\"></iframe>\n\n" ++
        "<video src=x onerror=alert(1)></video>\n\n" ++
        "<details open ontoggle=\"alert(1)\">\n" ++
        "<summary>x</summary>\n" ++
        "<script>alert(1)</script>\n" ++
        "</details>\n\n" ++
        "<details\n" ++
        "ontoggle=alert(1)>\n\n" ++
        "<details>\n" ++
        "<summary>more</summary>\n" ++
        "body\n" ++
        "</details>\n";

    const doc = try markdown.render(arena, md, .{});
    // Unsafe URLs must not become href or src attributes.
    try testing.expect(std.mem.indexOf(u8, doc.html, "href=\"javascript:") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "href=\"JaVaScRiPt:") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "href=\"data:") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "href=\"vbscript:") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "src=\"mailto:") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "src=\"data:") == null);
    // mailto is allowed on <a> links.
    try testing.expect(std.mem.indexOf(u8, doc.html, "href=\"mailto:hi@example.com\"") != null);
    // Safe inline HTML survives verbatim.
    try testing.expect(std.mem.indexOf(u8, doc.html, "<kbd>Ctrl</kbd> <br /> <a href=\"https://example.com\" rel=\"noopener\">ok</a>") != null);
    // Unsafe inline & raw HTML blocks must be escaped.
    try testing.expect(std.mem.indexOf(u8, doc.html, "<img ") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<iframe") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<video") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<details open ontoggle") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "&lt;details open ontoggle=&quot;alert(1)&quot;&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "&lt;details\nontoggle=alert(1)&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<span onclick") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "<br/onload") == null);
    // Valid <details> block renders cleanly.
    try testing.expect(std.mem.indexOf(u8, doc.html, "<details>\n<summary>more</summary>\nbody\n</details>") != null);
}

test "markdown renderer blocks unsafe rewrite target" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rules = [_]markdown.Rewrite{
        .{ .page = "doc.html", .href = "safe.md", .to = "javascript:alert(1)" },
    };
    const doc = try markdown.render(arena, "[click](safe.md)", .{
        .page = "doc.html",
        .rewrites = &rules,
    });
    try testing.expect(std.mem.indexOf(u8, doc.html, "<a ") == null);
    try testing.expect(std.mem.indexOf(u8, doc.html, "javascript:") == null);
    try testing.expectEqual(@as(usize, 0), doc.links.len);
}

test "isRawHtmlBlock rejects tag prefix collisions and dangerous tags" {
    try testing.expect(syntax.isRawHtmlBlock("<details>"));
    try testing.expect(syntax.isRawHtmlBlock("  <details open>"));
    try testing.expect(syntax.isRawHtmlBlock("</details>"));
    try testing.expect(syntax.isRawHtmlBlock("<p class=\"note\">"));
    try testing.expect(!syntax.isRawHtmlBlock("<p/onclick=1>"));
    try testing.expect(!syntax.isRawHtmlBlock("<param>"));
    try testing.expect(!syntax.isRawHtmlBlock("<iframe src=\"https://example.com\">"));
    try testing.expect(!syntax.isRawHtmlBlock("<video src=\"x.mp4\">"));
}

test "apidoc_pages escapes quoted Zig identifiers and untrusted metadata" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\pub const @"bad\"<script>alert(1)</script>" = struct {
        \\    @"m\"<img src=x onerror=1>": u8 = 0,
        \\};
        \\pub fn @"fn\"<svg/onload=1>"(x: @"bad\"<script>alert(1)</script>") void {
        \\    _ = x;
        \\}
    ;
    var module = try scan.scanModule(arena, "src/\"<script>/mod.zig", source);
    module.slug = "mod\"<img src=x>";
    module.access = "pkg\"<script>.sub\"<svg>";
    module.name = "mod\"<script>";
    const modules = [_]model.Module{module};
    const packages = [_]model.Package{.{
        .spec = .{
            .name = "pkg\"<script>",
            .root = "src/\"<script>/mod.zig",
            .blurb = "Demo",
        },
        .modules = &modules,
    }};
    var index = xref_index.Index.init(arena);
    const pages = try apidoc_pages.buildPages(arena, &packages, &index);
    try testing.expectEqual(@as(usize, 3), pages.len);
    for (pages) |page| {
        try testing.expect(std.mem.indexOf(u8, page.body, "<script>") == null);
        try testing.expect(std.mem.indexOf(u8, page.body, "<img ") == null);
        try testing.expect(std.mem.indexOf(u8, page.body, "<svg") == null);
    }
}

test "main_render, main_pages, site, and site_search escape untrusted inputs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const xrefs = [_]markdown.Xref{
        .{ .name = "X\"<script>", .href = "docs/api/\"<img src=x>.html" },
    };
    const related = try main_render.renderRelatedApi(arena, "docs/guide.html", .en, &xrefs);
    try testing.expect(std.mem.indexOf(u8, related, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, related, "<img ") == null);
    try testing.expect(std.mem.indexOf(u8, related, "&lt;script&gt;") != null);

    const sitemap = try main_pages.renderSitemap(arena, &.{"docs/a&b\"<script>'.html"});
    try testing.expect(std.mem.indexOf(u8, sitemap, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, sitemap, "&amp;b&quot;&lt;script&gt;&#39;") != null);

    const not_found = try main_pages.renderNotFoundBody(arena, .en, "\"<script>");
    try testing.expect(std.mem.indexOf(u8, not_found, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, not_found, "<kbd>/</kbd>") != null);
    try testing.expect(std.mem.indexOf(u8, not_found, "href=\"&quot;&lt;script&gt;") != null);

    const errors_html = try main_pages.renderErrorsBody(arena, &.{
        .{ .name = "Err\"<script>", .files = &.{"src/a\"<img onerror=1>.zig"} },
    });
    try testing.expect(std.mem.indexOf(u8, errors_html, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, errors_html, "<img ") == null);
    try testing.expect(std.mem.indexOf(u8, errors_html, "id=\"error.Err&quot;&lt;script&gt;\"") != null);

    const entries = [_]site.NavEntry{
        .{ .href = "docs/\"<script>.html", .title = "T\"<script>", .source = "docs/a.md" },
    };
    const groups = [_]site.Group{
        .{ .heading = "G\"<script>", .entries = &entries },
    };
    const toc = [_]markdown.Heading{
        .{ .level = 2, .id = "H\"<script>", .text = "H\"<script>" },
    };
    const page_html = try site.renderPage(arena, .{
        .title = "Title\"<script>",
        .groups = &groups,
        .body = "<p>safe</p>",
        .toc = &toc,
        .kind = "guide\"<script>",
        .source = "docs/\"<script>.md",
        .crumbs = &.{.{ .label = "C\"<script>", .href = "docs/\"<script>.html" }},
        .prev = .{ .title = "P\"<script>", .href = "docs/\"<script>.html" },
        .next = .{ .title = "N\"<script>", .href = "docs/\"<script>.html" },
        .alt_href = "docs/alt\"<script>.html",
    }, "docs/guide/page.html");
    try testing.expect(std.mem.indexOf(u8, page_html, "\"<script>") == null);
    try testing.expect(std.mem.indexOf(u8, page_html, "<title>Title&quot;&lt;script&gt;") != null);

    const search_js = try site_search.renderSearchIndex(arena, &.{
        .{ .href = "javascript:alert(1)", .title = "</script>", .group = "API", .text = "x\xE2\x80\xA8y" },
    });
    try testing.expect(std.mem.indexOf(u8, search_js, "javascript:") == null);
    try testing.expect(std.mem.indexOf(u8, search_js, "</script>") == null);
    try testing.expect(std.mem.indexOf(u8, search_js, "x\\u2028y") != null);
}
