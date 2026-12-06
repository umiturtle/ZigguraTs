//! Embedded HTTP/1.1 + RPC + SSE Bridge Server (`src/bridge/server.zig`).
//!
//! Pure Zig (`std.Io.net` + `std.http.Server`, `link_libc = false`) live transport that serves:
//! - `GET` / `HEAD` `/*` -> Static/dynamic assets via `zts_web.Assets` with automatic `<head>`
//!   bootstrap `<script>` injection (`HEAD` omits body while preserving exact `Content-Length`),
//!   `HttpOnly; SameSite=Strict` session cookie issuance, SPA fallback, and full RFC 9110
//!   `206 Partial Content` / `416` byte ranges.
//! - `POST /__zts_ipc__/<cmd>` -> Multi-layer verified (`Host` + `Origin` + `Cookie` +
//!   `Tauri-Invoke-Key`) RPC dispatch into `zts_rpc.Handler` (JSON & raw `application/octet-stream`).
//! - `GET /__zts_events__` -> Authenticated real-time Server-Sent Events (`emit`, `eval`, `window`, custom).
//!
//! Every route validates the HTTP `Host` header against an explicit trusted host set before serving
//! HTML or issuing cookies, enforces connection concurrency caps and socket read/idle deadlines,
//! bounds Keep-Alive arena retention, and synchronizes dynamic RPC handler / environment updates.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;

const foundation = @import("zts_foundation");
const web = @import("zts_web");
const rpc = @import("zts_rpc");

const auth = @import("auth.zig");
const http_util = @import("http_util.zig");
const js_init = @import("js_init.zig");
const sse = @import("sse.zig");
const timeout_reader = @import("timeout_reader.zig");

const ExtractedHeaders = http_util.ExtractedHeaders;
const TimeoutStreamReader = timeout_reader.TimeoutStreamReader;
const has_windows_watchdog = builtin.os.tag == .windows;

/// Path prefix of the RPC endpoint (`POST /__zts_ipc__/<command>`). A distinct prefix means the
/// router can never shadow a real asset.
pub const ipc_prefix = "/__zts_ipc__/";
/// Path of the Server-Sent-Events stream (`GET /__zts_events__`) that carries `emit()` traffic from
/// the Zig side to the browser.
pub const sse_path = "/__zts_events__";

/// Default maximum concurrent TCP connection worker threads.
pub const default_max_connections: usize = 64;
/// Default request header/body read timeout in milliseconds (Slowloris mitigation).
pub const default_read_timeout_ms: u32 = 15_000;
/// Default Keep-Alive idle wait timeout in milliseconds between requests.
pub const default_idle_timeout_ms: u32 = 30_000;

/// Per-connection scratch arena retention limit across Keep-Alive requests.
/// Leaves 4 KiB headroom below 64 KiB for `ArenaAllocator` node headers and connection slot metadata.
const keepalive_arena_retain_limit: usize = 60 * 1024;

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
    /// Additional explicitly trusted `Host` header authorities beyond loopback
    /// (`127.0.0.1:<port>`, `localhost:<port>`, `[::1]:<port>`), e.g. a reverse proxy hostname.
    allowed_hosts: []const []const u8 = &.{},
    /// Maximum accepted request payload size in bytes (default: 16 MiB).
    max_body_bytes: usize = 16 * 1024 * 1024,
    /// Hard cap on concurrent connection worker threads (`0` uses `default_max_connections`).
    max_connections: usize = default_max_connections,
    /// Maximum milliseconds allowed to read a non-SSE HTTP request head or POST body (`0` disables).
    read_timeout_ms: u32 = default_read_timeout_ms,
    /// Maximum milliseconds a Keep-Alive socket may remain idle between requests
    /// (`0` falls back to `read_timeout_ms`).
    idle_timeout_ms: u32 = default_idle_timeout_ms,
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

const ConnEntry = struct {
    stream: Io.net.Stream,
    /// Monotonic deadline (`Io.Clock.awake` nanoseconds) watched on Windows (`0` = no deadline).
    deadline_ns: i96 = 0,
    /// Active watchdog disconnect operations holding a copy of `stream` outside `conn_mu`.
    io_refs: u32 = 0,
    /// Set once the worker begins teardown and is waiting for `io_refs == 0` before `stream.close`.
    closing: bool = false,
    /// Set once `stopAndDeinit()` has queued an abortive disconnect for this socket.
    stop_notified: bool = false,
};

const DisconnectItem = struct {
    conn_id: foundation.Handle(.bridge_conn),
    stream: Io.net.Stream,
};

