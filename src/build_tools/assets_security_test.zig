//! Security & compatibility regression tests for `src/build_tools/assets.zig`.
//!
//! Covers Issue #99 items #15 / #16, PR #136 Comment #2 (manifest `pub const` contract),
//! and PR #137 bullet 3 (`.gz` staging collision, `0x7F` / non-UTF8 string escaping).

const std = @import("std");
const testing = std.testing;

const assets = @import("assets.zig");

fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try allocator.alloc(u8, s.len + 1);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn freeHashes(hashes: [][]u8) void {
    for (hashes) |h| testing.allocator.free(h);
    testing.allocator.free(hashes);
}

fn containsHash(hashes: []const []u8, needle: []const u8) bool {
    for (hashes) |h| {
        if (std.mem.eql(u8, h, needle)) return true;
    }
    return false;
}

test "Item #15: validateRelativeAssetPath rejects traversal, absolute, backslash, colon, NUL and control chars" {
    const invalid = [_][]const u8{
        "",
        "/",
        "a/",
        "/index.html",
        "../secret.txt",
        "a/../b.js",
        "a/..",
        ".",
        "./index.html",
        "a/./b.js",
        "a/.",
        "a//b.js",
        "a\\b.js",
        "\\abs.js",
        "C:foo.js",
        "C:/foo.js",
        "file:stream",
        "a\x00b.js",
        "a\x01b.js",
        "a\nb.js",
        "a\rb.js",
        "a\tb.js",
        "a\x1fb.js",
        "a\x7fb.js",
    };
    for (invalid) |bad| {
        try testing.expectError(error.InvalidPath, assets.validateRelativeAssetPath(bad));
        const inputs = [_]assets.Input{.{ .path = bad, .bytes = "ok" }};
        try testing.expectError(error.InvalidPath, assets.build(testing.allocator, &inputs, .{}));
        const order = [_]usize{0};
        const gz = [_]?[]const u8{null};
        try testing.expectError(error.InvalidPath, assets.renderManifest(testing.allocator, &inputs, &order, &gz, &.{}));
    }

    const valid = [_][]const u8{
        "index.html",
        ".well-known/security.txt",
        "dir.html/app.js",
        "with\"quote.txt",
        "v1..2/app.js",
    };
    for (valid) |ok| {
        try assets.validateRelativeAssetPath(ok);
    }
}

test "Item #15 & PR #137: .gz staging path isolates generated twins from pre-compressed .gz assets" {
    const js_body =
        "console.log('repeat');\nconsole.log('repeat');\n" ++
        "console.log('repeat');\nconsole.log('repeat');\n" ++
        "console.log('repeat');\nconsole.log('repeat');\n";
    const precompressed = "\x1f\x8b\x08\x00PRECOMPRESSED_RAW_GZ_PAYLOAD";
    const inputs = [_]assets.Input{
        .{ .path = "foo.js.gz", .bytes = precompressed },
        .{ .path = "foo.js", .bytes = js_body },
    };

    var out = try assets.build(testing.allocator, &inputs, .{ .gzip = true, .csp = false });
    defer out.deinit(testing.allocator);

    // `foo.js` (index 1) gets a generated twin; `foo.js.gz` (index 0) does not.
    try testing.expect(out.gzip[0] == null);
    try testing.expect(out.gzip[1] != null);

    // Raw files live under `files/...` while generated twins live under `gzip/....gz`.
    const raw_js = try assets.stagedPath(testing.allocator, "foo.js", false);
    defer testing.allocator.free(raw_js);
    const raw_gz = try assets.stagedPath(testing.allocator, "foo.js.gz", false);
    defer testing.allocator.free(raw_gz);
    const twin_gz = try assets.stagedPath(testing.allocator, "foo.js", true);
    defer testing.allocator.free(twin_gz);

    try testing.expectEqualStrings("files/foo.js", raw_js);
    try testing.expectEqualStrings("files/foo.js.gz", raw_gz);
    try testing.expectEqualStrings("gzip/foo.js.gz", twin_gz);

    try testing.expect(std.mem.indexOf(u8, out.manifest, "@embedFile(\"files/foo.js\")") != null);
    try testing.expect(std.mem.indexOf(u8, out.manifest, "@embedFile(\"files/foo.js.gz\")") != null);
    try testing.expect(std.mem.indexOf(u8, out.manifest, "@embedFile(\"gzip/foo.js.gz\")") != null);

    const src_z = try dupeZ(testing.allocator, out.manifest);
    defer testing.allocator.free(src_z);
    var tree = try std.zig.Ast.parse(testing.allocator, src_z, .{});
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
}

