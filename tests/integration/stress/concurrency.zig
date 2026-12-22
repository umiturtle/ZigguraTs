//! M6-32 concurrency stress: multi-threaded HTTP bodies, updater, SQL, resources and BridgeHost.
//!
//! No test here sleeps: threads synchronize through atomics, `Thread.yield` spin barriers and
//! blocking socket reads, so outcomes are deterministic. All tests are leak-checked with
//! `std.testing.allocator`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const tauri = @import("zts_tauri");
const core = @import("zts_core");
const bridge = @import("zts_bridge");
const z_ts = @import("z_ts");

const http = tauri.http;
const updater = tauri.updater;
const HttpState = http.HttpState;

const Atomic = std.atomic.Value(u32);

/// Spin (yielding, never sleeping) until `a >= target`.
pub fn spinUntil(a: *const Atomic, target: u32) void {
    while (a.load(.acquire) < target) std.Thread.yield() catch {};
}

// ---------------------------------------------------------------------------------------------
// HTTP: readBody vs closeBody with a stub transport
// ---------------------------------------------------------------------------------------------

var stub_opened: Atomic = .init(0);
var stub_closed: Atomic = .init(0);

const StubBody = struct {
    remaining: u32,

    fn read(ctx: ?*anyopaque, buf: []u8) http.TransportError!usize {
        const self: *StubBody = @ptrCast(@alignCast(ctx.?));
        if (self.remaining == 0) return 0;
        self.remaining -= 1;
        const n = @min(buf.len, 16);
        @memset(buf[0..n], 'x');
        std.Thread.yield() catch {};
        return n;
    }

    fn close(ctx: ?*anyopaque) void {
        const self: *StubBody = @ptrCast(@alignCast(ctx.?));
        _ = stub_closed.fetchAdd(1, .acq_rel);
        testing.allocator.destroy(self);
    }

    const vtable: http.Body.VTable = .{ .read = read, .close = close };

    fn send(_: ?*anyopaque, _: *const http.Request) http.TransportError!http.Response {
        const b = testing.allocator.create(StubBody) catch return error.OutOfMemory;
        b.* = .{ .remaining = 8 };
        _ = stub_opened.fetchAdd(1, .acq_rel);
        return .{ .status = 200, .body = .{ .ctx = b, .vtable = &vtable } };
    }
};

const stub_url = "https://stress.example.com/data";

const BodyWorker = struct {
    state: *HttpState,
    rids: []const u53,
    reader: bool,
    start: *Atomic,
    failed: *Atomic,

    fn run(w: *BodyWorker) void {
        spinUntil(w.start, 1);
        var buf: [64]u8 = undefined;
        for (w.rids) |rid| {
            if (w.reader) {
                while (true) {
                    const n = w.state.readBody(rid, &buf) catch |err| switch (err) {
                        error.BadResourceId, error.Cancelled => break,
                        else => {
                            _ = w.failed.fetchAdd(1, .acq_rel);
                            break;
                        },
                    };
                    if (n == 0) break;
                }
            } else {
                w.state.closeBody(rid) catch |err| switch (err) {
                    error.BadResourceId => {},
                    else => _ = w.failed.fetchAdd(1, .acq_rel),
                };
            }
        }
    }
};

