//! Thread-Safe Multi-Subscriber Server-Sent Events Broker (`src/bridge/sse.zig`).
//!
//! Broadcasts real-time server -> client frames (`eval`, `emit`, `window`, or arbitrary custom
//! event streams) to all connected SSE clients (`GET /__zts_events__`):
//! - Each subscriber gets a pre-sized `foundation.RingQueue(*SharedFrame)` so a slow tab cannot
//!   block RPC workers or trigger allocations under `SseHub.mu`.
//! - Formatted SSE frames are reference-counted (`SharedFrame`) and shared across all subscribers
//!   of a broadcast so `broadcastRawFrame` performs zero allocations while holding `self.mu`.
//! - Multi-line payloads are strictly formatted line-by-line (`data: ...\n`) per WHATWG SSE spec,
//!   preventing newline frame-injection vulnerabilities.
//! - `closeAll(io)` closes every subscriber queue AND calls `stream.shutdown(io, .both)` so
//!   blocking network writers unblock immediately with zero memory or socket leaks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const foundation = @import("zts_foundation");
const html_escape = foundation.html_escape;

/// Generational id of one connected browser tab. A tab that reconnects gets a new id, so a stale id
/// can never address the wrong stream.
pub const ClientId = foundation.Handle(.sse_client);

/// Pre-allocated per-subscriber SSE frame ring capacity. Pre-sizing in `subscribe()` bounds slow-tab
/// memory usage and guarantees `broadcastSharedFrame()` never allocates under `SseHub.mu`.
pub const default_queue_capacity: usize = 256;

/// Immutable reference-counted SSE wire frame shared across all subscribers of a single broadcast.
/// Stores header + payload in one contiguous allocation to avoid per-subscriber copies under lock.
pub const SharedFrame = struct {
    /// Atomic reference count. Starts at `1` for the creator and increments per enqueued subscriber.
    refs: std.atomic.Value(usize),
    /// Byte length of the formatted SSE payload stored immediately after this struct.
    len: usize,

    /// Allocates one contiguous `SharedFrame` containing a copy of `raw_frame` (`refs = 1`).
    pub fn create(allocator: Allocator, raw_frame: []const u8) Allocator.Error!*SharedFrame {
        const frame = try allocUninit(allocator, raw_frame.len);
        @memcpy(frame.payloadMut(), raw_frame);
        return frame;
    }

    /// Allocates one exact-sized `SharedFrame` and formats `event_name` + `data` directly into it.
    pub fn createFormatted(allocator: Allocator, event_name: []const u8, data: []const u8) Allocator.Error!*SharedFrame {
        const exact_len = formattedSseFrameLen(event_name, data);
        const frame = try allocUninit(allocator, exact_len);
        writeFormattedSseFrame(frame.payloadMut(), event_name, data);
        return frame;
    }

    /// Returns the immutable formatted SSE payload bytes.
    pub fn bytes(self: *const SharedFrame) []const u8 {
        const base: [*]const u8 = @ptrCast(self);
        return base[@sizeOf(SharedFrame) .. @sizeOf(SharedFrame) + self.len];
    }

    /// Increments the reference count for an additional subscriber.
    pub fn retain(self: *SharedFrame) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Decrements the reference count and frees the backing allocation when the last owner releases it.
    pub fn release(self: *SharedFrame, allocator: Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            const base: [*]align(@alignOf(SharedFrame)) u8 = @ptrCast(self);
            allocator.free(base[0 .. @sizeOf(SharedFrame) + self.len]);
        }
    }

    fn allocUninit(allocator: Allocator, payload_len: usize) Allocator.Error!*SharedFrame {
        const total = std.math.add(usize, @sizeOf(SharedFrame), payload_len) catch return error.OutOfMemory;
        const raw = try allocator.alignedAlloc(u8, .of(SharedFrame), total);
        const frame: *SharedFrame = @ptrCast(raw.ptr);
        frame.* = .{
            .refs = .init(1),
            .len = payload_len,
        };
        return frame;
    }

    fn payloadMut(self: *SharedFrame) []u8 {
        const base: [*]u8 = @ptrCast(self);
        return base[@sizeOf(SharedFrame) .. @sizeOf(SharedFrame) + self.len];
    }
};

