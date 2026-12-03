//! Non-allocating PNG header reader shared by the native and mock capture paths.
//!
//! GTK, Cocoa and WebView2 all use their platform encoders. We only need the leading IHDR
//! chunk to report dimensions; invalid or truncated data is rejected rather than guessed.

const std = @import("std");

/// The 8-byte PNG magic (`\x89PNG\r\n\x1A\n`).
pub const signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };

/// Dimensions parsed out of a PNG's IHDR chunk.
pub const Size = struct {
    /// Width in pixels, read from the IHDR chunk.
    width: u32,
    /// Height in pixels, read from the IHDR chunk.
    height: u32,
};

/// Errors reported by the PNG header reader.
pub const Error = error{
    NotPng,
    Truncated,
    InvalidChunk,
};

/// Reads `width` / `height` from the mandatory leading `IHDR` chunk.
///
/// A conforming encoder always writes `IHDR` first, so a byte-accurate check of the signature, the
/// chunk type and the length (13 bytes) is enough — no full decoder, no allocations.
pub fn parseSize(bytes: []const u8) Error!Size {
    if (bytes.len < 8 + 8 + 13 + 4) return Error.Truncated;
    if (!std.mem.eql(u8, bytes[0..8], &signature)) return Error.NotPng;

    const ihdr_len = std.mem.readInt(u32, bytes[8..12], .big);
    if (ihdr_len != 13) return Error.InvalidChunk;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return Error.InvalidChunk;

    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    if (width == 0 or height == 0) return Error.InvalidChunk;
    return .{ .width = width, .height = height };
}

/// True when `bytes` starts with the PNG signature (cheap pre-check for logs / C callers).
pub fn isPng(bytes: []const u8) bool {
    return bytes.len >= signature.len and std.mem.eql(u8, bytes[0..signature.len], &signature);
}
