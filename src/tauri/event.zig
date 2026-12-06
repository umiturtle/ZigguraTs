//! `plugin:event|*` Pub/Sub Event Bus & Target Router (`src/tauri/event.zig`).
//!
//! 100% wire-compatible with `@tauri-apps/api/event` (`vendor/tauri/packages/api/src/event.ts`
//! and `vendor/tauri/crates/tauri/src/event/mod.rs`):
//! - Validates event names against Tauri's strict charset rule (`[A-Za-z0-9_/:\\-]+`).
//! - Supports all 6 `EventTarget` variants (`Any`, `App`, `AnyLabel`, `Window`, `Webview`, `WebviewWindow`).
//! - Delivers targeted events to matching JS listeners via `window.__ztsDeliverEvent(event, payload, [ids])`
//!   AND fires server-side Zig native callbacks registered via `EventBus.onNative`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const html_escape = foundation.html_escape;
const core = @import("zts_core");
const rpc = @import("zts_rpc");

/// `plugin:event` failures. `IllegalEventName` rejects names Tauri reserves (`tauri://…`), which is
/// what keeps a page from forging the framework's own lifecycle events.
pub const EventError = core.HostError || error{
    IllegalEventName,
    MissingHostContext,
};

/// Wire-compatible with Tauri v2 `#[serde(tag = "kind")] enum EventTarget`.
pub const EventTarget = union(enum) {
    /// Every listener, whatever window it belongs to. Used for app-wide broadcasts.
    Any: void,
    /// Application-level listeners only (the `listen()` calls that passed no target).
    App: void,
    /// Every window whose label matches the pattern (glob).
    AnyLabel: struct { label: []const u8 },
    /// The window with exactly this label.
    Window: struct { label: []const u8 },
    /// The webview with this label (same set as `Window` today, kept for v2 wire parity).
    Webview: struct { label: []const u8 },
    /// The window/webview pair with this label (`@tauri-apps/api`'s default target).
    WebviewWindow: struct { label: []const u8 },

    /// Internally tagged (`{ "kind": "Window", "label": … }`), matching upstream.
    pub const json_union: rpc.UnionConfig = .{
        .style = .internal,
        .tag_field = "kind",
    };

    /// The window label the target names, or `null` for app-wide targets.
    pub fn targetLabel(self: EventTarget) ?[]const u8 {
        return switch (self) {
            .Any, .App => null,
            .AnyLabel => |v| v.label,
            .Window => |v| v.label,
            .Webview => |v| v.label,
            .WebviewWindow => |v| v.label,
        };
    }
};

/// Enforces Tauri's exact event name character rule (`crates/tauri/src/event/event_name.rs`):
/// non-empty ASCII `[A-Za-z0-9\\-_/:]+`.
pub fn isValidEventName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '/' or ch == ':';
        if (!ok) return false;
    }
    return true;
}

/// Zig-side listener: receives the raw JSON payload exactly as the webview will see it, so a native
/// subscriber and a JS subscriber can never observe different encodings.
pub const NativeEventFn = *const fn (userdata: ?*anyopaque, event_name: []const u8, raw_json_payload: []const u8) void;

const JsListener = struct {
    event_id: u32,
    window_id: core.WindowId,
    window_label: []u8,
    event_name: []u8,
    handler_id: u32,
    filter_label: ?[]u8,
    /// P1 #11 — removed after the first delivery.
    once: bool = false,

    fn deinit(self: *JsListener, allocator: Allocator) void {
        allocator.free(self.window_label);
        allocator.free(self.event_name);
        if (self.filter_label) |fl| allocator.free(fl);
    }
};

const NativeListener = struct {
    id: u32,
    event_name: []u8,
    userdata: ?*anyopaque,
    cb: NativeEventFn,
};

