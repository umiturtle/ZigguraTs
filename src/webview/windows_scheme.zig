//! WebView2 virtual origins, resource requests, and deferred HTTP responses.

const std = @import("std");
const Allocator = std.mem.Allocator;

const WindowsWebView2Backend = @import("windows.zig").WindowsWebView2Backend;
const types = @import("types.zig");
const win32 = @import("win32.zig");
const com = @import("webview2_com.zig");

const util = @import("windows_util.zig");

const window = @import("windows_window.zig");
const trace = @import("windows_webview2.zig").trace;

/// Upper bound of request headers forwarded to Zig (same budget as the other backends).
const max_headers: usize = 48;
/// Hard cap for a single intercepted request body (mirrors the macOS shim's 64 MiB).
const max_body_bytes: usize = 64 * 1024 * 1024;

/// Registered protocol handler retained by the backend.
pub const SchemeSlot = struct {
    backend: *WindowsWebView2Backend,
    handler: types.SchemeHandler,
    scheme: []u8,
};

/// Only `(backend, token)` crosses thread boundaries; the COM pointers never leave the UI thread.
pub const PendingToken = struct {
    backend: *WindowsWebView2Backend,
    token: u64,
};

/// Retained WebView2 request and deferral, owned by the STA thread.
pub const Deferred = struct {
    args: *com.ICoreWebView2WebResourceRequestedEventArgs,
    deferral: *com.ICoreWebView2Deferral,
};

/// Dispatches an intercepted WebView2 virtual-origin request.
pub fn onWebResourceRequested(
    self: *WindowsWebView2Backend,
    ident: u64,
    args_opt: ?*com.ICoreWebView2WebResourceRequestedEventArgs,
) com.HResult {
    const args = args_opt orelse return com.S_OK;
    const w = window.windowByIdent(self, ident) orelse return com.S_OK;
    if (self.shutting_down.load(.acquire)) return com.S_OK;
    const env = self.env orelse return com.S_OK;

    // Scratch arena: request slices handed to Zig only need to live for `handler.call`.
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var request: ?*com.ICoreWebView2WebResourceRequest = null;
    if (com.failed(args.vtable.get_Request(args, &request))) return com.S_OK;
    const req = request orelse return com.S_OK;
    defer _ = req.vtable.Release(req);

    var uri_w: ?com.PWStr = null;
    if (com.failed(req.vtable.get_Uri(req, &uri_w)) or uri_w == null) return com.S_OK;
    const uri = win32.fromWide(scratch, uri_w.?, true) catch return com.S_OK;

    const protocol = classifyVirtualOrigin(uri) orelse return com.S_OK;

    var method_w: ?com.PWStr = null;
    if (com.failed(req.vtable.get_Method(req, &method_w)) or method_w == null) return com.S_OK;
    const method = win32.fromWide(scratch, method_w.?, true) catch return com.S_OK;
    trace("request {s} {s}", .{ method, uri });

    // CORS preflight never reaches Zig (same policy as the macOS shim / Tauri's protocol.rs).
    if (std.ascii.eqlIgnoreCase(method, "OPTIONS")) {
        self.preflight_count += 1;
        var empty_body: types.OwnedBytes = .empty;
        sendBuilt(self, args, env, 204, "No Content", "text/plain", &preflight_pairs, &.{}, &empty_body);
        return com.S_OK;
    }

    const slot = schemeSlot(self, @tagName(protocol)) orelse {
        var missing_body = types.OwnedBytes.static("no scheme handler registered");
        sendBuilt(self, args, env, 404, "Not Found", "text/plain", &.{}, &.{}, &missing_body);
        return com.S_OK;
    };

    var headers: [max_headers]types.HeaderPair = undefined;
    const header_count = readHeaders(self, scratch, req, &headers);
    const owned_body = readRequestBody(self, req);
    defer if (owned_body) |b| b.deinit(self.allocator);
    const body: []const u8 = if (owned_body) |b| b.slice() else "";

    var deferral: ?*com.ICoreWebView2Deferral = null;
    if (com.failed(args.vtable.GetDeferral(args, &deferral))) return com.S_OK;
    const def = deferral orelse return com.S_OK;
    trace("deferral acquired", .{});

    const token = self.next_token;
    self.next_token += 1;

    _ = args.vtable.AddRef(args);
    self.deferred.put(self.allocator, token, .{ .args = args, .deferral = def }) catch {
        _ = def.vtable.Release(def);
        _ = args.vtable.Release(args);
        return com.S_OK;
    };

    const req_id = self.pending.insert(
        self.allocator,
        w.id,
        .{ .backend = self, .token = token },
    ) catch {
        cancelDeferred(self, token);
        return com.S_OK;
    };

    slot.handler.call(.{
        .request_id = req_id,
        .window_id = w.id,
        .scheme = slot.scheme,
        .method = method,
        .uri = uri,
        .headers = headers[0..header_count],
        .body = body,
    });

    trace("handler dispatched", .{});
    return com.S_OK;
}

