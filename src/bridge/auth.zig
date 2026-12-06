//! Cryptographic Session Tokens & Multi-Layer CSRF / DNS-Rebinding Defense (`src/bridge/auth.zig`).
//!
//! Protects every route (`GET /`, `POST /__zts_ipc__/<cmd>`, and `GET /__zts_events__`) against
//! local cross-site attacks (DNS rebinding, malicious browser tabs, `<form>` CSRF, `<script>` hijacking):
//! 1. **Explicit Trusted `Host` Validation** (`127.0.0.1:<port>`, `localhost:<port>`, `[::1]:<port>`,
//!    plus configured `allowed_hosts`) on every route before HTML delivery or cookie issuance.
//! 2. **256-bit `HttpOnly; SameSite=Strict` Session Cookie** (`__zts_session=<64 hex>`)
//! 3. **256-bit Injected Header Token** (`Tauri-Invoke-Key` / `X-Zts-Invoke-Key`)
//! 4. **Strict Web `Origin` Verification** (`same_host` against a validated `Host`, or explicit allowlist)
//!
//! Token generation fails closed on OS CSPRNG errors, and all secret comparisons use
//! `std.crypto.timing_safe.eql`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

/// Entropy of the per-run session token, in bytes. 32 bytes (256 bits) makes guessing infeasible and
/// still fits one cookie value comfortably.
pub const token_bytes = 32; // 256-bit entropy
/// Length of the hex-encoded session token — 64 characters for 256 bits of entropy, which is what
/// `SecurityState.invoke_key` holds.
pub const token_hex_len = token_bytes * 2; // 64 hex chars
/// Name of the session cookie. `__Host-`/`__Secure-` prefixes are avoided on purpose: the bridge is
/// served over plain `http://127.0.0.1`, where a browser would silently drop a `Secure` cookie.
pub const cookie_name = "__zts_session";

/// Which browser origins may call the bridge. The default `.same_host` compares the `Origin`
/// authority with a validated trusted `Host` header; `.allow_list` adds explicit dev-server origins.
pub const OriginPolicy = union(enum) {
    /// Requires `Origin` header authority (`host[:port]`) to match a validated trusted `Host` header
    /// case-insensitively while rejecting cross-origin tabs, `null`, missing `Origin`, and untrusted
    /// DNS-rebound `Host` headers.
    same_host,
    /// Accepts `same_host` (on a validated `Host`) OR any exact origin listed here
    /// (e.g. `"http://localhost:5173"` for HMR).
    allow_list: []const []const u8,
};

/// Constant-time byte comparison backed by `std.crypto.timing_safe.eql` that leaks neither content
/// nor early-mismatch position.
pub fn constantTimeEql(expected: []const u8, candidate: []const u8) bool {
    if (candidate.len != expected.len) return false;
    if (expected.len == token_hex_len) {
        return std.crypto.timing_safe.eql(
            [token_hex_len]u8,
            expected[0..token_hex_len].*,
            candidate[0..token_hex_len].*,
        );
    }
    var all_equal: u8 = 1;
    var offset: usize = 0;
    while (offset < expected.len) : (offset += 32) {
        var a: [32]u8 = @splat(0);
        var b: [32]u8 = @splat(0);
        const n = @min(32, expected.len - offset);
        @memcpy(a[0..n], expected[offset .. offset + n]);
        @memcpy(b[0..n], candidate[offset .. offset + n]);
        all_equal &= @intFromBool(std.crypto.timing_safe.eql([32]u8, a, b));
    }
    return all_equal == 1;
}

/// Generates a 256-bit cryptographically secure random token encoded as 64 lowercase hex characters.
/// Fails closed if OS CSPRNG entropy is unavailable — never falls back to a non-cryptographic RNG.
pub fn generateTokenHex(io: Io) Io.RandomSecureError![token_hex_len]u8 {
    var raw: [token_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &raw);
    try io.randomSecure(&raw);
    const hex_chars = "0123456789abcdef";
    var out: [token_hex_len]u8 = undefined;
    for (raw, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

/// Extracts a named cookie value from a raw `Cookie:` header string.
pub fn extractCookieValue(cookie_header: []const u8, target_name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, cookie_header, ';');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len <= target_name.len + 1) continue;
        if (std.mem.startsWith(u8, trimmed, target_name) and trimmed[target_name.len] == '=') {
            const raw_val = std.mem.trim(u8, trimmed[target_name.len + 1 ..], " \t\"");
            return raw_val;
        }
    }
    return null;
}

