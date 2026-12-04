//! Tauri v2 `plugin:image|*` RGBA image resources.
//!
//! Image bytes are copied into a generational handle pool and remain owned by the registry until
//! `close`/`deinit`. Byte imports support raw RGBA with dimensions and non-interlaced 8-bit PNG.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("zts_core");
const rpc = @import("zts_rpc");
const png = @import("image_png.zig");
const resources = @import("resources.zig");

const ImageResource = struct {
    registry: *ImageRegistry,
    id: ImageId,

    pub fn deinit(self: *ImageResource) void {
        self.registry.close(self.id) catch {};
    }
};

/// Maximum width or height accepted for a wire-provided image.
pub const max_dimension: u32 = 16_384;
/// Maximum RGBA allocation accepted for a wire-provided image (256 MiB).
pub const max_bytes: usize = 256 * 1024 * 1024;
/// Generational handle identifying an image resource.
pub const ImageId = core.Handle(.image);

/// Owned RGBA8 pixels and dimensions for one image.
pub const ImageRecord = struct {
    /// Pixel width.
    width: u32,
    /// Pixel height.
    height: u32,
    /// Owned tightly packed RGBA8 pixel data.
    rgba: []u8,
};

/// Errors returned for invalid dimensions, unknown handles, or unsupported encoded formats.
pub const ImageError = error{
    InvalidDimensions,
    InvalidBufferLength,
    ImageTooLarge,
    BadImageId,
    UnsupportedImageFormat,
    InvalidPng,
};

