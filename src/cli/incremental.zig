//! `M5-17` — incremental rebuild decisions for `zts dev`.
//!
//! A Zig edit used to run a full `zig build` (semantic analysis, self-hosted codegen, link and
//! install) even though the dev preview
//! serves `web/` from disk and never runs that executable. Three cheap mechanisms decide what is
//! actually needed before a process is spawned:
//!
//! * **A dependency graph** of relative `@import` / `@embedFile` edges from the app root. A file
//!   that is not reachable from the root cannot affect the compiled program, so its edits neither
//!   rebuild nor reload the page. Anything the graph cannot prove falls back to a full build.
//! * **Check-only build steps.** A `std.Build` compile step whose emitted binary nobody asks for is
//!   compiled with `-fno-emit-bin` (semantic analysis, no codegen/link). `zts dev` only needs to
//!   know whether the Zig side type-checks, so this is enough between full builds.
//! * **Build-graph dirty flags.** `build.zig` / `build.zig.zon` changes invalidate the cached step
//!   list and force a full build; a missing `check` step falls back to a full build too.
//!
//! Content-hash dirty flags live in `devserver.Snapshot`; this module consumes its diff.
//! Deliberately pure: no process is started here (except `hasCheckStep`, which is called once), so
//! every branch of `plan` is unit-testable without a Zig toolchain.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const devserver = @import("devserver.zig");

/// What `zts dev` should do after a rescan. `skip` deliberately does not bump the reload counter:
/// nothing the browser can see changed.
pub const Mode = enum { none, skip, css, assets, check, full };

/// Largest source file we parse for imports. Bigger than any hand-written Zig file; a generated
/// blob is treated as unresolvable (and therefore forces a conservative full build).
const max_source_bytes = 8 * 1024 * 1024;

const PathBuf = struct {
    buf: [Io.Dir.max_path_bytes]u8 = undefined,
    owned: ?[]u8 = null,

    fn format(self: *PathBuf, gpa: Allocator, dir: []const u8, rel: []const u8) ![]const u8 {
        if (dir.len + 1 + rel.len <= self.buf.len) {
            return std.fmt.bufPrint(&self.buf, "{s}/{s}", .{ dir, rel }) catch unreachable;
        }
        const alloced = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, rel });
        self.owned = alloced;
        return alloced;
    }

    fn deinit(self: *PathBuf, gpa: Allocator) void {
        if (self.owned) |p| gpa.free(p);
    }
};