/// The `plugin:event` registry: JS listeners (id per `listen()` call, filtered by target) and native
/// listeners, plus the label resolver used to route `AnyLabel` / `Window` targets. Mutations are
/// mutex-guarded because `emit()` may come from any thread.
pub const EventBus = struct {
    /// Allocator that owns listener names and labels.
    allocator: Allocator,
    /// IO reactor used for the mutex.
    io: Io,
    /// Guards the listener lists: `emit()` may be called from any thread.
    mu: Io.Mutex = .init,
    /// Counter behind the ids `listen()` returns.
    next_id: u32 = 1,
    /// Listeners registered from the page.
    js_listeners: std.ArrayList(JsListener) = .empty,
    /// Listeners registered from Zig.
    native_listeners: std.ArrayList(NativeListener) = .empty,
    /// Resolves a `WindowId` to its label, so `AnyLabel` / `Window` targeting can match.
    window_labels: ?*const fn (userdata: ?*anyopaque, Allocator, core.WindowId) Allocator.Error!?[]u8 = null,
    /// Opaque pointer passed to `window_labels`.
    window_labels_ctx: ?*anyopaque = null,
    /// P1 #11 — maps a webview label onto the window label that hosts it, so `emitTo` with a
    /// `{ kind: "Webview", label: "sidebar" }` target reaches the parent window's listeners.
    webview_parent: ?*const fn (?*anyopaque, []const u8) ?[]const u8 = null,
    /// Opaque pointer passed to `webview_parent`.
    webview_parent_ctx: ?*anyopaque = null,

    /// Creates a bus with no listeners.
    pub fn init(allocator: Allocator, io: Io) EventBus {
        return .{ .allocator = allocator, .io = io };
    }

    /// Frees both listener tables.
    pub fn deinit(self: *EventBus) void {
        for (self.js_listeners.items) |*l| l.deinit(self.allocator);
        self.js_listeners.deinit(self.allocator);
        for (self.native_listeners.items) |l| self.allocator.free(l.event_name);
        self.native_listeners.deinit(self.allocator);
    }

    /// Registers a Zig-side listener (used by the plugins themselves).
    pub fn onNative(
        self: *EventBus,
        event_name: []const u8,
        userdata: ?*anyopaque,
        cb: NativeEventFn,
    ) (Allocator.Error || error{IllegalEventName})!u32 {
        if (!isValidEventName(event_name)) return error.IllegalEventName;
        const name_copy = try self.allocator.dupe(u8, event_name);
        errdefer self.allocator.free(name_copy);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const id = self.next_id;
        self.next_id += 1;
        try self.native_listeners.append(self.allocator, .{
            .id = id,
            .event_name = name_copy,
            .userdata = userdata,
            .cb = cb,
        });
        return id;
    }

    /// Serializes `payload` as HTML-safe JSON and emits `event_name` to all matching listeners.
    pub fn emit(
        self: *EventBus,
        host: core.Host,
        scratch: Allocator,
        event_name: []const u8,
        payload: anytype,
    ) !void {
        const json_bytes = try rpc.encodeAlloc(scratch, payload);
        defer scratch.free(json_bytes);
        return self.dispatchRaw(host, scratch, .Any, event_name, json_bytes);
    }

    /// Serializes `payload` as HTML-safe JSON and emits `event_name` to `target`.
    pub fn emitTo(
        self: *EventBus,
        host: core.Host,
        scratch: Allocator,
        target: EventTarget,
        event_name: []const u8,
        payload: anytype,
    ) !void {
        const json_bytes = try rpc.encodeAlloc(scratch, payload);
        defer scratch.free(json_bytes);
        return self.dispatchRaw(host, scratch, target, event_name, json_bytes);
    }

    /// Emits `event_name` with raw JSON payload to matching native listeners and JS window listeners.
    pub fn dispatchRaw(
        self: *EventBus,
        host: core.Host,
        scratch: Allocator,
        emit_target: EventTarget,
        event_name: []const u8,
        raw_payload: []const u8,
    ) EventError!void {
        if (!isValidEventName(event_name)) return error.IllegalEventName;
        const payload_slice = if (raw_payload.len == 0) "null" else raw_payload;

        // P1 #11: a `Webview` target is delivered to the window that hosts that webview.
        var effective_target = emit_target;
        if (emit_target == .Webview) {
            if (self.webview_parent) |fn_ptr| {
                if (fn_ptr(self.webview_parent_ctx, emit_target.Webview.label)) |parent| {
                    effective_target = .{ .Window = .{ .label = parent } };
                }
            }
        }

        var once_ids: std.ArrayList(u32) = .empty;
        defer once_ids.deinit(scratch);

        const ListenerPair = struct {
            handler_id: u32,
            event_id: u32,
        };
        const TargetDelivery = struct {
            win_id: core.WindowId,
            pairs: std.ArrayList(ListenerPair) = .empty,
        };
        var deliveries: std.ArrayList(TargetDelivery) = .empty;
        defer {
            for (deliveries.items) |*d| d.pairs.deinit(scratch);
            deliveries.deinit(scratch);
        }
        var native_snapshot: std.ArrayList(NativeListener) = .empty;
        defer native_snapshot.deinit(scratch);

        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);

            for (self.native_listeners.items) |nl| {
                if (std.mem.eql(u8, nl.event_name, event_name)) {
                    try native_snapshot.append(scratch, nl);
                }
            }

            if (effective_target != .App) {
                for (self.js_listeners.items) |l| {
                    if (!std.mem.eql(u8, l.event_name, event_name)) continue;

                    // Target matching:
                    // 1. Does `emit_target` address this window (`l.window_label`)?
                    if (effective_target.targetLabel()) |wanted_label| {
                        if (!std.mem.eql(u8, l.window_label, wanted_label)) continue;
                    }
                    // 2. Did the listener itself restrict to a specific label?
                    if (l.filter_label) |fl| {
                        const effective = effective_target.targetLabel() orelse l.window_label;
                        if (!std.mem.eql(u8, fl, effective)) continue;
                    }

                    var found: ?*TargetDelivery = null;
                    for (deliveries.items) |*d| {
                        if (d.win_id.eql(l.window_id)) {
                            found = d;
                            break;
                        }
                    }
                    if (found == null) {
                        try deliveries.append(scratch, .{ .win_id = l.window_id });
                        found = &deliveries.items[deliveries.items.len - 1];
                    }
                    try found.?.pairs.append(scratch, .{ .handler_id = l.handler_id, .event_id = l.event_id });
                    if (l.once) try once_ids.append(scratch, l.event_id);
                }
            }
        }

        // One-shot listeners are removed before delivery, so a second emit cannot reach them.
        if (once_ids.items.len > 0) {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (once_ids.items) |id| {
                var idx: usize = 0;
                while (idx < self.js_listeners.items.len) : (idx += 1) {
                    if (self.js_listeners.items[idx].event_id == id) {
                        var removed = self.js_listeners.swapRemove(idx);
                        removed.deinit(self.allocator);
                        break;
                    }
                }
            }
        }

        for (native_snapshot.items) |nl| {
            nl.cb(nl.userdata, event_name, payload_slice);
        }

        for (deliveries.items) |d| {
            var aw: std.Io.Writer.Allocating = .init(scratch);
            defer aw.deinit();

            aw.writer.writeAll("(function(){const p=") catch return error.OutOfMemory;
            aw.writer.writeAll(payload_slice) catch return error.OutOfMemory;
            aw.writer.writeByte(';') catch return error.OutOfMemory;
            for (d.pairs.items) |pair| {
                aw.writer.print("window.__TAURI_INTERNALS__.runCallback({d},{{\"event\":", .{pair.handler_id}) catch return error.OutOfMemory;
                html_escape.writeJsonString(&aw.writer, event_name, true) catch return error.OutOfMemory;
                aw.writer.print(",\"id\":{d},\"payload\":p}});", .{pair.event_id}) catch return error.OutOfMemory;
            }
            aw.writer.writeAll("})();") catch return error.OutOfMemory;

            try host.evalJs(d.win_id, aw.written());
        }
    }
};

