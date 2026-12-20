//! The API reference pages themselves: one per module, one index per package and the A–Z index
//! across every package, built from the scanned [`Package`] list.

const std = @import("std");
const Allocator = std.mem.Allocator;
const markdown = @import("markdown.zig");
const xref_index = @import("links.zig");
const model = @import("apidoc_model.zig");
const scan = @import("apidoc_scan.zig");
const html = @import("apidoc_html.zig");
const escape = @import("escape.zig");

const Error = model.Error;
const Decl = model.Decl;
const Module = model.Module;
const Package = model.Package;
const Page = model.Page;
const kindGlyph = model.kindGlyph;
const repo_blob_base = model.repo_blob_base;
const isAlias = scan.isAlias;
const Coverage = scan.Coverage;
const coverageOf = scan.coverageOf;
const percent = scan.percent;
const writeSignature = html.writeSignature;
const writeInlineCode = html.writeInlineCode;
const renderDocMarkdown = html.renderDocMarkdown;
const firstParagraph = html.firstParagraph;
const relativePrefix = html.relativePrefix;
const writeEscaped = escape.writeStrict;

/// One declaration (plus its members) as an HTML section.
fn renderDecl(
    arena: Allocator,
    writer: *std.Io.Writer,
    decl: Decl,
    siblings: []const Decl,
    source_path: []const u8,
    page: []const u8,
    link_list: *std.ArrayListUnmanaged(markdown.Link),
    index: *const xref_index.Index,
) Error!void {
    try writer.writeAll("<section class=\"api-decl\" id=\"");
    try writeEscaped(writer, decl.name);
    try writer.writeAll("\">\n");
    try writer.writeAll("<h2 class=\"api-sig\"><span class=\"api-kind\">");
    try writer.writeAll(kindGlyph(decl.kind));
    try writer.writeAll("</span><code>");
    try writeSignature(writer, decl.signature);
    try writer.writeAll("</code><a class=\"api-line\" href=\"");
    try writeEscaped(writer, repo_blob_base);
    try writeEscaped(writer, source_path);
    try writer.print("#L{d}\" title=\"ソースを開く\">L{d}</a></h2>\n", .{ decl.line, decl.line });

    if (decl.doc.len > 0) {
        try writer.writeAll("<div class=\"api-doc prose\">");
        try writer.writeAll(try renderDocMarkdown(arena, decl.doc, page, source_path, link_list, index));
        try writer.writeAll("</div>\n");
    } else if (isAlias(decl)) {
        try writer.writeAll("<p class=\"api-reexport\">再エクスポート（ドキュメントは定義元にあります）</p>\n");
    } else {
        try writer.writeAll("<p class=\"api-undoc\">ドキュメントコメント未記述 — シグネチャは上記のとおりです。</p>\n");
    }

    if (decl.members.len > 0) {
        var undocumented: usize = 0;
        for (decl.members) |member| {
            if (member.doc.len == 0) undocumented += 1;
        }
        // The coverage figure counts fields and enum cases, so say so right where they appear:
        // otherwise "24% documented" reads like the page is half-empty when only the prose is missing.
        try writer.print("<p class=\"api-members-cap\">メンバ {d} 件", .{decl.members.len});
        if (undocumented > 0) {
            try writer.print(" · うち {d} 件はドキュメントコメント未記述", .{undocumented});
        }
        try writer.writeAll("</p>\n<div class=\"api-members\">\n");
        for (decl.members) |member| {
            try writer.writeAll("<div class=\"api-member\" id=\"");
            try writeEscaped(writer, decl.name);
            try writer.writeByte('.');
            try writeEscaped(writer, member.name);
            try writer.print("\">\n<div class=\"api-member-sig\"><span class=\"api-kind\">{s}</span><code>", .{kindGlyph(member.kind)});
            try writeSignature(writer, member.signature);
            try writer.writeAll("</code><a class=\"api-line\" href=\"");
            try writeEscaped(writer, repo_blob_base);
            try writeEscaped(writer, source_path);
            try writer.print("#L{d}\">L{d}</a></div>\n", .{ member.line, member.line });
            if (member.doc.len > 0) {
                try writer.writeAll("<div class=\"api-doc prose\">");
                try writer.writeAll(try renderDocMarkdown(arena, member.doc, page, source_path, link_list, index));
                try writer.writeAll("</div>\n");
            }
            try writer.writeAll("</div>\n");
        }
        try writer.writeAll("</div>\n");
    }

    // 「関連」: declarations in this module whose *signature* mentions this one. It is derived from
    // the parse, so it stays true when the API changes — the reader gets the usage graph for free
    // instead of a hand-maintained "See also" that goes stale on the first rename.
    var related: usize = 0;
    for (siblings) |other| {
        if (std.mem.eql(u8, other.name, decl.name)) continue;
        if (std.mem.indexOf(u8, other.signature, decl.name) == null) continue;
        if (related == 0) try writer.writeAll("<p class=\"api-related\"><span>関連</span> ");
        if (related > 0) try writer.writeAll(" · ");
        try writer.writeAll("<a href=\"#");
        try writeEscaped(writer, other.name);
        try writer.writeAll("\">");
        try writeEscaped(writer, other.name);
        try writer.writeAll("</a>");
        related += 1;
        if (related >= 6) break;
    }
    if (related > 0) try writer.writeAll("</p>\n");

    try writer.writeAll("</section>\n");
}

