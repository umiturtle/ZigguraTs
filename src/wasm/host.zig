//! `WasmHost` — Browser / WebAssembly `zts_core.Host` VTable Implementation (`src/wasm/host.zig`).
//!
//! Bridges `zts_core.Host` operations inside `wasm32-freestanding` directly into the host page
//! via a single FFI import `zts_host.zts_host_eval_js(ptr, len)` (or a custom Zig callback when
//! running native unit tests!).
//!
//! Because `Channel(T)` frames, `EventBus` broadcasts/targeted events, and `document.title` sync
//! all flow through `evalJs`, EVERY Tauri v2 core plugin works identically inside a serverless
//! static WebAssembly page with **zero application code changes**!

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const core = @import("zts_core");

const is_wasm = builtin.cpu.arch.isWasm();

extern "zts_host" fn zts_host_eval_js(ptr: [*]const u8, len: usize) void;

fn writeUnicodeEscapeByte(buf: []u8, pos: *usize, limit: usize, byte: u8) bool {
    if (pos.* + 6 > limit) return false;
    const digits = "0123456789abcdef";
    buf[pos.*] = '\\';
    buf[pos.* + 1] = 'u';
    buf[pos.* + 2] = '0';
    buf[pos.* + 3] = '0';
    buf[pos.* + 4] = digits[byte >> 4];
    buf[pos.* + 5] = digits[byte & 0xf];
    pos.* += 6;
    return true;
}

/// Formats a panic message and optional return address into a browser-safe `console.error(...)`
/// JavaScript call inside `buf` without using `std.fmt`.
///
/// Reserves space for the closing `");"` (and optional `" at 0x<hex>"`) so truncated messages
/// always terminate cleanly as valid JavaScript and valid UTF-8.
pub fn formatPanicScript(buf: []u8, msg: []const u8, first_trace_addr: ?usize) []const u8 {
    const prefix = "console.error(\"Z-TS WASM PANIC: ";
    const trace_prefix = " at 0x";
    const close = "\");";

    var hex_buf: [@sizeOf(usize) * 2]u8 = undefined;
    var hex_slice: []const u8 = "";
    if (first_trace_addr) |addr| {
        if (addr == 0) {
            hex_buf[0] = '0';
            hex_slice = hex_buf[0..1];
        } else {
            const digits = "0123456789abcdef";
            var v = addr;
            var i: usize = hex_buf.len;
            while (v > 0) {
                i -= 1;
                hex_buf[i] = digits[v & 0xf];
                v >>= 4;
            }
            hex_slice = hex_buf[i..];
        }
    }

    const suffix_len = (if (first_trace_addr != null) trace_prefix.len + hex_slice.len else 0) + close.len;
    if (buf.len < prefix.len + close.len) return buf[0..0];
    if (buf.len < prefix.len + suffix_len) {
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len .. prefix.len + close.len], close);
        return buf[0 .. prefix.len + close.len];
    }

    var pos: usize = 0;
    @memcpy(buf[0..prefix.len], prefix);
    pos += prefix.len;

    const msg_limit = buf.len - suffix_len;
    var idx: usize = 0;
    while (idx < msg.len) {
        const c = msg[idx];
        if (c < 0x80) {
            switch (c) {
                '"' => {
                    if (pos + 2 > msg_limit) break;
                    buf[pos] = '\\';
                    buf[pos + 1] = '"';
                    pos += 2;
                },
                '\\' => {
                    if (pos + 2 > msg_limit) break;
                    buf[pos] = '\\';
                    buf[pos + 1] = '\\';
                    pos += 2;
                },
                '\n' => {
                    if (pos + 2 > msg_limit) break;
                    buf[pos] = '\\';
                    buf[pos + 1] = 'n';
                    pos += 2;
                },
                '\r' => {},
                0x00...0x09, 0x0b...0x0c, 0x0e...0x1f, 0x7f => {
                    if (!writeUnicodeEscapeByte(buf, &pos, msg_limit, c)) break;
                },
                else => {
                    if (pos + 1 > msg_limit) break;
                    buf[pos] = c;
                    pos += 1;
                },
            }
            idx += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
                if (!writeUnicodeEscapeByte(buf, &pos, msg_limit, c)) break;
                idx += 1;
                continue;
            };
            if (idx + seq_len > msg.len) {
                if (!writeUnicodeEscapeByte(buf, &pos, msg_limit, c)) break;
                idx += 1;
                continue;
            }
            const seq = msg[idx .. idx + seq_len];
            const cp = std.unicode.utf8Decode(seq) catch {
                if (!writeUnicodeEscapeByte(buf, &pos, msg_limit, c)) break;
                idx += 1;
                continue;
            };
            if (cp == 0x2028 or cp == 0x2029) {
                if (pos + 6 > msg_limit) break;
                const esc = if (cp == 0x2028) "\\u2028" else "\\u2029";
                @memcpy(buf[pos .. pos + 6], esc);
                pos += 6;
            } else {
                if (pos + seq_len > msg_limit) break;
                @memcpy(buf[pos .. pos + seq_len], seq);
                pos += seq_len;
            }
            idx += seq_len;
        }
    }

    if (first_trace_addr != null) {
        @memcpy(buf[pos .. pos + trace_prefix.len], trace_prefix);
        pos += trace_prefix.len;
        @memcpy(buf[pos .. pos + hex_slice.len], hex_slice);
        pos += hex_slice.len;
    }

    @memcpy(buf[pos .. pos + close.len], close);
    pos += close.len;
    return buf[0..pos];
}