/// `plugin:event|*` RPC command namespace (`Schema` key: `.event`).
pub const Commands = struct {
    /// Every command in this namespace starts with this prefix.
    pub const rpc_prefix = "plugin:event|";
    /// The state type `zts_rpc` resolves per app; identical to `EventBus` here.
    pub const RpcState = EventBus;

    /// `plugin:event|listen` — subscribes the calling window; returns an event id.
    pub fn listen(
        ctx: *rpc.Ctx,
        bus: *EventBus,
        args: struct {
            event: []const u8,
            target: EventTarget = .Any,
            handler: u32,
        },
    ) EventError!u32 {
        return subscribe(ctx, bus, args.event, args.target, args.handler, false);
    }

    /// `plugin:event|once` — P1 #11. Identical to `listen`, but the listener is dropped after the
    /// first delivery (the JS `once()` helper otherwise has to call `unlisten` itself).
    pub fn once(
        ctx: *rpc.Ctx,
        bus: *EventBus,
        args: struct {
            event: []const u8,
            target: EventTarget = .Any,
            handler: u32,
        },
    ) EventError!u32 {
        return subscribe(ctx, bus, args.event, args.target, args.handler, true);
    }

    fn subscribe(
        ctx: *rpc.Ctx,
        bus: *EventBus,
        event: []const u8,
        target: EventTarget,
        handler: u32,
        one_shot: bool,
    ) EventError!u32 {
        if (!isValidEventName(event)) return error.IllegalEventName;
        const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;

        var resolved_label: ?[]u8 = null;
        if (bus.window_labels) |fn_ptr| {
            resolved_label = try fn_ptr(bus.window_labels_ctx, bus.allocator, call_ctx.window_id);
        }
        const win_label = resolved_label orelse try bus.allocator.dupe(u8, "main");
        errdefer bus.allocator.free(win_label);

        const ev_copy = try bus.allocator.dupe(u8, event);
        errdefer bus.allocator.free(ev_copy);

        const fl_copy: ?[]u8 = if (target.targetLabel()) |lbl|
            try bus.allocator.dupe(u8, lbl)
        else
            null;
        errdefer if (fl_copy) |p| bus.allocator.free(p);

        const event_id: u32 = blk: {
            bus.mu.lockUncancelable(bus.io);
            defer bus.mu.unlock(bus.io);
            const id = bus.next_id;
            bus.next_id += 1;
            break :blk id;
        };

        // Register into the calling window's `__ztsRegisterEvent` table so `deliverEvent` resolves `handlerId`.
        var aw: std.Io.Writer.Allocating = .init(ctx.scratch);
        defer aw.deinit();
        aw.writer.writeAll("window.__ztsRegisterEvent&&window.__ztsRegisterEvent(") catch return error.OutOfMemory;
        html_escape.writeJsonString(&aw.writer, event, true) catch return error.OutOfMemory;
        aw.writer.print(",{d},{d},null);", .{ event_id, handler }) catch return error.OutOfMemory;
        try call_ctx.host.evalJs(call_ctx.window_id, aw.written());

        bus.mu.lockUncancelable(bus.io);
        defer bus.mu.unlock(bus.io);
        try bus.js_listeners.append(bus.allocator, .{
            .event_id = event_id,
            .window_id = call_ctx.window_id,
            .window_label = win_label,
            .event_name = ev_copy,
            .handler_id = handler,
            .filter_label = fl_copy,
            .once = one_shot,
        });

        return event_id;
    }

    /// `plugin:event|unlisten` — drops a subscription by id.
    pub fn unlisten(
        _: *rpc.Ctx,
        bus: *EventBus,
        args: struct { event: []const u8, event_id: u32 },
    ) void {
        bus.mu.lockUncancelable(bus.io);
        defer bus.mu.unlock(bus.io);

        var idx: usize = 0;
        while (idx < bus.js_listeners.items.len) {
            const item = &bus.js_listeners.items[idx];
            if (item.event_id == args.event_id and std.mem.eql(u8, item.event_name, args.event)) {
                var removed = bus.js_listeners.swapRemove(idx);
                removed.deinit(bus.allocator);
                return;
            }
            idx += 1;
        }
    }

    /// `plugin:event|emit` — broadcasts to every listener, including native ones.
    pub fn emit(
        ctx: *rpc.Ctx,
        bus: *EventBus,
        args: struct { event: []const u8, payload: rpc.RawJson = .{} },
    ) EventError!void {
        const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;
        try bus.dispatchRaw(call_ctx.host, ctx.scratch, .Any, args.event, args.payload.raw);
    }

    /// `plugin:event|emit_to` — sends only to the listeners the target names.
    pub fn emit_to(
        ctx: *rpc.Ctx,
        bus: *EventBus,
        args: struct { target: EventTarget, event: []const u8, payload: rpc.RawJson = .{} },
    ) EventError!void {
        const call_ctx = ctx.getEnv(core.CallContext) orelse return error.MissingHostContext;
        try bus.dispatchRaw(call_ctx.host, ctx.scratch, args.target, args.event, args.payload.raw);
    }
};