fn schemeSlot(self: *WindowsWebView2Backend, scheme: []const u8) ?*SchemeSlot {
    for (self.scheme_slots.items) |slot| {
        if (std.ascii.eqlIgnoreCase(slot.scheme, scheme)) return slot;
    }
    return null;
}

fn readHeaders(
    self: *WindowsWebView2Backend,
    scratch: Allocator,
    req: *com.ICoreWebView2WebResourceRequest,
    out: *[max_headers]types.HeaderPair,
) usize {
    _ = self;
    var collection: ?*com.ICoreWebView2HttpRequestHeaders = null;
    if (com.failed(req.vtable.get_Headers(req, &collection))) return 0;
    const headers = collection orelse return 0;
    defer _ = headers.vtable.Release(headers);

    var iterator: ?*com.ICoreWebView2HttpHeadersCollectionIterator = null;
    if (com.failed(headers.vtable.GetIterator(headers, &iterator))) return 0;
    const it = iterator orelse return 0;
    defer _ = it.vtable.Release(it);

    var count: usize = 0;
    var has_current: com.BOOL = 0;
    if (com.failed(it.vtable.get_HasCurrentHeader(it, &has_current))) return 0;
    while (has_current != 0 and count < max_headers) {
        var name: ?com.PWStr = null;
        var value: ?com.PWStr = null;
        if (!com.failed(it.vtable.GetCurrentHeader(it, &name, &value))) {
            if (name != null and value != null) {
                const n = win32.fromWide(scratch, name.?, true) catch "";
                const v = win32.fromWide(scratch, value.?, true) catch "";
                if (n.len != 0) {
                    out[count] = .{ .name = n, .value = v };
                    count += 1;
                }
            }
        }
        if (com.failed(it.vtable.MoveNext(it, &has_current))) break;
    }
    return count;
}

const OwnedBody = struct {
    buf: []u8,
    len: usize,

    fn slice(self: OwnedBody) []const u8 {
        return self.buf[0..self.len];
    }

    fn deinit(self: OwnedBody, allocator: Allocator) void {
        allocator.free(self.buf);
    }
};