/// Site-relative path of a module page (`docs/api/zts_tauri/fs/mod.html`).
pub fn moduleHref(arena: Allocator, package_name: []const u8, module: Module) Error![]const u8 {
    return std.fmt.allocPrint(arena, "docs/api/{s}/{s}.html", .{ package_name, module.slug });
}

/// Site-relative path of a package index page (`docs/api/zts_rpc/index.html`).
pub fn packageHref(arena: Allocator, package_name: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(arena, "docs/api/{s}/index.html", .{package_name});
}

fn userModuleCount(pkg: Package) usize {
    var count: usize = 0;
    for (pkg.modules) |module| {
        if (module.audience == .user) count += 1;
    }
    return count;
}

/// One `<li>` of a package's module list, shared by the public block and the collapsed internal one.
fn renderModuleEntry(
    arena: Allocator,
    writer: *std.Io.Writer,
    module: Module,
    page: []const u8,
    source_path: []const u8,
    links: *std.ArrayListUnmanaged(markdown.Link),
    index: *const xref_index.Index,
) Error!void {
    const summary = try firstParagraph(arena, module.doc);
    try writer.writeAll("<li><a href=\"");
    try writeEscaped(writer, module.slug);
    try writer.writeAll(".html\">");
    try writeEscaped(writer, module.slug);
    try writer.print(".zig</a> <span class=\"api-count\">{d}</span>", .{declCount(module)});
    if (summary.len > 0) {
        try writer.writeAll("<div class=\"api-summary prose\">");
        try writer.writeAll(try renderDocMarkdown(arena, summary, page, source_path, links, index));
        try writer.writeAll("</div>");
    }
    try writer.writeAll("</li>\n");
}

