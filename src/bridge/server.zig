//! Embedded HTTP/1.1 + RPC + SSE Bridge Server (`src/bridge/server.zig`).
//!
//! Pure Zig (`std.Io.net` + `std.http.Server`, `link_libc = false`) live transport that serves:
//! - `GET` / `HEAD` `/*` -> Static/dynamic assets via `zts_web.Assets` with automatic `<head>`
//!   bootstrap `<script>` injection, `HttpOnly; SameSite=Strict` session cookie issuance, SPA
//!   fallback, and full RFC 9110 `206 Partial Content` / `416` media byte-range streaming.
//! - `POST /__zts_ipc__/<cmd>` -> Triple-verified (`Origin` + `Cookie` + `Tauri-Invoke-Key`)
//!   RPC dispatch into `zts_rpc.Handler` (JSON & raw `application/octet-stream`, `Tauri-Response: ok|error`).
//! - `GET /__zts_events__` -> Authenticated real-time Server-Sent Events (`emit`, `eval`, `window`, custom).
//!
//! Depends ONLY on `zts_foundation`, `zts_web`, and `zts_rpc` — zero OS GUI / WebView dependencies,
//! so external engines and streaming/overlay tools can link `zts_bridge` standalone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const testing = std.testing;

const foundation = @import("zts_foundation");
const web = @import("zts_web");
const rpc = @import("zts_rpc");

const auth = @import("auth.zig");
const js_init = @import("js_init.zig");
const sse = @import("sse.zig");

/// Path prefix of the RPC endpoint (`POST /__zts_ipc__/<command>`). A distinct prefix means the
/// router can never shadow a real asset.
pub const ipc_prefix = "/__zts_ipc__/";
/// Path of the Server-Sent-Events stream (`GET /__zts_events__`) that carries `emit()` traffic from
/// the Zig side to the browser.
pub const sse_path = "/__zts_events__";

/// `BridgeServer` settings. `port = 0` asks the OS for a free port, which is what tests use to avoid
/// collisions; the preview server binds `0.0.0.0` so a container can publish it.
pub const Config = struct {
    /// Bind IP literal (`"127.0.0.1"` for local desktop/tests; `"0.0.0.0"` for container/cloud previews).
    host: []const u8 = "127.0.0.1",
    /// TCP port (`0` selects an OS-assigned ephemeral port queryable via `server.port()`).
    port: u16 = 0,
    /// Embedded / filesystem Web asset table (`206` Range + SPA routing).
    assets: web.Assets = .{},
    /// Optional type-erased RPC command router (`zts_rpc.Schema(...).bind(...).handler()`).
    rpc_handler: ?rpc.Handler = null,
    /// Cross-origin protection policy (defaults to `.same_host`).
    origin_policy: auth.OriginPolicy = .same_host,
    /// Maximum accepted request payload size in bytes (default: 16 MiB).
    max_body_bytes: usize = 16 * 1024 * 1024,
    /// Optional domain-specific environment pointer injected into every `rpc.Ctx` (`Ctx.withEnv`).
    env_ptr: ?*anyopaque = null,
    /// Type id of `env_ptr`, so `rpc.Ctx` can hand back the right pointer type.
    env_type_id: usize = 0,

    /// Returns a copy of `Config` that injects `ptr` (`*T`) into every `rpc.Ctx`.
    pub fn withEnv(self: Config, ptr: anytype) Config {
        var dummy = rpc.Ctx{ .io = undefined, .scratch = undefined };
        dummy = dummy.withEnv(ptr);
        var copy = self;
        copy.env_ptr = dummy.env_ptr;
        copy.env_type_id = dummy.env_type_id;
        return copy;
    }
};

const ExtractedHeaders = struct {
    origin: ?[]const u8 = null,
    host: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    invoke_key: ?[]const u8 = null,
    range: ?[]const u8 = null,
    /// `Accept-Encoding` for pre-compressed asset twins (P0-4).
    accept_encoding: ?[]const u8 = null,
    /// Every request header (scratch-owned copies) for `rpc.Ctx.raw_headers`.
    all: []const rpc.HeaderView = &.{},
};