fn readRequestBody(
    self: *WindowsWebView2Backend,
    req: *com.ICoreWebView2WebResourceRequest,
) ?OwnedBody {
    var stream: ?*anyopaque = null;
    if (com.failed(req.vtable.get_Content(req, &stream))) return null;
    const raw = stream orelse return null;
    const st: *com.IStream = @ptrCast(@alignCast(raw));
    defer _ = st.vtable.Release(st);

    var size: u64 = 0;
    var start: u64 = 0;
    if (!com.failed(st.vtable.Seek(st, 0, com.STREAM_SEEK_END, &size))) {
        if (size == 0 or size > max_body_bytes) return null;
        if (com.failed(st.vtable.Seek(st, 0, com.STREAM_SEEK_SET, &start))) return null;
        const buf = self.allocator.alloc(u8, @intCast(size)) catch return null;
        var total: usize = 0;
        while (total < buf.len) {
            var got: u32 = 0;
            const chunk: u32 = @intCast(@min(buf.len - total, 1 << 20));
            if (com.failed(st.vtable.Read(st, buf.ptr + total, chunk, &got)) or got == 0) break;
            total += got;
        }
        if (total == 0) {
            self.allocator.free(buf);
            return null;
        }
        return .{ .buf = buf, .len = total };
    }

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(self.allocator);
    var tmp: [8192]u8 = undefined;
    while (true) {
        var read: u32 = 0;
        if (com.failed(st.vtable.Read(st, &tmp, @intCast(tmp.len), &read)) or read == 0) break;
        const n: usize = @intCast(read);
        if (list.items.len + n > max_body_bytes) return null;
        list.appendSlice(self.allocator, tmp[0..n]) catch return null;
    }
    if (list.items.len == 0) return null;
    const owned = list.toOwnedSlice(self.allocator) catch return null;
    return .{ .buf = owned, .len = owned.len };
}

// -- zero-copy COM IStream backed directly by OwnedBytes ----------------

const stream_seek_cur: u32 = 1;
const IID_ISequentialStream = com.guid("0c733a30-2a1c-11ce-ade5-00aa0044773d");
const IID_IStream = com.guid("0000000c-0000-0000-c000-000000000046");

fn guidEql(a: *const com.Guid, b: *const com.Guid) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

const FullIStreamVTable = extern struct {
    QueryInterface: *const fn (*OwnedBytesStream.ComHeader, *const com.Guid, *?*anyopaque) callconv(win32.CC) com.HResult,
    AddRef: *const fn (*OwnedBytesStream.ComHeader) callconv(win32.CC) u32,
    Release: *const fn (*OwnedBytesStream.ComHeader) callconv(win32.CC) u32,
    Read: *const fn (*OwnedBytesStream.ComHeader, ?*anyopaque, u32, ?*u32) callconv(win32.CC) com.HResult,
    Write: *const fn (*OwnedBytesStream.ComHeader, ?*const anyopaque, u32, ?*u32) callconv(win32.CC) com.HResult,
    Seek: *const fn (*OwnedBytesStream.ComHeader, i64, u32, ?*u64) callconv(win32.CC) com.HResult,
    SetSize: *const fn (*OwnedBytesStream.ComHeader, u64) callconv(win32.CC) com.HResult,
    CopyTo: *const fn (*OwnedBytesStream.ComHeader, ?*anyopaque, u64, ?*u64, ?*u64) callconv(win32.CC) com.HResult,
    Commit: *const fn (*OwnedBytesStream.ComHeader, u32) callconv(win32.CC) com.HResult,
    Revert: *const fn (*OwnedBytesStream.ComHeader) callconv(win32.CC) com.HResult,
    LockRegion: *const fn (*OwnedBytesStream.ComHeader, u64, u64, u32) callconv(win32.CC) com.HResult,
    UnlockRegion: *const fn (*OwnedBytesStream.ComHeader, u64, u64, u32) callconv(win32.CC) com.HResult,
    Stat: *const fn (*OwnedBytesStream.ComHeader, ?*win32.STATSTG, u32) callconv(win32.CC) com.HResult,
    Clone: *const fn (*OwnedBytesStream.ComHeader, *?*anyopaque) callconv(win32.CC) com.HResult,
};

comptime {
    std.debug.assert(@sizeOf(FullIStreamVTable) == 14 * @sizeOf(usize));
}

