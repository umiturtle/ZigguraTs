//! Turning sources into the model: per-file scanning (`//!` header, `pub` declarations, members,
//! doc comments), the package import walk, re-export resolution and documentation coverage.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("apidoc_model.zig");
const lex = @import("apidoc_lex.zig");

const Error = model.Error;
const Kind = model.Kind;
const Decl = model.Decl;
const Module = model.Module;
const PackageSpec = model.PackageSpec;
const Package = model.Package;
const audienceOf = model.audienceOf;
const splitLines = lex.splitLines;
const braceDelta = lex.braceDelta;
const parenDelta = lex.parenDelta;
const declStart = lex.declStart;
const fieldStart = lex.fieldStart;
const signatureOf = lex.signatureOf;
const fieldSignature = lex.fieldSignature;
const isIdentStart = lex.isIdentStart;
const isIdentChar = lex.isIdentChar;

fn stripDocPrefix(line: []const u8, prefix: []const u8) []const u8 {
    var rest = line[prefix.len..];
    if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
    return rest;
}

fn docCommentAbove(arena: Allocator, lines: []const []const u8, at: usize, floor: usize) Error![]const u8 {
    var collected: std.ArrayListUnmanaged([]const u8) = .empty;
    var j = at;
    while (j > floor) {
        j -= 1;
        const trimmed = std.mem.trimStart(u8, lines[j], " \t");
        if (!std.mem.startsWith(u8, trimmed, "///")) break;
        try collected.append(arena, stripDocPrefix(trimmed, "///"));
    }
    if (collected.items.len == 0) return "";
    std.mem.reverse([]const u8, collected.items);
    return std.mem.join(arena, "\n", collected.items);
}

fn moduleDoc(arena: Allocator, lines: []const []const u8) Error![]const u8 {
    var collected: std.ArrayListUnmanaged([]const u8) = .empty;
    var seen_blank = false;
    for (lines) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len == 0) {
            if (collected.items.len == 0) continue; // leading copyright/blank noise
            if (seen_blank) continue;
            seen_blank = true;
            continue;
        }
        if (!std.mem.startsWith(u8, trimmed, "//!")) break;
        seen_blank = false;
        try collected.append(arena, stripDocPrefix(trimmed, "//!"));
    }
    if (collected.items.len == 0) return "";
    return std.mem.join(arena, "\n", collected.items);
}

/// `src/tauri/fs/mod.zig` with package root `src/tauri/mod.zig` → `fs/mod`.
pub fn moduleSlug(arena: Allocator, package_root: []const u8, module_path: []const u8) Error![]const u8 {
    const dir = std.fs.path.dirname(package_root) orelse "";
    var rel = module_path;
    if (dir.len > 0 and std.mem.startsWith(u8, module_path, dir)) {
        rel = std.mem.trimStart(u8, module_path[dir.len..], "/");
    }
    if (std.mem.endsWith(u8, rel, ".zig")) rel = rel[0 .. rel.len - 4];
    _ = arena;
    return rel;
}

/// Parses one source file into a [`Module`]. Pure: same bytes in, same module out.
pub fn scanModule(arena: Allocator, path: []const u8, source: []const u8) Error!Module {
    const lines = try splitLines(arena, source);

    const depth = try arena.alloc(i32, lines.len);
    // `paren` is non-zero while a declaration header is still open (multi-line parameter lists,
    // tuple types written across lines). A line inside one can look exactly like a struct field.
    const paren = try arena.alloc(i32, lines.len);
    var running: i32 = 0;
    var open: i32 = 0;
    for (lines, 0..) |line, i| {
        depth[i] = running;
        paren[i] = open;
        running += braceDelta(line);
        open = @max(0, open + parenDelta(line));
    }

    const base = std.fs.path.basename(path);
    return .{
        .path = path,
        .name = if (std.mem.endsWith(u8, base, ".zig")) base[0 .. base.len - 4] else base,
        .doc = try moduleDoc(arena, lines),
        .decls = try scanDecls(arena, lines, depth, paren, 0, lines.len, 0),
    };
}

