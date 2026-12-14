//! Outbound Isomorphic SSG Exporter (`src/ssg/exporter.zig`).
//!
//! Produces a completely self-contained static directory (`dist/`) ready for zero-server deployment
//! to GitHub Pages (including repository subpaths!), Cloudflare Pages, Netlify, Vercel, or itch.io:
//!
//! 1. **Depth-aware relative URLs**: Injects `<head>` bootstrap scripts with relative `wasmUrl`
//!    (`"./_zts/app.wasm"`, `"../_zts/app.wasm"`, `"../../_zts/app.wasm"`) and `assetBaseUrl` so
//!    nested routes work identically whether hosted at `/` or `/my-repo-subpath/`.
//! 2. **Build-time Route Pre-rendering**: Renders custom `PrerenderRoute` definitions into clean
//!    directory indices (`dist/<route>/index.html`) with HTML-escaped `<title>`, OpenGraph `<meta>`,
//!    XSS-safe `<script id="__ZTS_SSG_DATA__" type="application/json">`, and static HTML fragments.
//! 3. **Scoped Asset Bundling**: Copies only files matching `asset_scope_globs` from `asset_source_dir`
//!    into `dist/_zts/assets/...`, preventing accidental leakage of secrets or unapproved files.
//! 4. **Static Hosting Metadata**: Emits `.nojekyll`, `_headers` (`application/wasm`, CSP, optional
//!    COOP/COEP isolation headers), and SPA `404.html` fallback automatically.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const foundation = @import("zts_foundation");
const web = @import("zts_web");
const wasm = @import("zts_wasm");
const manifest_gen = @import("manifest_gen.zig");

const glob = foundation.glob;
const html_escape = foundation.html_escape;

/// One page to render at build time. `route` is the URL the page will be served at; every other
/// field is optional and only affects that page.
pub const PrerenderRoute = struct {
    /// Clean URL route (e.g. `"/"`, `"/about"`, `"/chapters/prologue"`).
    route: []const u8,
    /// Optional template route inside `assets` (defaults to the route itself with SPA fallback).
    template_route: ?[]const u8 = null,
    /// Optional page `<title>` & `og:title` (HTML-escaped).
    title: ?[]const u8 = null,
    /// Optional `<meta name="description">` & `og:description` (HTML-escaped).
    description: ?[]const u8 = null,
    /// Optional precomputed JSON payload written into `<script id="__ZTS_SSG_DATA__" type="application/json">`
    /// with full `<`, `>`, `&`, U+2028/2029 escaping to block `</script>` injection!
    initial_json: ?[]const u8 = null,
    /// Optional static pre-rendered HTML injected into `<div id="app"></div>` (or before `</body>`).
    body_html: ?[]const u8 = null,
};

/// Inputs for `exportStaticSite()` — the `dist/` half of the 3-artifact story (desktop binary,
/// Live Preview server, static site). Build it once in `build.zig` and let CI publish the output.
pub const ExportOptions = struct {
    /// Embedded or scanned frontend asset set (`zts_web.Assets`).
    assets: web.Assets,
    /// Window label surfaced to `@tauri-apps/api`.
    window_label: []const u8 = "main",
    /// Optional compiled `wasm32-freestanding` binary written to `dist/_zts/app.wasm`.
    wasm_bytes: ?[]const u8 = null,
    /// Additional dynamic or static routes to pre-render at build time.
    prerender_routes: []const PrerenderRoute = &.{},
    /// Optional external asset directory whose glob-matching files are copied into `dist/_zts/assets/`.
    asset_source_dir: ?Io.Dir = null,
    /// Allowed glob patterns when copying from `asset_source_dir` (e.g. `&.{ "audio/**", "images/**" }`).
    asset_scope_globs: []const []const u8 = &.{},
    /// Emit `404.html` client-side router fallback (used automatically by GitHub Pages & Cloudflare Pages).
    emit_spa_404: bool = true,
    /// Emit `.nojekyll` so GitHub Pages serves `_zts/`, `_astro/`, and `_next/` directories!
    emit_nojekyll: bool = true,
    /// Emit `_headers` for Cloudflare Pages / Netlify (`Content-Type: application/wasm`, CSP, etc.).
    emit_headers_file: bool = true,
    /// Emit `Cross-Origin-Opener-Policy` + `Cross-Origin-Embedder-Policy` in `_headers`.
    cross_origin_isolated: bool = false,
};

