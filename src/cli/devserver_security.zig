//! Security primitives for `zts dev` (`src/cli/devserver_security.zig`).
//!
//! Covers:
//! 1. **DNS Rebinding Defense (`Host` Validation)**: Mirrors `src/bridge/auth.zig`'s exact loopback
//!    `Host` validation (`127.0.0.1:<port>`, `localhost:<port>`, `[::1]:<port>`, plus portless forms
//!    when `bound_port == 80`) and rejects missing, empty, duplicate `Host`, userinfo `@`, subdomains
//!    like `evil.localhost`, wrong ports, and arbitrary domains with `403 Forbidden`.
//! 2. **Canonical Path Containment (`readAssetSafe`)**: Resolves the canonical path of both `web/`
//!    and the opened target file (`file.realPath`) before reading any bytes, blocking symlink escapes
//!    out of `web/`.
//! 3. **Slowloris Defense (`TimeoutStreamReader` / `TimeoutStreamWriter` / `WindowsDeadlineWatchdog`)**:
//!    Enforces absolute monotonic read and write deadlines in Pure Zig (`link_libc = false`):
//!    on POSIX targets (Linux / macOS) via `io.operateTimeout` (failing closed on
//!    `error.ConcurrencyUnavailable`), and on Windows via `WindowsDeadlineWatchdog` (`Io.Mutex` +
//!    `Io.Condition.waitTimeout`, zero-polling single-slot) triggering `abortiveDisconnect`
//!    (`AFD.PARTIAL_DISCONNECT` `ABORTIVE`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;

const safe_fs = @import("safe_fs.zig");

/// Default request header/body read timeout (5s) for localhost dev preview connections.
pub const default_read_timeout_ms: u32 = 5_000;
/// Default response write timeout (5s) for localhost dev preview connections.
pub const default_write_timeout_ms: u32 = 5_000;

pub const Timeouts = struct {
    read_ms: u32 = default_read_timeout_ms,
    write_ms: u32 = default_write_timeout_ms,
};
/// Largest asset the dev preview server will read into memory.
pub const max_asset_bytes: usize = 64 * 1024 * 1024;

pub const ResolvedAsset = struct {
    path: []const u8,
    bytes: []const u8,
};

pub const ReadAssetError = error{
    PathEscapesRoot,
    UnsafePath,
    NotFound,
    OutOfMemory,
};

fn isValidDecimalPort(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 5) return false;
    for (raw) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    const parsed = std.fmt.parseInt(u16, raw, 10) catch return false;
    return parsed > 0;
}

/// Validates an HTTP `Host` header value against loopback hosts for `bound_port`.
/// Mirrors `src/bridge/auth.zig`'s loopback `Host` rules.
pub fn isLoopbackHostAllowed(host_header: ?[]const u8, bound_port: u16) bool {
    const host = std.mem.trim(u8, host_header orelse return false, " \t");
    if (host.len == 0) return false;
    for (host) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    if (std.mem.indexOfAny(u8, host, "/?#@\\ \t\r\n") != null) return false;

    const loopback_names = [_][]const u8{ "127.0.0.1", "localhost", "[::1]" };
    if (bound_port > 0) {
        var expected_buf: [32]u8 = undefined;
        for (loopback_names) |name| {
            const expected = std.fmt.bufPrint(&expected_buf, "{s}:{d}", .{ name, bound_port }) catch unreachable;
            if (std.ascii.eqlIgnoreCase(host, expected)) return true;
            if (bound_port == 80 and std.ascii.eqlIgnoreCase(host, name)) return true;
        }
        return false;
    }

    for (loopback_names) |name| {
        if (std.ascii.eqlIgnoreCase(host, name)) return true;
        if (host.len > name.len + 1 and
            std.ascii.startsWithIgnoreCase(host, name) and
            host[name.len] == ':' and
            isValidDecimalPort(host[name.len + 1 ..]))
        {
            return true;
        }
    }
    return false;
}