/// Extracts a raw query parameter value (`?key=...&foo=bar`) without allocating.
pub fn extractQueryParam(raw_target: []const u8, param_name: []const u8) ?[]const u8 {
    const q_idx = std.mem.indexOfScalar(u8, raw_target, '?') orelse return null;
    const query = raw_target[q_idx + 1 ..];
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len <= param_name.len + 1) continue;
        if (std.mem.startsWith(u8, pair, param_name) and pair[param_name.len] == '=') {
            return pair[param_name.len + 1 ..];
        }
    }
    return null;
}

/// Extracts the authority (`host[:port]`) portion from an HTTP `Origin` header (`http://...` or `https://...`).
/// Rejects `null`, `file://`, malformed schemes, userinfo (`@`), or trailing paths.
pub fn extractOriginAuthority(origin: []const u8) ?[]const u8 {
    const rest = if (std.ascii.startsWithIgnoreCase(origin, "http://"))
        origin["http://".len..]
    else if (std.ascii.startsWithIgnoreCase(origin, "https://"))
        origin["https://".len..]
    else
        return null;

    if (rest.len == 0) return null;
    if (std.mem.indexOfAny(u8, rest, "/?#@\\ \t\r\n") != null) return null;
    return rest;
}

fn isValidDecimalPort(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 5) return false;
    for (raw) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    const parsed = std.fmt.parseInt(u16, raw, 10) catch return false;
    return parsed > 0;
}

fn isLoopbackHostForPort(host: []const u8, bound_port: u16) bool {
    const loopback_names = [_][]const u8{ "127.0.0.1", "localhost", "[::1]" };
    if (bound_port > 0) {
        var expected_buf: [32]u8 = undefined;
        for (loopback_names) |name| {
            const expected = std.fmt.bufPrint(&expected_buf, "{s}:{d}", .{ name, bound_port }) catch unreachable;
            if (std.ascii.eqlIgnoreCase(host, expected)) return true;
            if (bound_port == 80 and std.ascii.eqlIgnoreCase(host, name)) return true;
        }
        return false;
    }

    // Unbound port (`0`, standalone unit usage): accept loopback with optional valid decimal port.
    for (loopback_names) |name| {
        if (std.ascii.eqlIgnoreCase(host, name)) return true;
        if (host.len > name.len + 1 and
            std.ascii.startsWithIgnoreCase(host, name) and
            host[name.len] == ':' and
            isValidDecimalPort(host[name.len + 1 ..]))
        {
            return true;
        }
    }
    return false;
}

/// Validates an HTTP `Host` header against the explicit trusted host set:
/// built-in loopback hosts (`127.0.0.1:<port>`, `localhost:<port>`, `[::1]:<port>`) plus any
/// configured `allowed_hosts` entries. Defeats DNS rebinding before HTML or cookies are served.
pub fn isHostAllowed(host_header: ?[]const u8, bound_port: u16, allowed_hosts: []const []const u8) bool {
    const host = std.mem.trim(u8, host_header orelse return false, " \t");
    if (host.len == 0) return false;
    if (std.mem.indexOfAny(u8, host, "/?#@\\ \t\r\n") != null) return false;

    if (isLoopbackHostForPort(host, bound_port)) return true;

    for (allowed_hosts) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t");
        if (entry.len == 0) continue;
        if (std.mem.indexOfAny(u8, entry, "/?#@\\ \t\r\n") != null) continue;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
    }
    return false;
}

/// Validates `origin_header` against a trusted `host_header` under `policy`, `bound_port`, and
/// `allowed_hosts`. Rejects requests whose `Host` is untrusted even if `Origin` matches `Host`.
pub fn isOriginAllowedForHosts(
    policy: OriginPolicy,
    origin_header: ?[]const u8,
    host_header: ?[]const u8,
    bound_port: u16,
    allowed_hosts: []const []const u8,
) bool {
    if (!isHostAllowed(host_header, bound_port, allowed_hosts)) return false;

    const origin = std.mem.trim(u8, origin_header orelse return false, " \t");
    if (origin.len == 0 or std.ascii.eqlIgnoreCase(origin, "null")) return false;

    if (extractOriginAuthority(origin)) |origin_auth| {
        const host = std.mem.trim(u8, host_header.?, " \t");
        if (std.ascii.eqlIgnoreCase(origin_auth, host)) {
            return true;
        }
    }

    switch (policy) {
        .same_host => return false,
        .allow_list => |allowed| {
            for (allowed) |entry| {
                if (std.ascii.eqlIgnoreCase(origin, entry)) return true;
            }
            return false;
        },
    }
}

