//! Ordered Streaming `Channel(T)` for Tauri v2 IPC (`src/tauri/channel.zig`).
//!
//! Wire format matches `@tauri-apps/api/core` `Channel<T>` (`vendor/tauri/packages/api/src/core.ts`):
//! - Frontend passes `"__CHANNEL__:<callback_id>"` in JSON RPC arguments.
//! - Backend decodes `Channel(T)` with **zero heap allocations** (`decodeZtsJson`).
//! - Each `send()` assigns a monotonically increasing 0-based `index` (`atomic.Value(u32)`) and evaluates:
//!   `window.__TAURI_INTERNALS__.runCallback(<id>,{"index":<index>,"message":<payload>});`
//!   so out-of-order deliveries are re-ordered deterministically on the JS side.
//! - `close()` emits `window.__TAURI_INTERNALS__.runCallback(<id>,{"end":true,"index":<count>});`
//!   so `@tauri-apps/api` unregisters the callback from `window.__TAURI_INTERNALS__.callbacks` with zero leaks.
//!
//! Two-tier delivery (mirrors upstream `plugin:__TAURI_CHANNEL__|fetch`):
//! - JSON payloads smaller than `inline_threshold` (4 KiB) are pushed inline through `evalJs`.
//! - Large JSON payloads and raw binary chunks (`sendBytes`) are parked in a thread-safe
//!   `ChannelFetchQueue`; only a tiny trigger script
//!   `window.__TAURI_INTERNALS__.channelFetch(<id>,<index>,<fetch_id>,"json"|"bytes");` is evaluated,
//!   and the page pulls the bytes via `invoke("plugin:__TAURI_CHANNEL__|fetch")` as
//!   `application/octet-stream`, avoiding huge `evalJs` strings and base64 inflation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("zts_core");
const rpc = @import("zts_rpc");

/// Wire marker of a `Channel<T>` handle: the JS side passes `"__CHANNEL__:<id>"` in the command
/// arguments, and the engine turns it back into a native send/receive pair.
pub const channel_prefix = "__CHANNEL__:";

/// `Channel<T>` failures: the host could not deliver, the payload failed to encode, or the channel
/// was closed by the receiver.
pub const ChannelError = core.HostError || rpc.EncodeError || error{
    MissingHostContext,
    ChannelClosed,
};

/// Serialized JSON payloads at or above this size (bytes) go through `ChannelFetchQueue`
/// instead of being inlined into an `evalJs` script.
pub const inline_threshold: usize = 4 * 1024;

/// How the JS fetch helper should interpret a queued payload.
pub const PayloadKind = enum {
    /// UTF-8 JSON text; the page `JSON.parse`s it before delivery.
    json,
    /// Raw bytes; the page receives a `Uint8Array`.
    bytes,
};

/// Thread-safe store of channel payloads waiting for `plugin:__TAURI_CHANNEL__|fetch`.
/// Each entry is fetched exactly once; leftovers are freed by `deinit`.
pub const ChannelFetchQueue = struct {
    /// Owns every queued payload copy.
    allocator: Allocator,
    /// IO reactor used by `mu`.
    io: std.Io,
    /// Guards `entries` and `next_id`.
    mu: std.Io.Mutex = .init,
    /// Pending payloads keyed by fetch id.
    entries: std.AutoHashMapUnmanaged(u32, []u8) = .empty,
    /// Next fetch id to hand out (never `0`).
    next_id: u32 = 1,

    /// Creates an empty queue.
    pub fn init(allocator: Allocator, io: std.Io) ChannelFetchQueue {
        return .{ .allocator = allocator, .io = io };
    }

    /// Frees every payload that was never fetched.
    pub fn deinit(self: *ChannelFetchQueue) void {
        var it = self.entries.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Copies `bytes` into the queue and returns the fetch id the page must request.
    pub fn push(self: *ChannelFetchQueue, bytes: []const u8) Allocator.Error!u32 {
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        return self.pushOwned(copy);
    }

    /// Takes ownership of `owned` (allocated with `self.allocator`) and returns its fetch id.
    /// On error the caller still owns `owned`.
    pub fn pushOwned(self: *ChannelFetchQueue, owned: []u8) Allocator.Error!u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var id = self.next_id;
        while (id == 0 or self.entries.contains(id)) id +%= 1;
        try self.entries.put(self.allocator, id, owned);
        self.next_id = id +% 1;
        return id;
    }

    /// Removes the payload for `id` and returns it as `OwnedBytes` (freed by the response), or
    /// `null` if the id is unknown or was already fetched.
    pub fn take(self: *ChannelFetchQueue, id: u32) ?core.OwnedBytes {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const kv = self.entries.fetchRemove(id) orelse return null;
        if (kv.value.len == 0) {
            self.allocator.free(kv.value);
            return .empty;
        }
        return core.OwnedBytes.fromOwnedSlice(self.allocator, kv.value);
    }

    /// Number of payloads still waiting to be fetched.
    pub fn pending(self: *ChannelFetchQueue) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.entries.count();
    }
};