/// What `exportStaticSite()` actually wrote. Returned so `build.zig` (and CI) can assert on it
/// instead of trusting a silent success.
pub const ExportReport = struct {
    /// HTML documents written (`index.html` per route).
    html_pages_written: usize = 0,
    /// Non-HTML files copied through unchanged.
    static_files_written: usize = 0,
    /// Assets that came from the frontend bundle.
    bundled_assets_written: usize = 0,
    /// Assets left out because the route was outside the configured scope.
    skipped_out_of_scope_assets: usize = 0,
    /// Total size of the `.wasm` payloads written.
    wasm_bytes_written: usize = 0,
};

/// Computes the relative path prefix from `out_sub_path` (e.g. `"chapters/prologue/index.html"`)
/// back to the root of `dist/` (`"../../"`, or `"./"` for a top-level `"index.html"`).
pub fn relativeRootPrefixAlloc(allocator: Allocator, out_sub_path: []const u8) Allocator.Error![]u8 {
    var depth: usize = 0;
    for (out_sub_path) |ch| {
        if (ch == '/') depth += 1;
    }
    if (depth == 0) return allocator.dupe(u8, "./");
    const out = try allocator.alloc(u8, depth * 3);
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        @memcpy(out[i * 3 .. i * 3 + 3], "../");
    }
    return out;
}

/// Converts a clean route (`"/"`, `"/about"`, `"/about/"`, `"/feed.html"`) into a relative output file path inside `dist/`.
/// Rejects `..`, `.`, `\`, `:`, NUL, DEL, ASCII control chars, empty segments, and `//` prefixes.
pub fn routeToOutputSubPathAlloc(allocator: Allocator, raw_route: []const u8) (Allocator.Error || error{InvalidPath})![]u8 {
    for (raw_route) |b| {
        if (b < 0x20 or b == 0x7f or b == '\\' or b == ':') return error.InvalidPath;
    }
    if (raw_route.len == 0 or std.mem.eql(u8, raw_route, "/")) {
        return allocator.dupe(u8, "index.html");
    }
    var trimmed = if (raw_route[0] == '/') raw_route[1..] else raw_route;
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    try manifest_gen.validateRelativeAssetPath(trimmed);
    if (std.ascii.endsWithIgnoreCase(trimmed, ".html") or std.ascii.endsWithIgnoreCase(trimmed, ".htm")) {
        return allocator.dupe(u8, trimmed);
    }
    return std.fmt.allocPrint(allocator, "{s}/index.html", .{trimmed});
}

/// Case-insensitive ASCII substring search (Zig 0.17 `std.ascii` ships no `indexOfIgnoreCase`).
fn indexOfAsciiIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Escapes raw JSON text so it can never terminate its surrounding `<script>` element.
fn writeHtmlSafeJsonRaw(writer: *std.Io.Writer, raw_json: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < raw_json.len) : (i += 1) {
        const b = raw_json[i];
        switch (b) {
            '<' => try writer.writeAll("\\u003c"),
            '>' => try writer.writeAll("\\u003e"),
            '&' => try writer.writeAll("\\u0026"),
            0xE2 => {
                if (i + 2 < raw_json.len and raw_json[i + 1] == 0x80 and (raw_json[i + 2] == 0xA8 or raw_json[i + 2] == 0xA9)) {
                    if (raw_json[i + 2] == 0xA8) try writer.writeAll("\\u2028") else try writer.writeAll("\\u2029");
                    i += 2;
                } else {
                    try writer.writeByte(b);
                }
            },
            else => try writer.writeByte(b),
        }
    }
}

fn writeHeadSnippet(
    w: *std.Io.Writer,
    window_label: []const u8,
    wasm_url: []const u8,
    asset_base: []const u8,
    bootstrap_url: ?[]const u8,
    route_meta: ?PrerenderRoute,
) std.Io.Writer.Error!void {
    if (route_meta) |rm| {
        if (rm.title) |t| {
            try w.writeAll("<meta property=\"og:title\" content=\"");
            try html_escape.writeHtmlText(w, t);
            try w.writeAll("\">");
        }
        if (rm.description) |desc| {
            try w.writeAll("<meta name=\"description\" content=\"");
            try html_escape.writeHtmlText(w, desc);
            try w.writeAll("\"><meta property=\"og:description\" content=\"");
            try html_escape.writeHtmlText(w, desc);
            try w.writeAll("\">");
        }
        if (rm.initial_json) |json| {
            try w.writeAll("<script id=\"__ZTS_SSG_DATA__\" type=\"application/json\">");
            try writeHtmlSafeJsonRaw(w, json);
            try w.writeAll("</script>");
        }
    }

    if (bootstrap_url) |url| {
        try wasm.js_bootstrap.writeExternalHtmlTags(w, .{
            .label = window_label,
            .wasm_url = wasm_url,
            .asset_base_url = asset_base,
        }, url);
    } else {
        // `404.html` can be served at any unknown nested URL depth on GitHub/Cloudflare Pages,
        // so it keeps an inline bootstrap instead of a relative `<script src="./_zts/bootstrap.js">`.
        try wasm.js_bootstrap.writeInlineHtmlTag(w, .{
            .label = window_label,
            .wasm_url = wasm_url,
            .asset_base_url = asset_base,
        });
    }
}