test "Item #15: writeZigString escapes 0x7F, <0x20, quotes, backslashes, and invalid UTF-8 bytes losslessly" {
    const raw = "a\x00\x01\x1f\n\r\t\"\\\x7f\x80\xfe\xffz";
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try assets.writeZigString(&aw.writer, raw);
    const lit = aw.written();

    for (lit) |b| {
        try testing.expect(b >= 0x20 and b < 0x7f);
    }
    try testing.expect(std.mem.indexOf(u8, lit, "\\x7f") != null);
    try testing.expect(std.mem.indexOf(u8, lit, "\\xff") != null);
    try testing.expect(std.mem.indexOf(u8, lit, "\\x00") != null);

    const decoded = try std.zig.string_literal.parseAlloc(testing.allocator, lit);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings(raw, decoded);

    // Non-UTF-8 asset paths in `build()` still produce valid Zig ASTs with lossless escaping.
    const inputs = [_]assets.Input{
        .{ .path = "bad\x80\xff.js", .bytes = "console.log(1);" },
    };
    var out = try assets.build(testing.allocator, &inputs, .{});
    defer out.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, out.manifest, "\\x80\\xff") != null);
    const manifest_z = try dupeZ(testing.allocator, out.manifest);
    defer testing.allocator.free(manifest_z);
    var tree = try std.zig.Ast.parse(testing.allocator, manifest_z, .{});
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
}

test "PR #136 Comment #2: rendered manifest exposes exact pub const symbol set" {
    const expected = [_][]const u8{
        "entries",
        "sha256_digests",
        "gzip_entries",
        "csp_hashes",
        "assets",
    };

    const js_body =
        "console.log('hi');\nconsole.log('hi');\n" ++
        "console.log('hi');\nconsole.log('hi');\n";

    const cases = [_]struct {
        inputs: []const assets.Input,
        opts: assets.Options,
    }{
        .{
            .inputs = &.{
                .{ .path = "index.html", .bytes = "<script>ok()</script>" },
                .{ .path = "app.js", .bytes = js_body },
            },
            .opts = .{ .gzip = true, .csp = true },
        },
        .{
            .inputs = &.{
                .{ .path = "plain.txt", .bytes = "tiny" },
            },
            .opts = .{ .gzip = false, .csp = false },
        },
    };

    for (cases) |c| {
        var out = try assets.build(testing.allocator, c.inputs, c.opts);
        defer out.deinit(testing.allocator);

        const src_z = try dupeZ(testing.allocator, out.manifest);
        defer testing.allocator.free(src_z);
        var tree = try std.zig.Ast.parse(testing.allocator, src_z, .{});
        defer tree.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), tree.errors.len);

        var seen: [expected.len]bool = @splat(false);
        var pub_count: usize = 0;

        for (tree.rootDecls()) |node| {
            const vd = tree.fullVarDecl(node) orelse continue;
            const vis = vd.visib_token orelse continue;
            if (!std.mem.eql(u8, tree.tokenSlice(vis), "pub")) continue;

            try testing.expectEqualStrings("const", tree.tokenSlice(vd.ast.mut_token));
            const decl_name = tree.tokenSlice(vd.ast.mut_token + 1);
            pub_count += 1;

            var matched = false;
            for (expected, 0..) |want, idx| {
                if (std.mem.eql(u8, decl_name, want)) {
                    try testing.expect(!seen[idx]);
                    seen[idx] = true;
                    matched = true;
                    break;
                }
            }
            try testing.expect(matched);
        }

        try testing.expectEqual(expected.len, pub_count);
        for (seen) |ok| try testing.expect(ok);
    }
}

test "Item #16: inlineCspHashes skips HTML comments and avoids comment/attribute desync" {
    const html =
        \\<!doctype html>
        \\<!-- <script>poison1()</script> <style>body{display:none}</style> -->
        \\<!-- unclosed start? no -->
        \\<div data-x="<!--"><script>real1()</script></div>
        \\<div title="<script>poison2()</script>"></div>
        \\<p>2 < 3 "quote</p><script>real2()</script>
        \\<style>/* real */ body { margin: 0 }</style>
        \\<!-- trailing unclosed <script>poison3()</script>
    ;

    const hashes = try assets.inlineCspHashes(testing.allocator, html);
    defer freeHashes(hashes);

    const h1 = try assets.cspHashOf(testing.allocator, "real1()");
    defer testing.allocator.free(h1);
    const h2 = try assets.cspHashOf(testing.allocator, "real2()");
    defer testing.allocator.free(h2);
    const hs = try assets.cspHashOf(testing.allocator, "/* real */ body { margin: 0 }");
    defer testing.allocator.free(hs);

    try testing.expectEqual(@as(usize, 3), hashes.len);
    try testing.expect(containsHash(hashes, h1));
    try testing.expect(containsHash(hashes, h2));
    try testing.expect(containsHash(hashes, hs));
}