/// Validates that `req` carries exactly one `Host` header matching the allowed loopback authority.
/// Missing, empty, or duplicate `Host` headers are rejected.
pub fn checkRequestHost(req: *const http.Server.Request, bound_port: u16) bool {
    var host_value: ?[]const u8 = null;
    var host_count: usize = 0;
    var it = req.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            host_count += 1;
            if (host_count > 1) return false;
            host_value = header.value;
        }
    }
    if (host_count != 1) return false;
    return isLoopbackHostAllowed(host_value, bound_port);
}

const OpenReadError = ReadAssetError || error{IsDir};

fn openContainedFileRead(
    io: Io,
    root_dir: Io.Dir,
    canonical_root: []const u8,
    arena: Allocator,
    relative: []const u8,
) OpenReadError![]const u8 {
    if (!safe_fs.isSafeVirtualPath(relative)) return error.UnsafePath;

    var file = root_dir.openFile(io, relative, .{
        .mode = .read_only,
        .allow_directory = false,
        .resolve_beneath = builtin.os.tag == .linux,
    }) catch |err| switch (err) {
        error.IsDir => {
            var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const dir_len = root_dir.realPathFile(io, relative, &dir_buf) catch return error.PathEscapesRoot;
            if (!safe_fs.isWithinRoot(canonical_root, dir_buf[0..dir_len], false)) {
                return error.PathEscapesRoot;
            }
            return error.IsDir;
        },
        error.FileNotFound, error.NotDir => return error.NotFound,
        error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => return error.PathEscapesRoot,
        else => return error.NotFound,
    };
    defer file.close(io);

    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = file.realPath(io, &real_buf) catch return error.PathEscapesRoot;
    if (!safe_fs.isWithinRoot(canonical_root, real_buf[0..real_len], false)) {
        return error.PathEscapesRoot;
    }

    const st = file.stat(io) catch return error.NotFound;
    if (st.kind == .directory) return error.IsDir;
    if (st.kind != .file) return error.PathEscapesRoot;

    var file_reader = file.reader(io, &.{});
    return file_reader.interface.allocRemaining(arena, .limited(max_asset_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotFound,
    };
}

/// Reads `relative` from `root_dir` while enforcing strict canonical path containment within
/// `canonical_root`. Retries `{relative}/index.html` for extensionless clean URLs.
pub fn readAssetSafe(
    io: Io,
    root_dir: Io.Dir,
    canonical_root: []const u8,
    arena: Allocator,
    relative: []const u8,
) ReadAssetError!ResolvedAsset {
    if (!safe_fs.isSafeVirtualPath(relative)) return error.UnsafePath;

    if (openContainedFileRead(io, root_dir, canonical_root, arena, relative)) |bytes| {
        return .{ .path = relative, .bytes = bytes };
    } else |err| switch (err) {
        error.IsDir, error.NotFound => {},
        error.PathEscapesRoot, error.UnsafePath, error.OutOfMemory => |e| return e,
    }

    if (std.mem.indexOfScalar(u8, std.fs.path.basename(relative), '.') == null) {
        const index = try std.fmt.allocPrint(arena, "{s}/index.html", .{relative});
        if (openContainedFileRead(io, root_dir, canonical_root, arena, index)) |bytes| {
            return .{ .path = index, .bytes = bytes };
        } else |err| switch (err) {
            error.IsDir => return error.NotFound,
            error.PathEscapesRoot, error.UnsafePath, error.NotFound, error.OutOfMemory => |e| return e,
        }
    }
    return error.NotFound;
}

/// `std.Io.Reader` over `Io.net.Stream` enforcing an absolute monotonic read deadline.
pub const TimeoutStreamReader = struct {
    io: Io,
    interface: Io.Reader,
    stream: Io.net.Stream,
    deadline: ?Io.Clock.Timestamp = null,
    err: ?Error = null,

    pub const Error = Io.Operation.NetRead.Error || Io.OperateTimeoutError;

    const max_iovecs_len = 8;

    pub fn init(stream: Io.net.Stream, io: Io, buffer: []u8) TimeoutStreamReader {
        return .{
            .io = io,
            .interface = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVec,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
            .stream = stream,
            .deadline = null,
            .err = null,
        };
    }

    pub fn setTimeoutMs(self: *TimeoutStreamReader, timeout_ms: u32) ?Io.Clock.Timestamp {
        if (timeout_ms == 0) {
            self.deadline = null;
            return null;
        }
        const ts = Io.Clock.Timestamp.fromNow(self.io, .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        });
        self.deadline = ts;
        return ts;
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        if (dest.len == 0) return 0;
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *TimeoutStreamReader = @alignCast(@fieldParentPtr("interface", io_r));
        const io = r.io;
        var iovecs_buffer: [max_iovecs_len][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];
        std.debug.assert(dest[0].len > 0);

        const op: Io.Operation = .{ .net_read = .{
            .socket_handle = r.stream.socket.handle,
            .data = dest,
        } };

        const op_res = blk: {
            if (r.deadline) |deadline| {
                if (deadline.durationFromNow(io).raw.nanoseconds <= 0) {
                    r.err = error.Timeout;
                    return error.ReadFailed;
                }
                if (comptime builtin.os.tag != .windows) {
                    break :blk io.operateTimeout(op, .{ .deadline = deadline }) catch |err| {
                        r.err = err;
                        return error.ReadFailed;
                    };
                }
            }
            break :blk io.operate(op) catch |err| {
                r.err = err;
                return error.ReadFailed;
            };
        };

        const read_res = op_res.net_read catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
        if (read_res.data_len == 0) return error.EndOfStream;
        if (read_res.data_len > data_size) {
            r.interface.end += read_res.data_len - data_size;
            return data_size;
        }
        return read_res.data_len;
    }
};

