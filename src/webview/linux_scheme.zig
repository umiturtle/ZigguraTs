//! WebKit URI-scheme registration, asynchronous request bodies, and response streams.

const std = @import("std");
const Allocator = std.mem.Allocator;

const LinuxGtkBackend = @import("linux.zig").LinuxGtkBackend;
const types = @import("types.zig");
const c = @import("gtk_bindings.zig");

/// Read request bodies in bounded chunks without blocking the GTK main thread.
const body_chunk_size: usize = 64 * 1024;
const max_body_bytes: usize = 64 * 1024 * 1024;

/// A scheme handler kept alive for WebKit until its context is released.
pub const SchemeSlot = struct {
    backend: *LinuxGtkBackend,
    handler: types.SchemeHandler,
    scheme_z: [:0]u8,
};

/// In-flight asynchronous reader for a custom-scheme request body.
pub const AsyncBodyReader = struct {
    allocator: Allocator,
    backend: ?*LinuxGtkBackend,
    handler: types.SchemeHandler,
    req_id: types.RequestId,
    win_id: types.WindowId,
    webkit_req: *c.WebKitURISchemeRequest,
    stream: *c.GInputStream,
    cancellable: *c.GCancellable,
    canceled: bool = false,
    buf: std.ArrayList(u8) = .empty,

    /// Removes the reader from `backend.body_readers` (when still attached) and frees its retained GLib objects.
    pub fn destroy(self: *AsyncBodyReader) void {
        const alloc = self.allocator;
        if (self.backend) |backend| {
            for (backend.body_readers.items, 0..) |candidate, idx| {
                if (candidate == self) {
                    _ = backend.body_readers.swapRemove(idx);
                    break;
                }
            }
        }
        c.g_object_unref(@ptrCast(self.cancellable));
        c.g_object_unref(@ptrCast(self.stream));
        self.buf.deinit(alloc);
        alloc.destroy(self);
    }
};

/// Marks and cancels every in-flight body reader owned by `win_id`.
pub fn cancelBodyReadersForWindow(self: *LinuxGtkBackend, win_id: types.WindowId) void {
    for (self.body_readers.items) |r| {
        if (r.win_id.index == win_id.index and r.win_id.generation == win_id.generation) {
            r.canceled = true;
            c.g_cancellable_cancel(r.cancellable);
        }
    }
}

/// Marks and cancels every in-flight body reader on the backend.
pub fn cancelAllBodyReaders(self: *LinuxGtkBackend) void {
    for (self.body_readers.items) |r| {
        r.canceled = true;
        c.g_cancellable_cancel(r.cancellable);
    }
}

const OwnedBodyHolder = struct {
    allocator: Allocator,
    stream_refs: *std.atomic.Value(usize),
    body: types.OwnedBytes,
};

/// Fails a canceled URI-scheme request and releases its retained reference.
pub fn cancelWebKitRequest(req_ptr: *c.WebKitURISchemeRequest) void {
    const quark = c.g_quark_from_static_string("zts-webview-quark");
    const gerr = c.g_error_new_literal(quark, 1, "Request canceled");
    c.webkit_uri_scheme_request_finish_error(req_ptr, gerr);
    c.g_error_free(gerr);
    c.g_object_unref(req_ptr);
}

/// Installs a `WebKitURISchemeHandler` for `scheme`.
pub fn registerScheme(self: *LinuxGtkBackend, scheme: []const u8, handler: types.SchemeHandler) types.WebviewError!void {
    if (scheme.len == 0) return error.InvalidArgument;
    const scheme_z = self.allocator.dupeSentinel(u8, scheme, 0) catch return error.OutOfMemory;
    errdefer self.allocator.free(scheme_z);

    const slot = self.allocator.create(SchemeSlot) catch return error.OutOfMemory;
    slot.* = .{
        .backend = self,
        .handler = handler,
        .scheme_z = scheme_z,
    };
    self.scheme_slots.append(self.allocator, slot) catch {
        self.allocator.destroy(slot);
        return error.OutOfMemory;
    };

    const sec = c.webkit_web_context_get_security_manager(self.web_context);
    c.webkit_security_manager_register_uri_scheme_as_secure(sec, scheme_z.ptr);
    c.webkit_security_manager_register_uri_scheme_as_cors_enabled(sec, scheme_z.ptr);
    c.webkit_web_context_register_uri_scheme(
        self.web_context,
        scheme_z.ptr,
        onUriSchemeRequest,
        slot,
        null,
    );
}

