//! Compiled ACL Scope Engine & Component-Parsed URL Pattern Matcher (`src/tauri/acl_scope.zig`).
//!
//! Companion module to `src/tauri/acl.zig` handling:
//! - Component-parsed URL pattern matching (`scheme`, `host`, `port`, normalized `path`) so flat
//!   wildcards can never cross `/` or spoof authorities via userinfo (`@`) or suffixes.
//! - Pre-parsed capability scopes compiled once during `Policy.init` into a zero-DOM packed format
//!   (`magic_prefix`) so per-request `scopeVerdict` checks run without rebuilding `std.json.Value`.
//! - Platform-aware path matching (ASCII case-folding on Windows/macOS, case-sensitive on Linux).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const glob = foundation.glob;
const url_mod = foundation.url;
const rpc = @import("zts_rpc");

/// Leading sentinel byte for pre-compiled scope blobs stored in `rpc.Ctx.acl_scope_json`.
/// Never collides with JSON (`[` / `{`), allowing legacy callers to still attach raw JSON strings.
pub const magic_prefix: u8 = 0x01;

/// Maximum single glob pattern length encoded into a compiled scope blob.
pub const max_pattern_len: usize = 4096;

/// Target pattern domain inside an ACL scope entry (`"path"` vs `"url"` vs bare string).
pub const PatternKind = enum(u8) {
    /// Bare string pattern (matches either paths or URLs depending on the caller).
    any = 0,
    /// Object `{"path": "..."}` — matches filesystem paths only.
    path = 1,
    /// Object `{"url": "..."}` — matches URLs only.
    url = 2,
};

/// One pre-parsed allow/deny glob pattern owned by a `Policy`'s arena.
pub const ScopePattern = struct {
    /// Whether this rule targets paths, URLs, or either.
    kind: PatternKind,
    /// Raw (or separator-normalized) glob pattern text.
    text: []const u8,
};

/// Pre-parsed allow/deny rules compiled once during `Policy.init` for a single scoped permission.
pub const CompiledScope = struct {
    /// Explicit allowlist patterns (`allow: [...]`).
    allow: []const ScopePattern = &.{},
    /// Explicit denylist patterns (`deny: [...]`), always evaluated before `allow`.
    deny: []const ScopePattern = &.{},
    /// Pre-encoded packed blob for the zero-allocation single-scope fast path (platform byte is
    /// patched/checked against the active policy platform).
    blob: []const u8 = "",
    /// Platform byte baked into `blob`.
    blob_platform: u8 = 0,
};

const max_glob_steps: usize = 65_536;

/// Three-valued evaluation result for ACL pattern matching so `deny` rules fail closed on
/// malformed inputs or resource-limit overflows while keeping `.not_matched` distinct.
pub const MatchResult = enum {
    /// Target matched the pattern.
    matched,
    /// Pattern and target were well-formed, and the target did not match.
    not_matched,
    /// Parsing, URL path normalization, or glob complexity limits prevented evaluation.
    eval_error,
};

/// Three-valued `*` / `?` glob over the whole string (`main`, `plugin-*`, `?ain`), with optional
/// ASCII case folding. Returns `.eval_error` when backtracking exceeds `max_glob_steps`.
pub fn globMatchFoldResult(pattern: []const u8, text: []const u8, fold_ascii: bool) MatchResult {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    var steps: usize = 0;
    while (t < text.len) {
        steps += 1;
        if (steps > max_glob_steps) return .eval_error;
        if (p < pattern.len and (pattern[p] == '?' or eqByte(pattern[p], text[t], fold_ascii))) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = t;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            t = mark;
        } else {
            return .not_matched;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return if (p == pattern.len) .matched else .not_matched;
}

/// `*` / `?` glob over the whole string (`main`, `plugin-*`, `?ain`), with optional ASCII case
/// folding. Excessive backtracking fails closed to prevent authorization DoS.
pub fn globMatchFold(pattern: []const u8, text: []const u8, fold_ascii: bool) bool {
    return globMatchFoldResult(pattern, text, fold_ascii) == .matched;
}

inline fn eqByte(a: u8, b: u8, fold_ascii: bool) bool {
    return if (fold_ascii) std.ascii.toLower(a) == std.ascii.toLower(b) else a == b;
}

const PortSpec = union(enum) {
    default_only,
    any,
    exact: u16,
};

const HierarchicalPattern = struct {
    scheme: []const u8,
    host: []const u8,
    port: PortSpec,
    path: ?[]const u8,
};

const Mailbox = struct { local: []const u8, domain: []const u8 };
const ParsedUrlPattern = union(enum) {
    hierarchical: HierarchicalPattern,
    mailto: ?Mailbox, // null means any single valid mailbox (`mailto:*`).
};

fn defaultPortForScheme(scheme: []const u8) ?u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws")) return 80;
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) return 443;
    return null;
}

