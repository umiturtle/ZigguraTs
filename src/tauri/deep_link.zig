//! `plugin:deep-link|*` — custom-scheme deep links with a strict allowlist (opt-in).
//!
//! The OS hands the app a URL (argv on Linux/Windows, an Apple Event on macOS). Collecting it is
//! the native layer's job; this module only owns the *pure* part, identical on all 3 OSes:
//! validating the URL against the registered schemes, keeping the pending/initial list for
//! `getCurrent()`, and emitting `deep-link://new-url` through the `EventBus` when one is attached.
//!
//! Not part of `CorePluginsSchema`: merge `.deep_link = DeepLinkCommands` only when needed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");
const event = @import("event.zig");

/// OS registration builders and filesystem helpers for desktop deep links.
pub const os = @import("deep_link_os.zig");

/// Event name emitted for every accepted URL (matches `@tauri-apps/plugin-deep-link` `onOpenUrl`).
pub const new_url_event = "deep-link://new-url";
/// Longest deep-link URL accepted, in bytes.
pub const max_url_len = 2048;
/// Maximum number of pending URLs retained; the oldest one is dropped beyond this.
pub const max_pending = 32;

/// Errors surfaced by the deep-link plugin.
pub const DeepLinkError = error{
    OutOfMemory,
    /// The URL is malformed, too long, or contains forbidden bytes.
    InvalidUrl,
    /// The scheme is not registered, or is never allowed (`javascript:`, `file:`, ...).
    SchemeNotAllowed,
};

/// Schemes that are refused even if an application registers them by mistake.
const forbidden_schemes = [_][]const u8{ "javascript", "vbscript", "file", "data", "blob", "about", "filesystem", "jar" };

fn isValidSchemeName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    return true;
}

fn isForbiddenScheme(s: []const u8) bool {
    for (forbidden_schemes) |f| if (std.ascii.eqlIgnoreCase(f, s)) return true;
    return false;
}

/// Validates `raw` against `schemes` and returns the scheme part (borrowed from `raw`).
/// Rejects CR/LF, control characters, whitespace, non-ASCII bytes, percent-encoded
/// `%00` / `%0A` / `%0D`, over-long URLs, and forbidden or unregistered schemes.
pub fn validate(schemes: []const []const u8, raw: []const u8) DeepLinkError![]const u8 {
    if (raw.len == 0 or raw.len > max_url_len) return error.InvalidUrl;
    for (raw) |c| {
        if (c <= 0x20 or c >= 0x7f) return error.InvalidUrl;
    }
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, raw, i, '%')) |p| : (i = p + 1) {
        if (p + 2 >= raw.len) return error.InvalidUrl;
        const v = std.fmt.parseInt(u8, raw[p + 1 .. p + 3], 16) catch return error.InvalidUrl;
        if (v < 0x20 or v == 0x7f) return error.InvalidUrl;
    }
    const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return error.InvalidUrl;
    const scheme = raw[0..colon];
    if (!isValidSchemeName(scheme)) return error.InvalidUrl;
    if (colon + 1 >= raw.len) return error.InvalidUrl;
    if (isForbiddenScheme(scheme)) return error.SchemeNotAllowed;
    for (schemes) |s| {
        if (std.ascii.eqlIgnoreCase(s, scheme)) return scheme;
    }
    return error.SchemeNotAllowed;
}