fn writeHtmlHeadSnippet(
    allocator: Allocator,
    out_sub_path: []const u8,
    window_label: []const u8,
    route_meta: ?PrerenderRoute,
) Allocator.Error![]u8 {
    const prefix = try relativeRootPrefixAlloc(allocator, out_sub_path);
    defer allocator.free(prefix);

    const wasm_url = try std.fmt.allocPrint(allocator, "{s}_zts/app.wasm", .{prefix});
    defer allocator.free(wasm_url);
    const asset_base = try std.fmt.allocPrint(allocator, "{s}_zts/assets/", .{prefix});
    defer allocator.free(asset_base);
    const use_inline = std.mem.eql(u8, out_sub_path, "404.html");
    const bootstrap_url: ?[]const u8 = if (use_inline)
        null
    else
        try std.fmt.allocPrint(allocator, "{s}_zts/bootstrap.js", .{prefix});
    defer if (bootstrap_url) |url| allocator.free(url);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;

    writeHeadSnippet(w, window_label, wasm_url, asset_base, bootstrap_url, route_meta) catch return error.OutOfMemory;

    return aw.toOwnedSlice();
}

fn transformHtmlPageAlloc(
    allocator: Allocator,
    raw_html: []const u8,
    out_sub_path: []const u8,
    window_label: []const u8,
    route_meta: ?PrerenderRoute,
) Allocator.Error![]u8 {
    var working = try allocator.dupe(u8, raw_html);
    errdefer allocator.free(working);

    // 1. Replace or insert `<title>...</title>` when a pre-render title is requested.
    if (route_meta) |rm| {
        if (rm.title) |new_title| {
            var title_aw: std.Io.Writer.Allocating = .init(allocator);
            defer title_aw.deinit();
            title_aw.writer.writeAll("<title>") catch return error.OutOfMemory;
            html_escape.writeHtmlText(&title_aw.writer, new_title) catch return error.OutOfMemory;
            title_aw.writer.writeAll("</title>") catch return error.OutOfMemory;

            if (indexOfAsciiIgnoreCase(working, "<title>")) |t_start| {
                if (indexOfAsciiIgnoreCase(working[t_start..], "</title>")) |rel_end| {
                    const t_end = t_start + rel_end + "</title>".len;
                    const replaced = try std.mem.concat(allocator, u8, &.{
                        working[0..t_start],
                        title_aw.written(),
                        working[t_end..],
                    });
                    allocator.free(working);
                    working = replaced;
                }
            }
        }

        // 2. Inject pre-rendered HTML fragment into `<div id="app"></div>` or before `</body>`.
        if (rm.body_html) |fragment| {
            const marker = "<div id=\"app\"></div>";
            if (std.mem.indexOf(u8, working, marker)) |pos| {
                const injected = try std.fmt.allocPrint(allocator, "{s}<div id=\"app\">{s}</div>{s}", .{
                    working[0..pos],
                    fragment,
                    working[pos + marker.len ..],
                });
                allocator.free(working);
                working = injected;
            } else if (indexOfAsciiIgnoreCase(working, "</body>")) |b_end| {
                const injected = try std.mem.concat(allocator, u8, &.{ working[0..b_end], fragment, working[b_end..] });
                allocator.free(working);
                working = injected;
            }
        }
    }

    // 3. Inject the bootstrap snippet right after `<head>` (comment / BOM / DOCTYPE aware).
    const snippet = try writeHtmlHeadSnippet(allocator, out_sub_path, window_label, route_meta);
    defer allocator.free(snippet);

    const out = try html_escape.injectIntoHead(allocator, working, snippet);
    allocator.free(working);
    return out;
}