fn hasControlOrBackslash(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7F or c == '\\') return true;
    }
    return false;
}

fn parseUrlPattern(raw: []const u8) ?ParsedUrlPattern {
    if (raw.len == 0 or hasControlOrBackslash(raw)) return null;
    if (std.ascii.startsWithIgnoreCase(raw, "mailto:")) {
        const recipient = raw["mailto:".len..];
        if (std.mem.eql(u8, recipient, "*")) return .{ .mailto = null };
        return .{ .mailto = parseMailbox(recipient, true) orelse return null };
    }
    return .{ .hierarchical = parseHierarchicalPattern(raw) orelse return null };
}

fn parseHierarchicalPattern(raw: []const u8) ?HierarchicalPattern {
    const scheme_sep = std.mem.indexOf(u8, raw, "://") orelse return null;
    const scheme = raw[0..scheme_sep];
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return null;
    for (scheme[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
    }

    var rest = raw[scheme_sep + 3 ..];
    // Drop optional `#fragment` and `?query` from pattern before splitting authority/path.
    if (std.mem.indexOfAny(u8, rest, "?#")) |q| {
        rest = rest[0..q];
    }

    const slash_idx = std.mem.indexOfScalar(u8, rest, '/');
    const authority = if (slash_idx) |i| rest[0..i] else rest;
    const path_opt: ?[]const u8 = if (slash_idx) |i| rest[i..] else null;

    if (authority.len == 0) return null;
    // Block userinfo (`user@host`) smuggling in URL patterns.
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return null;

    var host: []const u8 = authority;
    var port: PortSpec = .default_only;

    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        host = authority[0 .. close + 1];
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':' or after.len == 1) return null;
            port = parsePortSpec(after[1..]) orelse return null;
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = parsePortSpec(authority[colon + 1 ..]) orelse return null;
    }

    if (host.len == 0) return null;
    return .{
        .scheme = scheme,
        .host = host,
        .port = port,
        .path = path_opt,
    };
}

fn parseMailbox(text: []const u8, pattern: bool) ?Mailbox {
    const at = std.mem.indexOfScalar(u8, text, '@') orelse return null;
    const local = text[0..at];
    const domain = text[at + 1 ..];
    if (local.len == 0 or domain.len == 0) return null;
    // Accept one plain address. Reject percent escapes, delimiters, and quoted/ambiguous
    // recipients rather than letting the OS client interpret a different recipient list.
    for (local) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '!', '$', '\'', '+', '-', '=', '_', '~' => {},
        '*' => if (!pattern) return null,
        else => return null,
    };
    for (domain) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-' => {},
        '*' => if (!pattern) return null,
        else => return null,
    };
    for ([_][]const u8{ local, domain }) |part| {
        if (part[0] == '.' or part[part.len - 1] == '.' or std.mem.indexOf(u8, part, "..") != null) return null;
    }
    return .{ .local = local, .domain = domain };
}

