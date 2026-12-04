//! The landing page: two of them exist (`/index.html` and `/en/index.html`) and they are the same
//! generator with a different [`i18n.Lang`], so the two languages cannot drift apart.

const std = @import("std");
const Allocator = std.mem.Allocator;
const site = @import("site.zig");
const i18n = @import("i18n.zig");
const learn_path = @import("learn_path.zig");
const links = @import("main_links.zig");
const render = @import("main_render.zig");

const ApiSite = links.ApiSite;
const writeEscaped = render.writeEscaped;

/// The landing page. Two of them exist (`/index.html` and `/en/index.html`) and they are the same
/// generator with a different `Lang`, so the two languages cannot drift apart.
///
/// Shape (P19: the home page is an entrance, not an index):
///   hero → 4 entry points → features → every page, folded away.
pub fn renderLanding(arena: Allocator, lang: i18n.Lang, groups: []const site.Group, api: ApiSite, error_count: usize) ![]const u8 {
    const str = i18n.strings(lang);
    const prefix: []const u8 = if (lang == .en) "../" else "";
    const learn = if (lang == .en) "docs/learn/en" else "docs/learn/ja";

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;

    try w.print(
        \\<!doctype html>
        \\<html lang="{s}" data-theme="light">
        \\<head>
        \\<meta charset="utf-8" />
        \\<meta name="viewport" content="width=device-width, initial-scale=1" />
        \\<meta name="color-scheme" content="light dark" />
        \\<title>ziggurats — Tauri in Zig</title>
        \\<meta name="description" content="{s}" />
        \\<link rel="alternate" hreflang="{s}" href="{s}{s}" />
        \\<link rel="stylesheet" href="{s}assets/site.css" />
        \\<link rel="icon" href="{s}assets/favicon.svg" type="image/svg+xml" />
        \\<script>document.documentElement.dataset.js="1";try{{var t=localStorage.getItem("zts-theme");if(t==="light"||t==="dark"){{document.documentElement.dataset.theme=t}}else if(window.matchMedia&&matchMedia("(prefers-color-scheme: dark)").matches){{document.documentElement.dataset.theme="dark"}}}}catch(e){{}}</script>
        \\</head>
        \\<body class="landing" data-root="{s}" data-lang="{s}">
        \\<header class="topbar landing-topbar">
        \\  <a class="brand" href="{s}{s}"><span class="brand-mark">{s}</span><span class="brand-name">ziggurats</span></a>
        \\  <span class="version-pill">v0.2.0</span>
        \\  {s}
        \\  <div class="topbar-actions">
        \\    <nav class="langs" aria-label="{s}"><a href="{s}index.html" hreflang="ja"{s}>日本語</a><a href="{s}en/index.html" hreflang="en"{s}>English</a></nav>
        \\    <button class="icon-btn" type="button" aria-label="{s}" data-theme-toggle>
        \\      <svg class="i-sun" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4.2" /><path d="M12 2v2.6M12 19.4V22M2 12h2.6M19.4 12H22M4.9 4.9l1.9 1.9M17.2 17.2l1.9 1.9M19.1 4.9l-1.9 1.9M6.8 17.2l-1.9 1.9" /></svg>
        \\      <svg class="i-moon" viewBox="0 0 24 24" aria-hidden="true"><path d="M20 14.5A8.5 8.5 0 0 1 9.5 4a8.5 8.5 0 1 0 10.5 10.5Z" /></svg>
        \\    </button>
        \\    <a class="icon-btn gh" href="https://github.com/umiturtle/ZigguraTs" target="_blank" rel="noopener" aria-label="{s}"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2a10 10 0 0 0-3.16 19.49c.5.09.68-.22.68-.48v-1.7c-2.78.6-3.37-1.34-3.37-1.34-.45-1.16-1.11-1.47-1.11-1.47-.91-.62.07-.6.07-.6 1 .07 1.53 1.03 1.53 1.03.89 1.53 2.34 1.09 2.91.83.09-.65.35-1.09.63-1.34-2.22-.25-4.55-1.11-4.55-4.94 0-1.09.39-1.98 1.03-2.68-.1-.25-.45-1.27.1-2.65 0 0 .84-.27 2.75 1.02a9.5 9.5 0 0 1 5 0c1.91-1.29 2.75-1.02 2.75-1.02.55 1.38.2 2.4.1 2.65.64.7 1.03 1.59 1.03 2.68 0 3.84-2.34 4.68-4.57 4.93.36.31.68.92.68 1.85v2.75c0 .27.18.58.69.48A10 10 0 0 0 12 2Z" /></svg></a>
        \\  </div>
        \\</header>
        \\
    , .{
        lang.code(),                                        str.landing_lede,
        lang.other().code(),                                prefix,
        if (lang == .en) "index.html" else "en/index.html", prefix,
        prefix,                                             prefix,
        lang.code(),                                        prefix,
        if (lang == .en) "en/index.html" else "index.html", site.brand_mark_svg,
        try site.renderTopnav(arena, lang, prefix, ""),     str.language,
        prefix,                                             if (lang == .ja) " class=\"active\" aria-current=\"true\"" else "",
        prefix,                                             if (lang == .en) " class=\"active\" aria-current=\"true\"" else "",
        str.theme,                                          str.github,
    });

    try w.print(
        \\<main class="landing-main">
        \\  <section class="hero-grid">
        \\    <div class="hero">
        \\      <p class="eyebrow"><span class="dot" aria-hidden="true"></span>{s}</p>
        \\      <h1>{s}<br /><span class="accent">{s}</span></h1>
        \\      <p class="lede">{s}</p>
        \\      <div class="cta">
        \\        <a class="button primary" href="{s}{s}/start.html">{s}<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12h14M13 6l6 6-6 6" /></svg></a>
        \\        <a class="button" href="{s}{s}/tutorials/index.html">{s}</a>
        \\        <a class="button ghost" href="{s}docs/api/index.html">{s}</a>
        \\        <a class="button ghost" href="https://github.com/umiturtle/ZigguraTs/releases/latest" target="_blank" rel="noopener">{s}<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 4v10m0 0 4-4m-4 4-4-4M5 19h14" /></svg></a>
        \\      </div>
        \\      <p class="hero-meta">{s}</p>
        \\    </div>
        \\    <div class="terminal-card" aria-label="zts">
        \\      <div class="terminal-bar">
        \\        <span class="t-dot r"></span><span class="t-dot y"></span><span class="t-dot g"></span>
        \\        <span class="terminal-title">zts · quickstart</span>
        \\        <button class="terminal-copy" type="button" data-copy-terminal>{s}</button>
        \\      </div>
        \\      <pre class="code"><code><span class="c-cmd">$ zts init my-app</span>
        \\<span class="c-out">zts: created my-app (6 files)</span>
        \\<span class="c-cmd">$ cd my-app &amp;&amp; zts dev</span>
        \\<span class="c-out">zts: my_app — serving web/ at http://127.0.0.1:5173/</span>
        \\<span class="c-cmd">$ zts build</span>
        \\<span class="c-out">zts: building my_app (ReleaseSmall)
        \\zts: built zig-out/bin/my_app</span></code></pre>
        \\    </div>
        \\  </section>
        \\
    , .{
        str.landing_eyebrow,      str.landing_title_a,
        str.landing_title_b,      str.landing_lede,
        prefix,                   learn,
        str.landing_cta_start,    prefix,
        learn,                    str.landing_cta_tutorial,
        prefix,                   str.landing_cta_api,
        str.landing_cta_download, str.landing_meta,
        str.copy,
    });

    // ---- 3-artefact bento ----------------------------------------------------
    try w.print(
        \\<section class="bento" aria-labelledby="bento-title">
        \\  <h2 class="section-title" id="bento-title">{s}</h2>
        \\  <div class="bento-grid">
        \\    <article class="bento-card"><span class="bento-tag">{s}</span><h3>{s}</h3><p>{s}</p></article>
        \\    <article class="bento-card"><span class="bento-tag">{s}</span><h3>{s}</h3><p>{s}</p></article>
        \\    <article class="bento-card"><span class="bento-tag">{s}</span><h3>{s}</h3><p>{s}</p></article>
        \\  </div>
        \\</section>
    , .{
        str.bento_title,
        str.bento_1_tag,
        str.bento_1_t,
        str.bento_1_b,
        str.bento_2_tag,
        str.bento_2_t,
        str.bento_2_b,
        str.bento_3_tag,
        str.bento_3_t,
        str.bento_3_b,
    });

    // ---- the path, before any other choice ------------------------------------
    // Five numbered steps, generated from the same table the per-page rail uses. A newcomer should
    // never have to choose between "concepts" and "tutorial" before seeing what either is.
    try w.print("<section class=\"landing-path\" aria-labelledby=\"path-title\"><div class=\"landing-path-head\"><h2 class=\"section-title\" id=\"path-title\">{s}</h2><p class=\"landing-path-lede\">{s}</p><span class=\"landing-path-total\">{s}</span></div><ol>", .{
        str.landing_path_title,
        str.landing_path_lede,
        // Runtime string (`{d} 分` / `{d} minutes`): substitute rather than `allocPrint`.
        try std.mem.replaceOwned(u8, arena, str.landing_path_total, "{d}", try std.fmt.allocPrint(arena, "{d}", .{learn_path.totalMinutes()})),
    });
    for (learn_path.steps, 0..) |step, step_index| {
        const step_lang: learn_path.Lang = switch (lang) {
            .ja => .ja,
            .en => .en,
        };
        const target = try learn_path.pageHref(arena, step_lang, step);
        try w.print("<li class=\"landing-step\"><a href=\"{s}{s}\"><span class=\"step-num\" aria-hidden=\"true\">{d}</span><span class=\"step-body\"><strong>{s}</strong><span class=\"step-blurb\">{s}</span>", .{
            prefix,
            target,
            step_index + 1,
            step.title.get(step_lang),
            step.blurb.get(step_lang),
        });
        if (step.minutes > 0) {
            try w.print("<span class=\"step-min\">{d} {s}</span>", .{ step.minutes, if (lang == .ja) "分" else "min" });
        }
        try w.writeAll("</span></a></li>");
    }
    try w.writeAll("</ol></section>");

    // ---- four ways in ---------------------------------------------------------
    const Path = struct {
        icon: []const u8,
        title: []const u8,
        blurb: []const u8,
        cta_label: []const u8,
        cta_href: []const u8,
        links: []const []const u8,
    };
    const guides = try std.fmt.allocPrint(arena, "{s}/guides/index.html", .{learn});
    const guide_rpc = try std.fmt.allocPrint(arena, "{s}/guides/rpc.html", .{learn});
    const guide_plugins = try std.fmt.allocPrint(arena, "{s}/guides/plugins.html", .{learn});
    const guide_static = try std.fmt.allocPrint(arena, "{s}/guides/static-site.html", .{learn});
    const guide_package = try std.fmt.allocPrint(arena, "{s}/guides/package.html", .{learn});
    const concept_security = try std.fmt.allocPrint(arena, "{s}/concepts/security.html", .{learn});

    const entry_points = if (lang == .en) [_]Path{
        .{
            .icon = "M4 4h7v7H4zM13 4h7v7h-7zM4 13h7v7H4zM13 13h7v7h-7z",
            .title = "Solve a specific problem",
            .blurb = "Commands and types, the seven Tauri plugins, static export, packaging, and the error you just hit.",
            .cta_label = "All guides",
            .cta_href = guides,
            .links = &.{ guide_rpc, guide_plugins, guide_static, guide_package },
        },
        .{
            .icon = "M4 5h16v12H4zM8 21h8M12 17v4",
            .title = "Look a name up",
            .blurb = "Every public declaration, generated from the /// comments, plus a glossary and an index of every error name.",
            .cta_label = "API reference",
            .cta_href = "docs/api/index.html",
            .links = &.{ "docs/api/zts_tauri/index.html", "docs/glossary.en.html", "docs/reference/errors.html" },
        },
        .{
            .icon = "M6 3v12a3 3 0 0 0 3 3h6M12 3v12M4 21h6M14 21h6",
            .title = "See a working example",
            .blurb = "Nine frameworks drawing the same screen, a three-artefact counter, and a C99 embed — all built in CI.",
            .cta_label = "Examples",
            .cta_href = "examples/frameworks/README.en.html",
            .links = &.{ "examples/counter/README.en.html", "examples/c_embed/README.en.html", "examples/gallery/README.en.html" },
        },
        .{
            .icon = "M9 12l2 2 4-4M12 3l8 4v6c0 5-3.5 7.5-8 8-4.5-.5-8-3-8-8V7z",
            .title = "Lock it down",
            .blurb = "Capabilities, scopes and CSP: what ziggurats enforces, what it does not, and how to keep the default deny.",
            .cta_label = "Security",
            .cta_href = concept_security,
            .links = &.{ concept_security, guide_plugins, "docs/api/zts_tauri/index.html" },
        },
    } else [_]Path{
        .{
            .icon = "M4 4h7v7H4zM13 4h7v7h-7zM4 13h7v7H4zM13 13h7v7h-7z",
            .title = "困ったことを解決する",
            .blurb = "コマンドと型、7 つのプラグイン、静的サイト、配布物、そして今出ているエラー。",
            .cta_label = "ガイド一覧",
            .cta_href = guides,
            .links = &.{ guide_rpc, guide_plugins, guide_static, guide_package },
        },
        .{
            .icon = "M4 5h16v12H4zM8 21h8M12 17v4",
            .title = "名前から引く",
            .blurb = "全公開宣言（/// から自動生成）、用語集、そしてエラー名の索引。",
            .cta_label = "API リファレンス",
            .cta_href = "docs/api/index.html",
            .links = &.{ "docs/api/zts_tauri/index.html", "docs/glossary.html", "docs/reference/errors.html" },
        },
        .{
            .icon = "M6 3v12a3 3 0 0 0 3 3h6M12 3v12M4 21h6M14 21h6",
            .title = "動くサンプルを見る",
            .blurb = "9 フレームワークが同じ画面を描くデモ、3 成果物のカウンター、C99 への埋め込み。すべて CI がビルドしています。",
            .cta_label = "サンプル",
            .cta_href = "examples/frameworks/README.html",
            .links = &.{ "examples/counter/README.html", "examples/c_embed/README.html", "examples/gallery/README.html" },
        },
        .{
            .icon = "M9 12l2 2 4-4M12 3l8 4v6c0 5-3.5 7.5-8 8-4.5-.5-8-3-8-8V7z",
            .title = "権限を絞る",
            .blurb = "capability・scope・CSP。ziggurats が守るもの、守らないもの、既定拒否の維持のしかた。",
            .cta_label = "セキュリティ",
            .cta_href = concept_security,
            .links = &.{ concept_security, guide_plugins, "docs/api/zts_tauri/index.html" },
        },
    };

    try w.print("<section class=\"paths\"><h2 class=\"section-title\">{s}</h2><div class=\"path-grid\">", .{str.landing_paths_title});
    for (entry_points) |entry| {
        try w.writeAll("<article class=\"path\"><span class=\"path-icon\"><svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path d=\"");
        try writeEscaped(w, entry.icon);
        try w.writeAll("\" /></svg></span><h3>");
        try writeEscaped(w, entry.title);
        try w.writeAll("</h3><p class=\"path-blurb\">");
        try writeEscaped(w, entry.blurb);
        try w.writeAll("</p><ul>");
        for (entry.links) |href| {
            var label: []const u8 = href;
            for (groups) |group| for (group.entries) |nav_entry| {
                if (std.mem.eql(u8, nav_entry.href, href)) label = nav_entry.title;
            };
            try w.print("<li><a href=\"{s}{s}\">{s}</a></li>", .{ prefix, href, label });
        }
        try w.print("</ul><a class=\"path-cta\" href=\"{s}{s}\">{s}<svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path d=\"M5 12h14M13 6l6 6-6 6\" /></svg></a></article>", .{ prefix, entry.cta_href, entry.cta_label });
    }
    try w.writeAll("</div></section>");

    // ---- why ----------------------------------------------------------------
    try w.print("<section class=\"features\"><h2 class=\"section-title\">{s}</h2><div class=\"feature-grid\">", .{str.landing_feature_title});
    const features = [_][2][]const u8{
        .{ str.landing_feature_1_t, str.landing_feature_1_b },
        .{ str.landing_feature_2_t, str.landing_feature_2_b },
        .{ str.landing_feature_3_t, str.landing_feature_3_b },
        .{ str.landing_feature_4_t, str.landing_feature_4_b },
    };
    for (features) |feature| {
        try w.writeAll("<div class=\"feature\"><h3>");
        try writeEscaped(w, feature[0]);
        try w.writeAll("</h3><p>");
        try writeEscaped(w, feature[1]);
        try w.writeAll("</p></div>");
    }
    try w.writeAll("</div>");

    // ---- live numbers, taken from this very build ---------------------------
    // `str.landing_stats_fmt` is runtime data, so the three numbers are substituted by hand.
    var stats: std.Io.Writer.Allocating = .init(arena);
    defer stats.deinit();
    {
        var rest = str.landing_stats_fmt;
        const numbers = [_]usize{ api.decl_count, api.pages.len, error_count };
        var next: usize = 0;
        while (std.mem.indexOf(u8, rest, "{d}")) |at| {
            try stats.writer.writeAll(rest[0..at]);
            try stats.writer.print("{d}", .{numbers[@min(next, numbers.len - 1)]});
            next += 1;
            rest = rest[at + 3 ..];
        }
        try stats.writer.writeAll(rest);
    }
    try w.print(
        \\<div class="metrics-strip">
        \\  <div class="metric-item"><strong>{d}</strong><span>{s}</span></div>
        \\  <div class="metric-item"><strong>{d}</strong><span>{s}</span></div>
        \\  <div class="metric-item"><strong>{d}</strong><span>{s}</span></div>
        \\</div>
        \\<p class="landing-stats">{s}</p></section>
    , .{
        api.decl_count,
        if (lang == .ja) "公開宣言" else "Declarations",
        api.pages.len,
        if (lang == .ja) "API ページ" else "API pages",
        error_count,
        if (lang == .ja) "エラー索引" else "Indexed errors",
        stats.written(),
    });

    // ---- everything else, folded -------------------------------------------
    // The sidebar order *is* the site map, so the folded list is generated from it: a renamed page
    // cannot leave a stale entry here the way a hand-written footer would.
    try w.print("<section class=\"all-pages\"><details><summary>{s}</summary><nav class=\"landing-nav\">", .{str.landing_all_pages});
    for (groups) |group| {
        if (group.entries.len == 0) continue;
        try w.writeAll("<div><h3>");
        try writeEscaped(w, group.heading);
        try w.writeAll("</h3><ul>");
        for (group.entries) |entry| {
            try w.print("<li><a href=\"{s}{s}\">{s}</a></li>", .{ prefix, entry.href, entry.title });
        }
        try w.writeAll("</ul></div>");
    }
    try w.writeAll("</nav></details></section>");
    try w.writeAll("</main>");
    try w.print(
        \\<footer class="footer landing-footer"><span>© ziggurats — {s}</span><span class="footer-meta"><a href="https://github.com/umiturtle/ZigguraTs" target="_blank" rel="noopener">{s}</a></span></footer>
        \\<script src="{s}assets/site.js"></script>
        \\</body>
        \\</html>
        \\
    , .{ str.footer_note, str.github, prefix });
    return out.toOwnedSlice();
}