fn writeDistFile(io: Io, dist_dir: Io.Dir, sub_path: []const u8, data: []const u8) !void {
    try manifest_gen.writeFileNoSymlinks(io, dist_dir, sub_path, data);
}

fn copyAssetFileNoSymlink(
    io: Io,
    src_dir: Io.Dir,
    src_norm_path: []const u8,
    dist_dir: Io.Dir,
    dest_sub_path: []const u8,
) !void {
    const src_file = try manifest_gen.openRegularFileNoSymlink(io, src_dir, src_norm_path);
    defer src_file.close(io);

    // Always create a fresh writable target file (never inherit read-only `0444` from source).
    const dest_file = try manifest_gen.createWritableFileNoSymlink(io, dist_dir, dest_sub_path);
    defer dest_file.close(io);

    var buf: [8192]u8 = undefined;
    var bufs = [_][]u8{&buf};
    while (true) {
        const n = src_file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n > 0) try dest_file.writeStreamingAll(io, buf[0..n]);
    }
}

fn matchesAnyScope(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |pattern| {
        if (glob.match(pattern, path)) return true;
    }
    return false;
}

/// Exports a complete serverless static site into `dist_dir`.
pub fn exportStaticSite(
    allocator: Allocator,
    io: Io,
    dist_dir: Io.Dir,
    opts: ExportOptions,
) !ExportReport {
    var report: ExportReport = .{};

    // Output paths written by explicit pre-renders win over bulk asset copying.
    var rendered_set: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var kit = rendered_set.keyIterator();
        while (kit.next()) |k| allocator.free(k.*);
        rendered_set.deinit(allocator);
    }

    // 1. Pre-render explicitly declared routes first.
    for (opts.prerender_routes) |pr| {
        const out_rel = try routeToOutputSubPathAlloc(allocator, pr.route);
        errdefer allocator.free(out_rel);

        const lookup_route = pr.template_route orelse pr.route;
        var resolved = try opts.assets.resolve(allocator, lookup_route, .{ .spa_fallback = true });
        defer resolved.deinit();

        const raw_html = if (resolved.status == .ok)
            resolved.body.slice()
        else
            "<!doctype html><html><head><title>Z-Ts App</title></head><body><div id=\"app\"></div></body></html>";

        const final_html = try transformHtmlPageAlloc(allocator, raw_html, out_rel, opts.window_label, pr);
        defer allocator.free(final_html);

        try writeDistFile(io, dist_dir, out_rel, final_html);
        if (rendered_set.contains(out_rel)) {
            allocator.free(out_rel);
        } else {
            try rendered_set.put(allocator, out_rel, {});
        }
        report.html_pages_written += 1;
    }

    // 2. Emit every remaining embedded/hosted frontend entry.
    for (opts.assets.entries) |entry| {
        const trimmed = if (entry.path.len > 0 and entry.path[0] == '/') entry.path[1..] else entry.path;
        if (trimmed.len == 0) continue;
        try manifest_gen.validateRelativeAssetPath(trimmed);
        if (rendered_set.contains(trimmed)) continue;

        const is_html = std.ascii.endsWithIgnoreCase(trimmed, ".html") or
            std.ascii.endsWithIgnoreCase(trimmed, ".htm");
        if (is_html) {
            const final_html = try transformHtmlPageAlloc(allocator, entry.bytes, trimmed, opts.window_label, null);
            defer allocator.free(final_html);
            try writeDistFile(io, dist_dir, trimmed, final_html);
            report.html_pages_written += 1;
        } else {
            try writeDistFile(io, dist_dir, trimmed, entry.bytes);
            report.static_files_written += 1;
        }
    }

    // 3. Emit `404.html` SPA fallback (GitHub Pages / Cloudflare Pages auto-serve it for unknown paths).
    if (opts.emit_spa_404 and !rendered_set.contains("404.html")) {
        var root_res = try opts.assets.resolve(allocator, "/index.html", .{ .spa_fallback = false });
        defer root_res.deinit();
        if (root_res.status == .ok) {
            const html_404 = try transformHtmlPageAlloc(allocator, root_res.body.slice(), "404.html", opts.window_label, null);
            defer allocator.free(html_404);
            try writeDistFile(io, dist_dir, "404.html", html_404);
            report.html_pages_written += 1;
        }
    }

    // 4. Write the shared runtime bootstrap (`_zts/bootstrap.js`) and compiled Wasm binary (`_zts/app.wasm`).
    if (report.html_pages_written > 0) {
        var boot_aw: std.Io.Writer.Allocating = .init(allocator);
        defer boot_aw.deinit();
        wasm.js_bootstrap.writeSharedRuntimeScript(&boot_aw.writer) catch return error.OutOfMemory;
        try writeDistFile(io, dist_dir, "_zts/bootstrap.js", boot_aw.written());
    }

    if (opts.wasm_bytes) |wasm_bin| {
        try writeDistFile(io, dist_dir, "_zts/app.wasm", wasm_bin);
        report.wasm_bytes_written = wasm_bin.len;
    }

    // 5. Copy glob-scoped runtime assets, strictly rejecting symlinks and out-of-scope files!
    if (opts.asset_source_dir) |src_dir| {
        var walker = try src_dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            if (entry.kind == .sym_link) return error.SymlinkNotAllowed;
            if (entry.kind != .file) continue;

            const norm = try manifest_gen.walkedRelativePathAlloc(allocator, entry.path);
            defer allocator.free(norm);

            if (!matchesAnyScope(opts.asset_scope_globs, norm)) {
                report.skipped_out_of_scope_assets += 1;
                continue;
            }

            const dest_path = try std.fmt.allocPrint(allocator, "_zts/assets/{s}", .{norm});
            defer allocator.free(dest_path);

            try copyAssetFileNoSymlink(io, src_dir, norm, dist_dir, dest_path);
            report.bundled_assets_written += 1;
        }
    }

    // 6. Emit static-host metadata files.
    if (opts.emit_nojekyll) {
        try writeDistFile(io, dist_dir, ".nojekyll", "");
    }

    if (opts.emit_headers_file) {
        var hdr_aw: std.Io.Writer.Allocating = .init(allocator);
        defer hdr_aw.deinit();
        try hdr_aw.writer.writeAll(
            \\/_zts/*.wasm
            \\  Content-Type: application/wasm
            \\  Cache-Control: public, max-age=31536000, immutable
            \\
        );
        if (opts.cross_origin_isolated) {
            try hdr_aw.writer.writeAll(
                \\/*
                \\  Cross-Origin-Opener-Policy: same-origin
                \\  Cross-Origin-Embedder-Policy: require-corp
                \\
            );
        }
        try writeDistFile(io, dist_dir, "_headers", hdr_aw.written());
    }

    return report;
}

test "relativeRootPrefixAlloc computes depth-aware prefixes" {
    const a = try relativeRootPrefixAlloc(testing.allocator, "index.html");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("./", a);

    const b = try relativeRootPrefixAlloc(testing.allocator, "chapters/prologue/index.html");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("../../", b);
}

test "exportStaticSite computes subpath-safe Wasm URLs, pre-renders routes safely, and filters out-of-scope assets" {
    var asset_src = testing.tmpDir(.{});
    defer asset_src.cleanup();
    var dist_out = testing.tmpDir(.{});
    defer dist_out.cleanup();

    try asset_src.dir.createDirPath(testing.io, "audio");
    try asset_src.dir.createDirPath(testing.io, "secret");
    try asset_src.dir.writeFile(testing.io, .{ .sub_path = "audio/bgm.ogg", .data = "OGG_BYTES" });
    try asset_src.dir.writeFile(testing.io, .{ .sub_path = "secret/key.pem", .data = "PRIVATE_KEY" });

    const site_assets: web.Assets = .{
        .entries = &.{
            .{ .path = "/index.html", .bytes = "<!doctype html><html><head><title>Default</title></head><body><div id=\"app\"></div></body></html>" },
            .{ .path = "/app.js", .bytes = "console.log('ready');" },
        },
    };

    const asset_dir = try asset_src.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer asset_dir.close(testing.io);

    const report = try exportStaticSite(testing.allocator, testing.io, dist_out.dir, .{
        .assets = site_assets,
        .wasm_bytes = "\x00asm\x01\x00\x00\x00",
        .prerender_routes = &.{
            .{
                .route = "/chapters/prologue",
                .title = "Prologue <Chapter 1>",
                .description = "Opening scene",
                .initial_json = "{\"xss\":\"</script><script>alert(1)\"}",
                .body_html = "<article>Pre-rendered Prologue</article>",
            },
        },
        .asset_source_dir = asset_dir,
        .asset_scope_globs = &.{"audio/**"},
    });

    try testing.expectEqual(@as(usize, 3), report.html_pages_written); // nested route + `/index.html` + `404.html`
    try testing.expectEqual(@as(usize, 1), report.static_files_written); // `/app.js`
    try testing.expectEqual(@as(usize, 1), report.bundled_assets_written); // `audio/bgm.ogg`
    try testing.expectEqual(@as(usize, 1), report.skipped_out_of_scope_assets); // `secret/key.pem` blocked!

    // Shared runtime script `_zts/bootstrap.js` must be emitted once.
    const shared_bootstrap = try dist_out.dir.readFileAlloc(testing.io, "_zts/bootstrap.js", testing.allocator, .unlimited);
    defer testing.allocator.free(shared_bootstrap);
    try testing.expect(std.mem.indexOf(u8, shared_bootstrap, "function ensureWasm(") != null);

    // Root `/index.html` must reference `./_zts/app.wasm` and `./_zts/bootstrap.js`, without inline runtime JS.
    const root_html = try dist_out.dir.readFileAlloc(testing.io, "index.html", testing.allocator, .unlimited);
    defer testing.allocator.free(root_html);
    try testing.expect(std.mem.indexOf(u8, root_html, "\"./_zts/app.wasm\"") != null);
    try testing.expect(std.mem.indexOf(u8, root_html, "src=\"./_zts/bootstrap.js\"") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, root_html, "function ensureWasm("));

    // Depth-2 `/chapters/prologue/index.html` must reference `../../_zts/app.wasm`, `../../_zts/bootstrap.js`, AND escape `</script>`!
    const nested_html = try dist_out.dir.readFileAlloc(testing.io, "chapters/prologue/index.html", testing.allocator, .unlimited);
    defer testing.allocator.free(nested_html);
    try testing.expect(std.mem.indexOf(u8, nested_html, "\"../../_zts/app.wasm\"") != null);
    try testing.expect(std.mem.indexOf(u8, nested_html, "src=\"../../_zts/bootstrap.js\"") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, nested_html, "function ensureWasm("));
    try testing.expect(std.mem.indexOf(u8, nested_html, "<title>Prologue &lt;Chapter 1&gt;</title>") != null);
    try testing.expect(std.mem.indexOf(u8, nested_html, "<div id=\"app\"><article>Pre-rendered Prologue</article></div>") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, nested_html, "<script>alert(1)"));

    // `404.html` must keep inline bootstrap (`writeInlineHtmlTag`) so nested unknown paths still boot.
    const html_404 = try dist_out.dir.readFileAlloc(testing.io, "404.html", testing.allocator, .unlimited);
    defer testing.allocator.free(html_404);
    try testing.expect(std.mem.indexOf(u8, html_404, "function ensureWasm(") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, html_404, "src=\"./_zts/bootstrap.js\""));

    // `.nojekyll` and `_headers` must exist, scoped asset must match byte-for-byte, and `_zts/assets/secret/key.pem` MUST NOT exist!
    try dist_out.dir.access(testing.io, ".nojekyll", .{});
    try dist_out.dir.access(testing.io, "_headers", .{});
    const bgm_bytes = try dist_out.dir.readFileAlloc(testing.io, "_zts/assets/audio/bgm.ogg", testing.allocator, .unlimited);
    defer testing.allocator.free(bgm_bytes);
    try testing.expectEqualStrings("OGG_BYTES", bgm_bytes);
    try testing.expectError(error.FileNotFound, dist_out.dir.access(testing.io, "_zts/assets/secret/key.pem", .{}));
}

test "Item #11: routeToOutputSubPathAlloc and exportStaticSite reject traversal, dot segments, backslash, colon, NUL and control chars" {
    const ok_root = try routeToOutputSubPathAlloc(testing.allocator, "/");
    defer testing.allocator.free(ok_root);
    try testing.expectEqualStrings("index.html", ok_root);

    const ok_well_known = try routeToOutputSubPathAlloc(testing.allocator, "/.well-known/security.txt");
    defer testing.allocator.free(ok_well_known);
    try testing.expectEqualStrings(".well-known/security.txt/index.html", ok_well_known);

    const bad_routes = [_][]const u8{
        "//",
        "//etc/passwd",
        "/../secret",
        "../secret",
        "/a/../b",
        ".",
        "/.",
        "/./about",
        "/a/./b",
        "/a//b",
        "/a\\b",
        "\\abs",
        "C:/foo",
        "/a:b",
        "/a\x00b",
        "/a\nb",
        "/a\x7fb",
    };
    for (bad_routes) |bad| {
        try testing.expectError(error.InvalidPath, routeToOutputSubPathAlloc(testing.allocator, bad));
    }

    const bad_entries = [_][]const u8{
        "//etc/passwd",
        "/../escape.txt",
        "../escape.txt",
        "/./dot.txt",
        "/a/./b.txt",
        "/a\\b.txt",
        "/C:drive.txt",
        "/a:ads.txt",
        "/a\x00b.txt",
        "/a\x7fb.txt",
        "/dir/",
    };
    for (bad_entries) |bad_entry| {
        var dist_out = testing.tmpDir(.{});
        defer dist_out.cleanup();
        const entries = [_]web.StaticAsset{.{ .path = bad_entry, .bytes = "evil" }};
        try testing.expectError(error.InvalidPath, exportStaticSite(testing.allocator, testing.io, dist_out.dir, .{
            .assets = .{ .entries = &entries },
            .emit_spa_404 = false,
            .emit_nojekyll = false,
            .emit_headers_file = false,
        }));
    }
}

test "Item #11: exportStaticSite refuses symlinks in dist_dir and asset_source_dir" {
    var outside_tmp = testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    try outside_tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "OUTSIDE_SECRET" });

    var outside_file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_file_len = try outside_tmp.dir.realPathFile(testing.io, "secret.txt", &outside_file_buf);
    const outside_file = outside_file_buf[0..outside_file_len];

    var outside_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_dir_len = try outside_tmp.dir.realPath(testing.io, &outside_dir_buf);
    const outside_dir = outside_dir_buf[0..outside_dir_len];

    const base_assets: web.Assets = .{
        .entries = &.{.{ .path = "/index.html", .bytes = "<html><head></head><body>ok</body></html>" }},
    };

    // 1. Intermediate symlink directory in `dist_dir` (`chapters -> outside_dir`).
    {
        var dist_out = testing.tmpDir(.{});
        defer dist_out.cleanup();
        dist_out.dir.symLink(testing.io, outside_dir, "chapters", .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        try testing.expectError(error.SymlinkNotAllowed, exportStaticSite(testing.allocator, testing.io, dist_out.dir, .{
            .assets = base_assets,
            .prerender_routes = &.{.{ .route = "/chapters/prologue" }},
            .emit_spa_404 = false,
            .emit_nojekyll = false,
            .emit_headers_file = false,
        }));
    }

    // 2. Target symlink file in `dist_dir` (`index.html -> outside_file`).
    {
        var dist_out = testing.tmpDir(.{});
        defer dist_out.cleanup();
        dist_out.dir.symLink(testing.io, outside_file, "index.html", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        try testing.expectError(error.SymlinkNotAllowed, exportStaticSite(testing.allocator, testing.io, dist_out.dir, .{
            .assets = base_assets,
            .emit_spa_404 = false,
            .emit_nojekyll = false,
            .emit_headers_file = false,
        }));
        const untouched = try outside_tmp.dir.readFileAlloc(testing.io, "secret.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(untouched);
        try testing.expectEqualStrings("OUTSIDE_SECRET", untouched);
    }

    // 3. Symlinked asset file in `asset_source_dir` (`audio/leak.ogg -> outside_file`).
    {
        var asset_src = testing.tmpDir(.{});
        defer asset_src.cleanup();
        var dist_out = testing.tmpDir(.{});
        defer dist_out.cleanup();
        try asset_src.dir.createDirPath(testing.io, "audio");
        asset_src.dir.symLink(testing.io, outside_file, "audio/leak.ogg", .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        const src_dir = try asset_src.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer src_dir.close(testing.io);
        try testing.expectError(error.SymlinkNotAllowed, exportStaticSite(testing.allocator, testing.io, dist_out.dir, .{
            .assets = base_assets,
            .asset_source_dir = src_dir,
            .asset_scope_globs = &.{"audio/**"},
            .emit_spa_404 = false,
            .emit_nojekyll = false,
            .emit_headers_file = false,
        }));
    }

    // 4. Symlinked directory in `asset_source_dir` (`audio -> outside_dir`).
    {
        var asset_src = testing.tmpDir(.{});
        defer asset_src.cleanup();
        var dist_out = testing.tmpDir(.{});
        defer dist_out.cleanup();
        asset_src.dir.symLink(testing.io, outside_dir, "audio", .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
        const src_dir = try asset_src.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer src_dir.close(testing.io);
        try testing.expectError(error.SymlinkNotAllowed, exportStaticSite(testing.allocator, testing.io, dist_out.dir, .{
            .assets = base_assets,
            .asset_source_dir = src_dir,
            .asset_scope_globs = &.{"audio/**"},
            .emit_spa_404 = false,
            .emit_nojekyll = false,
            .emit_headers_file = false,
        }));
    }
}

test "PR #137 Comment #3 & #4: re-exporting read-only source and destination assets succeeds on POSIX and Windows" {
    const H = struct {
        fn setRo(dir: Io.Dir, sub: []const u8) !void {
            const ro_perm: Io.File.Permissions = if (comptime builtin.os.tag == .windows)
                @fromBackingInt(@as(std.os.windows.DWORD, @bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true })))
            else
                .fromMode(0o444);
            const f = try dir.openFile(testing.io, sub, .{ .mode = .read_write });
            defer f.close(testing.io);
            try f.setPermissions(testing.io, ro_perm);
        }
        fn clearRo(dir: Io.Dir, sub: []const u8) void {
            if (comptime builtin.os.tag == .windows) {
                manifest_gen.writeFileNoSymlinks(testing.io, dir, sub, "") catch {};
            } else if (dir.openFile(testing.io, sub, .{ .mode = .read_only })) |f| {
                defer f.close(testing.io);
                f.setPermissions(testing.io, .fromMode(0o644)) catch {};
            } else |_| {}
        }
        fn expectRo(dir: Io.Dir, sub: []const u8, want_ro: bool) !void {
            if (comptime builtin.os.tag == .windows) {
                const windows = std.os.windows;
                const f = try dir.openFile(testing.io, sub, .{ .mode = .read_only, .follow_symlinks = false });
                defer f.close(testing.io);
                var iosb: windows.IO_STATUS_BLOCK = undefined;
                var info: windows.FILE.BASIC_INFORMATION = undefined;
                const rc = windows.ntdll.NtQueryInformationFile(
                    f.handle,
                    &iosb,
                    &info,
                    @sizeOf(windows.FILE.BASIC_INFORMATION),
                    .Basic,
                );
                try testing.expect(rc == .SUCCESS);
                try testing.expectEqual(want_ro, info.FileAttributes.READONLY);
            } else if (comptime @hasDecl(Io.File.Permissions, "readOnly")) {
                const st = try dir.statFile(testing.io, sub, .{ .follow_symlinks = false });
                try testing.expectEqual(want_ro, st.permissions.readOnly());
            }
        }
    };

    var asset_src = testing.tmpDir(.{});
    defer asset_src.cleanup();
    var dist_out = testing.tmpDir(.{});
    defer dist_out.cleanup();

    try asset_src.dir.createDirPath(testing.io, "audio");
    try asset_src.dir.writeFile(testing.io, .{ .sub_path = "audio/ro.ogg", .data = "READONLY_ASSET_BYTES" });
    try H.setRo(asset_src.dir, "audio/ro.ogg");
    defer H.clearRo(asset_src.dir, "audio/ro.ogg");

    const site_assets: web.Assets = .{
        .entries = &.{.{ .path = "/index.html", .bytes = "<html><head></head><body>ok</body></html>" }},
    };
    const asset_dir = try asset_src.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer asset_dir.close(testing.io);

    const export_opts: ExportOptions = .{
        .assets = site_assets,
        .asset_source_dir = asset_dir,
        .asset_scope_globs = &.{"audio/**"},
    };

    const first = try exportStaticSite(testing.allocator, testing.io, dist_out.dir, export_opts);
    try testing.expectEqual(@as(usize, 1), first.bundled_assets_written);

    const dest_rel = "_zts/assets/audio/ro.ogg";
    try H.expectRo(dist_out.dir, dest_rel, false);
    try H.setRo(dist_out.dir, dest_rel);
    defer H.clearRo(dist_out.dir, dest_rel);
    try H.expectRo(dist_out.dir, dest_rel, true);

    const second = try exportStaticSite(testing.allocator, testing.io, dist_out.dir, export_opts);
    try testing.expectEqual(@as(usize, 1), second.bundled_assets_written);
    try H.expectRo(dist_out.dir, dest_rel, false);

    const copied = try dist_out.dir.readFileAlloc(testing.io, dest_rel, testing.allocator, .unlimited);
    defer testing.allocator.free(copied);
    try testing.expectEqualStrings("READONLY_ASSET_BYTES", copied);
}
