//! `M5-06` documentation site generator (`zig build docs`).
//!
//! Walks the Markdown corpus (`README.md`, `AGENTS.md`, `docs/**/*.md`, `examples/*/README.md`),
//! renders every page with the in-tree renderer and writes the static ziggurats site that GitHub
//! Pages can serve without a build step on the host side:
//!
//! ```text
//! dist/
//!   index.html                 landing page (hero, quick start, links)
//!   AGENTS.html                one page per Markdown file, same relative layout as the repo
//!   docs/…/*.html              (so the repository's own relative links keep working)
//!   examples/…/README.html
//!   assets/{site.css,site.js,search-index.js}
//!   .nojekyll                  GitHub Pages must not run Jekyll over the output
//! ```
//!
//! Everything is verified here, not in the browser: every relative link is resolved against the
//! pages that were actually written, and a single broken link fails the build. Marker for CI:
//! `OK docsite pages=N links=M assets=A api_undoc=0 xref_targets=T xrefs=X errors=E`.
//!
//! The `xref_*` numbers are the anti-drift signal for the cross-reference index: `xref_targets`
//! counts the names the index can resolve (it drops when a rename makes two `Ctx` ambiguous) and
//! `xrefs` counts the links the corpus actually produced (it drops when a guide stops mentioning
//! the API). Both are printed so CI can refuse a regression instead of trusting a review.
//!
//! This file is only the driver. One concern per file:
//! * `main_corpus.zig`    — the published files, their sidebar group, and the page naming;
//! * `main_sidebar.zig`   — group assembly, reading order, neighbours, breadcrumbs;
//! * `main_render.zig`    — one Markdown page → HTML (directives, related-API footer);
//! * `main_links.zig`     — the cross-reference index, `docs/api/**` and the error scan;
//! * `main_assets.zig`    — site assets, framework demos, and post-write verification;
//! * `main_landing.zig`   — the bilingual landing page;
//! * `main_pages.zig`     — internals index, directory pages, 404, `llms.txt` and `sitemap.xml`.
//!
//! [`generate`] is the one place that sequences them.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const markdown = @import("markdown.zig");
const site = @import("site.zig");
const apidoc = @import("apidoc.zig");
const i18n = @import("i18n.zig");

const corpus = @import("main_corpus.zig");
const sidebar = @import("main_sidebar.zig");
const render = @import("main_render.zig");
const links = @import("main_links.zig");
const assets = @import("main_assets.zig");
const landing_page = @import("main_landing.zig");
const pages = @import("main_pages.zig");

/// Where a page sits in the sidebar. Defined (with its canonical `order()`) in `main_corpus.zig`
/// next to the path classifiers; re-exported here because this module used to be its home.
pub const GroupKey = corpus.GroupKey;

pub const SiteReport = struct {
    pages: usize = 0,
    links: usize = 0,
    words: usize = 0,
    bytes: usize = 0,
    /// Files copied from `examples/gallery/src/web/fw` (+ the shared fonts).
    demo_files: usize = 0,
    /// Asset URLs (`src=` / `href=`) verified to exist in the output tree.
    assets: usize = 0,
    /// Pages of the generated API reference (`M5-07`).
    api_pages: usize = 0,
    /// Public declarations the API reference lists (types and functions, not their members).
    api_decls: usize = 0,
    /// Struct fields and enum cases listed underneath those declarations.
    api_members: usize = 0,
    /// Reader-facing declarations and members with no `///` at all. Reported so CI can refuse a
    /// regression instead of trusting a percentage that a huge internal module could dilute.
    api_undoc: usize = 0,
    /// Declarations inside FFI tables and contract tests (excluded from `api_undoc`).
    api_internal: usize = 0,
    /// Names the cross-reference index can turn into a link (`Engine`, `zts dev`, `error.X`).
    /// Printed so a regression in the index shows up as a number, not as "the docs feel plain".
    xref_targets: usize = 0,
    /// `` `Code` `` spans that were promoted to links across the whole corpus.
    xrefs: usize = 0,
    /// Distinct error names harvested from `error{…}` declarations and `error.Name` uses.
    errors: usize = 0,
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try init.minimal.args.toSlice(arena);

    var out_path: []const u8 = "zig-out/docs";
    var publish_demos = true;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--no-demos")) {
            publish_demos = false;
        } else {
            std.debug.print("docsite: unknown argument '{s}'\n", .{args[i]});
            return 1;
        }
    }

    const report = generate(arena, io, out_path, publish_demos) catch |err| {
        std.debug.print("docsite: {t}\n", .{err});
        return 1;
    };

    std.debug.print(
        "OK docsite pages={d} links={d} assets={d} words={d} bytes={d} demos={d} api_pages={d} api_decls={d} api_members={d} api_undoc={d} api_internal={d} xref_targets={d} xrefs={d} errors={d}\n",
        .{
            report.pages,       report.links,      report.assets,       report.words,
            report.bytes,       report.demo_files, report.api_pages,    report.api_decls,
            report.api_members, report.api_undoc,  report.api_internal, report.xref_targets,
            report.xrefs,       report.errors,
        },
    );
    return 0;
}