fn parseMailto(url: []const u8) ?Mailbox {
    if (url.len > 2048 or hasControlOrBackslash(url) or !std.ascii.startsWithIgnoreCase(url, "mailto:")) return null;
    const rest = url["mailto:".len..];
    const query = std.mem.indexOfScalar(u8, rest, '?') orelse return parseMailbox(rest, false);
    const mailbox = parseMailbox(rest[0..query], false) orelse return null;
    // Headers such as `to`, `cc`, and `bcc` must not extend the scoped recipient list.
    var fields = std.mem.splitScalar(u8, rest[query + 1 ..], '&');
    while (fields.next()) |field| {
        const equals = std.mem.indexOfScalar(u8, field, '=') orelse return null;
        const name = field[0..equals];
        if (!std.ascii.eqlIgnoreCase(name, "subject") and !std.ascii.eqlIgnoreCase(name, "body")) return null;
        var i = equals + 1;
        while (i < field.len) : (i += 1) {
            switch (field[i]) {
                '#' => return null,
                '%' => {
                    if (i + 2 >= field.len) return null;
                    const hi = std.fmt.charToDigit(field[i + 1], 16) catch return null;
                    const lo = std.fmt.charToDigit(field[i + 2], 16) catch return null;
                    const decoded = hi * 16 + lo;
                    if (std.ascii.isControl(decoded) or decoded == '\\') return null;
                    i += 2;
                },
                else => {},
            }
        }
    }
    return mailbox;
}

/// Whether a `mailto:` URI has one unambiguous recipient and only safe message metadata.
pub fn isValidMailtoUrl(url: []const u8) bool {
    return parseMailto(url) != null;
}

fn parsePortSpec(raw_port: []const u8) ?PortSpec {
    if (raw_port.len == 0) return null;
    if (std.mem.eql(u8, raw_port, "*")) return .any;
    const n = std.fmt.parseInt(u16, raw_port, 10) catch return null;
    return .{ .exact = n };
}

fn matchHostPatternResult(pat_host: []const u8, host: []const u8) MatchResult {
    if (std.mem.eql(u8, pat_host, "*")) {
        return if (host.len > 0) .matched else .not_matched;
    }
    if (std.mem.startsWith(u8, pat_host, "*.")) {
        const suffix = pat_host[1..]; // includes leading '.'
        if (host.len <= suffix.len) return .not_matched;
        const tail = host[host.len - suffix.len ..];
        if (!std.ascii.eqlIgnoreCase(tail, suffix)) return .not_matched;
        const prefix = host[0 .. host.len - suffix.len];
        if (prefix.len == 0 or prefix[0] == '.' or prefix[prefix.len - 1] == '.' or
            std.mem.indexOf(u8, prefix, "..") != null)
        {
            return .not_matched;
        }
        return .matched;
    }
    // Otherwise match dot-separated DNS labels individually so `*` never crosses `.`
    // (`example.com*` can never match `example.com.evil.com`).
    var pat_it = std.mem.splitScalar(u8, pat_host, '.');
    var host_it = std.mem.splitScalar(u8, host, '.');
    while (true) {
        const p_opt = pat_it.next();
        const h_opt = host_it.next();
        if (p_opt == null and h_opt == null) return .matched;
        const p_lbl = p_opt orelse return .not_matched;
        const h_lbl = h_opt orelse return .not_matched;
        switch (globMatchFoldResult(p_lbl, h_lbl, true)) {
            .matched => {},
            .not_matched => return .not_matched,
            .eval_error => return .eval_error,
        }
    }
}

