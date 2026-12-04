//! Generated section landing pages (`docs/tasks/index.html`, …): a directory listing with one
//! teaser per page, so a link to a directory still lands somewhere on the published site.

const std = @import("std");
const Allocator = std.mem.Allocator;
const escape = @import("escape.zig");

/// `std.Io.Writer.Allocating` reports allocation failure as `error.WriteFailed`.
const Error = Allocator.Error || error{WriteFailed};
const writeEscaped = escape.writeText;

/// One entry of a generated section index (`docs/tasks/index.html`, …).
pub const DirectoryEntry = struct {
    /// Site-relative path of the listed page.
    href: []const u8,
    /// The page's H1.
    title: []const u8,
    /// One-line teaser (the first paragraph, truncated). Empty hides the summary line.
    summary: []const u8 = "",
};

/// Body of a section landing page: every page in that directory, with its first paragraph as a
/// teaser. Rendered with the same shell as normal pages so the sidebar/TOC keep working.
pub fn renderDirectoryBody(arena: Allocator, dir: []const u8, entries: []const DirectoryEntry) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const w = &out.writer;

    const heading = try std.fmt.allocPrint(arena, "{s} の一覧（{d} 件）", .{ displayDir(dir), entries.len });
    try w.writeAll("<h1>");
    try writeEscaped(w, heading);
    try w.writeAll("</h1>\n<ul class=\"dir-list\">\n");
    for (entries) |entry| {
        const file = entry.href[(std.mem.lastIndexOfScalar(u8, entry.href, '/') orelse 0) + 1 ..];
        try w.writeAll("<li><a href=\"");
        try writeEscaped(w, file);
        try w.writeAll("\">");
        try writeEscaped(w, entry.title);
        try w.writeAll("</a>");
        if (entry.summary.len > 0) {
            try w.writeAll("<span class=\"dir-summary\">");
            try writeEscaped(w, entry.summary);
            try w.writeAll("</span>");
        }
        try w.writeAll("</li>\n");
    }
    try w.writeAll("</ul>\n");
    return out.toOwnedSlice();
}

fn displayDir(dir: []const u8) []const u8 {
    const names = [_]struct { dir: []const u8, label: []const u8 }{
        .{ .dir = "docs/tasks", .label = "タスク" },
        .{ .dir = "docs/decisions", .label = "設計判断（ADR）" },
        .{ .dir = "docs/architecture", .label = "アーキテクチャ" },
        .{ .dir = "docs/roadmap", .label = "ロードマップ" },
        .{ .dir = "docs/reference", .label = "リファレンス" },
        .{ .dir = "docs/learn/ja/guides", .label = "ガイド" },
        .{ .dir = "docs/learn/en/guides", .label = "Guides" },
        .{ .dir = "docs/learn/ja/concepts", .label = "概念" },
        .{ .dir = "docs/learn/en/concepts", .label = "Concepts" },
        .{ .dir = "docs/learn/ja/tutorials", .label = "チュートリアル" },
        .{ .dir = "docs/learn/en/tutorials", .label = "Tutorials" },
        .{ .dir = "docs/environment", .label = "実行環境" },
        .{ .dir = "docs", .label = "ドキュメント" },
        .{ .dir = "examples/frameworks", .label = "フレームワーク" },
        .{ .dir = "examples/counter", .label = "カウンター" },
        .{ .dir = "examples/gallery", .label = "ギャラリー" },
        .{ .dir = "examples/c_embed", .label = "C 埋め込み" },
    };
    for (names) |entry| if (std.mem.eql(u8, dir, entry.dir)) return entry.label;
    if (std.mem.lastIndexOfScalar(u8, dir, '/')) |slash| return dir[slash + 1 ..];
    return dir;
}

test "renderDirectoryBody lists file names relative to the directory and escapes text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = [_]DirectoryEntry{
        .{ .href = "docs/tasks/a.html", .title = "A <first>", .summary = "x & y" },
        .{ .href = "docs/tasks/b.html", .title = "B" },
    };
    const html = try renderDirectoryBody(arena, "docs/tasks", &entries);
    try std.testing.expect(std.mem.startsWith(u8, html, "<h1>タスク の一覧（2 件）</h1>"));
    try std.testing.expect(std.mem.indexOf(u8, html, "<li><a href=\"a.html\">A &lt;first&gt;</a><span class=\"dir-summary\">x &amp; y</span></li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<li><a href=\"b.html\">B</a></li>") != null);
}

test "displayDir falls back to the last path segment" {
    try std.testing.expectEqualStrings("ガイド", displayDir("docs/learn/ja/guides"));
    try std.testing.expectEqualStrings("misc", displayDir("docs/misc"));
    try std.testing.expectEqualStrings("top", displayDir("top"));
}
