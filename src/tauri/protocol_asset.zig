//! Asset & Embedded Frontend Handlers for `ProtocolRouter` (`src/tauri/protocol_asset.zig`).
//!
//! Companion module to `src/tauri/protocol.zig` providing:
//! - Lazy HTML-only bootstrap rendering for `tauri://` / `isolation://` so non-HTML assets
//!   (`.js`, `.css`, `.png`, `.wasm`, …) pay zero bootstrap allocation overhead.
//! - Symlink-canonicalized `asset://` filesystem serving with strict root containment, scope
//!   re-validation after symlink resolution, and positional `pread` (`readPositionalAll`) byte-range
//!   reads that never load a full file into RAM to serve a `206 Partial Content` chunk.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const foundation = @import("zts_foundation");
const glob = foundation.glob;
const html_escape = foundation.html_escape;
const web = @import("zts_web");
const core = @import("zts_core");

const js_bootstrap = @import("js_bootstrap.zig");
const isolation = @import("isolation.zig");
const protocol = @import("protocol.zig");
const fs_scope = @import("fs/scope.zig");
const path = @import("path.zig");

const max_asset_bytes: u64 = 256 * 1024 * 1024;

/// Returns `true` when `raw_path` may resolve to an HTML document (root, directory index, `.html` /
/// `.htm`, or extensionless SPA fallback route), and `false` for known non-HTML asset extensions
/// (`.js`, `.css`, `.png`, `.wasm`, `.bin`, …).
pub fn mayResolveToHtml(raw_path: []const u8) bool {
    const clean = if (std.mem.indexOfAny(u8, raw_path, "?#")) |idx| raw_path[0..idx] else raw_path;
    if (clean.len == 0 or clean[clean.len - 1] == '/') return true;
    const last_slash = std.mem.lastIndexOfScalar(u8, clean, '/');
    const base = if (last_slash) |s| clean[s + 1 ..] else clean;
    if (base.len == 0) return true;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return true;
    if (dot == 0 or dot + 1 >= base.len) return true;
    const detected = web.mime.fromPath(base) orelse return false;
    return web.mime.isHtml(detected);
}

/// Controls `<head>` script injection for embedded `tauri://` and `isolation://` responses.
pub const HtmlInjectionMode = union(enum) {
    /// Never inject any `<head>` snippet (e.g. non-HTML `isolation://` subresources).
    none,
    /// Lazily render and inject the app's `window.__TAURI_INTERNALS__` bootstrap when enabled.
    app_bootstrap,
    /// Inject an explicit caller-supplied `<head>` snippet (e.g. the isolation iframe script).
    explicit: []const u8,
};

/// Serves an embedded `tauri://` or `isolation://` asset, applying `<head>` script injection
/// strictly according to `injection_mode`.
pub fn handleTauriAssetWithInjection(
    router: *const protocol.ProtocolRouter,
    req: protocol.IncomingSchemeRequest,
    raw_path: []const u8,
    injection_mode: HtmlInjectionMode,
    spa_fallback: bool,
) protocol.RoutedResponse {
    const catalog = router.config.assets orelse {
        return .{
            .status_code = 404,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Not Found"),
        };
    };

    const want_bootstrap = injection_mode == .app_bootstrap and router.config.inject_bootstrap_into_html;
    const likely_html = switch (injection_mode) {
        .none => false,
        .explicit => true,
        .app_bootstrap => want_bootstrap and mayResolveToHtml(raw_path),
    };

    var scratch_arena = std.heap.ArenaAllocator.init(router.allocator);
    defer scratch_arena.deinit();

    const head_inject: ?[]const u8 = switch (injection_mode) {
        .none => null,
        .explicit => |exp| exp,
        .app_bootstrap => if (likely_html) renderBootstrapHeadTag(router, scratch_arena.allocator()) else null,
    };

    var resolved = catalog.resolve(router.allocator, raw_path, .{
        .range_header = req.header("Range"),
        .spa_fallback = spa_fallback,
        .html_head_injection = head_inject,
        .accept_encoding = req.header("Accept-Encoding"),
    }) catch {
        return .{
            .status_code = 500,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Asset Read Error"),
        };
    };
    defer resolved.deinit();

    // Rare fallback: a non-.html extension entry had an explicit `mime_type = "text/html"` override.
    if (want_bootstrap and !likely_html and resolved.status == .ok and web.mime.isHtml(resolved.mime_type) and resolved.content_encoding == null) {
        if (renderBootstrapHeadTag(router, scratch_arena.allocator())) |snippet| {
            if (html_escape.injectIntoHead(router.allocator, resolved.body.slice(), snippet)) |injected| {
                resolved.body.deinit();
                resolved.body = core.OwnedBytes.fromOwnedSlice(router.allocator, injected);
            } else |_| {}
        }
    }

    var resp: protocol.RoutedResponse = .{
        .status_code = @backingInt(resolved.status),
        .content_type = resolved.mime_type,
        .accept_ranges = true,
        .csp_header = if (web.mime.isHtml(resolved.mime_type)) router.config.csp else null,
        .content_encoding = resolved.content_encoding,
        .vary_accept_encoding = resolved.vary_accept_encoding,
        .body = resolved.body.move(),
    };
    var cr_buf: [64]u8 = undefined;
    if (resolved.contentRangeHeader(&cr_buf)) |cr| {
        @memcpy(resp.content_range_buf[0..cr.len], cr);
        resp.content_range_len = cr.len;
    }
    return resp;
}

