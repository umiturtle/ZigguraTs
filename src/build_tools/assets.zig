//! Pure (std-only) helpers shared by the `M5-01` build tools.
//!
//! Everything here is deliberately free of `std.Build` and of every `zts_*` module, so it can be
//! unit-tested by `./zigw quick-test` on Linux while the build-script glue in `mod.zig` stays a
//! thin wrapper. Three concerns live here:
//!
//! * **gzip precompression** — each asset gets a deterministic `.gz` twin (fixed header, no mtime),
//!   so two builds of the same `dist/` produce byte-identical output.
//! * **CSP hashes** — inline `<script>` / `<style>` bodies become `sha256-<base64>` entries, which
//!   is what `tauri-codegen` feeds into the `Content-Security-Policy` header.
//! * **manifest rendering** — a deterministic `assets_manifest.zig` (sorted by path) exposing the
//!   `zts_web.Assets` the server side already consumes, plus the gzip twins and CSP hashes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const testing = std.testing;

/// Build-time asset embedding options.
pub const Options = struct {
    /// Emit a gzip twin for every compressible asset.
    gzip: bool = true,
    /// Extract `sha256-…` hashes from inline `<script>` / `<style>` bodies.
    csp: bool = true,
    /// `std.compress.flate` tuning (`Options.default` = level 6).
    level: flate.Compress.Options = .default,
};

/// Single asset input file to stage into the generated manifest.
pub const Input = struct {
    /// POSIX path relative to the frontend build directory (`"assets/app.js"`).
    path: []const u8,
    /// Raw file contents.
    bytes: []const u8,
};

/// Generated gzip twins, CSP hashes, and rendered `assets_manifest.zig` source.
pub const Output = struct {
    /// Index-aligned with the input list; `null` when gzip was disabled or skipped.
    gzip: []?[]u8,
    /// `sha256-<base64>` per inline script/style, sorted and de-duplicated.
    csp_hashes: [][]u8,
    /// The rendered `assets_manifest.zig`.
    manifest: []u8,

    /// Releases all buffers owned by `Output`.
    pub fn deinit(self: *Output, allocator: Allocator) void {
        for (self.gzip) |maybe| if (maybe) |gz| allocator.free(gz);
        allocator.free(self.gzip);
        for (self.csp_hashes) |hash| allocator.free(hash);
        allocator.free(self.csp_hashes);
        allocator.free(self.manifest);
        self.* = undefined;
    }
};

/// gzip-compresses `bytes` with a deterministic header (`MTIME = 0`, `OS = Unix`).
pub fn gzipAlloc(allocator: Allocator, bytes: []const u8, level: flate.Compress.Options) ![]u8 {
    var window: [flate.max_window_len]u8 = undefined;
    // `flate.Compress.init` asserts an output buffer of at least 8 bytes.
    var buffer = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    errdefer buffer.deinit();
    var compress = try flate.Compress.init(&buffer.writer, &window, .gzip, level);
    try compress.writer.writeAll(bytes);
    try compress.finish();
    return try buffer.toOwnedSlice();
}

/// Round-trips `compressed` back into a fresh allocation (used by the tests and by hosts that want
/// to verify a twin before serving it).
pub fn gunzipAlloc(allocator: Allocator, compressed: []const u8) ![]u8 {
    var source: std.Io.Reader = .fixed(compressed);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress = flate.Decompress.init(&source, .gzip, &window);
    return try decompress.reader.allocRemaining(allocator, .unlimited);
}

