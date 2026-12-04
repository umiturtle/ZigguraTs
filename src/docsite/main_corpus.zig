//! The documentation corpus and its taxonomy: which Markdown files the site publishes, which
//! sidebar group each one belongs to, and the page/`href` naming every later stage shares.
//!
//! [`GroupKey`] owns its canonical group order (`order()`): the left menu is the same list on every
//! page and in both languages, and `scripts/check-docs.py` rule 12 reads that function from this
//! file. Assembling the menu itself is `main_sidebar.zig`; rendering one page is `main_render.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const markdown = @import("markdown.zig");
const i18n = @import("i18n.zig");

/// Where a page sits in the sidebar. The enum (rather than a label string) is what lets the same
/// corpus produce a Japanese and an English sidebar without duplicating the file walk.
pub const GroupKey = enum {
    /// Landing spot of the reader's learning path (`docs/learn/<lang>/index.md`).
    learn,
    /// Step 1's only page (`start.md`): one page, one section, so the sidebar numbers it like the
    /// four sections that follow.
    start,
    concepts,
    tutorials,
    /// After the tutorial and before the examples: how to shape commands, state and errors.
    patterns,
    guides,
    /// Hand-written lookup pages (`docs/reference/`, the glossary, the error index).
    reference,
    api,
    samples,
    /// Operating the repository itself.
    dev,
    internals,
    /// Published but not listed (the repository README, the docs map).
    hidden,

    pub fn heading(self: GroupKey, lang: i18n.Lang) []const u8 {
        return switch (self) {
            // `buildGroups` overrides the five path groups with `groupHeading()` (it needs an
            // allocator for the step number); this fallback keeps `heading()` total for callers
            // that have none (the `llms.txt` writer).
            .learn => switch (lang) {
                .ja => "学習パス",
                .en => "Learning path",
            },
            .start => switch (lang) {
                .ja => "はじめての ziggurats",
                .en => "Your first ten minutes with ziggurats",
            },
            .concepts => switch (lang) {
                .ja => "概念",
                .en => "Concepts",
            },
            .tutorials => switch (lang) {
                .ja => "チュートリアル",
                .en => "Tutorials",
            },
            .patterns => switch (lang) {
                .ja => "実用パターン",
                .en => "Patterns",
            },
            .guides => switch (lang) {
                .ja => "ガイド",
                .en => "Guides",
            },
            .reference => switch (lang) {
                .ja => "リファレンス",
                .en => "Reference",
            },
            .api => "API",
            .samples => switch (lang) {
                .ja => "サンプル",
                .en => "Examples",
            },
            .dev => switch (lang) {
                .ja => "リポジトリ開発",
                .en => "Repository",
            },
            .internals => switch (lang) {
                .ja => "内部資料",
                .en => "Internals",
            },
            .hidden => "",
        };
    }

    /// The reading order — **the same list in both languages and on every page**.
    ///
    /// The English sidebar used to stop after the guides, so switching language silently shortened
    /// the left menu; it now shows every group. Pages with no translation keep their Japanese H1
    /// (and a `ja` badge), but `englishNavTitle()` gives them an English navigation label.
    pub fn order() []const GroupKey {
        return &.{ .learn, .start, .concepts, .tutorials, .patterns, .guides, .reference, .api, .samples, .dev, .internals };
    }
};

/// One Markdown file of the corpus plus the sidebar group it belongs to.
pub const Source = struct {
    path: []const u8,
    key: GroupKey,
    lang: i18n.Lang,
};

/// One rendered Markdown page: everything the sidebar, the search index and the writers need.
pub const Rendered = struct {
    href: []const u8,
    source: []const u8,
    title: []const u8,
    key: GroupKey,
    lang: i18n.Lang,
    /// Site-relative `.html` path of the same page in the other language, when the corpus has
    /// one. `null` for the Japanese-only deep dives and the reference pages.
    alt_href: ?[]const u8,
    document: markdown.Document,
    toc: []const markdown.Heading,
    xrefs: []const markdown.Xref,
};

/// Design notes, ADRs, task sheets, the roadmap and the CI/environment notes. They are the
/// project's memory, not the reader's manual: they stay published (other pages link to them) but
/// they are collapsed into a single sidebar entry, served behind an "内部資料" banner, and kept out
/// of the search index. The landing point is [`internals_href`].
const internals_group = "内部資料";
pub const internals_href = "docs/internals/index.html";
/// Generated error index. Lives under `docs/reference/` because it is a reference page, not a
/// chapter; the file is produced from `src/**` and has no Markdown source of its own.
pub const errors_href = "docs/reference/errors.html";
const glossary_href = "docs/glossary.html";