fn renderBootstrapHeadTag(router: *const protocol.ProtocolRouter, scratch: Allocator) ?[]const u8 {
    var iso_hex_buf: [64]u8 = undefined;
    const isolation_hex: []const u8 = if (router.config.isolation_key) |key| blk: {
        iso_hex_buf = isolation.keyHex(key);
        break :blk &iso_hex_buf;
    } else "";
    return js_bootstrap.renderInlineHtmlTagAlloc(scratch, .{
        .label = router.config.default_window_label,
        .invoke_key = router.config.invoke_key,
        .isolation_key_hex = isolation_hex,
        .freeze_prototype = router.config.freeze_prototype,
    }) catch null;
}

/// Serves `asset://localhost/<encoded_path>` from disk with symlink canonicalization, root
/// containment, post-canonicalization scope verification, and positional `pread` byte-range reads.
pub fn handleFilesystemAsset(
    router: *const protocol.ProtocolRouter,
    req: protocol.IncomingSchemeRequest,
    raw_path: []const u8,
) protocol.RoutedResponse {
    var scratch_arena = std.heap.ArenaAllocator.init(router.allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const trimmed = if (raw_path.len > 1 and raw_path[0] == '/' and raw_path[1] != '/')
        raw_path[1..]
    else
        raw_path;

    const decoded = protocol.percentDecodeRawAlloc(scratch, trimmed) catch {
        return .{ .status_code = 400, .content_type = "text/plain", .body = core.OwnedBytes.static("Bad URI") };
    };

    if (decoded.len == 0 or hasDisallowedPathChars(decoded) or containsDotOrDotDotSegment(decoded)) {
        return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Path Traversal"),
        };
    }

    if (router.config.asset_root_dir != null and isAbsoluteOrDrivePath(decoded)) {
        return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Path Traversal"),
        };
    }

    // Preliminary lexical check before touching disk so unauthorized paths never leak existence.
    if (!isScopeAllowed(router, decoded)) {
        return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Asset Scope"),
        };
    }

    const fs_path = if (!std.fs.path.isAbsolute(decoded) and router.config.asset_root_dir != null)
        (std.fs.path.join(scratch, &.{ router.config.asset_root_dir.?, decoded }) catch {
            return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
        })
    else
        decoded;

    // Resolve all symlinks to obtain the true canonical filesystem path.
    const canonical_path = Io.Dir.cwd().realPathFileAlloc(router.io, fs_path, scratch) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{
            .status_code = 404,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Asset Not Found"),
        },
        else => return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Path Traversal"),
        },
    };

    // Enforce symlink containment & re-verify allow globs / runtime AssetScope on the canonical path!
    var canonical_root_path: ?[]const u8 = null;
    if (router.config.asset_root_dir) |root_dir| {
        const canonical_root = Io.Dir.cwd().realPathFileAlloc(router.io, root_dir, scratch) catch {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Path Traversal"),
            };
        };
        canonical_root_path = canonical_root;
        const rel_canonical = relativeIfContained(canonical_root, canonical_path) orelse {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Path Traversal"),
            };
        };
        if (!isScopeAllowed(router, rel_canonical) and !isScopeAllowed(router, canonical_path)) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Asset Scope"),
            };
        }
    } else {
        if (!isScopeAllowed(router, canonical_path)) {
            return .{
                .status_code = 403,
                .content_type = "text/plain; charset=utf-8",
                .body = core.OwnedBytes.static("Forbidden Asset Scope"),
            };
        }
    }

    const root_path = canonical_root_path orelse canonical_path;
    var capability_scope = fs_scope.Scope.initCanonical(scratch, router.io, path.PathStyle.current(), &.{.{
        .path = root_path,
        .recursive = canonical_root_path != null,
    }}) catch {
        return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Path Traversal"),
        };
    };
    defer capability_scope.deinit();
    const pinned_path = capability_scope.resolveAlloc(router.io, scratch, canonical_path, canonical_path) catch {
        return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Path Traversal"),
        };
    };

    // Re-check the glob policy against the path actually pinned, not only the earlier realpath.
    if (canonical_root_path) |root| {
        const rel = relativeIfContained(root, pinned_path) orelse return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Path Traversal"),
        };
        if (!isScopeAllowed(router, rel) and !isScopeAllowed(router, pinned_path)) return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Asset Scope"),
        };
    } else if (!isScopeAllowed(router, pinned_path)) {
        return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Asset Scope"),
        };
    }

    var target = capability_scope.pinTarget(router.io, pinned_path) catch {
        return .{
            .status_code = 404,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Asset Not Found"),
        };
    };
    defer target.close(router.io);
    const file = target.openFileNoFollow(router.io, .{
        .mode = .read_only,
        .allow_directory = false,
    }) catch {
        return .{
            .status_code = 404,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Asset Not Found"),
        };
    };
    defer file.close(router.io);

    const st = file.stat(router.io) catch {
        return .{
            .status_code = 404,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Asset Not Found"),
        };
    };
    if (st.kind != .file) {
        return .{
            .status_code = 403,
            .content_type = "text/plain; charset=utf-8",
            .body = core.OwnedBytes.static("Forbidden Asset Scope"),
        };
    }

    const file_size: u64 = st.size;

    // Sniff up to 512 bytes on the stack without allocating or reading the whole file.
    var sniff_buf: [512]u8 = undefined;
    const sniff_want: usize = @intCast(@min(file_size, sniff_buf.len));
    const sniff_len: usize = if (sniff_want > 0)
        (readPositionalExact(router.io, file, sniff_buf[0..sniff_want], 0) catch 0)
    else
        0;
    const mime_type = web.mime.detect(decoded, sniff_buf[0..sniff_len]);

    // Serve `Range` via positional `pread` (`readPositionalAll`): allocate & read ONLY the slice!
    if (req.header("Range")) |range_hdr| {
        switch (web.http_range.evaluate(range_hdr, file_size)) {
            .partial => |r| {
                const want_u64 = r.len();
                if (want_u64 > max_asset_bytes) {
                    return .{ .status_code = 413, .content_type = "text/plain", .body = .empty };
                }
                const want: usize = @intCast(want_u64);
                const sub = router.allocator.alloc(u8, want) catch {
                    return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
                };
                const got = readPositionalExact(router.io, file, sub, r.start) catch {
                    router.allocator.free(sub);
                    return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
                };
                if (got == 0) {
                    router.allocator.free(sub);
                    return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
                }
                const final_slice = if (got < want)
                    (router.allocator.realloc(sub, got) catch {
                        router.allocator.free(sub);
                        return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
                    })
                else
                    sub;

                const effective_range: web.http_range.ByteRange = .{
                    .start = r.start,
                    .end_inclusive = r.start + got - 1,
                };
                var resp: protocol.RoutedResponse = .{
                    .status_code = 206,
                    .content_type = mime_type,
                    .accept_ranges = true,
                    .body = core.OwnedBytes.fromOwnedSlice(router.allocator, final_slice),
                };
                var cr_buf: [64]u8 = undefined;
                const cr = effective_range.formatContentRange(&cr_buf, file_size);
                @memcpy(resp.content_range_buf[0..cr.len], cr);
                resp.content_range_len = cr.len;
                return resp;
            },
            .unsatisfiable => {
                var resp: protocol.RoutedResponse = .{
                    .status_code = 416,
                    .content_type = "text/plain; charset=utf-8",
                    .accept_ranges = true,
                    .body = .empty,
                };
                var cr_buf: [48]u8 = undefined;
                const cr = web.http_range.formatUnsatisfiableContentRange(&cr_buf, file_size);
                @memcpy(resp.content_range_buf[0..cr.len], cr);
                resp.content_range_len = cr.len;
                return resp;
            },
            .ignore => {},
        }
    }

    if (file_size > max_asset_bytes) {
        return .{ .status_code = 413, .content_type = "text/plain", .body = .empty };
    }
    const full_len: usize = @intCast(file_size);
    const file_bytes = router.allocator.alloc(u8, full_len) catch {
        return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
    };
    const got = readPositionalExact(router.io, file, file_bytes, 0) catch {
        router.allocator.free(file_bytes);
        return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
    };
    const final_bytes = if (got < full_len)
        (router.allocator.realloc(file_bytes, got) catch {
            router.allocator.free(file_bytes);
            return .{ .status_code = 500, .content_type = "text/plain", .body = .empty };
        })
    else
        file_bytes;

    return .{
        .status_code = 200,
        .content_type = mime_type,
        .accept_ranges = true,
        .body = core.OwnedBytes.fromOwnedSlice(router.allocator, final_bytes),
    };
}

