//! Pure-Zig unit tests for WebView2 scheme routing, response streams, and request-body reading.
//!
//! Uses mock `com.IStream` vtables only (no `user32` / `win32.*` runtime calls) so the full suite
//! executes on Linux, macOS, and Windows.

const std = @import("std");
const scheme = @import("windows_scheme.zig");
const types = @import("types.zig");
const util = @import("windows_util.zig");
const win32 = @import("win32.zig");
const com = @import("webview2_com.zig");

const MockStream = struct {
    header: com.IStream = .{ .vtable = &vtable },
    data: []const u8 = &.{},
    synthetic_len: ?u64 = null,
    pos: u64 = 0,
    seek_end_hr: com.HResult = com.S_OK,
    seek_set_hr: com.HResult = com.S_OK,
    read_hr: com.HResult = com.S_OK,
    fail_read_after_calls: ?usize = null,
    max_chunk: u32 = std.math.maxInt(u32),
    read_calls: usize = 0,

    const vtable = com.IStream.VTable{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = release,
        .Read = read,
        .Write = null,
        .Seek = seek,
        .SetSize = null,
        .CopyTo = null,
        .Commit = null,
        .Revert = null,
        .LockRegion = null,
        .UnlockRegion = null,
        .Stat = null,
        .Clone = null,
    };

    fn fromHeader(hdr: *com.IStream) *MockStream {
        return @fieldParentPtr("header", hdr);
    }

    fn totalLen(self: *const MockStream) u64 {
        return self.synthetic_len orelse @intCast(self.data.len);
    }

    fn queryInterface(_: *com.IStream, _: *const com.Guid, out: *?*anyopaque) callconv(win32.CC) com.HResult {
        out.* = null;
        return com.E_NOINTERFACE;
    }

    fn addRef(_: *com.IStream) callconv(win32.CC) u32 {
        return 1;
    }

    fn release(_: *com.IStream) callconv(win32.CC) u32 {
        return 0;
    }

    fn seek(hdr: *com.IStream, move: i64, origin: u32, new_pos: ?*u64) callconv(win32.CC) com.HResult {
        const self = fromHeader(hdr);
        switch (origin) {
            com.STREAM_SEEK_END => {
                if (com.failed(self.seek_end_hr)) return self.seek_end_hr;
                const end = self.totalLen();
                const target: i128 = @as(i128, end) + @as(i128, move);
                if (target < 0) return com.E_INVALIDARG;
                self.pos = @intCast(target);
                if (new_pos) |out| out.* = self.pos;
                return com.S_OK;
            },
            com.STREAM_SEEK_SET => {
                if (com.failed(self.seek_set_hr)) return self.seek_set_hr;
                if (move < 0) return com.E_INVALIDARG;
                self.pos = @intCast(move);
                if (new_pos) |out| out.* = self.pos;
                return com.S_OK;
            },
            else => return win32.E_NOTIMPL,
        }
    }

    fn read(hdr: *com.IStream, buf_opt: ?*anyopaque, to_read: u32, read_out: ?*u32) callconv(win32.CC) com.HResult {
        const self = fromHeader(hdr);
        if (read_out) |out| out.* = 0;
        const call_idx = self.read_calls;
        self.read_calls += 1;
        if (com.failed(self.read_hr)) {
            if (self.fail_read_after_calls) |after| {
                if (call_idx >= after) return self.read_hr;
            } else {
                return self.read_hr;
            }
        }
        const total = self.totalLen();
        if (self.pos >= total or to_read == 0) return com.S_OK;
        const dst_raw = buf_opt orelse return com.E_POINTER;
        const dst: [*]u8 = @ptrCast(dst_raw);
        const avail: u64 = total - self.pos;
        const want: u64 = @min(@as(u64, to_read), @as(u64, self.max_chunk));
        const count: usize = @intCast(@min(avail, want));
        if (self.synthetic_len != null) {
            @memset(dst[0..count], 'x');
        } else {
            const start: usize = @intCast(self.pos);
            @memcpy(dst[0..count], self.data[start .. start + count]);
        }
        self.pos += count;
        if (read_out) |out| out.* = @intCast(count);
        return com.S_OK;
    }
};

test "classifyVirtualOrigin recognises the WebView2 spellings and rejects look-alikes" {
    try std.testing.expectEqual(util.Protocol.tauri, scheme.classifyVirtualOrigin("http://tauri.localhost/index.html").?);
    try std.testing.expectEqual(util.Protocol.ipc, scheme.classifyVirtualOrigin("http://ipc.localhost/invoke").?);
    try std.testing.expectEqual(util.Protocol.asset, scheme.classifyVirtualOrigin("http://asset.localhost/a.png").?);
    try std.testing.expectEqual(util.Protocol.tauri, scheme.classifyVirtualOrigin("tauri://localhost/index.html").?);
    try std.testing.expect(scheme.classifyVirtualOrigin("http://example.com/x") == null);
    try std.testing.expect(scheme.classifyVirtualOrigin("http://evil.tauri.localhost/x") == null);
    try std.testing.expect(scheme.classifyVirtualOrigin("about:blank") == null);
}