fn findWindowIdByWebView(self: *LinuxGtkBackend, target_wv: ?*c.WebKitWebView) types.WindowId {
    const wv = target_wv orelse return .invalid;
    var it = self.windows.iterator();
    while (it.next()) |slot| {
        if (slot.value_ptr.webview == wv) return slot.handle;
    }
    return .invalid;
}

fn onUriSchemeRequest(webkit_req: *c.WebKitURISchemeRequest, user_data: c.gpointer) callconv(.c) void {
    const slot: *SchemeSlot = @ptrCast(@alignCast(user_data.?));
    const self = slot.backend;

    // Retain `WebKitURISchemeRequest` until `finish_with_response` / `finish_error`!
    _ = c.g_object_ref(webkit_req);

    const win_id = findWindowIdByWebView(self, c.webkit_uri_scheme_request_get_web_view(webkit_req));
    const req_id = self.pending.insert(self.allocator, win_id, webkit_req) catch {
        cancelWebKitRequest(webkit_req);
        return;
    };

    // Check for preflight `OPTIONS` on custom CORS schemes and answer immediately!
    const raw_method_z = c.webkit_uri_scheme_request_get_http_method(webkit_req);
    const method = if (raw_method_z) |m| std.mem.span(m) else "GET";
    if (std.ascii.eqlIgnoreCase(method, "OPTIONS")) {
        self.completeRequest(req_id, .{
            .status_code = 200,
            .content_type = "text/plain",
            .body = .empty,
        }) catch {};
        return;
    }

    if (c.webkit_uri_scheme_request_get_http_body(webkit_req)) |body_stream| {
        const reader = self.allocator.create(AsyncBodyReader) catch {
            if (self.pending.take(req_id)) |e| cancelWebKitRequest(e.payload);
            return;
        };
        const retained_stream: *c.GInputStream = @ptrCast(c.g_object_ref(body_stream));
        const cancellable = c.g_cancellable_new();
        reader.* = .{
            .allocator = self.allocator,
            .backend = self,
            .handler = slot.handler,
            .req_id = req_id,
            .win_id = win_id,
            .webkit_req = webkit_req,
            .stream = retained_stream,
            .cancellable = cancellable,
        };
        self.body_readers.append(self.allocator, reader) catch {
            c.g_object_unref(@ptrCast(cancellable));
            c.g_object_unref(@ptrCast(retained_stream));
            self.allocator.destroy(reader);
            if (self.pending.take(req_id)) |e| cancelWebKitRequest(e.payload);
            return;
        };
        c.g_input_stream_read_bytes_async(
            reader.stream,
            body_chunk_size,
            c.G_PRIORITY_DEFAULT,
            reader.cancellable,
            onBodyChunkRead,
            reader,
        );
        return;
    }

    dispatchSchemeRequestReady(self, slot.handler, req_id, win_id, webkit_req, "");
}