/// Returns `true` when `path` may benefit from a pre-compressed `.gz` twin.
///
/// HTML (head-injected at serve time) and already-compressed / media / font / binary formats
/// return `false` based on a case-insensitive extension check on the basename after the last `/`.
pub fn shouldGzip(path: []const u8) bool {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const base = if (slash) |idx| path[idx + 1 ..] else path;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return true;
    const ext = base[dot..];
    const skip_exts = [_][]const u8{
        ".html", ".htm",
        ".png",  ".jpg",
        ".jpeg", ".webp",
        ".avif", ".gif",
        ".ico",  ".jxl",
        ".heic", ".heif",
        ".woff", ".woff2",
        ".mp3",  ".mp4",
        ".m4a",  ".m4v",
        ".webm", ".ogg",
        ".oga",  ".ogv",
        ".opus", ".aac",
        ".flac", ".mkv",
        ".mov",  ".avi",
        ".gz",   ".gzip",
        ".br",   ".zst",
        ".zstd", ".zip",
        ".xz",   ".bz2",
        ".7z",   ".rar",
        ".lz4",  ".pdf",
        ".wasm",
    };
    for (skip_exts) |skip| {
        if (std.ascii.eqlIgnoreCase(ext, skip)) return false;
    }
    return true;
}

/// SHA-256 of `bytes`, lowercase hex (64 bytes).
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// `sha256-<base64>` of the body, exactly how a CSP `script-src` / `style-src` hash is written.
pub fn cspHashOf(allocator: Allocator, body: []const u8) Allocator.Error![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    const encoder = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, "sha256-".len + encoder.calcSize(digest.len));
    @memcpy(out[0.."sha256-".len], "sha256-");
    _ = encoder.encode(out["sha256-".len..], &digest);
    return out;
}

/// Path validation errors for asset manifest inputs.
pub const PathError = error{
    InvalidPath,
};

/// Validates a relative POSIX asset path (`"assets/app.js"`), rejecting empty paths, leading/trailing
/// slashes, empty segments, `.` / `..` segments, `\`, `:`, NUL, DEL (`0x7F`), and ASCII control chars.
pub fn validateRelativeAssetPath(path: []const u8) PathError!void {
    if (path.len == 0) return error.InvalidPath;
    if (path[0] == '/' or path[path.len - 1] == '/') return error.InvalidPath;
    for (path) |b| {
        if (b < 0x20 or b == 0x7f or b == '\\' or b == ':') return error.InvalidPath;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return error.InvalidPath;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;
    }
}

fn isHtmlPath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".html") or
        std.ascii.endsWithIgnoreCase(path, ".htm");
}

/// Extracts the `sha256-…` hashes of every **inline** `<script>` / `<style>` in `html`.
///
/// HTML comments (`<!-- ... -->`) are skipped so commented tags cannot poison the CSP whitelist.
/// Tags with `src` (quote-aware, case-insensitive) are skipped; only the element *body* is hashed.
pub fn inlineCspHashes(allocator: Allocator, html: []const u8) Allocator.Error![][]u8 {
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |hash| allocator.free(hash);
        out.deinit(allocator);
    }

    const raw_skip_tags = [_][]const u8{
        "textarea",
        "title",
        "xmp",
        "iframe",
        "noembed",
        "noframes",
        "noscript",
    };

    var cursor: usize = 0;
    outer: while (cursor < html.len) {
        const lt = std.mem.indexOfScalarPos(u8, html, cursor, '<') orelse break;

        if (std.mem.startsWith(u8, html[lt..], "<!--")) {
            cursor = skipHtmlComment(html, lt);
            continue;
        }

        if (matchTagAt(html, lt, "script")) |after_name| {
            const tag_end = findTagEnd(html, after_name) orelse break;
            const attributes = html[after_name..tag_end];
            const content_start = tag_end + 1;
            const close = findClosingTag(html, content_start, "script") orelse break;
            if (!hasAttribute(attributes, "src")) {
                const body = html[content_start..close.start];
                if (body.len > 0) try appendUnique(allocator, &out, try cspHashOf(allocator, body));
            }
            cursor = close.after_tag;
            continue;
        }

        if (matchTagAt(html, lt, "style")) |after_name| {
            const tag_end = findTagEnd(html, after_name) orelse break;
            const content_start = tag_end + 1;
            const close = findClosingTag(html, content_start, "style") orelse break;
            const body = html[content_start..close.start];
            if (body.len > 0) try appendUnique(allocator, &out, try cspHashOf(allocator, body));
            cursor = close.after_tag;
            continue;
        }

        if (matchTagAt(html, lt, "plaintext") != null) break;

        inline for (raw_skip_tags) |raw_tag| {
            if (matchTagAt(html, lt, raw_tag)) |after_name| {
                const tag_end = findTagEnd(html, after_name) orelse break :outer;
                const close = findClosingTag(html, tag_end + 1, raw_tag) orelse break :outer;
                cursor = close.after_tag;
                continue :outer;
            }
        }

        if (isLikelyTagStart(html, lt)) {
            if (findTagEnd(html, lt + 1)) |tag_end| {
                cursor = tag_end + 1;
                continue;
            }
        }
        cursor = lt + 1;
    }

    const slice = try out.toOwnedSlice(allocator);
    std.mem.sort([]u8, slice, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return slice;
}

