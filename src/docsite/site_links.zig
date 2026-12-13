//! Link verification for the generated site: resolve every relative link a page emits against the
//! set of pages that were actually written, and report the ones that point nowhere.
//!
//! The site mirrors the repository layout, so a relative link in the Markdown keeps working after
//! rendering; this module is what turns "keeps working" into a build failure when it does not.

const std = @import("std");
const Allocator = std.mem.Allocator;
const paths = @import("paths.zig");

/// One relative link that resolved to a page the generator did not write.
pub const BrokenLink = struct {
    /// Site-relative path of the page that contains the link.
    from: []const u8,
    /// The link exactly as written on that page.
    href: []const u8,
    /// `href` resolved against the directory of `from`, without its `#fragment`.
    resolved: []const u8,
};

/// One `[text](href)` occurrence found on the page at `from`.
pub const LinkRef = struct {
    /// Site-relative path of the page that contains the link.
    from: []const u8,
    /// The link target as written (already rewritten from `.md` to `.html`).
    href: []const u8,
};

/// Result of [`checkLinks`].
pub const LinkCheck = struct {
    /// Relative links that were resolved (external and same-page links are not counted).
    checked: usize = 0,
    /// The subset of those links that point at nothing.
    broken: []const BrokenLink = &.{},
};

/// Verifies that every relative link in `pages` points at a page we generated (or at a directory
/// that has an `index.html`). Absolute URLs, `mailto:` and pure `#anchor` links are ignored; the
/// caller has already rewritten `.md` → `.html`.
pub fn checkLinks(
    arena: Allocator,
    pages: []const []const u8,
    links: []const LinkRef,
) Allocator.Error!LinkCheck {
    var page_set: std.StringHashMapUnmanaged(void) = .empty;
    try page_set.ensureTotalCapacity(arena, @intCast(pages.len));
    for (pages) |page| page_set.putAssumeCapacity(page, {});

    var broken: std.ArrayListUnmanaged(BrokenLink) = .empty;
    var checked: usize = 0;

    for (links) |link| {
        if (isExternal(link.href) or link.href.len == 0 or link.href[0] == '#') continue;
        checked += 1;

        const resolved = try resolveRelative(arena, link.from, link.href);
        if (page_set.contains(resolved)) continue;
        // `../tasks/` (a link to a directory) resolves to that directory's generated index page.
        const trimmed = trimTrailingSlash(resolved);
        var idx_buf: [1024]u8 = undefined;
        const dir_index = std.fmt.bufPrint(&idx_buf, "{s}/index.html", .{trimmed}) catch
            try std.fmt.allocPrint(arena, "{s}/index.html", .{trimmed});
        if (page_set.contains(dir_index)) continue;
        try broken.append(arena, .{ .from = link.from, .href = link.href, .resolved = resolved });
    }

    return .{ .checked = checked, .broken = try broken.toOwnedSlice(arena) };
}

fn trimTrailingSlash(path: []const u8) []const u8 {
    if (path.len > 1 and path[path.len - 1] == '/') return path[0 .. path.len - 1];
    if (path.len == 1 and path[0] == '/') return "";
    return path;
}

fn isExternal(href: []const u8) bool {
    return std.mem.startsWith(u8, href, "http://") or std.mem.startsWith(u8, href, "https://") or
        std.mem.startsWith(u8, href, "mailto:") or std.mem.startsWith(u8, href, "//");
}