/// Thread-safe owner for image records exposed through `plugin:image`.
pub const ImageRegistry = struct {
    /// Allocator owning the pool and all pixel buffers.
    allocator: Allocator,
    /// IO reactor used by the mutex.
    io: Io,
    /// Guards all pool operations.
    mu: Io.Mutex = .init,
    /// Live image records with ABA-safe identifiers.
    pool: core.HandlePool(ImageRecord, .image) = .empty,
    /// Shared JS resource table, which must outlive calls and be deinitialized before this registry.
    resource_table: ?*resources.ResourceTable = null,

    /// Initializes an empty image registry.
    pub fn init(allocator: Allocator, io: Io) ImageRegistry {
        return .{ .allocator = allocator, .io = io };
    }

    /// Frees all live image buffers and pool storage.
    pub fn deinit(self: *ImageRegistry) void {
        self.mu.lockUncancelable(self.io);
        var it = self.pool.iterator();
        while (it.next()) |slot| self.allocator.free(slot.value_ptr.rgba);
        self.pool.deinit(self.allocator);
        self.mu.unlock(self.io);
    }

    /// Returns the required RGBA byte count, enforcing the image allocation limits.
    pub fn rgbaLength(width: u32, height: u32) ImageError!usize {
        if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) return error.InvalidDimensions;
        const pixels = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.ImageTooLarge;
        const bytes = std.math.mul(usize, pixels, 4) catch return error.ImageTooLarge;
        if (bytes > max_bytes) return error.ImageTooLarge;
        return bytes;
    }

    /// Copies validated tightly packed RGBA8 pixels into the registry.
    pub fn createRgba(self: *ImageRegistry, width: u32, height: u32, rgba: []const u8) (Allocator.Error || ImageError)!ImageId {
        const len = try rgbaLength(width, height);
        if (rgba.len != len) return error.InvalidBufferLength;
        const owned = try self.allocator.dupe(u8, rgba);
        errdefer self.allocator.free(owned);
        return self.adopt(.{ .width = width, .height = height, .rgba = owned });
    }

    fn adopt(self: *ImageRegistry, record: ImageRecord) (Allocator.Error || ImageError)!ImageId {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.pool.acquire(self.allocator, record) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ImageTooLarge,
        };
    }

    /// Imports raw RGBA bytes when dimensions are provided, or decodes PNG when both are absent.
    pub fn createFromBytes(self: *ImageRegistry, bytes: []const u8, width: ?u32, height: ?u32) (Allocator.Error || ImageError)!ImageId {
        if (width != null or height != null)
            return self.createRgba(width orelse return error.InvalidDimensions, height orelse return error.InvalidDimensions, bytes);
        const image = try decodePng(self.allocator, bytes);
        errdefer self.allocator.free(image.rgba);
        return self.adopt(image);
    }

    /// Decodes PNG to an owned RGBA buffer and dimensions without creating a handle.
    pub fn decodePng(allocator: Allocator, bytes: []const u8) (Allocator.Error || ImageError)!ImageRecord {
        if (bytes.len > max_bytes) return error.ImageTooLarge;
        if (!std.mem.startsWith(u8, bytes, png.signature)) return error.UnsupportedImageFormat;
        var rest = bytes;
        const header = try png.readHeader(&rest);
        const rgba = try allocator.alloc(u8, try rgbaLength(header.width, header.height));
        errdefer allocator.free(rgba);
        try png.decode(allocator, rest, header, rgba, max_bytes);
        return .{ .width = header.width, .height = header.height, .rgba = rgba };
    }

    fn toRid(self: *ImageRegistry, id: ImageId) (Allocator.Error || ImageError)!u53 {
        const table = self.resource_table orelse return id.toU53();
        errdefer self.close(id) catch {};
        return table.insertOwned(ImageResource, .{ .registry = self, .id = id }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ImageTooLarge,
        };
    }

    fn parseRid(self: *ImageRegistry, raw: u53) ImageError!ImageId {
        if (self.resource_table) |table| {
            const link = table.getCopy(ImageResource, raw) catch return error.BadImageId;
            if (link.registry != self) return error.BadImageId;
            return link.id;
        }
        return ImageId.fromU53(raw) catch error.BadImageId;
    }

    /// Copies the pixels and dimensions for a wire resource ID under the image lock.
    pub fn copyForRid(self: *ImageRegistry, rid: u53, allocator: Allocator) (Allocator.Error || ImageError)!ImageRecord {
        const id = try self.parseRid(rid);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const record = self.pool.get(id) orelse return error.BadImageId;
        return .{ .width = record.width, .height = record.height, .rgba = try allocator.dupe(u8, record.rgba) };
    }

    /// Returns an owned copy of an image's RGBA bytes.
    pub fn getRgba(self: *ImageRegistry, id: ImageId, allocator: Allocator) (Allocator.Error || ImageError)![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const record = self.pool.get(id) orelse return error.BadImageId;
        return allocator.dupe(u8, record.rgba);
    }

    /// Returns image dimensions for a live handle.
    pub fn getSize(self: *ImageRegistry, id: ImageId) ImageError!Size {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const record = self.pool.get(id) orelse return error.BadImageId;
        return .{ .width = record.width, .height = record.height };
    }

    /// Removes an image and releases its pixel buffer.
    pub fn close(self: *ImageRegistry, id: ImageId) ImageError!void {
        self.mu.lockUncancelable(self.io);
        const removed = self.pool.release(id) catch {
            self.mu.unlock(self.io);
            return error.BadImageId;
        };
        self.mu.unlock(self.io);
        self.allocator.free(removed.rgba);
    }

    /// Wire-compatible image dimensions.
    pub const Size = struct {
        /// Pixel width.
        width: u32,
        /// Pixel height.
        height: u32,
    };
};

