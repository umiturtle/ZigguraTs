//! HTTP Request Parsing & Error Response Helpers (`src/bridge/http_util.zig`).
//!
//! Shared internal helpers for `BridgeServer`:
//! - Single-pass, deduplicated header extraction with duplicate `Host` header detection.
//! - Pre-sized `Content-Length` POST body reading (avoiding geometric arena growth) with bounded
//!   fallback for chunked requests.
//! - Standardized fail-closed JSON error responses (`421`, `403`, `404`, `405`, `413`, `400`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const testing = std.testing;

const rpc = @import("zts_rpc");

/// Parsed request headers extracted in a single pass with zero duplicate value copies.
pub const ExtractedHeaders = struct {
    /// `Origin` header value, if present.
    origin: ?[]const u8 = null,
    /// `Host` header value, if present.
    host: ?[]const u8 = null,
    /// Set to `true` if more than one `Host` header was sent (request smuggling indicator).
    duplicate_host: bool = false,
    /// `Cookie` header value, if present.
    cookie: ?[]const u8 = null,
    /// `Tauri-Invoke-Key` or `X-Zts-Invoke-Key` header value, if present.
    invoke_key: ?[]const u8 = null,
    /// `Range` header value, if present.
    range: ?[]const u8 = null,
    /// `Accept-Encoding` header value for pre-compressed asset twins.
    accept_encoding: ?[]const u8 = null,
    /// Every request header (populated only when `collect_all` is true for IPC routes).
    all: []const rpc.HeaderView = &.{},
};

/// Extracts security/routing headers in one pass without duplicating header value slices.
/// When `collect_all` is `false`, non-routing headers are skipped completely.
pub fn extractHeaders(
    scratch: Allocator,
    req: *http.Server.Request,
    collect_all: bool,
) Allocator.Error!ExtractedHeaders {
    var out: ExtractedHeaders = .{};
    var all: std.ArrayList(rpc.HeaderView) = .empty;
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        const is_origin = std.ascii.eqlIgnoreCase(h.name, "origin");
        const is_host = !is_origin and std.ascii.eqlIgnoreCase(h.name, "host");
        const is_cookie = !is_origin and !is_host and std.ascii.eqlIgnoreCase(h.name, "cookie");
        const is_invoke_key = !is_origin and !is_host and !is_cookie and
            (std.ascii.eqlIgnoreCase(h.name, "tauri-invoke-key") or std.ascii.eqlIgnoreCase(h.name, "x-zts-invoke-key"));
        const is_range = !is_origin and !is_host and !is_cookie and !is_invoke_key and
            std.ascii.eqlIgnoreCase(h.name, "range");
        const is_accept_enc = !is_origin and !is_host and !is_cookie and !is_invoke_key and !is_range and
            std.ascii.eqlIgnoreCase(h.name, "accept-encoding");
        const is_special = is_origin or is_host or is_cookie or is_invoke_key or is_range or is_accept_enc;

        if (!collect_all and !is_special) continue;

        const val = try scratch.dupe(u8, h.value);
        if (collect_all) {
            try all.append(scratch, .{
                .name = try scratch.dupe(u8, h.name),
                .value = val,
            });
        }
        if (is_origin) {
            out.origin = val;
        } else if (is_host) {
            if (out.host != null) {
                out.duplicate_host = true;
            } else {
                out.host = val;
            }
        } else if (is_cookie) {
            out.cookie = val;
        } else if (is_invoke_key) {
            out.invoke_key = val;
        } else if (is_range) {
            out.range = val;
        } else if (is_accept_enc) {
            out.accept_encoding = val;
        }
    }
    out.all = all.items;
    return out;
}

/// Reads an IPC POST body into `scratch`.
/// When `content_length` is known, performs a single exact-sized allocation instead of geometric growth.
pub fn readPostBody(
    scratch: Allocator,
    body_reader: *Io.Reader,
    content_length: ?u64,
    max_body_bytes: usize,
) ![]u8 {
    if (content_length) |cl| {
        if (cl == 0) return &.{};
        if (cl > max_body_bytes) return error.StreamTooLong;
        const exact_len: usize = @intCast(cl);
        const buf = try scratch.alloc(u8, exact_len);
        try body_reader.readSliceAll(buf);
        return buf;
    }
    return body_reader.allocRemaining(scratch, .limited(max_body_bytes));
}

/// Sends `421 Misdirected Request` with `Connection: close` and `Cache-Control: no-store`.
pub fn respondMisdirected(req: *http.Server.Request) !void {
    try req.respond("{\"code\":\"MisdirectedHost\"}", .{
        .status = .misdirected_request,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "tauri-response", .value = "error" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// Sends `403 Forbidden` with `Connection: close` and `Cache-Control: no-store`.
pub fn respondForbidden(req: *http.Server.Request) !void {
    try req.respond("{\"code\":\"Forbidden\"}", .{
        .status = .forbidden,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "tauri-response", .value = "error" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// Sends `413 Payload Too Large` with `Connection: close`.
pub fn respondPayloadTooLarge(req: *http.Server.Request) !void {
    try req.respond("{\"code\":\"PayloadTooLarge\"}", .{
        .status = .payload_too_large,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "tauri-response", .value = "error" },
        },
    });
}

/// Sends `405 Method Not Allowed` as JSON with `Connection: close`.
pub fn respondMethodNotAllowed(req: *http.Server.Request) !void {
    try req.respond("{\"code\":\"MethodNotAllowed\"}", .{
        .status = .method_not_allowed,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
    });
}

/// Sends `400 Bad Request` for invalid percent-encoded IPC command names.
pub fn respondBadCommandEncoding(req: *http.Server.Request) !void {
    try req.respond("{\"code\":\"BadCommandEncoding\"}", .{
        .status = .bad_request,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "tauri-response", .value = "error" },
        },
    });
}

/// Sends `404 Not Found` when no RPC handler is attached, closing the connection without draining.
pub fn respondNoRpcHandler(req: *http.Server.Request) !void {
    try req.respond("{\"code\":\"NoRpcHandler\"}", .{
        .status = .not_found,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "tauri-response", .value = "error" },
        },
    });
}

test "readPostBody pre-sizes known Content-Length in a single allocation and enforces max_body_bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const payload = "0123456789abcdef";
    var fixed_reader: Io.Reader = .fixed(payload);
    const body = try readPostBody(arena.allocator(), &fixed_reader, payload.len, 1024);
    try testing.expectEqualStrings(payload, body);

    // Zero Content-Length does zero allocations.
    var empty_reader: Io.Reader = .fixed("");
    const empty = try readPostBody(testing.failing_allocator, &empty_reader, 0, 1024);
    try testing.expectEqual(@as(usize, 0), empty.len);

    // Over-limit Content-Length fails closed with StreamTooLong.
    var over_reader: Io.Reader = .fixed(payload);
    try testing.expectError(error.StreamTooLong, readPostBody(testing.failing_allocator, &over_reader, payload.len, 4));
}