/// `plugin:__TAURI_CHANNEL__|fetch` failures.
pub const FetchError = error{
    /// Neither `{"id":N}` nor a `Tauri-Channel-Id` header named a payload.
    MissingChannelId,
    /// The id is unknown or its payload was already fetched.
    UnknownChannelFetchId,
};

/// Built-in `plugin:__TAURI_CHANNEL__|*` RPC namespace serving queued channel payloads.
pub const ChannelCommands = struct {
    /// Every command in this namespace starts with this prefix.
    pub const rpc_prefix = "plugin:__TAURI_CHANNEL__|";
    /// The state type `zts_rpc` resolves per app.
    pub const RpcState = ChannelFetchQueue;

    /// `plugin:__TAURI_CHANNEL__|fetch` — pops the queued payload as `application/octet-stream`.
    /// The id comes from `{"id":N}` or, like upstream Tauri, from the `Tauri-Channel-Id` header.
    pub fn fetch(
        ctx: *rpc.Ctx,
        queue: *ChannelFetchQueue,
        args: struct { id: ?u32 = null },
    ) FetchError!core.OwnedBytes {
        const id = args.id orelse blk: {
            const raw = ctx.header("Tauri-Channel-Id") orelse return error.MissingChannelId;
            break :blk std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t"), 10) catch
                return error.MissingChannelId;
        };
        return queue.take(id) orelse error.UnknownChannelFetchId;
    }
};

/// Parses a JSON-encoded string literal `"__CHANNEL__:<u32>"` or bare slice `__CHANNEL__:<u32>`.
pub fn parseChannelWire(raw_slice: []const u8) rpc.DecodeError!u32 {
    var inner = std.mem.trim(u8, raw_slice, " \t\r\n");
    if (inner.len >= 2 and inner[0] == '"' and inner[inner.len - 1] == '"') {
        inner = inner[1 .. inner.len - 1];
    } else {
        return error.UnexpectedToken;
    }

    if (!std.mem.startsWith(u8, inner, channel_prefix)) {
        return error.UnexpectedToken;
    }
    const digits = inner[channel_prefix.len..];
    if (digits.len == 0) return error.InvalidNumber;
    for (digits) |ch| {
        if (!std.ascii.isDigit(ch)) return error.InvalidNumber;
    }
    return std.fmt.parseInt(u32, digits, 10) catch |err| switch (err) {
        error.Overflow => error.Overflow,
        error.InvalidCharacter => error.InvalidNumber,
    };
}