test "response header lines are LF separated with no trailing terminator" {
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(std.testing.allocator);

    try scheme.appendHeaderLine(&block, std.testing.allocator, "Access-Control-Allow-Origin", "*");
    try scheme.appendHeaderLine(&block, std.testing.allocator, "Content-Type", "text/plain");

    // Exactly two lines, one `\n` in between, nothing at the end: Chromium only sees
    // `Access-Control-Allow-Origin: *` when the block stops at the final byte of the last value.
    try std.testing.expectEqualStrings("Access-Control-Allow-Origin: *\nContent-Type: text/plain", block.items);
}

test "a preflight block carries exactly one Access-Control-Allow-Origin" {
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(std.testing.allocator);
    try scheme.headerBlock(std.testing.allocator, &block, "text/plain", &scheme.preflight_pairs, &.{});
    var occurrences: usize = 0;
    var rest: []const u8 = block.items;
    while (std.mem.indexOf(u8, rest, "Access-Control-Allow-Origin:")) |at| {
        occurrences += 1;
        rest = rest[at + 1 ..];
    }
    try std.testing.expectEqual(@as(usize, 1), occurrences);
    try std.testing.expect(std.mem.indexOf(u8, block.items, "Access-Control-Allow-Methods: GET, POST") != null);
}

test "OwnedBytesStream: QI, chunked Read, Seek, Stat, stubs, OOM, zero-copy release" {
    const Ctx = struct {
        drops: usize = 0,
        fn releaseFn(_: []const u8, ptr: ?*anyopaque, _: ?*const anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.drops += 1;
        }
    };
    const payload = "hello-zero-copy-com-stream";
    var ctx = Ctx{};
    var body = types.OwnedBytes.initCustom(payload, &ctx, null, Ctx.releaseFn);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, scheme.OwnedBytesStream.create(failing.allocator(), &body));
    try std.testing.expectEqual(@as(usize, 0), ctx.drops);
    try std.testing.expectEqualStrings(payload, body.slice());

    const hdr = try scheme.OwnedBytesStream.create(std.testing.allocator, &body);
    try std.testing.expectEqual(@as(usize, 0), body.len());
    const vt = hdr.vtable;

    var qi: ?*anyopaque = null;
    try std.testing.expectEqual(com.S_OK, vt.QueryInterface(hdr, &com.IID_IUnknown, &qi));
    try std.testing.expectEqual(@as(u32, 1), vt.Release(hdr));
    try std.testing.expectEqual(com.S_OK, vt.QueryInterface(hdr, &scheme.IID_ISequentialStream, &qi));
    try std.testing.expectEqual(@as(u32, 1), vt.Release(hdr));
    try std.testing.expectEqual(com.S_OK, vt.QueryInterface(hdr, &scheme.IID_IStream, &qi));
    try std.testing.expectEqual(@as(u32, 1), vt.Release(hdr));
    try std.testing.expectEqual(com.E_NOINTERFACE, vt.QueryInterface(hdr, &com.IID_ICoreWebView2, &qi));
    try std.testing.expect(qi == null);

    var buf: [64]u8 = undefined;
    var got: u32 = 0;
    try std.testing.expectEqual(com.S_OK, vt.Read(hdr, &buf, 5, &got));
    try std.testing.expectEqualStrings("hello", buf[0..got]);
    try std.testing.expectEqual(com.S_FALSE, vt.Read(hdr, buf[5..].ptr, 64, &got));
    try std.testing.expectEqualStrings(payload, buf[0 .. 5 + got]);

    var pos: u64 = 0;
    try std.testing.expectEqual(com.S_OK, vt.Seek(hdr, 6, com.STREAM_SEEK_SET, &pos));
    try std.testing.expectEqual(@as(u64, 6), pos);
    try std.testing.expectEqual(com.S_OK, vt.Seek(hdr, 4, scheme.stream_seek_cur, &pos));
    try std.testing.expectEqual(@as(u64, 10), pos);
    try std.testing.expectEqual(com.S_OK, vt.Seek(hdr, -6, com.STREAM_SEEK_END, &pos));
    try std.testing.expectEqual(@as(u64, payload.len - 6), pos);
    try std.testing.expectEqual(win32.STG_E_INVALIDFUNCTION, vt.Seek(hdr, -1, com.STREAM_SEEK_SET, &pos));

    var st: win32.STATSTG = undefined;
    try std.testing.expectEqual(win32.STG_E_INVALIDPOINTER, vt.Stat(hdr, null, 0));
    try std.testing.expectEqual(com.S_OK, vt.Stat(hdr, &st, 0));
    try std.testing.expectEqual(win32.STGTY_STREAM, st.type);
    try std.testing.expectEqual(@as(u64, payload.len), st.cbSize);

    try std.testing.expectEqual(win32.E_NOTIMPL, vt.Write(hdr, null, 0, null));
    try std.testing.expectEqual(win32.E_NOTIMPL, vt.SetSize(hdr, 0));
    try std.testing.expectEqual(win32.E_NOTIMPL, vt.CopyTo(hdr, null, 0, null, null));
    try std.testing.expectEqual(win32.E_NOTIMPL, vt.Commit(hdr, 0));
    try std.testing.expectEqual(win32.E_NOTIMPL, vt.Revert(hdr));
    try std.testing.expectEqual(win32.E_NOTIMPL, vt.LockRegion(hdr, 0, 0, 0));
    try std.testing.expectEqual(win32.E_NOTIMPL, vt.UnlockRegion(hdr, 0, 0, 0));
    var cloned: ?*anyopaque = @ptrCast(hdr);
    try std.testing.expectEqual(win32.E_NOTIMPL, vt.Clone(hdr, &cloned));
    try std.testing.expect(cloned == null);

    try std.testing.expectEqual(@as(usize, 0), ctx.drops);
    try std.testing.expectEqual(@as(u32, 0), vt.Release(hdr));
    try std.testing.expectEqual(@as(usize, 1), ctx.drops);
}