fn scanDecls(
    arena: Allocator,
    lines: []const []const u8,
    depth: []const i32,
    paren: []const i32,
    from: usize,
    to: usize,
    at: i32,
) Error![]const Decl {
    var list: std.ArrayListUnmanaged(Decl) = .empty;
    var i = from;
    while (i < to) : (i += 1) {
        if (depth[i] != at) continue;
        const trimmed = std.mem.trimStart(u8, lines[i], " \t");
        const start = declStart(trimmed) orelse blk: {
            // Members of a type body: public struct fields and enum cases have no `pub`.
            if (at == 0) continue;
            // Inside an open parameter list (`ctx: *Ctx,`) — not a field.
            if (paren[i] != 0) continue;
            break :blk fieldStart(trimmed) orelse continue;
        };

        var members: []const Decl = &.{};
        if (start.kind == .type_ or start.kind == .namespace) {
            var end = i + 1;
            while (end < to and depth[end] > at) end += 1;
            members = try scanDecls(arena, lines, depth, paren, i + 1, end, at + 1);
        }

        const signature = if (start.kind == .field)
            try fieldSignature(arena, trimmed)
        else
            try signatureOf(arena, lines, i, 24);

        try list.append(arena, .{
            .kind = start.kind,
            .name = start.name,
            .signature = signature,
            .doc = try docCommentAbove(arena, lines, i, from),
            .line = i + 1,
            .members = members,
        });
    }
    return list.toOwnedSlice(arena);
}

/// Every relative `@import("….zig")` in the file (module imports such as `@import("zts_rpc")` are
/// other packages and are deliberately skipped).
pub fn importsOf(arena: Allocator, source: []const u8) Error![]const []const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    const needle = "@import(\"";
    var cursor: usize = 0;
    while (std.mem.find(u8, source[cursor..], needle)) |offset| {
        const start = cursor + offset + needle.len;
        const end = std.mem.findScalarPos(u8, source, start, '"') orelse break;
        const spec = source[start..end];
        if (std.mem.endsWith(u8, spec, ".zig")) try list.append(arena, spec);
        cursor = end + 1;
    }
    return list.toOwnedSlice(arena);
}

/// Joins a repository-relative directory with a relative path, resolving `.` and `..`.
pub fn joinPath(arena: Allocator, base_dir: []const u8, rel: []const u8) Error![]const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, base_dir, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        try parts.append(arena, part);
    }
    var rel_it = std.mem.splitScalar(u8, rel, '/');
    while (rel_it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    return std.mem.join(arena, "/", parts.items);
}

/// Everything [`collectPackage`] can fail with besides `OutOfMemory`.
pub const collect_error = Error || std.Io.Dir.ReadFileError;

/// Follows the root file's relative import graph and returns one [`Module`] per source file,
/// sorted by path so the output is deterministic.
pub fn collectPackage(arena: Allocator, io: std.Io, spec: PackageSpec) !Package {
    const cwd = std.Io.Dir.cwd();

    var queue: std.ArrayListUnmanaged([]const u8) = .empty;
    try queue.append(arena, spec.root);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // Path -> the expression that reaches it, learned one `@import` at a time while walking.
    var access: std.StringHashMapUnmanaged([]const u8) = .empty;
    try access.put(arena, spec.root, spec.name);
    var modules: std.ArrayListUnmanaged(Module) = .empty;

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const path = queue.items[head];
        if (seen.contains(path)) continue;
        try seen.put(arena, path, {});

        const source = cwd.readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024)) catch |err| {
            std.debug.print("docsite: cannot read {s}: {t}\n", .{ path, err });
            return err;
        };
        var module = try scanModule(arena, path, source);
        module.slug = try moduleSlug(arena, spec.root, path);
        module.audience = audienceOf(path);
        module.access = access.get(path) orelse "";
        try modules.append(arena, module);

        const dir = std.fs.path.dirname(path) orelse "";
        for (try importsOf(arena, source)) |spec_path| {
            const child = try joinPath(arena, dir, spec_path);
            try queue.append(arena, child);
            if (module.access.len == 0) continue;
            const alias = importAlias(module, spec_path) orelse continue;
            if (access.contains(child)) continue;
            try access.put(arena, child, try std.fmt.allocPrint(arena, "{s}.{s}", .{ module.access, alias }));
        }
    }

    std.mem.sort(Module, modules.items, {}, struct {
        fn lessThan(_: void, a: Module, b: Module) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);

    return .{ .spec = spec, .modules = try modules.toOwnedSlice(arena) };
}

