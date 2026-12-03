//! The sidebar: group assembly, reading order, previous/next neighbours and breadcrumbs.
//!
//! The groups themselves (and the one canonical order) are [`GroupKey`] in `main_corpus.zig`; this
//! module turns the rendered pages into the menu every page shares, so a page added to the corpus
//! appears in both languages without editing a list by hand.

const std = @import("std");
const Allocator = std.mem.Allocator;
const site = @import("site.zig");
const apidoc = @import("apidoc.zig");
const i18n = @import("i18n.zig");
const learn_path = @import("learn_path.zig");
const corpus = @import("main_corpus.zig");

const GroupKey = corpus.GroupKey;
const docStem = corpus.docStem;
const groupFor = corpus.groupFor;
const pageKind = corpus.pageKind;
const internals_href = corpus.internals_href;
const errors_href = corpus.errors_href;

pub fn buildGroups(arena: Allocator, lang: i18n.Lang, rendered: anytype, packages: []const apidoc.Package) ![]const site.Group {
    var groups: std.ArrayListUnmanaged(site.Group) = .empty;
    for (GroupKey.order()) |key| {
        var entries: std.ArrayListUnmanaged(site.NavEntry) = .empty;

        if (key == .api) {
            try entries.append(arena, .{ .href = "docs/api/index.html", .title = if (lang == .en) "All declarations (A–Z)" else "全体索引（A–Z）", .source = "src/" });
            for (packages) |pkg| {
                try entries.append(arena, .{
                    .href = try std.fmt.allocPrint(arena, "docs/api/{s}/index.html", .{pkg.spec.name}),
                    .title = pkg.spec.name,
                    .source = pkg.spec.root,
                });
            }
        } else if (key == .internals) {
            // One entry, not thirty: the whole point is that the sidebar stays reader-facing.
            try entries.append(arena, .{
                .href = internals_href,
                .title = if (lang == .en) "Design notes · ADRs · tasks" else "設計メモ・ADR・タスク",
                .source = "docs/",
            });
        } else {
            for (rendered) |page| {
                if (page.key != key) continue;
                // A page with a real counterpart belongs to exactly one sidebar. A page without
                // one (the internal notes, still Japanese-only) stays visible in both, so flipping
                // the switcher never shortens the menu. `alt_href` is the existence probe.
                if (page.alt_href != null and page.lang != lang) continue;
                try entries.append(arena, .{
                    .href = page.href,
                    .title = if (lang == .en) englishNavTitle(page.source) orelse page.title else page.title,
                    .source = page.source,
                });
            }
            // Generated reference pages ride with the reference group: they are read the same way
            // (look something up), but they have no Markdown source to be discovered from.
            if (key == .reference) {
                try entries.append(arena, .{ .href = errors_href, .title = if (lang == .en) "Error index (generated)" else "エラー索引（自動生成）", .source = "src/" });
            }
            sortEntries(key, &entries);
        }

        if (entries.items.len == 0) continue;
        try groups.append(arena, .{ .heading = try groupHeading(arena, key, lang), .entries = try entries.toOwnedSlice(arena) });
    }
    return groups.toOwnedSlice(arena);
}

/// Sidebar heading. The five steps of the beginner path carry their number and their name from
/// `learn_path.zig`, so the sidebar reads exactly like the rail at the top of every path page.
/// Everything else keeps its plain name.
fn groupHeading(arena: Allocator, key: GroupKey, lang: i18n.Lang) ![]const u8 {
    // The index into `learn_path.steps` — the numbers themselves come from the table, so inserting
    // a chapter renumbers the sidebar by editing one line. `patterns` sits between the tutorial and
    // the guides, which makes the guides step 5. A literal "4 ·" in `GroupKey.heading` is how the
    // guides ended up labelled "4 · 実用パターン" the day the patterns chapter landed.
    const step: ?usize = switch (key) {
        .start => 0,
        .concepts => 1,
        .tutorials => 2,
        .patterns => 3,
        .guides => 4,
        else => null,
    };
    if (step) |i| {
        const s = learn_path.steps[i];
        const text = s.title.get(switch (lang) {
            .ja => .ja,
            .en => .en,
        });
        return std.fmt.allocPrint(arena, "{d} · {s}", .{ i + 1, text });
    }
    return key.heading(lang);
}