fn onBodyChunkRead(_: c.gpointer, async_res: *c.GAsyncResult, user_data: c.gpointer) callconv(.c) void {
    const reader: *AsyncBodyReader = @ptrCast(@alignCast(user_data.?));

    var gerr: ?*c.GError = null;
    const maybe_gbytes = c.g_input_stream_read_bytes_finish(reader.stream, async_res, &gerr);
    const self = reader.backend orelse {
        if (gerr) |e| c.g_error_free(e);
        if (maybe_gbytes) |gb| c.g_bytes_unref(gb);
        reader.destroy();
        return;
    };
    if (reader.canceled or gerr != null) {
        if (gerr) |e| c.g_error_free(e);
        if (maybe_gbytes) |gb| c.g_bytes_unref(gb);
        if (!self.shutting_down.load(.acquire)) {
            if (self.pending.take(reader.req_id)) |entry| cancelWebKitRequest(entry.payload);
        }
        reader.destroy();
        return;
    }

    if (maybe_gbytes) |gb| {
        defer c.g_bytes_unref(gb);
        var n: usize = 0;
        const ptr = c.g_bytes_get_data(gb, &n);
        if (n > 0 and ptr != null) {
            if (n > max_body_bytes or reader.buf.items.len > max_body_bytes - n) {
                if (self.pending.take(reader.req_id)) |entry| cancelWebKitRequest(entry.payload);
                reader.destroy();
                return;
            }
            reader.buf.appendSlice(self.allocator, ptr.?[0..n]) catch {
                if (self.pending.take(reader.req_id)) |entry| cancelWebKitRequest(entry.payload);
                reader.destroy();
                return;
            };
            // Keep streaming chunks asynchronously until EOF (`n == 0`)!
            c.g_input_stream_read_bytes_async(
                reader.stream,
                body_chunk_size,
                c.G_PRIORITY_DEFAULT,
                reader.cancellable,
                onBodyChunkRead,
                reader,
            );
            return;
        }
    }

    // EOF reached: invoke user `SchemeHandler` with full contiguous payload!
    const handler = reader.handler;
    const req_id = reader.req_id;
    const win_id = reader.win_id;
    const webkit_req = reader.webkit_req;
    dispatchSchemeRequestReady(self, handler, req_id, win_id, webkit_req, reader.buf.items);
    reader.destroy();
}

const HeaderCollector = struct {
    arena: Allocator,
    list: std.ArrayList(types.HeaderPair) = .empty,
};

fn onCollectHeader(name: [*:0]const c.gchar, value: [*:0]const c.gchar, user_data: c.gpointer) callconv(.c) void {
    const col: *HeaderCollector = @ptrCast(@alignCast(user_data.?));
    col.list.append(col.arena, .{
        .name = std.mem.span(name),
        .value = std.mem.span(value),
    }) catch {};
}

fn dispatchSchemeRequestReady(
    self: *LinuxGtkBackend,
    handler: types.SchemeHandler,
    req_id: types.RequestId,
    win_id: types.WindowId,
    webkit_req: *c.WebKitURISchemeRequest,
    body: []const u8,
) void {
    var sfb = types.StackFallbackAllocator(1024).init(self.allocator);
    var hdr_arena = std.heap.ArenaAllocator.init(sfb.allocator());
    defer hdr_arena.deinit();

    var collector: HeaderCollector = .{ .arena = hdr_arena.allocator() };
    if (c.webkit_uri_scheme_request_get_http_headers(webkit_req)) |soup_hdrs| {
        c.soup_message_headers_foreach(soup_hdrs, onCollectHeader, &collector);
    }

    const raw_method = c.webkit_uri_scheme_request_get_http_method(webkit_req);
    handler.call(.{
        .request_id = req_id,
        .window_id = win_id,
        .scheme = std.mem.span(c.webkit_uri_scheme_request_get_scheme(webkit_req)),
        .method = if (raw_method) |m| std.mem.span(m) else "GET",
        .uri = std.mem.span(c.webkit_uri_scheme_request_get_uri(webkit_req)),
        .headers = collector.list.items,
        .body = body,
    });
}