/// The name a parent file binds an `@import("…")` to: `pub const fs = @import("fs/mod.zig");` answers
/// `fs` for `fs/mod.zig`. Only the relative specifier is matched, because the resolver runs on the
/// source text rather than on a parsed AST.
fn importAlias(module: Module, spec_path: []const u8) ?[]const u8 {
    for (module.decls) |decl| {
        if (decl.kind != .constant) continue;
        const at = std.mem.find(u8, decl.signature, "@import(\"") orelse continue;
        const rest = decl.signature[at + "@import(\"".len ..];
        const close = std.mem.findScalar(u8, rest, '"') orelse continue;
        if (!std.mem.eql(u8, rest[0..close], spec_path)) continue;
        // `pub const Ctx = @import("ctx.zig").Ctx;` names a *type*, not the module; walking into it
        // would advertise `zts_x.Ctx.Ctx` as an import path.
        const tail = std.mem.trim(u8, rest[close + 1 ..], " \t;");
        if (!std.mem.eql(u8, tail, ")")) continue;
        return decl.name;
    }
    return null;
}

/// True when `decl` is a plain re-export of a file the package classifies as internal, i.e.
/// `pub const webview2_com = @import("webview2_com.zig");` — a COM vtable table on a reader-facing
/// page. The page itself is hidden from search, so indexing the alias would still hand a reader a
/// hit that leads to `extern fn` declarations. Architecture and design notes stay reachable
/// through 内部資料; this is only about not advertising them.
pub fn reexportsInternal(module: Module, pkg: Package, decl: Decl) bool {
    if (decl.kind != .constant) return false;
    const at = std.mem.find(u8, decl.signature, "@import(\"") orelse return false;
    const rest = decl.signature[at + "@import(\"".len ..];
    const close = std.mem.findScalar(u8, rest, '"') orelse return false;
    const dir = std.fs.path.dirname(module.path) orelse "";
    var storage: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const target = joinPath(fixed.allocator(), dir, rest[0..close]) catch return false;
    for (pkg.modules) |candidate| {
        if (!std.mem.eql(u8, candidate.path, target)) continue;
        return candidate.audience == .internal;
    }
    return false;
}

/// `pub const Ctx = ctx.Ctx;` or `pub const codec = @import("codec.zig");` — the documentation
/// lives where the target is declared, so a re-export is not "undocumented", it is a pointer.
pub fn isAlias(decl: Decl) bool {
    if (decl.kind != .constant) return false;
    const eq = std.mem.findScalar(u8, decl.signature, '=') orelse return false;
    const value = std.mem.trim(u8, decl.signature[eq + 1 ..], " \t;");
    if (value.len == 0) return false;
    if (std.mem.startsWith(u8, value, "@import(")) return true;
    // A re-export names something (`types.WindowId`, `Ctx`); a literal (`1`, `1 << 0`, `"x"`) does
    // not. Without the leading-character check `pub const limit = 16` looked like an alias and was
    // silently dropped from the coverage figure.
    if (!isIdentStart(value[0])) return false;
    for (value) |ch| {
        if (!isIdentChar(ch) and ch != '.') return false;
    }
    return true;
}

