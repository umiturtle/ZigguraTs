//! Update artefact verification: SHA-256 digests, Ed25519 signatures (raw or minisign), and
//! SemVer comparison. Everything fails closed: any parse error is a verification failure.

const std = @import("std");
const testing = std.testing;

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Blake2b512 = std.crypto.hash.blake2.Blake2b512;
const b64 = std.base64.standard.Decoder;

/// Errors raised while verifying an update.
pub const VerifyError = error{
    /// The public key is not raw base64 (32 bytes) or a minisign public key.
    InvalidPublicKey,
    /// The signature is malformed, made by another key, or does not match the bytes.
    BadSignature,
    /// The SHA-256 digest is malformed or does not match.
    ChecksumMismatch,
    /// A version string is not valid SemVer.
    InvalidVersion,
};

/// Ed25519 public key plus the optional minisign key id it was published with.
pub const PublicKey = struct {
    /// Raw Ed25519 key.
    key: Ed25519.PublicKey,
    /// Minisign key id (little-endian bytes), when the key came in minisign form.
    key_id: ?[8]u8 = null,
};

fn decodeB64(out: []u8, text: []const u8) ?[]u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    const n = b64.calcSizeForSlice(t) catch return null;
    if (n > out.len) return null;
    b64.decode(out[0..n], t) catch return null;
    return out[0..n];
}

/// Returns the first line that is not a comment, or the text itself when it has no newline.
fn payloadLine(text: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "untrusted comment:") or std.mem.startsWith(u8, line, "trusted comment:")) continue;
        return line;
    }
    return text;
}

/// Unwraps Tauri's convention of base64-encoding a whole minisign file into one string.
fn unwrapText(buf: []u8, text: []const u8) []const u8 {
    if (std.mem.indexOf(u8, text, "comment:") != null) return text;
    const dec = decodeB64(buf, text) orelse return text;
    if (std.mem.indexOf(u8, dec, "comment:") != null) return dec;
    return text;
}

/// Parses a public key: raw base64 of 32 bytes, a minisign `.pub` file, or the base64 of one.
pub fn parsePublicKey(text: []const u8) VerifyError!PublicKey {
    var wrap: [1024]u8 = undefined;
    var raw: [64]u8 = undefined;
    const body = payloadLine(unwrapText(&wrap, text));
    const bytes = decodeB64(&raw, body) orelse return error.InvalidPublicKey;
    if (bytes.len == 32) {
        return .{ .key = Ed25519.PublicKey.fromBytes(bytes[0..32].*) catch return error.InvalidPublicKey };
    }
    if (bytes.len == 42 and bytes[0] == 'E' and bytes[1] == 'd') {
        return .{
            .key = Ed25519.PublicKey.fromBytes(bytes[10..42].*) catch return error.InvalidPublicKey,
            .key_id = bytes[2..10].*,
        };
    }
    return error.InvalidPublicKey;
}

/// Verifies `signature` over `data` with `pk`. Accepted forms: raw base64 of a 64-byte
/// signature, a minisign signature file (`Ed` = raw, `ED` = BLAKE2b-512 prehashed), or the base64
/// of such a file. A minisign trusted comment, when present, must carry a valid global signature.
pub fn verifySignature(pk: PublicKey, data: []const u8, signature: []const u8) VerifyError!void {
    var wrap: [2048]u8 = undefined;
    const text = unwrapText(&wrap, signature);
    var raw: [128]u8 = undefined;
    const bytes = decodeB64(&raw, payloadLine(text)) orelse return error.BadSignature;
    if (bytes.len == 64) {
        const sig = Ed25519.Signature.fromBytes(bytes[0..64].*);
        sig.verify(data, pk.key) catch return error.BadSignature;
        return;
    }
    if (bytes.len != 74 or bytes[0] != 'E') return error.BadSignature;
    const prehashed = switch (bytes[1]) {
        'd' => false,
        'D' => true,
        else => return error.BadSignature,
    };
    if (pk.key_id) |id| if (!std.mem.eql(u8, &id, bytes[2..10])) return error.BadSignature;
    const sig_bytes = bytes[10..74].*;
    const sig = Ed25519.Signature.fromBytes(sig_bytes);
    if (prehashed) {
        var digest: [Blake2b512.digest_length]u8 = undefined;
        Blake2b512.hash(data, &digest, .{});
        sig.verify(&digest, pk.key) catch return error.BadSignature;
    } else {
        sig.verify(data, pk.key) catch return error.BadSignature;
    }
    try verifyTrustedComment(pk, text, sig_bytes);
}

