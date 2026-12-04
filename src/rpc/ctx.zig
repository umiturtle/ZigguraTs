//! Transport- & Domain-Independent Execution Context (`Ctx`) & RPC `Handler` (`src/rpc/ctx.zig`).
//!
//! `zts_rpc` depends **exclusively** on `zts_foundation` (zero windowing VTables, zero WebView
//! headers, zero HTTP server coupling), making the entire `src/rpc/` package directly reusable in
//! standalone engines, media/streaming tools, HTTP/WebSocket servers, CLI daemons, and ziggurats apps:
//! - Callers inject any domain-specific runtime context (e.g. a desktop `CallContext`, a media
//!   pipeline handle, or a session object) with zero heap allocations via `ctx.withEnv(&my_env)`,
//!   and commands retrieve it with compile-time type-checked safety via `ctx.env(T)` / `ctx.requireEnv(T)`.
//! - Error responses (`ErrorSet`) resolve to compile-time static string literals (`{"code":"..."}`)
//!   wrapped in `OwnedBytes.static(...)`, guaranteeing **0 bytes of heap allocation on error paths**.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("zts_foundation");

fn typeIdOf(comptime T: type) usize {
    return @intFromPtr(@typeName(T).ptr);
}

/// Borrowed, read-only view of one raw transport request header (`name: value`).
/// Slices are owned by the transport and only valid for the duration of the call.
pub const HeaderView = struct {
    /// Header name as received (compare case-insensitively).
    name: []const u8,
    /// Header value (opaque bytes, never NUL terminated).
    value: []const u8,
};