/// Validates `origin_header` against a trusted loopback `host_header` under `policy`.
/// Untrusted non-loopback `Host` values are rejected even when `Origin` matches `Host`.
pub fn isOriginAllowed(policy: OriginPolicy, origin_header: ?[]const u8, host_header: ?[]const u8) bool {
    return isOriginAllowedForHosts(policy, origin_header, host_header, 0, &.{});
}

/// Percent-decodes a URL command segment (e.g. `"plugin%3Awindow%7Cset_title"` -> `"plugin:window|set_title"`)
/// into caller buffer `out` with zero heap allocation. Rejects NUL bytes (`%00`) and truncated `%XX`.
pub fn percentDecodeSegment(out: []u8, raw: []const u8) error{ InvalidEncoding, BufferTooSmall }![]const u8 {
    var r: usize = 0;
    var w: usize = 0;
    while (r < raw.len) {
        if (w >= out.len) return error.BufferTooSmall;
        if (raw[r] == '%') {
            if (r + 2 >= raw.len) return error.InvalidEncoding;
            const hi = std.fmt.charToDigit(raw[r + 1], 16) catch return error.InvalidEncoding;
            const lo = std.fmt.charToDigit(raw[r + 2], 16) catch return error.InvalidEncoding;
            const decoded: u8 = (hi << 4) | lo;
            if (decoded == 0) return error.InvalidEncoding;
            out[w] = decoded;
            w += 1;
            r += 3;
        } else {
            if (raw[r] == 0) return error.InvalidEncoding;
            out[w] = raw[r];
            w += 1;
            r += 1;
        }
    }
    return out[0..w];
}

