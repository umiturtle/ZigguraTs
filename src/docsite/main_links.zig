//! Cross-references and the API reference: turn the Zig sources into a link index
//! (`Engine` → `docs/api/zts_tauri/window.html#Engine`), scan every `error{…}` set, and render
//! `docs/api/**` plus the error index body from the same parse.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const apidoc = @import("apidoc.zig");
const xref_index = @import("links.zig");
const markdown = @import("markdown.zig");
const corpus = @import("main_corpus.zig");

const errors_href = corpus.errors_href;

pub const ApiSite = struct {
    pages: []const apidoc.Page,
    packages: []const apidoc.Package,
    /// Declarations of the reader-facing modules (the number the coverage percentage uses).
    decl_count: usize,
    /// Struct fields and enum cases below those declarations. Reported apart from `decl_count` so
    /// the page can say "455 declarations, 1442 members" instead of one inflated total.
    member_count: usize,
    undoc_count: usize,
    /// Declarations of FFI tables and contract tests. Reported separately so a reader-facing number
    /// never hides a hundred `extern` declarations, and CI can still notice when the scan breaks.
    internal_count: usize,
};

/// Scans every package's import graph and renders the reference. A failure here fails the build:
/// an API page that silently disappears is worse than a red CI run.
/// Everything a code span may point at: API declarations, packages/modules, the glossary, the CLI
/// subcommands and the error index.
///
/// The API half is derived from the same parse that renders `docs/api/**`, so it cannot drift. The
/// glossary and the CLI reference are read from the corpus, and the errors come from the `error{…}`
/// sets in `src/**`: that is the part of the index a human would otherwise have to maintain by hand.
pub fn buildLinkIndex(arena: Allocator, io: Io, packages: []const apidoc.Package, errors: []const ErrorEntry) !xref_index.Index {
    var index = xref_index.Index.init(arena);
    const cwd = Io.Dir.cwd();

    for (packages) |pkg| {
        const pkg_href = try apidoc.packageHref(arena, pkg.spec.name);
        try index.addExact(pkg.spec.name, pkg_href);
        for (pkg.modules) |module| {
            const href = try apidoc.moduleHref(arena, pkg.spec.name, module);
            try index.addExact(try std.fmt.allocPrint(arena, "{s}.{s}", .{ pkg.spec.name, module.slug }), href);
            // `schema` / `ctx` on their own are too generic to claim globally, but a module slug is
            // a useful weak target: it loses only when a declaration has the same spelling.
            try index.addWeak(module.slug, href);
            for (module.decls) |decl| {
                // `@"error"` and friends: a quoted identifier is not a usable `#fragment`, so the
                // index skips it rather than emitting a link the anchor check would reject.
                if (!isIdent(decl.name)) continue;
                const anchor = try std.fmt.allocPrint(arena, "{s}#{s}", .{ href, decl.name });
                try index.addExact(try std.fmt.allocPrint(arena, "{s}.{s}", .{ module.slug, decl.name }), anchor);
                try index.addExact(try std.fmt.allocPrint(arena, "{s}.{s}", .{ pkg.spec.name, decl.name }), anchor);
                // A re-export points at another module's page; letting it claim the bare name would
                // make `Ctx` depend on import order. Only the defining module competes.
                if (!apidoc.isAlias(decl)) try index.addBare(decl.name, anchor);
                for (decl.members) |member| {
                    if (!isIdent(member.name)) continue;
                    try index.addExact(
                        try std.fmt.allocPrint(arena, "{s}.{s}", .{ decl.name, member.name }),
                        try std.fmt.allocPrint(arena, "{s}#{s}.{s}", .{ href, decl.name, member.name }),
                    );
                }
            }
        }
    }

    // Errors: `error.InvalidName` → `docs/reference/errors.html#error.InvalidName`. Registered
    // before the glossary so a capitalised error (`Unsupported`) beats a glossary entry that
    // happens to share the spelling.
    if (errors.len > 0) {
        try index.addExact("error", errors_href);
        for (errors) |entry| {
            const key = try std.fmt.allocPrint(arena, "error.{s}", .{entry.name});
            const href = try std.fmt.allocPrint(arena, "{s}#error.{s}", .{ errors_href, entry.name });
            try index.addExact(key, href);
            try index.addWeak(entry.name, href);
        }
        index.errors = errors.len;
    }

    // Glossary: `### Capability` → `docs/glossary.html#capability`.
    if (cwd.readFileAlloc(io, "docs/glossary.md", arena, .limited(1024 * 1024)) catch null) |bytes| {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (!std.mem.startsWith(u8, line, "### ")) continue;
            const term = std.mem.trim(u8, line[4..], " \t");
            if (term.len == 0) continue;
            const slug = try markdown.slugify(arena, term);
            const href = try std.fmt.allocPrint(arena, "docs/glossary.html#{s}", .{slug});
            try index.addWeak(term, href);
        }
    }

    // CLI: `## `zts init [dir]`` → link `` `zts init` `` to `docs/reference/cli.html#zts-init-dir`.
    if (cwd.readFileAlloc(io, "docs/reference/cli.md", arena, .limited(1024 * 1024)) catch null) |bytes| {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (!std.mem.startsWith(u8, line, "## ")) continue;
            const heading = std.mem.trim(u8, std.mem.trim(u8, line[3..], " \t"), "`");
            if (!std.mem.startsWith(u8, heading, "zts ")) continue;
            const slug = try markdown.slugify(arena, std.mem.trim(u8, line[3..], " \t"));
            const href = try std.fmt.allocPrint(arena, "docs/reference/cli.html#{s}", .{slug});
            // `zts init` (first two words) is what guides actually write.
            var words = std.mem.tokenizeScalar(u8, heading, ' ');
            const first = words.next() orelse continue;
            const second = words.next() orelse continue;
            try index.addWeak(try std.fmt.allocPrint(arena, "{s} {s}", .{ first, second }), href);
        }
    }

    return index;
}

