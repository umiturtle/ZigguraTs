//! Windows native clipboard via the Win32 clipboard API
//! (`OpenClipboard` / `GetClipboardData` / `SetClipboardData`, `CF_UNICODETEXT`).
//!
//! `write_secret` additionally sets the `ExcludeClipboardContentFromMonitorProcessing` and
//! `CanIncludeInClipboardHistory = 0` formats so Windows 10+ clipboard history skips the payload.

const std = @import("std");
const Allocator = std.mem.Allocator;

const clipboard = @import("zts_tauri").clipboard;
const win = @import("../native_win32.zig");

const Error = clipboard.ClipboardError;

const CALL: std.builtin.CallingConvention = .winapi;
const HANDLE = ?*anyopaque;
const HWND = ?*anyopaque;
const BOOL = c_int;

const CF_UNICODETEXT: u32 = 13;
const GMEM_MOVEABLE: u32 = 0x0002;
/// Synthetic format registered by name; returns the atom (`0` on failure).
const EXCLUDE_MONITOR_TARGET = "ExcludeClipboardContentFromMonitorProcessing";
const CAN_INCLUDE_HISTORY = "CanIncludeInClipboardHistory";

extern "c" fn OpenClipboard(hwnd: HWND) BOOL;
extern "c" fn CloseClipboard() BOOL;
extern "c" fn EmptyClipboard() BOOL;
extern "c" fn GetClipboardData(format: u32) HANDLE;
extern "c" fn SetClipboardData(format: u32, mem: HANDLE) HANDLE;
extern "c" fn RegisterClipboardFormatW(name: [*:0]const u16) u32;
extern "c" fn GlobalAlloc(flags: u32, bytes: usize) HANDLE;
extern "c" fn GlobalSize(mem: HANDLE) usize;
extern "c" fn GlobalLock(mem: HANDLE) ?*anyopaque;
extern "c" fn GlobalUnlock(mem: HANDLE) BOOL;
extern "c" fn GlobalFree(mem: HANDLE) HANDLE;
extern "c" fn Sleep(milliseconds: u32) void;

const OpenError = error{Unavailable};

/// `OpenClipboard` fails while another process owns the clipboard; retry briefly before giving up.
fn open(retries: usize) OpenError!void {
    var attempt: usize = 0;
    while (attempt <= retries) : (attempt += 1) {
        if (OpenClipboard(null) != 0) return;
        Sleep(5);
    }
    return error.Unavailable;
}

fn readTextImpl(_: ?*anyopaque, allocator: Allocator) Error![]const u8 {
    try open(10);
    defer _ = CloseClipboard();

    const handle = GetClipboardData(CF_UNICODETEXT) orelse return "";
    const locked = GlobalLock(handle) orelse return error.Failed;
    defer _ = GlobalUnlock(handle);

    const wide: [*:0]const u16 = @ptrCast(@alignCast(locked));
    return win.utf16ZToUtf8(allocator, wide) catch error.OutOfMemory;
}

/// Copies `text` into a `GMEM_MOVEABLE` block and hands ownership to the clipboard.
fn setUnicodeText(text: []const u8, allocator: Allocator) Error!void {
    const wide = win.utf8ToUtf16ZAlloc(allocator, text) catch return error.OutOfMemory;
    defer allocator.free(wide);

    const bytes = (wide.len + 1) * @sizeOf(u16);
    const handle = GlobalAlloc(GMEM_MOVEABLE, bytes) orelse return error.OutOfMemory;
    const locked = GlobalLock(handle) orelse {
        _ = GlobalFree(handle);
        return error.Failed;
    };
    const dst: [*]u16 = @ptrCast(@alignCast(locked));
    @memcpy(dst[0 .. wide.len + 1], wide[0 .. wide.len + 1]);
    _ = GlobalUnlock(handle);

    // After a successful `SetClipboardData` the system owns `handle` — never free it.
    if (SetClipboardData(CF_UNICODETEXT, handle) == null) {
        _ = GlobalFree(handle);
        return error.Failed;
    }
}

fn writeTextImpl(_: ?*anyopaque, text: []const u8) Error!void {
    const alloc = std.heap.c_allocator;
    try open(10);
    defer _ = CloseClipboard();

    if (EmptyClipboard() == 0) return error.Failed;
    try setUnicodeText(text, alloc);
}

/// Reads a decimal field from a CF_HTML header (`StartFragment:`, `EndFragment:`, …).
fn cfHtmlOffset(raw: []const u8, key: []const u8) ?usize {
    const index = std.mem.indexOf(u8, raw, key) orelse return null;
    const rest = raw[index + key.len ..];
    const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse return null;
    const text = std.mem.trim(u8, rest[0..end], " \t");
    if (text.len == 0) return null;
    return std.fmt.parseInt(usize, text, 10) catch null;
}