/// Documentation-comment coverage of a package.
///
/// `total` / `documented` count **declarations** of the user-facing modules only: a percentage that
/// includes 104 hand-written FFI declarations says nothing about whether a reader can learn the
/// API, and it would push authors to paste `///` lines onto `HWND_TOPMOST`. Internal modules are
/// reported separately so the number stays honest in both directions.
///
/// Struct fields and enum cases are counted separately (`member_*`) and are **not** folded into
/// `total`: a `WindowConfig` with 24 fields is one declaration, and mixing the two made the headline
/// percentage read 24% while every single declaration on the page had a doc comment.
pub const Coverage = struct {
    /// Non-alias declarations of reader-facing modules.
    total: usize = 0,
    /// Those of `total` that carry a `///` comment.
    documented: usize = 0,
    /// Fields and enum cases of reader-facing modules.
    member_total: usize = 0,
    /// Those of `member_total` that carry a `///` comment.
    member_documented: usize = 0,
    /// Declarations and members of internal modules (FFI tables, contract tests).
    internal_total: usize = 0,
    /// Those of `internal_total` that carry a `///` comment.
    internal_documented: usize = 0,

    /// Adds `other` into `self`, field by field.
    pub fn add(self: *Coverage, other: Coverage) void {
        self.total += other.total;
        self.documented += other.documented;
        self.member_total += other.member_total;
        self.member_documented += other.member_documented;
        self.internal_total += other.internal_total;
        self.internal_documented += other.internal_documented;
    }
};

/// Documentation coverage of one package (see [`Coverage`]).
pub fn coverageOf(pkg: Package) Coverage {
    var total: usize = 0;
    var documented: usize = 0;
    var member_total: usize = 0;
    var member_documented: usize = 0;
    var internal_total: usize = 0;
    var internal_documented: usize = 0;
    for (pkg.modules) |module| {
        const internal = module.audience == .internal;
        for (module.decls) |decl| {
            // Re-exports point at documentation that lives elsewhere; counting them as
            // "undocumented" would make the number meaningless.
            if (!isAlias(decl)) {
                if (internal) {
                    internal_total += 1;
                    if (decl.doc.len > 0) internal_documented += 1;
                } else {
                    total += 1;
                    if (decl.doc.len > 0) documented += 1;
                }
            }
            for (decl.members) |member| {
                if (internal) {
                    internal_total += 1;
                    if (member.doc.len > 0) internal_documented += 1;
                } else {
                    member_total += 1;
                    if (member.doc.len > 0) member_documented += 1;
                }
            }
        }
    }
    return .{
        .total = total,
        .documented = documented,
        .member_total = member_total,
        .member_documented = member_documented,
        .internal_total = internal_total,
        .internal_documented = internal_documented,
    };
}

/// Integer percentage, `100` when `whole` is zero (nothing to document is fully documented).
pub fn percent(part: usize, whole: usize) usize {
    if (whole == 0) return 100;
    return (part * 100) / whole;
}

// ---------------------------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "scanModule picks module docs, declarations, docs and struct members" {
    const source =
        \\//! Module level documentation.
        \\//! Second line.
        \\
        \\const std = @import("std");
        \\
        \\/// The version.
        \\pub const version = "0.1.0";
        \\
        \\pub const Options = struct {
        \\    /// How many.
        \\    count: u32 = 0,
        \\    /// A nested struct that must not leak into the top level.
        \\    pub const Inner = struct {
        \\        pub fn hidden() void {}
        \\    };
        \\    pub fn init() Options {
        \\        return .{};
        \\    }
        \\};
        \\
        \\pub fn undocumented() void {}
    ;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const module = try scanModule(arena_state.allocator(), "src/x/mod.zig", source);

    try testing.expectEqualStrings("mod", module.name);
    try testing.expect(std.mem.indexOf(u8, module.doc, "Module level documentation") != null);
    try testing.expect(std.mem.indexOf(u8, module.doc, "Second line") != null);

    try testing.expectEqual(@as(usize, 3), module.decls.len);
    try testing.expectEqualStrings("version", module.decls[0].name);
    try testing.expectEqualStrings("The version.", module.decls[0].doc);
    try testing.expectEqual(Kind.constant, module.decls[0].kind);

    const options = module.decls[1];
    try testing.expectEqualStrings("Options", options.name);
    try testing.expectEqual(Kind.type_, options.kind);
    try testing.expectEqual(@as(usize, 3), options.members.len);
    try testing.expectEqualStrings("count", options.members[0].name);
    try testing.expectEqual(Kind.field, options.members[0].kind);
    try testing.expectEqualStrings("count: u32 = 0", options.members[0].signature);
    try testing.expectEqualStrings("How many.", options.members[0].doc);
    try testing.expectEqualStrings("Inner", options.members[1].name);
    try testing.expectEqualStrings("init", options.members[2].name);

    try testing.expectEqualStrings("undocumented", module.decls[2].name);
    try testing.expectEqualStrings("", module.decls[2].doc);
}