/// English label for a page that is published once, in Japanese.
///
/// The menu is the same list in both languages, but the H1 of an untranslated page is Japanese —
/// showing `用語集` in an otherwise English sidebar is the kind of detail that makes a reader
/// think they followed a wrong link. The page itself still carries the Japanese H1 and a `ja`
/// badge; only the navigation label is translated. `null` means "use the page's own title" (the
/// translated learning tree, and anything not listed here).
fn englishNavTitle(source: []const u8) ?[]const u8 {
    // Mirror pages already have an English H1; only the Japanese originals need a translated label.
    if (std.mem.endsWith(u8, source, ".en.md")) return null;
    const Table = struct { path: []const u8, label: []const u8 };
    const table = [_]Table{
        .{ .path = "docs/glossary.md", .label = "Glossary" },
        .{ .path = "docs/reference/cli.md", .label = "zts command reference" },
        .{ .path = "docs/reference/tauri-usage.md", .label = "Tauri v2 API map" },
        .{ .path = "examples/counter/README.md", .label = "Counter — one project, three artefacts" },
        .{ .path = "examples/frameworks/README.md", .label = "Nine frameworks, one screen" },
        .{ .path = "examples/gallery/README.md", .label = "Screenshot regression gallery" },
        .{ .path = "examples/c_embed/README.md", .label = "C99 overlay embedding" },
        .{ .path = "docs/contributing/README.md", .label = "Developing ziggurats itself" },
        .{ .path = "docs/contributing/repository-map.md", .label = "Repository map" },
        .{ .path = "docs/contributing/troubleshooting.md", .label = "Repository troubleshooting" },
        .{ .path = "docs/contributing/writing-docs.md", .label = "Writing the docs" },
    };
    for (table) |row| {
        if (std.mem.eql(u8, source, row.path)) return row.label;
    }
    return null;
}

/// Canonical position of a page inside its sidebar group, or `null` when nothing lists it.
///
/// The learn sections delegate to [`learn_path.pageRank`]; the lookup groups have their own short
/// tables because "the order the directory walk produced" is not a reading order (`examples/
/// c_embed` sorted before `examples/counter`, and `glossary.md` after `cli.md`).
fn navRank(key: GroupKey, source: []const u8) ?usize {
    const stem = docStem(source);
    switch (key) {
        .learn, .start, .concepts, .tutorials, .patterns, .guides => return learn_path.pageRank(source),
        .reference => {
            const table = [_][]const u8{
                "docs/glossary",
                "docs/reference/cli",
                "docs/reference/tauri-usage",
            };
            for (table, 0..) |path, i| {
                if (std.mem.eql(u8, path, stem)) return i;
            }
        },
        .samples => {
            // Bigger story first: one app → three artefacts, then the framework matrix, then the
            // screenshot gallery and the C embedding.
            const table = [_][]const u8{
                "examples/counter/README",
                "examples/frameworks/README",
                "examples/gallery/README",
                "examples/c_embed/README",
            };
            for (table, 0..) |path, i| {
                if (std.mem.eql(u8, path, stem)) return i;
            }
        },
        .dev => {
            const table = [_][]const u8{
                "docs/contributing/README",
                "docs/contributing/repository-map",
                "docs/contributing/troubleshooting",
                "docs/contributing/doc-sync",
                "docs/contributing/writing-docs",
            };
            for (table, 0..) |path, i| {
                if (std.mem.eql(u8, path, stem)) return i;
            }
        },
        // `api` and `internals` are assembled in order (index first, then packages / one entry),
        // and `hidden` never reaches the sidebar.
        .api, .internals, .hidden => {},
    }
    return null;
}

/// Sorts one group into reading order. Ties — and everything the tables do not mention — fall back
/// to the href, so the result is a pure function of the group's contents: the same list on every
/// page, in every language, no matter what order the filesystem handed the pages over in.
fn sortEntries(key: GroupKey, entries: *std.ArrayListUnmanaged(site.NavEntry)) void {
    const Ctx = struct {
        key: GroupKey,
        fn rank(ctx: @This(), source: []const u8) usize {
            return navRank(ctx.key, source) orelse std.math.maxInt(usize);
        }
        fn lessThan(ctx: @This(), a: site.NavEntry, b: site.NavEntry) bool {
            const ra = ctx.rank(a.source);
            const rb = ctx.rank(b.source);
            if (ra != rb) return ra < rb;
            return std.mem.order(u8, a.href, b.href) == .lt;
        }
    };
    std.mem.sort(site.NavEntry, entries.items, Ctx{ .key = key }, Ctx.lessThan);
}

pub fn neighbors(groups: []const site.Group, href: []const u8) struct { prev: ?site.NavLink, next: ?site.NavLink } {
    var prev: ?site.NavLink = null;
    var found = false;
    for (groups) |group| {
        for (group.entries) |entry| {
            if (found) return .{ .prev = prev, .next = .{ .title = entry.title, .href = entry.href } };
            if (std.mem.eql(u8, entry.href, href)) {
                found = true;
            } else {
                prev = .{ .title = entry.title, .href = entry.href };
            }
        }
    }
    return .{ .prev = prev, .next = null };
}

