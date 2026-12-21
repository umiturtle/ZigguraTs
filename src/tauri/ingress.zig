//! IPC ingress shared by the custom protocol and native postMessage transport.

const std = @import("std");
const Allocator = std.mem.Allocator;
const foundation = @import("zts_foundation");
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const acl = @import("acl.zig");
const isolation = @import("isolation.zig");

const Seal = opaque {};
var seal_backing: u8 = 0;
fn makeSeal() *const Seal {
    return @ptrCast(&seal_backing);
}

/// Authorization behavior when no capability policy is configured.
pub const AclFallback = enum {
    /// Reject every invocation.
    deny_all,
    /// Permit invocations without an ACL check; key, origin, and isolation still apply.
    allow_all_insecure,
};

/// A borrowed origin that passed the IPC origin allowlist.
///
/// `_seal` proves the token was minted by this module (it blocks unminted struct literals and `undefined`); it does NOT make the token immutable after minting, so callers must treat minted tokens as immutable.
pub const ValidatedOrigin = struct {
    /// The checked origin, borrowed for the lifetime of the incoming request.
    value: []const u8,
    /// Ingress seal; only `validate` issues it. It proves minting, not immutability: callers must not mutate a minted token.
    _seal: *const Seal,

    /// Rejects missing, opaque, control-containing and unlisted origins.
    pub fn validate(raw_origin: ?[]const u8, extra_allowed: []const []const u8) ?ValidatedOrigin {
        const origin = raw_origin orelse return null;
        if (origin.len == 0 or std.ascii.eqlIgnoreCase(origin, "null")) return null;
        for (origin) |c| if (std.ascii.isControl(c)) return null;
        if (foundation.url.isBuiltInLocalWebViewOrigin(origin))
            return .{ .value = origin, ._seal = makeSeal() };
        for (extra_allowed) |extra| {
            if (std.ascii.eqlIgnoreCase(origin, extra)) return .{ .value = origin, ._seal = makeSeal() };
        }
        return null;
    }

    /// Returns whether this token bears the ingress seal, i.e. was minted by `validate` and not forged.
    /// The seal is not an immutability guarantee against later field mutation.
    pub fn isValid(self: ValidatedOrigin) bool {
        return self._seal == makeSeal();
    }
};

/// An IPC command admitted by ingress. Borrows the request and its scratch context;
/// dispatch synchronously without modifying or retaining the token or its borrowed data.
///
/// `_seal` proves the token was minted by this module (it blocks unminted struct literals and `undefined`); it does NOT make the token immutable after minting, so callers must treat minted tokens as immutable.
pub const AuthorizedCall = struct {
    /// Origin admitted by the IPC allowlist.
    origin: ValidatedOrigin,
    /// Resolved label, or the configured default when running without a policy or resolver.
    window_label: []const u8,
    /// Wire command name that passed authorization.
    cmd_name: []const u8,
    /// Plaintext request payload (decrypted in isolation mode).
    payload: []const u8,
    /// Per-request context with origin, headers and ACL scope attached.
    ctx: *rpc.Ctx,
    /// Ingress seal; only `authorizeCall` issues it. It proves minting, not immutability: callers must not mutate a minted token.
    _seal: *const Seal,

    /// Verifies both the call and its origin bear the ingress seal (minted by this module, not forged).
    /// This does not detect post-mint field mutation; callers must treat the token as immutable.
    pub fn verifySeal(self: AuthorizedCall) bool {
        return self._seal == makeSeal() and self.origin.isValid();
    }
};

/// Resolves a host window ID to its registered label using request scratch for allocations.
pub const WindowLabelResolver = *const fn (?*anyopaque, Allocator, core.WindowId) Allocator.Error!?[]const u8;

/// Trusted application settings for the IPC checks.
pub const Config = struct {
    /// Expected invoke key; an empty key never admits requests.
    invoke_key: []const u8,
    /// Extra exact origin spellings accepted by IPC.
    extra_allowed_origins: []const []const u8 = &.{},
    /// Policy consulted before opening an isolation envelope.
    acl_policy: ?*const acl.Policy = null,
    /// Access rule when `acl_policy` is absent.
    acl_fallback: AclFallback = .deny_all,
    /// Registry lookup; required when a policy is configured.
    acl_window_label: ?WindowLabelResolver = null,
    /// Data passed to the window label resolver.
    acl_window_label_ctx: ?*anyopaque = null,
    /// Label to use when the insecure fallback has no registered window label.
    default_window_label: []const u8 = "main",
    /// Isolation key, or `null` when the request body is plaintext.
    isolation_key: ?isolation.Key = null,
    /// Optional replay guard; absent uses the shared ingress guard.
    isolation_replay: ?*isolation.ReplayGuard = null,
};

/// Untrusted wire data plus the source window supplied by the host.
pub const Input = struct {
    /// Source window ID, as reported by the host.
    window_id: core.WindowId,
    /// Invoke key presented by the request; `null` if it was missing.
    invoke_key: ?[]const u8,
    /// Source origin, from the transport (not a postMessage JSON field).
    origin: ?[]const u8,
    /// Decoded wire command name.
    cmd_name: []const u8,
    /// Body bytes before isolation decryption.
    body: []const u8,
    /// Original request headers.
    headers: []const rpc.HeaderView = &.{},
};