/// Project-relative files reachable from the app's root source file.
pub const Graph = struct {
    gpa: Allocator,
    files: std.StringHashMapUnmanaged(void) = .empty,
    /// False when any import could not be resolved. Callers must then never skip a rebuild:
    /// a slow build is always preferable to a stale page.
    complete: bool = true,

    pub fn deinit(self: *Graph) void {
        var it = self.files.iterator();
        while (it.next()) |entry| self.gpa.free(entry.key_ptr.*);
        self.files.deinit(self.gpa);
    }

    /// `root` is project-relative (`src/main.zig`). `project_dir` is prepended for every read.
    /// The walk is breadth-first with a visited set, so import cycles terminate.
    pub fn build(gpa: Allocator, io: Io, project_dir: []const u8, root: []const u8) !Graph {
        // Temporary queued `.zig` paths live in `arena`; file contents and per-spec buffers are
        // freed via `gpa` on each iteration so large trees do not pile up in the arena.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var self: Graph = .{ .gpa = gpa };
        errdefer self.deinit();

        var scanned: std.StringHashMapUnmanaged(void) = .empty;
        defer scanned.deinit(arena);

        var queue: std.ArrayListUnmanaged([]const u8) = .empty;
        defer queue.deinit(arena);
        try queue.append(arena, try arena.dupe(u8, root));

        const cwd = Io.Dir.cwd();
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const path = queue.items[cursor];
            if (scanned.contains(path)) continue;
            try scanned.put(arena, path, {});
            if (!self.files.contains(path)) {
                try self.files.ensureUnusedCapacity(gpa, 1);
                self.files.putAssumeCapacity(try gpa.dupe(u8, path), {});
            }

            const bytes = blk: {
                var full_buf: PathBuf = .{};
                defer full_buf.deinit(gpa);
                const full = try full_buf.format(gpa, project_dir, path);
                break :blk cwd.readFileAlloc(io, full, gpa, .limited(max_source_bytes)) catch {
                    self.complete = false;
                    continue;
                };
            };
            defer gpa.free(bytes);

            var scanner = ImportScanner{ .bytes = bytes, .gpa = gpa };
            while (try scanner.next()) |spec| {
                defer spec.deinit(gpa);
                const resolved = resolveImport(gpa, path, spec.name, spec.is_file) catch {
                    self.complete = false;
                    continue;
                };
                defer if (resolved.path) |p| gpa.free(p);
                // A build-system package import has no project file to walk.
                const candidate = resolved.path orelse continue;
                if (spec.is_file) {
                    if (!self.files.contains(candidate)) {
                        try self.files.ensureUnusedCapacity(gpa, 1);
                        var embed_buf: PathBuf = .{};
                        defer embed_buf.deinit(gpa);
                        const embed_full = try embed_buf.format(gpa, project_dir, candidate);
                        if (cwd.statFile(io, embed_full, .{})) |_| {} else |_| {
                            self.complete = false;
                        }
                        self.files.putAssumeCapacity(try gpa.dupe(u8, candidate), {});
                    }
                    continue;
                }
                if (!scanned.contains(candidate)) {
                    try queue.append(arena, try arena.dupe(u8, candidate));
                }
            }
        }
        return self;
    }

    pub fn isRelevant(self: *const Graph, path: []const u8) bool {
        return self.files.contains(path);
    }
};

const Spec = struct {
    name: []const u8,
    /// `@embedFile` always names a file; `@import` only when it looks like a path.
    is_file: bool,
    owned: bool = false,

    fn deinit(self: Spec, gpa: Allocator) void {
        if (self.owned) gpa.free(self.name);
    }
};