/// One open `text/event-stream` connection: the socket, its pending refcounted frames, and the
/// metadata needed to close it cleanly. Frames are queued so a slow client cannot block `emit()`.
pub const ClientEntry = struct {
    /// Allocator that owns the queued frames and ring buffer.
    allocator: Allocator,
    /// Shared frames waiting to be written to `stream`.
    queue: foundation.RingQueue(*SharedFrame) = .empty,
    /// The client's socket, or `null` until the subscription is attached.
    stream: ?Io.net.Stream = null,

    /// Releases every queued frame reference and frees the ring buffer.
    pub fn deinit(self: *ClientEntry) void {
        const alloc = self.allocator;
        while (self.queue.buf.len > 0 and self.queue.len > 0) {
            const idx = self.queue.head & (self.queue.buf.len - 1);
            self.queue.buf[idx].release(alloc);
            self.queue.head +%= 1;
            self.queue.len -= 1;
        }
        self.queue.deinit(alloc);
    }
};

/// Computes the exact byte length of a formatted WHATWG SSE frame in a single pass.
pub fn formattedSseFrameLen(event_name: []const u8, data: []const u8) usize {
    var total: usize = 0;
    if (event_name.len > 0) {
        total += "event: ".len + 1; // "event: " + "\n"
        for (event_name) |c| {
            if (c != '\r' and c != '\n') total += 1;
        }
    }
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        total += "data: ".len + line.len + 1;
    }
    total += 1; // trailing blank line "\n"
    return total;
}

fn writeFormattedSseFrame(dst: []u8, event_name: []const u8, data: []const u8) void {
    var pos: usize = 0;
    if (event_name.len > 0) {
        @memcpy(dst[pos .. pos + "event: ".len], "event: ");
        pos += "event: ".len;
        for (event_name) |c| {
            if (c != '\r' and c != '\n') {
                dst[pos] = c;
                pos += 1;
            }
        }
        dst[pos] = '\n';
        pos += 1;
    }

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        @memcpy(dst[pos .. pos + "data: ".len], "data: ");
        pos += "data: ".len;
        @memcpy(dst[pos .. pos + line.len], line);
        pos += line.len;
        dst[pos] = '\n';
        pos += 1;
    }
    dst[pos] = '\n';
    pos += 1;
    std.debug.assert(pos == dst.len);
}

/// Formats an SSE frame (`event: <name>\ndata: <line1>\ndata: <line2>\n\n`), stripping `\r`/`\n` in
/// event names, in a single exact-sized allocation with zero growth reallocations.
pub fn formatSseFrameAlloc(allocator: Allocator, event_name: []const u8, data: []const u8) Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, formattedSseFrameLen(event_name, data));
    writeFormattedSseFrame(out, event_name, data);
    return out;
}

const NoAlloc = struct {
    fn alloc(_: *anyopaque, _: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
        return null;
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };
    const instance: Allocator = .{ .ptr = undefined, .vtable = &vtable };
};