fn finishWebKitRequest(
    self: *LinuxGtkBackend,
    webkit_req: *c.WebKitURISchemeRequest,
    status_code: u16,
    content_type: []const u8,
    extra_headers: anytype,
    body: *types.OwnedBytes,
) void {
    var sfb = types.StackFallbackAllocator(1024).init(self.allocator);
    var scratch_arena = std.heap.ArenaAllocator.init(sfb.allocator());
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const ct_z = scratch.dupeSentinel(u8, content_type, 0) catch {
        body.deinit();
        cancelWebKitRequest(webkit_req);
        return;
    };

    const slice = body.slice();
    const gbytes: *c.GBytes = if (slice.len == 0) blk: {
        body.deinit();
        break :blk c.g_bytes_new_static("", 0);
    } else blk: {
        const holder = self.allocator.create(OwnedBodyHolder) catch {
            body.deinit();
            cancelWebKitRequest(webkit_req);
            return;
        };
        holder.* = .{
            .allocator = self.allocator,
            .stream_refs = self.stream_refs,
            .body = body.move(),
        };
        _ = self.stream_refs.fetchAdd(1, .acq_rel);
        break :blk c.g_bytes_new_with_free_func(slice.ptr, slice.len, onFreeOwnedHolder, holder);
    };

    const mem_stream = c.g_memory_input_stream_new_from_bytes(gbytes);
    c.g_bytes_unref(gbytes);

    const wk_resp = c.webkit_uri_scheme_response_new(mem_stream, @intCast(slice.len));
    c.g_object_unref(mem_stream);

    c.webkit_uri_scheme_response_set_status(wk_resp, status_code, null);
    c.webkit_uri_scheme_response_set_content_type(wk_resp, ct_z.ptr);

    const soup_hdrs = c.soup_message_headers_new(c.SOUP_MESSAGE_HEADERS_RESPONSE);
    c.soup_message_headers_append(soup_hdrs, "Content-Type", ct_z.ptr);
    c.soup_message_headers_append(soup_hdrs, "Access-Control-Allow-Origin", "*");
    c.soup_message_headers_append(soup_hdrs, "Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS");
    c.soup_message_headers_append(soup_hdrs, "Access-Control-Allow-Headers", "*");
    c.soup_message_headers_append(soup_hdrs, "Access-Control-Expose-Headers", "*");
    for (extra_headers) |h| {
        const nz = scratch.dupeSentinel(u8, h.name, 0) catch continue;
        const vz = scratch.dupeSentinel(u8, h.value, 0) catch continue;
        c.soup_message_headers_append(soup_hdrs, nz.ptr, vz.ptr);
    }
    // Verified via `objdump -d` against `libwebkit2gtk-4.1.so.0`:
    // `webkit_uri_scheme_response_set_http_headers` is `[transfer full]` — it moves
    // `soup_hdrs` directly without `soup_message_headers_ref` and unrefs on finalize.
    c.webkit_uri_scheme_response_set_http_headers(wk_resp, soup_hdrs);

    c.webkit_uri_scheme_request_finish_with_response(webkit_req, wk_resp);
    c.g_object_unref(wk_resp);
    c.g_object_unref(webkit_req);
}

/// Answers a pending scheme request (synchronously on the UI thread, or queued from workers).
pub fn completeRequest(self: *LinuxGtkBackend, req_id: types.RequestId, resp: types.SchemeResponse) types.WebviewError!void {
    if (std.Thread.getCurrentId() == self.ui_thread_id and !self.shutting_down.load(.acquire)) {
        var body = resp.body;
        const entry = self.pending.take(req_id) orelse {
            body.deinit();
            return;
        };
        finishWebKitRequest(self, entry.payload, resp.status_code, resp.content_type, resp.extra_headers, &body);
        return;
    }
    self.completions.push(req_id, resp) catch return error.OutOfMemory;
    self.wakeup();
}

fn onFreeOwnedHolder(data: c.gpointer) callconv(.c) void {
    const holder: *OwnedBodyHolder = @ptrCast(@alignCast(data.?));
    const alloc = holder.allocator;
    const refs = holder.stream_refs;
    holder.body.deinit();
    alloc.destroy(holder);
    if (refs.fetchSub(1, .acq_rel) == 1) {
        alloc.destroy(refs);
    }
}

/// Drains queued replies onto the GTK main thread.
pub fn drainCompletions(self: *LinuxGtkBackend) void {
    while (self.completions.tryPop()) |item_val| {
        var item = item_val;

        const entry = self.pending.take(item.request_id) orelse {
            item.deinit(self.allocator);
            continue;
        };
        finishWebKitRequest(
            self,
            entry.payload,
            item.status_code,
            item.content_type,
            item.extra_headers,
            &item.body,
        );
        item.deinit(self.allocator);
    }
}