/// Finds `@import("…")` / `@embedFile("…")` string literals outside comments and literals.
/// False positives inside strings or comments would make the graph look incomplete (which would
/// silently disable the fast path).
const ImportScanner = struct {
    bytes: []const u8,
    gpa: Allocator,
    cursor: usize = 0,

    fn skipQuoted(bytes: []const u8, cursor: *usize, quote: u8) void {
        cursor.* += 1;
        while (cursor.* < bytes.len) {
            const ch = bytes[cursor.*];
            cursor.* += 1;
            if (ch == quote or ch == '\n') return;
            if (ch == '\\' and cursor.* < bytes.len and bytes[cursor.*] != '\n') {
                cursor.* += 1;
            }
        }
    }

    fn next(self: *ImportScanner) Allocator.Error!?Spec {
        while (self.cursor < self.bytes.len) {
            const c = self.bytes[self.cursor];
            if (c == '/' and self.cursor + 1 < self.bytes.len) {
                if (self.bytes[self.cursor + 1] == '/') {
                    if (std.mem.indexOfScalarPos(u8, self.bytes, self.cursor + 2, '\n')) |nl| {
                        self.cursor = nl + 1;
                    } else {
                        self.cursor = self.bytes.len;
                    }
                    continue;
                }
                if (self.bytes[self.cursor + 1] == '*') {
                    if (std.mem.indexOfPos(u8, self.bytes, self.cursor + 2, "*/")) |end| {
                        self.cursor = end + 2;
                    } else {
                        self.cursor = self.bytes.len;
                    }
                    continue;
                }
            }
            if (c == '\\' and self.cursor + 1 < self.bytes.len and self.bytes[self.cursor + 1] == '\\') {
                if (std.mem.indexOfScalarPos(u8, self.bytes, self.cursor + 2, '\n')) |nl| {
                    self.cursor = nl + 1;
                } else {
                    self.cursor = self.bytes.len;
                }
                continue;
            }
            if (c == '"' or c == '\'') {
                skipQuoted(self.bytes, &self.cursor, c);
                continue;
            }
            if (c == '@') {
                if (self.cursor + 1 < self.bytes.len and self.bytes[self.cursor + 1] == '"') {
                    self.cursor += 1;
                    skipQuoted(self.bytes, &self.cursor, '"');
                    continue;
                }
                const is_import = std.mem.startsWith(u8, self.bytes[self.cursor..], "@import(");
                const is_embed = !is_import and std.mem.startsWith(u8, self.bytes[self.cursor..], "@embedFile(");
                if (is_import or is_embed) {
                    self.cursor += if (is_import) "@import(".len else "@embedFile(".len;
                    while (self.cursor < self.bytes.len and
                        (self.bytes[self.cursor] == ' ' or self.bytes[self.cursor] == '\t' or
                            self.bytes[self.cursor] == '\r' or self.bytes[self.cursor] == '\n'))
                    {
                        self.cursor += 1;
                    }
                    if (self.cursor >= self.bytes.len or self.bytes[self.cursor] != '"') continue;
                    self.cursor += 1;
                    const str_start = self.cursor;
                    const hit = std.mem.indexOfAnyPos(u8, self.bytes, str_start, "\n\"\\") orelse {
                        self.cursor = self.bytes.len;
                        return null;
                    };
                    if (self.bytes[hit] == '\n') {
                        self.cursor = hit + 1;
                        continue;
                    }
                    if (self.bytes[hit] == '"') {
                        self.cursor = hit + 1;
                        return .{ .name = self.bytes[str_start..hit], .is_file = is_embed, .owned = false };
                    }
                    var value: std.ArrayListUnmanaged(u8) = .empty;
                    errdefer value.deinit(self.gpa);
                    try value.appendSlice(self.gpa, self.bytes[str_start..hit]);
                    self.cursor = hit;
                    var closed = false;
                    while (self.cursor < self.bytes.len) {
                        const ch = self.bytes[self.cursor];
                        self.cursor += 1;
                        if (ch == '"') {
                            closed = true;
                            break;
                        }
                        if (ch == '\n') break;
                        if (ch == '\\') {
                            if (self.cursor >= self.bytes.len) break;
                            const escaped = self.bytes[self.cursor];
                            self.cursor += 1;
                            if (escaped == '\n') break;
                            // Zig string escapes that matter for a path: a literal quote/backslash/slash.
                            try value.append(self.gpa, switch (escaped) {
                                'n' => '\n',
                                'r' => '\r',
                                't' => '\t',
                                else => escaped,
                            });
                            continue;
                        }
                        try value.append(self.gpa, ch);
                    }
                    if (!closed) {
                        value.deinit(self.gpa);
                        continue;
                    }
                    return .{ .name = try value.toOwnedSlice(self.gpa), .is_file = is_embed, .owned = true };
                }
            }
            self.cursor += 1;
        }
        return null;
    }
};

const Resolved = struct {
    /// `null` means "a build-system package import, not a project file".
    path: ?[]const u8,
};

/// Normalises `dir + spec` into a project-relative POSIX path. Returns `path == null` for package
/// imports (`@import("std")`, `@import("embedded_frontend")`), and an error for a path that escapes
/// the project — the caller then marks the graph incomplete.
fn resolveImport(gpa: Allocator, from_file: []const u8, spec: []const u8, is_file: bool) !Resolved {
    const looks_like_path = std.mem.indexOfScalar(u8, spec, '/') != null or
        std.mem.endsWith(u8, spec, ".zig") or std.mem.startsWith(u8, spec, ".");
    if (!is_file and !looks_like_path) return .{ .path = null };

    const dir = std.fs.path.dirname(from_file) orelse "";
    const joined = if (dir.len == 0)
        try gpa.dupe(u8, spec)
    else
        try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, spec });
    defer gpa.free(joined);

    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, joined, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return error.EscapesProject;
            _ = parts.pop();
        } else {
            try parts.append(gpa, part);
        }
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    for (parts.items, 0..) |part, i| {
        if (i > 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, part);
    }
    return .{ .path = try out.toOwnedSlice(gpa) };
}