/// The Live Preview server: static assets + `206` range + `ipc://` RPC + SSE, all in pure Zig with no
/// libc. Runs the same command handlers as the desktop app, so `zig build preview` exercises the real
/// code path.
pub const BridgeServer = struct {
    /// Allocator that owns the server, its hub and the bootstrap script.
    allocator: Allocator,
    /// IO reactor every socket and thread coordination goes through.
    io: Io,
    /// The settings the server was started with.
    config: Config,
    /// Session + invoke tokens and the origin policy.
    security: auth.SecurityState,
    /// The `<script>` injected into served HTML; carries the invoke key.
    bootstrap_html: []u8,
    /// Fan-out of SSE messages to every connected page.
    sse_hub: sse.SseHub,
    /// Guards `active_workers`, `active_conns` and `stopping`.
    conn_mu: Io.Mutex = .init,
    /// Signalled when a connection worker exits, so `stop()` can wait.
    conn_done: Io.Condition = .init,
    /// Connection threads still running.
    active_workers: usize = 0,
    /// Open sockets, kept alive until shutdown so `stop()` can close them.
    active_conns: foundation.HandlePool(Io.net.Stream, .bridge_conn) = .empty,
    /// The listening socket.
    net_server: Io.net.Server,
    /// The port actually bound (`config.port` may have been 0).
    bound_port: u16,
    /// Whether the listener is an IPv6 socket (`::1`, `::`); picks the wake-up address and the
    /// `baseUrl()` spelling.
    bound_ip6: bool = false,
    /// Set by `stop()`; connection threads poll it.
    stopping: std.atomic.Value(bool) = .init(false),
    /// Whether the accept thread and every worker have finished.
    stopped: bool = false,
    /// The dedicated thread that accepts connections.
    accept_thread: std.Thread = undefined,

    /// Allocates, binds, and starts the dedicated accept OS thread immediately.
    /// Spawns lightweight OS threads per connection so long-lived SSE streams (`EventSource`)
    /// and HTTP/1.1 Keep-Alive pools NEVER starve low-core (`2 vCPU`) `std.Io.Threaded` pools!
    pub fn start(allocator: Allocator, io: Io, config: Config) !*BridgeServer {
        const bind_addr = try Io.net.IpAddress.parse(config.host, config.port);
        var net_srv = try bind_addr.listen(io, .{
            .reuse_address = config.port != 0,
            .mode = .stream,
            .protocol = .tcp,
        });
        errdefer net_srv.deinit(io);

        const actual_port = net_srv.socket.address.getPort();
        const security = auth.SecurityState.initRandom(io, config.origin_policy);
        const bootstrap_html = try js_init.allocBootstrapScript(allocator, &security.invoke_key);
        errdefer allocator.free(bootstrap_html);

        const self = try allocator.create(BridgeServer);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .security = security,
            .bootstrap_html = bootstrap_html,
            .sse_hub = sse.SseHub.init(allocator),
            .net_server = net_srv,
            .bound_port = actual_port,
            .bound_ip6 = net_srv.socket.address == .ip6,
        };

        self.accept_thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, acceptLoop, .{self});
        return self;
    }

    /// Gracefully wakes the accept thread + all active HTTP Keep-Alive & SSE streams, joins all
    /// worker threads deterministically, and releases all server memory and file descriptors.
    pub fn stopAndDeinit(self: *BridgeServer) void {
        const io = self.io;
        if (!self.stopped) {
            self.stopped = true;
            self.stopping.store(true, .release);

            // 1. Unblock all active SSE client writers AND Keep-Alive readers immediately.
            self.sse_hub.closeAll(io);
            {
                self.conn_mu.lockUncancelable(io);
                defer self.conn_mu.unlock(io);
                var it = self.active_conns.iterator();
                while (it.next()) |slot| {
                    slot.value_ptr.*.shutdown(io, .both) catch {};
                }
            }

            // 2. Wake blocking `accept()` reliably across Linux, macOS, AND Windows Winsock2
            //    via a fast loopback poke and join `accept_thread` BEFORE closing the listener
            //    handle (preventing Windows AFD `NTSTATUS=0xc0000008 INVALID_HANDLE` noise).
            //    The poke uses the listener's own family: an IPv6-only socket never sees `127.0.0.1`.
            const wake_addr = wakeAddress(self.bound_ip6, self.bound_port);
            if (wake_addr.connect(io, .{ .mode = .stream })) |wake_stream| {
                wake_stream.close(io);
                self.accept_thread.join();
                self.net_server.socket.close(io);
            } else |_| {
                self.net_server.socket.close(io);
                self.accept_thread.join();
            }
        }

        self.active_conns.deinit(self.allocator);
        self.sse_hub.deinit();
        self.allocator.free(self.bootstrap_html);
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    /// The TCP port the server is listening on.
    pub inline fn port(self: *const BridgeServer) u16 {
        return self.bound_port;
    }

    /// Attaches or updates the RPC handler after server creation.
    pub fn setRpcHandler(self: *BridgeServer, handler: rpc.Handler) void {
        self.config.rpc_handler = handler;
    }

    /// Attaches a typed environment pointer (`*T`) injected into every incoming `rpc.Ctx`.
    pub fn setEnv(self: *BridgeServer, ptr: anytype) void {
        self.config = self.config.withEnv(ptr);
    }

    /// `http://127.0.0.1:<port>` (IPv4 listener) or `http://[::1]:<port>` (IPv6 listener)
    /// formatted into `buf`.
    pub fn baseUrl(self: *const BridgeServer, buf: *[64]u8) []const u8 {
        return formatBaseUrl(buf, self.bound_ip6, self.bound_port);
    }

    /// The loopback base URL for a listener of the given family; IPv6 literals are bracketed.
    pub fn formatBaseUrl(buf: *[64]u8, ip6: bool, bound_port: u16) []const u8 {
        if (ip6) return std.fmt.bufPrint(buf, "http://[::1]:{d}", .{bound_port}) catch unreachable;
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{bound_port}) catch unreachable;
    }

    /// The loopback address that reaches a listener of the given family (used to wake `accept()`).
    pub fn wakeAddress(ip6: bool, bound_port: u16) Io.net.IpAddress {
        return if (ip6) .{ .ip6 = .loopback(bound_port) } else .{ .ip4 = .loopback(bound_port) };
    }

    /// What the accept loop does after a failed `accept()`.
    pub const AcceptAction = enum {
        /// A single connection failed (peer reset, firewall, protocol hiccup): accept the next.
        retry,
        /// Resource exhaustion (fd quota, buffers): back off briefly, then accept again.
        backoff,
        /// The listener itself is gone or the thread was cancelled: stop the loop.
        stop,
    };

    /// Classifies an `accept()` error so a transient failure never kills the accept loop.
    pub fn acceptAction(err: Io.net.Server.AcceptError) AcceptAction {
        return switch (err) {
            error.ConnectionAborted, error.ProtocolFailure, error.BlockedByFirewall, error.WouldBlock => .retry,
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => .backoff,
            error.SocketNotListening, error.NetworkDown, error.Unexpected, error.Canceled => .stop,
        };
    }

    /// The token the browser session cookie must carry.
    pub inline fn sessionToken(self: *const BridgeServer) *const [auth.token_hex_len]u8 {
        return &self.security.session_token;
    }

    /// The `__ZTS_INVOKE_KEY__` value the bootstrap script and IPC both use.
    pub inline fn invokeKey(self: *const BridgeServer) *const [auth.token_hex_len]u8 {
        return &self.security.invoke_key;
    }

    /// Publishes a Tauri event to every connected page; returns how many got it.
    pub fn emitEvent(self: *BridgeServer, event_name: []const u8, json_payload: []const u8) Allocator.Error!usize {
        return self.sse_hub.publishEmit(self.io, event_name, json_payload);
    }

    /// Publishes an eval request to every connected page.
    pub fn evalJs(self: *BridgeServer, js_source: []const u8) Allocator.Error!usize {
        return self.sse_hub.publishEval(self.io, js_source);
    }

    /// Tells the pages that the window title changed.
    pub fn broadcastWindowTitle(self: *BridgeServer, title: []const u8) Allocator.Error!usize {
        return self.sse_hub.publishWindowTitle(self.io, title);
    }

    /// Sends one raw SSE frame (`event_type` + `data`).
    pub fn broadcastRawSse(self: *BridgeServer, event_type: []const u8, data: []const u8) Allocator.Error!usize {
        return self.sse_hub.publishRaw(self.io, event_type, data);
    }

    fn acceptLoop(self: *BridgeServer) void {
        defer {
            self.conn_mu.lockUncancelable(self.io);
            while (self.active_workers > 0) {
                self.conn_done.waitUncancelable(self.io, &self.conn_mu);
            }
            self.conn_mu.unlock(self.io);
        }

        while (!self.stopping.load(.acquire)) {
            const stream = self.net_server.accept(self.io) catch |err| switch (acceptAction(err)) {
                .retry => continue,
                .backoff => {
                    self.io.sleep(.fromMilliseconds(50), .awake) catch break;
                    continue;
                },
                .stop => break,
            };

            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }

            self.conn_mu.lockUncancelable(self.io);
            const conn_id = self.active_conns.acquire(self.allocator, stream) catch {
                self.conn_mu.unlock(self.io);
                stream.close(self.io);
                continue;
            };
            self.active_workers += 1;
            self.conn_mu.unlock(self.io);

            if (std.Thread.spawn(.{ .stack_size = 512 * 1024 }, handleConnection, .{ self, stream, conn_id })) |t| {
                t.detach();
            } else |_| {
                self.conn_mu.lockUncancelable(self.io);
                _ = self.active_conns.release(conn_id) catch {};
                self.active_workers -= 1;
                if (self.active_workers == 0) self.conn_done.broadcast(self.io);
                self.conn_mu.unlock(self.io);
                stream.close(self.io);
            }
        }
    }

    fn handleConnection(
        self: *BridgeServer,
        stream: Io.net.Stream,
        conn_id: foundation.Handle(.bridge_conn),
    ) void {
        defer {
            {
                self.conn_mu.lockUncancelable(self.io);
                defer self.conn_mu.unlock(self.io);
                _ = self.active_conns.release(conn_id) catch {};
            }
            stream.close(self.io);
            {
                self.conn_mu.lockUncancelable(self.io);
                defer self.conn_mu.unlock(self.io);
                self.active_workers -= 1;
                if (self.active_workers == 0) self.conn_done.broadcast(self.io);
            }
        }

        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var net_reader = stream.reader(self.io, &read_buf);
        var net_writer = stream.writer(self.io, &write_buf);
        var http_server = http.Server.init(&net_reader.interface, &net_writer.interface);

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();

        while (!self.stopping.load(.acquire)) {
            _ = scratch_arena.reset(.retain_capacity);
            const scratch = scratch_arena.allocator();

            var req = http_server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                else => return,
            };

            // Copy request metadata BEFORE reading body (`readerExpectContinue` invalidates `req.head` strings!).
            const method = req.head.method;
            const content_length = req.head.content_length;
            const req_keep_alive = req.head.keep_alive;
            const target = scratch.dupe(u8, req.head.target) catch return;
            const hdrs = extractHeaders(scratch, &req) catch return;

            const keep_alive = self.routeRequest(stream, &req, scratch, method, content_length, target, hdrs) catch return;
            if (!keep_alive or !req_keep_alive) return;
        }
    }

    fn extractHeaders(scratch: Allocator, req: *http.Server.Request) Allocator.Error!ExtractedHeaders {
        var out: ExtractedHeaders = .{};
        var all: std.ArrayList(rpc.HeaderView) = .empty;
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            try all.append(scratch, .{
                .name = try scratch.dupe(u8, h.name),
                .value = try scratch.dupe(u8, h.value),
            });
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
                out.origin = try scratch.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "host")) {
                out.host = try scratch.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "cookie")) {
                out.cookie = try scratch.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "tauri-invoke-key") or std.ascii.eqlIgnoreCase(h.name, "x-zts-invoke-key")) {
                out.invoke_key = try scratch.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "range")) {
                out.range = try scratch.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) {
                out.accept_encoding = try scratch.dupe(u8, h.value);
            }
        }
        out.all = all.items;
        return out;
    }

    fn routeRequest(
        self: *BridgeServer,
        stream: Io.net.Stream,
        req: *http.Server.Request,
        scratch: Allocator,
        method: http.Method,
        content_length: ?u64,
        raw_target: []const u8,
        hdrs: ExtractedHeaders,
    ) !bool {
        const path_only = if (std.mem.indexOfScalar(u8, raw_target, '?')) |q| raw_target[0..q] else raw_target;

        // 1. Real-time Server-Sent Events stream (`GET /__zts_events__`)
        if (std.mem.eql(u8, path_only, sse_path)) {
            if (method != .GET) {
                try req.respond("{\"code\":\"MethodNotAllowed\"}", .{
                    .status = .method_not_allowed,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
                return false;
            }
            if (!self.security.verifySseRequest(raw_target, hdrs.origin, hdrs.host, hdrs.cookie, hdrs.invoke_key)) {
                try respondForbidden(req);
                return false;
            }
            try self.serveSseStream(stream, req);
            return false;
        }

        // 2. Authenticated RPC Command Endpoint (`POST /__zts_ipc__/<cmd>`)
        if (std.mem.startsWith(u8, path_only, ipc_prefix)) {
            if (method != .POST) {
                try req.respond("{\"code\":\"MethodNotAllowed\"}", .{
                    .status = .method_not_allowed,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                });
                return false;
            }

            // Triple CSRF defense BEFORE allocating/reading a single byte of request body!
            if (!self.security.verifyIpcRequest(hdrs.origin, hdrs.host, hdrs.cookie, hdrs.invoke_key)) {
                try respondForbidden(req);
                return false;
            }

            if (content_length) |cl| {
                if (cl > self.config.max_body_bytes) {
                    try req.respond("{\"code\":\"PayloadTooLarge\"}", .{
                        .status = .payload_too_large,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json" },
                            .{ .name = "tauri-response", .value = "error" },
                        },
                    });
                    return false;
                }
            }

            const encoded_cmd = path_only[ipc_prefix.len..];
            var cmd_buf: [512]u8 = undefined;
            const cmd_name = auth.percentDecodeSegment(&cmd_buf, encoded_cmd) catch {
                try req.respond("{\"code\":\"BadCommandEncoding\"}", .{
                    .status = .bad_request,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                        .{ .name = "tauri-response", .value = "error" },
                    },
                });
                return false;
            };

            const handler = self.config.rpc_handler orelse {
                try req.respond("{\"code\":\"NoRpcHandler\"}", .{
                    .status = .not_found,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                        .{ .name = "tauri-response", .value = "error" },
                    },
                });
                return false;
            };

            var body_read_buf: [4096]u8 = undefined;
            const body_reader = try req.readerExpectContinue(&body_read_buf);
            const body_bytes = body_reader.allocRemaining(scratch, .limited(self.config.max_body_bytes)) catch |err| switch (err) {
                error.StreamTooLong => {
                    try req.respond("{\"code\":\"PayloadTooLarge\"}", .{
                        .status = .payload_too_large,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json" },
                            .{ .name = "tauri-response", .value = "error" },
                        },
                    });
                    return false;
                },
                else => return err,
            };

            var rpc_ctx = rpc.Ctx{
                .io = self.io,
                .scratch = scratch,
                .origin = hdrs.origin orelse "",
                .raw_body = body_bytes,
                .raw_headers = hdrs.all,
                .env_ptr = self.config.env_ptr,
                .env_type_id = self.config.env_type_id,
            };

            var rpc_resp = handler.dispatch(self.allocator, &rpc_ctx, cmd_name, body_bytes);
            defer rpc_resp.deinit();

            const tauri_status_hdr = if (rpc_resp.status == .ok) "ok" else "error";
            const http_status: http.Status = @fromBackingInt(@intCast(rpc_resp.http_code));

            try req.respond(rpc_resp.body.slice(), .{
                .status = http_status,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = rpc_resp.content_type },
                    .{ .name = "tauri-response", .value = tauri_status_hdr },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
            return true;
        }

        // 3. Static / Embedded / Fallback Web Assets + `206` Media Streaming (`GET` / `HEAD`)
        if (method != .GET and method != .HEAD) {
            try req.respond("Method Not Allowed", .{
                .status = .method_not_allowed,
                .keep_alive = false,
            });
            return false;
        }

        var asset_resp = try self.config.assets.resolve(self.allocator, path_only, .{
            .range_header = hdrs.range,
            .spa_fallback = true,
            .html_head_injection = self.bootstrap_html,
            .accept_encoding = hdrs.accept_encoding,
        });
        defer asset_resp.deinit();

        var hdr_list: [7]http.Header = undefined;
        var hdr_count: usize = 0;

        hdr_list[hdr_count] = .{ .name = "content-type", .value = asset_resp.mime_type };
        hdr_count += 1;
        hdr_list[hdr_count] = .{ .name = "accept-ranges", .value = "bytes" };
        hdr_count += 1;

        var cookie_buf: [160]u8 = undefined;
        if (!self.security.hasValidSessionCookie(hdrs.cookie)) {
            hdr_list[hdr_count] = .{
                .name = "set-cookie",
                .value = self.security.setCookieHeaderValue(&cookie_buf),
            };
            hdr_count += 1;
        }

        var range_buf: [64]u8 = undefined;
        if (asset_resp.contentRangeHeader(&range_buf)) |cr_val| {
            hdr_list[hdr_count] = .{ .name = "content-range", .value = cr_val };
            hdr_count += 1;
        }
        if (asset_resp.content_encoding) |encoding| {
            hdr_list[hdr_count] = .{ .name = "content-encoding", .value = encoding };
            hdr_count += 1;
        }
        if (asset_resp.vary_accept_encoding) {
            hdr_list[hdr_count] = .{ .name = "vary", .value = "Accept-Encoding" };
            hdr_count += 1;
        }

        const status_enum: http.Status = @fromBackingInt(@intCast(@backingInt(asset_resp.status)));
        try req.respond(asset_resp.body.slice(), .{
            .status = status_enum,
            .extra_headers = hdr_list[0..hdr_count],
        });
        return true;
    }

    fn serveSseStream(self: *BridgeServer, stream: Io.net.Stream, req: *http.Server.Request) !void {
        const sub = self.sse_hub.subscribe(self.io, stream) catch return;
        defer self.sse_hub.unsubscribe(self.io, sub.id);

        var sse_buf: [1024]u8 = undefined;
        var bw = try req.respondStreaming(&sse_buf, .{
            .respond_options = .{
                .status = .ok,
                .keep_alive = false,
                .transfer_encoding = .none,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/event-stream; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-cache, no-store" },
                    .{ .name = "x-accel-buffering", .value = "no" },
                },
            },
        });

        try bw.writer.writeAll(": connected\n\n");
        try bw.writer.flush();
        try bw.flush();

        while (sub.entry.queue.waitPop(self.io) catch null) |frame| {
            defer self.allocator.free(frame);
            bw.writer.writeAll(frame) catch break;
            bw.writer.flush() catch break;
            bw.flush() catch break;
        }
    }

    fn respondForbidden(req: *http.Server.Request) !void {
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
};