/// Runtime state for `plugin:deep-link`.
pub const DeepLinkState = struct {
    /// Allocator owning the pending URL copies.
    allocator: Allocator,
    /// IO token used by `mu`.
    io: Io,
    /// Guards `pending`; the native layer may deliver URLs from another thread.
    mu: Io.Mutex = .init,
    /// Registered custom schemes (e.g. `myapp`), borrowed for the state's lifetime.
    schemes: []const []const u8,
    /// Accepted URLs not yet cleared, oldest first. Each entry is owned.
    pending: std.ArrayList([]u8) = .empty,
    /// Optional bus used to emit `deep-link://new-url`.
    events: ?*event.EventBus = null,
    /// Host passed to `EventBus.emit` when `events` is attached.
    host: ?core.Host = null,

    /// Creates a state that accepts only `schemes`.
    pub fn init(allocator: Allocator, io: Io, schemes: []const []const u8) DeepLinkState {
        return .{ .allocator = allocator, .io = io, .schemes = schemes };
    }

    /// Frees every pending URL.
    pub fn deinit(self: *DeepLinkState) void {
        for (self.pending.items) |u| self.allocator.free(u);
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    /// Attaches an `EventBus` (and its host) so accepted URLs are emitted as events.
    pub fn attach(self: *DeepLinkState, bus: *event.EventBus, host: core.Host) void {
        self.events = bus;
        self.host = host;
    }

    /// Whether `scheme` is registered (case-insensitive).
    pub fn isRegistered(self: *const DeepLinkState, scheme: []const u8) bool {
        if (isForbiddenScheme(scheme)) return false;
        for (self.schemes) |s| if (std.ascii.eqlIgnoreCase(s, scheme)) return true;
        return false;
    }

    /// Validates `raw`, stores a sanitized copy (scheme lower-cased) and emits
    /// `deep-link://new-url` with a one-element URL array when an `EventBus` is attached.
    pub fn receiveUrl(self: *DeepLinkState, raw: []const u8) DeepLinkError!void {
        const scheme = try validate(self.schemes, raw);
        const copy = try self.allocator.dupe(u8, raw);
        for (copy[0..scheme.len]) |*c| c.* = std.ascii.toLower(c.*);
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            if (self.pending.items.len >= max_pending) self.allocator.free(self.pending.orderedRemove(0));
            self.pending.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                return error.OutOfMemory;
            };
        }
        if (self.events) |bus| {
            const host = self.host orelse return;
            const payload = [_][]const u8{copy};
            // `EventBus` expects an arena-style scratch allocator.
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            bus.emit(host, arena.allocator(), new_url_event, @as([]const []const u8, &payload)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
    }

    /// Validates every argv entry and accepts those using a registered scheme; returns how
    /// many were accepted. Invalid entries are skipped (argv also holds normal flags).
    pub fn receiveArgv(self: *DeepLinkState, argv: []const []const u8) DeepLinkError!usize {
        var n: usize = 0;
        for (argv) |arg| {
            self.receiveUrl(arg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            n += 1;
        }
        return n;
    }

    /// Drops every pending URL.
    pub fn clearPending(self: *DeepLinkState) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.pending.items) |u| self.allocator.free(u);
        self.pending.clearRetainingCapacity();
    }
};