/// The set of live SSE clients behind `emit()`. Thread-safe: the RPC handler runs on the event loop
/// while the HTTP server threads write to the sockets.
pub const SseHub = struct {
    /// Allocator that owns the client table and shared frames.
    allocator: Allocator,
    /// Guards `clients` and `closed`; publishing happens from any thread.
    mu: Io.Mutex = .init,
    /// Every connected page, keyed by a handle.
    clients: foundation.HandlePool(*ClientEntry, .sse_client) = .empty,
    /// Atomic mirror of `clients.count()` updated under `mu` for lock-free fast-path checks.
    subscriber_count: std.atomic.Value(usize) = .init(0),
    /// Set by `closeAll`; further publishes become no-ops.
    closed: bool = false,

    /// Creates an empty hub.
    pub fn init(allocator: Allocator) SseHub {
        return .{ .allocator = allocator };
    }

    /// Drops every client and releases all queued frame references.
    pub fn deinit(self: *SseHub) void {
        var it = self.clients.iterator();
        while (it.next()) |slot| {
            const entry = slot.value_ptr.*;
            entry.deinit();
            self.allocator.destroy(entry);
        }
        self.clients.deinit(self.allocator);
        self.subscriber_count.store(0, .release);
    }

    /// One attached client, handed out by `subscribe()`.
    pub const Subscription = struct {
        /// Generational client handle used to unsubscribe cleanly.
        id: ClientId,
        /// Owned client entry whose ring queue delivers shared frames.
        entry: *ClientEntry,
    };

    /// Registers a new SSE subscriber with a pre-sized frame ring and optional TCP stream handle.
    pub fn subscribe(self: *SseHub, io: Io, stream: ?Io.net.Stream) !Subscription {
        // Allocate the entry and pre-size its ring buffer BEFORE taking `self.mu`.
        const entry = try self.allocator.create(ClientEntry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{
            .allocator = self.allocator,
            .stream = stream,
        };
        errdefer entry.deinit();
        try entry.queue.ensureTotalCapacity(io, self.allocator, default_queue_capacity);

        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.closed) return error.Closed;

        const id = try self.clients.acquire(self.allocator, entry);
        self.subscriber_count.store(self.clients.count(), .release);
        return .{ .id = id, .entry = entry };
    }

    /// Removes and frees a subscriber queue when its HTTP stream disconnects.
    pub fn unsubscribe(self: *SseHub, io: Io, id: ClientId) void {
        var removed: ?*ClientEntry = null;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.clients.release(id)) |entry| {
                removed = entry;
                self.subscriber_count.store(self.clients.count(), .release);
            } else |_| {}
        }
        if (removed) |entry| {
            entry.deinit();
            self.allocator.destroy(entry);
        }
    }

    /// Returns whether at least one SSE client is currently subscribed without taking `mu`.
    pub inline fn hasSubscribers(self: *const SseHub) bool {
        return self.subscriber_count.load(.acquire) > 0;
    }

    /// How many pages are currently connected.
    pub fn subscriberCount(self: *const SseHub, io: Io) u32 {
        _ = io;
        return @intCast(self.subscriber_count.load(.acquire));
    }

    /// Enqueues an already-allocated `SharedFrame` to every connected subscriber with ZERO heap
    /// allocations under `self.mu`. Stalled subscribers whose fixed ring is full are skipped.
    pub fn broadcastSharedFrame(self: *SseHub, io: Io, frame: *SharedFrame) usize {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.closed) return 0;

        var delivered: usize = 0;
        var it = self.clients.iterator();
        while (it.next()) |slot| {
            const entry = slot.value_ptr.*;
            frame.retain();
            _ = entry.queue.push(NoAlloc.instance, io, frame) catch {
                frame.release(self.allocator);
                continue;
            };
            delivered += 1;
        }
        return delivered;
    }

    /// Broadcasts a pre-formatted SSE frame to every connected subscriber.
    /// Allocates one shared refcounted buffer outside `self.mu`; performs zero allocations under lock.
    pub fn broadcastRawFrame(self: *SseHub, io: Io, frame: []const u8) Allocator.Error!usize {
        if (!self.hasSubscribers()) return 0;
        const shared = try SharedFrame.create(self.allocator, frame);
        defer shared.release(self.allocator);
        return self.broadcastSharedFrame(io, shared);
    }

    /// Broadcasts a custom SSE event (`event: <event_type>\ndata: ...\n\n`).
    pub fn publishRaw(self: *SseHub, io: Io, event_type: []const u8, data: []const u8) Allocator.Error!usize {
        if (!self.hasSubscribers()) return 0;
        const shared = try SharedFrame.createFormatted(self.allocator, event_type, data);
        defer shared.release(self.allocator);
        return self.broadcastSharedFrame(io, shared);
    }

    /// Broadcasts a structured `emit` event (`event: emit\ndata: {"event":"...","payload":...}\n\n`).
    pub fn publishEmit(self: *SseHub, io: Io, event_name: []const u8, raw_json_payload: []const u8) Allocator.Error!usize {
        if (!self.hasSubscribers()) return 0;
        var json_buf: std.ArrayList(u8) = .empty;
        defer json_buf.deinit(self.allocator);

        var aw: Io.Writer.Allocating = .fromArrayList(self.allocator, &json_buf);
        aw.writer.writeAll("{\"event\":") catch return error.OutOfMemory;
        html_escape.writeJsonString(&aw.writer, event_name, true) catch return error.OutOfMemory;
        aw.writer.writeAll(",\"payload\":") catch return error.OutOfMemory;
        aw.writer.writeAll(if (raw_json_payload.len > 0) raw_json_payload else "null") catch return error.OutOfMemory;
        aw.writer.writeAll("}") catch return error.OutOfMemory;
        json_buf = aw.toArrayList();

        return self.publishRaw(io, "emit", json_buf.items);
    }

    /// Broadcasts an `eval` JavaScript execution command (`event: eval\ndata: {"script":"..."}\n\n`).
    pub fn publishEval(self: *SseHub, io: Io, js_source: []const u8) Allocator.Error!usize {
        if (!self.hasSubscribers()) return 0;
        var json_buf: std.ArrayList(u8) = .empty;
        defer json_buf.deinit(self.allocator);

        var aw: Io.Writer.Allocating = .fromArrayList(self.allocator, &json_buf);
        aw.writer.writeAll("{\"script\":") catch return error.OutOfMemory;
        html_escape.writeJsonString(&aw.writer, js_source, true) catch return error.OutOfMemory;
        aw.writer.writeAll("}") catch return error.OutOfMemory;
        json_buf = aw.toArrayList();

        return self.publishRaw(io, "eval", json_buf.items);
    }

    /// Broadcasts a window state mutation (e.g. `document.title` update) to browser tabs.
    pub fn publishWindowTitle(self: *SseHub, io: Io, title: []const u8) Allocator.Error!usize {
        if (!self.hasSubscribers()) return 0;
        var json_buf: std.ArrayList(u8) = .empty;
        defer json_buf.deinit(self.allocator);

        var aw: Io.Writer.Allocating = .fromArrayList(self.allocator, &json_buf);
        aw.writer.writeAll("{\"title\":") catch return error.OutOfMemory;
        html_escape.writeJsonString(&aw.writer, title, true) catch return error.OutOfMemory;
        aw.writer.writeAll("}") catch return error.OutOfMemory;
        json_buf = aw.toArrayList();

        return self.publishRaw(io, "window", json_buf.items);
    }

    /// Closes all active subscriber queues AND shuts down their sockets to unblock writers immediately.
    pub fn closeAll(self: *SseHub, io: Io) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.closed = true;

        var it = self.clients.iterator();
        while (it.next()) |slot| {
            const entry = slot.value_ptr.*;
            entry.queue.close(io);
            if (entry.stream) |s| {
                s.shutdown(io, .both) catch {};
            }
        }
    }
};