pub fn generate(arena: Allocator, io: Io, out_path: []const u8, publish_demos: bool) !SiteReport {
    const cwd = Io.Dir.cwd();

    const sources = try corpus.collectSources(arena, io);
    if (sources.len == 0) return error.NoDocuments;

    // 0. The API reference is parsed *first* even though it is written last: it is the source of
    //    truth for the cross-reference index, and every Markdown page links into it while it is
    //    being rendered. Parsing is cheap (no code generation), so the reorder costs nothing.
    const packages = try links.collectPackages(arena, io);
    const errors = try links.collectErrors(arena, io);
    var index = try links.buildLinkIndex(arena, io, packages, errors);

    // 1. Render every document once: the sidebar and the search index need all titles first.
    const rendered = try arena.alloc(corpus.Rendered, sources.len);

    var report: SiteReport = .{};
    for (sources, rendered) |source, *out| {
        out.* = .{
            .href = try corpus.htmlPath(arena, source.path),
            .source = source.path,
            .title = "",
            .key = source.key,
            .lang = source.lang,
            .alt_href = try corpus.altHref(arena, io, source.path, source.lang),
            .document = undefined,
            .toc = &.{},
            .xrefs = &.{},
        };
        try render.renderInto(arena, cwd, io, out, &index);
        report.words += render.countWords(out.document.plain);
        report.xrefs += out.xrefs.len;
    }

    // 1b. API reference, generated from the Zig sources themselves (`M5-07`). It is built before
    //     the sidebar because the sidebar lists one entry per package.
    const api = try links.buildApiPages(arena, packages, &index);
    report.xref_targets = index.count();
    report.errors = index.errors;

    // 2. Sidebars: one per language, same corpus. A page always renders inside the sidebar of its
    //    own language, so the English reader never sees a Japanese page title.
    const groups_ja = try sidebar.buildGroups(arena, .ja, rendered, api.packages);
    const groups_en = try sidebar.buildGroups(arena, .en, rendered, api.packages);
    const groups = groups_ja;

    // 2b. Section landing pages: `docs/reference/index.html` lists every page with a one-line
    //     teaser, so a link to a directory still works on the published site.
    const sections = try pages.buildSectionIndexes(arena, rendered);

    // 3. Link verification. The site mirrors the repository layout, so a page's relative links
    //    keep working unchanged; the only exceptions are links to files that are *not* part of the
    //    site (`.zig` sources, workflows, `internal/` docs, C files) — those are pointed at GitHub instead.
    var written: std.ArrayListUnmanaged([]const u8) = .empty;
    try written.append(arena, "index.html");
    try written.append(arena, "en/index.html");
    try written.append(arena, corpus.errors_href);
    for (rendered) |page| try written.append(arena, page.href);
    for (sections) |section| try written.append(arena, try std.fmt.allocPrint(arena, "{s}/index.html", .{section.dir}));
    for (api.pages) |page| try written.append(arena, page.href);

    var refs: std.ArrayListUnmanaged(site.LinkRef) = .empty;
    for (rendered) |page| {
        for (page.document.links) |link| try refs.append(arena, .{ .from = page.href, .href = link.href });
    }
    for (api.pages) |page| {
        for (page.links) |link| try refs.append(arena, .{ .from = page.href, .href = link.href });
    }
    const first_pass = try site.checkLinks(arena, written.items, refs.items);

    if (first_pass.broken.len > 0) {
        var rewrites: std.ArrayListUnmanaged(markdown.Rewrite) = .empty;
        var still_broken: std.ArrayListUnmanaged(site.BrokenLink) = .empty;

        for (first_pass.broken) |broken| {
            // Repository paths that the site does not publish are linked on GitHub (blob for a
            // file, tree for a directory such as `src/tauri/menu/`). Excluded Markdown files
            // (such as `AGENTS.md` and `internal/**/*.md`) reach pass 1 as `.html`, so map them
            // back to their `.md` source when checking the repository tree.
            const fragment = if (std.mem.indexOfScalar(u8, broken.href, '#')) |hash| broken.href[hash..] else "";
            switch (repoPathKind(io, broken.resolved)) {
                .file => {
                    const to = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ repo_blob_base, broken.resolved, fragment });
                    try rewrites.append(arena, .{ .page = broken.from, .href = broken.href, .to = to });
                },
                .directory => {
                    const to = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ repo_tree_base, broken.resolved, fragment });
                    try rewrites.append(arena, .{ .page = broken.from, .href = broken.href, .to = to });
                },
                .missing => {
                    const md_resolved = (try htmlPathToMarkdown(arena, broken.resolved)) orelse {
                        try still_broken.append(arena, broken);
                        continue;
                    };
                    if (repoPathKind(io, md_resolved) != .file) {
                        try still_broken.append(arena, broken);
                        continue;
                    }
                    const to = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ repo_blob_base, md_resolved, fragment });
                    try rewrites.append(arena, .{ .page = broken.from, .href = broken.href, .to = to });
                    if (try htmlPathToMarkdown(arena, broken.href)) |orig_md_href| {
                        try rewrites.append(arena, .{ .page = broken.from, .href = orig_md_href, .to = to });
                    }
                },
            }
        }

        if (still_broken.items.len > 0) {
            std.debug.print("docsite: {d} broken link(s)\n", .{still_broken.items.len});
            for (still_broken.items) |broken| {
                std.debug.print("  {s}: {s} -> {s}\n", .{ broken.from, broken.href, broken.resolved });
            }
            return error.BrokenLinks;
        }

        // Re-render only the pages that needed a rewrite.
        for (rendered) |*page| {
            var relevant = false;
            for (rewrites.items) |rule| {
                if (std.mem.eql(u8, rule.page, page.href)) relevant = true;
            }
            if (!relevant) continue;
            try render.renderIntoWithRewrites(arena, cwd, io, page, rewrites.items, &index);
        }

        refs.clearRetainingCapacity();
        for (rendered) |page| {
            for (page.document.links) |link| try refs.append(arena, .{ .from = page.href, .href = link.href });
        }
        for (api.pages) |page| {
            for (page.links) |link| try refs.append(arena, .{ .from = page.href, .href = link.href });
        }
        const second_pass = try site.checkLinks(arena, written.items, refs.items);
        if (second_pass.broken.len > 0) {
            std.debug.print("docsite: {d} broken link(s) after rewriting\n", .{second_pass.broken.len});
            for (second_pass.broken) |broken| {
                std.debug.print("  {s}: {s} -> {s}\n", .{ broken.from, broken.href, broken.resolved });
            }
            return error.BrokenLinks;
        }
        report.links = second_pass.checked;
    } else {
        report.links = first_pass.checked;
    }

    // 4. Write the pages. The output tree is rebuilt from scratch: `verifyAssets` walks whatever is
    //    on disk, so a stale page from an earlier generation would either mask a broken link (its
    //    own links are never checked) or invent one (a page pointing at a file that has since been
    //    renamed). Deleting first makes the tree a pure function of the corpus.
    cwd.deleteTree(io, out_path) catch {};
    try cwd.createDirPath(io, out_path);
    const out_dir = try cwd.openDir(io, out_path, .{ .iterate = true });
    defer out_dir.close(io);

    var emitted_html: std.StringHashMapUnmanaged([]const u8) = .empty;

    for (rendered) |page| {
        const page_groups = if (page.lang == .en) groups_en else groups_ja;
        const related = try render.renderRelatedApi(arena, page.href, page.lang, page.xrefs);
        const body = try std.fmt.allocPrint(arena, "{s}{s}", .{ page.document.html, related });
        const nav = sidebar.neighbors(page_groups, page.href);
        const html = try site.renderPage(arena, .{
            .title = page.title,
            .active_href = page.href,
            .groups = page_groups,
            .body = body,
            .toc = page.toc,
            .plain = page.document.plain,
            .kind = corpus.pageKind(page.source),
            .source = page.source,
            .crumbs = try sidebar.buildCrumbs(arena, page.lang, page.key, page.href, page.title),
            .prev = nav.prev,
            .next = nav.next,
            .lang = page.lang,
            .alt_href = page.alt_href,
        }, page.href);
        try render.writeInDir(io, arena, out_dir, page.href, html);
        try emitted_html.put(arena, page.href, html);
        report.pages += 1;
        report.bytes += html.len;
    }

    for (sections) |section| {
        const body = try site.renderDirectoryBody(arena, section.dir, section.entries);
        const section_href = try std.fmt.allocPrint(arena, "{s}/index.html", .{section.dir});
        const html = try site.renderPage(arena, .{
            .active_href = "",
            .groups = groups,
            .body = body,
        }, section_href);
        try render.writeInDir(io, arena, out_dir, section_href, html);
        try emitted_html.put(arena, section_href, html);
        report.pages += 1;
        report.bytes += html.len;
    }

    // 4b. The API reference pages (`docs/api/…`).
    for (api.pages, 0..) |page, page_index| {
        const html = try site.renderPage(arena, .{
            .title = page.title,
            .active_href = page.href,
            .groups = groups,
            .body = page.body,
            .toc = page.toc,
            .kind = "api",
            .crumbs = try sidebar.apiCrumbs(arena, page.href),
            .prev = if (page_index > 0) .{ .title = api.pages[page_index - 1].title, .href = api.pages[page_index - 1].href } else null,
            .next = if (page_index + 1 < api.pages.len) .{ .title = api.pages[page_index + 1].title, .href = api.pages[page_index + 1].href } else null,
        }, page.href);
        try render.writeInDir(io, arena, out_dir, page.href, html);
        try emitted_html.put(arena, page.href, html);
        report.pages += 1;
        report.bytes += html.len;
    }
    report.api_pages = api.pages.len;
    report.api_decls = api.decl_count;
    report.api_members = api.member_count;
    report.api_undoc = api.undoc_count;
    report.api_internal = api.internal_count;

    // 4b-bis. The error index: generated from `error{…}` sets, so it cannot list an error the
    // library does not declare. No prose is invented; each entry shows where it is raised.
    {
        const body = try pages.renderErrorsBody(arena, errors);
        const html = try site.renderPage(arena, .{
            .title = "エラー索引",
            .active_href = corpus.errors_href,
            .groups = groups,
            .body = body,
            .kind = "errors",
            .crumbs = &.{
                .{ .label = "ziggurats", .href = "index.html" },
                .{ .label = "リファレンス" },
            },
            .plain = try pages.errorIndexPlain(arena, errors),
        }, corpus.errors_href);
        try render.writeInDir(io, arena, out_dir, corpus.errors_href, html);
        try emitted_html.put(arena, corpus.errors_href, html);
        report.pages += 1;
        report.bytes += html.len;
    }

    // 5. Two landing pages (ja at `/`, en at `/en/`), same generator, same content map.
    for ([_]i18n.Lang{ .ja, .en }) |lang| {
        const landing = try landing_page.renderLanding(arena, lang, if (lang == .en) groups_en else groups_ja, api, errors.len);
        const path = if (lang == .en) "en/index.html" else "index.html";
        try render.writeInDir(io, arena, out_dir, path, landing);
        try emitted_html.put(arena, path, landing);
        report.bytes += landing.len;
        report.pages += 1;
    }

    try render.writeInDir(io, arena, out_dir, ".nojekyll", "");

    report.bytes += try assets.publishSiteAssets(arena, io, out_dir);

    // 5a. Machine-readable companions (P11 in internal/architecture/docs-as-a-product.md):
    // `llms.txt` is the table of contents an agent can read in one request, `llms-full.txt` is the
    // concatenated prose, and `sitemap.xml` is what crawlers expect. All three are generated from
    // the same page list as the sidebar, so they cannot disagree with it.
    try render.writeInDir(io, arena, out_dir, "llms.txt", try pages.renderLlmsTxt(arena, groups_ja, groups_en, rendered));
    try render.writeInDir(io, arena, out_dir, "llms-full.txt", try pages.renderLlmsFull(arena, rendered));
    try render.writeInDir(io, arena, out_dir, "sitemap.xml", try pages.renderSitemap(arena, written.items));

    // 5a-bis. GitHub Pages serves `404.html` for anything that does not exist. Without it a
    // renamed page loses the reader at a blank screen with no way back.
    for ([_]i18n.Lang{ .ja, .en }) |lang| {
        const path = if (lang == .en) "en/404.html" else "404.html";
        const html = try site.renderPage(arena, .{
            .title = i18n.strings(lang).not_found_title,
            .active_href = "",
            .groups = if (lang == .en) groups_en else groups_ja,
            .body = try pages.renderNotFoundBody(arena, lang, if (lang == .en) "../" else ""),
            .kind = "home",
            .lang = lang,
            // The switcher must work on a 404 too: a lost reader should be able to change language
            // without first finding their way back to a real page.
            .alt_href = if (lang == .en) "404.html" else "en/404.html",
        }, path);
        try render.writeInDir(io, arena, out_dir, path, html);
        try emitted_html.put(arena, path, html);
        report.bytes += html.len;
    }

    // Search is for readers: the API reference is indexed down to individual declarations.
    var search_list: std.ArrayListUnmanaged(site.SearchEntry) = .empty;
    for (rendered) |page| {
        if (page.key == .hidden) continue;
        try search_list.append(arena, .{
            .href = page.href,
            .title = page.title,
            .group = page.key.heading(page.lang),
            .text = page.document.plain,
            .lang = page.lang.code(),
        });
    }
    for (api.pages) |page| {
        // An internal module page (FFI table, contract test) is generated so old links keep
        // working, but it is not part of the learning surface: indexing it would put
        // `gtk_bindings` in the same result list as `Engine`, which is exactly what the
        // 公開/内部 split exists to prevent.
        if (page.audience == .internal) continue;
        try search_list.append(arena, .{ .href = page.href, .title = page.title, .group = "API", .text = page.plain, .lang = "ja" });
    }
    for (api.packages) |pkg| {
        for (pkg.modules) |module| {
            // Internal modules (FFI tables, contract tests) stay out of the reader's search results,
            // exactly like the 内部資料 pages: the index is the learning surface.
            if (module.audience == .internal) continue;
            for (module.decls) |decl| {
                // `mod.webview2_com` is a re-export of an FFI table: the page is hidden, so the
                // declaration must be too, or the search offers a door that the sidebar locked.
                if (apidoc.reexportsInternal(module, pkg, decl)) continue;
                try search_list.append(arena, .{
                    .href = try std.fmt.allocPrint(arena, "docs/api/{s}/{s}.html#{s}", .{ pkg.spec.name, module.slug, decl.name }),
                    .title = try std.fmt.allocPrint(arena, "{s}.{s}", .{ module.slug, decl.name }),
                    .group = "API",
                    .text = try apidoc.firstParagraph(arena, decl.doc),
                    .lang = "ja",
                });
                // Members are searchable in their own right: `title` or `size` has to find
                // `WindowConfig.title`, otherwise the only way in is to already know the type.
                for (decl.members) |member| {
                    if (!links.isIdent(member.name)) continue;
                    try search_list.append(arena, .{
                        .href = try std.fmt.allocPrint(arena, "docs/api/{s}/{s}.html#{s}.{s}", .{ pkg.spec.name, module.slug, decl.name, member.name }),
                        .title = try std.fmt.allocPrint(arena, "{s}.{s}.{s}", .{ module.slug, decl.name, member.name }),
                        .group = "API",
                        .text = try std.fmt.allocPrint(arena, "{s} · {s} のメンバ", .{ member.signature, decl.name }),
                        .lang = "ja",
                    });
                }
            }
        }
    }
    const search_entries = search_list.items;
    const index_js = try site.renderSearchIndex(arena, search_entries);
    try render.writeInDir(io, arena, out_dir, "assets/search-index.js", index_js);
    report.bytes += index_js.len;

    // 6. The nine framework demos, published under `examples/frameworks/<name>/`.
    if (publish_demos) {
        report.demo_files += try assets.publishDemos(arena, io, out_dir);
        if (report.demo_files > 0) report.bytes += 1; // the generated index page
    }

    // 5b. The demos and the templates reference assets that the Markdown link check cannot see
    //     (`<link href>`, `<script src>`, `url(…)`), so every emitted page is verified against the
    //     files that were actually written. A 404 on Pages is a build failure, not a surprise.
    report.assets = try assets.verifyAssetsWithPreloaded(arena, io, out_dir, &emitted_html);

    return report;
}

