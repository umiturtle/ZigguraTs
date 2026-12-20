//! Tauri v2 `app.security.pattern: "isolation"` — AES-256-GCM IPC envelope, in Pure Zig.
//!
//! Upstream Tauri places a sandboxed *isolation iframe* between the untrusted frontend and the
//! backend so every IPC payload is inspected by the iframe's hook and encrypted with AES-GCM
//! before reaching the host. ziggurats implements the same defense-in-depth wire contract:
//!
//!  1. `config_import.zig` reads `pattern.use == "isolation"` and `pattern.options.dir`.
//!  2. `js_bootstrap.zig` mounts the sandboxed isolation iframe and communicates over a single
//!     persistent `MessagePort` without exposing the key or WebCrypto to the app page.
//!  3. `protocol.zig` serves the iframe with origin checks, an in-iframe `__TAURI_ISOLATION_HOOK__`,
//!     a hoisted AES-GCM key, and AAD bound to `(window_id, seq, cmd)`, then verifies the CSRF key,
//!     origin, ACL, and envelope with replay rejection before dispatching the plaintext payload.
//!
//! No OpenSSL / ring / OS crypto dependency: `std.crypto.aead.aes_gcm.Aes256Gcm` is Pure Zig and
//! behaves identically on Linux, macOS, and Windows. Keys are generated per launch from the host's
//! cryptographic RNG (never deterministically derived from an app identifier).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;

/// Protocol prefix embedded in AES-GCM associated data (`AAD`).
/// Full AAD format is `"ziggurats-isolation-v2|<window_id>|<seq>|<cmd>"`.
pub const associated_data = "ziggurats-isolation-v2";

/// AES-256-GCM key (32 bytes).
pub const Key = [Aes256Gcm.key_length]u8;
/// AES-GCM nonce (12 bytes), fresh per message.
pub const Nonce = [Aes256Gcm.nonce_length]u8;
/// AES-GCM authentication tag (16 bytes).
pub const Tag = [Aes256Gcm.tag_length]u8;

/// Context bound into AES-GCM associated data so ciphertexts cannot be replayed across commands,
/// windows, or sequence numbers.
pub const AadContext = struct {
    /// Decoded wire command name (e.g. `"greet"`, `"plugin:fs|read_text_file"`).
    cmd: []const u8,
    /// Numeric window identifier (`core.WindowId.toU53()`).
    window_id: u64,
    /// Monotonic per-window sequence number (`>= 1`).
    seq: u64,
};

/// Runtime isolation settings. Omitting `key` creates a fresh cryptographically random key.
pub const Config = struct {
    /// AES-256-GCM key for this app launch.
    key: Key,

    /// Uses the supplied key, or fills a new key from the host's secure random source.
    pub fn init(io: Io, key: ?Key) Io.RandomSecureError!Config {
        if (key) |provided| return .{ .key = provided };
        return .{ .key = try generateKey(io) };
    }
};

/// Errors returned while opening an envelope. All of them map to HTTP 403 in `protocol.zig`.
pub const OpenError = error{
    OutOfMemory,
    /// Body is not the expected `{"seq":...,"nonce":...,"ct":...}` JSON.
    MalformedEnvelope,
    /// Base64 is invalid.
    BadBase64,
    /// Ciphertext is shorter than the 16-byte GCM tag.
    TruncatedCiphertext,
    /// Authentication failed: wrong key, wrong nonce, tampered ciphertext, or mismatched AAD.
    AuthenticationFailed,
    /// Sequence number was zero, already seen, or older than the sliding replay window.
    ReplayDetected,
};