test "importsOf keeps only relative zig files" {
    const source =
        \\const std = @import("std");
        \\const foundation = @import("zts_foundation");
        \\const codec = @import("codec.zig");
        \\const nested = @import("../core/owned_bytes.zig");
    ;
    const imports = try importsOf(testing.allocator, source);
    defer testing.allocator.free(imports);
    try testing.expectEqual(@as(usize, 2), imports.len);
    try testing.expectEqualStrings("codec.zig", imports[0]);
    try testing.expectEqualStrings("../core/owned_bytes.zig", imports[1]);
}

test "joinPath normalises dot segments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("src/rpc/codec.zig", try joinPath(arena, "src/rpc", "codec.zig"));
    try testing.expectEqualStrings("src/rpc/codec.zig", try joinPath(arena, "src/rpc/sub", "../codec.zig"));
    try testing.expectEqualStrings("src/root.zig", try joinPath(arena, "", "src/root.zig"));
}

test "isAlias treats numeric constants as declarations, not re-exports" {
    // `pub const limit = 16` has no documentation site of its own; it must be counted.
    const literal = Decl{ .kind = .constant, .name = "limit", .signature = "pub const limit = 16", .doc = "", .line = 1 };
    try std.testing.expect(!isAlias(literal));
}

test "isAlias recognises re-exports and dotted paths but not values" {
    const alias_import = Decl{ .kind = .constant, .name = "codec", .signature = "pub const codec = @import(\"codec.zig\")", .doc = "", .line = 1 };
    try testing.expect(isAlias(alias_import));

    const alias_path = Decl{ .kind = .constant, .name = "Ctx", .signature = "pub const Ctx = ctx.Ctx", .doc = "", .line = 1 };
    try testing.expect(isAlias(alias_path));

    const literal = Decl{ .kind = .constant, .name = "version", .signature = "pub const version = \"0.1.0\"", .doc = "", .line = 1 };
    try testing.expect(!isAlias(literal));

    const array = Decl{ .kind = .constant, .name = "packages", .signature = "pub const packages = [_]PackageSpec{", .doc = "", .line = 1 };
    try testing.expect(!isAlias(array));

    const function = Decl{ .kind = .function, .name = "f", .signature = "pub fn f() void", .doc = "", .line = 1 };
    try testing.expect(!isAlias(function));
}

test "moduleSlug keeps the path inside the package so plugin mod.zig files do not collide" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("mod", try moduleSlug(arena, "src/tauri/mod.zig", "src/tauri/mod.zig"));
    try testing.expectEqualStrings("tray/mod", try moduleSlug(arena, "src/tauri/mod.zig", "src/tauri/tray/mod.zig"));
    try testing.expectEqualStrings("fs/mod", try moduleSlug(arena, "src/tauri/mod.zig", "src/tauri/fs/mod.zig"));
    try testing.expectEqualStrings("codec", try moduleSlug(arena, "src/rpc/mod.zig", "src/rpc/codec.zig"));
    try testing.expectEqualStrings("root", try moduleSlug(arena, "src/root.zig", "src/root.zig"));
}