const OwnedBytesStream = struct {
    /// COM-visible header; recovered back to `*OwnedBytesStream` via `@fieldParentPtr`.
    com_header: ComHeader,
    refs: u32 = 1,
    pos: usize = 0,
    allocator: Allocator,
    body: types.OwnedBytes,

    const ComHeader = extern struct {
        vtable: *const FullIStreamVTable,
    };

    const vtable = FullIStreamVTable{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = release,
        .Read = read,
        .Write = writeStub,
        .Seek = seek,
        .SetSize = setSizeStub,
        .CopyTo = copyToStub,
        .Commit = commitStub,
        .Revert = revertStub,
        .LockRegion = lockRegionStub,
        .UnlockRegion = unlockRegionStub,
        .Stat = stat,
        .Clone = cloneStub,
    };

    /// Transfers ownership of `body.*` only on success; on OOM `body.*` stays owned by caller.
    fn create(allocator: Allocator, body: *types.OwnedBytes) Allocator.Error!*ComHeader {
        const s = try allocator.create(OwnedBytesStream);
        s.* = .{
            .com_header = .{ .vtable = &vtable },
            .allocator = allocator,
            .body = body.move(),
        };
        return &s.com_header;
    }

    fn queryInterface(hdr: *ComHeader, riid: *const com.Guid, out: *?*anyopaque) callconv(win32.CC) com.HResult {
        if (guidEql(riid, &com.IID_IUnknown) or guidEql(riid, &IID_ISequentialStream) or guidEql(riid, &IID_IStream)) {
            out.* = hdr;
            _ = addRef(hdr);
            return com.S_OK;
        }
        out.* = null;
        return com.E_NOINTERFACE;
    }

    fn addRef(hdr: *ComHeader) callconv(win32.CC) u32 {
        const self: *OwnedBytesStream = @fieldParentPtr("com_header", hdr);
        return @atomicRmw(u32, &self.refs, .Add, 1, .acq_rel) + 1;
    }

    fn release(hdr: *ComHeader) callconv(win32.CC) u32 {
        const self: *OwnedBytesStream = @fieldParentPtr("com_header", hdr);
        const prev = @atomicRmw(u32, &self.refs, .Sub, 1, .acq_rel);
        std.debug.assert(prev > 0);
        if (prev == 1) {
            const allocator = self.allocator;
            self.body.deinit();
            allocator.destroy(self);
            return 0;
        }
        return prev - 1;
    }

    fn read(hdr: *ComHeader, buf_opt: ?*anyopaque, to_read: u32, read_out: ?*u32) callconv(win32.CC) com.HResult {
        const self: *OwnedBytesStream = @fieldParentPtr("com_header", hdr);
        if (read_out) |r| r.* = 0;
        if (to_read == 0) return com.S_OK;
        const dst_raw = buf_opt orelse return com.E_POINTER;
        const bytes = self.body.slice();
        const avail = bytes.len -| self.pos;
        const count: usize = @min(avail, @as(usize, to_read));
        if (count > 0) {
            const dst: [*]u8 = @ptrCast(dst_raw);
            @memcpy(dst[0..count], bytes[self.pos .. self.pos + count]);
            self.pos += count;
        }
        if (read_out) |r| r.* = @intCast(count);
        return if (count < @as(usize, to_read)) com.S_FALSE else com.S_OK;
    }

    fn seek(hdr: *ComHeader, move: i64, origin: u32, new_pos: ?*u64) callconv(win32.CC) com.HResult {
        const self: *OwnedBytesStream = @fieldParentPtr("com_header", hdr);
        const base: i128 = switch (origin) {
            com.STREAM_SEEK_SET => 0,
            stream_seek_cur => @intCast(self.pos),
            com.STREAM_SEEK_END => @intCast(self.body.len()),
            else => return win32.STG_E_INVALIDFUNCTION,
        };
        const target: i128 = base + @as(i128, move);
        if (target < 0 or target > std.math.maxInt(usize)) return win32.STG_E_INVALIDFUNCTION;
        const next: usize = @intCast(target);
        self.pos = next;
        if (new_pos) |out| out.* = @intCast(next);
        return com.S_OK;
    }

    fn stat(hdr: *ComHeader, out_opt: ?*win32.STATSTG, grf_stat_flag: u32) callconv(win32.CC) com.HResult {
        _ = grf_stat_flag;
        const self: *OwnedBytesStream = @fieldParentPtr("com_header", hdr);
        const out = out_opt orelse return win32.STG_E_INVALIDPOINTER;
        out.* = std.mem.zeroes(win32.STATSTG);
        out.type = win32.STGTY_STREAM;
        out.cbSize = @intCast(self.body.len());
        return com.S_OK;
    }

    fn writeStub(_: *ComHeader, _: ?*const anyopaque, _: u32, _: ?*u32) callconv(win32.CC) com.HResult {
        return win32.E_NOTIMPL;
    }
    fn setSizeStub(_: *ComHeader, _: u64) callconv(win32.CC) com.HResult {
        return win32.E_NOTIMPL;
    }
    fn copyToStub(_: *ComHeader, _: ?*anyopaque, _: u64, _: ?*u64, _: ?*u64) callconv(win32.CC) com.HResult {
        return win32.E_NOTIMPL;
    }
    fn commitStub(_: *ComHeader, _: u32) callconv(win32.CC) com.HResult {
        return win32.E_NOTIMPL;
    }
    fn revertStub(_: *ComHeader) callconv(win32.CC) com.HResult {
        return win32.E_NOTIMPL;
    }
    fn lockRegionStub(_: *ComHeader, _: u64, _: u64, _: u32) callconv(win32.CC) com.HResult {
        return win32.E_NOTIMPL;
    }
    fn unlockRegionStub(_: *ComHeader, _: u64, _: u64, _: u32) callconv(win32.CC) com.HResult {
        return win32.E_NOTIMPL;
    }
    fn cloneStub(_: *ComHeader, out: *?*anyopaque) callconv(win32.CC) com.HResult {
        out.* = null;
        return win32.E_NOTIMPL;
    }
};

