//! Native Cocoa and WKWebView end-to-end test (requires an Aqua session).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Io = std.Io;

const MacOsBackend = @import("macos.zig").MacOsBackend;
const types = @import("types.zig");
const coords = @import("coords.zig");

test "MacOsBackend renders HTML, injects UserScript, streams binary & JSON over `tauri://` + `ipc://`, and shuts down with 0 leaks" {
    // Accessory activation policy: real window + real WKWebView, but no Dock icon / focus stealing
    // so this runs unattended on CI runners.
    const backend = MacOsBackend.initAccessory(testing.allocator, testing.io) catch |err| switch (err) {
        error.DisplayUnavailable => {
            // Loud skip: `.github/workflows/ci.yml` greps for `OK macos-wk` and FAILS the job when
            // this marker is absent, so the native gate can never silently degrade to a no-op.
            std.debug.print("\n[MacOsBackend E2E] SKIPPED: no Aqua session (DisplayUnavailable)\n", .{});
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer backend.deinit();

    const E2eCtx = struct {
        backend: *MacOsBackend,
        allocator: Allocator,
        final_report: ?[]u8 = null,

        fn onTauriScheme(userdata: ?*anyopaque, req: types.SchemeRequest) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const html =
                \\<!doctype html>
                \\<html><body><script>
                \\(async () => {
                \\  try {
                \\    // 1. Large 96 KiB binary round trip over `ipc://` POST (exercises HTTPBodyStream).
                \\    const tx = new Uint8Array(98304);
                \\    for (let i = 0; i < tx.length; i++) tx[i] = (i * 31 + 7) & 0xff;
                \\    const binRes = await fetch("ipc://localhost/xor", {
                \\      method: "POST",
                \\      headers: { "Content-Type": "application/octet-stream", "X-Test-Token": "zts-42" },
                \\      body: tx,
                \\    });
                \\    const rx = new Uint8Array(await binRes.arrayBuffer());
                \\    const binOk = rx.length === tx.length && rx[0] === (tx[0] ^ 0x5a) && rx[98303] === (tx[98303] ^ 0x5a);
                \\
                \\    // 2. JSON RPC completed from a real background OS worker thread (CompletionQueue).
                \\    const jsonRes = await fetch("ipc://localhost/compute", {
                \\      method: "POST",
                \\      headers: { "Content-Type": "application/json" },
                \\      body: JSON.stringify({ a: 20, b: 22 }),
                \\    });
                \\    const data = await jsonRes.json();
                \\
                \\    window.__ztsPostMessage({
                \\      bootInjected: window.__BOOT_TAG__ === "injected-ok",
                \\      binOk,
                \\      tauriHdr: jsonRes.headers.get("tauri-response"),
                \\      cors: binRes.headers.get("access-control-allow-origin"),
                \\      sum: data.sum,
                \\      ua: navigator.userAgent.indexOf("Mac") >= 0,
                \\    });
                \\  } catch (e) {
                \\    window.__ztsPostMessage({ err: String(e) });
                \\  }
                \\})();
                \\</script></body></html>
            ;
            self.backend.completeRequest(req.request_id, .{
                .status_code = 200,
                .content_type = "text/html; charset=utf-8",
                .body = .static(html),
            }) catch unreachable;
        }

        fn onIpcScheme(userdata: ?*anyopaque, req: types.SchemeRequest) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (std.mem.endsWith(u8, req.uri, "/xor")) {
                const tok = req.header("x-test-token") orelse "";
                if (!std.mem.eql(u8, tok, "zts-42")) {
                    self.backend.completeRequest(req.request_id, .{
                        .status_code = 403,
                        .content_type = "text/plain",
                        .body = .static("bad header"),
                    }) catch unreachable;
                    return;
                }
                const out = self.allocator.alloc(u8, req.body.len) catch unreachable;
                for (req.body, 0..) |b, i| out[i] = b ^ 0x5a;
                self.backend.completeRequest(req.request_id, .{
                    .status_code = 200,
                    .content_type = "application/octet-stream",
                    .body = types.OwnedBytes.fromOwnedSlice(self.allocator, out),
                }) catch unreachable;
                return;
            }

            // `/compute`: complete from a detached worker thread — proves cross-thread `completeRequest`.
            const t = std.Thread.spawn(.{}, bgComputeWorker, .{ self.backend, self.allocator, req.request_id }) catch unreachable;
            t.detach();
        }

        fn bgComputeWorker(b: *MacOsBackend, alloc: Allocator, req_id: types.RequestId) void {
            const payload = alloc.dupe(u8, "{\"sum\":42}") catch unreachable;
            b.completeRequest(req_id, .{
                .status_code = 200,
                .content_type = "application/json",
                .extra_headers = &.{.{ .name = "Tauri-Response", .value = "ok" }},
                .body = types.OwnedBytes.fromOwnedSlice(alloc, payload),
            }) catch unreachable;
        }

        fn onJsMessage(userdata: ?*anyopaque, _: types.WindowId, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.final_report = self.allocator.dupe(u8, msg) catch null;
            self.backend.requestQuit();
        }
    };

    var ctx: E2eCtx = .{ .backend = backend, .allocator = testing.allocator };
    defer if (ctx.final_report) |r| testing.allocator.free(r);

    backend.message_handler = .{ .userdata = &ctx, .onMessage = E2eCtx.onJsMessage };
    try backend.registerScheme("tauri", .{ .userdata = &ctx, .onRequest = E2eCtx.onTauriScheme });
    try backend.registerScheme("ipc", .{ .userdata = &ctx, .onRequest = E2eCtx.onIpcScheme });

    // CSS top-left origin → Cocoa bottom-left conversion on the REAL screen.
    const screen = backend.screenVisibleFrame();
    try testing.expect(screen.height > 0);

    const win = try backend.createWindow(.{
        .title = "Z-Ts Native WKWebView E2E",
        .size = .wh(640, 480),
        .position = .{ .x = .init(24), .y = .init(48) },
        .visible = true,
        .init_scripts = &.{"window.__BOOT_TAG__ = 'injected-ok';"},
        .initial_url = "tauri://localhost/index.html",
    });

    // Native window geometry: CSS (24, 48) with a 480px-tall window must land at
    // cocoa_y = screen.top - 48 - 480 (within the frame/title-bar fudge of a decorated window).
    if (backend.cocoaFrame(win)) |frame| {
        const expected = coords.cssToCocoaY(screen.top(), 48, 480);
        try testing.expect(@abs(frame.y - expected) < 96);
        try testing.expect(frame.width >= 640);
        try testing.expect(frame.height >= 480);
    }

    // Property round trip (must not crash and must keep the window alive).
    try backend.setTitle(win, "Z-Ts Native WKWebView E2E (retitled)");
    try backend.setMinSize(win, .wh(320, 240));
    try backend.setMaxSize(win, .wh(1280, 900));
    try backend.setResizable(win, true);
    try backend.setAlwaysOnTop(win, true);
    try backend.setAlwaysOnTop(win, false);
    try backend.setPosition(win, .{ .x = .init(32), .y = .init(64) });
    try backend.setSize(win, .wh(720, 520));
    try testing.expect(backend.nativeHandle(win) != null);
    try testing.expect(backend.nativeHandle(types.WindowId.invalid) == null);

    const Watchdog = struct {
        b: *MacOsBackend,
        done: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This(), io: Io) void {
            var ticks: usize = 0;
            while (ticks < 120 and !w.done.load(.acquire)) : (ticks += 1) {
                io.sleep(.fromMilliseconds(100), .awake) catch {};
            }
            if (!w.done.load(.acquire)) {
                w.timed_out.store(true, .release);
                w.b.requestQuit();
            }
        }
    };

    var wd: Watchdog = .{ .b = backend };
    const wd_thread = try std.Thread.spawn(.{}, Watchdog.run, .{ &wd, testing.io });

    while (backend.step(.blocking)) {}

    wd.done.store(true, .release);
    wd_thread.join();

    try backend.closeWindow(win);

    if (wd.timed_out.load(.acquire)) {
        std.debug.print("\n[MacOsBackend E2E] Watchdog timed out waiting for WKWebView JS report!\n", .{});
        return error.WKWebViewE2eTimeout;
    }

    const report = ctx.final_report orelse return error.MissingJsReport;
    const ParsedReport = struct {
        err: ?[]const u8 = null,
        bootInjected: ?bool = null,
        binOk: ?bool = null,
        tauriHdr: ?[]const u8 = null,
        cors: ?[]const u8 = null,
        sum: ?i64 = null,
        ua: ?bool = null,
    };
    var parsed = try std.json.parseFromSlice(ParsedReport, testing.allocator, report, .{});
    defer parsed.deinit();

    if (parsed.value.err) |e| {
        std.debug.print("\n[MacOsBackend E2E] JS error: {s}\n", .{e});
        return error.WKWebViewJsError;
    }

    try testing.expect(parsed.value.bootInjected orelse false);
    try testing.expect(parsed.value.binOk orelse false);
    try testing.expectEqualStrings("ok", parsed.value.tauriHdr orelse "");
    try testing.expectEqualStrings("*", parsed.value.cors orelse "");
    try testing.expectEqual(@as(i64, 42), parsed.value.sum orelse -1);
    try testing.expect(parsed.value.ua orelse false);

    // Closing the last window ends `step()` — assert the loop actually terminates.
    try testing.expectEqual(@as(u32, 0), backend.windows.count());
    try testing.expect(!backend.step(.poll));

    // CI marker: verified by `.github/workflows/ci.yml` so the native gate can never silently skip.
    std.debug.print(
        "OK macos-wk checks=10 binary=98304 sum={d} screen={d:.0}x{d:.0} preflights={d}\n",
        .{ parsed.value.sum.?, screen.width, screen.height, backend.preflightCount() },
    );
}