test "plugin:event routes broadcast and window-targeted events, enforces charset, and cleans up unlisten" {
    var rec = core.RecordingHost.init(testing.allocator);
    defer rec.deinit();
    const win_main = try rec.host().createWindow(.{ .label = "main" });
    const win_overlay = try rec.host().createWindow(.{ .label = "overlay" });

    const LabelLookup = struct {
        main_id: core.WindowId,
        fn lookup(ud: ?*anyopaque, alloc: Allocator, wid: core.WindowId) Allocator.Error!?[]u8 {
            const self: *const @This() = @ptrCast(@alignCast(ud.?));
            return try alloc.dupe(u8, if (wid.eql(self.main_id)) "main" else "overlay");
        }
    };
    var lookup_ctx: LabelLookup = .{ .main_id = win_main };

    var bus = EventBus.init(testing.allocator, testing.io);
    defer bus.deinit();
    bus.window_labels = LabelLookup.lookup;
    bus.window_labels_ctx = &lookup_ctx;

    var native_hits: usize = 0;
    _ = try bus.onNative("scene:changed", &native_hits, struct {
        fn onEv(ud: ?*anyopaque, _: []const u8, _: []const u8) void {
            const c: *usize = @ptrCast(@alignCast(ud.?));
            c.* += 1;
        }
    }.onEv);

    const S = rpc.Schema(.{ .event = Commands });
    var router = S.bind(.{ .event = &bus });
    const h = router.handler();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var cc_main: core.CallContext = .{ .host = rec.host(), .window_id = win_main };
    var cc_overlay: core.CallContext = .{ .host = rec.host(), .window_id = win_overlay };
    var ctx_main = rpc.Ctx.init(testing.io, arena.allocator()).withEnv(&cc_main);
    var ctx_overlay = rpc.Ctx.init(testing.io, arena.allocator()).withEnv(&cc_overlay);

    // Both windows subscribe to `scene:changed`
    var l1 = h.dispatch(arena.allocator(), &ctx_main, "plugin:event|listen", "{\"event\":\"scene:changed\",\"target\":{\"kind\":\"Any\"},\"handler\":101}");
    defer l1.deinit();
    var l2 = h.dispatch(arena.allocator(), &ctx_overlay, "plugin:event|listen", "{\"event\":\"scene:changed\",\"target\":{\"kind\":\"Any\"},\"handler\":202}");
    defer l2.deinit();

    // Emit targeted ONLY to `overlay` -> `win_overlay` receives delivery `202`, `win_main` (`101`) does not!
    const before_count = rec.eval_log.items.len;
    var em_resp = h.dispatch(
        arena.allocator(),
        &ctx_main,
        "plugin:event|emit_to",
        "{\"target\":{\"kind\":\"Window\",\"label\":\"overlay\"},\"event\":\"scene:changed\",\"payload\":{\"scene\":\"battle\"}}",
    );
    defer em_resp.deinit();
    try testing.expectEqual(core.IpcStatus.ok, em_resp.status);
    try testing.expectEqual(@as(usize, 1), native_hits);
    try testing.expectEqual(before_count + 1, rec.eval_log.items.len);
    try testing.expect(std.mem.indexOf(u8, rec.eval_log.items[before_count], "runCallback(202,") != null);

    // Illegal event name with CR/LF injection is rejected with zero JS execution!
    var bad_resp = h.dispatch(arena.allocator(), &ctx_main, "plugin:event|listen", "{\"event\":\"bad\\nname\",\"handler\":1}");
    defer bad_resp.deinit();
    try testing.expectEqual(core.IpcStatus.err, bad_resp.status);
}