// -- responses ---------------------------------------------------------

const cors_pairs = [_]types.HeaderPair{
    .{ .name = "Access-Control-Allow-Origin", .value = "*" },
    .{ .name = "Access-Control-Expose-Headers", .value = "Tauri-Response, Tauri-Error, Content-Type, Content-Length" },
};

/// Everything a preflight needs *on top of* `cors_pairs` — never repeat a header that
/// `headerBlock` already emits: two `Access-Control-Allow-Origin` values make Chromium reject
/// the preflight ("contains multiple values"), so the real request is never sent and the page
/// only sees `TypeError: Failed to fetch`.
const preflight_pairs = [_]types.HeaderPair{
    .{ .name = "Access-Control-Allow-Methods", .value = "GET, POST, PUT, PATCH, DELETE, OPTIONS" },
    .{ .name = "Access-Control-Allow-Headers", .value = "*" },
    .{ .name = "Access-Control-Allow-Private-Network", .value = "true" },
    .{ .name = "Access-Control-Max-Age", .value = "86400" },
};

/// Serialises the mandatory CORS headers + `Content-Type` + handler-provided headers into the
/// single LF-separated block `ICoreWebView2Environment::CreateWebResourceResponse` expects.
fn headerBlock(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    content_type: []const u8,
    pairs: []const types.HeaderPair,
    owned: []const types.QueuedCompletion.OwnedHeader,
) std.mem.Allocator.Error!void {
    for (cors_pairs) |h| try appendHeaderLine(out, allocator, h.name, h.value);
    if (content_type.len != 0) try appendHeaderLine(out, allocator, "Content-Type", content_type);
    try appendHeaderLine(out, allocator, "Cache-Control", "no-store");
    for (pairs) |h| try appendHeaderLine(out, allocator, h.name, h.value);
    for (owned) |h| try appendHeaderLine(out, allocator, h.name, h.value);
}