/// `std.Io.Writer` over `Io.net.Stream` enforcing an absolute monotonic write deadline.
pub const TimeoutStreamWriter = struct {
    io: Io,
    interface: Io.Writer,
    stream: Io.net.Stream,
    deadline: ?Io.Clock.Timestamp = null,
    err: ?Error = null,

    pub const Error = Io.Operation.NetWrite.Error || Io.OperateTimeoutError;

    pub fn init(stream: Io.net.Stream, io: Io, buffer: []u8) TimeoutStreamWriter {
        return .{
            .io = io,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
            .stream = stream,
            .deadline = null,
            .err = null,
        };
    }

    pub fn setTimeoutMs(self: *TimeoutStreamWriter, timeout_ms: u32) ?Io.Clock.Timestamp {
        if (timeout_ms == 0) {
            self.deadline = null;
            return null;
        }
        const ts = Io.Clock.Timestamp.fromNow(self.io, .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        });
        self.deadline = ts;
        return ts;
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const w: *TimeoutStreamWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const io = w.io;
        const buffered = io_w.buffered();

        const op: Io.Operation = .{ .net_write = .{
            .socket_handle = w.stream.socket.handle,
            .header = buffered,
            .data = data,
            .splat = splat,
        } };

        const op_res = blk: {
            if (w.deadline) |deadline| {
                if (deadline.durationFromNow(io).raw.nanoseconds <= 0) {
                    w.err = error.Timeout;
                    return error.WriteFailed;
                }
                if (comptime builtin.os.tag != .windows) {
                    break :blk io.operateTimeout(op, .{ .deadline = deadline }) catch |err| {
                        w.err = err;
                        return error.WriteFailed;
                    };
                }
            }
            break :blk io.operate(op) catch |err| {
                w.err = err;
                return error.WriteFailed;
            };
        };

        const n = op_res.net_write catch |err| {
            w.err = err;
            return error.WriteFailed;
        };
        return io_w.consume(n);
    }
};

/// Forces an immediate abortive disconnect (`AFD.PARTIAL_DISCONNECT` with `ABORTIVE = true` on
/// Windows, falling back to `stream.shutdown(io, .both)`) so blocking Windows socket I/O wakes
/// immediately when a deadline expires or the server stops.
pub fn abortiveDisconnect(io: Io, stream: Io.net.Stream) void {
    if (comptime builtin.os.tag == .windows) {
        const info: std.os.windows.AFD.PARTIAL_DISCONNECT_INFO = .{
            .DisconnectMode = .{ .SEND = true, .RECEIVE = true, .ABORTIVE = true },
            .Timeout = -1,
        };
        _ = io.operate(.{ .device_io_control = .{
            .file = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } },
            .code = std.os.windows.IOCTL.AFD.PARTIAL_DISCONNECT,
            .in = std.mem.asBytes(&info),
        } }) catch {
            stream.shutdown(io, .both) catch {};
        };
    } else {
        stream.shutdown(io, .both) catch {};
    }
}