/// Three-valued component-aware URL pattern matcher (`matched` / `not_matched` / `eval_error`).
/// Compares mailbox components for `mailto:` or `(scheme, host, port, normalized path)` for
/// hierarchical URLs. Fails closed
/// with `.eval_error` if parsing, path normalization (>2048B URLs, invalid `%`), pattern length
/// limits, or host glob step limits fail.
pub fn urlPatternMatchResult(pattern: []const u8, url: []const u8) MatchResult {
    if (url.len == 0 or hasControlOrBackslash(url)) return .eval_error;
    if (pattern.len > glob.MAX_PATTERN_LEN) return .eval_error;
    const scope = parseUrlPattern(pattern) orelse return .eval_error;
    if (std.ascii.startsWithIgnoreCase(url, "mailto:")) {
        const mailbox = parseMailto(url) orelse return .eval_error;
        if (scope != .mailto) return .not_matched;
        const wanted = scope.mailto orelse return .matched;
        // Mailbox local parts can be case-sensitive; domains cannot.
        const local = globMatchFoldResult(wanted.local, mailbox.local, false);
        if (local != .matched) return local;
        return matchHostPatternResult(wanted.domain, mailbox.domain);
    }
    const parsed = url_mod.ParsedUrl.parse(url) catch return .eval_error;

    // Reject userinfo (`good.example.com@evil.com`) or empty host in target URL authority.
    if (parsed.host.len == 0 or std.mem.indexOfScalar(u8, parsed.host, '@') != null) return .eval_error;

    // Normalize path up front so malformed or >2048B URLs always surface `.eval_error`.
    // 2048 bounds only the decoded URL path component (not the whole URL, which `http/scope.zig`
    // caps at `max_url_len = 8192` for long signed query strings); overflow fails closed (`.eval_error`).
    var norm_buf: [2048]u8 = undefined;
    const canon_path = url_mod.decodeAndNormalizeUrlPath(&norm_buf, parsed.path) catch return .eval_error;

    if (scope != .hierarchical) return .not_matched;
    const pat = scope.hierarchical;
    // 1. Exact case-insensitive scheme match.
    if (!std.ascii.eqlIgnoreCase(pat.scheme, parsed.scheme)) return .not_matched;

    // 2. Port match.
    switch (pat.port) {
        .any => {},
        .exact => |wanted| {
            if (parsed.effectivePort() != wanted) return .not_matched;
        },
        .default_only => {
            if (parsed.effectivePort() != defaultPortForScheme(pat.scheme)) return .not_matched;
        },
    }

    // 3. Host match (ASCII case-insensitive; leading `*.` matches subdomains, inline `*` stays within a DNS label).
    switch (matchHostPatternResult(pat.host, parsed.host)) {
        .matched => {},
        .not_matched => return .not_matched,
        .eval_error => return .eval_error,
    }

    // 4. Normalized path match (`*` never crosses `/`; `**` crosses segments).
    const pat_path = pat.path orelse {
        // Origin-only pattern (`https://*.example.com`) matches root `/` only.
        return if (std.mem.eql(u8, canon_path, "/")) .matched else .not_matched;
    };
    const trimmed_pat_path = if (pat_path.len > 1 and pat_path[pat_path.len - 1] == '/')
        pat_path[0 .. pat_path.len - 1]
    else
        pat_path;
    const trimmed_canon = if (canon_path.len > 1 and canon_path[canon_path.len - 1] == '/')
        canon_path[0 .. canon_path.len - 1]
    else
        canon_path;

    if (glob.match(pat_path, canon_path) or glob.match(trimmed_pat_path, trimmed_canon)) {
        return .matched;
    }
    return .not_matched;
}

/// Component-aware URL pattern matcher (`https://*.example.com`, `https://example.com/api/*`).
/// Parses both `pattern` and `url` into `(scheme, host, port, normalized path)` before globbing so
/// a single `*` never crosses `/`, userinfo `@` cannot spoof authorities, and `..` cannot escape
/// path prefixes.
pub fn urlPatternMatch(pattern: []const u8, url: []const u8) bool {
    return urlPatternMatchResult(pattern, url) == .matched;
}

/// Parses an object-shaped permission's `allow` / `deny` arrays once at `Policy.init` time.
pub fn parseCompiledScope(
    allocator: Allocator,
    object: std.json.ObjectMap,
    default_platform_id: u8,
) Allocator.Error!CompiledScope {
    const allow = try parseScopeArray(allocator, object.get("allow"));
    const deny = try parseScopeArray(allocator, object.get("deny"));

    var scope: CompiledScope = .{
        .allow = allow,
        .deny = deny,
        .blob_platform = default_platform_id,
    };
    const single = [_]*const CompiledScope{&scope};
    scope.blob = try encodeCompiledScopes(allocator, default_platform_id, &single, false);
    return scope;
}

fn parseScopeArray(allocator: Allocator, maybe_val: ?std.json.Value) Allocator.Error![]const ScopePattern {
    const val = maybe_val orelse return &.{};
    if (val != .array) return &.{};

    var list: std.ArrayListUnmanaged(ScopePattern) = .empty;
    for (val.array.items) |item| {
        const parsed = extractPattern(item) orelse continue;
        if (parsed.text.len > max_pattern_len) continue;
        const duped = if (parsed.kind == .url)
            try allocator.dupe(u8, parsed.text)
        else
            try dupeNormalizedPath(allocator, parsed.text);
        try list.append(allocator, .{ .kind = parsed.kind, .text = duped });
    }
    return list.toOwnedSlice(allocator);
}

