//! Publishes the site chrome, committed framework builds and fonts, then verifies every emitted
//! `src=`/`href=` (including anchors) against the files that were actually written.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const site = @import("site.zig");
const demos = @import("demos.zig");
const render = @import("main_render.zig");

const writeInDir = render.writeInDir;

const demo_root = "examples/gallery/src/web/fw";
const demo_fonts = "examples/gallery/src/web/fonts";
const demo_prefix = "examples/frameworks/";

/// Copies the site-wide assets, returning the total number of bytes written.
pub fn publishSiteAssets(arena: Allocator, io: Io, out_dir: Io.Dir) !usize {
    const cwd = Io.Dir.cwd();
    var total_bytes: usize = 0;
    const assets = [_][]const u8{ "site.css", "site.js", "favicon.svg" };
    for (assets) |name| {
        const source_path = try std.fmt.allocPrint(arena, "src/docsite/assets/{s}", .{name});
        const bytes = cwd.readFileAlloc(io, source_path, arena, .limited(1024 * 1024)) catch |err| {
            std.debug.print("docsite: cannot read {s}: {t}\n", .{ source_path, err });
            return err;
        };
        const target = try std.fmt.allocPrint(arena, "assets/{s}", .{name});
        try writeInDir(io, arena, out_dir, target, bytes);
        total_bytes += bytes.len;
    }
    return total_bytes;
}

/// Copies every committed framework build into the site (with absolute URLs rewritten) and writes
/// the demo index. Returns the number of files written; `0` when the gallery is not checked out.
pub fn publishDemos(arena: Allocator, io: Io, out_dir: Io.Dir) !usize {
    const cwd = Io.Dir.cwd();
    const root = cwd.openDir(io, demo_root, .{ .iterate = true }) catch return 0;
    defer root.close(io);

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var walker = try root.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        // Only the top-level directories are demos (`react/`, `sveltekit/`, …).
        if (entry.kind != .directory) continue;
        if (std.mem.indexOfScalar(u8, entry.path, '/') != null) continue;
        try names.append(arena, try arena.dupe(u8, entry.path));
    }
    if (names.items.len == 0) return 0;
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var files: usize = 0;
    for (names.items) |name| {
        const source = try std.fmt.allocPrint(arena, "{s}/{s}", .{ demo_root, name });
        const copied = demos.copyDemo(arena, io, source, name, out_dir, demo_prefix, .{}) catch |err| {
            std.debug.print("docsite: cannot publish demo {s}: {t}\n", .{ name, err });
            return err;
        };
        files += copied.files;
    }

    const fonts = demos.copyFonts(arena, io, demo_fonts, out_dir, demo_prefix) catch |err| {
        std.debug.print("docsite: cannot publish the demo fonts: {t}\n", .{err});
        return err;
    };
    files += fonts.files;

    const index_html = try demos.renderIndex(arena, names.items);
    try writeInDir(io, arena, out_dir, demo_prefix ++ "index.html", index_html);
    files += 1;
    return files;
}

/// Walks the produced tree and checks that every relative `src=`/`href=` target exists.
pub fn verifyAssets(arena: Allocator, io: Io, out_dir: Io.Dir) !usize {
    return verifyAssetsWithPreloaded(arena, io, out_dir, null);
}

