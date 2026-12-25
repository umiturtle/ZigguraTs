//! WebView2 viewport capture: asynchronous COM streams and PNG ownership.

const std = @import("std");

const WindowsWebView2Backend = @import("windows.zig").WindowsWebView2Backend;
const types = @import("types.zig");
const win32 = @import("win32.zig");
const com = @import("webview2_com.zig");

const window = @import("windows_window.zig");
const webview2 = @import("windows_webview2.zig");
const trace = webview2.trace;

/// Bounds the size of a PNG accepted from the capture stream.
const max_capture_bytes: usize = 64 * 1024 * 1024;

/// Calling convention of every COM method (`winapi` on Windows targets only — see `win32.CC`).
const CALL = win32.CC;

/// `ole32!CreateStreamOnHGlobal` — the only COM stream factory that needs no HGLOBAL from the
/// caller. `fDeleteOnRelease = TRUE` lets the release in `CaptureSlot.destroy()` free the memory.
extern fn CreateStreamOnHGlobal(hglobal: ?*anyopaque, delete_on_release: com.BOOL, stream: *?*com.IStream) callconv(CALL) com.HResult;

/// In-flight / finished-but-uncollected `CapturePreview`.
///
/// WebView2 writes the PNG into an `IStream` and calls the handler later, so the slot outlives the
/// call. It is heap-owned and freed by the completion handler (or by `deinit()` on a closed
/// window), exactly like the scheme deferrals above.
pub const CaptureSlot = struct {
    backend: *WindowsWebView2Backend,
    win_id: types.WindowId,
    stream: *com.IStream,
    bytes: ?[]u8 = null,
    done: bool = false,
    failed: bool = false,
    discard: bool = false,

    fn destroy(self: *CaptureSlot) void {
        const backend = self.backend;
        for (backend.captures.items, 0..) |candidate, idx| {
            if (candidate == self) {
                _ = backend.captures.swapRemove(idx);
                break;
            }
        }
        _ = self.stream.vtable.Release(self.stream);
        if (self.bytes) |b| backend.allocator.free(b);
        backend.allocator.destroy(self);
    }
};

fn sameWindow(a: types.WindowId, b: types.WindowId) bool {
    return a.index == b.index and a.generation == b.generation;
}