fn extractPattern(value: std.json.Value) ?ScopePattern {
    return switch (value) {
        .string => |s| .{ .kind = .any, .text = s },
        .object => |obj| blk: {
            if (obj.get("path")) |inner| {
                if (inner == .string) break :blk .{ .kind = .path, .text = inner.string };
            }
            if (obj.get("url")) |inner| {
                if (inner == .string) break :blk .{ .kind = .url, .text = inner.string };
            }
            break :blk null;
        },
        else => null,
    };
}

fn dupeNormalizedPath(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const out = try allocator.dupe(u8, text);
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return out;
}

/// Encodes one or more matched `CompiledScope`s into the packed wire blob stored on
/// `rpc.Ctx.acl_scope_json`.
///
/// When `has_unscoped_allow` is true, allow restrictions are lifted while ALL `deny` rules from
/// every matching capability remain strictly preserved! Returns `""` only when unrestricted and
/// zero `deny` rules apply.
pub fn encodeCompiledScopes(
    scratch: Allocator,
    platform_id: u8,
    scopes: []const *const CompiledScope,
    has_unscoped_allow: bool,
) Allocator.Error![]const u8 {
    var deny_count: usize = 0;
    var allow_count: usize = 0;
    for (scopes) |s| {
        deny_count += s.deny.len;
        if (!has_unscoped_allow) allow_count += s.allow.len;
    }

    if (has_unscoped_allow and deny_count == 0) return "";
    if (!has_unscoped_allow and deny_count == 0 and allow_count == 0) return "";

    // Zero-allocation fast path when exactly one scoped permission matched on the default platform.
    if (!has_unscoped_allow and scopes.len == 1 and scopes[0].blob.len > 0 and scopes[0].blob_platform == platform_id) {
        return scopes[0].blob;
    }

    var total_bytes: usize = 3; // [magic, platform, flags]
    for (scopes) |s| {
        for (s.deny) |p| total_bytes += 4 + p.text.len;
        if (!has_unscoped_allow) {
            for (s.allow) |p| total_bytes += 4 + p.text.len;
        }
    }

    const out = try scratch.alloc(u8, total_bytes);
    out[0] = magic_prefix;
    out[1] = platform_id;
    out[2] = if (!has_unscoped_allow and allow_count > 0) 1 else 0;

    var pos: usize = 3;
    for (scopes) |s| {
        for (s.deny) |p| pos = writeRecord(out, pos, 0, p);
    }
    if (!has_unscoped_allow) {
        for (scopes) |s| {
            for (s.allow) |p| pos = writeRecord(out, pos, 1, p);
        }
    }
    return out[0..pos];
}

fn writeRecord(out: []u8, pos: usize, rec_type: u8, pattern: ScopePattern) usize {
    out[pos] = rec_type;
    out[pos + 1] = @backingInt(pattern.kind);
    const len_u16: u16 = @intCast(pattern.text.len);
    std.mem.writeInt(u16, out[pos + 2 ..][0..2], len_u16, .little);
    @memcpy(out[pos + 4 .. pos + 4 + pattern.text.len], pattern.text);
    return pos + 4 + pattern.text.len;
}

/// Evaluates `ctx.acl_scope_json` against `target` using `fold_ascii_override` (if provided) or
/// the platform baked into the compiled scope blob (falling back to `default_fold_ascii` for raw
/// JSON scopes).
///
/// Returns `null` when no scope is attached, `true` when permitted, and `false` when blocked.
pub fn evaluateScope(
    ctx: *const rpc.Ctx,
    target: []const u8,
    is_url: bool,
    fold_ascii_override: ?bool,
    default_fold_ascii: bool,
) ?bool {
    const raw = ctx.acl_scope_json;
    if (raw.len == 0) return null;

    if (raw[0] == magic_prefix) {
        return evaluateCompiledBlob(raw, target, is_url, fold_ascii_override);
    }
    return evaluateLegacyJson(ctx.scratch, raw, target, is_url, fold_ascii_override orelse default_fold_ascii);
}