pub fn groupFor(path: []const u8) GroupKey {
    // `docs/glossary.en.md` is the English mirror of `docs/glossary.md`; both belong to the same
    // sidebar group and the same position within it. Comparing the stem keeps one classification
    // table for two languages.
    const stem = docStem(path);
    // The translated learning tree is grouped by its own folders, and its language comes from the
    // path — `docs/learn/en/concepts/rpc.md` is both a concept page and an English page.
    if (std.mem.startsWith(u8, stem, i18n.learn_root)) {
        const rest = stem[i18n.learn_root.len..];
        if (std.mem.startsWith(u8, rest, "ja/concepts/") or std.mem.startsWith(u8, rest, "en/concepts/")) return .concepts;
        if (std.mem.startsWith(u8, rest, "ja/tutorials/") or std.mem.startsWith(u8, rest, "en/tutorials/")) return .tutorials;
        if (std.mem.startsWith(u8, rest, "ja/patterns/") or std.mem.startsWith(u8, rest, "en/patterns/")) return .patterns;
        if (std.mem.startsWith(u8, rest, "ja/guides/") or std.mem.startsWith(u8, rest, "en/guides/")) return .guides;
        if (std.mem.eql(u8, rest, "ja/start") or std.mem.eql(u8, rest, "en/start")) return .start;
        return .learn;
    }
    // `tauri-internals.md` is an implementation autopsy — it belongs with the design notes even
    // though it lives in `docs/reference/`.
    if (std.mem.eql(u8, stem, "docs/reference/tauri-internals")) return .internals;
    if (std.mem.eql(u8, stem, "AGENTS")) return .internals;
    if (std.mem.startsWith(u8, stem, "docs/tasks/")) return .internals;
    if (std.mem.startsWith(u8, stem, "docs/decisions/")) return .internals;
    if (std.mem.startsWith(u8, stem, "docs/architecture/")) return .internals;
    if (std.mem.startsWith(u8, stem, "docs/roadmap/")) return .internals;
    if (std.mem.startsWith(u8, stem, "docs/environment/")) return .internals;
    if (std.mem.startsWith(u8, stem, "docs/reference/")) return .reference;
    if (std.mem.eql(u8, stem, "docs/glossary")) return .reference;
    if (std.mem.startsWith(u8, stem, "docs/contributing/")) return .dev;
    if (std.mem.startsWith(u8, stem, "examples/")) return .samples;
    // `README.md` (the repository readme) and `docs/INDEX.md` (the map of the repository) are
    // published and linked, but they are not part of the reader's path.
    return .hidden;
}

/// `docs/glossary.en.md` → `docs/glossary`, `docs/INDEX.md` → `docs/INDEX`. Used by every path
/// classifier so a mirror page cannot be filed under a different group.
pub fn docStem(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".en.md")) return path[0 .. path.len - ".en.md".len];
    if (std.mem.endsWith(u8, path, ".md")) return path[0 .. path.len - ".md".len];
    return path;
}

/// Page kind, derived from the path. It drives the badge next to the breadcrumbs, and the CSS
/// that colours it — so the taxonomy is visible, not just documented.
pub fn pageKind(path: []const u8) []const u8 {
    const stem = docStem(path);
    if (std.mem.eql(u8, stem, "README")) return "home";
    if (std.mem.eql(u8, stem, "docs/INDEX")) return "reference";
    if (std.mem.startsWith(u8, stem, "docs/learn/")) {
        if (std.mem.indexOf(u8, stem, "/concepts/") != null) return "concept";
        if (std.mem.indexOf(u8, stem, "/tutorials/") != null) return "tutorial";
        if (std.mem.indexOf(u8, stem, "/patterns/") != null) return "pattern";
        if (std.mem.indexOf(u8, stem, "/guides/") != null) return "guide";
        return "home";
    }
    if (std.mem.eql(u8, stem, "docs/glossary")) return "reference";
    if (std.mem.startsWith(u8, stem, "docs/reference/")) return "reference";
    if (std.mem.startsWith(u8, stem, "examples/")) return "recipe";
    if (std.mem.startsWith(u8, stem, "docs/")) return "internals";
    return "home";
}

pub fn collectSources(arena: Allocator, io: Io) ![]const Source {
    var list: std.ArrayListUnmanaged(Source) = .empty;
    try list.append(arena, .{ .path = "README.md", .key = .hidden, .lang = .ja });
    try list.append(arena, .{ .path = "README.en.md", .key = .hidden, .lang = .en });
    // `AGENTS.md` is agent-facing: it belongs to the 内部資料 bucket like the design notes, not to
    // the reader's はじめに. Ask `groupFor` instead of hardcoding, so the sidebar and the search
    // index cannot disagree about it.
    try list.append(arena, .{ .path = "AGENTS.md", .key = groupFor("AGENTS.md"), .lang = .ja });

    const cwd = Io.Dir.cwd();
    const docs_dir = cwd.openDir(io, "docs", .{ .iterate = true }) catch |err| {
        std.debug.print("docsite: cannot open docs/: {t}\n", .{err});
        return err;
    };
    defer docs_dir.close(io);

    var walker = try docs_dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".md")) continue;

        const full = try std.fmt.allocPrint(arena, "docs/{s}", .{entry.path});
        try list.append(arena, .{
            .path = full,
            .key = groupFor(full),
            .lang = i18n.Lang.fromPath(full) orelse .ja,
        });
    }

    // Example READMEs are part of the public documentation surface, in both languages.
    for ([_][]const u8{ "counter", "gallery", "c_embed", "frameworks" }) |example| {
        for ([_][]const u8{ "README.md", "README.en.md" }) |name| {
            const path = try std.fmt.allocPrint(arena, "examples/{s}/{s}", .{ example, name });
            // A missing example (or a translation still being written) is simply not part of the
            // site; the checker is what makes a permanent gap fail CI.
            const bytes = cwd.readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch continue;
            _ = bytes;
            try list.append(arena, .{
                .path = path,
                .key = .samples,
                .lang = i18n.Lang.fromPath(path) orelse .ja,
            });
        }
    }

    std.mem.sort(Source, list.items, {}, struct {
        fn lessThan(_: void, a: Source, b: Source) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);

    return list.toOwnedSlice(arena);
}