/// Immutable per-server cryptographic credentials initialized at `BridgeServer.start`.
pub const SecurityState = struct {
    /// Hex token the browser session cookie must carry.
    session_token: [token_hex_len]u8,
    /// Hex token every `ipc://` request must present.
    invoke_key: [token_hex_len]u8,
    /// Which `Origin` values may connect at all.
    origin_policy: OriginPolicy = .same_host,
    /// Bound TCP port used to validate loopback `Host` headers (`0` = any valid loopback port).
    bound_port: u16 = 0,
    /// Additional explicitly trusted `Host` header authorities (e.g. reverse proxy hostnames).
    allowed_hosts: []const []const u8 = &.{},

    /// Generates both tokens from the OS CSPRNG with default loopback host validation.
    pub fn initRandom(io: Io, origin_policy: OriginPolicy) Io.RandomSecureError!SecurityState {
        return initForServer(io, 0, origin_policy, &.{});
    }

    /// Generates both tokens from the OS CSPRNG and pins `Host` validation to `bound_port`
    /// plus any explicit `allowed_hosts`.
    pub fn initForServer(
        io: Io,
        bound_port: u16,
        origin_policy: OriginPolicy,
        allowed_hosts: []const []const u8,
    ) Io.RandomSecureError!SecurityState {
        return .{
            .session_token = try generateTokenHex(io),
            .invoke_key = try generateTokenHex(io),
            .origin_policy = origin_policy,
            .bound_port = bound_port,
            .allowed_hosts = allowed_hosts,
        };
    }

    /// Returns whether `host_header` is in this server's trusted host set.
    pub fn isHostAllowed(self: *const SecurityState, host_header: ?[]const u8) bool {
        return @import("auth.zig").isHostAllowed(host_header, self.bound_port, self.allowed_hosts);
    }

    /// Returns whether `origin_header` is permitted for `host_header` under this server's policy.
    pub fn isOriginAllowed(self: *const SecurityState, origin_header: ?[]const u8, host_header: ?[]const u8) bool {
        return isOriginAllowedForHosts(self.origin_policy, origin_header, host_header, self.bound_port, self.allowed_hosts);
    }

    /// Formats the `Set-Cookie` value (`HttpOnly; SameSite=Strict`) into `buf`.
    pub fn setCookieHeaderValue(self: *const SecurityState, buf: *[160]u8) []const u8 {
        return std.fmt.bufPrint(
            buf,
            "{s}={s}; Path=/; HttpOnly; SameSite=Strict",
            .{ cookie_name, self.session_token },
        ) catch unreachable;
    }

    /// Constant-time check of the session cookie.
    pub fn hasValidSessionCookie(self: *const SecurityState, cookie_header: ?[]const u8) bool {
        const hdr = cookie_header orelse return false;
        const val = extractCookieValue(hdr, cookie_name) orelse return false;
        return constantTimeEql(&self.session_token, val);
    }

    /// Multi-layer verification for `POST /__zts_ipc__/<cmd>`:
    /// 1. Trusted `Host` header (`127.0.0.1:<port>`, `localhost:<port>`, `[::1]:<port>`, or `allowed_hosts`)
    /// 2. Valid `Origin` matching that trusted `Host` (or `origin_policy.allow_list`)
    /// 3. Valid `HttpOnly; SameSite=Strict` session cookie (`__zts_session`)
    /// 4. Valid `Tauri-Invoke-Key` (or `X-Zts-Invoke-Key`) header
    pub fn verifyIpcRequest(
        self: *const SecurityState,
        origin_header: ?[]const u8,
        host_header: ?[]const u8,
        cookie_header: ?[]const u8,
        invoke_key_header: ?[]const u8,
    ) bool {
        const host_ok = self.isHostAllowed(host_header);
        const origin_ok = host_ok and self.isOriginAllowed(origin_header, host_header);
        const cookie_ok = self.hasValidSessionCookie(cookie_header);
        const key_ok = if (invoke_key_header) |k|
            constantTimeEql(&self.invoke_key, std.mem.trim(u8, k, " \t"))
        else
            false;
        return origin_ok and cookie_ok and key_ok;
    }

    /// Verification for `GET /__zts_events__` (SSE):
    /// Requires a trusted `Host`, BOTH the `HttpOnly` session cookie AND the invoke key (`?key=...`
    /// or header), plus `Origin` validation whenever the browser sends an `Origin` header.
    pub fn verifySseRequest(
        self: *const SecurityState,
        raw_target: []const u8,
        origin_header: ?[]const u8,
        host_header: ?[]const u8,
        cookie_header: ?[]const u8,
        invoke_key_header: ?[]const u8,
    ) bool {
        if (!self.isHostAllowed(host_header)) return false;
        if (origin_header != null and !self.isOriginAllowed(origin_header, host_header)) {
            return false;
        }
        const cookie_ok = self.hasValidSessionCookie(cookie_header);
        const key_candidate = invoke_key_header orelse extractQueryParam(raw_target, "key") orelse return false;
        const key_ok = constantTimeEql(&self.invoke_key, std.mem.trim(u8, key_candidate, " \t"));
        return cookie_ok and key_ok;
    }
};