const CloseTag = struct {
    start: usize,
    after_tag: usize,
};

fn isTagBoundary(ch: u8) bool {
    return std.ascii.isWhitespace(ch) or ch == '>' or ch == '/';
}

fn isLikelyTagStart(html: []const u8, lt: usize) bool {
    if (lt + 1 >= html.len) return false;
    const next = html[lt + 1];
    if (std.ascii.isAlphabetic(next) or next == '!' or next == '?') return true;
    if (next == '/' and lt + 2 < html.len and std.ascii.isAlphabetic(html[lt + 2])) return true;
    return false;
}

fn skipHtmlComment(html: []const u8, lt: usize) usize {
    if (lt + 4 < html.len and html[lt + 4] == '>') return lt + 5;
    if (lt + 5 < html.len and html[lt + 4] == '-' and html[lt + 5] == '>') return lt + 6;
    var i = lt + 4;
    while (i < html.len) : (i += 1) {
        if (std.mem.startsWith(u8, html[i..], "-->")) return i + 3;
        if (std.mem.startsWith(u8, html[i..], "--!>")) return i + 4;
    }
    return html.len;
}

/// If `haystack[lt..]` begins with `<name` (case-insensitive) at a tag boundary, returns the index past `name`.
fn matchTagAt(haystack: []const u8, lt: usize, comptime name: []const u8) ?usize {
    if (lt + 1 + name.len > haystack.len) return null;
    if (haystack[lt] != '<') return null;
    if (!std.ascii.eqlIgnoreCase(haystack[lt + 1 ..][0..name.len], name)) return null;
    const after = lt + 1 + name.len;
    if (after < haystack.len and !isTagBoundary(haystack[after])) return null;
    return after;
}

fn findClosingTag(haystack: []const u8, from: usize, comptime name: []const u8) ?CloseTag {
    var i = from;
    while (i + 2 + name.len <= haystack.len) : (i += 1) {
        if (haystack[i] != '<' or haystack[i + 1] != '/') continue;
        if (!std.ascii.eqlIgnoreCase(haystack[i + 2 ..][0..name.len], name)) continue;
        const after = i + 2 + name.len;
        if (after < haystack.len and !isTagBoundary(haystack[after])) continue;
        const gt = std.mem.indexOfScalarPos(u8, haystack, after, '>') orelse return null;
        return .{ .start = i, .after_tag = gt + 1 };
    }
    return null;
}