pub fn isBuildFile(path: []const u8) bool {
    return std.mem.eql(u8, path, "build.zig") or std.mem.eql(u8, path, "build.zig.zon");
}

/// A project that links native libraries can fail at *link* time, which `-fno-emit-bin` does not
/// exercise. Those projects keep full builds; the pure-Zig template generated by `zts init` does
/// not hit either marker. Reading one small file at startup is cheaper than a false green.
pub fn needsFullBuild(gpa: Allocator, io: Io, project_dir: []const u8) bool {
    const path = std.fmt.allocPrint(gpa, "{s}/build.zig", .{project_dir}) catch return true;
    defer gpa.free(path);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024 * 1024)) catch return true;
    defer gpa.free(bytes);
    return std.mem.indexOf(u8, bytes, "linkSystemLibrary") != null or
        std.mem.indexOf(u8, bytes, "link_libc = true") != null or
        std.mem.indexOf(u8, bytes, "addObject") != null;
}

/// True when `zig build --list-steps` advertises a `check` step. Called once at startup and again
/// whenever a build file changes. Any error means "assume no" → full build, which is always safe.
pub fn hasCheckStep(gpa: Allocator, io: Io, zig_path: []const u8, dir: []const u8) bool {
    const result = std.process.run(gpa, io, .{
        .argv = &.{ zig_path, "build", "--list-steps" },
        .cwd = .{ .path = dir },
    }) catch return false;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) return false;

    return listStepsHasCheck(result.stdout);
}

/// Pure parser for `zig build --list-steps`, so the detection is unit-testable without a compiler.
pub fn listStepsHasCheck(stdout: []const u8) bool {
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        const end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
        if (std.mem.eql(u8, trimmed[0..end], "check")) return true;
    }
    return false;
}