const RuntimeSnapshot = struct {
    rpc_handler: ?rpc.Handler,
    env_ptr: ?*anyopaque,
    env_type_id: usize,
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
    /// Guards dynamic runtime fields (`config.rpc_handler`, `config.env_ptr`, `config.env_type_id`).
    runtime_mu: Io.Mutex = .init,
    /// Session + invoke tokens, trusted host list, and origin policy.
    security: auth.SecurityState,
    /// The `<script>` injected into served HTML; carries the invoke key.
    bootstrap_html: []u8,
    /// Fan-out of SSE messages to every connected page.
    sse_hub: sse.SseHub,
    /// Guards `active_workers`, `active_conns` and `stopping`.
    conn_mu: Io.Mutex = .init,
    /// Signalled when a connection worker exits, so `stopAndDeinit()` can wait.
    conn_done: Io.Condition = .init,
    /// Signalled when a connection deadline changes or on shutdown (Windows watchdog).
    deadline_cond: Io.Condition = .init,
    /// Connection threads still running.
    active_workers: usize = 0,
    /// Open sockets, kept alive until shutdown so `stopAndDeinit()` can unblock them.
    active_conns: foundation.HandlePool(ConnEntry, .bridge_conn) = .empty,
    /// The listening socket.
    net_server: Io.net.Server,
    /// The port actually bound (`config.port` may have been 0).
    bound_port: u16,
    /// Whether the listener is an IPv6 socket (`::1`, `::`); picks the wake-up address and the
    /// `baseUrl()` spelling.
    bound_ip6: bool = false,
    /// Set by `stopAndDeinit()`; connection threads poll it.
    stopping: std.atomic.Value(bool) = .init(false),
    /// Whether the accept thread and every worker have finished.
    stopped: bool = false,
    /// The dedicated thread that accepts connections.
    accept_thread: std.Thread = undefined,
    /// Windows-only zero-idle-wakeup deadline watchdog thread (POSIX uses `Io.operateTimeout`).
    watchdog_thread: if (has_windows_watchdog) std.Thread else void = undefined,

    /// Allocates, binds, and starts the dedicated accept OS thread immediately.
    /// Spawns bounded OS threads per connection so long-lived SSE streams (`EventSource`)
    /// and HTTP/1.1 Keep-Alive pools never starve low-core `std.Io.Threaded` pools.
    pub fn start(allocator: Allocator, io: Io, config: Config) !*BridgeServer {
        const bind_addr = try Io.net.IpAddress.parse(config.host, config.port);
        var net_srv = try bind_addr.listen(io, .{
            .reuse_address = config.port != 0,
            .mode = .stream,
            .protocol = .tcp,
        });
        errdefer net_srv.deinit(io);

        const actual_port = net_srv.socket.address.getPort();
        const security = try auth.SecurityState.initForServer(
            io,
            actual_port,
            config.origin_policy,
            config.allowed_hosts,
        );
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

        if (comptime has_windows_watchdog) {
            self.watchdog_thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, deadlineWatchdogLoop, .{self});
        }
        errdefer if (comptime has_windows_watchdog) {
            self.stopping.store(true, .release);
            self.conn_mu.lockUncancelable(io);
            self.deadline_cond.broadcast(io);
            self.conn_mu.unlock(io);
            self.watchdog_thread.join();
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

            // 1. Unblock all active SSE client writers AND Keep-Alive readers outside `conn_mu`.
            self.sse_hub.closeAll(io);
            {
                self.conn_mu.lockUncancelable(io);
                defer self.conn_mu.unlock(io);
                var ignored: ?i96 = null;
                while (self.disconnectBatch(.shutdown, 0, &ignored)) {}
                self.deadline_cond.broadcast(io);
            }

            // 2. Wake blocking `accept()` reliably across Linux, macOS, AND Windows via a fast
            //    loopback poke and join `accept_thread` before closing the listener handle.
            const wake_addr = wakeAddress(self.bound_ip6, self.bound_port);
            if (wake_addr.connect(io, .{ .mode = .stream })) |wake_stream| {
                wake_stream.close(io);
                self.accept_thread.join();
                self.net_server.socket.close(io);
            } else |_| {
                self.net_server.socket.close(io);
                self.accept_thread.join();
            }

            if (comptime has_windows_watchdog) {
                self.conn_mu.lockUncancelable(io);
                self.deadline_cond.broadcast(io);
                self.conn_mu.unlock(io);
                self.watchdog_thread.join();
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

    /// Returns the number of currently active connection worker threads.
    pub fn activeConnections(self: *BridgeServer) usize {
        self.conn_mu.lockUncancelable(self.io);
        defer self.conn_mu.unlock(self.io);
        return self.active_workers;
    }

    /// Attaches or updates the RPC handler safely while workers are running.
    pub fn setRpcHandler(self: *BridgeServer, handler: rpc.Handler) void {
        self.runtime_mu.lockUncancelable(self.io);
        defer self.runtime_mu.unlock(self.io);
        self.config.rpc_handler = handler;
    }

    /// Attaches a typed environment pointer (`*T`) injected into every incoming `rpc.Ctx`.
    /// Synchronized with incoming RPC dispatch so `env_ptr` and `env_type_id` update atomically.
    pub fn setEnv(self: *BridgeServer, ptr: anytype) void {
        var dummy = rpc.Ctx{ .io = undefined, .scratch = undefined };
        dummy = dummy.withEnv(ptr);
        self.runtime_mu.lockUncancelable(self.io);
        defer self.runtime_mu.unlock(self.io);
        self.config.env_ptr = dummy.env_ptr;
        self.config.env_type_id = dummy.env_type_id;
    }

    fn snapshotRuntime(self: *BridgeServer) RuntimeSnapshot {
        self.runtime_mu.lockUncancelable(self.io);
        defer self.runtime_mu.unlock(self.io);
        return .{
            .rpc_handler = self.config.rpc_handler,
            .env_ptr = self.config.env_ptr,
            .env_type_id = self.config.env_type_id,
        };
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

    fn effectiveMaxConnections(self: *const BridgeServer) usize {
        return if (self.config.max_connections == 0) default_max_connections else self.config.max_connections;
    }

    fn setConnDeadline(
        self: *BridgeServer,
        conn_id: foundation.Handle(.bridge_conn),
        ts: ?Io.Clock.Timestamp,
    ) void {
        if (comptime !has_windows_watchdog) return;
        self.conn_mu.lockUncancelable(self.io);
        if (self.active_conns.getPtr(conn_id)) |entry| {
            if (!entry.closing) {
                entry.deadline_ns = if (ts) |d| d.raw.nanoseconds else 0;
            }
        }
        self.deadline_cond.signal(self.io);
        self.conn_mu.unlock(self.io);
    }

    fn disconnectBatch(
        self: *BridgeServer,
        mode: enum { expired, shutdown },
        now_ns: i96,
        earliest_ns: *?i96,
    ) bool {
        const io = self.io;
        var batch: [64]DisconnectItem = undefined;
        var count: usize = 0;

        var it = self.active_conns.iterator();
        while (it.next()) |slot| {
            const entry = slot.value_ptr;
            if (entry.closing) continue;
            if (mode == .expired) {
                const d = entry.deadline_ns;
                if (d == 0) continue;
                if (d > now_ns) {
                    if (earliest_ns.* == null or d < earliest_ns.*.?) earliest_ns.* = d;
                    continue;
                }
            } else if (entry.stop_notified) {
                continue;
            }

            entry.deadline_ns = 0;
            if (mode == .shutdown) entry.stop_notified = true;
            entry.io_refs += 1;
            batch[count] = .{ .conn_id = slot.handle, .stream = entry.stream };
            count += 1;
            if (count == batch.len) break;
        }
        if (count == 0) return false;

        self.conn_mu.unlock(io);
        for (batch[0..count]) |item| timeout_reader.abortiveDisconnect(io, item.stream);
        self.conn_mu.lockUncancelable(io);

        var notify_done = false;
        for (batch[0..count]) |item| {
            if (self.active_conns.getPtr(item.conn_id)) |entry| {
                std.debug.assert(entry.io_refs > 0);
                entry.io_refs -= 1;
                if (entry.closing and entry.io_refs == 0) notify_done = true;
            }
        }
        if (notify_done) self.conn_done.broadcast(io);
        return true;
    }

    fn deadlineWatchdogLoop(self: *BridgeServer) void {
        const io = self.io;
        self.conn_mu.lockUncancelable(io);
        defer self.conn_mu.unlock(io);

        while (!self.stopping.load(.acquire)) {
            const now_ns = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
            var earliest_ns: ?i96 = null;
            if (self.disconnectBatch(.expired, now_ns, &earliest_ns)) continue;

            if (earliest_ns) |next_ns| {
                self.deadline_cond.waitTimeout(io, &self.conn_mu, .{
                    .deadline = .{ .raw = .{ .nanoseconds = next_ns }, .clock = .awake },
                }) catch {};
            } else {
                self.deadline_cond.waitUncancelable(io, &self.conn_mu);
            }
        }
    }

    fn acceptLoop(self: *BridgeServer) void {
        defer {
            self.conn_mu.lockUncancelable(self.io);
            while (self.active_workers > 0) {
                self.conn_done.waitUncancelable(self.io, &self.conn_mu);
            }
            self.conn_mu.unlock(self.io);
        }

        const max_conns = self.effectiveMaxConnections();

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
            if (self.active_workers >= max_conns) {
                self.conn_mu.unlock(self.io);
                stream.close(self.io);
                continue;
            }
            const conn_id = self.active_conns.acquire(self.allocator, .{ .stream = stream }) catch {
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
                if (self.active_conns.getPtr(conn_id)) |entry| {
                    entry.deadline_ns = 0;
                    entry.closing = true;
                    while (true) {
                        const cur = self.active_conns.getPtr(conn_id) orelse break;
                        if (cur.io_refs == 0) break;
                        self.conn_done.waitUncancelable(self.io, &self.conn_mu);
                    }
                }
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
        var net_reader = TimeoutStreamReader.init(stream, self.io, &read_buf);
        var net_writer = stream.writer(self.io, &write_buf);
        var http_server = http.Server.init(&net_reader.interface, &net_writer.interface);

        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();

        var first_request = true;
        while (!self.stopping.load(.acquire)) {
            _ = scratch_arena.reset(.{ .retain_with_limit = keepalive_arena_retain_limit });
            const scratch = scratch_arena.allocator();

            const head_timeout_ms = if (first_request or self.config.idle_timeout_ms == 0) self.config.read_timeout_ms else self.config.idle_timeout_ms;
            self.setConnDeadline(conn_id, net_reader.setTimeoutMs(head_timeout_ms));

            var req = http_server.receiveHead() catch return;
            first_request = false;

            // Copy request metadata BEFORE reading body (`readerExpectContinue` invalidates `req.head` strings).
            const method = req.head.method;
            const content_length = req.head.content_length;
            const req_keep_alive = req.head.keep_alive;
            const target = scratch.dupe(u8, req.head.target) catch return;
            const collect_all_headers = std.mem.startsWith(u8, target, ipc_prefix);
            const hdrs = http_util.extractHeaders(scratch, &req, collect_all_headers) catch return;

            const keep_alive = self.routeRequest(
                stream,
                conn_id,
                &net_reader,
                &req,
                scratch,
                method,
                content_length,
                target,
                hdrs,
            ) catch return;
            if (!keep_alive or !req_keep_alive) return;
        }
    }

    fn routeRequest(
        self: *BridgeServer,
        stream: Io.net.Stream,
        conn_id: foundation.Handle(.bridge_conn),
        net_reader: *TimeoutStreamReader,
        req: *http.Server.Request,
        scratch: Allocator,
        method: http.Method,
        content_length: ?u64,
        raw_target: []const u8,
        hdrs: ExtractedHeaders,
    ) !bool {
        // 0. Mandatory DNS-rebinding defense on EVERY route (including `GET /`) BEFORE serving HTML
        //    or issuing the `__zts_session` cookie.
        if (hdrs.duplicate_host or !self.security.isHostAllowed(hdrs.host)) {
            try http_util.respondMisdirected(req);
            return false;
        }

        const path_only = if (std.mem.indexOfScalar(u8, raw_target, '?')) |q| raw_target[0..q] else raw_target;

        // 1. Real-time Server-Sent Events stream (`GET /__zts_events__`)
        if (std.mem.eql(u8, path_only, sse_path)) {
            return self.handleSseRoute(stream, conn_id, net_reader, req, method, raw_target, hdrs);
        }

        // 2. Authenticated RPC Command Endpoint (`POST /__zts_ipc__/<cmd>`)
        if (std.mem.startsWith(u8, path_only, ipc_prefix)) {
            return self.handleIpcRoute(conn_id, net_reader, req, scratch, method, content_length, path_only, hdrs);
        }

        // 3. Static / Embedded / Fallback Web Assets + `206` Media Streaming (`GET` / `HEAD`)
        if (req.head.content_length == null and req.head.transfer_encoding == .none) {
            net_reader.clearTimeout();
            self.setConnDeadline(conn_id, null);
        }
        return self.handleAssetRoute(req, scratch, method, path_only, hdrs);
    }

    fn handleSseRoute(
        self: *BridgeServer,
        stream: Io.net.Stream,
        conn_id: foundation.Handle(.bridge_conn),
        net_reader: *TimeoutStreamReader,
        req: *http.Server.Request,
        method: http.Method,
        raw_target: []const u8,
        hdrs: ExtractedHeaders,
    ) !bool {
        if (method != .GET) {
            try http_util.respondMethodNotAllowed(req);
            return false;
        }
        if (hdrs.duplicate_origin or hdrs.duplicate_invoke_key or
            !self.security.verifySseRequest(raw_target, hdrs.origin, hdrs.host, hdrs.cookie, hdrs.invoke_key))
        {
            try http_util.respondForbidden(req);
            return false;
        }
        net_reader.clearTimeout();
        self.setConnDeadline(conn_id, null);
        try self.serveSseStream(stream, req);
        return false;
    }

    fn handleIpcRoute(
        self: *BridgeServer,
        conn_id: foundation.Handle(.bridge_conn),
        net_reader: *TimeoutStreamReader,
        req: *http.Server.Request,
        scratch: Allocator,
        method: http.Method,
        content_length: ?u64,
        path_only: []const u8,
        hdrs: ExtractedHeaders,
    ) !bool {
        if (method != .POST) {
            try http_util.respondMethodNotAllowed(req);
            return false;
        }

        // Multi-layer CSRF defense BEFORE allocating/reading a single byte of request body.
        if (hdrs.duplicate_origin or hdrs.duplicate_invoke_key or
            !self.security.verifyIpcRequest(hdrs.origin, hdrs.host, hdrs.cookie, hdrs.invoke_key))
        {
            try http_util.respondForbidden(req);
            return false;
        }

        if (content_length) |cl| {
            if (cl > self.config.max_body_bytes) {
                try http_util.respondPayloadTooLarge(req);
                return false;
            }
        }

        const encoded_cmd = path_only[ipc_prefix.len..];
        var cmd_buf: [512]u8 = undefined;
        const cmd_name = auth.percentDecodeSegment(&cmd_buf, encoded_cmd) catch {
            try http_util.respondBadCommandEncoding(req);
            return false;
        };

        const runtime = self.snapshotRuntime();
        const handler = runtime.rpc_handler orelse {
            try http_util.respondNoRpcHandler(req);
            return false;
        };

        // Enforce a bounded read deadline across the entire POST body read.
        self.setConnDeadline(conn_id, net_reader.setTimeoutMs(self.config.read_timeout_ms));

        var body_read_buf: [4096]u8 = undefined;
        const body_reader = try req.readerExpectContinue(&body_read_buf);
        const body_bytes = http_util.readPostBody(scratch, body_reader, content_length, self.config.max_body_bytes) catch |err| switch (err) {
            error.StreamTooLong => {
                try http_util.respondPayloadTooLarge(req);
                return false;
            },
            else => return err,
        };

        // Request body is fully read; disarm read deadline before running the RPC handler and writing response.
        net_reader.clearTimeout();
        self.setConnDeadline(conn_id, null);

        var rpc_ctx = rpc.Ctx{
            .io = self.io,
            .scratch = scratch,
            .origin = hdrs.origin orelse "",
            .raw_body = body_bytes,
            .raw_headers = hdrs.all,
            .env_ptr = runtime.env_ptr,
            .env_type_id = runtime.env_type_id,
        };

        var rpc_resp = handler.dispatch(scratch, &rpc_ctx, cmd_name, body_bytes);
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

    fn handleAssetRoute(
        self: *BridgeServer,
        req: *http.Server.Request,
        scratch: Allocator,
        method: http.Method,
        path_only: []const u8,
        hdrs: ExtractedHeaders,
    ) !bool {
        if (method != .GET and method != .HEAD) {
            try req.respond("Method Not Allowed", .{
                .status = .method_not_allowed,
                .keep_alive = false,
            });
            return false;
        }

        var asset_resp = try self.config.assets.resolve(scratch, path_only, .{
            .range_header = hdrs.range,
            .spa_fallback = true,
            .html_head_injection = self.bootstrap_html,
            .accept_encoding = hdrs.accept_encoding,
        });
        defer asset_resp.deinit();

        try http_util.respondAsset(req, &self.security, hdrs.cookie, asset_resp);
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
            defer frame.release(self.allocator);
            bw.writer.writeAll(frame.bytes()) catch break;
            bw.writer.flush() catch break;
            bw.flush() catch break;
        }
    }
};