test "stress: concurrent HttpState.readBody vs closeBody leaves no handles and closes every body" {
    stub_opened.store(0, .release);
    stub_closed.store(0, .release);
    var state = HttpState.init(testing.allocator, testing.io, .{ .ctx = null, .vtable = &.{ .send = StubBody.send } }, .{
        .allow = &.{stub_url},
    });
    defer state.deinit();

    const n_bodies = 64;
    var rids: [n_bodies]u53 = undefined;
    for (&rids) |*out| {
        const rid = try state.createRequest(.{ .url = stub_url });
        var final_url: []u8 = &.{};
        const resp = try state.send(rid, &final_url);
        testing.allocator.free(final_url);
        out.* = try state.storeBody(resp);
    }
    try testing.expectEqual(@as(u32, n_bodies), state.openHandles());

    var start: Atomic = .init(0);
    var failed: Atomic = .init(0);
    var workers: [8]BodyWorker = undefined;
    var threads: [8]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        start.store(1, .release);
        for (threads[0..spawned]) |t| t.join();
    }
    for (&workers, &threads, 0..) |*w, *t, i| {
        w.* = .{ .state = &state, .rids = &rids, .reader = i % 2 == 0, .start = &start, .failed = &failed };
        t.* = try std.Thread.spawn(.{}, BodyWorker.run, .{w});
        spawned += 1;
    }
    start.store(1, .release);
    for (&threads) |*t| t.join();
    spawned = 0;

    try testing.expectEqual(@as(u32, 0), failed.load(.acquire));
    try testing.expectEqual(@as(u32, 0), state.openHandles());
    try testing.expectEqual(@as(u32, n_bodies), stub_opened.load(.acquire));
    try testing.expectEqual(@as(u32, n_bodies), stub_closed.load(.acquire));
}

// ---------------------------------------------------------------------------------------------
// PR #135 regression: deterministic, sleep-free OpenBody.cancel on a stalled live socket
// ---------------------------------------------------------------------------------------------

