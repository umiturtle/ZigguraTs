//! `M5-02` — pure helpers shared by the `zts` sub-commands.
//!
//! Everything here is a string transformation: no filesystem, no processes. `main.zig` does the IO,
//! so every rule below (how a package name is recovered from `build.zig.zon`, what a dev server
//! calls a `.wasm` file, what the live-reload snippet looks like) is asserted by unit tests.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Reads a `.<field> = …` value out of a `build.zig.zon`.
///
/// Two spellings exist in the wild and both are accepted: the 0.17 enum literal
/// (`.name = .demo,`) and the string form (`.name = "demo",`). The scan requires the character
/// before the field name to be a separator so `.minimum_zig_version` is never mistaken for `.name`.
fn fieldValue(source: []const u8, field: []const u8) ?[]const u8 {
    var cursor: usize = 0;
    while (std.mem.find(u8, source[cursor..], field)) |offset| {
        const at = cursor + offset;
        cursor = at + field.len;
        if (at > 0 and (std.ascii.isAlphanumeric(source[at - 1]) or source[at - 1] == '_')) continue;

        var rest = std.mem.trimStart(u8, source[cursor..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
        if (rest.len == 0) return null;

        switch (rest[0]) {
            '"' => {
                const end = std.mem.findScalar(u8, rest[1..], '"') orelse return null;
                return rest[1 .. 1 + end];
            },
            '.' => {
                var end: usize = 1;
                while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
                if (end == 1) return null;
                return rest[1..end];
            },
            else => return null,
        }
    }
    return null;
}

/// `.name = .demo,` → `demo`.
pub fn packageName(zon: []const u8) ?[]const u8 {
    return fieldValue(zon, ".name");
}

/// `.version = "1.2.3",` → `1.2.3`. `zts package` falls back to `0.1.0` when a project predates the
/// field (the `M5-02` template always writes one).
pub fn versionOf(zon: []const u8) ?[]const u8 {
    return fieldValue(zon, ".version");
}

/// `.z_ts = .{ .path = "../Z-Ts" },` → `../Z-Ts`.
///
/// The dependency name is searched for first, so a project that also path-depends on something else
/// still reports the right path, and a zon without the dependency answers `null` instead of
/// guessing at the first `.path` in the file.
pub fn dependencyPath(zon: []const u8, dep: []const u8) ?[]const u8 {
    const block = dependencyBlock(zon, dep) orelse return null;
    return fieldValue(block, ".path");
}

/// The `.url` of a dependency entry, or `null`. A project depending on a published archive has no
/// path to check on disk; `zts doctor` reports the URL instead.
pub fn dependencyUrl(zon: []const u8, dep: []const u8) ?[]const u8 {
    const block = dependencyBlock(zon, dep) orelse return null;
    return fieldValue(block, ".url");
}

/// The balanced `.{ … }` body of `<dep> = .{ … }`, or `null`.
///
/// Bounding the field lookup to this block keeps a later dependency's `.path`/`.url` from being
/// reported as the one `dep` uses. String literals are skipped so a `}` inside a URL cannot end the
/// block early.
pub fn dependencyBlock(zon: []const u8, dep: []const u8) ?[]const u8 {
    var cursor: usize = 0;
    while (std.mem.find(u8, zon[cursor..], dep)) |offset| {
        const at = cursor + offset;
        cursor = at + dep.len;
        if (at > 0 and (std.ascii.isAlphanumeric(zon[at - 1]) or zon[at - 1] == '_')) continue;
        if (cursor < zon.len and (std.ascii.isAlphanumeric(zon[cursor]) or zon[cursor] == '_')) continue;

        var rest = std.mem.trimStart(u8, zon[cursor..], " \t\r\n");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
        if (rest.len < 2 or rest[0] != '.' or rest[1] != '{') continue;

        var depth: usize = 0;
        var i: usize = 1;
        var in_string = false;
        while (i < rest.len) : (i += 1) {
            const ch = rest[i];
            if (in_string) {
                if (ch == '\\') {
                    i += 1;
                } else if (ch == '"') {
                    in_string = false;
                }
                continue;
            }
            switch (ch) {
                '"' => in_string = true,
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) return rest[1 .. i + 1];
                },
                else => {},
            }
        }
        return null;
    }
    return null;
}