/// Fixed-capacity, zero-allocation sliding-window replay guard keyed by `(key, window_id)`.
/// Tracks a 64-message window per active session so concurrent in-flight IPC calls may arrive
/// slightly out of order while duplicate or stale sequence numbers are rejected.
pub const ReplayGuard = struct {
    const capacity = 64;

    const Slot = struct {
        used: bool = false,
        tag: u64 = 0,
        highest_seq: u64 = 0,
        seen_mask: u64 = 0,
        last_touch: u64 = 0,
    };

    /// Internal spin-lock guarding concurrent replay-window updates.
    lock: std.atomic.Value(u32) = .init(0),
    /// Monotonic access counter used for LRU eviction when all slots are occupied.
    tick: u64 = 0,
    /// Fixed table of per-session sliding replay windows.
    slots: [capacity]Slot = @splat(.{}),

    /// Computes a collision-resistant 64-bit session tag from `key` and `window_id`.
    pub fn sessionTag(key: Key, window_id: u64) u64 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(associated_data);
        hasher.update(&key);
        var wid_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &wid_bytes, window_id, .little);
        hasher.update(&wid_bytes);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        return std.mem.readInt(u64, digest[0..8], .little);
    }

    /// Read-only check performed before decryption so obvious replays fail immediately without
    /// advancing the window on unauthenticated inputs.
    pub fn isAcceptable(self: *ReplayGuard, tag: u64, seq: u64) bool {
        if (seq == 0) return false;
        self.acquire();
        defer self.release();
        const slot = self.findSlot(tag) orelse return true;
        return checkWindow(slot.*, seq);
    }

    /// Atomically verifies and records `seq` after AES-GCM authentication succeeds.
    /// Returns `false` if another request already consumed `seq` (TOCTOU-safe).
    pub fn commit(self: *ReplayGuard, tag: u64, seq: u64) bool {
        if (seq == 0) return false;
        self.acquire();
        defer self.release();

        self.tick +%= 1;
        if (self.findSlot(tag)) |slot| {
            if (!checkWindow(slot.*, seq)) return false;
            updateWindow(slot, seq, self.tick);
            return true;
        }

        // Allocate a free slot or evict the least-recently-touched slot.
        var target: *Slot = &self.slots[0];
        for (&self.slots) |*slot| {
            if (!slot.used) {
                target = slot;
                break;
            }
            if (slot.last_touch < target.last_touch) {
                target = slot;
            }
        }
        target.* = .{
            .used = true,
            .tag = tag,
            .highest_seq = seq,
            .seen_mask = 1,
            .last_touch = self.tick,
        };
        return true;
    }

    fn acquire(self: *ReplayGuard) void {
        while (self.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn release(self: *ReplayGuard) void {
        self.lock.store(0, .release);
    }

    fn findSlot(self: *ReplayGuard, tag: u64) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.used and slot.tag == tag) return slot;
        }
        return null;
    }

    fn checkWindow(slot: Slot, seq: u64) bool {
        if (seq == 0) return false;
        if (seq > slot.highest_seq) return true;
        const delta = slot.highest_seq - seq;
        if (delta >= 64) return false;
        const bit = @as(u64, 1) << @intCast(delta);
        return (slot.seen_mask & bit) == 0;
    }

    fn updateWindow(slot: *Slot, seq: u64, now: u64) void {
        if (seq > slot.highest_seq) {
            const delta = seq - slot.highest_seq;
            if (delta >= 64) {
                slot.seen_mask = 1;
            } else {
                slot.seen_mask = (slot.seen_mask << @intCast(delta)) | 1;
            }
            slot.highest_seq = seq;
        } else {
            const delta = slot.highest_seq - seq;
            slot.seen_mask |= (@as(u64, 1) << @intCast(delta));
        }
        slot.last_touch = now;
    }
};

/// Generates a fresh 32-byte AES-256-GCM key from the host's cryptographic RNG (fail-closed).
pub fn generateKey(io: Io) Io.RandomSecureError!Key {
    var out: Key = undefined;
    try io.randomSecure(&out);
    return out;
}

/// Entropy failure or a malformed explicitly configured key.
pub const KeyForError = Io.RandomSecureError || error{InvalidKeyHex};

/// Resolves `app.security.pattern.options.keyHex`. Only empty hex generates a fresh key.
pub fn keyFor(io: Io, hex: []const u8) KeyForError!Key {
    if (hex.len == 0) return generateKey(io);
    return parseKeyHex(hex) orelse error.InvalidKeyHex;
}