/// Per-invocation execution context passed to RPC command functions requesting `*Ctx`.
pub const Ctx = struct {
    /// Zig 0.17 asynchronous / filesystem / synchronization I/O token.
    io: std.Io,
    /// Reusable per-request scratch allocator (e.g. resettable `ArenaAllocator`).
    /// Temporary allocations made here are automatically reclaimed after the call returns.
    scratch: Allocator,
    /// Optional caller origin / peer identifier (e.g. `"tauri://localhost"`, `"ws://127.0.0.1"`).
    origin: []const u8 = "",
    /// Raw unparsed request payload bytes exactly as received by the transport (read-only).
    /// `null` until a transport attaches it via `withRawRequest` or `Handler.dispatch` fills it in.
    raw_body: ?[]const u8 = null,
    /// Raw incoming request headers (read-only, borrowed from the transport for this call).
    /// Look them up with `header(name)`, which matches names case-insensitively.
    raw_headers: []const HeaderView = &.{},
    /// JSON array of the ACL scope objects that granted this call. This is opaque bytes to
    /// `zts_rpc`; the owning plugin (`zts_tauri/acl.zig`) interprets it, keeping the RPC package
    /// independent of the desktop security model. `""` means "no scope restriction".
    acl_scope_json: []const u8 = "",
    /// Optional zero-allocation type-erased pointer to host/engine-specific per-call environment.
    env_ptr: ?*anyopaque = null,
    /// Compile-time `@typeName(T).ptr` identity tag guarding `env(T)` against wrong-type casts.
    env_type_id: usize = 0,

    /// Convenience constructor for standalone / unit-test invocations.
    pub fn init(io: std.Io, scratch: Allocator) Ctx {
        return .{
            .io = io,
            .scratch = scratch,
        };
    }

    /// Returns a copy of this `Ctx` carrying the transport's raw request `body` and `headers`
    /// (zero allocations; both slices are borrowed for the duration of the call).
    pub fn withRawRequest(self: Ctx, body: []const u8, headers: []const HeaderView) Ctx {
        var copy = self;
        copy.raw_body = body;
        copy.raw_headers = headers;
        return copy;
    }

    /// Case-insensitive lookup of the first raw request header named `name`, or `null`.
    pub fn header(self: *const Ctx, name: []const u8) ?[]const u8 {
        for (self.raw_headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    /// Attaches a strongly typed pointer `*T` to this `Ctx` with zero allocations.
    pub fn withEnv(self: Ctx, ptr: anytype) Ctx {
        const PtrT = @TypeOf(ptr);
        const info = @typeInfo(PtrT);
        if (info != .pointer or info.pointer.size != .one) {
            @compileError("zts_rpc.Ctx.withEnv expects a single-item pointer `*T` or `*const T`.");
        }
        var copy = self;
        copy.env_ptr = @ptrCast(@constCast(ptr));
        copy.env_type_id = typeIdOf(info.pointer.child);
        return copy;
    }

    /// Returns `*T` if an environment of exact type `T` was attached via `withEnv`, else `null`.
    pub fn env(self: *const Ctx, comptime T: type) ?*T {
        const raw = self.env_ptr orelse return null;
        if (self.env_type_id != typeIdOf(T)) return null;
        return @ptrCast(@alignCast(raw));
    }

    /// Alias for `env(T)` for callers expecting `getEnv`.
    pub const getEnv = env;

    /// Returns `*T` or `error.MissingContext` (which serializes with 0 heap allocations as `{"code":"MissingContext"}`).
    pub fn requireEnv(self: *const Ctx, comptime T: type) error{MissingContext}!*T {
        return self.env(T) orelse error.MissingContext;
    }
};

/// Single-function authorization gate.
/// Return `true` to allow `command` execution for `ctx`, or `false` to reject with `403 Forbidden`.
pub const AuthorizeFn = *const fn (ctx: *const Ctx, command: []const u8) bool;

/// Constructs a **zero-allocation** `OutgoingResponse` encoding `{"code":"<ErrorName>"}`
/// directly from read-only static `.rodata` memory via Zig's `inline else` prong.
pub fn errorResponseComptime(http_code: u16, err: anytype) core.OutgoingResponse {
    return switch (err) {
        inline else => |e| .{
            .status = .err,
            .http_code = http_code,
            .content_type = "application/json",
            .body = core.OwnedBytes.static("{\"code\":\"" ++ @errorName(e) ++ "\"}"),
        },
    };
}

/// Standard pre-built zero-allocation protocol error responses.
pub const Responses = struct {
    /// 404 `{"code":"UnknownCommand"}` for a command the schema does not know.
    pub const unknown_command: core.OutgoingResponse = .{
        .status = .err,
        .http_code = 404,
        .content_type = "application/json",
        .body = core.OwnedBytes.static("{\"code\":\"UnknownCommand\"}"),
    };

    /// 403 `{"code":"Forbidden"}` when the ACL refuses the call.
    pub const forbidden: core.OutgoingResponse = .{
        .status = .err,
        .http_code = 403,
        .content_type = "application/json",
        .body = core.OwnedBytes.static("{\"code\":\"Forbidden\"}"),
    };

    /// 500 `{"code":"OutOfMemory"}` when building the reply failed.
    pub const internal_oom: core.OutgoingResponse = .{
        .status = .err,
        .http_code = 500,
        .content_type = "application/json",
        .body = core.OwnedBytes.static("{\"code\":\"OutOfMemory\"}"),
    };

    /// 200 with the body `null` (a `void` handler).
    pub const ok_null: core.OutgoingResponse = .{
        .status = .ok,
        .http_code = 200,
        .content_type = "application/json",
        .body = core.OwnedBytes.static("null"),
    };

    /// 200 with the body `true`.
    pub const ok_true: core.OutgoingResponse = .{
        .status = .ok,
        .http_code = 200,
        .content_type = "application/json",
        .body = core.OwnedBytes.static("true"),
    };

    /// 200 with the body `false`.
    pub const ok_false: core.OutgoingResponse = .{
        .status = .ok,
        .http_code = 200,
        .content_type = "application/json",
        .body = core.OwnedBytes.static("false"),
    };
};

/// Type-erased 2-word RPC dispatcher consumed by any transport (HTTP, WebSocket, stdio, WebView IPC).
pub const Handler = struct {
    /// Opaque pointer passed back to `dispatchFn`.
    userdata: ?*anyopaque = null,
    /// Dispatches one command and returns the response to send.
    dispatchFn: *const fn (
        userdata: ?*anyopaque,
        resp_allocator: Allocator,
        ctx: *Ctx,
        command: []const u8,
        payload: []const u8,
    ) core.OutgoingResponse,

    /// Dispatches `command` using caller-supplied `ctx` (`ctx.scratch` may be a resettable arena,
    /// while any dynamically serialized response bytes are owned by `resp_allocator`).
    pub inline fn dispatch(
        self: Handler,
        resp_allocator: Allocator,
        ctx: *Ctx,
        command: []const u8,
        payload: []const u8,
    ) core.OutgoingResponse {
        if (ctx.raw_body == null) ctx.raw_body = payload;
        return self.dispatchFn(self.userdata, resp_allocator, ctx, command, payload);
    }

    /// Ergonomic helper creating a temporary per-call scratch `ArenaAllocator` automatically,
    /// freeing all temporary argument allocations before returning the owned `OutgoingResponse`.
    pub fn invoke(
        self: Handler,
        allocator: Allocator,
        io: std.Io,
        command: []const u8,
        payload: []const u8,
    ) core.OutgoingResponse {
        var scratch_arena = std.heap.ArenaAllocator.init(allocator);
        defer scratch_arena.deinit();

        var ctx = Ctx.init(io, scratch_arena.allocator());
        return self.dispatch(allocator, &ctx, command, payload);
    }
};

test "Ctx.withRawRequest exposes raw body and case-insensitive headers" {
    var ctx = Ctx.init(std.testing.io, std.testing.allocator);
    try std.testing.expect(ctx.raw_body == null);
    try std.testing.expect(ctx.header("content-type") == null);

    const hdrs = [_]HeaderView{
        .{ .name = "Content-Type", .value = "application/octet-stream" },
        .{ .name = "X-Trace-Id", .value = "abc123" },
        .{ .name = "x-trace-id", .value = "shadowed" },
    };
    ctx = ctx.withRawRequest("\x00\x01raw", &hdrs);
    try std.testing.expectEqualStrings("\x00\x01raw", ctx.raw_body.?);
    try std.testing.expectEqualStrings("application/octet-stream", ctx.header("content-type").?);
    try std.testing.expectEqualStrings("abc123", ctx.header("X-TRACE-ID").?);
    try std.testing.expect(ctx.header("missing") == null);
}

test "Handler.dispatch fills raw_body only when the transport did not attach one" {
    const Echo = struct {
        fn dispatchFn(_: ?*anyopaque, _: Allocator, ctx: *Ctx, _: []const u8, _: []const u8) core.OutgoingResponse {
            return .{
                .status = .ok,
                .http_code = 200,
                .content_type = "application/octet-stream",
                .body = core.OwnedBytes.static(ctx.raw_body.?),
            };
        }
    };
    const h: Handler = .{ .dispatchFn = Echo.dispatchFn };

    var plain = Ctx.init(std.testing.io, std.testing.allocator);
    const r1 = h.dispatch(std.testing.allocator, &plain, "x", "payload");
    try std.testing.expectEqualStrings("payload", r1.body.slice());

    var wrapped = Ctx.init(std.testing.io, std.testing.allocator).withRawRequest("envelope", &.{});
    const r2 = h.dispatch(std.testing.allocator, &wrapped, "x", "decrypted");
    try std.testing.expectEqualStrings("envelope", r2.body.slice());
}