/// RPC namespace implementing Tauri v2's image resource commands.
pub const Commands = struct {
    /// Prefix shared by all image RPC commands.
    pub const rpc_prefix = "plugin:image|";
    /// State type bound by the RPC schema.
    pub const RpcState = ImageRegistry;

    /// Creates an image from tightly packed RGBA8 bytes.
    pub fn new(state: *ImageRegistry, args: struct { rgba: rpc.types.Bytes, width: u32, height: u32 }) (Allocator.Error || ImageError)!u53 {
        return state.toRid(try state.createRgba(args.width, args.height, args.rgba.slice()));
    }
    /// Creates an image from PNG, or from raw RGBA bytes with explicit dimensions.
    pub fn from_bytes(state: *ImageRegistry, args: struct { bytes: rpc.types.Bytes, width: ?u32 = null, height: ?u32 = null }) (Allocator.Error || ImageError)!u53 {
        return state.toRid(try state.createFromBytes(args.bytes.slice(), args.width, args.height));
    }
    /// Returns RGBA bytes as a JSON array consumed by `Image.rgba()`.
    pub fn rgba(ctx: *rpc.Ctx, state: *ImageRegistry, args: struct { rid: u53 }) (Allocator.Error || ImageError)!RgbaArray {
        return .{ .pixels = try state.getRgba(try state.parseRid(args.rid), ctx.scratch) };
    }
    /// Returns image dimensions.
    pub fn size(state: *ImageRegistry, args: struct { rid: u53 }) ImageError!ImageRegistry.Size {
        return state.getSize(try state.parseRid(args.rid));
    }
    /// Closes an image resource.
    pub fn close(state: *ImageRegistry, args: struct { rid: u53 }) ImageError!void {
        const id = try state.parseRid(args.rid);
        if (state.resource_table) |table| return table.closeRid(args.rid) catch error.BadImageId;
        return state.close(id);
    }

    /// Numeric JSON representation of binary RGBA (not UTF-8 or Base64).
    pub const RgbaArray = struct {
        /// TypeScript representation of the numeric pixel array.
        pub const zts_ts_type = "number[]";

        /// Pixel buffer borrowed from the RPC scratch space.
        pixels: []const u8,

        /// Emits the wire-compatible numeric array.
        pub fn jsonStringify(self: RgbaArray, writer: anytype) !void {
            try writer.beginArray();
            for (self.pixels) |byte| try writer.write(byte);
            try writer.endArray();
        }
    };
};