const StallServer = struct {
    io: Io,
    listener: Io.net.Server,
    port: u16,
    headers_sent: Atomic = .init(0),
    peer_gone: Atomic = .init(0),
    thread: ?std.Thread = null,

    fn start(io: Io) !StallServer {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const listener = try addr.listen(io, .{ .mode = .stream, .protocol = .tcp });
        return .{ .io = io, .listener = listener, .port = listener.socket.address.getPort() };
    }

    fn spawn(self: *StallServer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Accepts one connection, sends headers announcing 4096 body bytes, then blocks in `read`
    /// until the client side goes away (no sleep, no polling).
    fn run(self: *StallServer) void {
        var stream = self.listener.accept(self.io) catch return;
        defer stream.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var wbuf: [512]u8 = undefined;
        var reader = stream.reader(self.io, &rbuf);
        var writer = stream.writer(self.io, &wbuf);
        var srv = std.http.Server.init(&reader.interface, &writer.interface);
        _ = srv.receiveHead() catch return;
        writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n") catch return;
        writer.interface.flush() catch return;
        self.headers_sent.store(1, .release);
        var sink: [64]u8 = undefined;
        while (true) {
            const n = reader.interface.readSliceShort(&sink) catch break;
            if (n == 0) break;
        }
        self.peer_gone.store(1, .release);
    }

    fn deinit(self: *StallServer) void {
        self.listener.deinit(self.io);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }
};

/// Wraps a real body so the reader signals right before delegating to the socket `read()`.
/// (`src/tauri/http/std_transport.zig` is outside Issue #89's scope, so no in-syscall hook exists.)
const SignalBody = struct {
    inner: http.Body,
    entered: Atomic = .init(0),

    fn read(ctx: ?*anyopaque, buf: []u8) http.TransportError!usize {
        const self: *SignalBody = @ptrCast(@alignCast(ctx.?));
        self.entered.store(1, .release);
        return self.inner.read(buf);
    }
    fn close(ctx: ?*anyopaque) void {
        const self: *SignalBody = @ptrCast(@alignCast(ctx.?));
        self.inner.close();
    }
    fn cancel(ctx: ?*anyopaque) void {
        const self: *SignalBody = @ptrCast(@alignCast(ctx.?));
        self.inner.cancel();
    }
    const vtable: http.Body.VTable = .{ .read = read, .close = close, .cancel = cancel };
};

const SignalTransport = struct {
    inner: http.Transport,
    body: SignalBody = undefined,

    fn send(ctx: ?*anyopaque, req: *const http.Request) http.TransportError!http.Response {
        const self: *SignalTransport = @ptrCast(@alignCast(ctx.?));
        var resp = try self.inner.vtable.send(self.inner.ctx, req);
        self.body = .{ .inner = resp.body };
        resp.body = .{ .ctx = &self.body, .vtable = &SignalBody.vtable };
        return resp;
    }
};

test "stress: closeBody unblocks a reader stalled inside a live socket read (deterministic, zero sleep)" {
    var server = try StallServer.start(testing.io);
    try server.spawn();
    defer server.deinit();

    var std_t = http.StdHttpTransport.init(testing.allocator, testing.io);
    std_t.block_private_hosts = false;
    defer std_t.deinit();
    var sig: SignalTransport = .{ .inner = std_t.transport() };

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/stall", .{server.port});
    var state = HttpState.init(testing.allocator, testing.io, .{ .ctx = &sig, .vtable = &.{ .send = SignalTransport.send } }, .{
        .allow = &.{url},
        .block_private_hosts = false,
    });
    defer state.deinit();

    const rid = try state.createRequest(.{ .url = url });
    var final_url: []u8 = &.{};
    const resp = try state.send(rid, &final_url);
    testing.allocator.free(final_url);
    const body_rid = try state.storeBody(resp);
    spinUntil(&server.headers_sent, 1);

    const Reader = struct {
        state: *HttpState,
        rid: u53,
        result: http.HttpError!usize = 0,
        fn run(c: *@This()) void {
            var buf: [64]u8 = undefined;
            c.result = c.state.readBody(c.rid, &buf);
        }
    };
    var rctx: Reader = .{ .state = &state, .rid = body_rid };
    const t = try std.Thread.spawn(.{}, Reader.run, .{&rctx});
    var joined = false;
    errdefer if (!joined) {
        _ = state.closeBody(body_rid) catch {};
        t.join();
    };
    // `entered` is set after readBody marked the body in-flight, so closeBody always takes the
    // cancel path regardless of whether the reader reached the syscall yet.
    spinUntil(&sig.body.entered, 1);

    try state.closeBody(body_rid);
    t.join();
    joined = true;

    if (rctx.result) |_| return error.TestUnexpectedResult else |err| switch (err) {
        error.Cancelled, error.BadResourceId => {},
        else => return err,
    }
    try testing.expectEqual(@as(u32, 0), state.openHandles());
    spinUntil(&server.peer_gone, 1);
}

// ---------------------------------------------------------------------------------------------
// Updater fixtures
// ---------------------------------------------------------------------------------------------

pub const new_bin = "NEW_V2_BINARY";
pub const old_bin = "OLD_V1_BINARY";

/// Signed manifest + artefact fixture (static buffers; lives for one test).
pub const UpdFx = struct {
    kp: std.crypto.sign.Ed25519.KeyPair,
    pub_buf: [64]u8 = undefined,
    sig_buf: [512]u8 = undefined,
    wrap_buf: [1024]u8 = undefined,
    manifest_buf: [2048]u8 = undefined,
    manifest: []const u8 = "",
    pubkey: []const u8 = "",

    pub fn init(self: *UpdFx) !void {
        self.kp = updater.verify.testKeyPair(7);
        self.pubkey = updater.verify.testMinisignPub(&self.pub_buf, self.kp, @splat(1));
        const text = try updater.verify.testMinisign(&self.sig_buf, self.kp, @splat(1), new_bin, "file:app");
        const sig = std.base64.standard.Encoder.encode(&self.wrap_buf, text);
        self.manifest = try std.fmt.bufPrint(&self.manifest_buf,
            \\{{"version":"1.3.0","platforms":{{"linux-x86_64":{{"url":"https://dl/app","signature":"{s}"}}}}}}
        , .{sig});
    }
};

/// Streaming mock transport; the first streamer waits until `gate_target` other calls finished.
pub const UpdTransport = struct {
    manifest: []const u8,
    gate_target: u32 = 0,
    finished: Atomic = .init(0),
    streams: Atomic = .init(0),

    pub fn transport(self: *UpdTransport) updater.Transport {
        return .{ .ctx = self, .vtable = &.{ .get = get, .get_stream = getStream } };
    }

    fn get(ctx: ?*anyopaque, a: std.mem.Allocator, url: []const u8, _: usize) updater.TransportError![]u8 {
        const self: *UpdTransport = @ptrCast(@alignCast(ctx.?));
        if (std.mem.endsWith(u8, url, "latest.json")) return a.dupe(u8, self.manifest);
        return a.dupe(u8, new_bin);
    }

    fn getStream(ctx: ?*anyopaque, _: []const u8, _: usize, sink: updater.ChunkSink) updater.UpdaterError!void {
        const self: *UpdTransport = @ptrCast(@alignCast(ctx.?));
        _ = self.streams.fetchAdd(1, .acq_rel);
        // Streaming in two chunks with the gate in between guarantees overlap with the losers.
        try sink.write(sink.ctx, new_bin[0..4]);
        spinUntil(&self.finished, self.gate_target);
        try sink.write(sink.ctx, new_bin[4..]);
    }
};

const UpdWorker = struct {
    state: *updater.UpdaterState,
    tr: *UpdTransport,
    start: *Atomic,
    ready: *Atomic,
    result: updater.UpdaterError!void = {},

    fn run(w: *UpdWorker) void {
        _ = w.ready.fetchAdd(1, .acq_rel);
        spinUntil(w.start, 1);
        w.result = w.state.downloadAndInstall();
        _ = w.tr.finished.fetchAdd(1, .acq_rel);
    }
};

fn readAll(io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(1 << 20));
}