const WindowsWatchdogImpl = struct {
    io: Io = undefined,
    mu: Io.Mutex = .init,
    cond: Io.Condition = .init,
    done_cond: Io.Condition = .init,
    thread: std.Thread = undefined,
    started: bool = false,
    stopping: bool = false,
    stream: ?Io.net.Stream = null,
    deadline_ns: i96 = 0,
    in_flight: u32 = 0,

    pub fn init(self: *WindowsWatchdogImpl, io: Io) !void {
        self.io = io;
        self.stopping = false;
        self.stream = null;
        self.deadline_ns = 0;
        self.in_flight = 0;
        self.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, loop, .{self});
        self.started = true;
    }

    pub fn deinit(self: *WindowsWatchdogImpl) void {
        if (!self.started) return;
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
        self.thread.join();
        self.started = false;
    }

    pub fn arm(self: *WindowsWatchdogImpl, stream: Io.net.Stream, deadline: ?Io.Clock.Timestamp) void {
        self.mu.lockUncancelable(self.io);
        if (self.stopping) {
            self.stream = null;
            self.deadline_ns = 0;
            self.mu.unlock(self.io);
            abortiveDisconnect(self.io, stream);
            return;
        }
        self.stream = stream;
        self.deadline_ns = if (deadline) |d| d.raw.nanoseconds else 0;
        self.cond.signal(self.io);
        self.mu.unlock(self.io);
    }

    pub fn disarm(self: *WindowsWatchdogImpl) void {
        self.mu.lockUncancelable(self.io);
        self.stream = null;
        self.deadline_ns = 0;
        while (self.in_flight > 0) {
            self.done_cond.waitUncancelable(self.io, &self.mu);
        }
        self.mu.unlock(self.io);
    }

    pub fn abortActive(self: *WindowsWatchdogImpl) void {
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        const maybe_stream = self.stream;
        self.stream = null;
        self.deadline_ns = 0;
        if (maybe_stream != null) self.in_flight += 1;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        if (maybe_stream) |stream| {
            abortiveDisconnect(self.io, stream);
            self.mu.lockUncancelable(self.io);
            self.in_flight -= 1;
            if (self.in_flight == 0) self.done_cond.broadcast(self.io);
            self.mu.unlock(self.io);
        }
    }

    fn loop(self: *WindowsWatchdogImpl) void {
        const io = self.io;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        while (!self.stopping) {
            if (self.stream) |stream| {
                const d = self.deadline_ns;
                if (d > 0) {
                    const now_ns = Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
                    if (d <= now_ns) {
                        self.deadline_ns = 0;
                        self.in_flight += 1;
                        self.mu.unlock(io);
                        abortiveDisconnect(io, stream);
                        self.mu.lockUncancelable(io);
                        self.in_flight -= 1;
                        if (self.in_flight == 0) self.done_cond.broadcast(io);
                        continue;
                    }
                    self.cond.waitTimeout(io, &self.mu, .{
                        .deadline = .{ .raw = .{ .nanoseconds = d }, .clock = .awake },
                    }) catch {};
                    continue;
                }
            }
            self.cond.waitUncancelable(io, &self.mu);
        }
    }
};

const NoopWatchdog = struct {
    pub fn init(_: *@This(), _: Io) !void {}
    pub fn deinit(_: *@This()) void {}
    pub fn arm(_: *@This(), _: Io.net.Stream, _: ?Io.Clock.Timestamp) void {}
    pub fn disarm(_: *@This()) void {}
    pub fn abortActive(_: *@This()) void {}
};