/// A published ziggurats archive: the `.url`/`.hash` pair a generated `build.zig.zon` depends on.
pub const Release = struct {
    /// Archive URL written as `.url`.
    url: []const u8,
    /// `zig fetch` hash written as `.hash`.
    hash: []const u8,
};

/// Where a generated project gets ziggurats from — shared by `zts init` and `zts migrate`.
///
/// An explicit `--zts-url`/`--zts-hash` pair wins; an explicit `--zts-path` means "use that
/// checkout"; otherwise a release binary's baked-in archive (non-empty `baked_url`/`baked_hash`)
/// is used. `null` means "fall back to a relative `.path` to the checkout".
pub fn releaseSource(
    explicit_url: ?[]const u8,
    explicit_hash: ?[]const u8,
    explicit_path: ?[]const u8,
    baked_url: []const u8,
    baked_hash: []const u8,
) ?Release {
    if (explicit_url) |url| {
        if (explicit_hash) |hash| return .{ .url = url, .hash = hash };
    }
    if (explicit_path == null and baked_url.len > 0 and baked_hash.len > 0) {
        return .{ .url = baked_url, .hash = baked_hash };
    }
    return null;
}

/// `--binary <given>` resolved against the project directory. Absolute paths (POSIX `/…`, Windows
/// `C:\…`) are used as-is instead of being glued onto `dir`.
pub fn binaryPath(alloc: Allocator, dir: []const u8, given: []const u8) Allocator.Error![]u8 {
    if (std.fs.path.isAbsolute(given) or std.fs.path.isAbsolutePosix(given) or std.fs.path.isAbsoluteWindows(given)) {
        return alloc.dupe(u8, given);
    }
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, given });
}

/// Minimum Zig minor version (with major 0) the CLI and the library are written against.
pub const min_zig_minor: u32 = 17;

/// Verdict on a `zig version` line, as `zts doctor` reports it.
pub const ZigVersionCheck = enum {
    /// `0.17.x` or a newer `0.x`/`1.x` release.
    supported,
    /// An older `0.x` release (`< 0.17`).
    too_old,
    /// Output that does not look like a version at all.
    unknown,
};

/// Classifies `zig version` output (`0.17.0`, `0.17.0-dev.123+abc`, `0.16.0`, …).
pub fn checkZigVersion(output: []const u8) ZigVersionCheck {
    const text = std.mem.trim(u8, output, " \t\r\n");
    var parts = std.mem.splitScalar(u8, text, '.');
    const major = std.fmt.parseInt(u32, parts.next() orelse return .unknown, 10) catch return .unknown;
    const minor_text = parts.next() orelse return .unknown;
    var minor_end: usize = 0;
    while (minor_end < minor_text.len and std.ascii.isDigit(minor_text[minor_end])) : (minor_end += 1) {}
    const minor = std.fmt.parseInt(u32, minor_text[0..minor_end], 10) catch return .unknown;
    if (major > 0) return .supported;
    return if (minor >= min_zig_minor) .supported else .too_old;
}

/// The package-name source for `zts init [dir]`: `dir`'s own basename when it has one, else the
/// basename of `resolved` (the absolute path of `dir`, so plain `zts init` in `~/apps/demo` yields
/// `demo`). Both separators are accepted because Windows `realPath` answers with `\`.
pub fn initNameSource(dir: []const u8, resolved: ?[]const u8) ?[]const u8 {
    if (plainBasename(dir)) |base| return base;
    return plainBasename(resolved orelse return null);
}

