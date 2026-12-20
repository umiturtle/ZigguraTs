//! URL scope for `plugin:http`: allow/deny globs, SSRF guard, redirect policy, method and
//! header validation. Pure functions, no sockets, identical on every OS.

const std = @import("std");
const testing = std.testing;
const core = @import("zts_core");

const glob = core.glob;
const net = std.Io.net;

/// Longest request URL accepted, in bytes. This bounds the *total* URL length (leaving room for long
/// signed query strings); the ACL URL matcher separately bounds only the decoded path component
/// (`norm_buf: [2048]u8` in `acl_scope.zig`) and fails closed there.
pub const max_url_len = 8192;

/// Errors raised while checking a URL, method or header.
pub const ScopeError = error{
    /// Malformed URL, non-`http(s)` scheme, userinfo, or forbidden bytes.
    InvalidUrl,
    /// The URL matched no `allow` rule, or matched a `deny` rule.
    UrlNotAllowed,
    /// The host is loopback, private, link-local or otherwise internal.
    PrivateAddressBlocked,
    /// A redirect target was refused by the redirect policy.
    RedirectNotAllowed,
    /// The HTTP method is not a known, upper-case token.
    InvalidMethod,
    /// A header name or value contains forbidden bytes.
    InvalidHeader,
};

/// How `fetch_send` treats `3xx` responses carrying a `Location`.
pub const RedirectPolicy = enum {
    /// Never follow redirects; a redirect response is an error.
    deny,
    /// Follow only redirects that stay on the original origin.
    same_origin,
    /// Follow any redirect whose target passes the scope again.
    in_scope,
};

/// URL allow/deny rules for `plugin:http`. `deny` always wins over `allow`, and an empty
/// `allow` list means nothing is reachable (fail closed).
pub const HttpScope = struct {
    /// Glob patterns (`core.glob`) matched against the normalized URL, e.g. `https://api.example.com/**`.
    allow: []const []const u8 = &.{},
    /// Glob patterns that reject a URL even when an `allow` rule matches.
    deny: []const []const u8 = &.{},
    /// Rejects loopback / private / link-local / reserved IP literals and `localhost`.
    block_private_hosts: bool = true,
    /// Redirect handling; every hop is checked against the scope again.
    redirect_policy: RedirectPolicy = .in_scope,
    /// Maximum number of redirect hops followed.
    max_redirects: u8 = 5,
    /// Maximum response body size in bytes; reading past it fails with `ResponseTooLarge`.
    max_response_bytes: usize = 16 * 1024 * 1024,

    /// Checks `url` against the scheme rules, the SSRF guard and the allow/deny globs.
    pub fn checkUrl(self: *const HttpScope, url: []const u8) ScopeError!void {
        var buf: [max_url_len]u8 = undefined;
        const parsed = try parseHttpUrl(url);
        const norm = normalize(&buf, parsed) catch return error.InvalidUrl;
        if (self.block_private_hosts and isPrivateHost(parsed.host)) return error.PrivateAddressBlocked;
        for (self.deny) |p| if (glob.match(p, norm)) return error.UrlNotAllowed;
        for (self.allow) |p| if (glob.match(p, norm)) return;
        return error.UrlNotAllowed;
    }

    /// Checks one redirect hop from `from` to `to` (both absolute).
    pub fn checkRedirect(self: *const HttpScope, from: []const u8, to: []const u8) ScopeError!void {
        switch (self.redirect_policy) {
            .deny => return error.RedirectNotAllowed,
            .same_origin => if (!core.url.isSameOrigin(from, to)) return error.RedirectNotAllowed,
            .in_scope => {},
        }
        try self.checkUrl(to);
    }
};

/// Parses an absolute `http(s)` URL, rejecting control bytes, whitespace, backslashes,
/// non-ASCII bytes, userinfo (`user@host`) and empty hosts.
pub fn parseHttpUrl(url: []const u8) ScopeError!core.url.ParsedUrl {
    if (url.len == 0 or url.len > max_url_len) return error.InvalidUrl;
    for (url) |c| if (c <= 0x20 or c >= 0x7f or c == '\\') return error.InvalidUrl;
    const p = core.url.ParsedUrl.parse(url) catch return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(p.scheme, "http") and !std.ascii.eqlIgnoreCase(p.scheme, "https")) return error.InvalidUrl;
    if (p.host.len == 0 or std.mem.indexOfScalar(u8, p.host, '@') != null) return error.InvalidUrl;
    return p;
}

