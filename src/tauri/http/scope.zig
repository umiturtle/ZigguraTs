//! URL scope for `plugin:http`: allow/deny globs, SSRF guard, redirect policy, method and
//! header validation. Pure functions, no sockets, identical on every OS.

const std = @import("std");
const testing = std.testing;
const core = @import("zts_core");

const glob = core.glob;
const net = std.Io.net;

/// Longest request URL accepted, in bytes.
pub const max_url_len = 2048;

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

/// Resolves a `Location` value against `base`: absolute `http(s)` URLs are returned as-is and
/// absolute paths (`/x`) are joined onto the origin of `base`. Anything else is rejected.
pub fn resolveLocation(buf: []u8, base: []const u8, location: []const u8) ScopeError![]const u8 {
    if (location.len == 0) return error.InvalidUrl;
    if (location[0] == '/' and !(location.len > 1 and location[1] == '/')) {
        const p = try parseHttpUrl(base);
        var w: std.Io.Writer = .fixed(buf);
        w.print("{s}://{s}", .{ p.scheme, p.host }) catch return error.InvalidUrl;
        if (p.port) |port| w.print(":{d}", .{port}) catch return error.InvalidUrl;
        w.writeAll(location) catch return error.InvalidUrl;
        _ = try parseHttpUrl(w.buffered());
        return w.buffered();
    }
    _ = try parseHttpUrl(location);
    return location;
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
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", "//evil.com/"));
    try testing.expectError(error.InvalidUrl, resolveLocation(&buf, "https://a.com/x", "relative"));

    try validateMethod("PATCH");
    try testing.expectError(error.InvalidMethod, validateMethod("get"));
    try testing.expectError(error.InvalidMethod, validateMethod("CONNECT"));
    try validateHeader("X-Token", "abc");
    try testing.expectError(error.InvalidHeader, validateHeader("X-Token", "a\r\nInjected: 1"));
    try testing.expectError(error.InvalidHeader, validateHeader("Bad Name", "v"));
}
