//! Bounded PNG-to-RGBA8 decoder for the image plugin. Supports non-interlaced 8-bit gray,
//! gray-alpha, RGB and RGBA images. Palette images and tRNS are deliberately rejected.

const std = @import("std");

/// PNG file signature.
pub const signature = "\x89PNG\r\n\x1a\n";

/// Malformed input, unsupported encoding, or an allocation failure.
pub const DecodeError = error{ InvalidPng, UnsupportedImageFormat, ImageTooLarge } || std.mem.Allocator.Error;

/// Validated encoding and pixel dimensions from IHDR.
pub const Header = struct {
    /// Width in pixels.
    width: u32,
    /// Height in pixels.
    height: u32,
    /// PNG color type.
    color_type: u8,
    /// Bytes per input pixel for the supported 8-bit encodings.
    channels: u8,
};

const Chunk = struct {
    kind: *const [4]u8,
    data: []const u8,

    fn take(rest: *[]const u8) DecodeError!Chunk {
        const bytes = rest.*;
        if (bytes.len < 12) return error.InvalidPng;
        const len = std.mem.readInt(u32, bytes[0..4], .big);
        if (len > bytes.len - 12) return error.InvalidPng;
        const end = 8 + @as(usize, len);
        if (std.hash.Crc32.hash(bytes[4..end]) != std.mem.readInt(u32, bytes[end..][0..4], .big)) return error.InvalidPng;
        rest.* = bytes[end + 4 ..];
        return .{ .kind = bytes[4..8], .data = bytes[8..end] };
    }
};

/// Reads the signature and IHDR; leaves the remaining chunks in `rest`.
pub fn readHeader(rest: *[]const u8) DecodeError!Header {
    if (!std.mem.startsWith(u8, rest.*, signature)) return error.InvalidPng;
    rest.* = rest.*[signature.len..];
    const chunk = try Chunk.take(rest);
    if (!std.mem.eql(u8, chunk.kind, "IHDR") or chunk.data.len != 13) return error.InvalidPng;
    const data = chunk.data;
    if (data[8] != 8 or data[10] != 0 or data[11] != 0 or data[12] != 0) return error.UnsupportedImageFormat;
    return .{
        .width = std.mem.readInt(u32, data[0..4], .big),
        .height = std.mem.readInt(u32, data[4..8], .big),
        .color_type = data[9],
        .channels = switch (data[9]) {
            0 => 1,
            2 => 3,
            4 => 2,
            6 => 4,
            else => return error.UnsupportedImageFormat,
        },
    };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + @as(i16, b) - @as(i16, c);
    const da = @abs(p - a);
    const db = @abs(p - b);
    const dc = @abs(p - c);
    return if (da <= db and da <= dc) a else if (db <= dc) b else c;
}

/// Decodes into `rgba`; the caller must size it to match the dimensions in `header`.
pub fn decode(allocator: std.mem.Allocator, rest: []const u8, header: Header, rgba: []u8, input_limit: usize) DecodeError!void {
    var chunks = rest;
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(allocator);
    var seen_idat = false;
    var ended_idat = false;
    while (true) {
        const chunk = try Chunk.take(&chunks);
        if (std.mem.eql(u8, chunk.kind, "IDAT")) {
            if (ended_idat) return error.InvalidPng;
            if (chunk.data.len > input_limit - compressed.items.len) return error.ImageTooLarge;
            seen_idat = true;
            try compressed.appendSlice(allocator, chunk.data);
        } else if (std.mem.eql(u8, chunk.kind, "IEND")) {
            if (chunk.data.len != 0 or chunks.len != 0 or compressed.items.len == 0) return error.InvalidPng;
            break;
        } else {
            if (std.mem.eql(u8, chunk.kind, "tRNS")) return error.UnsupportedImageFormat;
            if (!std.ascii.isLower(chunk.kind[0]) and !std.mem.eql(u8, chunk.kind, "PLTE")) return error.UnsupportedImageFormat;
            if (seen_idat) ended_idat = true;
        }
    }

    const flate = std.compress.flate;
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var input: std.Io.Reader = .fixed(compressed.items);
    var inflater = flate.Decompress.init(&input, .zlib, window);
    const stride = @as(usize, header.width) * header.channels;
    const rows = try allocator.alloc(u8, stride * 2);
    defer allocator.free(rows);
    var prev = rows[0..stride];
    var row = rows[stride..];
    @memset(prev, 0);
    var checksum: std.hash.Adler32 = .{};
    var offset: usize = 0;
    for (0..header.height) |_| {
        const filter = inflater.reader.takeByte() catch return error.InvalidPng;
        if (filter > 4) return error.InvalidPng;
        inflater.reader.readSliceAll(row) catch return error.InvalidPng;
        checksum.update(&.{filter});
        checksum.update(row);
        for (row, prev, 0..) |*p, b, x| {
            const a = if (x >= header.channels) row[x - header.channels] else 0;
            const c = if (x >= header.channels) prev[x - header.channels] else 0;
            p.* +%= switch (filter) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @intCast((@as(u16, a) + b) / 2),
                4 => paeth(a, b, c),
                else => unreachable,
            };
        }
        var x: usize = 0;
        while (x < row.len) : (x += header.channels) {
            rgba[offset..][0..4].* = switch (header.color_type) {
                0 => .{ row[x], row[x], row[x], 255 },
                2 => .{ row[x], row[x + 1], row[x + 2], 255 },
                4 => .{ row[x], row[x], row[x], row[x + 1] },
                6 => row[x..][0..4].*,
                else => unreachable,
            };
            offset += 4;
        }
        std.mem.swap([]u8, &prev, &row);
    }
    // Enforce exact output size and read the footer. Zig exposes but does not verify Adler-32.
    if (inflater.reader.takeByte()) |_| return error.InvalidPng else |err| {
        if (err != error.EndOfStream or inflater.err != null or input.bufferedLen() != 0) return error.InvalidPng;
    }
    if (inflater.container_metadata.zlib.adler != checksum.adler) return error.InvalidPng;
}