/// Walks the produced tree and verifies every relative `src=`/`href=` target exists, reusing `preloaded_html` when provided.
pub fn verifyAssetsWithPreloaded(
    arena: Allocator,
    io: Io,
    out_dir: Io.Dir,
    preloaded_html: ?*const std.StringHashMapUnmanaged([]const u8),
) !usize {
    var checked: usize = 0;
    var missing: std.ArrayListUnmanaged([]const u8) = .empty;
    var dangling_anchors: std.ArrayListUnmanaged([]const u8) = .empty;

    // Collect first, then read: a directory iterator and file reads on the same handle do not mix
    // (the walker seeks its descriptor to 0 on every `next`).
    var pages: std.ArrayListUnmanaged([]const u8) = .empty;
    var walker = try out_dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".html")) continue;
        // The walker joins with the platform separator (`docs\page.html` on Windows) while the
        // `href`s in the HTML — and therefore `resolveRelative`'s output — always use `/`. Without
        // this normalisation every cross-page fragment lookup missed on Windows and the anchor
        // check silently passed. Caught by enabling the test at the bottom of this file.
        try pages.append(arena, try normalizeSlashes(arena, entry.path));
    }

    // Pass 1: every `id="…"` of every page, id_list as `\x00id\x00id\x00`, so a fragment lookup is
    // one substring search. This is what makes `[…](../api/zts_rpc/mod.html#Schema)` a checked
    // link rather than a promise.
    var ids: std.StringHashMapUnmanaged([]const u8) = .empty;
    var contents = try arena.alloc([]const u8, pages.items.len);
    for (pages.items, 0..) |page, i| {
        const html = if (preloaded_html) |map|
            map.get(page) orelse try out_dir.readFileAlloc(io, page, arena, .limited(4 * 1024 * 1024))
        else
            try out_dir.readFileAlloc(io, page, arena, .limited(4 * 1024 * 1024));
        contents[i] = html;

        var id_list: std.ArrayListUnmanaged(u8) = .empty;
        try id_list.append(arena, 0);
        var cursor: usize = 0;
        while (std.mem.find(u8, html[cursor..], "id=\"")) |offset| {
            const start = cursor + offset + "id=\"".len;
            const end = std.mem.findScalarPos(u8, html, start, '"') orelse break;
            try id_list.appendSlice(arena, html[start..end]);
            try id_list.append(arena, 0);
            cursor = end + 1;
        }
        try ids.put(arena, page, try id_list.toOwnedSlice(arena));
    }

    var stat_cache: std.StringHashMapUnmanaged(bool) = .empty;
    for (pages.items, 0..) |page, i| {
        const html = contents[i];

        var cursor: usize = 0;
        while (nextAssetUrl(html, &cursor)) |url| {
            if (url.len == 0 or url[0] == '#') {
                // Same-page fragment: `#main` and friends must exist too.
                if (url.len > 1 and !hasFragment(ids.get(page) orelse "", url[1..])) {
                    try dangling_anchors.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ page, url }));
                }
                continue;
            }
            if (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://") or
                std.mem.startsWith(u8, url, "mailto:") or std.mem.startsWith(u8, url, "data:") or
                std.mem.startsWith(u8, url, "//")) continue;

            // Nuxt's static export preloads `/_payload.json`, which `nuxt generate` does not emit;
            // the page still renders from the SSR'd HTML (documented in examples/frameworks).
            if (std.mem.endsWith(u8, url, "_payload.json") or std.mem.indexOf(u8, url, "_payload.json?") != null) continue;

            checked += 1;
            const resolved = try site.resolveRelative(arena, page, url);
            const id_entry = ids.get(resolved);
            const exists = if (id_entry != null)
                true
            else if (stat_cache.get(resolved)) |cached|
                cached
            else blk: {
                const ok = if (out_dir.statFile(io, resolved, .{})) |_| true else |_| false;
                try stat_cache.put(arena, resolved, ok);
                break :blk ok;
            };
            if (!exists) {
                try missing.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ page, url }));
                continue;
            }

            // `page.html#anchor` — the anchor has to exist on the target page.
            const hash = std.mem.findScalarPos(u8, url, 0, '#') orelse continue;
            if (hash + 1 >= url.len) continue;
            if (id_entry) |id_list| {
                if (!hasFragment(id_list, url[hash + 1 ..])) {
                    try dangling_anchors.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ page, url }));
                }
            }
        }
    }

    if (missing.items.len > 0) {
        std.debug.print("docsite: {d} asset URL(s) point nowhere\n", .{missing.items.len});
        for (missing.items[0..@min(missing.items.len, 20)]) |line| {
            std.debug.print("  {s}\n", .{line});
        }
        return error.BrokenAssets;
    }

    if (dangling_anchors.items.len > 0) {
        std.debug.print("docsite: {d} anchor(s) point at nothing\n", .{dangling_anchors.items.len});
        for (dangling_anchors.items[0..@min(dangling_anchors.items.len, 20)]) |line| {
            std.debug.print("  {s}\n", .{line});
        }
        return error.DanglingAnchors;
    }
    return checked;
}