test "stress: 8 concurrent downloadAndInstall -> exactly one install, backup keeps OLD_V1_BINARY" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_abs);
    const target = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "app.bin" });
    defer testing.allocator.free(target);
    const backup = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "app.bin.bak" });
    defer testing.allocator.free(backup);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.bin", .data = old_bin });

    var fx: UpdFx = undefined;
    try fx.init();
    const n = 8;
    var tr: UpdTransport = .{ .manifest = fx.manifest, .gate_target = n - 1 };
    var inst: updater.AtomicFileInstaller = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .target_path = target,
        .backup_path = backup,
        .make_executable = false,
    };
    var state = updater.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.2.0",
        .target = "linux-x86_64",
        .endpoints = &.{"https://cdn/latest.json"},
        .pubkey = fx.pubkey,
        .transport = tr.transport(),
        .installer = inst.installer(),
    });
    defer state.deinit();
    const info = (try state.check(testing.allocator)).?;
    info.deinit(testing.allocator);

    var start: Atomic = .init(0);
    var ready: Atomic = .init(0);
    var workers: [n]UpdWorker = undefined;
    var threads: [n]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        tr.finished.store(n, .release);
        start.store(1, .release);
        for (threads[0..spawned]) |t| t.join();
    }
    for (&workers, &threads) |*w, *t| {
        w.* = .{ .state = &state, .tr = &tr, .start = &start, .ready = &ready };
        t.* = try std.Thread.spawn(.{}, UpdWorker.run, .{w});
        spawned += 1;
    }
    spinUntil(&ready, n);
    start.store(1, .release);
    for (&threads) |*t| t.join();
    spawned = 0;

    var ok: u32 = 0;
    for (&workers) |*w| {
        if (w.result) |_| ok += 1 else |err| switch (err) {
            error.InstallInProgress, error.NoPendingUpdate => {},
            else => return err,
        }
    }
    try testing.expectEqual(@as(u32, 1), ok);
    try testing.expectEqual(@as(u32, 1), tr.streams.load(.acquire));

    const t_bytes = try readAll(testing.io, target);
    defer testing.allocator.free(t_bytes);
    try testing.expectEqualStrings(new_bin, t_bytes);
    const b_bytes = try readAll(testing.io, backup);
    defer testing.allocator.free(b_bytes);
    try testing.expectEqualStrings(old_bin, b_bytes);
}

const CountInstaller = struct {
    installed: Atomic = .init(0),

    fn installer(self: *CountInstaller) updater.Installer {
        return .{ .ctx = self, .install = install };
    }
    fn install(ctx: ?*anyopaque, bytes: []const u8, _: []const u8) updater.InstallError!void {
        const self: *CountInstaller = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.eql(u8, bytes, new_bin)) return error.InstallFailed;
        _ = self.installed.fetchAdd(1, .acq_rel);
    }
};