test "reexportsInternal flags an alias into an FFI table but not into a public module" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\pub const Engine = @import("engine.zig");
        \\pub const win32 = @import("win32.zig");
        \\pub const typo = @import("missing.zig");
    ;
    const module = try scanModule(arena, "src/webview/mod.zig", source);
    const modules = [_]Module{
        module,
        .{ .path = "src/webview/engine.zig", .name = "engine", .doc = "", .decls = &.{} },
        .{ .path = "src/webview/win32.zig", .name = "win32", .doc = "", .decls = &.{}, .audience = .internal },
    };
    const pkg = Package{ .spec = .{ .name = "p", .root = "src/webview/mod.zig", .blurb = "" }, .modules = &modules };

    try testing.expect(!reexportsInternal(module, pkg, module.decls[0]));
    try testing.expect(reexportsInternal(module, pkg, module.decls[1]));
    // An unresolvable target is not silently treated as internal: the page stays indexable.
    try testing.expect(!reexportsInternal(module, pkg, module.decls[2]));
}

test "importAlias resolves the name a parent binds to a relative import" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\const std = @import("std");
        \\pub const fs = @import("fs/mod.zig");
        \\pub const Ctx = @import("ctx.zig").Ctx;
    ;
    const module = try scanModule(arena, "src/tauri/mod.zig", source);

    try testing.expectEqualStrings("fs", importAlias(module, "fs/mod.zig").?);
    // A type re-export is not an import alias: the page must not claim `Ctx` reaches `ctx.zig`.
    try testing.expectEqual(@as(?[]const u8, null), importAlias(module, "ctx.zig"));
}

test "coverageOf keeps internal declarations out of the percentage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const documented = Decl{ .kind = .function, .name = "visible", .signature = "pub fn visible() void", .doc = "/// Visible.", .line = 1 };
    const undocumented = Decl{ .kind = .constant, .name = "hidden", .signature = "pub const hidden = 1", .doc = "", .line = 2 };
    const pkg = Package{
        .spec = .{ .name = "p", .root = "src/p/mod.zig", .blurb = "" },
        .modules = try arena.dupe(Module, &.{
            .{ .path = "src/p/mod.zig", .name = "mod", .slug = "mod", .doc = "", .decls = try arena.dupe(Decl, &.{documented}), .audience = .user },
            .{ .path = "src/p/win32.zig", .name = "win32", .slug = "win32", .doc = "", .decls = try arena.dupe(Decl, &.{undocumented}), .audience = .internal },
        }),
    };

    const coverage = coverageOf(pkg);
    try std.testing.expectEqual(@as(usize, 1), coverage.total); // the FFI table is not "the API"
    try std.testing.expectEqual(@as(usize, 1), coverage.documented);
    try std.testing.expectEqual(@as(usize, 100), percent(coverage.documented, coverage.total));
    // …but it is not hidden either.
    try std.testing.expectEqual(@as(usize, 1), coverage.internal_total);
    try std.testing.expectEqual(@as(usize, 0), coverage.internal_documented);
}

test "scanModule does not report function parameters as struct fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\pub const Commands = struct {
        \\    pub const rpc_prefix = "plugin:x|";
        \\
        \\    pub fn setTitle(
        \\        ctx: *Ctx,
        \\        args: struct { label: []const u8 },
        \\    ) void {
        \\        _ = ctx;
        \\        _ = args;
        \\    }
        \\};
        \\
    ;
    const module = try scanModule(arena, "src/x.zig", source);
    try std.testing.expectEqual(@as(usize, 1), module.decls.len);
    const commands = module.decls[0];
    try std.testing.expectEqualStrings("Commands", commands.name);

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (commands.members) |member| try names.append(arena, member.name);
    // `ctx` / `args` are parameters of `setTitle`, not members of `Commands`.
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("rpc_prefix", names.items[0]);
    try std.testing.expectEqualStrings("setTitle", names.items[1]);
}
