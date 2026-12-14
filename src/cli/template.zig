//! `M5-02` `zts init` — the scaffolded project template.
//!
//! Everything here is a pure string transformation so the generated files can be asserted in unit
//! tests (`scaffold` never touches the disk; `main.zig` writes the files). The template is written
//! against the *same* pieces the library ships:
//!
//! * `build.zig` drives the shared `M5-01` embedder (`dep.builder.path("src/build_tools/…")`),
//!   exactly like `examples/counter`, so the generated project has no copy of the scanning logic.
//! * `web/index.html` carries an inline `<style>` **and** an inline `<script>` so the very first
//!   build exercises the CSP-hash path (`csp=2` in the embedder's summary line).
//! * `src/main.zig` imports the generated `embedded_frontend` module, so a plain `zts build`
//!   proves the whole front end → binary pipeline works.
//!
//! Zig 0.17 requires a package fingerprint (`build.zig.zon` refuses to load without one) whose high
//! 32 bits are derived from the package name and whose low 32 bits act as a fork discriminator.
//! We cannot compute that hash portably, so the template emits a zero placeholder and
//! [`fingerprintSuggestion`] recovers the value Zig itself prints the first time the project is
//! built.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Longest package name accepted by `zts init` (Zig has no hard limit; this keeps paths sane).
pub const max_name_len = 64;

pub const Options = struct {
    /// Package name: `[a-z][a-z0-9_]*`, at most [`max_name_len`] characters.
    name: []const u8,
    /// Path to the ziggurats checkout that `build.zig.zon` depends on. Ignored when [`zts_url`] is set.
    zts_path: []const u8 = "../Z-Ts",
    /// Published ziggurats archive (`https://…/z_ts-0.2.0.tar.gz`). When both this and [`zts_hash`]
    /// are set, the generated project depends on the *release* and needs no checkout on disk —
    /// which is what a `zts` installed from a release archive emits.
    zts_url: ?[]const u8 = null,
    /// `zig fetch` hash of [`zts_url`] (`z_ts-0.2.0-…`).
    zts_hash: ?[]const u8 = null,
    /// Value written for `.fingerprint`; `0` means "patch it after the first build".
    fingerprint: u64 = 0,

    pub fn usesRelease(self: Options) bool {
        return self.zts_url != null and self.zts_hash != null;
    }
};

pub const File = struct {
    /// POSIX-style relative path of the generated file.
    path: []const u8,
    contents: []const u8,
};

pub const NameError = error{
    EmptyName,
    NameTooLong,
    InvalidNameStart,
    InvalidNameChar,
};

/// Zig package names become `.{ .name = .<name> }`, i.e. an enum literal, so the alphabet is
/// restricted to what an enum literal may contain. Hyphens and dots are rejected rather than
/// escaped with `@""` — a project name that needs quoting breaks every `-Dname=` style tool later.
pub fn validateName(name: []const u8) NameError!void {
    if (name.len == 0) return error.EmptyName;
    if (name.len > max_name_len) return error.NameTooLong;

    switch (name[0]) {
        'a'...'z' => {},
        else => return error.InvalidNameStart,
    }
    for (name[1..]) |ch| {
        switch (ch) {
            'a'...'z', '0'...'9', '_' => {},
            else => return error.InvalidNameChar,
        }
    }
}

/// Derives the default package name from a target directory (`apps/my-app` → `my_app`).
/// Returns `null` when the directory has no usable component (`.`, `/`, `..`).
pub fn defaultName(dir: []const u8) ?[]const u8 {
    var trimmed = dir;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    if (trimmed.len == 0) return null;
    const base = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |slash| trimmed[slash + 1 ..] else trimmed;
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;
    return base;
}

/// `dir` → a name that passes [`validateName`]: lowercase, and every `-`/`.` folded to `_`.
pub fn normalizeName(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    const out = try alloc.alloc(u8, raw.len);
    for (raw, out) |ch, *dest| {
        dest.* = switch (ch) {
            'A'...'Z' => ch + ('a' - 'A'),
            'a'...'z', '0'...'9', '_' => ch,
            else => '_',
        };
    }
    // A name must not start with a digit or an underscore.
    if (out.len > 0 and !(out[0] >= 'a' and out[0] <= 'z')) out[0] = 'a';
    return out;
}