/// Decides what a rescan should do. `structural` are paths that appeared or disappeared (from
/// `Snapshot.structural`); those under `src/` can change the module graph in ways a diff of
/// contents cannot, so they force a full build.
pub fn plan(
    changed: []const []const u8,
    structural: []const []const u8,
    graph: *const Graph,
    check_step: bool,
) Mode {
    var web: [256][]const u8 = undefined;
    var web_len: usize = 0;
    var web_overflow = false;
    var src_changed = false;
    var src_relevant = false;

    for (structural) |path| {
        if (isBuildFile(path) or std.mem.startsWith(u8, path, "src/")) return .full;
    }
    for (changed) |path| {
        if (isBuildFile(path)) return .full;
        if (std.mem.startsWith(u8, path, "src/")) {
            src_changed = true;
            if (graph.isRelevant(path)) src_relevant = true;
            continue;
        }
        if (web_len < web.len) {
            web[web_len] = path;
            web_len += 1;
        } else {
            web_overflow = true;
        }
    }

    if (src_changed) {
        if (!graph.complete) return .full;
        if (!src_relevant) return .skip;
        return if (check_step) .check else .full;
    }
    if (web_len == 0) return .none;
    if (web_overflow) return .assets; // too many to classify individually; a reload is safe
    return switch (devserver.Change.classify(web[0..web_len])) {
        .css => .css,
        .assets => .assets,
        // `src/` paths were filtered out above, so `.source` cannot occur here.
        .none, .source => .none,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "resolveImport normalises relatives and distinguishes package imports" {
    const gpa = testing.allocator;
    {
        const r = try resolveImport(gpa, "src/main.zig", "util.zig", false);
        defer if (r.path) |p| gpa.free(p);
        try testing.expectEqualStrings("src/util.zig", r.path.?);
    }
    {
        const r = try resolveImport(gpa, "src/app/main.zig", "../shared/x.zig", false);
        defer if (r.path) |p| gpa.free(p);
        try testing.expectEqualStrings("src/shared/x.zig", r.path.?);
    }
    {
        const r = try resolveImport(gpa, "src/main.zig", "data.txt", true);
        defer if (r.path) |p| gpa.free(p);
        try testing.expectEqualStrings("src/data.txt", r.path.?);
    }
    {
        const r = try resolveImport(gpa, "src/main.zig", "embedded_frontend", false);
        defer if (r.path) |p| gpa.free(p);
        try testing.expect(r.path == null);
    }
    try testing.expectError(error.EscapesProject, resolveImport(gpa, "src/main.zig", "../../outside.zig", false));
}

test "ImportScanner ignores comments and finds both import forms" {
    const src =
        \\// @import("commented.zig")
        \\/* @import("block.zig") */
        \\const a = @import("real.zig");
        \\const b = @embedFile("data.bin");
        \\const pkg = @import("zts_web");
        \\const c = @import( "spaced.zig" );
    ;
    var scanner = ImportScanner{ .bytes = src, .gpa = testing.allocator };
    var found: [8][]const u8 = undefined;
    var n: usize = 0;
    defer for (found[0..n]) |name| testing.allocator.free(name);
    while (try scanner.next()) |spec| {
        defer spec.deinit(testing.allocator);
        try testing.expect(!spec.owned);
        found[n] = try testing.allocator.dupe(u8, spec.name);
        n += 1;
    }
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expectEqualStrings("real.zig", found[0]);
    try testing.expectEqualStrings("data.bin", found[1]);
    try testing.expectEqualStrings("zts_web", found[2]);
    try testing.expectEqualStrings("spaced.zig", found[3]);
}

test "ImportScanner ignores string, char, multiline and quoted-identifier literals" {
    const src =
        \\const s1 = "@import(\"ghost1.zig\")";
        \\const s2 = "tail\\" ++ @import("real1.zig");
        \\const s3 = "escaped \" @embedFile(\"ghost2.bin\") \\";
        \\const ch1 = '"';
        \\const after_quote_char = @import("real2.zig");
        \\const ch2 = '\'';
        \\const ch3 = '\\';
        \\const ch4 = '@';
        \\const ml =
        \\    \\const fake = @import("ghost3.zig");
        \\    \\const quote_open = "
        \\;
        \\const @"@import(\"ghost4.zig\")" = 1;
        \\const real3 = @import("real3.zig");
    ;
    var scanner = ImportScanner{ .bytes = src, .gpa = testing.allocator };
    var found: [8][]const u8 = undefined;
    var n: usize = 0;
    defer for (found[0..n]) |name| testing.allocator.free(name);
    while (try scanner.next()) |spec| {
        defer spec.deinit(testing.allocator);
        found[n] = try testing.allocator.dupe(u8, spec.name);
        n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("real1.zig", found[0]);
    try testing.expectEqualStrings("real2.zig", found[1]);
    try testing.expectEqualStrings("real3.zig", found[2]);
}

test "ImportScanner uses zero-copy slices for plain paths and frees escaped/EOF specs" {
    const src =
        \\const plain = @import("plain/mod.zig");
        \\const esc = @embedFile("dir\\asset\t.bin");
    ;
    var scanner = ImportScanner{ .bytes = src, .gpa = testing.allocator };

    const first = (try scanner.next()).?;
    defer first.deinit(testing.allocator);
    try testing.expect(!first.owned);
    try testing.expect(!first.is_file);
    try testing.expectEqualStrings("plain/mod.zig", first.name);
    try testing.expect(@intFromPtr(first.name.ptr) >= @intFromPtr(src.ptr));
    try testing.expect(@intFromPtr(first.name.ptr) < @intFromPtr(src.ptr) + src.len);

    const second = (try scanner.next()).?;
    defer second.deinit(testing.allocator);
    try testing.expect(second.owned);
    try testing.expect(second.is_file);
    try testing.expectEqualStrings("dir\\asset\t.bin", second.name);
    try testing.expect((try scanner.next()) == null);

    // Unterminated strings at EOF (both plain and escaped) must return null with 0 leaks.
    var eof_plain = ImportScanner{ .bytes = "const x = @import(\"unclosed", .gpa = testing.allocator };
    try testing.expect((try eof_plain.next()) == null);

    var eof_esc = ImportScanner{ .bytes = "const x = @import(\"a\\\\unclosed", .gpa = testing.allocator };
    try testing.expect((try eof_esc.next()) == null);

    var eof_trailing_slash = ImportScanner{ .bytes = "const x = @import(\"a\\", .gpa = testing.allocator };
    try testing.expect((try eof_trailing_slash.next()) == null);

    // Unterminated literals must stop at '\n' without eating subsequent lines or flipping quote parity.
    const newline_src =
        "const a = @import(\"foo\n" ++
        "const b = @import(\"bar.zig\");\n" ++
        "const c = @import(\"a\\\\b\n" ++
        "const d = @import(\"baz.zig\");\n" ++
        "const e = @import(\"a\\\n" ++
        "const f = @import(\"qux.zig\");\n";
    var nl_scan = ImportScanner{ .bytes = newline_src, .gpa = testing.allocator };
    for ([_][]const u8{ "bar.zig", "baz.zig", "qux.zig" }) |expected| {
        const s = (try nl_scan.next()).?;
        defer s.deinit(testing.allocator);
        try testing.expectEqualStrings(expected, s.name);
    }
    try testing.expect((try nl_scan.next()) == null);

    // OOM while decoding an escaped path must propagate instead of returning null.
    var fail_alloc = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var oom_scan = ImportScanner{ .bytes = "const x = @import(\"a\\\\b.zig\");", .gpa = fail_alloc.allocator() };
    try testing.expectError(error.OutOfMemory, oom_scan.next());
}

test "Graph tracks [USER_0] assets without scanning their bytes and flags missing assets" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data =
        \\const asset = @embedFile("asset.txt");
    });
    // The embedded text happens to contain `@import`, which is data, not Zig source.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/asset.txt", .data =
        \\const fake = @import("nope.zig");
    });

    const root_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root_dir);
    var graph = try Graph.build(testing.allocator, io, root_dir, "src/main.zig");
    defer graph.deinit();

    try testing.expect(graph.complete);
    try testing.expect(graph.isRelevant("src/main.zig"));
    try testing.expect(graph.isRelevant("src/asset.txt"));
    try testing.expect(!graph.isRelevant("src/nope.zig"));

    try tmp.dir.deleteFile(io, "src/asset.txt");
    var incomplete = try Graph.build(testing.allocator, io, root_dir, "src/main.zig");
    defer incomplete.deinit();
    try testing.expect(!incomplete.complete);
}