test "readBodyStream: seekable oversized body returns BodyTooLarge with 0 allocations" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var mock = MockStream{
        .synthetic_len = scheme.max_body_bytes + 1,
    };
    try std.testing.expectError(error.BodyTooLarge, scheme.readBodyStream(failing.allocator(), &mock.header));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expectEqual(@as(usize, 0), mock.read_calls);
}

test "readBodyStream: seekable Seek(STREAM_SEEK_SET) failure returns ReadFailed" {
    var mock = MockStream{
        .data = "abc",
        .seek_set_hr = com.E_FAIL,
    };
    try std.testing.expectError(error.ReadFailed, scheme.readBodyStream(std.testing.allocator, &mock.header));
    try std.testing.expectEqual(@as(usize, 0), mock.read_calls);
}

test "readBodyStream: seekable Read failure returns ReadFailed with 0 leaks" {
    var mock = MockStream{
        .data = "hello-world",
        .read_hr = com.E_FAIL,
        .fail_read_after_calls = 1,
        .max_chunk = 5,
    };
    try std.testing.expectError(error.ReadFailed, scheme.readBodyStream(std.testing.allocator, &mock.header));
    try std.testing.expectEqual(@as(usize, 2), mock.read_calls);
}

test "readBodyStream: seekable OOM returns OutOfMemory with 0 leaks" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var mock = MockStream{
        .data = "payload",
    };
    try std.testing.expectError(error.OutOfMemory, scheme.readBodyStream(failing.allocator(), &mock.header));
}

test "readBodyStream: non-seekable BodyTooLarge, ReadFailed, and OutOfMemory with 0 leaks" {
    var too_large = MockStream{
        .seek_end_hr = win32.E_NOTIMPL,
        .synthetic_len = scheme.max_body_bytes + 1,
    };
    try std.testing.expectError(error.BodyTooLarge, scheme.readBodyStream(std.testing.allocator, &too_large.header));

    var read_fail = MockStream{
        .seek_end_hr = win32.E_NOTIMPL,
        .data = "partial-then-fail",
        .read_hr = com.E_FAIL,
        .fail_read_after_calls = 1,
        .max_chunk = 4,
    };
    try std.testing.expectError(error.ReadFailed, scheme.readBodyStream(std.testing.allocator, &read_fail.header));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var oom = MockStream{
        .seek_end_hr = win32.E_NOTIMPL,
        .data = "oom-payload",
    };
    try std.testing.expectError(error.OutOfMemory, scheme.readBodyStream(failing.allocator(), &oom.header));
}

test "readBodyStream: valid seekable, non-seekable, and 0-byte streams" {
    var empty_seekable = MockStream{ .data = "" };
    try std.testing.expect((try scheme.readBodyStream(std.testing.allocator, &empty_seekable.header)) == null);

    var empty_non_seekable = MockStream{
        .seek_end_hr = win32.E_NOTIMPL,
        .data = "",
    };
    try std.testing.expect((try scheme.readBodyStream(std.testing.allocator, &empty_non_seekable.header)) == null);

    const payload = "0123456789abcdef";
    var seekable = MockStream{
        .data = payload,
        .max_chunk = 5,
    };
    const body1 = (try scheme.readBodyStream(std.testing.allocator, &seekable.header)).?;
    defer body1.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(payload, body1.slice());

    var long_buf: [8 * 1500]u8 = undefined;
    for (0..1500) |i| @memcpy(long_buf[i * 8 ..][0..8], "chunked-");
    const long_payload: []const u8 = &long_buf;
    var non_seekable = MockStream{
        .seek_end_hr = win32.E_NOTIMPL,
        .data = long_payload,
        .max_chunk = 3000,
    };
    const body2 = (try scheme.readBodyStream(std.testing.allocator, &non_seekable.header)).?;
    defer body2.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(long_payload, body2.slice());
}