fn plainBasename(path: []const u8) ?[]const u8 {
    var trimmed = path;
    while (trimmed.len > 0 and (trimmed[trimmed.len - 1] == '/' or trimmed[trimmed.len - 1] == '\\')) {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0) return null;
    const base = if (std.mem.findLastAny(u8, trimmed, "/\\")) |slash| trimmed[slash + 1 ..] else trimmed;
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;
    if (base.len == 2 and base[1] == ':') return null; // a bare Windows drive (`C:`)
    return base;
}

/// Where `zts build` puts the executable: `zig-out/bin/<name>` (plus `.exe` for Windows targets,
/// because a cross-compiled PE without the extension still runs but looks broken in a file manager).
pub fn executablePath(alloc: Allocator, name: []const u8, windows: bool) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "zig-out/bin/{s}{s}", .{ name, if (windows) ".exe" else "" });
}

/// `demo_app` → `Demo App`: the human-facing name when the author did not pass one.
/// Underscores and hyphens become spaces and every word is capitalised, so `my_http_tool` becomes
/// `My Http Tool`. The name is already lower-case (`App.validateName`), so there is nothing else to
/// preserve.
pub fn displayName(alloc: Allocator, name: []const u8) Allocator.Error![]u8 {
    const out = try alloc.dupe(u8, name);
    var word_start = true;
    for (out) |*ch| {
        if (ch.* == '_' or ch.* == '-') {
            ch.* = ' ';
            word_start = true;
            continue;
        }
        if (word_start) {
            ch.* = std.ascii.toUpper(ch.*);
            word_start = false;
        }
    }
    return out;
}

/// `demo_app` → `demo-app`: the component spelling a reverse-DNS identifier allows.
pub fn dashed(alloc: Allocator, name: []const u8) Allocator.Error![]u8 {
    const out = try alloc.dupe(u8, name);
    for (out) |*ch| {
        if (ch.* == '_') ch.* = '-';
    }
    return out;
}

/// Whether a `-Dtarget=` triple (or the host) produces a Windows executable.
pub fn isWindowsTarget(target: ?[]const u8) bool {
    const triple = target orelse return @import("builtin").os.tag == .windows;
    return std.mem.indexOf(u8, triple, "windows") != null;
}

/// Content type for the dev server. Deliberately short: a preview server's job is to make the
/// browser render the page, not to be a CDN. Unknown extensions fall back to `text/plain` so a
/// `.ts` source file opened by hand is readable instead of downloading itself.
pub fn mimeType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const table = .{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".htm", "text/html; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".json", "application/json" },
        .{ ".map", "application/json" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".webp", "image/webp" },
        .{ ".ico", "image/x-icon" },
        .{ ".wasm", "application/wasm" },
        .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },
        .{ ".ttf", "font/ttf" },
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".md", "text/markdown; charset=utf-8" },
        .{ ".xml", "application/xml" },
    };
    inline for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(ext, entry[0])) return entry[1];
    }
    if (std.mem.eql(u8, ext, ".ts")) return "text/javascript; charset=utf-8";
    return "application/octet-stream";
}

/// True when the response should be rewritten with the live-reload snippet.
pub fn isHtml(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".html") or
        std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".htm");
}

/// `/dir/page.html?x=1#top` → `/dir/page.html`. Query strings and fragments are the browser's
/// business; the filesystem never has a `?` in an asset name.
pub fn stripQuery(target: []const u8) []const u8 {
    const end = std.mem.findAny(u8, target, "?#") orelse return target;
    return target[0..end];
}

/// Maps a URL path onto a file below the project's `web/` directory.
///
/// Returns `null` for anything that could escape the root (`..`, backslashes, a drive letter).
/// A trailing slash means `index.html`, because `GET /` is the first request every browser sends.
pub fn assetPath(alloc: Allocator, target: []const u8) Allocator.Error!?[]const u8 {
    const path = stripQuery(target);
    for (path) |ch| {
        if (ch < 0x20 or ch == 0x7f) return null;
    }
    if (std.mem.indexOf(u8, path, "..") != null) return null;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return null;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return null;

    const relative = std.mem.trimStart(u8, path, "/");
    if (relative.len == 0) return try alloc.dupe(u8, "index.html");
    if (std.mem.indexOf(u8, relative, "//") != null) return null;
    var it = std.mem.splitScalar(u8, relative, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return null;
    }
    if (std.mem.endsWith(u8, relative, "/")) {
        return try std.fmt.allocPrint(alloc, "{s}index.html", .{relative});
    }
    return try alloc.dupe(u8, relative);
}