/// 「このページに出てくる API」 — the inverse of the auto-linker. Every guide ends with the list of
/// declarations it just mentioned, so a reader who finished "connecting RPC" has the reference one
/// click away without going through the sidebar.
pub fn apiCrumbs(arena: Allocator, href: []const u8) ![]const site.Crumb {
    var list: std.ArrayListUnmanaged(site.Crumb) = .empty;
    try list.append(arena, .{ .label = "ziggurats", .href = "index.html" });
    try list.append(arena, .{ .label = "API", .href = "docs/api/index.html" });
    // `docs/api/index.html` itself is the second crumb; do not repeat it as the third.
    if (!std.mem.eql(u8, href, "docs/api/index.html")) {
        const rest = href["docs/api/".len..];
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            const pkg = rest[0..slash];
            const stem = rest[slash + 1 .. rest.len - ".html".len];
            if (!std.mem.eql(u8, stem, "index")) {
                try list.append(arena, .{
                    .label = pkg,
                    .href = try std.fmt.allocPrint(arena, "docs/api/{s}/index.html", .{pkg}),
                });
                try list.append(arena, .{ .label = stem });
            } else {
                try list.append(arena, .{ .label = pkg });
            }
        }
    }
    return list.toOwnedSlice(arena);
}

pub fn buildCrumbs(arena: Allocator, lang: i18n.Lang, key: GroupKey, href: []const u8, title: []const u8) ![]const site.Crumb {
    var list: std.ArrayListUnmanaged(site.Crumb) = .empty;
    try list.append(arena, .{ .label = "ziggurats", .href = if (lang == .en) "en/index.html" else "index.html" });
    if (key != .hidden) {
        try list.append(arena, .{ .label = key.heading(lang) });
    }
    try list.append(arena, .{ .label = title });
    _ = href;
    return list.toOwnedSlice(arena);
}

test "the sidebar heading of a path section carries its step number" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("1 · はじめての ziggurats", try groupHeading(arena, .start, .ja));
    try std.testing.expectEqualStrings("2 · 仕組みを知る", try groupHeading(arena, .concepts, .ja));
    try std.testing.expectEqualStrings("3 · Build an app", try groupHeading(arena, .tutorials, .en));
    try std.testing.expectEqualStrings("4 · Patterns that hold up", try groupHeading(arena, .patterns, .en));
    // Every path group is numbered from the same table the rail uses, so the numbers cannot
    // drift when a chapter is inserted. `patterns` is step 4, which makes the guides step 5.
    try std.testing.expectEqualStrings("4 · 実用パターン", try groupHeading(arena, .patterns, .ja));
    try std.testing.expectEqualStrings("5 · Look things up", try groupHeading(arena, .guides, .en));
    try std.testing.expectEqualStrings("学習パス", try groupHeading(arena, .learn, .ja));
    // Lookup groups keep their plain names: they are not steps of the path.
    try std.testing.expectEqualStrings("API", try groupHeading(arena, .api, .ja));
}

test "the hub opens its group, then the numbered step sections" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var entries: std.ArrayListUnmanaged(site.NavEntry) = .empty;
    // Deliberately out of order, and with a page that sorts before `index.md` alphabetically.
    try entries.append(arena, .{ .href = "docs/learn/ja/zzz.html", .title = "zzz", .source = "docs/learn/ja/zzz.md" });
    try entries.append(arena, .{ .href = "docs/learn/ja/start.html", .title = "はじめての ziggurats", .source = "docs/learn/ja/start.md" });
    try entries.append(arena, .{ .href = "docs/learn/ja/index.html", .title = "ziggurats を学ぶ", .source = "docs/learn/ja/index.md" });
    sortEntries(.learn, &entries);

    try std.testing.expectEqualStrings("docs/learn/ja/index.html", entries.items[0].href);
    try std.testing.expectEqualStrings("docs/learn/ja/start.html", entries.items[1].href);
    try std.testing.expectEqualStrings("docs/learn/ja/zzz.html", entries.items[2].href);
}