// ============================================================================
// End-to-End Integration Test Suite (Live TCP Ephemeral Port + Node `fetch` + SSE + CSRF)
// ============================================================================

test "BridgeServer.formatBaseUrl brackets IPv6 and keeps IPv4 plain" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", BridgeServer.formatBaseUrl(&buf, false, 8080));
    try std.testing.expectEqualStrings("http://[::1]:8080", BridgeServer.formatBaseUrl(&buf, true, 8080));
    try std.testing.expectEqualStrings("http://[::1]:65535", BridgeServer.formatBaseUrl(&buf, true, 65535));
}

test "BridgeServer.wakeAddress follows the bound address family" {
    const v4 = BridgeServer.wakeAddress(false, 1234);
    try std.testing.expect(v4 == .ip4);
    try std.testing.expectEqual(@as(u16, 1234), v4.getPort());
    const v6 = BridgeServer.wakeAddress(true, 4321);
    try std.testing.expect(v6 == .ip6);
    try std.testing.expectEqual(@as(u16, 4321), v6.getPort());
}

test "BridgeServer.acceptAction keeps the loop alive on transient errors" {
    try std.testing.expectEqual(BridgeServer.AcceptAction.retry, BridgeServer.acceptAction(error.ConnectionAborted));
    try std.testing.expectEqual(BridgeServer.AcceptAction.retry, BridgeServer.acceptAction(error.ProtocolFailure));
    try std.testing.expectEqual(BridgeServer.AcceptAction.retry, BridgeServer.acceptAction(error.BlockedByFirewall));
    try std.testing.expectEqual(BridgeServer.AcceptAction.backoff, BridgeServer.acceptAction(error.SystemFdQuotaExceeded));
    try std.testing.expectEqual(BridgeServer.AcceptAction.stop, BridgeServer.acceptAction(error.SocketNotListening));
    try std.testing.expectEqual(BridgeServer.AcceptAction.stop, BridgeServer.acceptAction(error.Canceled));
}

