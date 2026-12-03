//! WebKit URI-scheme registration, asynchronous request bodies, and response streams.

const std = @import("std");
const Allocator = std.mem.Allocator;

const LinuxGtkBackend = @import("linux.zig").LinuxGtkBackend;
const types = @import("types.zig");
const c = @import("gtk_bindings.zig");

/// Read request bodies in bounded chunks without blocking the GTK main thread.
const body_chunk_size: usize = 64 * 1024;

/// A scheme handler kept alive for WebKit until its context is released.
pub const SchemeSlot = struct {
    backend: *LinuxGtkBackend,
    handler: types.SchemeHandler,
    scheme_z: [:0]u8,
};

const AsyncBodyReader = struct {
    backend: *LinuxGtkBackend,
    handler: types.SchemeHandler,
    req_id: types.RequestId,
    win_id: types.WindowId,
    webkit_req: *c.WebKitURISchemeRequest,
    stream: *c.GInputStream,
    buf: std.ArrayList(u8) = .empty,

    fn destroy(self: *AsyncBodyReader) void {
        const alloc = self.backend.allocator;
        self.buf.deinit(alloc);
        alloc.destroy(self);
    }
};

const OwnedBodyHolder = struct {
    backend: *LinuxGtkBackend,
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
        reader.* = .{
            .backend = self,
            .handler = slot.handler,
            .req_id = req_id,
            .win_id = win_id,
            .webkit_req = webkit_req,
            .stream = body_stream,
        };
        c.g_input_stream_read_bytes_async(
            body_stream,
            body_chunk_size,
            c.G_PRIORITY_DEFAULT,
            null,
            onBodyChunkRead,
            reader,
        );
        return;
    }

    dispatchSchemeRequestReady(self, slot.handler, req_id, win_id, webkit_req, "");
}

fn onBodyChunkRead(_: c.gpointer, async_res: *c.GAsyncResult, user_data: c.gpointer) callconv(.c) void {
    const reader: *AsyncBodyReader = @ptrCast(@alignCast(user_data.?));
    const self = reader.backend;

    var gerr: ?*c.GError = null;
    const maybe_gbytes = c.g_input_stream_read_bytes_finish(reader.stream, async_res, &gerr);
    if (gerr) |e| {
        c.g_error_free(e);
        if (self.pending.take(reader.req_id)) |entry| cancelWebKitRequest(entry.payload);
        reader.destroy();
        return;
    }

    if (maybe_gbytes) |gb| {
        defer c.g_bytes_unref(gb);
        var n: usize = 0;
        const ptr = c.g_bytes_get_data(gb, &n);
        if (n > 0 and ptr != null) {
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
                null,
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
    var hdr_arena = std.heap.ArenaAllocator.init(self.allocator);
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

    // If handler called `completeRequest` synchronously inside `handler.call`, flush immediately!
    drainCompletions(self);
}

/// Answers a pending scheme request (from any thread).
pub fn completeRequest(self: *LinuxGtkBackend, req_id: types.RequestId, resp: types.SchemeResponse) types.WebviewError!void {
    self.completions.push(req_id, resp) catch return error.OutOfMemory;
    self.wakeup();
}

fn onFreeOwnedHolder(data: c.gpointer) callconv(.c) void {
    const holder: *OwnedBodyHolder = @ptrCast(@alignCast(data.?));
    const backend = holder.backend;
    const alloc = backend.allocator;
    holder.body.deinit();
    alloc.destroy(holder);
    _ = backend.active_streams.fetchSub(1, .acq_rel);
}

/// Drains queued replies onto the GTK main thread.
pub fn drainCompletions(self: *LinuxGtkBackend) void {
    while (self.completions.tryPop()) |item_val| {
        var item = item_val;

        const entry = self.pending.take(item.request_id) orelse {
            item.deinit(self.allocator);
            continue;
        };
        const webkit_req = entry.payload;

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const ct_z = scratch.dupeSentinel(u8, item.content_type, 0) catch {
            cancelWebKitRequest(webkit_req);
            item.deinit(self.allocator);
            continue;
        };

        const slice = item.body.slice();
        const gbytes: *c.GBytes = if (slice.len == 0) blk: {
            item.body.deinit();
            break :blk c.g_bytes_new_static("", 0);
        } else blk: {
            const holder = self.allocator.create(OwnedBodyHolder) catch {
                cancelWebKitRequest(webkit_req);
                item.deinit(self.allocator);
                continue;
            };
            holder.* = .{
                .backend = self,
                .body = item.body.move(),
            };
            _ = self.active_streams.fetchAdd(1, .acq_rel);
            break :blk c.g_bytes_new_with_free_func(slice.ptr, slice.len, onFreeOwnedHolder, holder);
        };

        const mem_stream = c.g_memory_input_stream_new_from_bytes(gbytes);
        c.g_bytes_unref(gbytes);

        const wk_resp = c.webkit_uri_scheme_response_new(mem_stream, @intCast(slice.len));
        c.g_object_unref(mem_stream);

        c.webkit_uri_scheme_response_set_status(wk_resp, item.status_code, null);
        c.webkit_uri_scheme_response_set_content_type(wk_resp, ct_z.ptr);

        const soup_hdrs = c.soup_message_headers_new(c.SOUP_MESSAGE_HEADERS_RESPONSE);
        c.soup_message_headers_append(soup_hdrs, "Content-Type", ct_z.ptr);
        c.soup_message_headers_append(soup_hdrs, "Access-Control-Allow-Origin", "*");
        c.soup_message_headers_append(soup_hdrs, "Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS");
        c.soup_message_headers_append(soup_hdrs, "Access-Control-Allow-Headers", "*");
        c.soup_message_headers_append(soup_hdrs, "Access-Control-Expose-Headers", "*");
        for (item.extra_headers) |h| {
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

        item.deinit(self.allocator);
    }
}