test "Graph scans transitive deps when a file is both @embedFile'd and @import'ed and never hides OOM" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data =
        \\const raw = @embedFile("foo.zig");
        \\const mod = @import("foo.zig");
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/foo.zig", .data =
        \\const bar = @import("bar.zig");
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/bar.zig", .data = "pub const v = 1;" });

    const root_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root_dir);
    var graph = try Graph.build(testing.allocator, io, root_dir, "src/main.zig");
    defer graph.deinit();

    try testing.expect(graph.complete);
    try testing.expect(graph.isRelevant("src/main.zig"));
    try testing.expect(graph.isRelevant("src/foo.zig"));
    try testing.expect(graph.isRelevant("src/bar.zig"));

    // OOM on an escaped import never returns complete == true with missing deps.
    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/bar.zig", .data = "pub const x = 2;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data =
        \\const mod = @import("sub\/bar.zig");
    });
    var saw_complete = false;
    for (0..64) |i| {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (Graph.build(fa.allocator(), io, root_dir, "src/main.zig")) |g_val| {
            var g = g_val;
            defer g.deinit();
            if (g.complete) {
                try testing.expect(g.isRelevant("src/sub/bar.zig"));
                saw_complete = true;
                break;
            }
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(saw_complete);
}

test "Graph follows transitive imports and terminates on a cycle" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data =
        \\const a = @import("sub/a.zig");
        \\const w = @import("zts_web"); // a build-system module, not a file
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/a.zig", .data =
        \\const b = @import("b.zig");
        \\const data = @embedFile("data.txt");
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/b.zig", .data =
        \\const again = @import("a.zig"); // cycle
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/data.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/scratch.zig", .data = "pub const x = 1;" });

    const root_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root_dir);
    var graph = try Graph.build(testing.allocator, io, root_dir, "src/main.zig");
    defer graph.deinit();

    try testing.expect(graph.complete);
    try testing.expect(graph.isRelevant("src/main.zig"));
    try testing.expect(graph.isRelevant("src/sub/a.zig"));
    try testing.expect(graph.isRelevant("src/sub/b.zig"));
    try testing.expect(graph.isRelevant("src/sub/data.txt"));
    try testing.expect(!graph.isRelevant("src/scratch.zig"));
}