test "BridgeServer on an IPv6 loopback listener reports [::1] and shuts down" {
    const srv = BridgeServer.start(std.testing.allocator, std.testing.io, .{ .host = "::1", .port = 0 }) catch |err| switch (err) {
        // Hosts without IPv6 (some CI containers) cannot bind `::1`; nothing to test there.
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => return err,
    };
    var buf: [64]u8 = undefined;
    const url = srv.baseUrl(&buf);
    try std.testing.expect(std.mem.startsWith(u8, url, "http://[::1]:"));
    // Must return promptly: the wake poke has to reach an IPv6-only listener.
    srv.stopAndDeinit();
}

test "BridgeServer E2E on port 0: HTML bootstrap injection, 206 media seeking, JSON/Binary RPC, live SSE & 6 CSRF attacks -> 403" {
    const AppState = struct {
        total: i53 = 100,
    };

    const BridgeRef = struct {
        srv: ?*BridgeServer = null,
    };

    const AppCmds = struct {
        pub fn add_amount(state: *AppState, args: struct { delta: i53 }) error{NegativeDelta}!i53 {
            if (args.delta < 0) return error.NegativeDelta;
            state.total += args.delta;
            return state.total;
        }
    };

    const BlobPlugin = struct {
        pub const rpc_prefix = "blob:";

        pub fn png_magic() rpc.Bytes {
            return .init("\x89PNG\r\n\x1a\n");
        }
    };

    const WindowPlugin = struct {
        pub const rpc_prefix = "plugin:window|";

        pub fn set_title(ctx: *rpc.Ctx, args: struct { title: []const u8 }) !void {
            const ref = try ctx.requireEnv(BridgeRef);
            if (ref.srv) |srv| {
                _ = try srv.broadcastWindowTitle(args.title);
                _ = try srv.emitEvent("title:updated", "{\"ok\":true}");
                _ = try srv.evalJs("globalThis.__ranEval = 1;");
            }
        }
    };

    const TestRpc = rpc.Schema(.{
        .app = .{ .State = AppState, .Cmds = AppCmds },
        .blob = BlobPlugin,
        .window = WindowPlugin,
    });

    var state = AppState{};
    var ref = BridgeRef{};
    var router = TestRpc.bind(.{ .app = &state });

    const static_entries: []const web.StaticAsset = &.{
        .{
            .path = "/index.html",
            .bytes = "<!doctype html><html><head><title>Z-Ts Bridge</title></head><body><h1>Hello</h1></body></html>",
        },
        .{
            .path = "/media/sample.mp4",
            .bytes = "AAAA_VIDEO_PAYLOAD_0123456789_ZZZZ",
        },
    };

    const srv = try BridgeServer.start(
        testing.allocator,
        testing.io,
        (Config{
            .host = "127.0.0.1",
            .port = 0, // Ephemeral OS port!
            .assets = .{ .entries = static_entries },
            .rpc_handler = router.handler(),
        }).withEnv(&ref),
    );
    defer srv.stopAndDeinit();
    ref.srv = srv;

    try testing.expect(srv.port() > 0);

    var url_buf: [64]u8 = undefined;
    const base_url = srv.baseUrl(&url_buf);

    // Run real Node.js `v22` client executing real HTTP/1.1 `fetch`, `ReadableStream` SSE, and CSRF attack vectors!
    const res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "node", "tests/bridge/verify_bridge_e2e.ts", base_url },
    });
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("\n=== Bridge E2E FAILED ===\nstdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
        return error.BridgeE2eFailed;
    }

    try testing.expectEqual(@as(i53, 150), state.total);
}