/// Writes `scheme://host[:port]path[?query]` with scheme and host lower-cased; the fragment is dropped.
fn normalize(buf: []u8, p: core.url.ParsedUrl) error{WriteFailed}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (p.scheme) |c| try w.writeByte(std.ascii.toLower(c));
    try w.writeAll("://");
    for (p.host) |c| try w.writeByte(std.ascii.toLower(c));
    if (p.port) |port| try w.print(":{d}", .{port});
    try w.writeAll(p.path);
    if (p.query) |q| try w.print("?{s}", .{q});
    return w.buffered();
}

/// Resolves a `Location` value against `base` per RFC 3986 §5.2 and re-validates the result.
///
/// Handles absolute `http(s)` URLs, scheme-relative (`//host/p`), root-relative (`/p`),
/// directory-relative (`p`, `./p`, `../p`, with `.`/`..` dot segments removed), query-only (`?q`)
/// and fragment-only (`#f`) references. The fragment is always dropped. Control characters,
/// backslashes, non-`http(s)` schemes and results longer than `max_url_len` are rejected.
pub fn resolveLocation(buf: []u8, base: []const u8, location: []const u8) ScopeError![]const u8 {
    if (location.len == 0 or location.len > max_url_len) return error.InvalidUrl;
    for (location) |c| if (c <= 0x20 or c >= 0x7f or c == '\\') return error.InvalidUrl;
    const ref = location[0 .. std.mem.indexOfScalar(u8, location, '#') orelse location.len];

    var w: std.Io.Writer = .fixed(buf);
    if (hasScheme(ref)) {
        const p = try parseHttpUrl(ref);
        return writeNormalizedParsed(&w, p);
    }
    const b = try parseHttpUrl(base);
    if (std.mem.startsWith(u8, ref, "//")) {
        var tmp: [max_url_len]u8 = undefined;
        var tw: std.Io.Writer = .fixed(&tmp);
        tw.print("{s}:{s}", .{ b.scheme, ref }) catch return error.InvalidUrl;
        const p = try parseHttpUrl(tw.buffered());
        return writeNormalizedParsed(&w, p);
    }
    w.print("{s}://{s}", .{ b.scheme, b.host }) catch return error.InvalidUrl;
    if (b.port) |port| w.print(":{d}", .{port}) catch return error.InvalidUrl;

    const ref_path_end = std.mem.indexOfScalar(u8, ref, '?') orelse ref.len;
    const ref_path = ref[0..ref_path_end];
    const ref_query: ?[]const u8 = if (ref_path_end < ref.len) ref[ref_path_end + 1 ..] else null;
    if (ref_path.len == 0) {
        // Query-only or fragment-only: keep the base path (and the base query unless replaced).
        w.writeAll(b.path) catch return error.InvalidUrl;
        const q = ref_query orelse b.query;
        if (q) |qq| w.print("?{s}", .{qq}) catch return error.InvalidUrl;
    } else {
        var merged: [max_url_len]u8 = undefined;
        const joined = if (ref_path[0] == '/') ref_path else blk: {
            const dir_end = (std.mem.lastIndexOfScalar(u8, b.path, '/') orelse 0) + 1;
            var mw: std.Io.Writer = .fixed(&merged);
            mw.writeAll(b.path[0..dir_end]) catch return error.InvalidUrl;
            mw.writeAll(ref_path) catch return error.InvalidUrl;
            break :blk mw.buffered();
        };
        var cleaned: [max_url_len]u8 = undefined;
        const path = removeDotSegments(&cleaned, joined) orelse return error.InvalidUrl;
        w.writeAll(path) catch return error.InvalidUrl;
        if (ref_query) |qq| w.print("?{s}", .{qq}) catch return error.InvalidUrl;
    }
    _ = try parseHttpUrl(w.buffered());
    return w.buffered();
}