/// Index of the `>` that closes the opening tag, ignoring `>` inside HTML5 quoted attributes.
fn findTagEnd(haystack: []const u8, from: usize) ?usize {
    const State = enum {
        in_tag,
        after_eq,
        unquoted_val,
        quoted_single,
        quoted_double,
    };
    var state: State = .in_tag;
    var i = from;
    while (i < haystack.len) : (i += 1) {
        const ch = haystack[i];
        switch (state) {
            .in_tag => switch (ch) {
                '>' => return i,
                '=' => state = .after_eq,
                else => {},
            },
            .after_eq => if (std.ascii.isWhitespace(ch)) {
                continue;
            } else switch (ch) {
                '"' => state = .quoted_double,
                '\'' => state = .quoted_single,
                '>' => return i,
                else => state = .unquoted_val,
            },
            .unquoted_val => if (std.ascii.isWhitespace(ch)) {
                state = .in_tag;
            } else if (ch == '>') {
                return i;
            },
            .quoted_single => if (ch == '\'') {
                state = .in_tag;
            },
            .quoted_double => if (ch == '"') {
                state = .in_tag;
            },
        }
    }
    return null;
}

/// `true` when the attribute list carries `name` as an HTML attribute (`src`, `src=`, `src="…"`),
/// respecting single/double quoted values, unquoted values, and case-insensitive boundaries.
fn hasAttribute(attributes: []const u8, comptime name: []const u8) bool {
    var i: usize = 0;
    while (i < attributes.len) {
        while (i < attributes.len and (std.ascii.isWhitespace(attributes[i]) or attributes[i] == '/')) : (i += 1) {}
        if (i >= attributes.len) break;

        const name_start = i;
        while (i < attributes.len and !std.ascii.isWhitespace(attributes[i]) and
            attributes[i] != '=' and attributes[i] != '/') : (i += 1)
        {}
        const attr_name = attributes[name_start..i];
        if (std.ascii.eqlIgnoreCase(attr_name, name)) return true;

        while (i < attributes.len and std.ascii.isWhitespace(attributes[i])) : (i += 1) {}
        if (i < attributes.len and attributes[i] == '=') {
            i += 1;
            while (i < attributes.len and std.ascii.isWhitespace(attributes[i])) : (i += 1) {}
            if (i < attributes.len) {
                const first = attributes[i];
                if (first == '"' or first == '\'') {
                    i += 1;
                    while (i < attributes.len and attributes[i] != first) : (i += 1) {}
                    if (i < attributes.len) i += 1;
                } else {
                    while (i < attributes.len and !std.ascii.isWhitespace(attributes[i])) : (i += 1) {}
                }
            }
        }
    }
    return false;
}

fn appendUnique(allocator: Allocator, list: *std.ArrayListUnmanaged([]u8), hash: []u8) Allocator.Error!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, hash)) {
            allocator.free(hash);
            return;
        }
    }
    errdefer allocator.free(hash);
    try list.append(allocator, hash);
}

/// Everything a build needs to render the manifest module.
pub const Entry = struct {
    /// POSIX path relative to the frontend build directory.
    path: []const u8,
    /// Raw asset payload.
    bytes: []const u8,
    /// gzip twin (may be `null`).
    gzip: ?[]const u8 = null,
};