test "P1 regression: NoRpcHandler 404 sets connection: close and closes socket without draining POST body" {
    const srv = try BridgeServer.start(
        testing.allocator,
        testing.io,
        .{
            .host = "127.0.0.1",
            .port = 0,
            .rpc_handler = null,
        },
    );
    defer srv.stopAndDeinit();

    const port = srv.port();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(testing.io);

    const post_body = "{\"a\":1234}";
    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(testing.io, &write_buf);
    try writer.interface.print(
        "POST /__zts_ipc__/ping HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Origin: http://127.0.0.1:{d}\r\n" ++
            "Cookie: {s}={s}\r\n" ++
            "Tauri-Invoke-Key: {s}\r\n" ++
            "Connection: keep-alive\r\n" ++
            "Content-Length: {d}\r\n\r\n{s}",
        .{
            port,
            port,
            auth.cookie_name,
            &srv.security.session_token,
            &srv.security.invoke_key,
            post_body.len,
            post_body,
        },
    );
    try writer.interface.flush();

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(testing.io, &read_buf);
    var resp: std.Io.Writer.Allocating = .init(testing.allocator);
    defer resp.deinit();
    // Server MUST close the socket (EOF) after the 404 instead of keeping alive and trying to
    // parse the undrained POST body as a second HTTP request!
    _ = try reader.interface.streamRemaining(&resp.writer);

    const raw = resp.written();
    try testing.expect(std.mem.indexOf(u8, raw, "404 Not Found") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "{\"code\":\"NoRpcHandler\"}") != null);
    try testing.expect(
        std.mem.indexOf(u8, raw, "connection: close") != null or
            std.mem.indexOf(u8, raw, "Connection: close") != null,
    );
}