/// Builds every API page: the A–Z index, one page per package and one page per module.
pub fn buildPages(arena: Allocator, packages_in: []const Package, index: *const xref_index.Index) Error![]const Page {
    var pages: std.ArrayListUnmanaged(Page) = .empty;

    for (packages_in) |pkg| {
        const pkg_href = try packageHref(arena, pkg.spec.name);

        for (pkg.modules) |module| {
            const href = try moduleHref(arena, pkg.spec.name, module);
            var links: std.ArrayListUnmanaged(markdown.Link) = .empty;

            var body: std.Io.Writer.Allocating = .init(arena);
            defer body.deinit();
            const writer = &body.writer;

            const prefix = try relativePrefix(arena, href);
            try writer.writeAll("<p class=\"api-crumbs\"><a href=\"");
            try writeEscaped(writer, prefix);
            try writer.writeAll("index.html\">API</a> / <a href=\"");
            try writeEscaped(writer, prefix);
            try writer.writeAll("index.html\">");
            try writeEscaped(writer, pkg.spec.name);
            try writer.writeAll("</a> / <code>");
            try writeEscaped(writer, module.name);
            try writer.writeAll("</code></p>\n");

            try writer.writeAll("<h1>");
            try writeEscaped(writer, module.name);
            try writer.writeAll("<span class=\"api-pkg\">");
            try writeEscaped(writer, pkg.spec.name);
            try writer.writeAll("</span></h1>\n");
            if (module.audience == .internal) {
                // Say it out loud: this page exists for completeness, not for learning.
                try writer.writeAll("<p class=\"internal-banner\"><span>内部実装</span> ");
                try writeInlineCode(writer, "このファイルは FFI 宣言・契約テストなどの内部実装です。ライブラリを使うだけなら読む必要はありません。");
                try writer.writeAll(" 使い方は <a href=\"");
                try writeEscaped(writer, prefix);
                try writer.writeAll("docs/learn/ja/start.html\">はじめての ziggurats（10 分）</a> と API リファレンスの公開モジュールから入ってください。</p>\n");
            }
            try writer.writeAll("<p class=\"api-path\"><a href=\"");
            try writeEscaped(writer, repo_blob_base);
            try writeEscaped(writer, module.path);
            try writer.writeAll("\">");
            try writeEscaped(writer, module.path);
            try writer.print("</a> · 公開宣言 {d} 件</p>\n", .{declCount(module)});
            if (module.access.len > 0) {
                // zig doc shows the file path and stops there. The first thing a reader needs is
                // the line to paste into their own file, so say it before the prose.
                try writer.writeAll("<p class=\"api-import\"><span>読み込み</span><code>const ");
                if (std.mem.lastIndexOfScalar(u8, module.access, '.')) |dot| {
                    if (dot + 1 <= module.access.len and
                        std.mem.startsWith(u8, module.access, pkg.spec.name) and
                        pkg.spec.name.len + 1 <= dot + 1 and
                        pkg.spec.name.len < module.access.len and
                        module.access[pkg.spec.name.len] == '.')
                    {
                        try writeEscaped(writer, module.access[dot + 1 ..]);
                        try writer.writeAll(" = @import(&quot;");
                        try writeEscaped(writer, pkg.spec.name);
                        try writer.writeAll("&quot;).");
                        try writeEscaped(writer, module.access[pkg.spec.name.len + 1 ..]);
                        try writer.writeByte(';');
                    } else {
                        try writeEscaped(writer, module.access[dot + 1 ..]);
                        try writer.writeAll(" = @import(&quot;");
                        try writeEscaped(writer, pkg.spec.name);
                        try writer.writeAll("&quot;);");
                    }
                } else {
                    try writeEscaped(writer, pkg.spec.name);
                    try writer.writeAll(" = @import(&quot;");
                    try writeEscaped(writer, pkg.spec.name);
                    try writer.writeAll("&quot;);");
                }
                try writer.writeAll("</code></p>\n");
            }

            if (module.doc.len > 0) {
                try writer.writeAll("<div class=\"api-moduledoc prose\">");
                try writer.writeAll(try renderDocMarkdown(arena, module.doc, href, module.path, &links, index));
                try writer.writeAll("</div>\n");
            }

            if (module.decls.len > 0) {
                try writer.writeAll("<nav class=\"api-toc\"><strong>このファイルの宣言</strong><ul>");
                for (module.decls) |decl| {
                    try writer.writeAll("<li><a href=\"#");
                    try writeEscaped(writer, decl.name);
                    try writer.print("\"><span class=\"api-kind\">{s}</span>", .{kindGlyph(decl.kind)});
                    try writeEscaped(writer, decl.name);
                    try writer.writeAll("</a></li>");
                }
                try writer.writeAll("</ul></nav>\n");
            }

            for (module.decls) |decl| {
                try renderDecl(arena, writer, decl, module.decls, module.path, href, &links, index);
            }

            if (module.decls.len == 0) {
                try writer.writeAll("<p class=\"api-undoc\">このファイルには公開宣言がありません（内部実装のみ）。</p>\n");
            }

            // Declarations only. The members are one `<details>` away in the body and a 24-field
            // struct would otherwise push the whole module out of the "8 entries or fewer" heuristic
            // that decides whether the TOC starts open.
            var toc_list: std.ArrayListUnmanaged(markdown.Heading) = .empty;
            for (module.decls) |decl| {
                try toc_list.append(arena, .{ .level = 2, .id = decl.name, .text = decl.name });
            }

            try pages.append(arena, .{
                .href = href,
                .title = try std.fmt.allocPrint(arena, "{s}/{s}", .{ pkg.spec.name, module.slug }),
                .toc = try toc_list.toOwnedSlice(arena),
                .body = try body.toOwnedSlice(),
                .plain = try searchText(arena, module),
                .links = try links.toOwnedSlice(arena),
                .audience = module.audience,
            });
        }

        // Package index.
        var body: std.Io.Writer.Allocating = .init(arena);
        defer body.deinit();
        const writer = &body.writer;
        var links: std.ArrayListUnmanaged(markdown.Link) = .empty;

        const coverage = coverageOf(pkg);
        try writer.writeAll("<p class=\"api-crumbs\"><a href=\"");
        try writeEscaped(writer, try relativePrefix(arena, pkg_href));
        try writer.writeAll("index.html\">API</a> / <code>");
        try writeEscaped(writer, pkg.spec.name);
        try writer.writeAll("</code></p>\n");
        try writer.writeAll("<h1>");
        try writeEscaped(writer, pkg.spec.name);
        try writer.writeAll("</h1>\n");
        try writer.writeAll("<p class=\"api-path\">ルート <a href=\"");
        try writeEscaped(writer, repo_blob_base);
        try writeEscaped(writer, pkg.spec.root);
        try writer.writeAll("\">");
        try writeEscaped(writer, pkg.spec.root);
        try writer.writeAll("</a></p>\n");
        try writer.writeAll("<p class=\"api-blurb\">");
        try writeInlineCode(writer, pkg.spec.blurb);
        try writer.writeAll("</p>\n");
        try writer.print(
            "<p class=\"api-stats\">公開モジュール {d} 件 · 公開宣言 {d} 件 · ドキュメントコメント {d} 件（{d}%）</p>\n",
            .{ userModuleCount(pkg), coverage.total, coverage.documented, percent(coverage.documented, coverage.total) },
        );
        if (coverage.member_total > 0) {
            try writer.print(
                "<p class=\"api-blurb\">宣言とは別に、型メンバと enum ケースが {d} 件あります（うちドキュメントコメントあり {d} 件、" ++
                    "{d}%）。上の {d}% は宣言だけを数えた値です: フィールド 24 個の <code>WindowConfig</code> は" ++
                    "宣言 1 件として数え、メンバはここで別に報告しています。</p>\n",
                .{
                    coverage.member_total,
                    coverage.member_documented,
                    percent(coverage.member_documented, coverage.member_total),
                    percent(coverage.documented, coverage.total),
                },
            );
        }
        if (coverage.internal_total > 0) {
            try writer.print(
                "<p class=\"api-blurb\">このほかに内部モジュール（FFI 宣言・契約テスト）が {d} 件あります。" ++
                    "読み手が使う API ではないため、下の一覧では畳んであり、文書化率の計算からも外しています。</p>\n",
                .{pkg.modules.len - userModuleCount(pkg)},
            );
        }

        try writer.writeAll("<h2>モジュール</h2>\n<ul class=\"api-modules\">\n");
        for (pkg.modules) |module| {
            if (module.audience == .internal) continue;
            try renderModuleEntry(arena, writer, module, pkg_href, pkg.spec.root, &links, index);
        }
        try writer.writeAll("</ul>\n");

        if (pkg.modules.len > userModuleCount(pkg)) {
            // Collapsed: an embedder can still find `gtk_bindings`, but the default reading path
            // never shows it.
            try writer.writeAll("<details class=\"api-internal\"><summary>内部モジュール（FFI バインディング・契約テスト）</summary>\n<ul class=\"api-modules\">\n");
            for (pkg.modules) |module| {
                if (module.audience != .internal) continue;
                try renderModuleEntry(arena, writer, module, pkg_href, pkg.spec.root, &links, index);
            }
            try writer.writeAll("</ul>\n</details>\n");
        }

        try writer.writeAll("<h2>宣言一覧</h2>\n<div class=\"api-index\">\n");
        for (pkg.modules) |module| {
            if (module.audience == .internal) continue;
            for (module.decls) |decl| {
                try writer.writeAll("<a class=\"api-chip\" href=\"");
                try writeEscaped(writer, module.slug);
                try writer.writeAll(".html#");
                try writeEscaped(writer, decl.name);
                try writer.print("\"><span class=\"api-kind\">{s}</span>", .{kindGlyph(decl.kind)});
                try writeEscaped(writer, decl.name);
                try writer.writeAll("</a>\n");
            }
        }
        try writer.writeAll("</div>\n");

        try pages.append(arena, .{
            .href = pkg_href,
            .title = pkg.spec.name,
            .body = try body.toOwnedSlice(),
            .links = try links.toOwnedSlice(arena),
        });
    }

    // The A–Z index across every package.
    {
        const href = "docs/api/index.html";
        var body: std.Io.Writer.Allocating = .init(arena);
        defer body.deinit();
        const writer = &body.writer;

        var all: Coverage = .{};
        var module_count: usize = 0;
        for (packages_in) |pkg| {
            all.add(coverageOf(pkg));
            module_count += userModuleCount(pkg);
        }

        try writer.writeAll("<h1>API リファレンス</h1>\n");
        try writer.print(
            "<p class=\"api-blurb\">{d} パッケージ / {d} モジュール / 公開宣言 {d} 件。すべて<b>このリポジトリのソースから生成</b>しています" ++
                "（シグネチャ・<code>///</code> ドキュメント・ソース行へのリンク）。ドキュメントコメントが書かれているのは {d} 件（{d}%）。</p>\n",
            .{ packages_in.len, module_count, all.total, all.documented, percent(all.documented, all.total) },
        );
        if (all.member_total > 0) {
            try writer.print(
                "<p class=\"api-blurb\">宣言とは別に、型メンバと enum ケースが {d} 件あります（うちドキュメントコメントあり {d} 件、" ++
                    "{d}%）。宣言の文書化率とメンバの文書化率は別々に数えています。</p>\n",
                .{ all.member_total, all.member_documented, percent(all.member_documented, all.member_total) },
            );
        }
        if (all.internal_total > 0) {
            try writer.print(
                "<p class=\"api-blurb\">FFI バインディングや契約テスト（内部モジュール {d} 宣言）は、この数値にも A–Z 索引にも含めていません。" ++
                    "各パッケージのページで折り畳んであります。</p>\n",
                .{all.internal_total},
            );
        }

        try writer.writeAll("<table class=\"api-packages\"><thead><tr><th>パッケージ</th><th>説明</th><th>宣言</th><th>文書化</th></tr></thead><tbody>\n");
        for (packages_in) |pkg| {
            const coverage = coverageOf(pkg);
            try writer.writeAll("<tr><td><a href=\"");
            try writeEscaped(writer, pkg.spec.name);
            try writer.writeAll("/index.html\"><code>");
            try writeEscaped(writer, pkg.spec.name);
            try writer.writeAll("</code></a></td><td>");
            try writeInlineCode(writer, pkg.spec.blurb);
            try writer.print("</td><td class=\"num\">{d}</td><td class=\"num\">{d}%</td></tr>\n", .{ coverage.total, percent(coverage.documented, coverage.total) });
        }
        try writer.writeAll("</tbody></table>\n");

        try writer.writeAll("<h2 id=\"az\">A–Z 索引</h2>\n<p class=\"api-blurb\">公開モジュールの宣言（型のメンバと内部モジュールは含みません）。</p>\n<div class=\"api-index api-index-wide\">\n");
        for (packages_in) |pkg| {
            for (pkg.modules) |module| {
                if (module.audience == .internal) continue;
                for (module.decls) |decl| {
                    try writer.writeAll("<a class=\"api-chip\" href=\"");
                    try writeEscaped(writer, pkg.spec.name);
                    try writer.writeByte('/');
                    try writeEscaped(writer, module.slug);
                    try writer.writeAll(".html#");
                    try writeEscaped(writer, decl.name);
                    try writer.print("\"><span class=\"api-kind\">{s}</span>", .{kindGlyph(decl.kind)});
                    try writeEscaped(writer, decl.name);
                    try writer.writeAll("<span class=\"api-where\">");
                    try writeEscaped(writer, module.slug);
                    try writer.writeAll("</span></a>\n");
                }
            }
        }
        try writer.writeAll("</div>\n");

        try pages.append(arena, .{
            .href = href,
            .title = "API リファレンス",
            .body = try body.toOwnedSlice(),
        });
    }

    std.mem.sort(Page, pages.items, {}, struct {
        fn lessThan(_: void, a: Page, b: Page) bool {
            return std.mem.order(u8, a.href, b.href) == .lt;
        }
    }.lessThan);
    return pages.toOwnedSlice(arena);
}