fn sendBuilt(
    self: *WindowsWebView2Backend,
    args: *com.ICoreWebView2WebResourceRequestedEventArgs,
    env: *com.ICoreWebView2Environment,
    status: u16,
    reason: []const u8,
    content_type: []const u8,
    pairs: []const types.HeaderPair,
    owned: []const types.QueuedCompletion.OwnedHeader,
    body: *types.OwnedBytes,
) void {
    defer body.deinit();

    var stack_fb = types.StackFallbackAllocator(1024).init(self.allocator);
    const scratch = stack_fb.allocator();

    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(scratch);
    headerBlock(scratch, &block, content_type, pairs, owned) catch return;
    sendResponse(self, scratch, args, env, status, reason, block.items, body);
}

fn sendResponse(
    self: *WindowsWebView2Backend,
    scratch: Allocator,
    args: *com.ICoreWebView2WebResourceRequestedEventArgs,
    env: *com.ICoreWebView2Environment,
    status: u16,
    reason: []const u8,
    headers: []const u8,
    body: *types.OwnedBytes,
) void {
    const headers_z = win32.toWide(scratch, headers) catch return;
    defer scratch.free(headers_z);
    const reason_z = win32.toWide(scratch, reason) catch return;
    defer scratch.free(reason_z);

    // Zero-copy COM stream backed directly by `OwnedBytes`; allocated from `self.allocator`
    // (never stack-fallback `scratch`) because WebView2 may retain it past this stack frame.
    const body_len = body.len();
    const stream_hdr: ?*OwnedBytesStream.ComHeader = if (body_len > 0)
        OwnedBytesStream.create(self.allocator, body) catch return
    else
        null;
    defer if (stream_hdr) |s| {
        _ = s.vtable.Release(s);
    };

    trace("CreateWebResourceResponse status={d} body={d}", .{ status, body_len });
    var response: ?*com.ICoreWebView2WebResourceResponse = null;
    if (com.failed(env.vtable.CreateWebResourceResponse(
        env,
        if (stream_hdr) |s| @ptrCast(s) else null,
        @intCast(status),
        reason_z.ptr,
        headers_z.ptr,
        &response,
    ))) return;
    const r = response orelse return;
    const put_hr = args.vtable.put_Response(args, r);
    _ = r.vtable.Release(r);
    trace("put_Response hr={d}", .{put_hr});
}

/// Called on the main thread for every completed request (possibly submitted by a worker).
fn completeDeferred(self: *WindowsWebView2Backend, token: u64, item: *types.QueuedCompletion) void {
    const entry = self.deferred.fetchRemove(token) orelse return;
    if (self.env) |env| {
        sendBuilt(
            self,
            entry.value.args,
            env,
            item.status_code,
            reasonPhrase(item.status_code),
            item.content_type,
            &.{},
            item.extra_headers,
            &item.body,
        );
    }
    _ = entry.value.deferral.vtable.Complete(entry.value.deferral);
    _ = entry.value.deferral.vtable.Release(entry.value.deferral);
    _ = entry.value.args.vtable.Release(entry.value.args);
}

fn reasonPhrase(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        206 => "Partial Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        else => "OK",
    };
}

/// Completes `req_id` synchronously when called on the STA thread, otherwise queues `resp`
/// for the main thread (safe from ANY thread) and wakes the STA message loop.
pub fn completeRequest(
    self: *WindowsWebView2Backend,
    req_id: types.RequestId,
    resp: types.SchemeResponse,
) types.WebviewError!void {
    if (!self.shutting_down.load(.acquire) and win32.GetCurrentThreadId() == self.sta_thread_id) {
        var body = resp.body;
        const pending_entry = self.pending.take(req_id) orelse {
            body.deinit();
            return;
        };
        const def_entry = self.deferred.fetchRemove(pending_entry.payload.token) orelse {
            body.deinit();
            return;
        };
        if (self.env) |env| {
            sendBuilt(
                self,
                def_entry.value.args,
                env,
                resp.status_code,
                reasonPhrase(resp.status_code),
                resp.content_type,
                resp.extra_headers,
                &.{},
                &body,
            );
        } else {
            body.deinit();
        }
        _ = def_entry.value.deferral.vtable.Complete(def_entry.value.deferral);
        _ = def_entry.value.deferral.vtable.Release(def_entry.value.deferral);
        _ = def_entry.value.args.vtable.Release(def_entry.value.args);
        return;
    }
    self.completions.push(req_id, resp) catch return error.OutOfMemory;
    self.wakeup();
}