test "Host & Origin guard blocks DNS rebinding and validates explicit allowlist" {
    const sec = try SecurityState.initForServer(
        testing.io,
        49152,
        .{ .allow_list = &.{"http://localhost:5173"} },
        &.{"3000-sandbox.e2b.app"},
    );

    var cookie_hdr_buf: [128]u8 = undefined;
    const valid_cookie = try std.fmt.bufPrint(&cookie_hdr_buf, "theme=dark; {s}={s}; lang=ja", .{
        cookie_name,
        sec.session_token,
    });

    // Built-in loopback hosts on the bound port + explicitly allowlisted proxy host + dev origin succeed
    try testing.expect(sec.isHostAllowed("127.0.0.1:49152"));
    try testing.expect(sec.isHostAllowed("localhost:49152"));
    try testing.expect(sec.isHostAllowed("LOCALHOST:49152"));
    try testing.expect(sec.isHostAllowed("[::1]:49152"));
    try testing.expect(sec.isHostAllowed("3000-sandbox.e2b.app"));
    try testing.expect(sec.verifyIpcRequest("http://127.0.0.1:49152", "127.0.0.1:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(sec.verifyIpcRequest("http://localhost:49152", "localhost:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(sec.verifyIpcRequest("http://[::1]:49152", "[::1]:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(sec.verifyIpcRequest("https://3000-sandbox.e2b.app", "3000-sandbox.e2b.app", valid_cookie, &sec.invoke_key));
    try testing.expect(sec.verifyIpcRequest("http://localhost:5173", "127.0.0.1:49152", valid_cookie, &sec.invoke_key));

    // DNS rebinding: attacker controls evil.example pointing to 127.0.0.1 -> Origin matches Host, MUST FAIL!
    try testing.expect(!sec.isHostAllowed("rebind.evil.example:49152"));
    try testing.expect(!sec.isHostAllowed("127.0.0.1.evil.example:49152"));
    try testing.expect(!sec.isHostAllowed("evil.localhost:49152"));
    try testing.expect(!sec.isHostAllowed("127.0.0.1:9999"));
    try testing.expect(!sec.isHostAllowed("127.0.0.1"));
    try testing.expect(!sec.isHostAllowed("127.0.0.1:49152@evil.example"));
    try testing.expect(!sec.isHostAllowed(null));
    try testing.expect(!sec.isHostAllowed(""));
    try testing.expect(!sec.verifyIpcRequest("http://rebind.evil.example:49152", "rebind.evil.example:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(!sec.verifyIpcRequest("http://localhost:5173", "rebind.evil.example:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(!sec.verifySseRequest("/__zts_events__?key=ignored", null, "rebind.evil.example:49152", valid_cookie, &sec.invoke_key));

    // Free function isOriginAllowed also rejects DNS rebinding when Host is not loopback
    try testing.expect(!isOriginAllowed(.same_host, "http://evil.example:49152", "evil.example:49152"));
    try testing.expect(isOriginAllowed(.same_host, "http://127.0.0.1:49152", "127.0.0.1:49152"));

    // Any missing or forged CSRF pillar MUST fail!
    try testing.expect(!sec.verifyIpcRequest(null, "127.0.0.1:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(!sec.verifyIpcRequest("null", "127.0.0.1:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(!sec.verifyIpcRequest("https://evil.example", "127.0.0.1:49152", valid_cookie, &sec.invoke_key));
    try testing.expect(!sec.verifyIpcRequest("http://127.0.0.1:49152", "127.0.0.1:49152", null, &sec.invoke_key));
    try testing.expect(!sec.verifyIpcRequest("http://127.0.0.1:49152", "127.0.0.1:49152", valid_cookie, null));

    // Port 80 allows omitted default port on loopback only
    try testing.expect(isHostAllowed("localhost", 80, &.{}));
    try testing.expect(isHostAllowed("127.0.0.1", 80, &.{}));
    try testing.expect(isHostAllowed("[::1]", 80, &.{}));

    // Percent-decoding preserves namespaced commands & rejects NUL injection
    var cmd_buf: [128]u8 = undefined;
    try testing.expectEqualStrings("plugin:window|set_title", try percentDecodeSegment(&cmd_buf, "plugin%3Awindow%7Cset_title"));
    try testing.expectError(error.InvalidEncoding, percentDecodeSegment(&cmd_buf, "bad%00cmd"));
}

test "generateTokenHex and SecurityState.initRandom fail closed on CSPRNG failure" {
    var failing_vtable = testing.io.vtable.*;
    failing_vtable.randomSecure = Io.failingRandomSecure;
    const failing_io: Io = .{
        .userdata = testing.io.userdata,
        .vtable = &failing_vtable,
    };

    try testing.expectError(error.EntropyUnavailable, generateTokenHex(failing_io));
    try testing.expectError(error.EntropyUnavailable, SecurityState.initRandom(failing_io, .same_host));
    try testing.expectError(error.EntropyUnavailable, SecurityState.initForServer(failing_io, 8080, .same_host, &.{}));
}

test "constantTimeEql uses timing-safe comparison across token and arbitrary lengths" {
    const tok = try generateTokenHex(testing.io);
    var flipped_first = tok;
    flipped_first[0] ^= 0x01;
    var flipped_last = tok;
    flipped_last[token_hex_len - 1] ^= 0x01;

    try testing.expect(constantTimeEql(&tok, &tok));
    try testing.expect(!constantTimeEql(&tok, &flipped_first));
    try testing.expect(!constantTimeEql(&tok, &flipped_last));
    try testing.expect(!constantTimeEql(&tok, tok[0 .. token_hex_len - 1]));

    // Arbitrary-length slices (0, <32, >32)
    try testing.expect(constantTimeEql("", ""));
    try testing.expect(constantTimeEql("short-secret", "short-secret"));
    try testing.expect(!constantTimeEql("short-secret", "short-secreT"));
    const long_a = "0123456789abcdef0123456789abcdef_tail_A";
    const long_b = "0123456789abcdef0123456789abcdef_tail_B";
    try testing.expect(constantTimeEql(long_a, long_a));
    try testing.expect(!constantTimeEql(long_a, long_b));
}