pub const RenderError = Allocator.Error || NameError || error{UnsafeString};

/// Renders every file of the template. The returned slice and all contents live in `alloc`; the
/// order is fixed (and asserted by the tests) so `zts init` is reproducible byte for byte.
pub fn scaffold(alloc: Allocator, options: Options) RenderError![]File {
    try validateName(options.name);
    const files = try alloc.alloc(File, sources.len);
    errdefer alloc.free(files);
    var initialized: usize = 0;
    errdefer for (files[0..initialized]) |file| alloc.free(file.contents);

    for (sources, files) |source, *dest| {
        dest.* = .{
            .path = source.path,
            .contents = try render(alloc, source.body, options),
        };
        initialized += 1;
    }
    return files;
}

/// Validates and escapes a string placed inside a Zig `"..."` literal.
/// Rejects invalid UTF-8, `\n`, `\r`, `\x00`, and all ASCII control characters (`< 0x20`, `0x7f`),
/// and escapes `"` and `\` so breaking out of a ZON/Zig string literal is impossible.
fn writeZigStringEscaped(w: *std.Io.Writer, raw: []const u8) RenderError!void {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.UnsafeString;
    for (raw) |ch| {
        if (ch < 0x20 or ch == 0x7f) return error.UnsafeString;
    }
    for (raw) |ch| {
        switch (ch) {
            '"' => w.writeAll("\\\"") catch return error.OutOfMemory,
            '\\' => w.writeAll("\\\\") catch return error.OutOfMemory,
            else => w.writeByte(ch) catch return error.OutOfMemory,
        }
    }
}

/// The `.z_ts = …` expression: a release archive when the binary knows one, a checkout path
/// otherwise. A published `zts` must never write a path into the user's project — that path is
/// on the machine that built the binary, not on the reader's.
fn writeDependency(w: *std.Io.Writer, options: Options) RenderError!void {
    if (options.zts_url) |url| {
        if (!std.unicode.utf8ValidateSlice(url)) return error.UnsafeString;
        for (url) |ch| if (ch < 0x20 or ch == 0x7f) return error.UnsafeString;
    }
    if (options.zts_hash) |hash| {
        if (!std.unicode.utf8ValidateSlice(hash)) return error.UnsafeString;
        for (hash) |ch| if (ch < 0x20 or ch == 0x7f) return error.UnsafeString;
    }
    if (options.zts_url) |url| {
        if (options.zts_hash) |hash| {
            w.writeAll(".{ .url = \"") catch return error.OutOfMemory;
            try writeZigStringEscaped(w, url);
            w.writeAll("\", .hash = \"") catch return error.OutOfMemory;
            try writeZigStringEscaped(w, hash);
            w.writeAll("\" }") catch return error.OutOfMemory;
            return;
        }
    }
    w.writeAll(".{ .path = \"") catch return error.OutOfMemory;
    try writeZigStringEscaped(w, options.zts_path);
    w.writeAll("\" }") catch return error.OutOfMemory;
}