/// Extracts the HTML fragment described by a CF_HTML payload.
///
/// Returning the whole block (header included) would make Windows disagree with GTK/macOS,
/// whose clipboard APIs hand back the fragment only. Invalid offsets fall back to the raw
/// text rather than panicking on attacker-controlled clipboard data.
fn cfHtmlFragment(raw: []const u8) []const u8 {
    if (raw.len == 0) return raw;
    const start = cfHtmlOffset(raw, "StartFragment:") orelse return raw;
    const end = cfHtmlOffset(raw, "EndFragment:") orelse return raw;
    // `start == end == 0` is what a producer that omits the offsets writes; slicing it would
    // silently return an empty string, so fall back to the whole payload.
    if (start >= end or end > raw.len) return raw;
    return raw[start..end];
}

const html_format_w = std.unicode.utf8ToUtf16LeStringLiteral("HTML Format");
const exclude_monitor_w = std.unicode.utf8ToUtf16LeStringLiteral(EXCLUDE_MONITOR_TARGET);
const can_include_history_w = std.unicode.utf8ToUtf16LeStringLiteral(CAN_INCLUDE_HISTORY);

var html_format_atom: std.atomic.Value(u32) = .init(0);
var exclude_monitor_atom: std.atomic.Value(u32) = .init(0);
var can_include_history_atom: std.atomic.Value(u32) = .init(0);

fn cachedFormat(slot: *std.atomic.Value(u32), name_w: [*:0]const u16) u32 {
    const existing = slot.load(.acquire);
    if (existing != 0) return existing;
    const registered = RegisterClipboardFormatW(name_w);
    if (registered != 0) slot.store(registered, .release);
    return registered;
}

const cf_html_header_template =
    "Version:0.9\r\nStartHTML:0000000000\r\nEndHTML:0000000000\r\nStartFragment:0000000000\r\nEndFragment:0000000000\r\n";
const cf_html_header_len: usize = cf_html_header_template.len;
const cf_html_open_frag = "<!--StartFragment-->";
const cf_html_close_frag = "<!--EndFragment-->";

comptime {
    if (cf_html_header_len != 105) @compileError("CF_HTML 10-digit header must be 105 bytes");
}

const CfHtmlLayout = struct {
    header_buf: [128]u8 = undefined,
    header_len: usize,
    start_fragment: usize,
    end_fragment: usize,
    end_html: usize,
};

fn formatCfHtmlHeader(html_len: usize) Error!CfHtmlLayout {
    const start_fragment = std.math.add(usize, cf_html_header_len, cf_html_open_frag.len) catch return error.Failed;
    const end_fragment = std.math.add(usize, start_fragment, html_len) catch return error.Failed;
    const end_html = std.math.add(usize, end_fragment, cf_html_close_frag.len) catch return error.Failed;
    _ = std.math.add(usize, end_html, 1) catch return error.Failed;
    if (end_html > 9_999_999_999) return error.Failed;

    var layout: CfHtmlLayout = .{
        .header_len = cf_html_header_len,
        .start_fragment = start_fragment,
        .end_fragment = end_fragment,
        .end_html = end_html,
    };
    const written = std.fmt.bufPrint(
        &layout.header_buf,
        "Version:0.9\r\nStartHTML:{d:0>10}\r\nEndHTML:{d:0>10}\r\nStartFragment:{d:0>10}\r\nEndFragment:{d:0>10}\r\n",
        .{ cf_html_header_len, end_html, start_fragment, end_fragment },
    ) catch return error.Failed;
    if (written.len != cf_html_header_len) return error.Failed;
    return layout;
}

fn readHtmlImpl(_: ?*anyopaque, allocator: Allocator) Error![]const u8 {
    try open(10);
    defer _ = CloseClipboard();

    const format = cachedFormat(&html_format_atom, html_format_w);
    if (format == 0) return error.Failed;
    const handle = GetClipboardData(format) orelse return "";
    // `GlobalSize` is the ONLY safe bound: the block is usually far smaller than 1 MiB, and
    // scanning a fixed 1 MiB window reads past the allocation (the pre-fix code did that).
    const size = GlobalSize(handle);
    if (size == 0) return error.Failed;
    const locked = GlobalLock(handle) orelse return error.Failed;
    defer _ = GlobalUnlock(handle);

    const bytes: [*]const u8 = @ptrCast(locked);
    const view = bytes[0..size];
    const len = std.mem.indexOfScalar(u8, view, 0) orelse view.len;
    return allocator.dupe(u8, cfHtmlFragment(view[0..len])) catch error.OutOfMemory;
}