/// `plugin:deep-link|*` command namespace.
pub const DeepLinkCommands = struct {
    /// Wire prefix shared by every command in this namespace.
    pub const rpc_prefix = "plugin:deep-link|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = DeepLinkState;

    /// `getCurrent()` — the pending/initial URLs, or `null` when none arrived yet.
    pub fn get_current(ctx: *rpc.Ctx, state: *DeepLinkState) DeepLinkError!?[]const []const u8 {
        state.mu.lockUncancelable(state.io);
        defer state.mu.unlock(state.io);
        if (state.pending.items.len == 0) return null;
        const out = try ctx.scratch.alloc([]const u8, state.pending.items.len);
        for (state.pending.items, out) |u, *o| o.* = try ctx.scratch.dupe(u8, u);
        return out;
    }

    /// `isRegistered(protocol)` — whether the scheme is in the allowlist.
    pub fn is_registered(_: *rpc.Ctx, state: *DeepLinkState, args: struct { protocol: []const u8 }) bool {
        return state.isRegistered(args.protocol);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "deep-link validate rejects injection, controls and forbidden schemes" {
    const schemes = [_][]const u8{ "myapp", "javascript" };
    try testing.expectEqualStrings("myapp", try validate(&schemes, "myapp://open?id=1"));
    try testing.expectEqualStrings("MyApp", try validate(&schemes, "MyApp:path"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp://a\r\nSet-Cookie:x"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp://a b"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp://a\tb"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp://a\x00"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp://%0d%0a"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp://%zz"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp://\xc3\xa9"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "myapp:"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "no-colon"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, "1bad://x"));
    try testing.expectError(error.InvalidUrl, validate(&schemes, ""));
    try testing.expectError(error.SchemeNotAllowed, validate(&schemes, "javascript:alert(1)"));
    try testing.expectError(error.SchemeNotAllowed, validate(&schemes, "file:///etc/passwd"));
    try testing.expectError(error.SchemeNotAllowed, validate(&schemes, "other://x"));
    const long = @as([max_url_len + 1]u8, @splat('a'));
    try testing.expectError(error.InvalidUrl, validate(&schemes, &long));
}

test "deep-link receiveUrl queues sanitized URLs, emits events and serves get_current" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    var bus = event.EventBus.init(testing.allocator, testing.io);
    defer bus.deinit();
    const Hits = struct {
        count: usize = 0,
        last: [128]u8 = undefined,
        len: usize = 0,
        fn on(ud: ?*anyopaque, _: []const u8, payload: []const u8) void {
            const h: *@This() = @ptrCast(@alignCast(ud.?));
            h.count += 1;
            h.len = @min(payload.len, h.last.len);
            @memcpy(h.last[0..h.len], payload[0..h.len]);
        }
    };
    var hits: Hits = .{};
    _ = try bus.onNative(new_url_event, &hits, Hits.on);

    const schemes = [_][]const u8{"myapp"};
    var state = DeepLinkState.init(testing.allocator, testing.io, &schemes);
    defer state.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    try testing.expect((try DeepLinkCommands.get_current(&ctx, &state)) == null);

    // Without a bus attached nothing is emitted, but the URL is still queued.
    try state.receiveUrl("MYAPP://first");
    try testing.expectEqual(@as(usize, 0), hits.count);
    state.attach(&bus, rec.host());
    try state.receiveUrl("myapp://second?x=1");
    try testing.expectError(error.SchemeNotAllowed, state.receiveUrl("javascript:alert(1)"));
    try testing.expectError(error.InvalidUrl, state.receiveUrl("myapp://x\ny"));
    try testing.expectEqual(@as(usize, 1), hits.count);
    try testing.expectEqualStrings("[\"myapp://second?x=1\"]", hits.last[0..hits.len]);

    const cur = (try DeepLinkCommands.get_current(&ctx, &state)).?;
    try testing.expectEqual(@as(usize, 2), cur.len);
    try testing.expectEqualStrings("myapp://first", cur[0]);
    try testing.expect(DeepLinkCommands.is_registered(&ctx, &state, .{ .protocol = "MyApp" }));
    try testing.expect(!DeepLinkCommands.is_registered(&ctx, &state, .{ .protocol = "file" }));

    try testing.expectEqual(@as(usize, 1), try state.receiveArgv(&.{ "--flag", "myapp://argv", "file:///x" }));
    state.clearPending();
    try testing.expect((try DeepLinkCommands.get_current(&ctx, &state)) == null);

    var i: usize = 0;
    while (i < max_pending + 3) : (i += 1) try state.receiveUrl("myapp://n");
    try testing.expectEqual(@as(usize, max_pending), state.pending.items.len);
}

test "deep-link dispatches through rpc.Schema" {
    const schemes = [_][]const u8{"myapp"};
    var state = DeepLinkState.init(testing.allocator, testing.io, &schemes);
    defer state.deinit();
    try state.receiveUrl("myapp://hello");
    const S = rpc.Schema(.{ .deep_link = DeepLinkCommands });
    var router = S.bind(.{ .deep_link = &state });
    var h = router.handler();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    var r = h.dispatch(testing.allocator, &ctx, "plugin:deep-link|get_current", "{}");
    defer r.deinit();
    try testing.expectEqualStrings("[\"myapp://hello\"]", r.body.slice());
}