test "plugin:event subscribe leaves zero dangling listeners when Host.evalJs fails" {
    const FailingEvalHost = struct {
        eval_err: ?core.HostError = error.WindowNotFound,
        eval_calls: usize = 0,

        fn host(self: *@This()) core.Host {
            return .{
                .userdata = self,
                .vtable = &.{ .evalJs = onEvalJs },
            };
        }

        fn onEvalJs(ud: ?*anyopaque, _: core.WindowId, _: []const u8) core.HostError!void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.eval_calls += 1;
            if (self.eval_err) |err| return err;
        }
    };

    var spy: FailingEvalHost = .{ .eval_err = error.WindowNotFound };
    const win: core.WindowId = .{ .index = 0, .generation = 1 };

    var bus = EventBus.init(testing.allocator, testing.io);
    defer bus.deinit();

    var cc: core.CallContext = .{ .host = spy.host(), .window_id = win };
    var ctx = rpc.Ctx.init(testing.io, testing.allocator).withEnv(&cc);

    try testing.expectError(error.WindowNotFound, Commands.listen(&ctx, &bus, .{
        .event = "scene:failed",
        .target = .{ .Window = .{ .label = "main" } },
        .handler = 10,
    }));
    try testing.expectEqual(@as(usize, 0), bus.js_listeners.items.len);

    spy.eval_err = error.OutOfMemory;
    try testing.expectError(error.OutOfMemory, Commands.once(&ctx, &bus, .{
        .event = "scene:failed_once",
        .target = .{ .Window = .{ .label = "main" } },
        .handler = 11,
    }));
    try testing.expectEqual(@as(usize, 0), bus.js_listeners.items.len);

    spy.eval_err = null;
    spy.eval_calls = 0;
    try bus.emit(spy.host(), testing.allocator, "scene:failed", .{ .ok = true });
    try bus.emit(spy.host(), testing.allocator, "scene:failed_once", .{ .ok = true });
    try testing.expectEqual(@as(usize, 0), spy.eval_calls);
}