test "a section index opens its own group and chapters keep their reading order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var entries: std.ArrayListUnmanaged(site.NavEntry) = .empty;
    try entries.append(arena, .{ .href = "docs/learn/ja/patterns/state.html", .title = "状態", .source = "docs/learn/ja/patterns/state.md" });
    try entries.append(arena, .{ .href = "docs/learn/ja/patterns/boundaries.html", .title = "境界", .source = "docs/learn/ja/patterns/boundaries.md" });
    try entries.append(arena, .{ .href = "docs/learn/ja/patterns/index.html", .title = "実用パターン", .source = "docs/learn/ja/patterns/index.md" });
    try entries.append(arena, .{ .href = "docs/learn/ja/patterns/commands.html", .title = "コマンド", .source = "docs/learn/ja/patterns/commands.md" });
    try entries.append(arena, .{ .href = "docs/learn/ja/patterns/errors.html", .title = "エラー", .source = "docs/learn/ja/patterns/errors.md" });
    sortEntries(.patterns, &entries);

    const expected = [_][]const u8{
        "docs/learn/ja/patterns/index.html",
        "docs/learn/ja/patterns/commands.html",
        "docs/learn/ja/patterns/state.html",
        "docs/learn/ja/patterns/errors.html",
        "docs/learn/ja/patterns/boundaries.html",
    };
    try std.testing.expectEqual(expected.len, entries.items.len);
    for (entries.items, expected) |entry, want| try std.testing.expectEqualStrings(want, entry.href);
}

test "sorting does not depend on the order the walk produced" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Same six pages, three input orders (as the filesystem, reversed, and shuffled-by-hand).
    const inputs = [_][]const []const u8{
        &.{ "examples/c_embed/README.md", "examples/counter/README.md", "examples/frameworks/README.md", "examples/gallery/README.md" },
        &.{ "examples/gallery/README.md", "examples/frameworks/README.md", "examples/counter/README.md", "examples/c_embed/README.md" },
        &.{ "examples/frameworks/README.md", "examples/c_embed/README.md", "examples/gallery/README.md", "examples/counter/README.md" },
    };
    const expected = [_][]const u8{
        "examples/counter/README.md",
        "examples/frameworks/README.md",
        "examples/gallery/README.md",
        "examples/c_embed/README.md",
    };
    for (inputs) |input| {
        var entries: std.ArrayListUnmanaged(site.NavEntry) = .empty;
        for (input) |source| {
            try entries.append(arena, .{ .href = source, .title = source, .source = source });
        }
        sortEntries(.samples, &entries);
        for (entries.items, expected) |entry, want| try std.testing.expectEqualStrings(want, entry.source);
    }
}

test "the lookup groups have a reading order too" {
    try std.testing.expectEqual(@as(?usize, 0), navRank(.reference, "docs/glossary.md"));
    try std.testing.expectEqual(@as(?usize, 1), navRank(.reference, "docs/reference/cli.md"));
    try std.testing.expectEqual(@as(?usize, 0), navRank(.dev, "docs/contributing/README.md"));
    try std.testing.expectEqual(@as(?usize, 1), navRank(.dev, "docs/contributing/repository-map.md"));
    // Unlisted pages are not dropped; they sort last.
    try std.testing.expectEqual(@as(?usize, null), navRank(.reference, "docs/reference/new-page.md"));
}

test "English menu labels are translated only for Japanese-only pages" {
    try std.testing.expectEqualStrings("Glossary", englishNavTitle("docs/glossary.md").?);
    try std.testing.expectEqualStrings("Repository map", englishNavTitle("docs/contributing/repository-map.md").?);
    try std.testing.expectEqualStrings("Nine frameworks, one screen", englishNavTitle("examples/frameworks/README.md").?);
    // The translated tree has its own H1 in each language; never overwrite it.
    try std.testing.expectEqual(@as(?[]const u8, null), englishNavTitle("docs/learn/en/start.md"));
    try std.testing.expectEqual(@as(?[]const u8, null), englishNavTitle("docs/learn/ja/start.md"));
}

test "English mirror pages are classified exactly like their Japanese originals" {
    try std.testing.expectEqual(GroupKey.reference, groupFor("docs/glossary.en.md"));
    try std.testing.expectEqual(GroupKey.reference, groupFor("docs/reference/cli.en.md"));
    try std.testing.expectEqual(GroupKey.internals, groupFor("docs/reference/tauri-internals.en.md"));
    try std.testing.expectEqual(GroupKey.dev, groupFor("docs/contributing/doc-sync.en.md"));
    try std.testing.expectEqual(GroupKey.samples, groupFor("examples/counter/README.en.md"));
    try std.testing.expectEqual(GroupKey.hidden, groupFor("docs/INDEX.en.md"));
    try std.testing.expectEqualStrings("reference", pageKind("docs/INDEX.en.md"));
    try std.testing.expectEqualStrings("recipe", pageKind("examples/counter/README.en.md"));
    // A mirror has its own English H1, and sorts to the same place in the group.
    try std.testing.expectEqual(@as(?[]const u8, null), englishNavTitle("docs/glossary.en.md"));
    try std.testing.expectEqual(@as(?usize, 0), navRank(.reference, "docs/glossary.en.md"));
    try std.testing.expectEqual(@as(?usize, 1), navRank(.reference, "docs/reference/cli.en.md"));
    try std.testing.expectEqual(@as(?usize, 0), navRank(.samples, "examples/counter/README.en.md"));
}