pub fn htmlPath(arena: Allocator, source_path: []const u8) ![]const u8 {
    const stem = source_path[0 .. source_path.len - 3]; // strip `.md`
    return std.fmt.allocPrint(arena, "{s}.html", .{stem});
}

/// Resolves the `.md` counterpart of a translated page to the `.html` path the site writes.
/// `null` when the page is not part of the translated tree, which is what hides the language
/// switcher on the Japanese-only pages instead of pointing it at a 404.
pub fn altHref(arena: Allocator, io: Io, source_path: []const u8, lang: i18n.Lang) !?[]const u8 {
    const md = try i18n.alternateHref(arena, source_path, lang.other());
    // The counterpart is only promised when the file is really there; a half-translated tree
    // would otherwise produce a switcher that dead-ends. One byte is enough: the read is an
    // existence probe, not a load.
    _ = Io.Dir.cwd().statFile(io, md, .{}) catch return null;
    return try htmlPath(arena, md);
}

test "groupFor keeps the reader-facing sidebar reader-facing" {
    // The new learning path is the front door, and it is grouped by folder.
    try std.testing.expectEqual(GroupKey.learn, groupFor("docs/learn/ja/index.md"));
    try std.testing.expectEqual(GroupKey.start, groupFor("docs/learn/ja/start.md"));
    try std.testing.expectEqual(GroupKey.start, groupFor("docs/learn/en/start.md"));
    try std.testing.expectEqual(GroupKey.concepts, groupFor("docs/learn/ja/concepts/rpc.md"));
    try std.testing.expectEqual(GroupKey.tutorials, groupFor("docs/learn/en/tutorials/counter.md"));
    try std.testing.expectEqual(GroupKey.patterns, groupFor("docs/learn/en/patterns/commands.md"));
    try std.testing.expectEqual(GroupKey.guides, groupFor("docs/learn/en/guides/install.md"));
    // Lookups and samples.
    try std.testing.expectEqual(GroupKey.reference, groupFor("docs/reference/cli.md"));
    try std.testing.expectEqual(GroupKey.samples, groupFor("examples/counter/README.md"));
    try std.testing.expectEqual(GroupKey.dev, groupFor("docs/contributing/README.md"));
    // Published but not in the reading path.
    try std.testing.expectEqual(GroupKey.hidden, groupFor("README.md"));
    // Everything about *why* the code looks the way it does is collapsed into one entry.
    for ([_][]const u8{
        "AGENTS.md",
        "docs/architecture/documentation-site.md",
        "docs/decisions/0019-api-reference.md",
        "docs/roadmap/milestones.md",
        "docs/tasks/M5-07-api-reference.md",
        "docs/environment/arena-and-caching.md",
        "docs/reference/tauri-internals.md",
    }) |path| {
        try std.testing.expectEqual(GroupKey.internals, groupFor(path));
    }

    // One order for every page and both languages: switching the language must not reshuffle or
    // shorten the menu.
    try std.testing.expectEqualSlices(GroupKey, &.{
        .learn, .start, .concepts, .tutorials, .patterns, .guides, .reference, .api, .samples, .dev, .internals,
    }, GroupKey.order());
}

test "languages are detected from the path, and only there" {
    try std.testing.expectEqual(@as(?i18n.Lang, .ja), i18n.Lang.fromPath("docs/learn/ja/index.md"));
    try std.testing.expectEqual(@as(?i18n.Lang, .en), i18n.Lang.fromPath("docs/learn/en/guides/install.md"));
    try std.testing.expectEqual(@as(?i18n.Lang, .ja), i18n.Lang.fromPath("docs/guides/using-rpc.md"));
    try std.testing.expectEqual(@as(?i18n.Lang, .en), i18n.Lang.fromPath("docs/INDEX.en.md"));
}

test "the language switcher resolves a mirror page that really exists" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    try std.testing.expectEqualStrings(
        "docs/glossary.en.html",
        (try altHref(arena, io, "docs/glossary.md", .ja)).?,
    );
    try std.testing.expectEqualStrings(
        "docs/glossary.html",
        (try altHref(arena, io, "docs/glossary.en.md", .en)).?,
    );
    // A Japanese-only internal page has no mirror, so the switcher stays hidden instead of
    // pointing at a 404.
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        try altHref(arena, io, "docs/decisions/0001-zig-017-and-sharded-agent-workflow.md", .ja),
    );
}