test "M6-17: ipc POST exposes raw body and case-insensitive headers on rpc.Ctx" {
    const RawCmds = struct {
        pub fn echo_raw(ctx: *rpc.Ctx) error{MissingHeader}![]const u8 {
            const trace = ctx.header("x-trace-id") orelse return error.MissingHeader;
            const ctype = ctx.header("CONTENT-TYPE") orelse return error.MissingHeader;
            return std.fmt.allocPrint(ctx.scratch, "{s}|{s}|{s}", .{ trace, ctype, ctx.raw_body.? }) catch
                return error.MissingHeader;
        }
    };
    const S = rpc.Schema(.{ .root = RawCmds });
    var router = S.bind(.{});

    const srv = try BridgeServer.start(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 0,
        .rpc_handler = router.handler(),
    });
    defer srv.stopAndDeinit();

    const port = srv.port();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(testing.io);

    const post_body = "raw-bytes-123";
    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(testing.io, &write_buf);
    try writer.interface.print(
        "POST /__zts_ipc__/echo_raw HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Origin: http://127.0.0.1:{d}\r\n" ++
            "Cookie: {s}={s}\r\n" ++
            "Tauri-Invoke-Key: {s}\r\n" ++
            "Connection: close\r\n" ++
            "Content-Type: application/octet-stream\r\n" ++
            "X-Trace-Id: trace-7\r\n" ++
            "Content-Length: {d}\r\n\r\n{s}",
        .{
            port,
            port,
            auth.cookie_name,
            &srv.security.session_token,
            &srv.security.invoke_key,
            post_body.len,
            post_body,
        },
    );
    try writer.interface.flush();

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(testing.io, &read_buf);
    var resp: std.Io.Writer.Allocating = .init(testing.allocator);
    defer resp.deinit();
    _ = try reader.interface.streamRemaining(&resp.writer);

    const raw = resp.written();
    const expected = "\"trace-7|application/octet-stream|raw-bytes-123\"";
    try testing.expect(std.mem.indexOf(u8, raw, "200 OK") != null);
    try testing.expect(std.mem.indexOf(u8, raw, expected) != null);
}