/// Replaces the `{{…}}` placeholders. Written as a manual scan (not `std.fmt`) because the
/// payload is Zig source full of braces — `{{` means something completely different to `std.fmt`.
pub fn render(alloc: Allocator, body: []const u8, options: Options) RenderError![]u8 {
    try validateName(options.name);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, body, cursor, "{{")) |open| {
        const close = std.mem.indexOfPos(u8, body, open + 2, "}}") orelse break;
        out.writer.writeAll(body[cursor..open]) catch return error.OutOfMemory;
        const token = body[open + 2 .. close];
        if (std.mem.eql(u8, token, "NAME")) {
            out.writer.writeAll(options.name) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, token, "ZTS_PATH")) {
            try writeZigStringEscaped(&out.writer, options.zts_path);
        } else if (std.mem.eql(u8, token, "Z_TS_DEP")) {
            try writeDependency(&out.writer, options);
        } else if (std.mem.eql(u8, token, "FINGERPRINT")) {
            out.writer.print("0x{x:0>16}", .{options.fingerprint}) catch return error.OutOfMemory;
        } else {
            // Unknown tokens are echoed verbatim so a typo shows up in the tests instead of
            // silently deleting a chunk of the template.
            out.writer.writeAll(body[open .. close + 2]) catch return error.OutOfMemory;
        }
        cursor = close + 2;
    }
    out.writer.writeAll(body[cursor..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub const fingerprint_error_text = "invalid fingerprint";

/// Recovers the fingerprint Zig suggests when `build.zig.zon` carries a wrong one:
///
/// ```text
/// build.zig.zon:1:2: error: invalid fingerprint: 0x0; if this is a new or forked package,
/// use this value: 0xe244585b08949903
/// ```
///
/// Only the high 32 bits are validated against the package name; the low half is a fork id, so the
/// value Zig prints can be written back verbatim.
pub fn fingerprintSuggestion(text: []const u8) ?u64 {
    const marker = "use this value: ";
    const at = std.mem.indexOf(u8, text, marker) orelse return null;
    if (std.mem.indexOf(u8, text, fingerprint_error_text) == null) return null;

    var rest = text[at + marker.len ..];
    if (rest.len > 0 and rest[0] == '0' and rest.len > 1 and rest[1] == 'x') rest = rest[2..];
    var len: usize = 0;
    while (len < rest.len and std.ascii.isHex(rest[len])) : (len += 1) {}
    if (len == 0) return null;
    return std.fmt.parseInt(u64, rest[0..len], 16) catch null;
}

/// Rewrites the `.fingerprint` line of a generated `build.zig.zon` in place (textually).
pub fn patchFingerprint(alloc: Allocator, zon: []const u8, fingerprint: u64) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var cursor: usize = 0;
    var patched = false;
    while (std.mem.indexOfPos(u8, zon, cursor, ".fingerprint = ")) |at| {
        out.writer.writeAll(zon[cursor..at]) catch return error.OutOfMemory;
        out.writer.print(".fingerprint = 0x{x:0>16},", .{fingerprint}) catch return error.OutOfMemory;
        const line_end = std.mem.indexOfScalarPos(u8, zon, at, '\n') orelse zon.len;
        cursor = line_end;
        patched = true;
        break;
    }
    if (!patched) return alloc.dupe(u8, zon);
    out.writer.writeAll(zon[cursor..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// The template itself
// ---------------------------------------------------------------------------

const Source = struct { path: []const u8, body: []const u8 };

const sources = [_]Source{
    .{ .path = ".gitignore", .body = gitignore },
    .{ .path = "README.md", .body = readme },
    .{ .path = "build.zig", .body = build_zig },
    .{ .path = "build.zig.zon", .body = build_zon },
    .{ .path = "src/main.zig", .body = main_zig },
    .{ .path = "web/index.html", .body = index_html },
};

const gitignore =
    \\.zig-cache/
    \\zig-out/
    \\dist/
    \\
;

const readme =
    \\# {{NAME}}
    \\
    \\A [ziggurats](https://github.com/umiturtle/Z-Ts) desktop app.
    \\
    \\```bash
    \\zts dev            # serve web/ with rebuild-on-change
    \\zts build          # single executable in zig-out/bin/
    \\zts build --target aarch64-macos
    \\```
    \\
    \\The front end in `web/` is embedded into the binary at build time by the shared
    \\`M5-01` embedder (gzip twins + CSP hashes for inline scripts/styles), so `zts build`
    \\produces one self-contained executable with no asset directory next to it.
    \\
;

const build_zig =
    \\//! Generated by `zts init` (M5-02).
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const strip: ?bool = if (optimize == .small or optimize == .fast) true else null;
    \\    const headless_mock = b.option(bool, "headless-mock", "Override the z_ts headless mock default");
    \\    const dep = b.dependency("z_ts", .{ .target = target, .optimize = optimize, .@"headless-mock" = headless_mock });
    \\
    \\    // `M5-01`: the front end embedder is shared, so drive it through its source file
    \\    // (a build script cannot `@import` a module that lives in another build root).
    \\    const embed_mod = b.createModule(.{
    \\        .root_source_file = dep.builder.path("src/build_tools/embed_main.zig"),
    \\        .target = b.graph.host,
    \\        .optimize = .safe,
    \\    });
    \\    const embed_exe = b.addExecutable(.{ .name = "{{NAME}}_embed", .root_module = embed_mod });
    \\    const embed_run = b.addRunArtifact(embed_exe);
    \\    embed_run.has_side_effects = true;
    \\    embed_run.addArg("--src");
    \\    embed_run.addDirectoryArg(b.path("web"));
    \\    embed_run.addArg("--out");
    \\    const assets_dir = embed_run.addOutputDirectoryArg("frontend");
    \\
    \\    const frontend = b.createModule(.{
    \\        .root_source_file = assets_dir.path(b, "assets_manifest.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .strip = strip,
    \\        .imports = &.{.{ .name = "zts_web", .module = dep.module("zts_web") }},
    \\    });
    \\    if (optimize == .small and target.result.os.tag != .windows) frontend.unwind_tables = .none;
    \\
    \\    const app = b.createModule(.{
    \\        .root_source_file = b.path("src/main.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .strip = strip,
    \\        .imports = &.{.{ .name = "embedded_frontend", .module = frontend }},
    \\    });
    \\    if (optimize == .small and target.result.os.tag != .windows) app.unwind_tables = .none;
    \\    const exe = b.addExecutable(.{ .name = "{{NAME}}", .root_module = app });
    \\    b.installArtifact(exe);
    \\
    \\    // `zts dev` serves web/ from disk and never runs this executable; between full builds it
    \\    // only needs to know whether the Zig side type-checks. A compile step whose emitted binary
    \\    // nobody asks for gets `-fno-emit-bin` in Zig 0.17, skipping code generation, linking
    \\    // and install. `zts build` still uses the `install` step above for the real binary.
    \\    // Decouple `check` from `embed_run` / `embed_exe` with an empty manifest so Zig edits
    \\    // never re-compile or re-run the frontend embedder during `zig build check`.
    \\    const check_assets = b.addWriteFiles();
    \\    const check_manifest = check_assets.add("assets_manifest_check.zig",
    \\        \\const web = @import("zts_web");
    \\        \\pub const entries: []const web.StaticAsset = &.{};
    \\        \\pub const sha256_digests: []const []const u8 = &.{};
    \\        \\pub const gzip_entries: []const ?[]const u8 = &.{};
    \\        \\pub const csp_hashes: []const []const u8 = &.{};
    \\        \\pub const assets: web.Assets = .{ .entries = entries, .gzip_entries = gzip_entries };
    \\        \\
    \\    );
    \\    const check_frontend = b.createModule(.{
    \\        .root_source_file = check_manifest,
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .imports = &.{.{ .name = "zts_web", .module = dep.module("zts_web") }},
    \\    });
    \\    const check_app = b.createModule(.{
    \\        .root_source_file = b.path("src/main.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .imports = &.{.{ .name = "embedded_frontend", .module = check_frontend }},
    \\    });
    \\    const check_exe = b.addExecutable(.{ .name = "{{NAME}}_check", .root_module = check_app });
    \\    const check_step = b.step("check", "Type-check the app without emitting a binary");
    \\    check_step.dependOn(&check_exe.step);
    \\
    \\    const run_cmd = b.addRunArtifact(exe);
    \\    run_cmd.addPassthruArgs();
    \\    b.step("run", "Run the app").dependOn(&run_cmd.step);
    \\
    \\    // `zts build --frontend-only` rebuilds just the embedded front end.
    \\    const frontend_step = b.step("frontend", "Re-embed web/ without compiling the app");
    \\    frontend_step.dependOn(&embed_run.step);
    \\}
    \\
;

const build_zon =
    \\.{
    \\    .name = .{{NAME}},
    \\    .version = "0.1.0",
    \\    .fingerprint = {{FINGERPRINT}},
    \\    .minimum_zig_version = "0.17.1",
    \\    .dependencies = .{
    \\        .z_ts = {{Z_TS_DEP}},
    \\    },
    \\    .paths = .{
    \\        "build.zig",
    \\        "build.zig.zon",
    \\        "src",
    \\        "web",
    \\    },
    \\}
    \\
;

const main_zig =
    \\//! {{NAME}} — generated by `zts init` (M5-02).
    \\//!
    \\//! `embedded_frontend` is produced at build time by the shared embedder, so the asset table
    \\//! below is a compile-time constant: no runtime file IO, no asset directory next to the binary.
    \\const std = @import("std");
    \\const embedded = @import("embedded_frontend");
    \\
    \\pub fn main(init: std.process.Init) !void {
    \\    var buffer: [4096]u8 = undefined;
    \\    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    \\
    \\    try stdout.interface.print("{{NAME}}: {d} embedded assets\n", .{embedded.assets.entries.len});
    \\    for (embedded.assets.entries) |entry| {
    \\        try stdout.interface.print("  {s} ({d} bytes)\n", .{ entry.path, entry.bytes.len });
    \\    }
    \\    try stdout.interface.flush();
    \\}
    \\
;

const index_html =
    \\<!doctype html>
    \\<html lang="en">
    \\  <head>
    \\    <meta charset="utf-8" />
    \\    <meta name="viewport" content="width=device-width, initial-scale=1" />
    \\    <title>{{NAME}}</title>
    \\    <style>
    \\      body { font-family: system-ui, sans-serif; margin: 4rem; }
    \\      code { background: #eee; padding: 0.1rem 0.3rem; border-radius: 4px; }
    \\    </style>
    \\  </head>
    \\  <body>
    \\    <h1>{{NAME}}</h1>
    \\    <p>Edit <code>web/index.html</code>, then run <code>zts dev</code>.</p>
    \\    <script>
    \\      // Inline scripts (and the <style> above) are CSP-hashed by the M5-01 embedder.
    \\      console.log("{{NAME}} booted");
    \\    </script>
    \\  </body>
    \\</html>
    \\
;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "validateName accepts the documented alphabet and rejects everything else" {
    for ([_][]const u8{ "app", "demo_app", "a1", "x_9" }) |name| try validateName(name);
    try testing.expectError(error.EmptyName, validateName(""));
    try testing.expectError(error.InvalidNameStart, validateName("Demo"));
    try testing.expectError(error.InvalidNameStart, validateName("1app"));
    try testing.expectError(error.InvalidNameStart, validateName("_app"));
    try testing.expectError(error.InvalidNameChar, validateName("my-app"));
    try testing.expectError(error.InvalidNameChar, validateName("my.app"));
    try testing.expectError(error.InvalidNameChar, validateName("appé"));

    const too_long: [max_name_len + 1]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, validateName(&too_long));
    try validateName(too_long[0..max_name_len]);
}

test "defaultName takes the last directory component and normalizes it" {
    try testing.expectEqualStrings("demo", defaultName("apps/demo").?);
    try testing.expectEqualStrings("demo", defaultName("apps/demo/").?);
    try testing.expectEqualStrings("demo", defaultName("demo").?);
    try testing.expect(defaultName(".") == null);
    try testing.expect(defaultName("./") == null);
    try testing.expect(defaultName("..") == null);
    try testing.expect(defaultName("") == null);
    try testing.expect(defaultName("/") == null);
}

test "normalizeName folds case and separators into a valid package name" {
    const cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = "MyApp", .expected = "myapp" },
        .{ .raw = "my-app", .expected = "my_app" },
        .{ .raw = "1cool", .expected = "acool" },
        .{ .raw = "ok_name", .expected = "ok_name" },
    };
    for (cases) |case| {
        const name = try normalizeName(testing.allocator, case.raw);
        defer testing.allocator.free(name);
        try testing.expectEqualStrings(case.expected, name);
        try validateName(name);
    }
}

test "scaffold is deterministic and every placeholder is substituted" {
    const options: Options = .{ .name = "demo_app", .zts_path = "/src/Z-Ts" };
    const files = try scaffold(testing.allocator, options);
    defer {
        for (files) |file| testing.allocator.free(file.contents);
        testing.allocator.free(files);
    }

    const expected_paths = [_][]const u8{ ".gitignore", "README.md", "build.zig", "build.zig.zon", "src/main.zig", "web/index.html" };
    try testing.expectEqual(expected_paths.len, files.len);
    for (files, expected_paths) |file, expected| try testing.expectEqualStrings(expected, file.path);

    for (files) |file| {
        try testing.expect(std.mem.indexOf(u8, file.contents, "{{") == null);
        try testing.expect(file.contents.len > 0);
    }

    // Spot-check the substitutions that actually build the project.
    const zon = files[3].contents;
    try testing.expect(std.mem.indexOf(u8, zon, ".name = .demo_app,") != null);
    try testing.expect(std.mem.indexOf(u8, zon, ".path = \"/src/Z-Ts\"") != null);
    try testing.expect(std.mem.indexOf(u8, zon, ".fingerprint = 0x0000000000000000,") != null);

    const build_zig_source = files[2].contents;
    try testing.expect(std.mem.indexOf(u8, build_zig_source, "embed_main.zig") != null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, "embedded_frontend") != null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, ".name = \"demo_app_embed\"") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, build_zig_source, ".strip = strip"));
    try testing.expect(std.mem.indexOf(u8, build_zig_source, "if (optimize == .small and target.result.os.tag != .windows) frontend.unwind_tables = .none;") != null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, "if (optimize == .small and target.result.os.tag != .windows) app.unwind_tables = .none;") != null);
    // `zts dev` looks for this step via `zig build --list-steps`; without it, the dev loop would
    // silently fall back to a full build (slower, but still correct).
    try testing.expect(std.mem.indexOf(u8, build_zig_source, "b.step(\"check\"") != null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, ".name = \"demo_app_check\"") != null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, ".optimize = .safe") != null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, ".optimize = .debug") == null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, "check_app") != null);
    try testing.expect(std.mem.indexOf(u8, build_zig_source, "assets_manifest_check.zig") != null);

    try testing.expect(std.mem.indexOf(u8, files[5].contents, "demo_app booted") != null);
}