/// Queues `ICoreWebView2::CapturePreview(PNG, stream, handler)`.
///
/// WebView2 refuses to capture before the first `ContentLoading`, so the caller must have waited
/// for the page (the gallery app polls for `ready` + a load tick). Anything captured earlier
/// fails the same way a hidden window does: the handler never fires and `takeCapture()` keeps
/// returning `null` until the app's own deadline expires.
pub fn captureWindow(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!void {
    const w = try window.requireWindow(self, win_id);
    const wv = w.webview orelse return error.PlatformFailure;
    if (!w.ready) return error.PlatformFailure;

    for (self.captures.items) |slot| {
        if (sameWindow(slot.win_id, win_id) and !slot.done) slot.discard = true;
    }

    var stream: ?*com.IStream = null;
    if (com.failed(CreateStreamOnHGlobal(null, com.TRUE, &stream)) or stream == null) {
        return error.PlatformFailure;
    }
    const st = stream.?;

    const slot = self.allocator.create(CaptureSlot) catch {
        _ = st.vtable.Release(st);
        return error.OutOfMemory;
    };
    slot.* = .{ .backend = self, .win_id = win_id, .stream = st };
    self.captures.append(self.allocator, slot) catch {
        _ = st.vtable.Release(st);
        self.allocator.destroy(slot);
        return error.OutOfMemory;
    };

    const handler = webview2.newHandler(self, .capture_complete, win_id.toU64()) catch {
        slot.destroy();
        return error.OutOfMemory;
    };
    handler.aux = slot;

    const hr = wv.vtable.CapturePreview(wv, com.COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG, st, @ptrCast(handler));
    webview2.releaseHandler(handler);
    if (com.failed(hr)) {
        trace("CapturePreview failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        slot.destroy();
        webview2.reapDeadHandlers(self);
        return error.PlatformFailure;
    }
}

/// Collects a finished render, or `null` while WebView2 is still rasterising.
pub fn takeCapture(self: *WindowsWebView2Backend, win_id: types.WindowId) types.WebviewError!?types.Capture {
    _ = self.windows.get(win_id) orelse return error.WindowNotFound;

    for (self.captures.items) |slot| {
        if (!sameWindow(slot.win_id, win_id) or slot.discard) continue;
        if (!slot.done and !slot.failed) return null;

        const failed = slot.failed or slot.bytes == null;
        const owned: ?[]u8 = slot.bytes;
        slot.bytes = null;
        slot.destroy();
        if (failed) return error.PlatformFailure;
        return try types.Capture.initOwned(self.allocator, owned.?);
    }
    return null;
}

/// Discards captures owned by a closing or superseded window.
pub fn dropCaptures(self: *WindowsWebView2Backend, win_id: types.WindowId) void {
    var idx: usize = 0;
    while (idx < self.captures.items.len) {
        const slot = self.captures.items[idx];
        if (sameWindow(slot.win_id, win_id)) {
            // A render still in flight keeps its slot alive (the handler owns it); it is
            // released on completion. A finished one is freed immediately.
            if (slot.done or slot.failed) {
                slot.destroy();
            } else {
                slot.discard = true;
                idx += 1;
            }
            continue;
        }
        idx += 1;
    }
}

/// Collects the PNG from the stream when WebView2 completes a capture.
pub fn onCaptureComplete(self: *WindowsWebView2Backend, aux: ?*anyopaque, hr: com.HResult) com.HResult {
    defer webview2.reapDeadHandlers(self);
    const slot: *CaptureSlot = @ptrCast(@alignCast(aux orelse return com.S_OK));
    if (slot.discard) {
        slot.destroy();
        return com.S_OK;
    }
    if (com.failed(hr)) {
        trace("CapturePreview handler failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        slot.failed = true;
        slot.done = true;
        return com.S_OK;
    }

    if (readStream(self, slot)) |bytes| {
        if (slot.bytes) |old| self.allocator.free(old);
        slot.bytes = bytes;
        slot.done = true;
    } else {
        slot.failed = true;
        slot.done = true;
    }
    return com.S_OK;
}

/// Copies everything the browser wrote into the slot's `IStream` into an owned buffer.
fn readStream(self: *WindowsWebView2Backend, slot: *CaptureSlot) ?[]u8 {
    const st = slot.stream;
    var size: u64 = 0;
    if (com.failed(st.vtable.Seek(st, 0, com.STREAM_SEEK_END, &size))) return null;
    var start: u64 = 0;
    if (com.failed(st.vtable.Seek(st, 0, com.STREAM_SEEK_SET, &start))) return null;
    if (size == 0 or size > max_capture_bytes) return null;

    const buf = self.allocator.alloc(u8, @intCast(size)) catch return null;
    var total: usize = 0;
    while (total < buf.len) {
        var got: u32 = 0;
        const chunk: u32 = @intCast(@min(buf.len - total, 1 << 20));
        const hr = st.vtable.Read(st, buf.ptr + total, chunk, &got);
        if (com.failed(hr) or got == 0) break;
        total += got;
    }
    if (total == 0) {
        self.allocator.free(buf);
        return null;
    }
    if (total != buf.len) return self.allocator.realloc(buf, total) catch buf;
    return buf;
}

/// Releases any capture streams still owned by the backend during shutdown.
pub fn clearCaptures(self: *WindowsWebView2Backend) void {
    while (self.captures.items.len > 0) {
        self.captures.items[self.captures.items.len - 1].destroy();
    }
    self.captures.deinit(self.allocator);
}