/// Resolves `href` (without its `#fragment`) against the directory of the page at `from`.
pub fn resolveRelative(arena: Allocator, from: []const u8, href: []const u8) Allocator.Error![]const u8 {
    var path = href;
    if (std.mem.indexOfScalar(u8, path, '#')) |hash| path = path[0..hash];

    var segments: std.ArrayListUnmanaged([]const u8) = .empty;
    const base_end = std.mem.lastIndexOfScalar(u8, from, '/') orelse 0;
    if (base_end > 0) {
        var it = std.mem.splitScalar(u8, from[0..base_end], '/');
        while (it.next()) |segment| {
            if (segment.len == 0) continue;
            try segments.append(arena, segment);
        }
    }
    if (base_end == 0 and from.len > 0 and from[0] != '/') {
        // The page lives at the site root.
    }

    if (std.mem.startsWith(u8, path, "/")) segments.clearRetainingCapacity();

    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (segments.items.len > 0) _ = segments.pop();
            continue;
        }
        try segments.append(arena, segment);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    for (segments.items, 0..) |segment, index| {
        if (index > 0) out.writer.writeByte('/') catch return error.OutOfMemory;
        out.writer.writeAll(segment) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

const testing = std.testing;

test "relativeHref walks up from the page directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("reference/cli.html", try paths.relativeHref(arena, "index.html", "reference/cli.html"));
    try testing.expectEqualStrings("../../index.html", try paths.relativeHref(arena, "docs/reference/x.html", "index.html"));
    try testing.expectEqualStrings("../contributing/README.html", try paths.relativeHref(arena, "docs/reference/x.html", "docs/contributing/README.html"));

    // Same directory: no `../` at all.
    try testing.expectEqualStrings("y.html", try paths.relativeHref(arena, "docs/reference/x.html", "docs/reference/y.html"));
    try testing.expectEqualStrings("mime.html", try paths.relativeHref(arena, "docs/api/zts_web/index.html", "docs/api/zts_web/mime.html"));

    // A directory whose name is a prefix of a sibling directory must not be treated as shared:
    // `zts_web` is a prefix of `zts_webview` as a *string*, not as a path segment.
    try testing.expectEqualStrings("../zts_webview/index.html", try paths.relativeHref(arena, "docs/api/zts_web/mime.html", "docs/api/zts_webview/index.html"));
    try testing.expectEqualStrings("../zts_web/index.html", try paths.relativeHref(arena, "docs/api/zts_webview/mod.html", "docs/api/zts_web/index.html"));
}

test "resolveRelative resolves dot segments against the page directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { from: []const u8, href: []const u8, expected: []const u8 }{
        .{ .from = "docs/reference/cli.html", .href = "../contributing/README.html", .expected = "docs/contributing/README.html" },
        .{ .from = "docs/reference/cli.html", .href = "./errors.html", .expected = "docs/reference/errors.html" },
        .{ .from = "docs/reference/cli.html", .href = "errors.html#3-設計", .expected = "docs/reference/errors.html" },
        .{ .from = "docs/reference/cli.html", .href = "../../README.html", .expected = "README.html" },
        .{ .from = "README.html", .href = "docs/INDEX.html", .expected = "docs/INDEX.html" },
        .{ .from = "docs/INDEX.html", .href = "../examples/counter/README.html", .expected = "examples/counter/README.html" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.expected, try resolveRelative(arena, case.from, case.href));
    }
}

test "checkLinks reports only real breakage" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pages = [_][]const u8{ "index.html", "docs/index.html", "docs/reference/a.html", "docs/assets/site.css" };
    const links = [_]LinkRef{
        .{ .from = "docs/index.html", .href = "reference/a.html" },
        .{ .from = "docs/reference/a.html", .href = "../index.html" },
        .{ .from = "docs/index.html", .href = "https://tauri.app" },
        .{ .from = "docs/reference/a.html", .href = "../assets/site.css" },
        .{ .from = "docs/reference/a.html", .href = "#anchor" },
    };
    const ok = try checkLinks(arena, &pages, &links);
    try testing.expectEqual(@as(usize, 3), ok.checked);
    try testing.expectEqual(@as(usize, 0), ok.broken.len);

    const bad_links = [_]LinkRef{
        .{ .from = "docs/reference/a.html", .href = "../nope.html" },
    };
    const bad = try checkLinks(arena, &pages, &bad_links);
    try testing.expectEqual(@as(usize, 1), bad.broken.len);
    try testing.expectEqualStrings("docs/nope.html", bad.broken[0].resolved);
}

test "checkLinks accepts a link to a directory that has an index page" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pages = [_][]const u8{ "docs/index.html", "docs/reference/index.html" };
    const links = [_]LinkRef{
        .{ .from = "docs/index.html", .href = "reference/" },
        .{ .from = "docs/index.html", .href = "//cdn.example/x.js" },
        .{ .from = "docs/index.html", .href = "mailto:someone@example.com" },
    };
    const result = try checkLinks(arena, &pages, &links);
    try testing.expectEqual(@as(usize, 1), result.checked);
    try testing.expectEqual(@as(usize, 0), result.broken.len);
}