test "SseHub shares one refcounted SharedFrame across subscribers with zero leaks" {
    var hub = SseHub.init(testing.allocator);
    defer hub.deinit();
    try testing.expect(!hub.hasSubscribers());

    const sub1 = try hub.subscribe(testing.io, null);
    const sub2 = try hub.subscribe(testing.io, null);
    try testing.expect(hub.hasSubscribers());
    try testing.expectEqual(@as(u32, 2), hub.subscriberCount(testing.io));

    const n = try hub.publishRaw(testing.io, "telemetry\r\nevil", "line1\r\nline2");
    try testing.expectEqual(@as(usize, 2), n);

    const f1 = sub1.entry.queue.tryPop(testing.io).?;
    const f2 = sub2.entry.queue.tryPop(testing.io).?;
    // Both subscribers receive the exact same shared frame allocation.
    try testing.expectEqual(f1, f2);
    try testing.expectEqualStrings("event: telemetryevil\ndata: line1\ndata: line2\n\n", f1.bytes());

    f1.release(testing.allocator);
    // f2 must remain valid after f1 releases its reference.
    try testing.expectEqualStrings("event: telemetryevil\ndata: line1\ndata: line2\n\n", f2.bytes());
    f2.release(testing.allocator);

    // Unsubscribing sub2 while it still has unread queued frames MUST release all unread refs cleanly!
    try testing.expectEqual(@as(usize, 2), try hub.publishRaw(testing.io, "ping", "unread"));
    hub.unsubscribe(testing.io, sub2.id);
    try testing.expect(hub.hasSubscribers());
    const remaining = sub1.entry.queue.tryPop(testing.io).?;
    try testing.expectEqualStrings("event: ping\ndata: unread\n\n", remaining.bytes());
    remaining.release(testing.allocator);
    hub.unsubscribe(testing.io, sub1.id);
    try testing.expect(!hub.hasSubscribers());
    try testing.expectEqual(@as(u32, 0), hub.subscriberCount(testing.io));
}