/// The live-reload snippet, injected into every served HTML page.
///
/// A polling `fetch` (not `EventSource`) keeps the dev server single-threaded and stateless: any
/// `GET` answers with the current build number, so no connection has to stay open while a rebuild
/// is running.
///
/// The state carries `hot`: `"css"` means the only files that changed were stylesheets, so the
/// page replaces its `<link rel="stylesheet">` elements and keeps its state (scroll position, form
/// inputs, an open devtools console). Anything else reloads. If a swap fails to load, the script
/// falls back to a reload rather than leaving the page half-styled.
pub fn reloadScript(alloc: Allocator, build: u64) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "<script data-zts-dev>(function(){{var v={d};" ++
            "var swap=function(n){{var links=document.querySelectorAll('link[rel~=\"stylesheet\"]');" ++
            "if(!links.length)return false;var done=0,failed=false,olds=Array.prototype.slice.call(links);" ++
            "olds.forEach(function(old){{" ++
            "var url=new URL(old.href,location.href);url.searchParams.set('zts',String(n));" ++
            "var next=document.createElement('link');next.rel='stylesheet';next.href=url.toString();" ++
            "next.onload=function(){{if(!failed&&++done===olds.length)olds.forEach(function(o){{if(o.parentNode)o.parentNode.removeChild(o)}})}};" ++
            "next.onerror=function(){{failed=true;location.reload()}};" ++
            "old.parentNode.insertBefore(next,old.nextSibling)}});return true}};" ++
            "var poll=function(){{fetch('/__zts_dev__/state',{{cache:'no-store'}})" ++
            ".then(function(r){{return r.json()}})" ++
            ".then(function(s){{if(s.v===v)return;if(s.hot==='css'&&swap(s.v)){{v=s.v;return}}location.reload()}})" ++
            ".catch(function(){{}})}};setInterval(poll,700)}})()</script>",
        .{build},
    );
}

/// Inserts [`reloadScript`] just before `</body>` (the conventional place, so scripts that rely on
/// `document.body` still run first). Pages without a body tag get the snippet appended.
pub fn injectReload(alloc: Allocator, html: []const u8, build: u64) Allocator.Error![]u8 {
    const script = try reloadScript(alloc, build);
    defer alloc.free(script);
    if (std.mem.find(u8, html, "</body>")) |at| {
        var out = try alloc.alloc(u8, html.len + script.len);
        @memcpy(out[0..at], html[0..at]);
        @memcpy(out[at..][0..script.len], script);
        @memcpy(out[at + script.len ..], html[at..]);
        return out;
    }
    var out = try alloc.alloc(u8, html.len + script.len);
    @memcpy(out[0..html.len], html);
    @memcpy(out[html.len..], script);
    return out;
}