/// Zero-polling single-slot deadline watchdog for Windows (no-op on POSIX where `operateTimeout`
/// natively enforces socket deadlines).
pub const WindowsDeadlineWatchdog = if (builtin.os.tag == .windows) WindowsWatchdogImpl else NoopWatchdog;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn makeRequest(raw: []const u8) http.Server.Request {
    const S = struct {
        var server: http.Server = .{
            .reader = .{
                .in = undefined,
                .state = .received_head,
                .interface = undefined,
                .max_head_len = 4096,
                .side = .request,
            },
            .out = undefined,
        };
    };
    return .{
        .server = &S.server,
        .head = undefined,
        .head_buffer = @constCast(raw),
    };
}

test "isLoopbackHostAllowed mirrors bridge/auth loopback Host rules" {
    try testing.expect(isLoopbackHostAllowed("127.0.0.1:49152", 49152));
    try testing.expect(isLoopbackHostAllowed("localhost:49152", 49152));
    try testing.expect(isLoopbackHostAllowed("LOCALHOST:49152", 49152));
    try testing.expect(isLoopbackHostAllowed("[::1]:49152", 49152));

    // Port 80 permits portless loopback forms only.
    try testing.expect(isLoopbackHostAllowed("127.0.0.1", 80));
    try testing.expect(isLoopbackHostAllowed("localhost", 80));
    try testing.expect(isLoopbackHostAllowed("[::1]", 80));
    try testing.expect(isLoopbackHostAllowed("LOCALHOST", 80));

    // Portless rejected when bound_port != 80.
    try testing.expect(!isLoopbackHostAllowed("127.0.0.1", 49152));
    try testing.expect(!isLoopbackHostAllowed("localhost", 49152));
    try testing.expect(!isLoopbackHostAllowed("[::1]", 49152));

    // Missing, empty, wrong port, userinfo, subdomain, and DNS-rebinding hosts rejected.
    try testing.expect(!isLoopbackHostAllowed(null, 49152));
    try testing.expect(!isLoopbackHostAllowed("", 49152));
    try testing.expect(!isLoopbackHostAllowed("   \t", 49152));
    try testing.expect(!isLoopbackHostAllowed("127.0.0.1:9999", 49152));
    try testing.expect(!isLoopbackHostAllowed("127.0.0.1:49152@evil.example", 49152));
    try testing.expect(!isLoopbackHostAllowed("user@localhost:49152", 49152));
    try testing.expect(!isLoopbackHostAllowed("evil.localhost:49152", 49152));
    try testing.expect(!isLoopbackHostAllowed("127.0.0.1.evil.example:49152", 49152));
    try testing.expect(!isLoopbackHostAllowed("rebind.evil.example:49152", 49152));
    try testing.expect(!isLoopbackHostAllowed("localhost:49152\r\nX: y", 49152));
}

test "checkRequestHost rejects missing, empty, duplicate, and untrusted Host headers" {
    const valid = makeRequest("GET / HTTP/1.1\r\nHost: LocalHost:8080\r\n\r\n");
    try testing.expect(checkRequestHost(&valid, 8080));

    const missing = makeRequest("GET / HTTP/1.1\r\nAccept: */*\r\n\r\n");
    try testing.expect(!checkRequestHost(&missing, 8080));

    const empty = makeRequest("GET / HTTP/1.1\r\nHost:   \r\n\r\n");
    try testing.expect(!checkRequestHost(&empty, 8080));

    const dup_both_valid = makeRequest("GET / HTTP/1.1\r\nHost: localhost:8080\r\nhost: 127.0.0.1:8080\r\n\r\n");
    try testing.expect(!checkRequestHost(&dup_both_valid, 8080));

    const dup_mixed = makeRequest("GET / HTTP/1.1\r\nHost: localhost:8080\r\nHost: evil.example:8080\r\n\r\n");
    try testing.expect(!checkRequestHost(&dup_mixed, 8080));

    const subdomain = makeRequest("GET / HTTP/1.1\r\nHost: evil.localhost:8080\r\n\r\n");
    try testing.expect(!checkRequestHost(&subdomain, 8080));
}