fn verifyTrustedComment(pk: PublicKey, text: []const u8, sig_bytes: [64]u8) VerifyError!void {
    const marker = "\ntrusted comment: ";
    const start = std.mem.indexOf(u8, text, marker) orelse return;
    const rest = text[start + marker.len ..];
    const eol = std.mem.indexOfAny(u8, rest, "\r\n") orelse return error.BadSignature;
    const comment = rest[0..eol];
    var global_raw: [96]u8 = undefined;
    const global = decodeB64(&global_raw, std.mem.trim(u8, rest[eol..], " \t\r\n")) orelse return error.BadSignature;
    if (global.len != 64) return error.BadSignature;
    var msg: [64 + 1024]u8 = undefined;
    if (comment.len > 1024) return error.BadSignature;
    @memcpy(msg[0..64], &sig_bytes);
    @memcpy(msg[64..][0..comment.len], comment);
    Ed25519.Signature.fromBytes(global[0..64].*).verify(msg[0 .. 64 + comment.len], pk.key) catch return error.BadSignature;
}

/// Checks `data` against a hex SHA-256 digest (case-insensitive).
pub fn verifySha256(data: []const u8, hex: []const u8) VerifyError!void {
    var expected: [Sha256.digest_length]u8 = undefined;
    if (hex.len != 64) return error.ChecksumMismatch;
    _ = std.fmt.hexToBytes(&expected, hex) catch return error.ChecksumMismatch;
    var actual: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(data, &actual, .{});
    if (!std.crypto.timing_safe.eql([32]u8, expected, actual)) return error.ChecksumMismatch;
}

/// Parses a SemVer string, tolerating a leading `v`.
pub fn parseVersion(text: []const u8) VerifyError!std.SemanticVersion {
    const t = if (text.len > 0 and (text[0] == 'v' or text[0] == 'V')) text[1..] else text;
    return std.SemanticVersion.parse(t) catch error.InvalidVersion;
}

/// Whether `candidate` is strictly newer than `current`.
pub fn isNewer(current: []const u8, candidate: []const u8) VerifyError!bool {
    return (try parseVersion(candidate)).order(try parseVersion(current)) == .gt;
}

// ---------------------------------------------------------------------------
// Test helpers shared with `mod.zig` tests
// ---------------------------------------------------------------------------

/// Deterministic test key pair built from a repeated seed byte.
pub fn testKeyPair(seed_byte: u8) Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(seed_byte)) catch unreachable;
}

/// Writes a minisign signature file (`Ed`, key id `id`) with a valid trusted comment into `buf`.
pub fn testMinisign(buf: []u8, kp: Ed25519.KeyPair, id: [8]u8, data: []const u8, comment: []const u8) ![]const u8 {
    const sig = (try kp.sign(data, null)).toBytes();
    var blob: [74]u8 = undefined;
    blob[0] = 'E';
    blob[1] = 'd';
    @memcpy(blob[2..10], &id);
    @memcpy(blob[10..74], &sig);
    var gmsg: [256]u8 = undefined;
    @memcpy(gmsg[0..64], &sig);
    @memcpy(gmsg[64..][0..comment.len], comment);
    const global = (try kp.sign(gmsg[0 .. 64 + comment.len], null)).toBytes();
    var e1: [128]u8 = undefined;
    var e2: [128]u8 = undefined;
    const enc = std.base64.standard.Encoder;
    return std.fmt.bufPrint(buf, "untrusted comment: test\n{s}\ntrusted comment: {s}\n{s}\n", .{
        enc.encode(&e1, &blob), comment, enc.encode(&e2, &global),
    });
}