/// Re-emits a parsed `http(s)` URL with RFC 3986 §5.2.4 dot segments removed from its path.
fn writeNormalizedParsed(w: *std.Io.Writer, p: core.url.ParsedUrl) ScopeError![]const u8 {
    w.print("{s}://{s}", .{ p.scheme, p.host }) catch return error.InvalidUrl;
    if (p.port) |port| w.print(":{d}", .{port}) catch return error.InvalidUrl;
    const raw_path = if (p.path.len == 0) "/" else p.path;
    if (raw_path[0] != '/') return error.InvalidUrl;
    var cleaned: [max_url_len]u8 = undefined;
    const norm_path = removeDotSegments(&cleaned, raw_path) orelse return error.InvalidUrl;
    w.writeAll(norm_path) catch return error.InvalidUrl;
    if (p.query) |q| w.print("?{s}", .{q}) catch return error.InvalidUrl;
    _ = try parseHttpUrl(w.buffered());
    return w.buffered();
}

/// Whether `ref` starts with `scheme:` (RFC 3986 §3.1), i.e. is not a relative reference.
fn hasScheme(ref: []const u8) bool {
    if (ref.len == 0 or !std.ascii.isAlphabetic(ref[0])) return false;
    for (ref[1..]) |c| {
        if (c == ':') return true;
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    return false;
}

/// RFC 3986 §5.2.4 for an absolute `path` (leading `/`); `..` never climbs above the root.
fn removeDotSegments(out: []u8, path: []const u8) ?[]const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        const last = it.peek() == null;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            if (seg.len == 2) n = std.mem.lastIndexOfScalar(u8, out[0..n], '/') orelse 0;
            if (last) {
                if (n + 1 > out.len) return null;
                out[n] = '/';
                n += 1;
            }
            continue;
        }
        if (n + 1 + seg.len > out.len) return null;
        out[n] = '/';
        @memcpy(out[n + 1 ..][0..seg.len], seg);
        n += 1 + seg.len;
    }
    if (n == 0) return "/";
    return out[0..n];
}

fn isPrivateV4(b: [4]u8) bool {
    return b[0] == 0 or b[0] == 10 or b[0] == 127 or b[0] >= 224 or
        (b[0] == 100 and b[1] & 0xc0 == 64) or
        (b[0] == 169 and b[1] == 254) or
        (b[0] == 172 and b[1] & 0xf0 == 16) or
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 192 and b[1] == 0 and b[2] == 0) or
        (b[0] == 198 and b[1] & 0xfe == 18);
}

fn isPrivateV6(b: [16]u8) bool {
    const zero10 = std.mem.allEqual(u8, b[0..10], 0);
    if (zero10 and b[10] == 0xff and b[11] == 0xff) return isPrivateV4(b[12..16].*); // ::ffff:a.b.c.d (IPv4-mapped)
    if (zero10 and b[10] == 0 and b[11] == 0) return true; // ::, ::1, ::a.b.c.d (deprecated)
    if (std.mem.allEqual(u8, b[0..8], 0) and b[8] == 0xff and b[9] == 0xff and b[10] == 0 and b[11] == 0) return true; // ::ffff:0:0/96 SIIT
    if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b) {
        if (b[4] == 0x00 and b[5] == 0x01) return true; // 64:ff9b:1::/48 RFC 8215 local-use NAT64
        if (std.mem.allEqual(u8, b[4..12], 0)) return isPrivateV4(b[12..16].*); // 64:ff9b::/96 RFC 6052 well-known NAT64
    }
    if (b[0] == 0x20 and b[1] == 0x02) return true; // 2002::/16 6to4
    return b[0] & 0xfe == 0xfc or (b[0] == 0xfe and b[1] & 0xc0 == 0x80) or b[0] == 0xff;
}

/// Whether `addr` is a loopback, private, link-local, multicast, or reserved IP address.
pub fn isPrivateIp(addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |ip4| isPrivateV4(ip4.bytes),
        .ip6 => |ip6| isPrivateV6(ip6.bytes),
    };
}