/// Completes queued responses on the STA thread.
pub fn drainCompletions(self: *WindowsWebView2Backend) void {
    while (self.completions.tryPop()) |item_val| {
        var item = item_val;
        defer item.deinit(self.allocator);

        const entry = self.pending.take(item.request_id) orelse continue; // canceled / stale
        completeDeferred(self, entry.payload.token, &item);
    }
}

fn cancelDeferred(self: *WindowsWebView2Backend, token: u64) void {
    const entry = self.deferred.fetchRemove(token) orelse return;
    if (self.env) |env| {
        var cancel_body = types.OwnedBytes.static("request canceled");
        sendBuilt(self, entry.value.args, env, 503, "Service Unavailable", "text/plain", &.{}, &.{}, &cancel_body);
    }
    _ = entry.value.deferral.vtable.Complete(entry.value.deferral);
    _ = entry.value.deferral.vtable.Release(entry.value.deferral);
    _ = entry.value.args.vtable.Release(entry.value.args);
}

/// Completes and releases outstanding COM deferrals at shutdown.
pub fn clearDeferred(self: *WindowsWebView2Backend) void {
    var it = self.deferred.iterator();
    while (it.next()) |entry| {
        _ = entry.value_ptr.deferral.vtable.Complete(entry.value_ptr.deferral);
        _ = entry.value_ptr.deferral.vtable.Release(entry.value_ptr.deferral);
        _ = entry.value_ptr.args.vtable.Release(entry.value_ptr.args);
    }
    self.deferred.deinit(self.allocator);
}

/// Adds a `WebResourceRequested` filter for `scheme`.
pub fn registerScheme(
    self: *WindowsWebView2Backend,
    scheme: []const u8,
    handler: types.SchemeHandler,
) types.WebviewError!void {
    if (scheme.len == 0) return error.InvalidArgument;
    for (self.scheme_slots.items) |slot| {
        if (std.ascii.eqlIgnoreCase(slot.scheme, scheme)) return; // idempotent, like GTK
    }
    const name = self.allocator.dupe(u8, scheme) catch return error.OutOfMemory;
    errdefer self.allocator.free(name);
    const slot = self.allocator.create(SchemeSlot) catch return error.OutOfMemory;
    errdefer self.allocator.destroy(slot);
    slot.* = .{ .backend = self, .handler = handler, .scheme = name };
    self.scheme_slots.append(self.allocator, slot) catch return error.OutOfMemory;
}

/// Cancels a pending request on the STA thread.
pub fn cancelToken(self: PendingToken) void {
    cancelDeferred(self.backend, self.token);
}

/// `http://tauri.localhost/…` and the raw `tauri://localhost/…` spelling both classify; any other
/// host (including a look-alike such as `evil.tauri.localhost`) is left to the network stack.
fn classifyVirtualOrigin(uri: []const u8) ?util.Protocol {
    const scheme_end = std.mem.indexOf(u8, uri, "://") orelse return null;
    const scheme = uri[0..scheme_end];
    const rest = uri[scheme_end + 3 ..];
    const host_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const host = rest[0..host_end];

    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) {
        if (std.ascii.eqlIgnoreCase(host, "tauri.localhost")) return .tauri;
        if (std.ascii.eqlIgnoreCase(host, "ipc.localhost")) return .ipc;
        if (std.ascii.eqlIgnoreCase(host, "asset.localhost")) return .asset;
        return null;
    }
    if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return null;
    return util.protocolFromScheme(scheme);
}