test "a release dependency replaces the checkout path" {
    // What a `zts` built for a release emits: the project can be built on a machine that has
    // never seen the ziggurats checkout.
    const files = try scaffold(testing.allocator, .{
        .name = "demo_app",
        .zts_url = "https://github.com/umiturtle/ZigguraTs/releases/download/v0.2.0/z_ts-0.2.0.tar.gz",
        .zts_hash = "z_ts-0.2.0-AAAA",
    });
    // One defer, contents before the array: two separate defers would free the array first and
    // then read its (freed) elements.
    defer {
        for (files) |file| testing.allocator.free(file.contents);
        testing.allocator.free(files);
    }

    const zon = files[3].contents;
    try testing.expect(std.mem.indexOf(u8, zon, ".z_ts = .{ .url = \"https://github.com/umiturtle/ZigguraTs/releases/download/v0.2.0/z_ts-0.2.0.tar.gz\", .hash = \"z_ts-0.2.0-AAAA\" }") != null);
    try testing.expect(std.mem.indexOf(u8, zon, ".path =") == null);

    // A half-specified release (url without hash) falls back to the path form rather than emitting
    // a `build.zig.zon` Zig cannot load.
    const partial = try scaffold(testing.allocator, .{ .name = "demo_app", .zts_url = "https://example.invalid/z_ts.tar.gz" });
    defer {
        for (partial) |file| testing.allocator.free(file.contents);
        testing.allocator.free(partial);
    }
    try testing.expect(std.mem.indexOf(u8, partial[3].contents, ".path = \"../Z-Ts\"") != null);
}