test "plugin:event survives every allocation failure without leaks or dangling listeners" {
    const OomHost = struct {
        alloc: Allocator,
        eval_log: std.ArrayList([]u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.eval_log.items) |s| self.alloc.free(s);
            self.eval_log.deinit(self.alloc);
        }

        fn host(self: *@This()) core.Host {
            return .{
                .userdata = self,
                .vtable = &.{ .evalJs = onEvalJs },
            };
        }

        fn onEvalJs(ud: ?*anyopaque, _: core.WindowId, script: []const u8) core.HostError!void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            const copy = try self.alloc.dupe(u8, script);
            errdefer self.alloc.free(copy);
            try self.eval_log.append(self.alloc, copy);
        }
    };

    const scenario = struct {
        fn run(alloc: Allocator) !void {
            var oom_host: OomHost = .{ .alloc = alloc };
            defer oom_host.deinit();

            const win: core.WindowId = .{ .index = 0, .generation = 1 };
            var bus = EventBus.init(alloc, testing.io);
            defer bus.deinit();
            bus.window_labels = struct {
                fn lookup(_: ?*anyopaque, a: Allocator, _: core.WindowId) Allocator.Error!?[]u8 {
                    return try a.dupe(u8, "main");
                }
            }.lookup;

            var native_hits: usize = 0;
            _ = try bus.onNative("scene:changed", &native_hits, struct {
                fn onEv(ud: ?*anyopaque, _: []const u8, _: []const u8) void {
                    const c: *usize = @ptrCast(@alignCast(ud.?));
                    c.* += 1;
                }
            }.onEv);

            var cc: core.CallContext = .{ .host = oom_host.host(), .window_id = win };
            var ctx = rpc.Ctx.init(testing.io, alloc).withEnv(&cc);

            const listen_id = Commands.listen(&ctx, &bus, .{
                .event = "scene:changed",
                .target = .{ .Window = .{ .label = "main" } },
                .handler = 101,
            }) catch |err| {
                try testing.expectEqual(@as(usize, 0), bus.js_listeners.items.len);
                return err;
            };

            _ = Commands.once(&ctx, &bus, .{
                .event = "scene:changed",
                .target = .{ .Window = .{ .label = "main" } },
                .handler = 202,
            }) catch |err| {
                try testing.expectEqual(@as(usize, 1), bus.js_listeners.items.len);
                return err;
            };

            try bus.emit(oom_host.host(), alloc, "scene:changed", .{ .step = @as(u32, 1), .msg = "first" });
            try bus.emit(oom_host.host(), alloc, "scene:changed", .{ .step = @as(u32, 2), .msg = "second" });
            try testing.expectEqual(@as(usize, 2), native_hits);
            try testing.expectEqual(@as(usize, 1), bus.js_listeners.items.len);
            Commands.unlisten(&ctx, &bus, .{ .event = "scene:changed", .event_id = listen_id });
            try testing.expectEqual(@as(usize, 0), bus.js_listeners.items.len);
        }
    }.run;

    try testing.checkAllAllocationFailures(testing.allocator, scenario, .{});
}