const repo_blob_base = "https://github.com/umiturtle/ZigguraTs/blob/main/";
const repo_tree_base = "https://github.com/umiturtle/ZigguraTs/tree/main/";

/// A path that exists in the working tree, as a file (`blob`) or a directory (`tree`).
const RepoPath = enum { missing, file, directory };

fn repoPathKind(io: Io, path: []const u8) RepoPath {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return .missing;
    return if (stat.kind == .directory) .directory else .file;
}

fn htmlPathToMarkdown(arena: std.mem.Allocator, href: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const hash_at = std.mem.indexOfScalar(u8, href, '#');
    const path_part = href[0..(hash_at orelse href.len)];
    const fragment = href[(hash_at orelse href.len)..];
    if (!std.mem.endsWith(u8, path_part, ".html")) return null;
    return try std.fmt.allocPrint(arena, "{s}.md{s}", .{ path_part[0 .. path_part.len - 5], fragment });
}

test "htmlPathToMarkdown maps excluded html links back to markdown paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("../../AGENTS.md", (try htmlPathToMarkdown(arena, "../../AGENTS.html")).?);
    try std.testing.expectEqualStrings(
        "../../internal/README.md#overview",
        (try htmlPathToMarkdown(arena, "../../internal/README.html#overview")).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), try htmlPathToMarkdown(arena, "src/root.zig#L10"));
    try std.testing.expectEqual(@as(?[]const u8, null), try htmlPathToMarkdown(arena, "internal/architecture/"));
}

test {
    // The generator's tests (`groupFor`, the link checker, the directive preprocessor, the sidebar
    // order) live in the sibling modules; wiring them here keeps `mod.zig`'s single import enough
    // for `./zigw quick-test` to run all of them.
    _ = corpus;
    _ = sidebar;
    _ = render;
    _ = links;
    _ = assets;
    _ = landing_page;
    _ = pages;
}