test "normalizeSlashes turns the Windows walker's separators into href separators" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("docs/page.html", try normalizeSlashes(arena, "docs\\page.html"));
    // POSIX paths are copied, not aliased: the caller owns the result either way.
    const posix = try normalizeSlashes(arena, "docs/page.html");
    try std.testing.expectEqualStrings("docs/page.html", posix);
}

/// `docs\page.html` → `docs/page.html`. Site-relative paths are always `/`-separated.
fn normalizeSlashes(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, path, '\\') == null) return arena.dupe(u8, path);
    const out = try arena.dupe(u8, path);
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

/// `id_list` is `\x00id\x00id\x00`; a fragment matches only as a whole id (`abc` must not match
/// `abc-def`).
fn hasFragment(id_list: []const u8, fragment: []const u8) bool {
    if (id_list.len == 0 or fragment.len == 0) return false;
    var cursor: usize = 0;
    while (std.mem.find(u8, id_list[cursor..], fragment)) |offset| {
        const at = cursor + offset;
        const after = at + fragment.len;
        if (at > 0 and id_list[at - 1] == 0 and after < id_list.len and id_list[after] == 0) return true;
        cursor = at + 1;
    }
    return false;
}

/// Yields the value of the next `src="…"` / `href="…"` attribute in `html`.
fn nextAssetUrl(html: []const u8, cursor: *usize) ?[]const u8 {
    while (cursor.* < html.len) {
        const rest = html[cursor.*..];
        const at_src = std.mem.indexOf(u8, rest, "src=\"");
        const at_href = std.mem.indexOf(u8, rest, "href=\"");
        var found: ?usize = null;
        var consume: usize = 0;
        if (at_src) |offset| {
            found = offset;
            consume = "src=\"".len;
        }
        if (at_href) |offset| {
            if (found == null or offset < found.?) {
                found = offset;
                consume = "href=\"".len;
            }
        }
        const start = found orelse return null;
        const value_start = cursor.* + start + consume;
        const end = std.mem.findScalarPos(u8, html, value_start, '"') orelse return null;
        cursor.* = end + 1;
        return html[value_start..end];
    }
    return null;
}

test "hasFragment matches whole ids only" {
    const list = "\x00main\x00abc\x00abc-def\x00";
    try std.testing.expect(hasFragment(list, "main"));
    try std.testing.expect(hasFragment(list, "abc"));
    try std.testing.expect(hasFragment(list, "abc-def"));
    try std.testing.expect(!hasFragment(list, "ab"));
    try std.testing.expect(!hasFragment(list, ""));
    try std.testing.expect(!hasFragment("", "main"));
}

test "verifyAssets explains a dangling anchor" {
    // `walk` needs an iterable handle, otherwise the walker and the file reads fight over the
    // same descriptor (the `BADF` panic documented in docs/environment/arena-and-caching.md).
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "docs");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "index.html",
        .data = "<a href=\"docs/page.html#missing\">x</a><a href=\"docs/page.html#present\">y</a>",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "docs/page.html",
        .data = "<h2 id=\"present\">ok</h2>",
    });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.DanglingAnchors, verifyAssets(arena_state.allocator(), std.testing.io, tmp.dir));
}

test "verifyAssetsWithPreloaded reuses preloaded HTML, falls back to disk, and caches repeated targets" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "docs");
    try tmp.dir.createDirPath(std.testing.io, "assets");
    // Disk `index.html` is deliberately empty so only a preloaded hit resolves `#from-preload`
    // and counts its links. `docs/disk.html` is absent from `preloaded` to exercise disk fallback.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "index.html", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "docs/disk.html",
        .data = "<a href=\"../index.html#from-preload\">back</a><a href=\"../assets/site.css\">css</a><h2 id=\"ok\">ok</h2>",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/site.css", .data = "body{}" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var preloaded: std.StringHashMapUnmanaged([]const u8) = .empty;
    try preloaded.put(
        arena,
        "index.html",
        "<h1 id=\"from-preload\">hi</h1><link rel=\"stylesheet\" href=\"assets/site.css\"><a href=\"docs/disk.html#ok\">go</a><a href=\"assets/site.css\">again</a>",
    );

    const checked = try verifyAssetsWithPreloaded(arena, std.testing.io, tmp.dir, &preloaded);
    try std.testing.expectEqual(@as(usize, 5), checked);
}