test "scaffold output is byte-identical across runs" {
    const options: Options = .{ .name = "app" };
    const first = try scaffold(testing.allocator, options);
    const second = try scaffold(testing.allocator, options);
    defer for ([_]@TypeOf(first){ first, second }) |files| {
        for (files) |file| testing.allocator.free(file.contents);
        testing.allocator.free(files);
    };

    for (first, second) |a, b| try testing.expectEqualStrings(a.contents, b.contents);
}

test "fingerprintSuggestion extracts the value Zig prints for a wrong fingerprint" {
    const sample =
        \\build.zig.zon:1:2: error: invalid fingerprint: 0x0; if this is a new or forked package, use this value: 0xe244585b08949903
        \\.{
        \\ ^
        \\
    ;
    try testing.expectEqual(@as(u64, 0xe244585b08949903), fingerprintSuggestion(sample).?);

    // Zig prints the same sentence without the `0x` prefix in some versions.
    try testing.expectEqual(@as(u64, 0xdeadbeef), fingerprintSuggestion("invalid fingerprint: 0x1; use this value: deadbeef\n").?);

    // Unrelated errors must never be mistaken for a fingerprint.
    try testing.expect(fingerprintSuggestion("error: file not found\n") == null);
    try testing.expect(fingerprintSuggestion("invalid fingerprint: 0x0\n") == null);
    try testing.expect(fingerprintSuggestion("invalid fingerprint; use this value: nonsense\n") == null);
}

test "patchFingerprint rewrites only the fingerprint line" {
    const zon = try scaffold(testing.allocator, .{ .name = "app" });
    defer {
        for (zon) |file| testing.allocator.free(file.contents);
        testing.allocator.free(zon);
    }

    const patched = try patchFingerprint(testing.allocator, zon[3].contents, 0xe244585b08949903);
    defer testing.allocator.free(patched);

    try testing.expect(std.mem.indexOf(u8, patched, ".fingerprint = 0xe244585b08949903,") != null);
    try testing.expect(std.mem.indexOf(u8, patched, "0x0000000000000000") == null);
    // Everything else is untouched.
    try testing.expect(std.mem.indexOf(u8, patched, ".name = .app,") != null);
    try testing.expectEqual(zon[3].contents.len, patched.len);
}

test "patchFingerprint leaves a zon without a fingerprint line alone" {
    const zon = "pub const x = 1;\n";
    const patched = try patchFingerprint(testing.allocator, zon, 42);
    defer testing.allocator.free(patched);
    try testing.expectEqualStrings(zon, patched);
}

test "render echoes unknown tokens instead of dropping them" {
    const rendered = try render(testing.allocator, "a {{nope}} b {{NAME}}", .{ .name = "app" });
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings("a {{nope}} b app", rendered);
}

test "Item #4: build.zig.zon prevents Zig string-literal injection across zts_path, zts_url, and zts_hash" {
    const alloc = testing.allocator;

    // Control chars (\n, \r, \x00, \x1b, \x7f) are rejected cleanly.
    for ([_][]const u8{ "a\nb", "a\rb", "a\x00b", "a\x1bb", "a\x7fb" }) |bad| {
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_path = bad }));
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_url = bad, .zts_hash = "h" }));
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_url = "https://u", .zts_hash = bad }));
        try testing.expectError(error.UnsafeString, render(alloc, "{{ZTS_PATH}}", .{ .name = "app", .zts_path = bad }));
    }

    // Invalid UTF-8 sequences are rejected cleanly (Zig string literals require valid UTF-8).
    for ([_][]const u8{ "\xff", "a\xc3\x28b", "\xe2\x82", "ok\x80" }) |bad_utf8| {
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_path = bad_utf8 }));
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_url = bad_utf8, .zts_hash = "h" }));
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_url = "https://u", .zts_hash = bad_utf8 }));
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_url = bad_utf8 }));
        try testing.expectError(error.UnsafeString, scaffold(alloc, .{ .name = "app", .zts_hash = bad_utf8 }));
        try testing.expectError(error.UnsafeString, render(alloc, "{{ZTS_PATH}}", .{ .name = "app", .zts_path = bad_utf8 }));
    }
    // Valid multi-byte UTF-8 remains accepted.
    const utf8_files = try scaffold(alloc, .{ .name = "app", .zts_path = "../日本語/Z-Ts" });
    defer {
        for (utf8_files) |f| alloc.free(f.contents);
        alloc.free(utf8_files);
    }
    try testing.expect(std.mem.indexOf(u8, utf8_files[3].contents, "../日本語/Z-Ts") != null);

    // Quotes and trailing backslashes are escaped so they cannot break out of "..." into ZON syntax.
    const files_path = try scaffold(alloc, .{
        .name = "app",
        .zts_path = "evil\", .injected = .{ .path = \"pwn\" } //\\",
    });
    defer {
        for (files_path) |f| alloc.free(f.contents);
        alloc.free(files_path);
    }
    const zon_path_z = try alloc.allocSentinel(u8, files_path[3].contents.len, 0);
    defer alloc.free(zon_path_z);
    @memcpy(zon_path_z, files_path[3].contents);
    var tree_path = try std.zig.Ast.parse(alloc, zon_path_z, .{ .mode = .zon });
    defer tree_path.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), tree_path.errors.len);
    var tok = std.zig.Tokenizer.init(zon_path_z);
    while (true) {
        const t = tok.next();
        if (t.tag == .eof) break;
        if (t.tag == .identifier) {
            try testing.expect(!std.mem.eql(u8, zon_path_z[t.loc.start..t.loc.end], "injected"));
        }
    }

    const files_rel = try scaffold(alloc, .{
        .name = "app",
        .zts_url = "https://example.com/a\", .injected = \"1\\",
        .zts_hash = "h\", .injected2 = \"2\\",
    });
    defer {
        for (files_rel) |f| alloc.free(f.contents);
        alloc.free(files_rel);
    }
    const zon_rel_z = try alloc.allocSentinel(u8, files_rel[3].contents.len, 0);
    defer alloc.free(zon_rel_z);
    @memcpy(zon_rel_z, files_rel[3].contents);
    var tree_rel = try std.zig.Ast.parse(alloc, zon_rel_z, .{ .mode = .zon });
    defer tree_rel.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), tree_rel.errors.len);
    try testing.expect(std.mem.indexOf(u8, files_rel[3].contents, "\\\"") != null);
    try testing.expect(std.mem.indexOf(u8, files_rel[3].contents, "\\\\") != null);
}