/// Non-streaming transport so `check` and the buffered install path are both exercised.
const BufTransport = struct {
    manifest: []const u8,
    fn get(ctx: ?*anyopaque, a: std.mem.Allocator, url: []const u8, _: usize) updater.TransportError![]u8 {
        const self: *BufTransport = @ptrCast(@alignCast(ctx.?));
        if (std.mem.endsWith(u8, url, "latest.json")) return a.dupe(u8, self.manifest);
        return a.dupe(u8, new_bin);
    }
};

const MixWorker = struct {
    state: *updater.UpdaterState,
    checker: bool,
    start: *Atomic,
    bad: *Atomic,
    ok_installs: *Atomic,

    fn run(w: *MixWorker) void {
        spinUntil(w.start, 1);
        for (0..25) |_| {
            if (w.checker) {
                const info = w.state.check(testing.allocator) catch {
                    _ = w.bad.fetchAdd(1, .acq_rel);
                    continue;
                };
                if (info) |i| i.deinit(testing.allocator);
            } else if (w.state.downloadAndInstall()) |_| {
                _ = w.ok_installs.fetchAdd(1, .acq_rel);
            } else |err| switch (err) {
                error.InstallInProgress, error.NoPendingUpdate => {},
                else => _ = w.bad.fetchAdd(1, .acq_rel),
            }
        }
    }
};

test "stress: concurrent UpdaterState.check vs downloadAndInstall stays consistent" {
    var fx: UpdFx = undefined;
    try fx.init();
    var bt: BufTransport = .{ .manifest = fx.manifest };
    var ci: CountInstaller = .{};
    var state = updater.UpdaterState.init(testing.allocator, testing.io, .{
        .current_version = "1.2.0",
        .target = "linux-x86_64",
        .endpoints = &.{"https://cdn/latest.json"},
        .pubkey = fx.pubkey,
        .transport = .{ .ctx = &bt, .vtable = &.{ .get = BufTransport.get } },
        .installer = ci.installer(),
    });
    defer state.deinit();
    (try state.check(testing.allocator)).?.deinit(testing.allocator);

    var start: Atomic = .init(0);
    var bad: Atomic = .init(0);
    var oks: Atomic = .init(0);
    var workers: [6]MixWorker = undefined;
    var threads: [6]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        start.store(1, .release);
        for (threads[0..spawned]) |t| t.join();
    }
    for (&workers, &threads, 0..) |*w, *t, i| {
        w.* = .{ .state = &state, .checker = i % 2 == 0, .start = &start, .bad = &bad, .ok_installs = &oks };
        t.* = try std.Thread.spawn(.{}, MixWorker.run, .{w});
        spawned += 1;
    }
    start.store(1, .release);
    for (&threads) |*t| t.join();
    spawned = 0;

    try testing.expectEqual(@as(u32, 0), bad.load(.acquire));
    try testing.expect(oks.load(.acquire) >= 1);
    try testing.expectEqual(oks.load(.acquire), ci.installed.load(.acquire));
}

// ---------------------------------------------------------------------------------------------
// FileSqlDriver
// ---------------------------------------------------------------------------------------------

const Value = tauri.sql.Value;