/// Reports a panic message to the browser console before trapping.
/// Zig's default freestanding panic handler cannot print, so this makes wasm crashes debuggable.
pub fn reportPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (is_wasm) {
        var buf: [640]u8 = undefined;
        const script = formatPanicScript(&buf, msg, first_trace_addr);
        if (script.len > 0) {
            zts_host_eval_js(script.ptr, script.len);
        }
    }
    @trap();
}

/// Where `eval()` sends the script when running natively: the WASM build calls the imported
/// `zts_host_eval_js`, tests record it. One indirection keeps the runtime free of `if (builtin…)`.
pub const EvalHook = struct {
    /// Opaque pointer handed back to `callFn`.
    ctx: ?*anyopaque = null,
    /// Evaluates a script; `null`-free by construction.
    callFn: *const fn (ctx: ?*anyopaque, script: []const u8) void,
};

/// `zts_core.Host` for the browser / WebAssembly runtime.
/// Tracks active window handles in a zero-log `HandlePool` and dispatches JS directly with zero
/// steady-state allocations on `evalJs`.
pub const WasmHost = struct {
    /// Allocator for window handle tracking and transient title sync JS formatting.
    allocator: Allocator,
    /// Active window handles tracked without logging every call.
    windows: foundation.HandlePool(void, .window) = .empty,
    /// Whether `requestQuit` has been called.
    quit_requested: bool = false,
    /// Number of `wakeup` calls observed.
    wakeups: usize = 0,
    /// Number of `startWindowDrag` calls observed.
    drag_count: usize = 0,
    /// Optional custom hook (used in native unit tests; defaults to `zts_host_eval_js` on Wasm).
    eval_hook: ?EvalHook = null,

    /// Creates a browser/Wasm host with empty window tracking.
    pub fn init(allocator: Allocator) WasmHost {
        return .{
            .allocator = allocator,
        };
    }

    /// Frees the window handle pool.
    pub fn deinit(self: *WasmHost) void {
        self.windows.deinit(self.allocator);
    }

    /// The `core.Host` view of `self`.
    pub fn host(self: *WasmHost) core.Host {
        return .{
            .userdata = self,
            .vtable = &vtable,
        };
    }

    /// Whether a plugin asked the app to exit.
    pub fn quitRequested(self: *const WasmHost) bool {
        return self.quit_requested;
    }

    fn dispatchJs(self: *WasmHost, script: []const u8) void {
        if (self.eval_hook) |h| {
            h.callFn(h.ctx, script);
            return;
        }
        if (is_wasm and script.len > 0) {
            zts_host_eval_js(script.ptr, script.len);
        }
    }

    fn syncDocumentTitle(self: *WasmHost, title: []const u8) core.HostError!void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        aw.writer.writeAll("if(typeof document!==\"undefined\"){document.title=") catch return error.OutOfMemory;
        foundation.html_escape.writeJsonString(&aw.writer, title, true) catch return error.OutOfMemory;
        aw.writer.writeAll(";}") catch return error.OutOfMemory;
        self.dispatchJs(aw.written());
    }

    const vtable: core.Host.VTable = .{
        .wakeup = vWakeup,
        .requestQuit = vRequestQuit,
        .createWindow = vCreateWindow,
        .closeWindow = vCloseWindow,
        .setWindowTitle = vSetWindowTitle,
        .setWindowSize = vSetWindowSize,
        .setWindowMinSize = vSetWindowMinSize,
        .setWindowMaxSize = vSetWindowMaxSize,
        .setWindowPosition = vSetWindowPosition,
        .setWindowResizable = vSetWindowResizable,
        .setWindowMinimized = vSetWindowMinimized,
        .setWindowMaximized = vSetWindowMaximized,
        .setWindowFullscreen = vSetWindowFullscreen,
        .setWindowVisible = vSetWindowVisible,
        .setWindowDecorations = vSetWindowDecorations,
        .setWindowAlwaysOnTop = vSetWindowAlwaysOnTop,
        .applyWindowExtras = vApplyWindowExtras,
        .setWindowFocus = vSetWindowFocus,
        .startWindowDrag = vStartWindowDrag,
        .evalJs = vEvalJs,
        .navigate = vNavigate,
        .openDevtools = vOpenDevtools,
    };

    inline fn cast(ptr: ?*anyopaque) *WasmHost {
        return @ptrCast(@alignCast(ptr.?));
    }

    fn vWakeup(ptr: ?*anyopaque) void {
        cast(ptr).wakeups += 1;
    }

    fn vRequestQuit(ptr: ?*anyopaque) void {
        const self = cast(ptr);
        self.quit_requested = true;
        self.dispatchJs("if(typeof window!==\"undefined\"&&window.__ZTS_ON_QUIT__){window.__ZTS_ON_QUIT__();}");
    }

    fn vCreateWindow(ptr: ?*anyopaque, spec: core.WindowSpec) core.HostError!core.WindowId {
        const self = cast(ptr);
        const wid = self.windows.acquire(self.allocator, {}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PlatformFailure,
        };
        errdefer _ = self.windows.release(wid) catch {};
        try self.syncDocumentTitle(spec.title);
        return wid;
    }

    fn vCloseWindow(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        _ = cast(ptr).windows.release(win) catch return error.WindowNotFound;
    }

    fn vSetWindowTitle(ptr: ?*anyopaque, win: core.WindowId, title: []const u8) core.HostError!void {
        const self = cast(ptr);
        if (!self.windows.contains(win)) return error.WindowNotFound;
        try self.syncDocumentTitle(title);
    }

    fn vSetWindowSize(ptr: ?*anyopaque, win: core.WindowId, size: core.LogicalSize) core.HostError!void {
        _ = size;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowMinSize(ptr: ?*anyopaque, win: core.WindowId, size: ?core.LogicalSize) core.HostError!void {
        _ = size;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowMaxSize(ptr: ?*anyopaque, win: core.WindowId, size: ?core.LogicalSize) core.HostError!void {
        _ = size;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowPosition(ptr: ?*anyopaque, win: core.WindowId, pos: core.LogicalPoint) core.HostError!void {
        _ = pos;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowResizable(ptr: ?*anyopaque, win: core.WindowId, resizable: bool) core.HostError!void {
        _ = resizable;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowMinimized(ptr: ?*anyopaque, win: core.WindowId, minimized: bool) core.HostError!void {
        _ = minimized;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowMaximized(ptr: ?*anyopaque, win: core.WindowId, maximized: bool) core.HostError!void {
        _ = maximized;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowFullscreen(ptr: ?*anyopaque, win: core.WindowId, fullscreen: bool) core.HostError!void {
        _ = fullscreen;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowVisible(ptr: ?*anyopaque, win: core.WindowId, visible: bool) core.HostError!void {
        _ = visible;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowDecorations(ptr: ?*anyopaque, win: core.WindowId, decorations: bool) core.HostError!void {
        _ = decorations;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowAlwaysOnTop(ptr: ?*anyopaque, win: core.WindowId, on_top: bool) core.HostError!void {
        _ = on_top;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vSetWindowFocus(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vApplyWindowExtras(ptr: ?*anyopaque, win: core.WindowId, extras: core.WindowExtrasSnapshot) core.HostError!void {
        _ = extras;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vStartWindowDrag(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        const self = cast(ptr);
        if (!self.windows.contains(win)) return error.WindowNotFound;
        self.drag_count += 1;
    }

    fn vEvalJs(ptr: ?*anyopaque, win: core.WindowId, script: []const u8) core.HostError!void {
        const self = cast(ptr);
        if (!self.windows.contains(win)) return error.WindowNotFound;
        self.dispatchJs(script);
    }

    fn vNavigate(ptr: ?*anyopaque, win: core.WindowId, url: []const u8) core.HostError!void {
        _ = url;
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }

    fn vOpenDevtools(ptr: ?*anyopaque, win: core.WindowId) core.HostError!void {
        if (!cast(ptr).windows.contains(win)) return error.WindowNotFound;
    }
};

test "WasmHost tracks windows, validates WindowNotFound, and syncs title" {
    const Capture = struct {
        last_buf: [256]u8 = undefined,
        last_len: usize = 0,
        calls: usize = 0,

        fn onEval(ctx: ?*anyopaque, script: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = @min(script.len, self.last_buf.len);
            @memcpy(self.last_buf[0..n], script[0..n]);
            self.last_len = n;
            self.calls += 1;
        }
    };

    var cap: Capture = .{};
    var wh = WasmHost.init(testing.allocator);
    defer wh.deinit();
    wh.eval_hook = .{ .ctx = &cap, .callFn = Capture.onEval };

    const h = wh.host();
    const spec: core.WindowSpec = .{ .label = "main", .title = "Init" };
    const wid = try h.createWindow(spec);
    try testing.expectEqual(@as(usize, 1), cap.calls);
    try testing.expectEqualStrings("if(typeof document!==\"undefined\"){document.title=\"Init\";}", cap.last_buf[0..cap.last_len]);

    try h.setWindowTitle(wid, "Next \"Title\"");
    try testing.expectEqual(@as(usize, 2), cap.calls);
    try testing.expectEqualStrings("if(typeof document!==\"undefined\"){document.title=\"Next \\\"Title\\\"\";}", cap.last_buf[0..cap.last_len]);

    try h.setWindowSize(wid, spec.size);
    try h.startWindowDrag(wid);
    try testing.expectEqual(@as(usize, 1), wh.drag_count);
    h.wakeup();
    try testing.expectEqual(@as(usize, 1), wh.wakeups);

    try h.closeWindow(wid);
    try testing.expectError(error.WindowNotFound, h.closeWindow(wid));
    try testing.expectError(error.WindowNotFound, h.setWindowTitle(wid, "Closed"));
    try testing.expectError(error.WindowNotFound, h.evalJs(wid, "1+1"));
    try testing.expectError(error.WindowNotFound, h.setWindowSize(wid, spec.size));
    try testing.expectError(error.WindowNotFound, h.startWindowDrag(wid));
    try testing.expectError(error.WindowNotFound, h.navigate(wid, "https://example.com"));
    try testing.expectError(error.WindowNotFound, h.openDevtools(wid));
}

test "WasmHost evalJs is zero-allocation and requestQuit invokes hook" {
    const Capture = struct {
        last_buf: [256]u8 = undefined,
        last_len: usize = 0,
        calls: usize = 0,

        fn onEval(ctx: ?*anyopaque, script: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = @min(script.len, self.last_buf.len);
            @memcpy(self.last_buf[0..n], script[0..n]);
            self.last_len = n;
            self.calls += 1;
        }
    };

    var cap: Capture = .{};
    var wh = WasmHost.init(testing.allocator);
    defer wh.deinit();
    wh.eval_hook = .{ .ctx = &cap, .callFn = Capture.onEval };

    const h = wh.host();
    const wid = try h.createWindow(.{ .label = "main", .title = "ZeroAlloc" });

    // Swap in failing_allocator to prove steady-state evalJs, wakeup, drag, and requestQuit do 0 allocations.
    wh.allocator = testing.failing_allocator;
    defer wh.allocator = testing.allocator;

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        try h.evalJs(wid, "window.__tick=1;");
        h.wakeup();
    }
    try h.startWindowDrag(wid);
    try testing.expect(!wh.quitRequested());
    h.requestQuit();
    try testing.expect(wh.quitRequested());
    try testing.expectEqualStrings(
        "if(typeof window!==\"undefined\"&&window.__ZTS_ON_QUIT__){window.__ZTS_ON_QUIT__();}",
        cap.last_buf[0..cap.last_len],
    );
    try testing.expectEqual(@as(usize, 102), cap.calls);
}

test "formatPanicScript escapes characters, formats hex trace addr, and closes cleanly on truncation" {
    var buf: [640]u8 = undefined;

    const plain = formatPanicScript(&buf, "bad \"quote\" \\ slash\nline\rskip", null);
    try testing.expectEqualStrings(
        "console.error(\"Z-TS WASM PANIC: bad \\\"quote\\\" \\\\ slash\\nlineskip\");",
        plain,
    );

    const zero_addr = formatPanicScript(&buf, "oom", 0);
    try testing.expectEqualStrings("console.error(\"Z-TS WASM PANIC: oom at 0x0\");", zero_addr);

    const hex_addr = formatPanicScript(&buf, "boom", 0xdeadbeef);
    try testing.expectEqualStrings("console.error(\"Z-TS WASM PANIC: boom at 0xdeadbeef\");", hex_addr);

    // Tight buffer (54 bytes: 32 prefix + 10 msg + 11 suffix + 1 spare) stops cleanly before `\"` (needs 2 bytes).
    var small: [54]u8 = undefined;
    const truncated = formatPanicScript(&small, "1234567890\"abcdef", 0x1a);
    try testing.expectEqualStrings("console.error(\"Z-TS WASM PANIC: 1234567890 at 0x1a\");", truncated);
    try testing.expect(std.mem.endsWith(u8, truncated, " at 0x1a\");"));
}

test "formatPanicScript returns empty on tiny buffers instead of slicing prefix" {
    var buf0: [0]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), formatPanicScript(&buf0, "boom", null).len);

    var buf3: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), formatPanicScript(&buf3, "boom", null).len);

    var buf10: [10]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), formatPanicScript(&buf10, "boom", 0xdeadbeef).len);

    var buf17: [17]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), formatPanicScript(&buf17, "boom", null).len);

    var buf34: [34]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), formatPanicScript(&buf34, "boom", null).len);

    var buf35: [35]u8 = undefined;
    const min_valid = formatPanicScript(&buf35, "boom", 0xdeadbeef);
    try testing.expectEqualStrings("console.error(\"Z-TS WASM PANIC: \");", min_valid);
}

test "formatPanicScript escapes control chars, U+2028/U+2029, invalid UTF-8, and preserves UTF-8 boundaries" {
    var buf: [640]u8 = undefined;

    const ctrl = formatPanicScript(&buf, "\x00\t\x1b\x7f", null);
    try testing.expectEqualStrings(
        "console.error(\"Z-TS WASM PANIC: \\u0000\\u0009\\u001b\\u007f\");",
        ctrl,
    );
    const parsed_ctrl = try std.json.parseFromSlice([]const u8, testing.allocator, ctrl[14 .. ctrl.len - 2], .{});
    defer parsed_ctrl.deinit();
    try testing.expectEqualStrings("Z-TS WASM PANIC: \x00\t\x1b\x7f", parsed_ctrl.value);

    const seps = formatPanicScript(&buf, "a\u{2028}b\u{2029}c", null);
    try testing.expectEqualStrings(
        "console.error(\"Z-TS WASM PANIC: a\\u2028b\\u2029c\");",
        seps,
    );
    const parsed_seps = try std.json.parseFromSlice([]const u8, testing.allocator, seps[14 .. seps.len - 2], .{});
    defer parsed_seps.deinit();
    try testing.expectEqualStrings("Z-TS WASM PANIC: a\u{2028}b\u{2029}c", parsed_seps.value);

    const invalid = formatPanicScript(&buf, "\xff\xfe\xe3\x81", null);
    try testing.expectEqualStrings(
        "console.error(\"Z-TS WASM PANIC: \\u00ff\\u00fe\\u00e3\\u0081\");",
        invalid,
    );
    try testing.expect(std.unicode.utf8ValidateSlice(invalid));
    const parsed_invalid = try std.json.parseFromSlice([]const u8, testing.allocator, invalid[14 .. invalid.len - 2], .{});
    defer parsed_invalid.deinit();

    // Multi-byte UTF-8 boundary: prefix(32) + "a"(1) + "あ"(3) + close(3) = 39 bytes.
    // A 38-byte buffer leaves only 2 bytes before close, so "あ" is omitted intact.
    var utf8_tight: [38]u8 = undefined;
    const trunc_utf8 = formatPanicScript(&utf8_tight, "aあb", null);
    try testing.expectEqualStrings("console.error(\"Z-TS WASM PANIC: a\");", trunc_utf8);
    try testing.expect(std.unicode.utf8ValidateSlice(trunc_utf8));

    var utf8_fit: [39]u8 = undefined;
    const fit_utf8 = formatPanicScript(&utf8_fit, "aあb", null);
    try testing.expectEqualStrings("console.error(\"Z-TS WASM PANIC: aあ\");", fit_utf8);
    try testing.expect(std.unicode.utf8ValidateSlice(fit_utf8));
    const parsed_fit = try std.json.parseFromSlice([]const u8, testing.allocator, fit_utf8[14 .. fit_utf8.len - 2], .{});
    defer parsed_fit.deinit();
    try testing.expectEqualStrings("Z-TS WASM PANIC: aあ", parsed_fit.value);

    // Control-char escape needs 6 bytes: 32 + 1("a") + 5(<6) + 3 = 41 bytes stops before "\t".
    var esc_tight: [41]u8 = undefined;
    const trunc_esc = formatPanicScript(&esc_tight, "a\tb", null);
    try testing.expectEqualStrings("console.error(\"Z-TS WASM PANIC: a\");", trunc_esc);
    const parsed_trunc_esc = try std.json.parseFromSlice([]const u8, testing.allocator, trunc_esc[14 .. trunc_esc.len - 2], .{});
    defer parsed_trunc_esc.deinit();
    try testing.expectEqualStrings("Z-TS WASM PANIC: a", parsed_trunc_esc.value);
}
