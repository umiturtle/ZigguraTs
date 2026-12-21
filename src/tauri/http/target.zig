//! Sealed, pre-validated HTTP targets shared by `plugin:http` and `plugin:updater`.
//!
//! `ValidatedUrl` proves that a URL has a well-formed `http(s)` scheme, host and port (and, when
//! requested, a non-private host literal). `AuthorizedHttpTarget` additionally proves the URL passed
//! `HttpScope.checkUrl` and the per-window ACL URL scope. Both carry a file-private seal pointer, so a
//! transport that demands one can tell it was minted by `parse` / `authorize` rather than hand-built.
//!
//! Zig has no private fields; the seal is therefore an address of a file-private variable which only
//! this file can name, and `verifySeal()` re-checks it at runtime (defense in depth against
//! `undefined`, zero-initialised or `@bitCast`-forged values).

const std = @import("std");
const Io = std.Io;

const rpc = @import("zts_rpc");
const acl = @import("../acl.zig");
const scope = @import("scope.zig");

const Seal = opaque {};
var seal_backing: u8 = 0;

fn sealPtr() *const Seal {
    return @ptrCast(&seal_backing);
}

/// Options for `ValidatedUrl.parse`.
pub const ParseOptions = struct {
    /// Rejects loopback / private / link-local / reserved host literals and `localhost`.
    block_private_hosts: bool = true,
};

/// An absolute `http(s)` URL whose scheme, host and port were validated. Borrows the URL bytes.
///
/// `_seal` proves the token was minted by this module (it blocks unminted struct literals and `undefined`); it does NOT make the token immutable after minting, so callers must treat minted tokens as immutable.
pub const ValidatedUrl = struct {
    /// The full URL text this value was parsed from (borrowed, not copied).
    url: []const u8,
    /// Host exactly as written in the URL (IPv6 literals keep their brackets).
    host: []const u8,
    /// Effective TCP port (explicit, or `80` / `443` by scheme); never `0`.
    port: u16,
    /// `true` for `https`, `false` for `http`.
    tls: bool,
    /// Whether the private-host guard was applied when this value was minted.
    private_hosts_blocked: bool,
    /// Opaque seal proving this value came from `parse`; see `verifySeal`. It proves minting, not immutability.
    _seal: *const Seal,

    /// Validates `url` (scheme, userinfo-free host, port, control bytes) and, when
    /// `opts.block_private_hosts`, rejects private host literals and `localhost`.
    pub fn parse(url: []const u8, opts: ParseOptions) scope.ScopeError!ValidatedUrl {
        const p = try scope.parseHttpUrl(url);
        const port = p.effectivePort() orelse return error.InvalidUrl;
        if (port == 0) return error.InvalidUrl;
        const bracketed = p.host[0] == '[';
        if (bracketed) {
            if (p.host.len < 3 or p.host[p.host.len - 1] != ']') return error.InvalidUrl;
        } else {
            _ = Io.net.HostName.init(p.host) catch return error.InvalidUrl;
        }
        if (opts.block_private_hosts and scope.isPrivateHost(p.host)) return error.PrivateAddressBlocked;
        return .{
            .url = url,
            .host = p.host,
            .port = port,
            .tls = std.ascii.eqlIgnoreCase(p.scheme, "https"),
            .private_hosts_blocked = opts.block_private_hosts,
            ._seal = sealPtr(),
        };
    }

    /// Whether this value was produced by `parse` (and not forged or left `undefined`).
    /// It does not detect post-mint field mutation; callers must treat the value as immutable.
    pub fn verifySeal(self: ValidatedUrl) bool {
        return self._seal == sealPtr();
    }
};

/// A request target that passed the URL scope, the optional ACL URL scope and `ValidatedUrl.parse`.
///
/// `_seal` proves the token was minted by this module (it blocks unminted struct literals and `undefined`); it does NOT make the token immutable after minting, so callers must treat minted tokens as immutable.
pub const AuthorizedHttpTarget = struct {
    /// The validated URL (borrowed; must outlive the request it authorizes).
    url: ValidatedUrl,
    /// Whether the transport must reject private resolved addresses for this target.
    block_private_hosts: bool,
    /// Opaque seal proving this value came from `authorize`; see `verifySeal`. It proves minting, not immutability.
    _seal: *const Seal,

    /// Authorizes `url` against `http_scope` (allow/deny globs, SSRF guard) and, when `acl_ctx` is
    /// non-null, `acl.scopeAllowsUrl`, then validates it with the scope's `block_private_hosts`.
    pub fn authorize(
        http_scope: *const scope.HttpScope,
        acl_ctx: ?*const rpc.Ctx,
        url: []const u8,
    ) scope.ScopeError!AuthorizedHttpTarget {
        try http_scope.checkUrl(url);
        if (acl_ctx) |c| {
            if (!acl.scopeAllowsUrl(c, url)) return error.UrlNotAllowed;
        }
        const validated = try ValidatedUrl.parse(url, .{ .block_private_hosts = http_scope.block_private_hosts });
        return .{
            .url = validated,
            .block_private_hosts = http_scope.block_private_hosts,
            ._seal = sealPtr(),
        };
    }

    /// Whether this value (and its inner `ValidatedUrl`) was minted by `authorize`.
    /// It does not detect post-mint field mutation; callers must treat the value as immutable.
    pub fn verifySeal(self: AuthorizedHttpTarget) bool {
        return self._seal == sealPtr() and self.url.verifySeal();
    }
};

