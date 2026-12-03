//! Pages that have no Markdown source of their own: the internals index, the generated directory
//! landing pages, the error index, the localised 404, and the machine-readable companions
//! (`llms.txt`, `llms-full.txt`, `sitemap.xml`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const site = @import("site.zig");
const i18n = @import("i18n.zig");
const corpus = @import("main_corpus.zig");
const link_mod = @import("main_links.zig");
const render = @import("main_render.zig");

const GroupKey = corpus.GroupKey;
const internals_href = corpus.internals_href;
const errors_href = corpus.errors_href;
const ErrorEntry = link_mod.ErrorEntry;
const writeEscaped = render.writeEscaped;

pub const Section = struct { dir: []const u8, entries: []const site.DirectoryEntry };

/// Groups rendered pages by their directory and builds the teaser list for each section page.
pub fn buildSectionIndexes(arena: Allocator, rendered: anytype) ![]const Section {
    var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    // A directory that already has a hand-written `index.md` keeps it: the reader path
    // (`docs/learn/ja/guides/index.html`) is an argument for reading on, not an alphabetical list,
    // and silently overwriting it would also make the generator's own links point at a page that
    // says something else.
    for (rendered) |page| {
        const dir = page.href[0 .. std.mem.lastIndexOfScalar(u8, page.href, '/') orelse 0];
        if (dir.len == 0) continue;
        if (std.mem.eql(u8, page.title, "")) continue;
        var known = false;
        for (dirs.items) |existing| if (std.mem.eql(u8, existing, dir)) {
            known = true;
        };
        if (known) continue;
        var has_index = false;
        for (rendered) |other| {
            if (other.href.len == dir.len + 11 and std.mem.startsWith(u8, other.href, dir) and
                std.mem.eql(u8, other.href[dir.len..], "/index.html")) has_index = true;
        }
        if (!has_index) try dirs.append(arena, dir);
    }
    std.mem.sort([]const u8, dirs.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    const sections = try arena.alloc(Section, dirs.items.len);
    for (dirs.items, sections) |dir, *section| {
        var entries: std.ArrayListUnmanaged(site.DirectoryEntry) = .empty;
        for (rendered) |page| {
            const page_dir = page.href[0 .. std.mem.lastIndexOfScalar(u8, page.href, '/') orelse 0];
            if (!std.mem.eql(u8, page_dir, dir)) continue;
            // A `.en.html` mirror is reached through the language switcher, not by listing it as
            // a second, unexplained page in the directory index.
            if (std.mem.endsWith(u8, page.source, ".en.md")) continue;
            try entries.append(arena, .{
                .href = page.href,
                .title = page.title,
                .summary = teaser(page.document.plain, page.title),
            });
        }
        section.* = .{ .dir = dir, .entries = try entries.toOwnedSlice(arena) };
    }
    return sections;
}

/// The first paragraph of a page, minus the repeated title (the H1 is already the link text).
fn teaser(plain: []const u8, title: []const u8) []const u8 {
    var text = plain;
    if (std.mem.startsWith(u8, text, title)) text = std.mem.trimStart(u8, text[title.len..], " ");
    return truncateChars(text, 120);
}

/// First `max` characters of `text`, cut on a UTF-8 boundary and without newlines.
fn truncateChars(text: []const u8, max: usize) []const u8 {
    var out: usize = 0;
    var count: usize = 0;
    while (out < text.len and count < max) : (count += 1) {
        out += 1;
        while (out < text.len and (text[out] & 0xC0) == 0x80) out += 1;
    }
    const slice = text[0..out];
    return if (slice.len == text.len) slice else std.mem.trimEnd(u8, slice, " ");
}

const InternalsSection = struct { heading: []const u8, prefix: []const u8 };

const internals_sections = [_]InternalsSection{
    .{ .heading = "アーキテクチャ（設計メモ）", .prefix = "docs/architecture/" },
    .{ .heading = "設計判断（ADR）", .prefix = "docs/decisions/" },
    .{ .heading = "ロードマップ", .prefix = "docs/roadmap/" },
    .{ .heading = "タスクシート", .prefix = "docs/tasks/" },
    .{ .heading = "環境・CI", .prefix = "docs/environment/" },
};

/// The one page that lists everything the sidebar deliberately stopped showing, with teasers so it
/// stays navigable. Every entry keeps working — this de-emphasises the internals, it does not hide
/// them.
/// Shown at the top of every internal page: keeps the "this is not the manual" signal visible even
/// when the page is reached from an old link or a search engine.
pub fn internalsBanner(arena: Allocator, href: []const u8) ![]const u8 {
    const root = try site.rootPrefix(arena, href);
    return std.fmt.allocPrint(
        arena,
        "<p class=\"internal-banner\"><span>内部資料</span> 実装の意図と経緯の記録です。使うためのドキュメントは " ++
            "<a href=\"{s}docs/INDEX.html\">ドキュメント索引</a> / <a href=\"{s}docs/api/index.html\">API リファレンス</a> にあります。</p>\n",
        .{ root, root },
    );
}

pub fn renderInternalsBody(arena: Allocator, rendered: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;

    try w.writeAll("<h1>内部資料</h1>\n<p class=\"api-blurb\">実装の<strong>意図・経緯・作業記録</strong>です。");
    try w.writeAll("「どう使うか」は <a href=\"../INDEX.html\">ドキュメント索引</a> と ");
    try w.writeAll("<a href=\"../api/index.html\">API リファレンス</a> にあります。ここは「なぜそうなっているか」を");
    try w.writeAll("知りたいときだけ読む場所で、サイトのナビゲーションと検索からは意図的に外しています。</p>\n");

    for (internals_sections) |section| {
        var count: usize = 0;
        for (rendered) |page| {
            if (std.mem.startsWith(u8, page.source, section.prefix)) count += 1;
        }
        if (count == 0) continue;

        try w.writeAll("<h2>");
        try writeEscaped(w, section.heading);
        try w.print(" <span class=\"api-count\">{d}</span></h2>\n<ul class=\"internals-list\">\n", .{count});
        for (rendered) |page| {
            if (!std.mem.startsWith(u8, page.source, section.prefix)) continue;
            try w.writeAll("<li><a href=\"");
            try writeEscaped(w, try site.relativeHref(arena, internals_href, page.href));
            try w.writeAll("\">");
            try writeEscaped(w, page.title);
            try w.writeAll("</a>");
            const text = teaser(page.document.plain, page.title);
            if (text.len > 0) {
                try w.writeAll("<p>");
                try writeEscaped(w, text);
                try w.writeAll("</p>");
            }
            try w.writeAll("</li>\n");
        }
        try w.writeAll("</ul>\n");
    }

    // `AGENTS.md` sits at the repository root but is agent-facing like the rest of this page.
    for (rendered) |page| {
        if (!std.mem.eql(u8, page.source, "AGENTS.md")) continue;
        try w.writeAll("<h2>エージェント運用</h2>\n<ul class=\"internals-list\">\n<li><a href=\"");
        try writeEscaped(w, try site.relativeHref(arena, internals_href, page.href));
        try w.writeAll("\">");
        try writeEscaped(w, page.title);
        try w.writeAll("</a><p>新規チャット・記憶リセット直後に読む運用ハブ（開発憲法）。</p></li>\n</ul>\n");
    }

    return out.toOwnedSlice();
}

const site_url = "https://umiturtle.github.io/Z-Ts/";

pub fn renderLlmsTxt(arena: Allocator, groups_ja: []const site.Group, groups_en: []const site.Group, rendered: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("# ziggurats\n\n");
    try w.writeAll("> Tauri v2 のプロトコルとプラグインを Zig 0.17 で再実装したツールキット。" ++
        "同じアプリコードからネイティブ WebView / Live Preview / 静的 SSG の 3 つを生成する。\n>\n" ++
        "> A Zig 0.17 reimplementation of the Tauri v2 protocol and plugins. One app source, " ++
        "three artefacts: native WebView, browser Live Preview, static site.\n\n");
    try w.writeAll("- 対応: Zig 0.17.1 / Tauri v2（`@tauri-apps/api` を無改変で利用）\n");
    try w.writeAll("- パッケージ: zts_foundation, zts_web, zts_core, zts_rpc, zts_bridge, zts_webview, zts_tauri, zts_wasm, zts_ssg, z_ts\n");
    try w.writeAll("- 全文 / full text: llms-full.txt / エラー索引: docs/reference/errors.html\n");
    try w.writeAll(
        // The first thing a model should be told is where a human starts, in both languages.
        "- はじめかた / start here: docs/learn/ja/start.html (10 分) · docs/learn/en/start.html (10 min)\n" ++
            "- 学習パス / learning path: docs/learn/ja/index.html · docs/learn/en/index.html\n\n",
    );

    for ([_][2][]const u8{ .{ "日本語", "ja" }, .{ "English", "en" } }, 0..) |lang, lang_index| {
        try w.print("# {s}\n\n", .{lang[0]});
        const groups = if (lang_index == 0) groups_ja else groups_en;
        for (groups) |group| {
            if (std.mem.eql(u8, group.heading, GroupKey.internals.heading(.ja))) continue;
            if (std.mem.eql(u8, group.heading, GroupKey.internals.heading(.en))) continue;
            try w.print("## {s}\n\n", .{group.heading});
            for (group.entries) |entry| {
                // One line per page: the title, then the first sentence of the page itself so the
                // reader (human or model) can decide without fetching it.
                var summary: []const u8 = "";
                for (rendered) |page| {
                    if (!std.mem.eql(u8, page.href, entry.href)) continue;
                    summary = teaser(page.document.plain, page.title);
                }
                if (summary.len > 0) {
                    try w.print("- [{s}]({s}{s}): {s}\n", .{ entry.title, site_url, entry.href, summary });
                } else {
                    try w.print("- [{s}]({s}{s})\n", .{ entry.title, site_url, entry.href });
                }
            }
            try w.writeAll("\n");
        }
    }
    return out.toOwnedSlice();
}

/// `llms-full.txt`: every reader-facing page, in sidebar order, as plain text.
pub fn renderLlmsFull(arena: Allocator, rendered: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;
    for (rendered) |page| {
        if (page.key == .internals or page.key == .hidden) continue;
        try w.print("\n\n===== {s} ====\nURL: {s}{s}\n\n", .{ page.title, site_url, page.href });
        try w.writeAll(page.document.plain);
    }
    try w.writeAll("\n");
    return out.toOwnedSlice();
}

pub fn renderSitemap(arena: Allocator, pages: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try w.writeAll("<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
    for (pages) |page| {
        try w.print("  <url><loc>{s}{s}</loc></url>\n", .{ site_url, page });
    }
    try w.writeAll("</urlset>\n");
    return out.toOwnedSlice();
}

pub fn renderNotFoundBody(arena: Allocator, lang: i18n.Lang, prefix: []const u8) ![]const u8 {
    const s = i18n.strings(lang);
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;
    try w.print("<h1>{s}</h1>\n<p>{s}</p>\n", .{ s.not_found_title, s.not_found_body });
    try w.writeAll("<ul class=\"notfound\">");
    // Five links, not a menu: two ways back into the path (the first step and its hub), the map of
    // every page, and the dictionary. The 404 used to list six section pages, which asked a lost
    // reader to pick a section before knowing where they were.
    const Link = struct { href: []const u8, label: []const u8 };
    const links: []const Link = if (lang == .en) &.{
        .{ .href = "en/index.html", .label = "Home" },
        .{ .href = "docs/learn/en/start.html", .label = "Your first ten minutes" },
        .{ .href = "docs/learn/en/index.html", .label = "The learning path" },
        .{ .href = "docs/INDEX.en.html", .label = "Documentation index" },
        .{ .href = "docs/api/index.html", .label = "API reference (A–Z)" },
    } else &.{
        .{ .href = "index.html", .label = "ホーム" },
        .{ .href = "docs/learn/ja/start.html", .label = "はじめての ziggurats（10 分）" },
        .{ .href = "docs/learn/ja/index.html", .label = "学習パス" },
        .{ .href = "docs/INDEX.html", .label = "ドキュメント索引" },
        .{ .href = "docs/api/index.html", .label = "API リファレンス（A–Z）" },
    };
    for (links) |link| {
        try w.print("<li><a href=\"{s}{s}\">{s}</a></li>", .{ prefix, link.href, link.label });
    }
    try w.writeAll("</ul>\n");
    return out.toOwnedSlice();
}

/// The error index body. One `<section>` per name, anchored `error.<Name>` so that
/// `` `error.InvalidName` `` anywhere in the corpus lands here without a redirect table.
pub fn renderErrorsBody(arena: Allocator, errors: []const ErrorEntry) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;

    try w.writeAll("<p class=\"api-crumbs\"><a href=\"../api/index.html\">API</a> / <code>error</code></p>\n");
    try w.writeAll("<h1>エラー索引</h1>\n");
    try w.print(
        "<p class=\"api-blurb\">このページは <code>src/**/*.zig</code> の <code>error{{…}}</code> から" ++
            "自動生成しています（{d} 件）。ライブラリが実際に宣言している名前だけを載せるので、" ++
            "「ドキュメントにはあるが存在しないエラー」は起こりません。逆向きも同じで、" ++
            "名前を変えると <code>error.旧名</code> へのリンクが壊れてビルドが落ちます。</p>\n",
        .{errors.len},
    );
    try w.writeAll("<p class=\"api-blurb\">使い方（どのエラーをどう扱うか）は " ++
        "<a href=\"../learn/ja/guides/troubleshooting.html\">トラブルシューティング</a>、" ++
        "API のどこで返るかは各宣言のシグネチャを見てください。</p>\n");

    try w.writeAll("<div class=\"error-grid\">\n");
    for (errors) |entry| {
        try w.print("<section class=\"error-entry\" id=\"error.{s}\">\n", .{entry.name});
        try w.print("<h2><code>error.{s}</code></h2>\n", .{entry.name});
        try w.writeAll("<p class=\"error-files\">");
        for (entry.files, 0..) |file, i| {
            if (i > 0) try w.writeAll(" · ");
            try w.print("<a href=\"https://github.com/umiturtle/Z-Ts/blob/main/{s}\">{s}</a>", .{ file, file });
        }
        try w.writeAll("</p>\n</section>\n");
    }
    try w.writeAll("</div>\n");
    return out.toOwnedSlice();
}

/// Plain text for the search index: the names, so `InvalidName` finds the entry.
pub fn errorIndexPlain(arena: Allocator, errors: []const ErrorEntry) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    for (errors) |entry| try out.writer.print("error.{s} {s} ", .{ entry.name, entry.name });
    return out.toOwnedSlice();
}