test "readAssetSafe reads contained files and blocks symlinks escaping web root" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "web/docs");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "web/index.html", .data = "<h1>home</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "web/docs/index.html", .data = "<h1>docs</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "TOP_SECRET" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/index.html", .data = "<h1>escaped</h1>" });

    const web_dir = try tmp.dir.openDir(io, "web", .{});
    defer web_dir.close(io);

    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const web_len = try web_dir.realPath(io, &real_buf);
    const canonical_web = try testing.allocator.dupe(u8, real_buf[0..web_len]);
    defer testing.allocator.free(canonical_web);

    var tmp_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(io, &tmp_buf);
    const canonical_tmp = tmp_buf[0..tmp_len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try readAssetSafe(io, web_dir, canonical_web, arena, "index.html");
    try testing.expectEqualStrings("<h1>home</h1>", home.bytes);

    const docs = try readAssetSafe(io, web_dir, canonical_web, arena, "docs");
    try testing.expectEqualStrings("docs/index.html", docs.path);
    try testing.expectEqualStrings("<h1>docs</h1>", docs.bytes);

    try testing.expectError(error.UnsafePath, readAssetSafe(io, web_dir, canonical_web, arena, "../outside/secret.txt"));
    try testing.expectError(error.NotFound, readAssetSafe(io, web_dir, canonical_web, arena, "missing.js"));

    // Symlink escape checks (skipped gracefully on unprivileged Windows).
    const secret_abs = try std.fmt.allocPrint(arena, "{s}/outside/secret.txt", .{canonical_tmp});
    const outside_abs = try std.fmt.allocPrint(arena, "{s}/outside", .{canonical_tmp});

    web_dir.symLink(io, secret_abs, "leak.txt", .{ .is_directory = false }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    web_dir.symLink(io, outside_abs, "escape_dir", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    try testing.expectError(error.PathEscapesRoot, readAssetSafe(io, web_dir, canonical_web, arena, "leak.txt"));
    try testing.expectError(error.PathEscapesRoot, readAssetSafe(io, web_dir, canonical_web, arena, "escape_dir/secret.txt"));
    try testing.expectError(error.PathEscapesRoot, readAssetSafe(io, web_dir, canonical_web, arena, "escape_dir"));
}

test "TimeoutStreamReader and TimeoutStreamWriter fail immediately when deadline already elapsed" {
    const dummy_stream: Io.net.Stream = .{ .socket = .{
        .handle = undefined,
        .address = .{ .ip4 = .loopback(0) },
    } };
    const now = Io.Clock.Timestamp.now(testing.io, .awake);
    const expired: Io.Clock.Timestamp = .{
        .raw = now.raw.subDuration(.fromMilliseconds(1)),
        .clock = .awake,
    };

    var rbuf: [64]u8 = undefined;
    var reader = TimeoutStreamReader.init(dummy_stream, testing.io, &rbuf);
    reader.deadline = expired;
    var out: [16]u8 = undefined;
    try testing.expectError(error.ReadFailed, reader.interface.readSliceShort(&out));
    try testing.expectEqual(@as(?TimeoutStreamReader.Error, error.Timeout), reader.err);

    var wbuf: [64]u8 = undefined;
    var writer = TimeoutStreamWriter.init(dummy_stream, testing.io, &wbuf);
    writer.deadline = expired;
    try writer.interface.writeAll("hello");
    try testing.expectError(error.WriteFailed, writer.interface.flush());
    try testing.expectEqual(@as(?TimeoutStreamWriter.Error, error.Timeout), writer.err);
}

test "TimeoutStreamReader.streamImpl handles Io.Limit.nothing without panicking" {
    const dummy_stream: Io.net.Stream = .{ .socket = .{
        .handle = undefined,
        .address = .{ .ip4 = .loopback(0) },
    } };
    var rbuf: [64]u8 = undefined;
    var reader = TimeoutStreamReader.init(dummy_stream, testing.io, &rbuf);
    var out_buf: [16]u8 = undefined;
    var out_w = Io.Writer.fixed(&out_buf);
    try testing.expectEqual(@as(usize, 0), try reader.interface.vtable.stream(&reader.interface, &out_w, .nothing));
    try testing.expectEqual(@as(usize, 0), try reader.interface.stream(&out_w, .nothing));
}