test "formatSseFrameAlloc pre-sizes in one allocation and SseHub does zero allocs when idle or under lock" {
    const CountingAlloc = struct {
        backing: Allocator,
        allocs: usize = 0,
        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = a,
                .resize = r,
                .remap = rm,
                .free = f,
            } };
        }
        fn a(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn r(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(buf, alignment, new_len, ret_addr);
        }
        fn rm(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(buf, alignment, new_len, ret_addr);
        }
        fn f(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(buf, alignment, ret_addr);
        }
    };

    var counter: CountingAlloc = .{ .backing = testing.allocator };
    const formatted = try formatSseFrameAlloc(counter.allocator(), "custom\r\n", "a\nb\r\nc");
    defer counter.allocator().free(formatted);
    try testing.expectEqual(@as(usize, 1), counter.allocs);
    try testing.expectEqualStrings("event: custom\ndata: a\ndata: b\ndata: c\n\n", formatted);

    // Zero-subscriber publish paths must perform 0 allocations.
    var idle_hub = SseHub.init(testing.failing_allocator);
    defer idle_hub.deinit();
    try testing.expectEqual(@as(usize, 0), try idle_hub.broadcastRawFrame(testing.io, "data: hi\n\n"));
    try testing.expectEqual(@as(usize, 0), try idle_hub.publishRaw(testing.io, "x", "y"));
    try testing.expectEqual(@as(usize, 0), try idle_hub.publishEmit(testing.io, "e", "{}"));
    try testing.expectEqual(@as(usize, 0), try idle_hub.publishEval(testing.io, "1+1"));
    try testing.expectEqual(@as(usize, 0), try idle_hub.publishWindowTitle(testing.io, "t"));

    // Broadcast to N subscribers allocates exactly 1 SharedFrame outside lock, 0 under lock,
    // and drops cleanly once a stalled subscriber fills default_queue_capacity.
    var hub = SseHub.init(counter.allocator());
    defer hub.deinit();
    const s1 = try hub.subscribe(testing.io, null);
    defer hub.unsubscribe(testing.io, s1.id);
    const s2 = try hub.subscribe(testing.io, null);
    defer hub.unsubscribe(testing.io, s2.id);

    const before_bcast = counter.allocs;
    const shared = try SharedFrame.createFormatted(counter.allocator(), "tick", "1");
    defer shared.release(counter.allocator());
    try testing.expectEqual(@as(usize, 1), counter.allocs - before_bcast);

    const before_lock = counter.allocs;
    try testing.expectEqual(@as(usize, 2), hub.broadcastSharedFrame(testing.io, shared));
    try testing.expectEqual(@as(usize, 0), counter.allocs - before_lock);

    // Fill s1/s2 past default_queue_capacity: extra frames drop without growing or leaking.
    for (0..default_queue_capacity + 8) |_| {
        _ = hub.broadcastSharedFrame(testing.io, shared);
    }
    try testing.expectEqual(default_queue_capacity, s1.entry.queue.count(testing.io));
    try testing.expectEqual(@as(usize, 0), counter.allocs - before_lock);
}