test "image create, bytes and size round-trip with zero leaks" {
    var reg = ImageRegistry.init(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    const pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const id = try reg.createRgba(2, 1, &pixels);
    const got = try reg.getRgba(id, std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, &pixels, got);
    const size = try reg.getSize(id);
    try std.testing.expectEqual(@as(u32, 2), size.width);
    try std.testing.expectEqual(@as(u32, 1), size.height);
}

test "image close frees pixels and rejects stale id" {
    var reg = ImageRegistry.init(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    const id = try reg.createRgba(1, 1, &.{ 1, 2, 3, 4 });
    try reg.close(id);
    try std.testing.expectError(error.BadImageId, reg.getSize(id));
    try std.testing.expectError(error.BadImageId, reg.close(id));
}

test "image handles reject ABA after slot reuse" {
    var reg = ImageRegistry.init(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    const first = try reg.createRgba(1, 1, &.{ 1, 2, 3, 4 });
    try reg.close(first);
    const second = try reg.createRgba(1, 1, &.{ 5, 6, 7, 8 });
    try std.testing.expect(!first.eql(second));
    try std.testing.expectError(error.BadImageId, reg.getSize(first));
}

test "image rejects zero, oversized dimensions and mismatched buffers" {
    var reg = ImageRegistry.init(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    try std.testing.expectError(error.InvalidDimensions, reg.createRgba(0, 1, ""));
    try std.testing.expectError(error.InvalidDimensions, reg.createRgba(max_dimension + 1, 1, ""));
    try std.testing.expectError(error.InvalidBufferLength, reg.createRgba(1, 1, "rgb"));
    try std.testing.expectError(error.ImageTooLarge, reg.createRgba(max_dimension, max_dimension, ""));
}

test "image rejects invalid encoded PNG and raw data without dimensions" {
    var reg = ImageRegistry.init(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    try std.testing.expectError(error.UnsupportedImageFormat, reg.createFromBytes("raw", null, null));
    try std.testing.expectError(error.InvalidPng, reg.createFromBytes(png.signature, null, null));
}

test "image OOM while copying leaves registry usable and leak-free" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var reg = ImageRegistry.init(failing.allocator(), std.testing.io);
    defer reg.deinit();
    try std.testing.expectError(error.OutOfMemory, reg.createRgba(1, 1, &.{ 1, 2, 3, 4 }));
    try std.testing.expectEqual(@as(usize, 0), reg.pool.count());
}

test "image RPC schema dispatch creates a resource" {
    const S = rpc.Schema(.{ .image = Commands });
    var reg = ImageRegistry.init(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    var router = S.bind(.{ .image = &reg });
    const handler = router.handler();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(std.testing.io, arena.allocator());
    var response = handler.dispatch(arena.allocator(), &ctx, "plugin:image|new", "{\"rgba\":[1,2,3,4],\"width\":1,\"height\":1}");
    defer response.deinit();
    try std.testing.expectEqual(core.IpcStatus.ok, response.status);
}

test "image RPC dispatch rejects stale and malformed ids" {
    const S = rpc.Schema(.{ .image = Commands });
    var reg = ImageRegistry.init(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    var router = S.bind(.{ .image = &reg });
    const handler = router.handler();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(std.testing.io, arena.allocator());
    var response = handler.dispatch(arena.allocator(), &ctx, "plugin:image|size", "{\"rid\":0}");
    defer response.deinit();
    try std.testing.expectEqual(core.IpcStatus.err, response.status);
}

test "image RPC imports a compressed PNG with split IDAT and all scanline filters" {
    // Two RGBA pixels per row; each of the five rows uses a different PNG filter.
    const fixture = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x05\x08\x06\x00\x00\x00\x6f\xb3\x3d\x9c" ++
        "\x00\x00\x00\x07\x49\x44\x41\x54\x78\x9c\x63\x60\x90\x36\x0b\xfa\x1c\x99\xc3" ++
        "\x00\x00\x00\x22\x49\x44\x41\x54\xcc\x69\x5f\xb4\x97\x51\xdf\x2b\xb5\x21\x07\x08\x98\xf4\xa1\x80\x39\x2e\xa7\xb2\xdd\xcf\xef\xdc\x39\x16\xa8\x40\x0e\x00\x2f\x0a\x0d\x3c\xb5\xb8\xfc\x06" ++
        "\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    const pixels = "\x00\x1b\x36\x51\x6c\x87\xa2\xbd\x2f\x4a\x65\x80\x9b\xb6\xd1\xec\x5e\x79\x94\xaf\xca\xe5\x00\x1b\x8d\xa8\xc3\xde\xf9\x14\x2f\x4a\xbc\xd7\xf2\x0d\x28\x43\x5e\x79";
    const allocator = std.testing.allocator;
    var reg = ImageRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    const S = rpc.Schema(.{ .image = Commands });
    var router = S.bind(.{ .image = &reg });
    const handler = router.handler();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(std.testing.io, arena.allocator());
    const payload = try rpc.codec.encodeAlloc(arena.allocator(), .{ .bytes = rpc.types.Bytes.init(fixture) });
    var response = handler.dispatch(allocator, &ctx, "plugin:image|from_bytes", payload);
    defer response.deinit();
    try std.testing.expectEqual(core.IpcStatus.ok, response.status);
    const rid = try std.fmt.parseInt(u53, response.body.slice(), 10);
    const record = try reg.copyForRid(rid, allocator);
    defer allocator.free(record.rgba);
    try std.testing.expectEqual(@as(u32, 2), record.width);
    try std.testing.expectEqual(@as(u32, 5), record.height);
    try std.testing.expectEqualSlices(u8, pixels, record.rgba);
    try std.testing.expectError(error.InvalidPng, reg.createFromBytes(fixture[0 .. fixture.len - 1], null, null));
    var corrupt = fixture[0..fixture.len].*;
    corrupt[16] ^= 1; // IHDR no longer matches its CRC.
    try std.testing.expectError(error.InvalidPng, reg.createFromBytes(&corrupt, null, null));
    corrupt = fixture[0..fixture.len].*;
    const idat_end = fixture.len - 12 - 4;
    corrupt[idat_end - 1] ^= 1; // Deflate output is intact but the zlib checksum is wrong.
    std.mem.writeInt(u32, corrupt[idat_end..][0..4], std.hash.Crc32.hash(corrupt[56..idat_end]), .big);
    try std.testing.expectError(error.InvalidPng, reg.createFromBytes(&corrupt, null, null));
    const close_payload = try rpc.codec.encodeAlloc(arena.allocator(), .{ .rid = rid });
    var closed = handler.dispatch(allocator, &ctx, "plugin:image|close", close_payload);
    defer closed.deinit();
    try std.testing.expectEqual(core.IpcStatus.ok, closed.status);
    try std.testing.expectError(error.BadImageId, reg.copyForRid(rid, allocator));
}