/// Typed server-to-client streaming channel compatible with Both `@tauri-apps/api/core` `Channel<T>`
/// and `zts_rpc.tsgen` generated TypeScript bindings.
pub fn Channel(comptime T: type) type {
    comptime rpc.assertValidRpcType(T);

    return struct {
        callback_id: u32,
        next_index: u32 = 0,
        closed: bool = false,

        pub const MessageType = T;

        /// Structural TypeScript type accepting `new Channel<T>()` from `@tauri-apps/api/core` with strict payload checking!
        pub const zts_ts_type: []const u8 =
            "{ readonly id: number; readonly onmessage: (response: " ++ rpc.tsgen.renderTsTypeComptime(T, false) ++ ") => void; toJSON(): string }";

        pub fn init(callback_id: u32) @This() {
            return .{ .callback_id = callback_id };
        }

        /// Zero-allocation custom wire hook invoked directly by `zts_rpc.codec`.
        pub fn decodeZtsJson(_: Allocator, raw_slice: []const u8) rpc.DecodeError!@This() {
            const id = try parseChannelWire(raw_slice);
            return .{ .callback_id = id };
        }

        pub fn writeJson(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("\"{s}{d}\"", .{ channel_prefix, self.callback_id });
        }

        /// Sends one typed message along this channel via an explicit `(host, window_id, scratch)`.
        pub fn send(
            self: *@This(),
            host: core.Host,
            window_id: core.WindowId,
            scratch: Allocator,
            value: T,
        ) ChannelError!void {
            if (self.closed) return error.ChannelClosed;
            const idx = self.next_index;
            self.next_index += 1;

            var aw: std.Io.Writer.Allocating = .init(scratch);
            defer aw.deinit();

            aw.writer.print(
                "window.__TAURI_INTERNALS__.runCallback({d},{{\"index\":{d},\"message\":",
                .{ self.callback_id, idx },
            ) catch return error.OutOfMemory;

            try rpc.encodeWithOptions(&aw.writer, value, .{ .html_safe = true });

            aw.writer.writeAll("});") catch return error.OutOfMemory;
            try host.evalJs(window_id, aw.written());
        }

        /// Two-tier send: payloads encoding to fewer than `inline_threshold` bytes are inlined like
        /// `send`; larger ones are parked in `queue` and fetched by the page via
        /// `plugin:__TAURI_CHANNEL__|fetch`.
        pub fn sendWithQueue(
            self: *@This(),
            host: core.Host,
            window_id: core.WindowId,
            scratch: Allocator,
            queue: *ChannelFetchQueue,
            value: T,
        ) ChannelError!void {
            if (self.closed) return error.ChannelClosed;

            var aw: std.Io.Writer.Allocating = .init(scratch);
            defer aw.deinit();
            try rpc.encodeWithOptions(&aw.writer, value, .{ .html_safe = true });
            const json = aw.written();

            if (json.len < inline_threshold) {
                const idx = self.next_index;
                self.next_index += 1;
                const js = std.fmt.allocPrint(
                    scratch,
                    "window.__TAURI_INTERNALS__.runCallback({d},{{\"index\":{d},\"message\":{s}}});",
                    .{ self.callback_id, idx, json },
                ) catch return error.OutOfMemory;
                defer scratch.free(js);
                return host.evalJs(window_id, js);
            }
            return self.enqueue(host, window_id, queue, json, .json);
        }

        /// Streams one raw binary chunk: always queued, delivered to JS as a `Uint8Array`.
        pub fn sendBytes(
            self: *@This(),
            host: core.Host,
            window_id: core.WindowId,
            queue: *ChannelFetchQueue,
            bytes: []const u8,
        ) ChannelError!void {
            if (self.closed) return error.ChannelClosed;
            return self.enqueue(host, window_id, queue, bytes, .bytes);
        }

        /// `sendWithQueue` for handlers receiving `ctx: *rpc.Ctx` with `core.CallContext` attached.
        pub fn sendWithQueueCtx(self: *@This(), ctx: *rpc.Ctx, queue: *ChannelFetchQueue, value: T) ChannelError!void {
            const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;
            return self.sendWithQueue(call_ctx.host, call_ctx.window_id, ctx.scratch, queue, value);
        }

        /// `sendBytes` for handlers receiving `ctx: *rpc.Ctx` with `core.CallContext` attached.
        pub fn sendBytesCtx(self: *@This(), ctx: *rpc.Ctx, queue: *ChannelFetchQueue, bytes: []const u8) ChannelError!void {
            const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;
            return self.sendBytes(call_ctx.host, call_ctx.window_id, queue, bytes);
        }

        fn enqueue(
            self: *@This(),
            host: core.Host,
            window_id: core.WindowId,
            queue: *ChannelFetchQueue,
            bytes: []const u8,
            kind: PayloadKind,
        ) ChannelError!void {
            const fetch_id = try queue.push(bytes);
            const idx = self.next_index;
            var buf: [192]u8 = undefined;
            const js = std.fmt.bufPrint(
                &buf,
                "window.__TAURI_INTERNALS__.channelFetch({d},{d},{d},\"{s}\");",
                .{ self.callback_id, idx, fetch_id, @tagName(kind) },
            ) catch unreachable;
            host.evalJs(window_id, js) catch |err| {
                // Nobody will ever fetch it: drop the payload instead of leaking it.
                if (queue.take(fetch_id)) |owned| {
                    var o = owned;
                    o.deinit();
                }
                return err;
            };
            self.next_index += 1;
        }

        /// Convenience helper for RPC command handlers receiving `ctx: *rpc.Ctx` with `core.CallContext` attached.
        pub fn sendCtx(self: *@This(), ctx: *rpc.Ctx, value: T) ChannelError!void {
            const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;
            return self.send(call_ctx.host, call_ctx.window_id, ctx.scratch, value);
        }

        /// Emits the end-of-stream marker `{"end":true,"index":<count>}` so `@tauri-apps/api` cleans up `callbacks`.
        pub fn close(
            self: *@This(),
            host: core.Host,
            window_id: core.WindowId,
            _: Allocator,
        ) ChannelError!void {
            if (self.closed) return;
            self.closed = true;
            var end_buf: [128]u8 = undefined;
            const end_js = std.fmt.bufPrint(
                &end_buf,
                "window.__TAURI_INTERNALS__.runCallback({d},{{\"end\":true,\"index\":{d}}});",
                .{ self.callback_id, self.next_index },
            ) catch unreachable;
            try host.evalJs(window_id, end_js);
        }

        pub fn closeCtx(self: *@This(), ctx: *rpc.Ctx) ChannelError!void {
            const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;
            return self.close(call_ctx.host, call_ctx.window_id, ctx.scratch);
        }
    };
}