/// Collects the gzip twins, the CSP hashes and the rendered manifest.
///
/// `inputs` may be in any order: the output is sorted by `path` so two runs over the same tree
/// produce byte-identical files. Invalid or duplicate paths are rejected (`error.InvalidPath` /
/// `error.DuplicatePath`).
pub fn build(allocator: Allocator, inputs: []const Input, opts: Options) !Output {
    for (inputs) |input| {
        try validateRelativeAssetPath(input.path);
    }

    const order = try allocator.alloc(usize, inputs.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, order, inputs, struct {
        fn lessThan(ctx: []const Input, a: usize, b: usize) bool {
            return std.mem.order(u8, ctx[a].path, ctx[b].path) == .lt;
        }
    }.lessThan);
    if (order.len > 1) {
        for (order[1..], order[0 .. order.len - 1]) |current, previous| {
            if (std.mem.eql(u8, inputs[previous].path, inputs[current].path)) return error.DuplicatePath;
        }
    }

    const gzip = try allocator.alloc(?[]u8, inputs.len);
    for (gzip) |*slot| slot.* = null;
    errdefer {
        for (gzip) |maybe| if (maybe) |gz| allocator.free(gz);
        allocator.free(gzip);
    }

    if (opts.gzip) {
        for (order) |index| {
            if (!shouldGzip(inputs[index].path) or inputs[index].bytes.len <= 24) continue;
            const twin = try gzipAlloc(allocator, inputs[index].bytes, opts.level);
            if (twin.len >= inputs[index].bytes.len) {
                // Incompressible payload: keep the raw bytes only (a `.gz` twin would be larger).
                allocator.free(twin);
                continue;
            }
            gzip[index] = twin;
        }
    }

    var hashes: [][]u8 = &.{};
    if (opts.csp) {
        var collected: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (collected.items) |hash| allocator.free(hash);
            collected.deinit(allocator);
        }
        for (order) |index| {
            const path = inputs[index].path;
            if (!isHtmlPath(path)) continue;
            const found = try inlineCspHashes(allocator, inputs[index].bytes);
            defer allocator.free(found);
            for (found) |hash| {
                try appendUnique(allocator, &collected, hash);
            }
        }
        const slice = try collected.toOwnedSlice(allocator);
        std.mem.sort([]u8, slice, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        hashes = slice;
    }
    errdefer {
        for (hashes) |hash| allocator.free(hash);
        allocator.free(hashes);
    }

    const manifest = try renderManifest(allocator, inputs, order, gzip, hashes);
    return .{ .gzip = gzip, .csp_hashes = hashes, .manifest = manifest };
}