const SqlWorker = struct {
    drv: tauri.SqlDriver,
    t: i53,
    failed: *Atomic,

    fn run(w: *SqlWorker) void {
        w.body() catch {
            _ = w.failed.fetchAdd(1, .acq_rel);
        };
    }

    fn body(w: *SqlWorker) !void {
        const conn = try w.drv.vtable.open(w.drv.ctx, "stress.db");
        defer w.drv.vtable.close(w.drv.ctx, conn);
        for (0..10) |i| {
            const id: i53 = w.t * 100 + @as(i53, @intCast(i));
            _ = try w.drv.vtable.execute(w.drv.ctx, conn, "INSERT INTO items (id, name) VALUES (?, ?)", &.{ .{ .int = id }, .{ .text = "new" } });
            const up = try w.drv.vtable.execute(w.drv.ctx, conn, "UPDATE items SET name = 'upd' WHERE id = ?", &.{.{ .int = id }});
            if (up.rows_affected != 1) return error.RowIntegrity;
            const rs = try w.drv.vtable.select(w.drv.ctx, conn, testing.allocator, "SELECT id, name FROM items WHERE id = ?", &.{.{ .int = id }});
            defer rs.deinit(testing.allocator);
            if (rs.rows.len != 1 or rs.rows[0][0].int != id or !std.mem.eql(u8, rs.rows[0][1].text, "upd")) return error.RowIntegrity;
            if (i % 2 == 1) {
                const del = try w.drv.vtable.execute(w.drv.ctx, conn, "DELETE FROM items WHERE id = ?", &.{.{ .int = id }});
                if (del.rows_affected != 1) return error.RowIntegrity;
            }
        }
    }
};

test "stress: concurrent FileSqlDriver INSERT/UPDATE/SELECT/DELETE on one on-disk database" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var drv = tauri.FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
        defer drv.deinit();
        const d = drv.driver();
        const main_conn = try d.vtable.open(d.ctx, "stress.db");
        _ = try d.vtable.execute(d.ctx, main_conn, "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)", &.{});

        var failed: Atomic = .init(0);
        var workers: [4]SqlWorker = undefined;
        var threads: [4]std.Thread = undefined;
        var spawned: usize = 0;
        errdefer for (threads[0..spawned]) |t| t.join();
        for (&workers, &threads, 0..) |*w, *t, i| {
            w.* = .{ .drv = d, .t = @intCast(i), .failed = &failed };
            t.* = try std.Thread.spawn(.{}, SqlWorker.run, .{w});
            spawned += 1;
        }
        for (&threads) |*t| t.join();
        spawned = 0;
        try testing.expectEqual(@as(u32, 0), failed.load(.acquire));

        const rs = try d.vtable.select(d.ctx, main_conn, testing.allocator, "SELECT id FROM items ORDER BY id", &.{});
        defer rs.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 20), rs.rows.len);
        d.vtable.close(d.ctx, main_conn);
    }
    // A brand-new driver reads exactly the committed rows back from disk.
    var drv2 = tauri.FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv2.deinit();
    const d2 = drv2.driver();
    const c2 = try d2.vtable.open(d2.ctx, "stress.db");
    const rs2 = try d2.vtable.select(d2.ctx, c2, testing.allocator, "SELECT id FROM items", &.{});
    defer rs2.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 20), rs2.rows.len);
    d2.vtable.close(d2.ctx, c2);
}

// ---------------------------------------------------------------------------------------------
// ResourceTable
// ---------------------------------------------------------------------------------------------

const Res = struct { v: u64 };

const ResWorker = struct {
    table: *tauri.ResourceTable,
    shared: []const u53,
    closed_ok: *Atomic,
    failed: *Atomic,
    start: *Atomic,
    seed: u64,

    fn run(w: *ResWorker) void {
        spinUntil(w.start, 1);
        for (0..200) |i| {
            const rid = w.table.insertOwned(Res, .{ .v = w.seed + i }) catch {
                _ = w.failed.fetchAdd(1, .acq_rel);
                continue;
            };
            const c = w.table.getCopy(Res, rid) catch {
                _ = w.failed.fetchAdd(1, .acq_rel);
                continue;
            };
            if (c.v != w.seed + i) _ = w.failed.fetchAdd(1, .acq_rel);
            // Pointer only checked for non-null; never dereferenced outside the table lock (#96).
            _ = w.table.getPtr(Res, rid) catch {
                _ = w.failed.fetchAdd(1, .acq_rel);
            };
            w.table.closeRid(rid) catch {
                _ = w.failed.fetchAdd(1, .acq_rel);
            };
        }
        for (w.shared) |rid| {
            _ = w.table.getCopy(Res, rid) catch |e| if (e != error.BadResourceId) {
                _ = w.failed.fetchAdd(1, .acq_rel);
            };
            _ = w.table.getPtr(Res, rid) catch |e| if (e != error.BadResourceId) {
                _ = w.failed.fetchAdd(1, .acq_rel);
            };
            if (w.table.closeRid(rid)) |_| {
                _ = w.closed_ok.fetchAdd(1, .acq_rel);
            } else |e| if (e != error.BadResourceId) {
                _ = w.failed.fetchAdd(1, .acq_rel);
            }
        }
    }
};