/// Serialises one `name: value` line into the header block handed to
/// `ICoreWebView2Environment::CreateWebResourceResponse`.
///
/// WebView2 parses that string as `name: value` lines separated by a **single `\n`** and expects
/// **no terminator after the last header** (the shape `wry` emits). A trailing newline makes the
/// runtime throw the *whole* block away: the response is still delivered, so the page renders, but
/// `Access-Control-Allow-Origin` / `Tauri-Response` silently disappear and every cross-origin
/// `fetch` dies with `TypeError: Failed to fetch`.
fn appendHeaderLine(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    name: []const u8,
    value: []const u8,
) std.mem.Allocator.Error!void {
    if (out.items.len != 0) try out.appendSlice(allocator, "\n");
    try out.appendSlice(allocator, name);
    try out.appendSlice(allocator, ": ");
    try out.appendSlice(allocator, value);
}

test "classifyVirtualOrigin recognises the WebView2 spellings and rejects look-alikes" {
    try std.testing.expectEqual(util.Protocol.tauri, classifyVirtualOrigin("http://tauri.localhost/index.html").?);
    try std.testing.expectEqual(util.Protocol.ipc, classifyVirtualOrigin("http://ipc.localhost/invoke").?);
    try std.testing.expectEqual(util.Protocol.asset, classifyVirtualOrigin("http://asset.localhost/a.png").?);
    try std.testing.expectEqual(util.Protocol.tauri, classifyVirtualOrigin("tauri://localhost/index.html").?);
    try std.testing.expect(classifyVirtualOrigin("http://example.com/x") == null);
    try std.testing.expect(classifyVirtualOrigin("http://evil.tauri.localhost/x") == null);
    try std.testing.expect(classifyVirtualOrigin("about:blank") == null);
}

test "response header lines are LF separated with no trailing terminator" {
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(std.testing.allocator);

    try appendHeaderLine(&block, std.testing.allocator, "Access-Control-Allow-Origin", "*");
    try appendHeaderLine(&block, std.testing.allocator, "Content-Type", "text/plain");

    // Exactly two lines, one `\n` in between, nothing at the end: Chromium only sees
    // `Access-Control-Allow-Origin: *` when the block stops at the final byte of the last value.
    try std.testing.expectEqualStrings("Access-Control-Allow-Origin: *\nContent-Type: text/plain", block.items);
}

test "a preflight block carries exactly one Access-Control-Allow-Origin" {
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(std.testing.allocator);
    try headerBlock(std.testing.allocator, &block, "text/plain", &preflight_pairs, &.{});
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
    try std.testing.expectError(error.OutOfMemory, OwnedBytesStream.create(failing.allocator(), &body));
    try std.testing.expectEqual(@as(usize, 0), ctx.drops);
    try std.testing.expectEqualStrings(payload, body.slice());

    const hdr = try OwnedBytesStream.create(std.testing.allocator, &body);
    try std.testing.expectEqual(@as(usize, 0), body.len());
    const vt = hdr.vtable;

    var qi: ?*anyopaque = null;
    try std.testing.expectEqual(com.S_OK, vt.QueryInterface(hdr, &com.IID_IUnknown, &qi));
    try std.testing.expectEqual(@as(u32, 1), vt.Release(hdr));
    try std.testing.expectEqual(com.S_OK, vt.QueryInterface(hdr, &IID_ISequentialStream, &qi));
    try std.testing.expectEqual(@as(u32, 1), vt.Release(hdr));
    try std.testing.expectEqual(com.S_OK, vt.QueryInterface(hdr, &IID_IStream, &qi));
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
    try std.testing.expectEqual(com.S_OK, vt.Seek(hdr, 4, stream_seek_cur, &pos));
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