pub const ErrorEntry = struct {
    name: []const u8,
    /// Files that declare or mention this name in an `error{…}` body.
    files: []const []const u8,
};

/// Scans `src/**/*.zig` for `error{…}` sets. The list is the compiler's list, which is exactly the
/// point: the error index cannot promise a name the library does not have, and a renamed error
/// breaks the `` `error.Old` `` link in the same build instead of six months later.
pub fn collectErrors(arena: Allocator, io: Io) ![]const ErrorEntry {
    const cwd = Io.Dir.cwd();
    const src = cwd.openDir(io, "src", .{ .iterate = true }) catch return &.{};
    defer src.close(io);

    const Acc = struct { name: []const u8, files: std.ArrayListUnmanaged([]const u8) = .empty };
    var by_name: std.StringHashMapUnmanaged(*Acc) = .empty;
    var list: std.ArrayListUnmanaged(*Acc) = .empty;

    var walker = try src.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const bytes = src.readFileAlloc(io, entry.path, arena, .limited(1024 * 1024)) catch continue;
        const path = try std.fmt.allocPrint(arena, "src/{s}", .{entry.path});
        var rest = bytes;
        while (std.mem.indexOf(u8, rest, "error{")) |at| {
            rest = rest[at + "error{".len ..];
            const close = std.mem.indexOfScalar(u8, rest, '}') orelse break;
            if (close > 4096) continue; // a prose mention in a comment, not a set
            const body = rest[0..close];
            rest = rest[close..];
            var toks = std.mem.tokenizeAny(u8, body, ", \t\r\n");
            while (toks.next()) |raw| {
                const name = std.mem.trim(u8, raw, " \t");
                if (name.len == 0 or name.len > 48) continue;
                if (!isIdent(name)) continue;
                // Zig error names are PascalCase; lowercase tokens are prose that happened to sit
                // between `error{` and the next `}` (a doc comment, a nested struct literal).
                if (!std.ascii.isUpper(name[0])) continue;
                const entry_ptr = try by_name.getOrPut(arena, name);
                if (!entry_ptr.found_existing) {
                    const acc = try arena.create(Acc);
                    acc.* = .{ .name = name };
                    entry_ptr.value_ptr.* = acc;
                    try list.append(arena, acc);
                }
                const acc = entry_ptr.value_ptr.*;
                var known = false;
                for (acc.files.items) |f| if (std.mem.eql(u8, f, path)) {
                    known = true;
                };
                if (!known) try acc.files.append(arena, path);
            }
        }
    }

    const out = try arena.alloc(ErrorEntry, list.items.len);
    for (list.items, out) |acc, *entry| {
        std.mem.sort([]const u8, acc.files.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        entry.* = .{ .name = acc.name, .files = try acc.files.toOwnedSlice(arena) };
    }
    std.mem.sort(ErrorEntry, out, {}, struct {
        fn lessThan(_: void, a: ErrorEntry, b: ErrorEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    return out;
}

pub fn isIdent(text: []const u8) bool {
    if (text.len == 0) return false;
    if (!std.ascii.isAlphabetic(text[0]) and text[0] != '_') return false;
    for (text) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

pub fn collectPackages(arena: Allocator, io: Io) ![]const apidoc.Package {
    const packages = try arena.alloc(apidoc.Package, apidoc.packages.len);
    for (apidoc.packages, 0..) |spec, i| packages[i] = try apidoc.collectPackage(arena, io, spec);
    return packages;
}

pub fn buildApiPages(arena: Allocator, packages: []const apidoc.Package, index: *const xref_index.Index) !ApiSite {
    var decl_count: usize = 0;
    var member_count: usize = 0;
    var undoc_count: usize = 0;
    var internal_count: usize = 0;
    for (packages) |pkg| {
        const coverage = apidoc.coverageOf(pkg);
        decl_count += coverage.total;
        member_count += coverage.member_total;
        undoc_count += (coverage.total - coverage.documented) + (coverage.member_total - coverage.member_documented);
        internal_count += coverage.internal_total;
    }

    return .{
        .pages = try apidoc.buildPages(arena, packages, index),
        .packages = packages,
        .decl_count = decl_count,
        .member_count = member_count,
        .undoc_count = undoc_count,
        .internal_count = internal_count,
    };
}