/// Text the site search indexes for an API page: the module documentation plus every declaration
/// name, so typing `dispatch` or `Options` finds the page even when the prose never repeats it.
pub fn searchText(arena: Allocator, module: Module) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;
    if (module.doc.len > 0) try w.print("{s} ", .{try firstParagraph(arena, module.doc)});
    for (module.decls) |decl| {
        try w.print("{s} {s} ", .{ decl.name, decl.signature });
        for (decl.members) |member| try w.print("{s} ", .{member.name});
    }
    return out.toOwnedSlice();
}

/// Declarations plus their members — the count printed next to a module.
pub fn declCount(module: Module) usize {
    var n: usize = 0;
    for (module.decls) |decl| n += 1 + decl.members.len;
    return n;
}

const testing = std.testing;

test "buildPages writes a module page, a package index and the A–Z index" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\//! Demo module.
        \\
        \\/// Says hi.
        \\pub fn hello() void {}
        \\
        \\pub const Options = struct {
        \\    /// How many.
        \\    count: u32 = 0,
        \\};
    ;
    var module = try scan.scanModule(arena, "src/demo/mod.zig", source);
    module.slug = "mod";
    module.access = "zts_demo";
    const modules = [_]Module{module};
    const packages = [_]Package{.{ .spec = .{ .name = "zts_demo", .root = "src/demo/mod.zig", .blurb = "A `demo`." }, .modules = &modules }};
    var index = xref_index.Index.init(arena);

    const pages = try buildPages(arena, &packages, &index);
    try testing.expectEqual(@as(usize, 3), pages.len);
    // Sorted by href: the A–Z index, then the package index, then the module page.
    try testing.expectEqualStrings("docs/api/index.html", pages[0].href);
    try testing.expectEqualStrings("docs/api/zts_demo/index.html", pages[1].href);
    try testing.expectEqualStrings("docs/api/zts_demo/mod.html", pages[2].href);

    const page = pages[2];
    try testing.expectEqualStrings("zts_demo/mod", page.title);
    try testing.expect(std.mem.indexOf(u8, page.body, "id=\"hello\"") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "id=\"Options.count\"") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "zts_demo = @import(&quot;zts_demo&quot;);") != null or
        std.mem.indexOf(u8, page.body, "zts_demo = @import(\"zts_demo\");") != null);
    try testing.expectEqual(@as(usize, 2), page.toc.len);
    try testing.expect(std.mem.indexOf(u8, pages[1].body, "<code>demo</code>") != null);
    try testing.expectEqual(@as(usize, 3), declCount(module));
}