test "stress: concurrent ResourceTable insert/getCopy/getPtr/closeRid closes each shared rid exactly once" {
    var table = tauri.ResourceTable.init(testing.allocator, testing.io);
    defer table.deinit();
    var shared: [64]u53 = undefined;
    for (&shared, 0..) |*s, i| s.* = try table.insertOwned(Res, .{ .v = i });

    var closed: Atomic = .init(0);
    var failed: Atomic = .init(0);
    var start: Atomic = .init(0);
    var workers: [4]ResWorker = undefined;
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        start.store(1, .release);
        for (threads[0..spawned]) |t| t.join();
    }
    for (&workers, &threads, 0..) |*w, *t, i| {
        w.* = .{ .table = &table, .shared = &shared, .closed_ok = &closed, .failed = &failed, .start = &start, .seed = i * 1_000_000 };
        t.* = try std.Thread.spawn(.{}, ResWorker.run, .{w});
        spawned += 1;
    }
    start.store(1, .release);
    for (&threads) |*t| t.join();
    spawned = 0;

    try testing.expectEqual(@as(u32, 0), failed.load(.acquire));
    try testing.expectEqual(@as(u32, 64), closed.load(.acquire));
    for (shared) |rid| try testing.expectError(error.BadResourceId, table.closeRid(rid));
}

// ---------------------------------------------------------------------------------------------
// BridgeHost
// ---------------------------------------------------------------------------------------------

const HostWorker = struct {
    bh: *z_ts.BridgeHost,
    t: usize,
    failed: *Atomic,

    fn run(w: *HostWorker) void {
        w.body() catch {
            _ = w.failed.fetchAdd(1, .acq_rel);
        };
    }

    fn body(w: *HostWorker) !void {
        const h = w.bh.host();
        var label_buf: [24]u8 = undefined;
        for (0..40) |i| {
            const label = try std.fmt.bufPrint(&label_buf, "w{d}-{d}", .{ w.t, i });
            const win = try h.createWindow(.{ .label = label, .title = "stress" });
            try h.setWindowTitle(win, "Renamed");
            try h.setWindowSize(win, .wh(300, 200));
            try h.setWindowPosition(win, .xy(10, 20));
            try h.applyWindowExtras(win, .{ .shadow = true });
            _ = try w.bh.emitEvent("stress", "{\"i\":1}");
            try h.closeWindow(win);
            if (h.closeWindow(win)) |_| return error.DoubleCloseAccepted else |e| if (e != error.WindowNotFound) return e;
        }
    }
};

test "stress: concurrent BridgeHost window mutations and emitEvent leave an empty store" {
    const srv = try bridge.BridgeServer.start(testing.allocator, testing.io, .{ .host = "127.0.0.1", .port = 0 });
    defer srv.stopAndDeinit();
    var bh = z_ts.BridgeHost.init(testing.allocator, testing.io, srv);
    defer bh.deinit();

    var failed: Atomic = .init(0);
    var workers: [4]HostWorker = undefined;
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer for (threads[0..spawned]) |t| t.join();
    for (&workers, &threads, 0..) |*w, *t, i| {
        w.* = .{ .bh = &bh, .t = i, .failed = &failed };
        t.* = try std.Thread.spawn(.{}, HostWorker.run, .{w});
        spawned += 1;
    }
    for (&threads) |*t| t.join();
    spawned = 0;

    try testing.expectEqual(@as(u32, 0), failed.load(.acquire));
    try testing.expectEqual(@as(u32, 0), bh.backing.windows.count());
}

comptime {
    _ = core;
}