/// Renders the `assets_manifest.zig` module. `order` is the sorted index list, `gzip` and
/// `hashes` are the already-computed twins / CSP hashes.
pub fn renderManifest(
    allocator: Allocator,
    inputs: []const Input,
    order: []const usize,
    gzip: []const ?[]const u8,
    hashes: []const []const u8,
) ![]u8 {
    for (order) |index| {
        try validateRelativeAssetPath(inputs[index].path);
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.writeAll(
        \\//! Auto-generated by Z-Ts `M5-01` build tools — DO NOT EDIT MANUALLY.
        \\//!
        \\//! `entries` / `assets` are drop-in compatible with the `zts_ssg` manifest; the extra
        \\//! `gzip_entries` (deterministic twins, `null` when not compressible) and `csp_hashes`
        \\//! (inline `<script>` / `<style>` bodies) are what `M5-01` adds. `assets` wires the twins
        \\//! into `zts_web.Assets` so `Accept-Encoding: gzip` is served on every OS (P0-4).
        \\const web = @import("zts_web");
        \\
        \\pub const entries: []const web.StaticAsset = &.{
        \\
    );
    for (order) |index| {
        const route = try routeOf(allocator, inputs[index].path);
        defer allocator.free(route);
        const staged = try stagedPath(allocator, inputs[index].path, false);
        defer allocator.free(staged);
        try w.writeAll("    .{ .path = ");
        try writeZigString(w, route);
        try w.writeAll(", .bytes = @embedFile(");
        try writeZigString(w, staged);
        try w.writeAll(") },\n");
    }
    try w.writeAll(
        \\};
        \\
        \\pub const sha256_digests: []const []const u8 = &.{
        \\
    );
    for (order) |index| {
        const hex = sha256Hex(inputs[index].bytes);
        try w.print("    \"{s}\",\n", .{hex[0..]});
    }
    try w.writeAll("};\n\n");
    var has_gzip = false;
    for (order) |index| {
        if (gzip[index] != null) {
            has_gzip = true;
            break;
        }
    }
    if (has_gzip) {
        try w.writeAll(
            \\/// gzip twin per entry (index-aligned with `entries`); `null` = serve the raw bytes.
            \\pub const gzip_entries: []const ?[]const u8 = &.{
            \\
        );
        for (order) |index| {
            if (gzip[index] != null) {
                const staged = try stagedPath(allocator, inputs[index].path, true);
                defer allocator.free(staged);
                try w.writeAll("    @embedFile(");
                try writeZigString(w, staged);
                try w.writeAll("),\n");
            } else {
                try w.writeAll("    null,\n");
            }
        }
        try w.writeAll("};\n\n");
    } else {
        try w.writeAll(
            \\/// gzip twin per entry (empty when gzip is disabled or all assets are raw-only).
            \\pub const gzip_entries: []const ?[]const u8 = &.{};
            \\
            \\
        );
    }
    try w.writeAll(
        \\/// `sha256-<base64>` of every inline <script> / <style>, ready for a CSP header.
        \\pub const csp_hashes: []const []const u8 = &.{
        \\
    );
    for (hashes) |hash| {
        try w.writeAll("    ");
        try writeZigString(w, hash);
        try w.writeAll(",\n");
    }
    try w.writeAll(
        \\};
        \\
        \\pub const assets: web.Assets = .{ .entries = entries, .gzip_entries = gzip_entries };
        \\
    );

    return try aw.toOwnedSlice();
}

fn routeOf(allocator: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(allocator, "/{s}", .{path});
}

/// Computes the staged path relative to `out_dir` for raw files (`files/<path>`) or
/// generated gzip twins (`gzip/<path>.gz`, isolated from `files/` to avoid `.gz` collisions).
pub fn stagedPath(allocator: Allocator, path: []const u8, gzip: bool) Allocator.Error![]u8 {
    return if (gzip)
        std.fmt.allocPrint(allocator, "gzip/{s}.gz", .{path})
    else
        std.fmt.allocPrint(allocator, "files/{s}", .{path});
}

/// Writes `s` as a valid Zig string literal, escaping quotes, backslashes, ASCII control chars
/// (`< 0x20`), DEL (`0x7F`), and any non-ASCII/invalid-UTF-8 bytes (`>= 0x80`) via `\xNN`.
pub fn writeZigString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => if (ch < 0x20 or ch >= 0x7f) try w.print("\\x{x:0>2}", .{ch}) else try w.writeByte(ch),
    };
    try w.writeByte('"');
}

// ============================================================================
// Tests
// ============================================================================

test "gzip twins round-trip and use a deterministic header" {
    const payload = comptime blk: {
        var acc: []const u8 = "";
        for (0..32) |_| acc = acc ++ "console.log('zts');\n";
        break :blk acc;
    };

    const first = try gzipAlloc(testing.allocator, payload, .default);
    defer testing.allocator.free(first);
    const second = try gzipAlloc(testing.allocator, payload, .default);
    defer testing.allocator.free(second);

    try testing.expectEqualSlices(u8, first, second);
    // gzip magic + MTIME = 0 + OS = 3 (Unix): the same bytes on every OS.
    try testing.expectEqualSlices(u8, &.{ 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03 }, first[0..10]);
    try testing.expect(first.len < payload.len);

    const restored = try gunzipAlloc(testing.allocator, first);
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings(payload, restored);
}

test "gzip of the empty payload still produces a valid member" {
    const compressed = try gzipAlloc(testing.allocator, "", .fastest);
    defer testing.allocator.free(compressed);
    const restored = try gunzipAlloc(testing.allocator, compressed);
    defer testing.allocator.free(restored);
    try testing.expectEqual(@as(usize, 0), restored.len);
}

test "csp hashes cover inline script/style only" {
    const html =
        \\<html><head>
        \\<style>body { color: red }</style>
        \\<script>console.log("inline")</script>
        \\<script src="/app.js"></script>
        \\<script data-x="a > b">console.log("quoted")</script>
        \\</head><body></body></html>
    ;
    const hashes = try inlineCspHashes(testing.allocator, html);
    defer {
        for (hashes) |hash| testing.allocator.free(hash);
        testing.allocator.free(hashes);
    }

    // style + 2 inline scripts; the `src=` one is skipped.
    try testing.expectEqual(@as(usize, 3), hashes.len);
    const style_hash = try cspHashOf(testing.allocator, "body { color: red }");
    defer testing.allocator.free(style_hash);
    const inline_hash = try cspHashOf(testing.allocator, "console.log(\"inline\")");
    defer testing.allocator.free(inline_hash);
    const quoted_hash = try cspHashOf(testing.allocator, "console.log(\"quoted\")");
    defer testing.allocator.free(quoted_hash);

    try testing.expect(containsHash(hashes, style_hash));
    try testing.expect(containsHash(hashes, inline_hash));
    try testing.expect(containsHash(hashes, quoted_hash));
    try testing.expect(std.mem.startsWith(u8, style_hash, "sha256-"));

    // Sorted by their own bytes, so the output is stable across runs.
    for (hashes[1..], hashes[0 .. hashes.len - 1]) |current, previous| {
        try testing.expect(std.mem.order(u8, previous, current) == .lt);
    }
}

fn containsHash(hashes: []const []u8, needle: []const u8) bool {
    for (hashes) |hash| {
        if (std.mem.eql(u8, hash, needle)) return true;
    }
    return false;
}

test "csp hashes ignore uppercase tags, duplicates and empty bodies" {
    const html =
        \\<SCRIPT>a()</SCRIPT><script>a()</script><style></style><style> b </style>
    ;
    const hashes = try inlineCspHashes(testing.allocator, html);
    defer {
        for (hashes) |hash| testing.allocator.free(hash);
        testing.allocator.free(hashes);
    }
    try testing.expectEqual(@as(usize, 2), hashes.len);
}

test "manifest is sorted, hashed, compressed and quoted safely" {
    const inputs = [_]Input{
        .{ .path = "z-last.html", .bytes = "<script>z()</script>" },
        .{ .path = "a/b.js", .bytes = "let a = 1;\nlet a = 1;\nlet a = 1;\nlet a = 1;\nlet a = 1;\nlet a = 1;\n" },
        .{ .path = "with\"quote.txt", .bytes = "plain" },
    };
    var out = try build(testing.allocator, &inputs, .{});
    defer out.deinit(testing.allocator);

    const first = out.manifest;
    var again = try build(testing.allocator, &inputs, .{});
    defer again.deinit(testing.allocator);
    try testing.expectEqualStrings(first, again.manifest);

    // Order is by path, so `a/b.js` comes first even though it was passed second.
    const a_index = std.mem.indexOf(u8, first, "files/a/b.js").?;
    const z_index = std.mem.indexOf(u8, first, "files/z-last.html").?;
    try testing.expect(a_index < z_index);

    // Routes are absolute and the escaped quote never breaks the literal.
    try testing.expect(std.mem.indexOf(u8, first, "\"/a/b.js\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "with\\\"quote.txt") != null);

    // `z-last.html` is HTML (never gzipped), `a/b.js` compresses, `with"quote.txt` is tiny (<= 24 bytes).
    try testing.expect(out.gzip[0] == null);
    try testing.expect(out.gzip[1] != null);
    try testing.expect(out.gzip[2] == null);
    const restored = try gunzipAlloc(testing.allocator, out.gzip[1].?);
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings(inputs[1].bytes, restored);

    // The single inline script of `z-last.html` made it into the CSP list.
    try testing.expectEqual(@as(usize, 1), out.csp_hashes.len);
    try testing.expect(std.mem.indexOf(u8, first, out.csp_hashes[0]) != null);

    // P0-4: the generated `assets` actually consumes `gzip_entries` (no more dead data).
    try testing.expect(std.mem.indexOf(u8, first, ".gzip_entries = gzip_entries") != null);
}

test "duplicate paths are rejected" {
    const inputs = [_]Input{
        .{ .path = "index.html", .bytes = "a" },
        .{ .path = "index.html", .bytes = "b" },
    };
    try testing.expectError(error.DuplicatePath, build(testing.allocator, &inputs, .{}));
}

test "gzip and csp can be disabled independently" {
    const inputs = [_]Input{.{ .path = "assets/app.js", .bytes = "console.log(1);\nconsole.log(1);\nconsole.log(1);\nconsole.log(1);\n" }};
    var plain = try build(testing.allocator, &inputs, .{ .gzip = false, .csp = false });
    defer plain.deinit(testing.allocator);
    try testing.expect(plain.gzip[0] == null);
    try testing.expectEqual(@as(usize, 0), plain.csp_hashes.len);
    try testing.expect(std.mem.indexOf(u8, plain.manifest, "pub const csp_hashes") != null);
    try testing.expect(std.mem.indexOf(u8, plain.manifest, "pub const gzip_entries: []const ?[]const u8 = &.{};") != null);
    try testing.expect(std.mem.indexOf(u8, plain.manifest, ".gz\"") == null);
}

test "shouldGzip filters html, media, fonts, archives and binaries case-insensitively" {
    const skipped = [_][]const u8{
        "index.html",    "about/index.HTM", "UPPER.HTML",
        "img/logo.png",  "img/photo.JPG",   "img/pic.jpeg",
        "img/hero.webp", "img/next.AVIF",   "img/anim.gif",
        "favicon.ico",   "img/raw.jxl",     "img/cam.heic",
        "img/cam2.HEIF", "fonts/a.woff",    "fonts/b.WOFF2",
        "audio/a.mp3",   "video/a.mp4",     "audio/a.m4a",
        "video/a.m4v",   "video/a.webm",    "audio/a.ogg",
        "audio/a.oga",   "video/a.ogv",     "audio/a.opus",
        "audio/a.aac",   "audio/a.flac",    "video/a.mkv",
        "video/a.mov",   "video/a.avi",     "dist/a.gz",
        "dist/a.gzip",   "dist/a.br",       "dist/a.zst",
        "dist/a.zstd",   "dist/a.zip",      "dist/a.xz",
        "dist/a.bz2",    "dist/a.7z",       "dist/a.rar",
        "dist/a.lz4",    "docs/manual.PDF", "bin/app.wasm",
    };
    for (skipped) |p| try testing.expect(!shouldGzip(p));

    const kept = [_][]const u8{
        "assets/style.css", "assets/app.JS",        "data/config.json",
        "icons/sprite.svg", "robots.txt",           "feed.xml",
        "app.js.map",       "manifest.webmanifest", "dir.html/app.js",
        "dir.png/README",   "",
    };
    for (kept) |p| try testing.expect(shouldGzip(p));
}

test "build skips gzip for large html and <=24 byte assets, omitting gzip_entries when all null" {
    const big_html = comptime blk: {
        var acc: []const u8 = "<html><body>";
        for (0..16) |_| acc = acc ++ "<p>hello world</p>";
        break :blk acc ++ "</body></html>";
    };
    const big_png = comptime blk: {
        var acc: []const u8 = "";
        for (0..8) |_| acc = acc ++ "PNG_FAKE_REPETITIVE_";
        break :blk acc;
    };
    const inputs = [_]Input{
        .{ .path = "index.html", .bytes = big_html },
        .{ .path = "tiny.txt", .bytes = "012345678901234567890123" }, // exactly 24 bytes
        .{ .path = "logo.png", .bytes = big_png },
    };
    var out = try build(testing.allocator, &inputs, .{});
    defer out.deinit(testing.allocator);
    for (out.gzip) |maybe| try testing.expect(maybe == null);
    try testing.expect(std.mem.indexOf(u8, out.manifest, "pub const gzip_entries: []const ?[]const u8 = &.{};") != null);
    try testing.expect(std.mem.indexOf(u8, out.manifest, ".gz\"") == null);
}

test {
    _ = @import("assets_security_test.zig");
}