fn readPositionalExact(io: Io, file: Io.File, dest: []u8, start_offset: u64) !usize {
    var total: usize = 0;
    while (total < dest.len) {
        const n = try file.readPositionalAll(io, dest[total..], start_offset + total);
        if (n == 0) break;
        total += n;
    }
    return total;
}

fn isScopeAllowed(router: *const protocol.ProtocolRouter, candidate: []const u8) bool {
    const fold_ascii = builtin.os.tag == .windows or builtin.os.tag == .macos;
    for (router.config.asset_allow_globs) |pattern| {
        const hit = if (fold_ascii)
            glob.matchCaseInsensitive(pattern, candidate)
        else
            glob.match(pattern, candidate);
        if (hit) return true;
    }
    if (router.config.asset_scope) |scope| {
        if (scope.allows(candidate)) return true;
    }
    return false;
}

fn hasDisallowedPathChars(p: []const u8) bool {
    for (p) |b| {
        if (b < 0x20 or b == 0x7F) return true;
    }
    return false;
}

fn isAbsoluteOrDrivePath(p: []const u8) bool {
    if (p.len == 0) return false;
    if (std.fs.path.isAbsolute(p)) return true;
    if (p[0] == '/' or p[0] == '\\') return true;
    return p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':';
}

fn containsDotOrDotDotSegment(p: []const u8) bool {
    var i: usize = 0;
    while (i < p.len) {
        while (i < p.len and (p[i] == '/' or p[i] == '\\')) : (i += 1) {}
        const start = i;
        while (i < p.len and p[i] != '/' and p[i] != '\\') : (i += 1) {}
        const seg = p[start..i];
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return true;
    }
    return false;
}

/// Returns the relative path beneath `canonical_root` if `canonical_target` is strictly contained
/// inside `canonical_root` on a path-component boundary, or `null` on escape.
pub fn relativeIfContained(canonical_root: []const u8, canonical_target: []const u8) ?[]const u8 {
    const fold_ascii = builtin.os.tag == .windows or builtin.os.tag == .macos;
    var root = canonical_root;
    while (root.len > 1 and (root[root.len - 1] == '/' or root[root.len - 1] == '\\')) {
        root = root[0 .. root.len - 1];
    }
    if (canonical_target.len < root.len) return null;

    for (root, canonical_target[0..root.len]) |r, t| {
        const nr: u8 = if (r == '\\') '/' else r;
        const nt: u8 = if (t == '\\') '/' else t;
        const eq = if (fold_ascii) std.ascii.toLower(nr) == std.ascii.toLower(nt) else nr == nt;
        if (!eq) return null;
    }

    if (canonical_target.len == root.len) return "";
    if (root.len == 1 and (root[0] == '/' or root[0] == '\\')) {
        return canonical_target[1..];
    }
    const next_sep = canonical_target[root.len];
    if (next_sep != '/' and next_sep != '\\') return null;
    return canonical_target[root.len + 1 ..];
}