fn writeHtmlImpl(_: ?*anyopaque, html: []const u8, alt_text: ?[]const u8) Error!void {
    const layout = try formatCfHtmlHeader(html.len);

    try open(10);
    defer _ = CloseClipboard();
    if (EmptyClipboard() == 0) return error.Failed;

    const format = cachedFormat(&html_format_atom, html_format_w);
    if (format == 0) return error.Failed;

    const handle = GlobalAlloc(GMEM_MOVEABLE, layout.end_html + 1) orelse return error.OutOfMemory;
    const locked = GlobalLock(handle) orelse {
        _ = GlobalFree(handle);
        return error.Failed;
    };
    const dst: [*]u8 = @ptrCast(locked);
    var pos: usize = 0;
    @memcpy(dst[pos .. pos + layout.header_len], layout.header_buf[0..layout.header_len]);
    pos += layout.header_len;
    @memcpy(dst[pos .. pos + cf_html_open_frag.len], cf_html_open_frag);
    pos += cf_html_open_frag.len;
    @memcpy(dst[pos .. pos + html.len], html);
    pos += html.len;
    @memcpy(dst[pos .. pos + cf_html_close_frag.len], cf_html_close_frag);
    pos += cf_html_close_frag.len;
    dst[pos] = 0;
    _ = GlobalUnlock(handle);

    if (SetClipboardData(format, handle) == null) {
        _ = GlobalFree(handle);
        return error.Failed;
    }

    // The contract is HTML **plus** its plain-text fallback; a browser or editor that does not
    // read `HTML Format` still gets the text. `EmptyClipboard` already ran above, so setting a
    // second format here is legal.
    const fallback = if (alt_text) |alt| if (alt.len > 0) alt else html else html;
    try setUnicodeText(fallback, std.heap.c_allocator);
}

fn clearImpl(_: ?*anyopaque) Error!void {
    try open(10);
    defer _ = CloseClipboard();
    if (EmptyClipboard() == 0) return error.Failed;
}

fn setExclusionFormats() void {
    const targets = [_]struct { slot: *std.atomic.Value(u32), name: [*:0]const u16 }{
        .{ .slot = &exclude_monitor_atom, .name = exclude_monitor_w },
        .{ .slot = &can_include_history_atom, .name = can_include_history_w },
    };
    for (targets) |item| {
        const format = cachedFormat(item.slot, item.name);
        if (format == 0) continue;

        const handle = GlobalAlloc(GMEM_MOVEABLE, @sizeOf(u32)) orelse continue;
        const locked = GlobalLock(handle) orelse {
            _ = GlobalFree(handle);
            continue;
        };
        const dst: [*]u8 = @ptrCast(locked);
        @memset(dst[0..@sizeOf(u32)], 0);
        _ = GlobalUnlock(handle);
        if (SetClipboardData(format, handle) == null) _ = GlobalFree(handle);
    }
}

fn writeSecretImpl(_: ?*anyopaque, text: []const u8) Error!void {
    try open(10);
    defer _ = CloseClipboard();

    if (EmptyClipboard() == 0) return error.Failed;
    try setUnicodeText(text, std.heap.c_allocator);
    setExclusionFormats();
}

const vtable = clipboard.Backend.VTable{
    .read_text = readTextImpl,
    .write_text = writeTextImpl,
    .read_html = readHtmlImpl,
    .write_html = writeHtmlImpl,
    .clear = clearImpl,
    .write_secret = writeSecretImpl,
};

pub fn backend() clipboard.Backend {
    return .{ .vtable = &vtable };
}

test "Win32 clipboard HTML round-trips a short payload without reading past the block" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    backend().writeHtml("<b>hi</b>", "hi") catch |err| switch (err) {
        error.Unavailable => return error.SkipZigTest, // no interactive window station
        else => return err,
    };
    const html = try backend().readHtml(arena.allocator());
    try std.testing.expectEqualStrings("<b>hi</b>", html);
    const text = try backend().readText(arena.allocator());
    try std.testing.expectEqualStrings("hi", text);
}

test "Win32 clipboard round-trips text and resets on clear" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    backend().writeText("zts clipboard こんにちは") catch |err| switch (err) {
        error.Unavailable => return error.SkipZigTest, // no interactive window station
        else => return err,
    };
    const text = try backend().readText(arena.allocator());
    try std.testing.expectEqualStrings("zts clipboard こんにちは", text);

    try backend().clear();
    const cleared = try backend().readText(arena.allocator());
    try std.testing.expectEqualStrings("", cleared);
}

test "formatCfHtmlHeader computes exact 10-digit offsets and detects overflow" {
    const html = "<b>hello</b>";
    const layout = try formatCfHtmlHeader(html.len);
    try std.testing.expectEqual(@as(usize, 105), layout.header_len);
    try std.testing.expectEqual(@as(usize, 125), layout.start_fragment);
    try std.testing.expectEqual(@as(usize, 125 + html.len), layout.end_fragment);
    try std.testing.expectEqual(@as(usize, 125 + html.len + 18), layout.end_html);

    const payload = try std.mem.concat(std.testing.allocator, u8, &.{
        layout.header_buf[0..layout.header_len],
        cf_html_open_frag,
        html,
        cf_html_close_frag,
    });
    defer std.testing.allocator.free(payload);
    try std.testing.expectEqualStrings(html, cfHtmlFragment(payload));

    try std.testing.expectError(error.Failed, formatCfHtmlHeader(std.math.maxInt(usize)));
    try std.testing.expectError(error.Failed, formatCfHtmlHeader(10_000_000_000));
}
