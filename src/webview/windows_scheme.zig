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
    if (self.shutting_down) return com.S_OK;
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
        sendBuilt(self, args, env, 204, "No Content", "text/plain", &preflight_pairs, &.{}, "");
        return com.S_OK;
    }

    const slot = schemeSlot(self, @tagName(protocol)) orelse {
        sendBuilt(self, args, env, 404, "Not Found", "text/plain", &.{}, &.{}, "no scheme handler registered");
        return com.S_OK;
    };

    var headers: [max_headers]types.HeaderPair = undefined;
    const header_count = readHeaders(self, scratch, req, &headers);
    const body = readRequestBody(self, scratch, req) orelse "";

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
    // A handler that answered synchronously (`completeRequest` inside `call`) never yields back
    // to the message loop, so flush right here instead of waiting for the next `step()`.
    drainCompletions(self);
    trace("completion drained", .{});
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

fn readRequestBody(
    self: *WindowsWebView2Backend,
    scratch: Allocator,
    req: *com.ICoreWebView2WebResourceRequest,
) ?[]u8 {
    _ = self;
    var stream: ?*anyopaque = null;
    if (com.failed(req.vtable.get_Content(req, &stream))) return null;
    const raw = stream orelse return null;
    const st: *win32.IStream = @ptrCast(@alignCast(raw));
    defer _ = st.vtable.Release(st);

    var list: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        var read: u32 = 0;
        const hr = st.vtable.Read(st, &buf, @intCast(buf.len), &read);
        if (com.failed(hr) or read == 0) break;
        const n: usize = @intCast(read);
        if (list.items.len + n > max_body_bytes) break;
        list.appendSlice(scratch, buf[0..n]) catch break;
    }
    return list.items;
}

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

fn appendHeader(
    self: *WindowsWebView2Backend,
    out: *std.ArrayList(u8),
    name: []const u8,
    value: []const u8,
) std.mem.Allocator.Error!void {
    try appendHeaderLine(out, self.allocator, name, value);
}

/// Serialises the mandatory CORS headers + `Content-Type` + handler-provided headers into the
/// single CRLF block `ICoreWebView2Environment::CreateWebResourceResponse` expects.
fn headerBlock(
    self: *WindowsWebView2Backend,
    out: *std.ArrayList(u8),
    content_type: []const u8,
    pairs: []const types.HeaderPair,
    owned: []const types.QueuedCompletion.OwnedHeader,
) std.mem.Allocator.Error!void {
    for (cors_pairs) |h| try appendHeader(self, out, h.name, h.value);
    if (content_type.len != 0) try appendHeader(self, out, "Content-Type", content_type);
    try appendHeader(self, out, "Cache-Control", "no-store");
    for (pairs) |h| try appendHeader(self, out, h.name, h.value);
    for (owned) |h| try appendHeader(self, out, h.name, h.value);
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
    body: []const u8,
) void {
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(self.allocator);
    headerBlock(self, &block, content_type, pairs, owned) catch return;
    sendResponse(self, args, env, status, reason, block.items, body);
}

fn sendResponse(
    self: *WindowsWebView2Backend,
    args: *com.ICoreWebView2WebResourceRequestedEventArgs,
    env: *com.ICoreWebView2Environment,
    status: u16,
    reason: []const u8,
    headers: []const u8,
    body: []const u8,
) void {
    const headers_z = win32.toWide(self.allocator, headers) catch return;
    defer self.allocator.free(headers_z);
    const reason_z = win32.toWide(self.allocator, reason) catch return;
    defer self.allocator.free(reason_z);

    // `SHCreateMemStream` copies the bytes into its own buffer, so `body` may be freed right away.
    const stream = if (body.len > 0)
        win32.SHCreateMemStream(body.ptr, @intCast(@min(body.len, @as(usize, std.math.maxInt(u32)))))
    else
        null;
    defer if (stream) |s| {
        const ist: *win32.IStream = @ptrCast(@alignCast(s));
        _ = ist.vtable.Release(ist);
    };

    trace("CreateWebResourceResponse status={d} body={d}", .{ status, body.len });
    var response: ?*com.ICoreWebView2WebResourceResponse = null;
    if (com.failed(env.vtable.CreateWebResourceResponse(
        env,
        stream,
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
fn completeDeferred(self: *WindowsWebView2Backend, token: u64, item: *const types.QueuedCompletion) void {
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
            item.body.slice(),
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

/// Queues `resp` for the main thread (safe from ANY thread) and wakes the STA message loop.
pub fn completeRequest(
    self: *WindowsWebView2Backend,
    req_id: types.RequestId,
    resp: types.SchemeResponse,
) types.WebviewError!void {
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
        sendBuilt(self, entry.value.args, env, 503, "Service Unavailable", "text/plain", &.{}, &.{}, "request canceled");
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
    var backend: WindowsWebView2Backend = undefined;
    backend.allocator = std.testing.allocator;

    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(std.testing.allocator);
    try headerBlock(&backend, &block, "text/plain", &preflight_pairs, &.{});

    var occurrences: usize = 0;
    var rest: []const u8 = block.items;
    while (std.mem.indexOf(u8, rest, "Access-Control-Allow-Origin:")) |at| {
        occurrences += 1;
        rest = rest[at + 1 ..];
    }
    try std.testing.expectEqual(@as(usize, 1), occurrences);
    try std.testing.expect(std.mem.indexOf(u8, block.items, "Access-Control-Allow-Methods: GET, POST") != null);
}