test "Item #16: inlineCspHashes hasAttribute is quote-aware and respects attribute boundaries" {
    const html =
        \\<script data-x="src=/fake.js">quotedDouble()</script>
        \\<script data-x=' src="/fake.js" '>quotedSingle()</script>
        \\<script data-src="/fake.js">prefixedAttr()</script>
        \\<script data-x=src>unquotedVal()</script>
        \\<script type="text/javascript"src="/real1.js">bypassAttempt1()</script>
        \\<script SRC = '/real2.js'>bypassAttempt2()</script>
        \\<script/src="/real3.js">bypassAttempt3()</script>
        \\<script src>bypassAttempt4()</script>
    ;

    const hashes = try assets.inlineCspHashes(testing.allocator, html);
    defer freeHashes(hashes);

    const h1 = try assets.cspHashOf(testing.allocator, "quotedDouble()");
    defer testing.allocator.free(h1);
    const h2 = try assets.cspHashOf(testing.allocator, "quotedSingle()");
    defer testing.allocator.free(h2);
    const h3 = try assets.cspHashOf(testing.allocator, "prefixedAttr()");
    defer testing.allocator.free(h3);
    const h4 = try assets.cspHashOf(testing.allocator, "unquotedVal()");
    defer testing.allocator.free(h4);

    try testing.expectEqual(@as(usize, 4), hashes.len);
    try testing.expect(containsHash(hashes, h1));
    try testing.expect(containsHash(hashes, h2));
    try testing.expect(containsHash(hashes, h3));
    try testing.expect(containsHash(hashes, h4));
}

test "Item #16: build scans .htm and case-insensitive .HTML/.HTM extensions for CSP hashes" {
    const inputs = [_]assets.Input{
        .{ .path = "a.htm", .bytes = "<script>fromHtm()</script>" },
        .{ .path = "B.HTML", .bytes = "<script>fromUpperHtml()</script>" },
        .{ .path = "c.HtM", .bytes = "<style>h1{}</style>" },
        .{ .path = "dir.html/not_html.txt", .bytes = "<script>ignored()</script>" },
    };

    var out = try assets.build(testing.allocator, &inputs, .{ .gzip = false, .csp = true });
    defer out.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 3), out.csp_hashes.len);
    const ha = try assets.cspHashOf(testing.allocator, "fromHtm()");
    defer testing.allocator.free(ha);
    const hb = try assets.cspHashOf(testing.allocator, "fromUpperHtml()");
    defer testing.allocator.free(hb);
    const hc = try assets.cspHashOf(testing.allocator, "h1{}");
    defer testing.allocator.free(hc);

    try testing.expect(containsHash(out.csp_hashes, ha));
    try testing.expect(containsHash(out.csp_hashes, hb));
    try testing.expect(containsHash(out.csp_hashes, hc));
}