/// Parses 64 hexadecimal characters into a key. Accepts upper/lowercase; rejects anything else.
pub fn parseKeyHex(hex: []const u8) ?Key {
    if (hex.len != Aes256Gcm.key_length * 2) return null;
    var out: Key = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

/// Renders a key as the 64 lowercase hex characters injected into the isolation iframe.
pub fn keyHex(key: Key) [Aes256Gcm.key_length * 2]u8 {
    return std.fmt.bytesToHex(key, .lower);
}

const AadSlice = struct {
    bytes: []const u8,
    owned: bool,

    fn deinit(self: AadSlice, allocator: Allocator) void {
        if (self.owned) allocator.free(self.bytes);
    }
};

fn buildAad(allocator: Allocator, stack_buf: *[256]u8, ctx: AadContext) Allocator.Error!AadSlice {
    if (std.fmt.bufPrint(stack_buf, "{s}|{d}|{d}|{s}", .{
        associated_data,
        ctx.window_id,
        ctx.seq,
        ctx.cmd,
    })) |slice| {
        return .{ .bytes = slice, .owned = false };
    } else |_| {
        const heap = try std.fmt.allocPrint(allocator, "{s}|{d}|{d}|{s}", .{
            associated_data,
            ctx.window_id,
            ctx.seq,
            ctx.cmd,
        });
        return .{ .bytes = heap, .owned = true };
    }
}

/// Encrypts `plaintext` with AAD bound to `ctx` into a JSON envelope:
/// `{"seq":<u64>,"nonce":"<base64 12 bytes>","ct":"<base64 ciphertext||tag>"}`.
/// Uses a single temporary ciphertext+tag buffer and writes the base64 output directly into the
/// exact-size JSON allocation.
pub fn seal(
    allocator: Allocator,
    key: Key,
    nonce: Nonce,
    ctx: AadContext,
    plaintext: []const u8,
) Allocator.Error![]u8 {
    var aad_stack: [256]u8 = undefined;
    const aad = try buildAad(allocator, &aad_stack, ctx);
    defer aad.deinit(allocator);

    const sealed_len = plaintext.len + Aes256Gcm.tag_length;
    const sealed = try allocator.alloc(u8, sealed_len);
    defer allocator.free(sealed);

    var tag: Tag = undefined;
    Aes256Gcm.encrypt(sealed[0..plaintext.len], &tag, plaintext, aad.bytes, nonce, key);
    @memcpy(sealed[plaintext.len..], &tag);

    const enc = std.base64.standard.Encoder;
    var nonce_b64: [enc.calcSize(Aes256Gcm.nonce_length)]u8 = undefined;
    _ = enc.encode(&nonce_b64, &nonce);

    var seq_buf: [24]u8 = undefined;
    const seq_str = std.fmt.bufPrint(&seq_buf, "{d}", .{ctx.seq}) catch unreachable;

    const ct_b64_len = enc.calcSize(sealed_len);
    const prefix = "{\"seq\":";
    const mid1 = ",\"nonce\":\"";
    const mid2 = "\",\"ct\":\"";
    const suffix = "\"}";
    const total_len = prefix.len + seq_str.len + mid1.len + nonce_b64.len + mid2.len + ct_b64_len + suffix.len;

    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    @memcpy(out[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    @memcpy(out[pos .. pos + seq_str.len], seq_str);
    pos += seq_str.len;
    @memcpy(out[pos .. pos + mid1.len], mid1);
    pos += mid1.len;
    @memcpy(out[pos .. pos + nonce_b64.len], &nonce_b64);
    pos += nonce_b64.len;
    @memcpy(out[pos .. pos + mid2.len], mid2);
    pos += mid2.len;
    _ = enc.encode(out[pos .. pos + ct_b64_len], sealed);
    pos += ct_b64_len;
    @memcpy(out[pos .. pos + suffix.len], suffix);
    return out;
}

const ParsedEnvelope = struct {
    seq: u64,
    nonce: []const u8,
    ct: []const u8,
};

fn skipJsonWs(s: []const u8, pos: *usize) void {
    while (pos.* < s.len) {
        switch (s[pos.*]) {
            ' ', '\t', '\r', '\n' => pos.* += 1,
            else => break,
        }
    }
}

/// Zero-allocation parser for `{"seq":<u64>,"nonce":"<b64>","ct":"<b64>"}`.
/// Rejects escaped strings (base64 never needs escapes), trailing garbage, or missing fields.
fn parseEnvelope(json: []const u8) error{MalformedEnvelope}!ParsedEnvelope {
    var pos: usize = 0;
    skipJsonWs(json, &pos);
    if (pos >= json.len or json[pos] != '{') return error.MalformedEnvelope;
    pos += 1;

    var seq_opt: ?u64 = null;
    var nonce_opt: ?[]const u8 = null;
    var ct_opt: ?[]const u8 = null;

    var first = true;
    while (true) {
        skipJsonWs(json, &pos);
        if (pos >= json.len) return error.MalformedEnvelope;
        if (json[pos] == '}') {
            pos += 1;
            break;
        }
        if (!first) {
            if (json[pos] != ',') return error.MalformedEnvelope;
            pos += 1;
            skipJsonWs(json, &pos);
        }
        first = false;

        const key = try parseSimpleJsonString(json, &pos);
        skipJsonWs(json, &pos);
        if (pos >= json.len or json[pos] != ':') return error.MalformedEnvelope;
        pos += 1;
        skipJsonWs(json, &pos);

        if (std.mem.eql(u8, key, "nonce")) {
            if (nonce_opt != null) return error.MalformedEnvelope;
            nonce_opt = try parseSimpleJsonString(json, &pos);
        } else if (std.mem.eql(u8, key, "ct")) {
            if (ct_opt != null) return error.MalformedEnvelope;
            ct_opt = try parseSimpleJsonString(json, &pos);
        } else if (std.mem.eql(u8, key, "seq")) {
            if (seq_opt != null) return error.MalformedEnvelope;
            seq_opt = try parseJsonU64(json, &pos);
        } else {
            return error.MalformedEnvelope;
        }
    }

    skipJsonWs(json, &pos);
    if (pos != json.len) return error.MalformedEnvelope;

    return .{
        .seq = seq_opt orelse return error.MalformedEnvelope,
        .nonce = nonce_opt orelse return error.MalformedEnvelope,
        .ct = ct_opt orelse return error.MalformedEnvelope,
    };
}

fn parseSimpleJsonString(json: []const u8, pos: *usize) error{MalformedEnvelope}![]const u8 {
    if (pos.* >= json.len or json[pos.*] != '"') return error.MalformedEnvelope;
    pos.* += 1;
    const start = pos.*;
    while (pos.* < json.len) {
        const c = json[pos.*];
        if (c == '"') {
            const out = json[start..pos.*];
            pos.* += 1;
            return out;
        }
        if (c == '\\' or c < 0x20) return error.MalformedEnvelope;
        pos.* += 1;
    }
    return error.MalformedEnvelope;
}

fn parseJsonU64(json: []const u8, pos: *usize) error{MalformedEnvelope}!u64 {
    const start = pos.*;
    while (pos.* < json.len and std.ascii.isDigit(json[pos.*])) : (pos.* += 1) {}
    if (pos.* == start) return error.MalformedEnvelope;
    if (pos.* - start > 1 and json[start] == '0') return error.MalformedEnvelope;
    return std.fmt.parseInt(u64, json[start..pos.*], 10) catch return error.MalformedEnvelope;
}

/// Opens and authenticates an isolation envelope bound to `(cmd, window_id, seq)`.
/// Decodes base64 and decrypts in-place in a single allocation, shrinking the returned slice to the
/// plaintext length. When `replay` is non-null, rejects `seq == 0`, duplicates, and stale windows.
pub fn open(
    allocator: Allocator,
    key: Key,
    cmd: []const u8,
    window_id: u64,
    envelope_json: []const u8,
    replay: ?*ReplayGuard,
) OpenError![]u8 {
    const parsed = parseEnvelope(envelope_json) catch return error.MalformedEnvelope;
    if (parsed.seq == 0) return error.ReplayDetected;

    const session_tag = if (replay != null) ReplayGuard.sessionTag(key, window_id) else 0;
    if (replay) |guard| {
        if (!guard.isAcceptable(session_tag, parsed.seq)) return error.ReplayDetected;
    }

    const dec = std.base64.standard.Decoder;
    const nonce_len = dec.calcSizeForSlice(parsed.nonce) catch return error.BadBase64;
    const ct_len = dec.calcSizeForSlice(parsed.ct) catch return error.BadBase64;
    if (nonce_len != Aes256Gcm.nonce_length) return error.MalformedEnvelope;
    if (ct_len < Aes256Gcm.tag_length) return error.TruncatedCiphertext;

    var nonce: Nonce = undefined;
    dec.decode(&nonce, parsed.nonce) catch return error.BadBase64;

    var aad_stack: [256]u8 = undefined;
    const aad = try buildAad(allocator, &aad_stack, .{
        .cmd = cmd,
        .window_id = window_id,
        .seq = parsed.seq,
    });
    defer aad.deinit(allocator);

    // Single allocation: base64-decode ciphertext||tag, decrypt in-place, then shrink by tag size.
    var buf = try allocator.alloc(u8, ct_len);
    errdefer allocator.free(buf);
    dec.decode(buf, parsed.ct) catch return error.BadBase64;

    const cipher_len = ct_len - Aes256Gcm.tag_length;
    var tag: Tag = undefined;
    @memcpy(&tag, buf[cipher_len..]);
    Aes256Gcm.decrypt(buf[0..cipher_len], buf[0..cipher_len], tag, aad.bytes, nonce, key) catch
        return error.AuthenticationFailed;

    if (replay) |guard| {
        if (!guard.commit(session_tag, parsed.seq)) return error.ReplayDetected;
    }

    if (cipher_len == 0) {
        allocator.free(buf);
        return allocator.alloc(u8, 0);
    }
    return allocator.realloc(buf, cipher_len);
}

test "isolation seal/open round-trips text and binary bodies with bound AAD" {
    const key = try generateKey(testing.io);
    var nonce: Nonce = undefined;
    for (&nonce, 0..) |*b, i| b.* = @intCast(i + 1);
    var guard: ReplayGuard = .{};

    for ([_][]const u8{
        "{\"who\":\"world\"}",
        "",
        "こんにちは\xff\x00\x01binary",
    }, 1..) |body, seq| {
        const envelope = try seal(testing.allocator, key, nonce, .{
            .cmd = "plugin:fs|read_text_file",
            .window_id = 7,
            .seq = seq,
        }, body);
        defer testing.allocator.free(envelope);
        try testing.expect(std.mem.indexOf(u8, body, "who") == null or
            std.mem.indexOf(u8, envelope, "who") == null);
        const plain = try open(testing.allocator, key, "plugin:fs|read_text_file", 7, envelope, &guard);
        defer testing.allocator.free(plain);
        try testing.expectEqualStrings(body, plain);
    }
}

test "isolation rejects wrong key, cross-command/cross-window replay, forged seq DoS, and tampered bytes" {
    const key = try generateKey(testing.io);
    const other = try generateKey(testing.io);
    const nonce: Nonce = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var guard: ReplayGuard = .{};

    const envelope = try seal(testing.allocator, key, nonce, .{
        .cmd = "greet",
        .window_id = 1,
        .seq = 1,
    }, "{\"secret\":42}");
    defer testing.allocator.free(envelope);

    // Wrong key -> AuthenticationFailed
    try testing.expectError(error.AuthenticationFailed, open(testing.allocator, other, "greet", 1, envelope, &guard));
    // Replaying onto a different command or window fails AAD authentication!
    try testing.expectError(error.AuthenticationFailed, open(testing.allocator, key, "delete_all", 1, envelope, &guard));
    try testing.expectError(error.AuthenticationFailed, open(testing.allocator, key, "greet", 2, envelope, &guard));

    // Forged high-seq ciphertext fails auth and must NOT advance the replay window!
    const forged_high = try seal(testing.allocator, other, nonce, .{
        .cmd = "greet",
        .window_id = 1,
        .seq = 999_999,
    }, "{}");
    defer testing.allocator.free(forged_high);
    try testing.expectError(error.AuthenticationFailed, open(testing.allocator, key, "greet", 1, forged_high, &guard));

    // Legitimate seq=1 still succeeds after the failed forged high-seq attempt.
    const plain = try open(testing.allocator, key, "greet", 1, envelope, &guard);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("{\"secret\":42}", plain);

    // Exact replay of seq=1 is rejected!
    try testing.expectError(error.ReplayDetected, open(testing.allocator, key, "greet", 1, envelope, &guard));

    // Out-of-order within 64-message window succeeds once, then rejects replay; >64 behind rejects.
    const env_100 = try seal(testing.allocator, key, nonce, .{ .cmd = "greet", .window_id = 1, .seq = 100 }, "\"hi\"");
    defer testing.allocator.free(env_100);
    const p100 = try open(testing.allocator, key, "greet", 1, env_100, &guard);
    defer testing.allocator.free(p100);

    const env_90 = try seal(testing.allocator, key, nonce, .{ .cmd = "greet", .window_id = 1, .seq = 90 }, "\"oo\"");
    defer testing.allocator.free(env_90);
    const p90 = try open(testing.allocator, key, "greet", 1, env_90, &guard);
    defer testing.allocator.free(p90);
    try testing.expectError(error.ReplayDetected, open(testing.allocator, key, "greet", 1, env_90, &guard));

    const env_stale = try seal(testing.allocator, key, nonce, .{ .cmd = "greet", .window_id = 1, .seq = 36 }, "\"old\"");
    defer testing.allocator.free(env_stale);
    try testing.expectError(error.ReplayDetected, open(testing.allocator, key, "greet", 1, env_stale, &guard));

    // seq=0, malformed envelopes, truncated tag, and tampered ciphertext are rejected.
    const env_zero = try seal(testing.allocator, key, nonce, .{ .cmd = "greet", .window_id = 1, .seq = 0 }, "{}");
    defer testing.allocator.free(env_zero);
    try testing.expectError(error.ReplayDetected, open(testing.allocator, key, "greet", 1, env_zero, &guard));

    try testing.expectError(error.MalformedEnvelope, open(testing.allocator, key, "greet", 1, "{}", null));
    try testing.expectError(error.MalformedEnvelope, open(testing.allocator, key, "greet", 1, "not json", null));
    try testing.expectError(error.MalformedEnvelope, open(testing.allocator, key, "greet", 1, "{\"seq\":1,\"nonce\":\"AAAA\",\"ct\":\"AAAA\"}", null));
    try testing.expectError(error.TruncatedCiphertext, open(testing.allocator, key, "greet", 1, "{\"seq\":2,\"nonce\":\"AQIDBAUGBwgJCgsM\",\"ct\":\"\"}", null));

    // Bit-flip in ciphertext fails auth.
    const parsed = try parseEnvelope(envelope);
    const dec = std.base64.standard.Decoder;
    const size = dec.calcSizeForSlice(parsed.ct) catch unreachable;
    var sealed = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(sealed);
    dec.decode(sealed, parsed.ct) catch unreachable;
    sealed[0] ^= 0x80;
    const enc = std.base64.standard.Encoder;
    const flipped = try testing.allocator.alloc(u8, enc.calcSize(sealed.len));
    defer testing.allocator.free(flipped);
    _ = enc.encode(flipped, sealed);
    const tampered = try std.fmt.allocPrint(testing.allocator, "{{\"seq\":1,\"nonce\":\"{s}\",\"ct\":\"{s}\"}}", .{ parsed.nonce, flipped });
    defer testing.allocator.free(tampered);
    try testing.expectError(error.AuthenticationFailed, open(testing.allocator, key, "greet", 1, tampered, null));
}

test "runtime isolation keyFor uses explicit hex or generates fresh per-launch random keys" {
    const supplied: Key = @splat(0x5a);
    const explicit = try Config.init(testing.io, supplied);
    try testing.expectEqualSlices(u8, &supplied, &explicit.key);

    const hex = keyHex(supplied);
    const parsed = try keyFor(testing.io, &hex);
    try testing.expectEqualSlices(u8, &supplied, &parsed);

    // Only omitted hex generates a fresh cryptographic key each launch.
    const k1 = try keyFor(testing.io, "");
    const k2 = try keyFor(testing.io, "");
    try testing.expect(!std.mem.eql(u8, &k1, &k2));

    try testing.expectError(error.InvalidKeyHex, keyFor(testing.io, "deadbeef"));
    var bad_hex: [64]u8 = undefined;
    @memset(&bad_hex, 'z');
    try testing.expectError(error.InvalidKeyHex, keyFor(testing.io, &bad_hex));
}