/// Base64 of a minisign public key blob (`Ed` + key id + key).
pub fn testMinisignPub(buf: []u8, kp: Ed25519.KeyPair, id: [8]u8) []const u8 {
    var blob: [42]u8 = undefined;
    blob[0] = 'E';
    blob[1] = 'd';
    @memcpy(blob[2..10], &id);
    @memcpy(blob[10..42], &kp.public_key.toBytes());
    return std.base64.standard.Encoder.encode(buf, &blob);
}

test "raw base64 Ed25519 signatures verify and fail closed" {
    const kp = testKeyPair(1);
    const other = testKeyPair(2);
    var kb: [64]u8 = undefined;
    const pk = try parsePublicKey(std.base64.standard.Encoder.encode(&kb, &kp.public_key.toBytes()));
    const sig = (try kp.sign("payload", null)).toBytes();
    var sb: [128]u8 = undefined;
    const sig64 = std.base64.standard.Encoder.encode(&sb, &sig);
    try verifySignature(pk, "payload", sig64);
    try testing.expectError(error.BadSignature, verifySignature(pk, "payloaD", sig64));
    const wrong = try parsePublicKey(std.base64.standard.Encoder.encode(&kb, &other.public_key.toBytes()));
    try testing.expectError(error.BadSignature, verifySignature(wrong, "payload", sig64));
    try testing.expectError(error.BadSignature, verifySignature(pk, "payload", "!!not base64"));
    try testing.expectError(error.BadSignature, verifySignature(pk, "payload", ""));
    try testing.expectError(error.InvalidPublicKey, parsePublicKey("AAAA"));
}

test "minisign signatures: plain and base64-wrapped, key id and trusted comment enforced" {
    const kp = testKeyPair(3);
    const id: [8]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var pb: [64]u8 = undefined;
    const pk = try parsePublicKey(testMinisignPub(&pb, kp, id));
    var buf: [512]u8 = undefined;
    const sig = try testMinisign(&buf, kp, id, "bytes", "timestamp:1");
    try verifySignature(pk, "bytes", sig);
    var wb: [1024]u8 = undefined;
    try verifySignature(pk, "bytes", std.base64.standard.Encoder.encode(&wb, sig));
    try testing.expectError(error.BadSignature, verifySignature(pk, "bytez", sig));

    // Tampered trusted comment invalidates the global signature.
    var tampered: [512]u8 = undefined;
    @memcpy(tampered[0..sig.len], sig);
    const at = std.mem.indexOf(u8, sig, "timestamp:1").?;
    tampered[at + 10] = '2';
    try testing.expectError(error.BadSignature, verifySignature(pk, "bytes", tampered[0..sig.len]));

    // Signature from a different key id is refused before any crypto.
    const other_id: [8]u8 = .{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var buf2: [512]u8 = undefined;
    try testing.expectError(error.BadSignature, verifySignature(pk, "bytes", try testMinisign(&buf2, kp, other_id, "bytes", "c")));
}

test "sha256 and semver helpers" {
    try verifySha256("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    try verifySha256("abc", "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD");
    try testing.expectError(error.ChecksumMismatch, verifySha256("abd", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    try testing.expectError(error.ChecksumMismatch, verifySha256("abc", "zz"));
    try testing.expect(try isNewer("1.2.3", "v1.10.0"));
    try testing.expect(!try isNewer("1.2.3", "1.2.3"));
    try testing.expect(!try isNewer("1.2.3", "1.2.3-beta.1"));
    try testing.expect(!try isNewer("2.0.0", "1.9.9"));
    try testing.expectError(error.InvalidVersion, isNewer("1.0.0", "latest"));
}
