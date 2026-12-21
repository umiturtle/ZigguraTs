//! Inbound SSG consumer test (`M2-01` / `M5-01`): imports the module generated at build time by
//! `build.zig`'s `embedFrontendDir` helper and exercises it through `zts_web.Assets`.

const std = @import("std");
const testing = std.testing;

const web = @import("zts_web");
const frontend = @import("embedded_frontend");

test "embedFrontendDir embeds a deterministic multi-page SSG tree" {
    try testing.expectEqual(@as(usize, 4), frontend.entries.len);

    // Deterministic lexicographic ordering (`/about/index.html`, `/assets/app.js`, `/assets/style.css`, `/index.html`).
    try testing.expectEqualStrings("/about/index.html", frontend.entries[0].path);
    try testing.expectEqualStrings("/assets/app.js", frontend.entries[1].path);
    try testing.expectEqualStrings("/assets/style.css", frontend.entries[2].path);
    try testing.expectEqualStrings("/index.html", frontend.entries[3].path);

    // SHA-256 digests are emitted for every entry (usable for immutable CSP / ETag handling).
    try testing.expectEqual(frontend.entries.len, frontend.sha256_digests.len);
    try testing.expectEqual(@as(usize, 64), frontend.sha256_digests[0].len);
}

test "M5-01: the generated manifest carries gzip twins (and skips html and incompressible files)" {
    try testing.expectEqual(frontend.entries.len, frontend.gzip_entries.len);

    // `.html` entries (`about/index.html`, `index.html`) are head-injected so they never carry `.gz` twins;
    // the tiny `assets/app.js` is skipped; the compressible `assets/style.css` gets a valid `.gz` twin.
    try testing.expect(frontend.gzip_entries[0] == null);
    try testing.expect(frontend.gzip_entries[1] == null);
    try testing.expect(frontend.gzip_entries[2] != null);
    try testing.expect(frontend.gzip_entries[3] == null);

    for (frontend.gzip_entries, 0..) |maybe, idx| {
        const gz = maybe orelse continue;
        // A real gzip member: magic `1f 8b`, and strictly smaller than the original.
        try testing.expect(gz.len > 10);
        try testing.expect(gz.len < frontend.entries[idx].bytes.len);
        try testing.expectEqual(@as(u8, 0x1f), gz[0]);
        try testing.expectEqual(@as(u8, 0x8b), gz[1]);
    }

    // This fixture references an *external* script (`<script src=…>`), and external scripts are
    // not CSP-hashed — only inline bodies are.
    try testing.expectEqual(@as(usize, 0), frontend.csp_hashes.len);
}

test "embedded multi-page SSG assets resolve directory indices, MIME & 404 correctly" {
    const assets = web.Assets{ .entries = frontend.entries };

    // `/` -> `/index.html`
    var root = try assets.resolve(testing.allocator, "/", .{});
    defer root.deinit();
    try testing.expectEqual(web.assets.AssetStatus.ok, root.status);
    try testing.expect(std.mem.indexOf(u8, root.body.slice(), "Inbound SSG Home") != null);

    // `/about` -> `/about/index.html` (multi-page SSG directory index, NOT SPA fallback)
    var about = try assets.resolve(testing.allocator, "/about/", .{});
    defer about.deinit();
    try testing.expectEqual(web.assets.AssetStatus.ok, about.status);
    try testing.expectEqual(false, about.used_spa_fallback);
    try testing.expect(std.mem.indexOf(u8, about.body.slice(), "About page pre-rendered") != null);

    // Extensionless hashed/missing subresource must stay `404` (never fall back to HTML).
    var missing = try assets.resolve(testing.allocator, "/missing.js", .{});
    defer missing.deinit();
    try testing.expectEqual(web.assets.AssetStatus.not_found, missing.status);

    // ES module MIME type is served correctly.
    var js = try assets.resolve(testing.allocator, "/assets/app.js", .{});
    defer js.deinit();
    try testing.expectEqual(web.assets.AssetStatus.ok, js.status);
    try testing.expectEqualStrings("text/javascript; charset=utf-8", js.mime_type);
}

test "P0-4: generated assets serve the gzip twin on Accept-Encoding" {
    try testing.expectEqual(frontend.entries.len, frontend.assets.gzip_entries.len);

    var raw = try frontend.assets.resolve(testing.allocator, "/assets/style.css", .{});
    defer raw.deinit();
    try testing.expectEqualStrings(frontend.entries[2].bytes, raw.body.slice());
    try testing.expect(raw.vary_accept_encoding);
    try testing.expect(raw.content_encoding == null);

    var zipped = try frontend.assets.resolve(testing.allocator, "/assets/style.css", .{
        .accept_encoding = "gzip, deflate",
    });
    defer zipped.deinit();
    try testing.expectEqualStrings(frontend.gzip_entries[2].?, zipped.body.slice());
    try testing.expectEqualStrings("gzip", zipped.content_encoding.?);
    try testing.expect(zipped.body.slice().len < raw.body.slice().len);

    // HTML has no `.gz` twin: it stays raw even when gzip is requested.
    var html = try frontend.assets.resolve(testing.allocator, "/index.html", .{
        .accept_encoding = "gzip",
    });
    defer html.deinit();
    try testing.expectEqualStrings(frontend.entries[3].bytes, html.body.slice());
    try testing.expect(html.content_encoding == null);

    // The tiny JS file has no twin: it stays raw even when gzip is requested.
    var js = try frontend.assets.resolve(testing.allocator, "/assets/app.js", .{
        .accept_encoding = "gzip",
    });
    defer js.deinit();
    try testing.expectEqualStrings(frontend.entries[1].bytes, js.body.slice());
    try testing.expect(js.content_encoding == null);
}