test "M3: inlineCspHashes handles stray apostrophes, unquoted quotes, unclosed quote attr fallback, and quoted > after =" {
    // 1. Stray apostrophe after `<y` without `=` must not open a quoted attribute.
    {
        const html = "<p>x<y and it's fine</p><script>real()</script>";
        const hashes = try assets.inlineCspHashes(testing.allocator, html);
        defer freeHashes(hashes);
        const h = try assets.cspHashOf(testing.allocator, "real()");
        defer testing.allocator.free(h);
        try testing.expectEqual(@as(usize, 1), hashes.len);
        try testing.expect(containsHash(hashes, h));
    }

    // 2. Unquoted attribute value containing `'` / `"` stays unquoted until whitespace/`>`.
    {
        const html = "<div data-x=foo'bar data-y=baz\"qux><script>unquotedOk()</script></div>";
        const hashes = try assets.inlineCspHashes(testing.allocator, html);
        defer freeHashes(hashes);
        const h = try assets.cspHashOf(testing.allocator, "unquotedOk()");
        defer testing.allocator.free(h);
        try testing.expectEqual(@as(usize, 1), hashes.len);
        try testing.expect(containsHash(hashes, h));
    }

    // 3. Unclosed quote inside a likely tag falls back to `lt + 1` rather than aborting scan.
    {
        const html = "<p>x<y attr=\"unclosed</p><script>recovered()</script>";
        const hashes = try assets.inlineCspHashes(testing.allocator, html);
        defer freeHashes(hashes);
        const h = try assets.cspHashOf(testing.allocator, "recovered()");
        defer testing.allocator.free(h);
        try testing.expectEqual(@as(usize, 1), hashes.len);
        try testing.expect(containsHash(hashes, h));
    }

    // 4. Quoted `>` after `=` (with optional whitespace) keeps attributes sealed until matching quote.
    {
        const html =
            \\<div data-a = "1 > <script>poison1()</script> 2" data-b = 'x > <style>p{}</style> y'></div>
            \\<script data-c = "a > b">quotedDoubleEq()</script>
            \\<script data-d = 'a > b'>quotedSingleEq()</script>
        ;
        const hashes = try assets.inlineCspHashes(testing.allocator, html);
        defer freeHashes(hashes);
        const h1 = try assets.cspHashOf(testing.allocator, "quotedDoubleEq()");
        defer testing.allocator.free(h1);
        const h2 = try assets.cspHashOf(testing.allocator, "quotedSingleEq()");
        defer testing.allocator.free(h2);
        try testing.expectEqual(@as(usize, 2), hashes.len);
        try testing.expect(containsHash(hashes, h1));
        try testing.expect(containsHash(hashes, h2));
    }
}

test "M3: inlineCspHashes breaks on unclosed script/style/plaintext and skips RCDATA/RAWTEXT elements" {
    // 1. Unclosed `<script src="...">` never falls through to inner or following tags.
    {
        const h_src_nested = try assets.inlineCspHashes(testing.allocator, "<script src=\"app.js\"><script>evil()</script>");
        defer freeHashes(h_src_nested);
        try testing.expectEqual(@as(usize, 0), h_src_nested.len);

        const h_src_unclosed = try assets.inlineCspHashes(testing.allocator, "<script src=\"app.js\"><style>evil{}</style>");
        defer freeHashes(h_src_unclosed);
        try testing.expectEqual(@as(usize, 0), h_src_unclosed.len);
    }

    // 2. Unclosed `<style>` breaks to EOF without hashing subsequent tags.
    {
        const hashes = try assets.inlineCspHashes(testing.allocator, "<style>body{color:red}<script>evil()</script>");
        defer freeHashes(hashes);
        try testing.expectEqual(@as(usize, 0), hashes.len);
    }

    // 3. `<plaintext>` consumes everything to EOF.
    {
        const hashes = try assets.inlineCspHashes(testing.allocator, "<script>before()</script><plaintext><script>evil()</script><style>evil{}</style>");
        defer freeHashes(hashes);
        const h = try assets.cspHashOf(testing.allocator, "before()");
        defer testing.allocator.free(h);
        try testing.expectEqual(@as(usize, 1), hashes.len);
        try testing.expect(containsHash(hashes, h));
    }

    // 4. All RCDATA/RAWTEXT elements skip inner `<script>` / `<style>`, resume after closing tag, and break if unclosed.
    const raw_tags = [_][]const u8{
        "textarea",
        "title",
        "xmp",
        "iframe",
        "noembed",
        "noframes",
        "noscript",
    };
    for (raw_tags) |tag| {
        const closed_html = try std.fmt.allocPrint(
            testing.allocator,
            "<{s} data-x=\"a > b\"><script>poison()</script><style>p{{}}</style></{s}><script>after()</script>",
            .{ tag, tag },
        );
        defer testing.allocator.free(closed_html);

        const closed_hashes = try assets.inlineCspHashes(testing.allocator, closed_html);
        defer freeHashes(closed_hashes);
        const h_after = try assets.cspHashOf(testing.allocator, "after()");
        defer testing.allocator.free(h_after);
        try testing.expectEqual(@as(usize, 1), closed_hashes.len);
        try testing.expect(containsHash(closed_hashes, h_after));

        const unclosed_html = try std.fmt.allocPrint(
            testing.allocator,
            "<{s}><script>poison()</script>",
            .{tag},
        );
        defer testing.allocator.free(unclosed_html);
        const unclosed_hashes = try assets.inlineCspHashes(testing.allocator, unclosed_html);
        defer freeHashes(unclosed_hashes);
        try testing.expectEqual(@as(usize, 0), unclosed_hashes.len);
    }
}
