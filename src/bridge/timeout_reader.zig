//! Deadline-Enforced Socket Stream Reader (`src/bridge/timeout_reader.zig`).
//!
//! Wraps `std.Io.net.Stream` as a `std.Io.Reader` with configurable absolute deadlines for
//! non-SSE HTTP/1.1 connections (mitigating Slowloris partial headers/bodies and idle Keep-Alive
//! socket exhaustion) in pure Zig (`link_libc = false`):
//! - On POSIX targets (Linux / macOS), every socket read runs through `Io.operateTimeout` with
//!   the active deadline so `poll()` wakes on either incoming bytes, peer EOF, `shutdown()`, or
//!   deadline expiry without spawning extra threads.
//! - On Windows, `std.Io.Threaded` returns `error.ConcurrencyUnavailable` for `.net_read`
//!   timeouts, so `BridgeServer` pairs this reader with a zero-idle-wakeup deadline watchdog that
//!   unblocks expired sockets via `abortiveDisconnect(io, stream)`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;

/// Forces an immediate abortive disconnect (`AFD.PARTIAL_DISCONNECT` with `ABORTIVE = true` on
/// Windows, falling back to `stream.shutdown(io, .both)`) so blocking socket reads wake
/// immediately without holding `BridgeServer.conn_mu` across kernel I/O.
pub fn abortiveDisconnect(io: Io, stream: Io.net.Stream) void {
    if (comptime builtin.os.tag == .windows) {
        // Graceful shutdown (SEND|RECEIVE) sends FIN to the peer without aborting an
        // already-pending Windows AFD RECEIVE IRP when the peer stays silent; use an
        // abortive disconnect so netReadWindows wakes immediately with ConnectionResetByPeer.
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

/// `std.Io.Reader` adapter over `Io.net.Stream` that enforces an optional monotonic read deadline.
pub const TimeoutStreamReader = struct {
    /// IO reactor executing socket reads and deadline checks.
    io: Io,
    /// Reader interface passed to `std.http.Server.init`.
    interface: Io.Reader,
    /// Underlying TCP stream.
    stream: Io.net.Stream,
    /// Active monotonic deadline (`null` disables read timeouts, e.g. for SSE streams).
    deadline: ?Io.Clock.Timestamp = null,
    /// Underlying read or timeout error recorded when `readVec` returns `error.ReadFailed`.
    err: ?Error = null,

    /// Errors surfaced via `err` when `interface` returns `error.ReadFailed`.
    pub const Error = Io.Operation.NetRead.Error || Io.OperateTimeoutError;

    const max_iovecs_len = 8;

    /// Initializes a deadline-aware reader backed by caller-owned `buffer`.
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

    /// Sets an absolute deadline `timeout_ms` from now (`0` clears the deadline) and returns it.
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

    /// Disables the active read deadline (used when upgrading a connection to long-lived SSE).
    pub fn clearTimeout(self: *TimeoutStreamReader) void {
        self.deadline = null;
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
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
                // Reject trickle attacks immediately once the overall request deadline has elapsed.
                if (deadline.durationFromNow(io).raw.nanoseconds <= 0) {
                    r.err = error.Timeout;
                    return error.ReadFailed;
                }
                if (builtin.os.tag != .windows) {
                    break :blk io.operateTimeout(op, .{ .deadline = deadline }) catch |err| switch (err) {
                        error.ConcurrencyUnavailable => io.operate(op) catch |op_err| {
                            r.err = op_err;
                            return error.ReadFailed;
                        },
                        else => {
                            r.err = err;
                            return error.ReadFailed;
                        },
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
        if (read_res.data_len == 0) {
            return error.EndOfStream;
        }
        if (read_res.data_len > data_size) {
            r.interface.end += read_res.data_len - data_size;
            return data_size;
        }
        return read_res.data_len;
    }
};

test "TimeoutStreamReader fails immediately with error.Timeout when deadline already elapsed" {
    const dummy_stream: Io.net.Stream = .{ .socket = .{
        .handle = undefined,
        .address = .{ .ip4 = .loopback(0) },
    } };
    var buf: [64]u8 = undefined;
    var reader = TimeoutStreamReader.init(dummy_stream, testing.io, &buf);
    const now = Io.Clock.Timestamp.now(testing.io, .awake);
    reader.deadline = .{
        .raw = now.raw.subDuration(.fromMilliseconds(1)),
        .clock = .awake,
    };

    var out: [16]u8 = undefined;
    try testing.expectError(error.ReadFailed, reader.interface.readSliceShort(&out));
    try testing.expectEqual(@as(?TimeoutStreamReader.Error, error.Timeout), reader.err);
}