/// Strict Web Origin equality (`scheme`, ASCII-lowercased `host`, normalized default port).
pub fn isSameOrigin(a: []const u8, b: []const u8) bool {
    return core.url.isSameOrigin(a, b);
}

fn isNumericLabel(lbl: []const u8) bool {
    if (lbl.len == 0) return false;
    if (lbl.len > 2 and lbl[0] == '0' and lbl[1] == 'x') {
        for (lbl[2..]) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    for (lbl) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Whether `host` names a loopback / private / link-local / reserved address, `localhost`,
/// or an ambiguous numeric form (`2130706433`, `0x7f.1`, `017.0.0.1`) some resolvers accept.
/// Transports that resolve DNS should also call `isPrivateIp` on resolved addresses to stop rebinding.
pub fn isPrivateHost(host_in: []const u8) bool {
    var host = host_in;
    if (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    if (host.len == 0) return true;
    if (host[0] == '[') {
        if (host.len < 2 or host[host.len - 1] != ']') return true;
        const inner = host[1 .. host.len - 1];
        const a = net.Ip6Address.parse(inner, 0) catch {
            return switch (net.Ip6Address.Unresolved.parse(inner)) {
                .success => |u| isPrivateV6(u.bytes),
                else => true,
            };
        };
        return isPrivateV6(a.bytes);
    }
    var lower: [256]u8 = undefined;
    if (host.len > lower.len) return true;
    const h = std.ascii.lowerString(&lower, host);
    if (h[0] == '.' or h[h.len - 1] == '.' or std.mem.indexOf(u8, h, "..") != null) return true;
    if (std.mem.eql(u8, h, "localhost") or std.mem.endsWith(u8, h, ".localhost")) return true;

    var it = std.mem.splitScalar(u8, h, '.');
    var label_count: usize = 0;
    var non_empty_count: usize = 0;
    var all_numeric = true;
    var has_hex_or_octal = false;
    while (it.next()) |lbl| {
        label_count += 1;
        if (lbl.len == 0) continue;
        non_empty_count += 1;
        if (!isNumericLabel(lbl)) {
            all_numeric = false;
            break;
        }
        if ((lbl.len > 2 and lbl[0] == '0' and lbl[1] == 'x') or (lbl.len > 1 and lbl[0] == '0')) {
            has_hex_or_octal = true;
        }
    }
    if (non_empty_count == 0) return true;
    if (all_numeric) {
        if (has_hex_or_octal or label_count != 4) return true;
        const a = net.Ip4Address.parse(h, 0) catch return true;
        return isPrivateV4(a.bytes);
    }
    return false;
}

/// Whether `method` is one of the HTTP methods `plugin:http` sends.
pub fn validateMethod(method: []const u8) ScopeError!void {
    const ok = [_][]const u8{ "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS" };
    for (ok) |m| if (std.mem.eql(u8, m, method)) return;
    return error.InvalidMethod;
}

/// Rejects header names that are not RFC 9110 tokens and values containing CR, LF or NUL.
pub fn validateHeader(name: []const u8, value: []const u8) ScopeError!void {
    if (name.len == 0) return error.InvalidHeader;
    for (name) |c| {
        const tok = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
        if (!tok) return error.InvalidHeader;
    }
    for (value) |c| if (c == '\r' or c == '\n' or c == 0) return error.InvalidHeader;
}

test "HttpScope deny wins, empty allow fails closed, case-insensitive host" {
    const s: HttpScope = .{
        .allow = &.{"https://*.example.com/**"},
        .deny = &.{"https://admin.example.com/**"},
    };
    try s.checkUrl("https://api.example.com/v1/x?q=1");
    try s.checkUrl("HTTPS://API.Example.COM/v1");
    try testing.expectError(error.UrlNotAllowed, s.checkUrl("https://admin.example.com/x"));
    try testing.expectError(error.UrlNotAllowed, s.checkUrl("https://ADMIN.example.com/x"));
    try testing.expectError(error.UrlNotAllowed, s.checkUrl("https://evil.com/x"));
    try testing.expectError(error.InvalidUrl, s.checkUrl("ftp://api.example.com/x"));
    try testing.expectError(error.InvalidUrl, s.checkUrl("https://user@api.example.com/x"));
    try testing.expectError(error.InvalidUrl, s.checkUrl("https://api.example.com/a b"));
    try testing.expectError(error.InvalidUrl, s.checkUrl("https://api.example.com\\@evil.com/"));
    const empty: HttpScope = .{};
    try testing.expectError(error.UrlNotAllowed, empty.checkUrl("https://example.com/"));
}

test "isPrivateHost covers loopback, private, mapped, mixed hex/octal/shorthand and >256B fail-closed" {
    const blocked = [_][]const u8{
        "localhost",           "LOCALHOST.",           "a.localhost",        "127.0.0.1",      "10.1.2.3",             "172.16.0.1",
        "192.168.1.1",         "169.254.169.254",      "0.0.0.0",            "100.64.0.1",     "[::1]",                "[::]",
        "[fe80::1]",           "[fd00::1]",            "[::ffff:127.0.0.1]", "2130706433",     "0x7f.1",               "017.0.0.1",
        "[64:ff9b::a00:1]",    "127.0x0.0.1",          "0x7f.0.0.1",         "0X7F.0.0.1",     "0177.0.0.1",           "127.01.0.1",
        "127.1",               "0x7f000001",           "127..0.1",           "..",             "[fe80::1%eth0]",       "localhost..",
        "a.localhost..",       ".example.com",         "example..com",       "[64:ff9b:1::1]", "[64:ff9b:1::8.8.8.8]", "[2002::1]",
        "[2002:0808:0808::1]", "[::ffff:0:127.0.0.1]", "[::ffff:0:8.8.8.8]",
    };
    for (blocked) |h| if (!isPrivateHost(h)) {
        std.debug.print("not blocked: {s}\n", .{h});
        return error.TestUnexpectedResult;
    };
    const long_host: [257]u8 = @splat('a');
    try testing.expect(isPrivateHost(&long_host));

    const public = [_][]const u8{
        "example.com",     "example.com.",     "8.8.8.8",       "93.184.216.34",  "172.32.0.1",
        "[2001:db8::1]",   "[::ffff:8.8.8.8]", "1password.com", "0x.example.com", "127.example.com",
        "0x1.example.com",
    };
    for (public) |h| try testing.expect(!isPrivateHost(h));
}

test "resolveLocation follows RFC 3986 relative references and dot segments" {
    var buf: [max_url_len]u8 = undefined;
    const base = "https://a.com:8443/dir/sub/file.json?old=1#frag";
    const cases = [_][2][]const u8{
        .{ "v2/manifest.json", "https://a.com:8443/dir/sub/v2/manifest.json" },
        .{ "./v2/manifest.json", "https://a.com:8443/dir/sub/v2/manifest.json" },
        .{ "../v2/manifest.json", "https://a.com:8443/dir/v2/manifest.json" },
        .{ "../../../../etc/x", "https://a.com:8443/etc/x" },
        .{ "../", "https://a.com:8443/dir/" },
        .{ ".", "https://a.com:8443/dir/sub/" },
        .{ "a/./b/../c?q=1#f", "https://a.com:8443/dir/sub/a/c?q=1" },
        .{ "/v2/manifest.json#x", "https://a.com:8443/v2/manifest.json" },
        .{ "?sig=abc", "https://a.com:8443/dir/sub/file.json?sig=abc" },
        .{ "#only", "https://a.com:8443/dir/sub/file.json?old=1" },
        .{ "//cdn.example.com/p", "https://cdn.example.com/p" },
        .{ "http://b.com/x", "http://b.com/x" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], try resolveLocation(&buf, base, c[0]));
    try testing.expectEqualStrings("https://a.com/v2", try resolveLocation(&buf, "https://a.com", "v2"));
    // Relative hops cannot change the host, so they cannot bypass SSRF / scope checks.
    const hop = try resolveLocation(&buf, "https://a.com/x/y", "../../private");
    try testing.expectEqualStrings("https://a.com/private", hop);
    // Over-long results are rejected instead of truncated.
    var long: [max_url_len]u8 = undefined;
    @memset(&long, 'a');
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", &long));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", long[0 .. max_url_len - 10]));
}

test "isPrivateIp and isSameOrigin match expected SSRF and origin boundaries" {
    try testing.expect(isPrivateIp(try net.IpAddress.parse("127.0.0.1", 80)));
    try testing.expect(isPrivateIp(try net.IpAddress.parse("10.0.0.1", 443)));
    try testing.expect(isPrivateIp(try net.IpAddress.parse("::1", 443)));
    try testing.expect(isPrivateIp(try net.IpAddress.parse("::ffff:127.0.0.1", 80)));
    try testing.expect(isPrivateIp(try net.IpAddress.parse("64:ff9b:1::8.8.8.8", 443)));
    try testing.expect(isPrivateIp(try net.IpAddress.parse("2002:0808:0808::1", 443)));
    try testing.expect(isPrivateIp(try net.IpAddress.parse("::ffff:0:8.8.8.8", 443)));
    try testing.expect(!isPrivateIp(try net.IpAddress.parse("93.184.216.34", 443)));
    try testing.expect(!isPrivateIp(try net.IpAddress.parse("2001:db8::1", 443)));
    try testing.expect(!isPrivateIp(try net.IpAddress.parse("::ffff:8.8.8.8", 443)));

    try testing.expect(isSameOrigin("https://example.com:443/a", "HTTPS://EXAMPLE.COM/b"));
    try testing.expect(!isSameOrigin("https://example.com/a", "http://example.com/a"));
    try testing.expect(!isSameOrigin("https://a.example.com/a", "https://b.example.com/a"));
    try testing.expect(!isSameOrigin("https://example.com:8443/a", "https://example.com/a"));
}

test "redirect policy, Location resolution, methods and headers" {
    var s: HttpScope = .{ .allow = &.{"https://**"}, .redirect_policy = .same_origin };
    try s.checkRedirect("https://a.com/x", "https://a.com/y");
    try testing.expectError(error.RedirectNotAllowed, s.checkRedirect("https://a.com/x", "https://b.com/y"));
    s.redirect_policy = .deny;
    try testing.expectError(error.RedirectNotAllowed, s.checkRedirect("https://a.com/x", "https://a.com/y"));
    s.redirect_policy = .in_scope;
    try testing.expectError(error.PrivateAddressBlocked, s.checkRedirect("https://a.com/x", "https://127.0.0.1/"));

    var buf: [max_url_len]u8 = undefined;
    try testing.expectEqualStrings("https://a.com:8443/next", try resolveLocation(&buf, "https://a.com:8443/x", "/next"));
    try testing.expectEqualStrings("https://b.com/", try resolveLocation(&buf, "https://a.com/x", "https://b.com/"));
    try testing.expectEqualStrings("https://evil.com/", try resolveLocation(&buf, "https://a.com/x", "//evil.com/"));
    try testing.expectEqualStrings("https://cdn.example/latest.json", try resolveLocation(&buf, "https://a.com/x", "//cdn.example/releases/../latest.json"));
    try testing.expectEqualStrings("https://cdn.example/a/c.json?v=1", try resolveLocation(&buf, "https://a.com/x", "https://cdn.example/a/b/../c.json?v=1#frag"));
    try testing.expectEqualStrings("https://cdn.example/c.json", try resolveLocation(&buf, "https://a.com/x", "https://cdn.example/../../c.json"));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", "//"));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", "ftp://a.com/"));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", "javascript:alert(1)"));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", "a\\b"));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", "a\nb"));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", ""));

    try validateMethod("PATCH");
    try testing.expectError(error.InvalidMethod, validateMethod("get"));
    try testing.expectError(error.InvalidMethod, validateMethod("CONNECT"));
    try validateHeader("X-Token", "abc");
    try testing.expectError(error.InvalidHeader, validateHeader("X-Token", "a\r\nInjected: 1"));
    try testing.expectError(error.InvalidHeader, validateHeader("Bad Name", "v"));
}