/// Rewrites a path in place to POSIX separators.
///
/// `std.fs.path.relativeAlloc` uses the native separator, but every `build.zig.zon` in the docs is
/// written POSIX-style and a backslash inside a Zig string literal is an escape — so the CLI
/// normalises before writing a dependency path.
pub fn toPosix(path: []u8) []u8 {
    for (path) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return path;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "packageName reads the enum-literal and the string spelling" {
    try testing.expectEqualStrings("demo", packageName(
        \\.{
        \\    .name = .demo,
        \\    .version = "0.1.0",
        \\}
    ).?);
    try testing.expectEqualStrings("legacy_app", packageName(
        \\.{ .name = "legacy_app", .version = "0.1.0" }
    ).?);
}

test "versionOf reads the string field and ignores minimum_zig_version" {
    try testing.expectEqualStrings("1.2.3", versionOf(".version = \"1.2.3\",\n").?);
    try testing.expect(versionOf(".minimum_zig_version = \"0.17.0\",\n") == null);
    try testing.expect(versionOf(".{ .name = .demo }") == null);
}

test "displayName and dashed turn a package name into the two other spellings" {
    const allocator = testing.allocator;
    for ([_]struct { in: []const u8, display: []const u8 }{
        .{ .in = "demo_app", .display = "Demo App" },
        .{ .in = "demo-app", .display = "Demo App" },
        .{ .in = "my_http_tool", .display = "My Http Tool" },
    }) |case| {
        const out = try displayName(allocator, case.in);
        defer allocator.free(out);
        try testing.expectEqualStrings(case.display, out);
    }

    const dashed_name = try dashed(allocator, "demo_app");
    defer allocator.free(dashed_name);
    try testing.expectEqualStrings("demo-app", dashed_name);
}

test "packageName ignores look-alike fields instead of returning the wrong name" {
    // `.minimum_zig_version` contains `name` but not as a field; a careless `indexOf(".name")`
    // would return null here and `zts build` would print the wrong executable path.
    const zon =
        \\.{
        \\    .minimum_zig_version = "0.17.0",
        \\    .name = .real_name,
        \\}
    ;
    try testing.expectEqualStrings("real_name", packageName(zon).?);
    try testing.expect(packageName(".version = \"1.0.0\",") == null);
}

test "dependencyUrl reads the published-archive form" {
    const zon =
        \\.{
        \\    .dependencies = .{
        \\        .z_ts = .{ .url = "https://example.invalid/z_ts.tar.gz", .hash = "z_ts-0.2.0-AAAA" },
        \\    },
        \\}
        \\
    ;
    try testing.expectEqualStrings("https://example.invalid/z_ts.tar.gz", dependencyUrl(zon, ".z_ts").?);
    // A path dependency has no URL, and vice versa.
    const path_zon = ".{ .dependencies = .{ .z_ts = .{ .path = \"../Z-Ts\" } } }";
    try testing.expectEqual(@as(?[]const u8, null), dependencyUrl(path_zon, ".z_ts"));
    try testing.expectEqual(@as(?[]const u8, null), dependencyPath(zon, ".z_ts"));
}

test "dependencyPath finds the z_ts entry and not some other path" {
    const zon =
        \\.{ .name = .demo, .dependencies = .{
        \\    .other = .{ .path = "../other" },
        \\    .z_ts = .{ .path = "../Z-Ts" },
        \\} }
    ;
    try testing.expectEqualStrings("../Z-Ts", dependencyPath(zon, ".z_ts").?);
    try testing.expect(dependencyPath(zon, ".zts") == null);
    try testing.expect(dependencyPath(zon, ".missing") == null);
}

test "dependency lookups stay inside the named entry's block" {
    // Regression (M6-14): `.z_ts` uses `.path`, a later `.other` uses `.url`. The URL must not be
    // reported as z_ts's, and `.z_ts`'s path must still be found.
    const zon =
        \\.{ .name = .demo, .dependencies = .{
        \\    .z_ts = .{ .path = "../Z-Ts" },
        \\    .other = .{ .url = "https://example.invalid/o}ther.tar.gz", .hash = "x" },
        \\} }
    ;
    try testing.expectEqualStrings("../Z-Ts", dependencyPath(zon, ".z_ts").?);
    try testing.expectEqual(@as(?[]const u8, null), dependencyUrl(zon, ".z_ts"));
    try testing.expectEqualStrings("https://example.invalid/o}ther.tar.gz", dependencyUrl(zon, ".other").?);
    try testing.expectEqual(@as(?[]const u8, null), dependencyPath(zon, ".other"));
    // A prefix of a longer name is not the dependency.
    try testing.expect(dependencyBlock(".{ .z_ts_extra = .{ .path = \"x\" } }", ".z_ts") == null);
}

test "reloadScript swaps every stylesheet and keeps existing query strings valid" {
    const alloc = testing.allocator;
    const script = try reloadScript(alloc, 3);
    defer alloc.free(script);
    // The query string is edited through URL/searchParams, never by regex concatenation.
    try testing.expect(std.mem.find(u8, script, "new URL(old.href") != null);
    try testing.expect(std.mem.find(u8, script, "searchParams.set('zts'") != null);
    try testing.expect(std.mem.find(u8, script, ".replace(/") == null);
    // Every replaced link is removed once all replacements loaded, not only the last one.
    try testing.expect(std.mem.find(u8, script, "olds.forEach(function(o){if(o.parentNode)o.parentNode.removeChild(o)})") != null);
}

test "releaseSource prefers explicit flags, then the baked-in release, then a path" {
    const explicit = releaseSource("https://u", "h", null, "https://baked", "bh").?;
    try testing.expectEqualStrings("https://u", explicit.url);
    try testing.expectEqualStrings("h", explicit.hash);
    // A release binary (`zts migrate` has no --zts-url) uses the baked archive, not a `.path`.
    const baked = releaseSource(null, null, null, "https://baked", "bh").?;
    try testing.expectEqualStrings("https://baked", baked.url);
    try testing.expectEqualStrings("bh", baked.hash);
    // An explicit checkout or a source build (empty baked values) falls back to `.path`.
    try testing.expect(releaseSource(null, null, "../Z-Ts", "https://baked", "bh") == null);
    try testing.expect(releaseSource(null, null, null, "", "") == null);
    try testing.expect(releaseSource(null, null, null, "https://baked", "") == null);
}

test "binaryPath keeps absolute --binary paths intact" {
    const alloc = testing.allocator;
    const rel = try binaryPath(alloc, "proj", "out/app");
    defer alloc.free(rel);
    try testing.expectEqualStrings("proj/out/app", rel);
    const abs = try binaryPath(alloc, ".", "/abs/path/app");
    defer alloc.free(abs);
    try testing.expectEqualStrings("/abs/path/app", abs);
    const win = try binaryPath(alloc, ".", "C:\\build\\app.exe");
    defer alloc.free(win);
    try testing.expectEqualStrings("C:\\build\\app.exe", win);
}

test "checkZigVersion accepts 0.17+ and flags older toolchains" {
    try testing.expectEqual(ZigVersionCheck.supported, checkZigVersion("0.17.0\n"));
    try testing.expectEqual(ZigVersionCheck.supported, checkZigVersion("0.17.0-dev.12+abcdef"));
    try testing.expectEqual(ZigVersionCheck.supported, checkZigVersion("0.18.1"));
    try testing.expectEqual(ZigVersionCheck.too_old, checkZigVersion("0.16.0"));
    try testing.expectEqual(ZigVersionCheck.too_old, checkZigVersion("0.9.1"));
    try testing.expectEqual(ZigVersionCheck.unknown, checkZigVersion("command not found"));
    try testing.expectEqual(ZigVersionCheck.unknown, checkZigVersion(""));
}

test "initNameSource derives the name of `.` from the resolved directory" {
    try testing.expectEqualStrings("demo", initNameSource(".", "/home/u/apps/demo").?);
    try testing.expectEqualStrings("demo", initNameSource("./", "/home/u/apps/demo/").?);
    try testing.expectEqualStrings("my-app", initNameSource(".", "C:\\Users\\u\\my-app").?);
    try testing.expectEqualStrings("explicit", initNameSource("apps/explicit", "/x/y").?);
    try testing.expect(initNameSource(".", null) == null);
    try testing.expect(initNameSource(".", "/") == null);
}

test "executablePath adds .exe only for Windows targets" {
    const alloc = testing.allocator;
    const native = try executablePath(alloc, "demo", false);
    defer alloc.free(native);
    try testing.expectEqualStrings("zig-out/bin/demo", native);

    const cross = try executablePath(alloc, "demo", true);
    defer alloc.free(cross);
    try testing.expectEqualStrings("zig-out/bin/demo.exe", cross);

    try testing.expect(isWindowsTarget("x86_64-windows-gnu"));
    try testing.expect(!isWindowsTarget("aarch64-macos"));
    try testing.expect(!isWindowsTarget("x86_64-linux-gnu"));
}

test "mimeType covers the assets a front end actually ships" {
    try testing.expectEqualStrings("text/html; charset=utf-8", mimeType("index.html"));
    try testing.expectEqualStrings("text/javascript; charset=utf-8", mimeType("app.js"));
    try testing.expectEqualStrings("application/wasm", mimeType("app.wasm"));
    try testing.expectEqualStrings("font/woff2", mimeType("INTER.woff2"));
    try testing.expectEqualStrings("image/png", mimeType("logo.PNG"));
    try testing.expectEqualStrings("application/octet-stream", mimeType("archive.bin"));
    try testing.expectEqualStrings("application/octet-stream", mimeType("Makefile"));
}

test "assetPath maps URLs onto web/ and refuses to escape the root" {
    const alloc = testing.allocator;

    const root = (try assetPath(alloc, "/")).?;
    defer alloc.free(root);
    try testing.expectEqualStrings("index.html", root);

    const nested = (try assetPath(alloc, "/assets/app.css?v=3")).?;
    defer alloc.free(nested);
    try testing.expectEqualStrings("assets/app.css", nested);

    const dir = (try assetPath(alloc, "/docs/")).?;
    defer alloc.free(dir);
    try testing.expectEqualStrings("docs/index.html", dir);

    try testing.expect((try assetPath(alloc, "/../etc/passwd")) == null);
    try testing.expect((try assetPath(alloc, "/a/..\u{5c}b")) == null);
    try testing.expect((try assetPath(alloc, "C:/Windows/win.ini")) == null);
    try testing.expect((try assetPath(alloc, "/a/\x00b")) == null);
    try testing.expect((try assetPath(alloc, "/a/./b")) == null);
    try testing.expect((try assetPath(alloc, "/a//b")) == null);

    try testing.expectEqualStrings("/a/b.html", stripQuery("/a/b.html?x=1#y"));
}

test "injectReload lands before </body> and survives a page without one" {
    const alloc = testing.allocator;

    const page = "<!doctype html><html><body><h1>hi</h1></body></html>";
    const with_script = try injectReload(alloc, page, 7);
    defer alloc.free(with_script);
    try testing.expect(std.mem.find(u8, with_script, "<script data-zts-dev>") != null);
    try testing.expect(std.mem.find(u8, with_script, "v=7") != null);
    // The original body content is still intact and the tag still closes the document.
    try testing.expect(std.mem.startsWith(u8, with_script, "<!doctype html><html><body><h1>hi</h1>"));
    try testing.expect(std.mem.endsWith(u8, with_script, "</body></html>"));

    const fragment = try injectReload(alloc, "<h1>hi</h1>", 0);
    defer alloc.free(fragment);
    try testing.expect(std.mem.startsWith(u8, fragment, "<h1>hi</h1><script data-zts-dev>"));
}

test "isHtml only claims markup" {
    try testing.expect(isHtml("index.html"));
    try testing.expect(isHtml("INDEX.HTM"));
    try testing.expect(!isHtml("app.js"));
    try testing.expect(!isHtml("index.html.gz"));
}

test "toPosix rewrites every native separator and leaves POSIX paths untouched" {
    const alloc = testing.allocator;

    const windows = try alloc.dupe(u8, "..\\..\\Z-Ts");
    defer alloc.free(windows);
    try testing.expectEqualStrings("../../Z-Ts", toPosix(windows));

    const posix = try alloc.dupe(u8, "../../Z-Ts");
    defer alloc.free(posix);
    try testing.expectEqualStrings("../../Z-Ts", toPosix(posix));

    const plain = try alloc.dupe(u8, ".");
    defer alloc.free(plain);
    try testing.expectEqualStrings(".", toPosix(plain));
}