test "ValidatedUrl.parse accepts http(s), derives port and tls" {
    const t = std.testing;
    const a = try ValidatedUrl.parse("https://example.com/x?y=1", .{});
    try t.expect(a.tls and a.port == 443 and a.verifySeal());
    try t.expectEqualStrings("example.com", a.host);
    const b = try ValidatedUrl.parse("http://example.com:8080/", .{});
    try t.expect(!b.tls and b.port == 8080);
    const c = try ValidatedUrl.parse("http://[2001:db8::1]/", .{});
    try t.expectEqualStrings("[2001:db8::1]", c.host);
    try t.expectEqual(@as(u16, 80), c.port);
}

test "ValidatedUrl.parse rejects bad schemes, hosts, ports and userinfo" {
    const t = std.testing;
    try t.expectError(error.InvalidUrl, ValidatedUrl.parse("ftp://example.com/", .{}));
    try t.expectError(error.InvalidUrl, ValidatedUrl.parse("file:///etc/passwd", .{}));
    try t.expectError(error.InvalidUrl, ValidatedUrl.parse("http://user@example.com/", .{}));
    try t.expectError(error.InvalidUrl, ValidatedUrl.parse("http:///x", .{}));
    try t.expectError(error.InvalidUrl, ValidatedUrl.parse("http://example.com:0/", .{}));
    try t.expectError(error.InvalidUrl, ValidatedUrl.parse("http://exa mple.com/", .{}));
    try t.expectError(error.InvalidUrl, ValidatedUrl.parse("", .{}));
}

test "ValidatedUrl.parse private-host guard follows block_private_hosts" {
    const t = std.testing;
    const blocked = [_][]const u8{
        "http://127.0.0.1/",       "http://localhost/",    "http://[::1]/",
        "http://10.0.0.1/",        "http://2130706433/",   "http://[::ffff:7f00:1]/",
        "http://169.254.169.254/", "http://[fe80::1]:80/",
    };
    for (blocked) |u| {
        try t.expectError(error.PrivateAddressBlocked, ValidatedUrl.parse(u, .{}));
        const v = try ValidatedUrl.parse(u, .{ .block_private_hosts = false });
        try t.expect(v.verifySeal() and !v.private_hosts_blocked);
    }
}

test "forged or undefined seals fail verifySeal" {
    const t = std.testing;
    var v = try ValidatedUrl.parse("https://example.com/", .{});
    try t.expect(v.verifySeal());
    const bogus: *const Seal = @ptrFromInt(16);
    v._seal = bogus;
    try t.expect(!v.verifySeal());
    var other: u8 = 0;
    v._seal = @ptrCast(&other);
    try t.expect(!v.verifySeal());
}

test "AuthorizedHttpTarget.authorize enforces scope allow/deny and private hosts" {
    const t = std.testing;
    const sc: scope.HttpScope = .{ .allow = &.{"https://api.example.com/**"}, .deny = &.{"https://api.example.com/secret/**"} };
    const ok = try AuthorizedHttpTarget.authorize(&sc, null, "https://api.example.com/v1");
    try t.expect(ok.verifySeal() and ok.block_private_hosts and ok.url.verifySeal());
    try t.expectError(error.UrlNotAllowed, AuthorizedHttpTarget.authorize(&sc, null, "https://api.example.com/secret/x"));
    try t.expectError(error.UrlNotAllowed, AuthorizedHttpTarget.authorize(&sc, null, "https://evil.example/"));
    try t.expectError(error.InvalidUrl, AuthorizedHttpTarget.authorize(&sc, null, "ftp://api.example.com/"));

    const open: scope.HttpScope = .{ .allow = &.{"http://**"}, .block_private_hosts = false };
    const lo = try AuthorizedHttpTarget.authorize(&open, null, "http://127.0.0.1:9/");
    try t.expect(!lo.block_private_hosts and !lo.url.private_hosts_blocked);
    const closed: scope.HttpScope = .{ .allow = &.{"http://**"} };
    try t.expectError(error.PrivateAddressBlocked, AuthorizedHttpTarget.authorize(&closed, null, "http://127.0.0.1:9/"));
}