test "Channel(T) decodes __CHANNEL__:<id> with 0 heap allocations and streams indexed frames + end marker" {
    const Progress = struct {
        step: u32,
        note: []const u8,
    };

    const parsed = try rpc.decode(struct {
        url: []const u8,
        on_event: Channel(Progress),
    }, testing.failing_allocator, "{\"url\":\"https://example.com\",\"onEvent\":\"__CHANNEL__:9042\"}");
    defer parsed.deinit();

    try testing.expectEqual(@as(u32, 9042), parsed.value.on_event.callback_id);

    // Invalid wire formats are deterministically rejected
    try testing.expectError(error.UnexpectedToken, parseChannelWire("\"not_a_channel:1\""));
    try testing.expectError(error.InvalidNumber, parseChannelWire("\"__CHANNEL__:abc\""));
    try testing.expectError(error.Overflow, parseChannelWire("\"__CHANNEL__:99999999999\""));

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .title = "ChanTest" });

    var ch = parsed.value.on_event;
    try ch.send(rec.host(), win, testing.allocator, .{ .step = 1, .note = "init" });
    try ch.send(rec.host(), win, testing.allocator, .{ .step = 2, .note = "</script>" });
    try ch.close(rec.host(), win, testing.allocator);

    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(9042,{\"index\":0,\"message\":{\"step\":1,\"note\":\"init\"}});",
        rec.eval_log.items[0],
    );
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(9042,{\"index\":1,\"message\":{\"step\":2,\"note\":\"\\u003c/script\\u003e\"}});",
        rec.eval_log.items[1],
    );
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(9042,{\"end\":true,\"index\":2});",
        rec.eval_log.items[2],
    );
}

test "M6-17: small JSON stays inline, large JSON is queued and fetched exactly once" {
    const Msg = struct { text: []const u8 };
    const S = rpc.Schema(.{ .chan = ChannelCommands });

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .title = "Q" });

    var queue = ChannelFetchQueue.init(testing.allocator, testing.io);
    defer queue.deinit();
    var bound = S.bind(.{ .chan = &queue });

    var ch = Channel(Msg).init(7);
    try ch.sendWithQueue(rec.host(), win, testing.allocator, &queue, .{ .text = "hi" });
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(7,{\"index\":0,\"message\":{\"text\":\"hi\"}});",
        rec.eval_log.items[0],
    );
    try testing.expectEqual(@as(usize, 0), queue.pending());

    const big = try testing.allocator.alloc(u8, inline_threshold);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    try ch.sendWithQueue(rec.host(), win, testing.allocator, &queue, .{ .text = big });
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.channelFetch(7,1,1,\"json\");",
        rec.eval_log.items[1],
    );
    try testing.expectEqual(@as(usize, 1), queue.pending());

    var res = bound.handler().invoke(testing.allocator, testing.io, "plugin:__TAURI_CHANNEL__|fetch", "{\"id\":1}");
    defer res.deinit();
    try testing.expectEqual(.ok, res.status);
    try testing.expectEqualStrings("application/octet-stream", res.content_type);
    try testing.expect(std.mem.startsWith(u8, res.body.slice(), "{\"text\":\"aaaa"));
    try testing.expectEqual(inline_threshold + "{\"text\":\"\"}".len, res.body.slice().len);
    try testing.expectEqual(@as(usize, 0), queue.pending());

    // Double fetch and unknown ids are deterministic errors.
    var again = bound.handler().invoke(testing.allocator, testing.io, "plugin:__TAURI_CHANNEL__|fetch", "{\"id\":1}");
    defer again.deinit();
    try testing.expectEqual(.err, again.status);
    try testing.expectEqualStrings("{\"code\":\"UnknownChannelFetchId\"}", again.body.slice());
    var unknown = bound.handler().invoke(testing.allocator, testing.io, "plugin:__TAURI_CHANNEL__|fetch", "{\"id\":999}");
    defer unknown.deinit();
    try testing.expectEqualStrings("{\"code\":\"UnknownChannelFetchId\"}", unknown.body.slice());
    var missing = bound.handler().invoke(testing.allocator, testing.io, "plugin:__TAURI_CHANNEL__|fetch", "{}");
    defer missing.deinit();
    try testing.expectEqualStrings("{\"code\":\"MissingChannelId\"}", missing.body.slice());

    try ch.close(rec.host(), win, testing.allocator);
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.runCallback(7,{\"end\":true,\"index\":2});",
        rec.eval_log.items[2],
    );
    try testing.expectError(error.ChannelClosed, ch.sendWithQueue(rec.host(), win, testing.allocator, &queue, .{ .text = "x" }));
}

test "M6-17: sendBytes queues raw binary fetched via the Tauri-Channel-Id header" {
    const S = rpc.Schema(.{ .chan = ChannelCommands });

    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win = try rec.host().createWindow(.{ .title = "B" });

    var queue = ChannelFetchQueue.init(testing.allocator, testing.io);
    defer queue.deinit();
    var bound = S.bind(.{ .chan = &queue });

    var ch = Channel([]const u8).init(3);
    try ch.sendBytes(rec.host(), win, &queue, "\x00\x01\xff");
    try testing.expectEqualStrings(
        "window.__TAURI_INTERNALS__.channelFetch(3,0,1,\"bytes\");",
        rec.eval_log.items[0],
    );

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const hdrs = [_]rpc.HeaderView{.{ .name = "tauri-channel-id", .value = "1" }};
    var ctx = rpc.Ctx.init(testing.io, arena.allocator()).withRawRequest("", &hdrs);
    var res = bound.handler().dispatch(testing.allocator, &ctx, "plugin:__TAURI_CHANNEL__|fetch", "{}");
    defer res.deinit();
    try testing.expectEqual(.ok, res.status);
    try testing.expectEqualStrings("\x00\x01\xff", res.body.slice());

    // A failed trigger (unknown window) must not leave the payload stranded in the queue.
    const gone = try rec.host().createWindow(.{ .title = "Gone" });
    try rec.host().closeWindow(gone);
    try testing.expectError(error.WindowNotFound, ch.sendBytes(rec.host(), gone, &queue, "lost"));
    try testing.expectEqual(@as(usize, 0), queue.pending());
    try testing.expectEqual(@as(u32, 1), ch.next_index);
}

test "M6-17: ChannelFetchQueue.deinit frees unfetched payloads and take is single-shot" {
    var queue = ChannelFetchQueue.init(testing.allocator, testing.io);
    defer queue.deinit();
    const a = try queue.push("first");
    const b = try queue.push("second");
    _ = try queue.push("");
    try testing.expect(a != b);
    var got = queue.take(b).?;
    defer got.deinit();
    try testing.expectEqualStrings("second", got.slice());
    try testing.expect(queue.take(b) == null);
    try testing.expectEqual(@as(usize, 2), queue.pending());
}