test "Graph marks itself incomplete when an imported file is missing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data =
        \\const a = @import("gone.zig");
    });
    const root_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root_dir);
    var graph = try Graph.build(testing.allocator, testing.io, root_dir, "src/main.zig");
    defer graph.deinit();
    try testing.expect(!graph.complete);
}

fn emptyGraph() Graph {
    return .{ .gpa = testing.allocator };
}

test "plan: a reachable Zig edit uses the check step" {
    var graph = emptyGraph();
    defer graph.deinit();
    try graph.files.put(testing.allocator, try testing.allocator.dupe(u8, "src/main.zig"), {});
    try testing.expectEqual(Mode.check, plan(&.{"src/main.zig"}, &.{}, &graph, true));
    // No `check` step (older template) -> full build, never a skipped build.
    try testing.expectEqual(Mode.full, plan(&.{"src/main.zig"}, &.{}, &graph, false));
}

test "plan: an unreachable file neither rebuilds nor reloads" {
    var graph = emptyGraph();
    defer graph.deinit();
    try graph.files.put(testing.allocator, try testing.allocator.dupe(u8, "src/main.zig"), {});
    try testing.expectEqual(Mode.skip, plan(&.{"src/scratch.zig"}, &.{}, &graph, true));
    // An incomplete graph must never claim a file is irrelevant.
    graph.complete = false;
    try testing.expectEqual(Mode.full, plan(&.{"src/scratch.zig"}, &.{}, &graph, true));
}

test "needsFullBuild is conservative about native linkage and missing build.zig" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const root_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root_dir);
    // No build.zig at all -> assume the slow, safe path.
    try testing.expect(needsFullBuild(testing.allocator, io, root_dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(b: *std.Build) void {}" });
    try testing.expect(!needsFullBuild(testing.allocator, io, root_dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "exe.linkSystemLibrary(\"gtk-3\");" });
    try testing.expect(needsFullBuild(testing.allocator, io, root_dir));
}

test "listStepsHasCheck recognises the step and ignores look-alikes" {
    const with_check = "  install (default)            Copy build artifacts\n" ++
        "  check                        Type-check the app without emitting a binary\n" ++
        "  frontend                     Re-embed web/\n";
    try testing.expect(listStepsHasCheck(with_check));
    const look_alike = "  install (default)            Copy build artifacts\n" ++
        "  check-bindings               Fail when bindings.gen.ts is out of date\n";
    try testing.expect(!listStepsHasCheck(look_alike));
    try testing.expect(!listStepsHasCheck(""));
}

test "plan: build files, structural changes and web edits" {
    var graph = emptyGraph();
    defer graph.deinit();
    try graph.files.put(testing.allocator, try testing.allocator.dupe(u8, "src/main.zig"), {});
    try testing.expectEqual(Mode.full, plan(&.{"build.zig"}, &.{}, &graph, true));
    try testing.expectEqual(Mode.full, plan(&.{"src/main.zig"}, &.{"src/new.zig"}, &graph, true));
    try testing.expectEqual(Mode.css, plan(&.{"web/site.css"}, &.{}, &graph, true));
    try testing.expectEqual(Mode.assets, plan(&.{"web/index.html"}, &.{}, &graph, true));
    try testing.expectEqual(Mode.none, plan(&.{}, &.{}, &graph, true));
    // A CSS edit arriving in the same burst as a Zig edit still rebuilds.
    try testing.expectEqual(Mode.check, plan(&.{ "web/site.css", "src/main.zig" }, &.{}, &graph, true));
    // A structural change under web/ is an asset change, not a reason for a full build.
    try testing.expectEqual(Mode.assets, plan(&.{"web/new.html"}, &.{"web/new.html"}, &graph, true));
}