/// Ingress failure codes returned to the caller as a forbidden response.
pub const AuthorizeError = error{
    /// Missing invoke key.
    ForbiddenMissingInvokeKey,
    /// Missing configured key or non-matching key.
    ForbiddenInvalidInvokeKey,
    /// Missing, unsafe or unlisted origin.
    ForbiddenOrigin,
    /// The window label required by the policy could not be verified.
    ForbiddenAclWindow,
    /// Neither the policy nor the fallback grants access.
    Forbidden,
    /// Invalid or replayed isolation envelope, or failure to open it.
    ForbiddenIsolationEnvelope,
};

var default_isolation_replay: isolation.ReplayGuard = .{};

/// Authorizes one invocation and attaches the trusted origin, request, and scope to a fresh
/// `ctx`. Any allocations borrow `ctx.scratch`; callers must discard the context on failure.
pub fn authorizeCall(config: Config, input: Input, ctx: *rpc.Ctx) AuthorizeError!AuthorizedCall {
    if (config.acl_policy == null and config.acl_fallback == .deny_all) return error.Forbidden;
    const key = input.invoke_key orelse return error.ForbiddenMissingInvokeKey;
    if (config.invoke_key.len == 0 or !constantTimeEql(key, config.invoke_key)) return error.ForbiddenInvalidInvokeKey;
    const origin = ValidatedOrigin.validate(input.origin, config.extra_allowed_origins) orelse return error.ForbiddenOrigin;

    const label = if (config.acl_window_label) |resolve|
        resolve(config.acl_window_label_ctx, ctx.scratch, input.window_id) catch return error.ForbiddenAclWindow
    else
        null;
    ctx.origin = origin.value;
    ctx.acl_scope_json = "";
    if (config.acl_policy) |policy| {
        if (!policy.authorizeCall(ctx, input.cmd_name, label orelse return error.ForbiddenAclWindow)) return error.Forbidden;
    }

    const payload = if (config.isolation_key) |isolation_key|
        isolation.open(ctx.scratch, isolation_key, input.cmd_name, input.window_id.toU53(), input.body, config.isolation_replay orelse &default_isolation_replay) catch return error.ForbiddenIsolationEnvelope
    else
        input.body;
    ctx.raw_body = payload;
    ctx.raw_headers = input.headers;
    return .{
        .origin = origin,
        .window_label = label orelse config.default_window_label,
        .cmd_name = input.cmd_name,
        .payload = payload,
        .ctx = ctx,
        ._seal = makeSeal(),
    };
}

/// Constant-time secret equality backed by `std.crypto.timing_safe.eql` (optimizer-opaque).
fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len <= 128 and b.len <= 128) {
        var buf_a: [128]u8 = @splat(0);
        var buf_b: [128]u8 = @splat(0);
        @memcpy(buf_a[0..a.len], a);
        @memcpy(buf_b[0..b.len], b);
        return std.crypto.timing_safe.eql([128]u8, buf_a, buf_b) and a.len == b.len;
    }
    var ha: [32]u8 = undefined;
    var hb: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(a, &ha, .{});
    std.crypto.hash.sha2.Sha256.hash(b, &hb, .{});
    return std.crypto.timing_safe.eql([32]u8, ha, hb) and a.len == b.len;
}

test "ValidatedOrigin rejects unsafe values even if explicitly listed" {
    const testing = std.testing;
    for ([_][]const u8{ "", "null", "NuLl", "https://example.com\r\n", "\x00https://example.com", "https://example.com\x7f" }) |bad| {
        try testing.expect(ValidatedOrigin.validate(bad, &.{bad}) == null);
    }
    try testing.expect(ValidatedOrigin.validate(null, &.{}) == null);
    try testing.expect(ValidatedOrigin.validate("https://example.com", &.{}) == null);
    try testing.expect(ValidatedOrigin.validate("https://example.com.evil.test", &.{"https://example.com"}) == null);
    const remote = ValidatedOrigin.validate("https://example.com", &.{"https://EXAMPLE.com"}).?;
    try testing.expect(remote.isValid());
    try testing.expectEqualStrings("https://example.com", remote.value);
    try testing.expect(ValidatedOrigin.validate("tauri://localhost", &.{}).?.isValid());
}

test "authorizeCall seals admitted calls and never accepts a missing or empty key" {
    const testing = std.testing;
    var ctx = rpc.Ctx.init(testing.io, testing.allocator);
    var config: Config = .{ .invoke_key = "key", .default_window_label = "default", .acl_fallback = .allow_all_insecure };
    var input: Input = .{ .window_id = .invalid, .invoke_key = "key", .origin = "tauri://localhost", .cmd_name = "ping", .body = "{}" };
    const call = try authorizeCall(config, input, &ctx);
    try testing.expect(call.verifySeal());
    try testing.expectEqualStrings("default", call.window_label);
    try testing.expectEqualStrings("ping", call.cmd_name);
    try testing.expectEqualStrings("{}", call.ctx.raw_body.?);
    try testing.expectEqualStrings("tauri://localhost", call.ctx.origin);

    var other_backing: u8 = 0;
    var invalid = call;
    invalid._seal = @ptrCast(&other_backing);
    try testing.expect(!invalid.verifySeal());
    invalid = call;
    invalid.origin._seal = @ptrCast(&other_backing);
    try testing.expect(!invalid.verifySeal());

    input.invoke_key = null;
    try testing.expectError(error.ForbiddenMissingInvokeKey, authorizeCall(config, input, &ctx));
    input.invoke_key = "key\x00";
    try testing.expectError(error.ForbiddenInvalidInvokeKey, authorizeCall(config, input, &ctx));
    input.invoke_key = "";
    config.invoke_key = "";
    try testing.expectError(error.ForbiddenInvalidInvokeKey, authorizeCall(config, input, &ctx));
}