fn matchPathPatternResult(pattern: []const u8, target: []const u8, fold_ascii: bool) MatchResult {
    if (pattern.len > glob.MAX_PATTERN_LEN) return .eval_error;
    const hit = if (fold_ascii)
        glob.matchCaseInsensitive(pattern, target)
    else
        glob.match(pattern, target);
    return if (hit) .matched else .not_matched;
}

fn matchPatternResult(kind: PatternKind, pattern: []const u8, target: []const u8, is_url: bool, fold_ascii: bool) MatchResult {
    if (is_url) {
        if (kind == .path) return .not_matched;
        return urlPatternMatchResult(pattern, target);
    }
    if (kind == .url) return .not_matched;
    return matchPathPatternResult(pattern, target, fold_ascii);
}

fn evaluateCompiledBlob(blob: []const u8, target: []const u8, is_url: bool, fold_ascii_override: ?bool) bool {
    if (blob.len < 3) return false;
    // Platform ordinal 0 = linux (case-sensitive), 1 = macos / 2 = windows (ASCII case-folded).
    const blob_fold_ascii = blob[1] != 0;
    const fold_ascii = fold_ascii_override orelse blob_fold_ascii;
    const saw_allow = (blob[2] & 1) != 0;

    var pos: usize = 3;
    var matched_allow = false;
    while (pos < blob.len) {
        if (pos + 4 > blob.len) return false;
        const rec_type = blob[pos];
        const kind_raw = blob[pos + 1];
        const len = std.mem.readInt(u16, blob[pos + 2 ..][0..2], .little);
        pos += 4;
        if (pos + len > blob.len) return false;
        const pat = blob[pos .. pos + len];
        pos += len;

        const kind: PatternKind = switch (kind_raw) {
            0 => .any,
            1 => .path,
            2 => .url,
            else => return false,
        };

        if (rec_type == 0) {
            switch (matchPatternResult(kind, pat, target, is_url, fold_ascii)) {
                .matched, .eval_error => return false,
                .not_matched => {},
            }
        } else if (rec_type == 1) {
            if (!matched_allow and matchPatternResult(kind, pat, target, is_url, fold_ascii) == .matched) {
                matched_allow = true;
            }
        } else {
            return false;
        }
    }

    if (!saw_allow) return true;
    return matched_allow;
}

/// Streaming fallback for callers/tests that manually assign a JSON array to `ctx.acl_scope_json`
/// without going through `Policy.authorizeCall`.
fn evaluateLegacyJson(
    scratch: Allocator,
    raw_json: []const u8,
    target: []const u8,
    is_url: bool,
    fold_ascii: bool,
) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, raw_json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .array) return false;

    var saw_allow = false;
    var matched = false;
    for (parsed.value.array.items) |entry| {
        if (entry != .object) continue;
        const obj = entry.object;
        if (obj.get("deny")) |deny| {
            if (deny == .array) {
                for (deny.array.items) |item| {
                    const p = extractPattern(item) orelse continue;
                    switch (matchPatternResult(p.kind, p.text, target, is_url, fold_ascii)) {
                        .matched, .eval_error => return false,
                        .not_matched => {},
                    }
                }
            }
        }
        if (obj.get("allow")) |allow| {
            if (allow == .array) {
                for (allow.array.items) |item| {
                    const p = extractPattern(item) orelse continue;
                    saw_allow = true;
                    if (!matched and matchPatternResult(p.kind, p.text, target, is_url, fold_ascii) == .matched) {
                        matched = true;
                    }
                }
            }
        }
    }
    if (!saw_allow) return true;
    return matched;
}