fn parsePubConstName(line: []const u8) ?[]const u8 {
    const prefix = "pub const ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
    return if (end > 0) rest[0..end] else null;
}

fn appendUniqueName(alloc: Allocator, list: *std.ArrayList([]const u8), name: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    try list.append(alloc, name);
}

fn containsAllExact(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a) |item| {
        var found = false;
        for (b) |other| {
            if (std.mem.eql(u8, item, other)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

test "PR #136: assets_manifest_check.zig stub declarations match assets.zig emitted manifest" {
    const alloc = testing.allocator;
    const expected = [_][]const u8{ "entries", "sha256_digests", "gzip_entries", "csp_hashes", "assets" };

    // Extract the stub from `build_zig` and parse every `pub const <name>` declaration.
    const start_marker = "add(\"assets_manifest_check.zig\",";
    const start_idx = std.mem.indexOf(u8, build_zig, start_marker) orelse return error.TestUnexpectedResult;
    const end_idx = std.mem.indexOfPos(u8, build_zig, start_idx, "\n    );") orelse return error.TestUnexpectedResult;
    const stub_block = build_zig[start_idx + start_marker.len .. end_idx];

    var stub_decls: std.ArrayList([]const u8) = .empty;
    defer stub_decls.deinit(alloc);
    var stub_lines = std.mem.splitScalar(u8, stub_block, '\n');
    while (stub_lines.next()) |raw_line| {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "\\\\")) continue;
        if (parsePubConstName(trimmed[2..])) |decl_name| {
            try appendUniqueName(alloc, &stub_decls, decl_name);
        }
    }
    try testing.expectEqual(expected.len, stub_decls.items.len);
    for (expected, stub_decls.items) |exp, got| {
        try testing.expectEqualStrings(exp, got);
    }

    // When `src/build_tools/assets.zig` is readable relative to cwd, verify exact set equality.
    const assets_src = std.Io.Dir.cwd().readFileAlloc(testing.io, "src/build_tools/assets.zig", alloc, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer alloc.free(assets_src);

    const fn_start = std.mem.indexOf(u8, assets_src, "pub fn renderManifest(") orelse return error.TestUnexpectedResult;
    const fn_end = std.mem.indexOfPos(u8, assets_src, fn_start, "\n}\n") orelse return error.TestUnexpectedResult;
    const render_body = assets_src[fn_start..fn_end];

    var emitted_decls: std.ArrayList([]const u8) = .empty;
    defer emitted_decls.deinit(alloc);
    var asset_lines = std.mem.splitScalar(u8, render_body, '\n');
    while (asset_lines.next()) |raw_line| {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "\\\\")) continue;
        if (parsePubConstName(trimmed[2..])) |decl_name| {
            try appendUniqueName(alloc, &emitted_decls, decl_name);
        }
    }
    try testing.expect(containsAllExact(stub_decls.items, emitted_decls.items));
}