test "urlPatternMatch parses scheme, host, port, and normalized path before globbing" {
    // Valid subdomain & single-segment path wildcards
    try testing.expect(urlPatternMatch("https://*.example.com", "https://api.example.com"));
    try testing.expect(urlPatternMatch("https://*.example.com", "https://sub.example.com"));
    try testing.expect(urlPatternMatch("https://*.example.com", "HTTPS://API.EXAMPLE.COM:443/"));
    try testing.expect(urlPatternMatch("https://example.com/api/*", "https://example.com/api/v1"));
    try testing.expect(urlPatternMatch("https://example.com/api/**", "https://example.com/api/v1/items"));
    try testing.expect(urlPatternMatch("https://example.com:*/api/*", "https://example.com:8443/api/v1"));

    // Authority smuggling, leading/double-dot wildcards, path crossing, port mismatch, and traversal MUST fail!
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://.example.com"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://..example.com"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://.a.example.com"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://a..example.com"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://evil.com/foo.example.com"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://example.com.evil.com"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://api.example.com@evil.com"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "https://api.example.com:8443"));
    try testing.expect(!urlPatternMatch("https://*.example.com", "http://api.example.com"));
    try testing.expect(!urlPatternMatch("https://example.com/api/*", "https://example.com/api/v1/admin"));
    try testing.expect(!urlPatternMatch("https://example.com/api/*", "https://example.com/api/../secret"));
    try testing.expect(!urlPatternMatch("https://example.com/api/*", "https://example.com/api/%2e%2e/secret"));
    try testing.expect(!urlPatternMatch("https://example.com*", "https://example.com.evil.com"));
}

test "3-valued MatchResult surfaces eval_error and fails closed on deny rules" {
    // 1. globMatchFoldResult step-limit overflow -> .eval_error
    const a300: [300]u8 = @splat('a');
    const a1000: [1000]u8 = @splat('a');
    const pat = "*" ++ a300 ++ "b";
    const txt: []const u8 = &a1000;
    try testing.expectEqual(MatchResult.eval_error, globMatchFoldResult(pat, txt, false));
    try testing.expect(!globMatchFold(pat, txt, false));

    // 2. urlPatternMatchResult returns .eval_error for >2048B URL, invalid %, oversized pattern, and bad URLs
    const a2050: [2050]u8 = @splat('a');
    const over_url = "https://secret.example.com/" ++ a2050;
    try testing.expectEqual(MatchResult.eval_error, urlPatternMatchResult("https://secret.example.com/**", over_url));
    try testing.expectEqual(MatchResult.eval_error, urlPatternMatchResult("https://secret.example.com/**", "https://secret.example.com/%ZZ"));
    const a1024: [1024]u8 = @splat('a');
    const over_pat = "https://secret.example.com/" ++ a1024;
    try testing.expectEqual(MatchResult.eval_error, urlPatternMatchResult(over_pat, "https://secret.example.com/a"));
    try testing.expectEqual(MatchResult.eval_error, urlPatternMatchResult("not-a-url-pat", "https://secret.example.com/"));

    // 3. Mismatched PatternKind returns .not_matched (never .eval_error)
    try testing.expectEqual(MatchResult.not_matched, matchPatternResult(.path, "/app/**", "https://example.com/", true, false));
    try testing.expectEqual(MatchResult.not_matched, matchPatternResult(.url, "https://example.com/**", "/app/x", false, false));

    // 4. Both compiled blob and legacy JSON fail closed when a deny URL evaluation errors!
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const deny_only_scope: CompiledScope = .{
        .deny = &.{.{ .kind = .url, .text = "https://secret.example.com/**" }},
    };
    const scopes = [_]*const CompiledScope{&deny_only_scope};
    const blob = try encodeCompiledScopes(arena.allocator(), 0, &scopes, true);
    var blob_ctx = rpc.Ctx.init(testing.io, arena.allocator());
    blob_ctx.acl_scope_json = blob;
    try testing.expectEqual(@as(?bool, true), evaluateScope(&blob_ctx, "https://public.example.com/ok", true, null, false));
    try testing.expectEqual(@as(?bool, false), evaluateScope(&blob_ctx, over_url, true, null, false));

    var legacy_ctx = rpc.Ctx.init(testing.io, arena.allocator());
    legacy_ctx.acl_scope_json = "[{\"deny\":[{\"url\":\"https://secret.example.com/**\"}]}]";
    try testing.expectEqual(@as(?bool, true), evaluateScope(&legacy_ctx, "https://public.example.com/ok", true, null, false));
    try testing.expectEqual(@as(?bool, false), evaluateScope(&legacy_ctx, over_url, true, null, false));
}
