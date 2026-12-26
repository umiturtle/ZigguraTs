//! Linux native clipboard via GTK3 `GtkClipboard` (`CLIPBOARD` selection).
//!
//! Text uses the convenience API (`gtk_clipboard_set_text` / `gtk_clipboard_wait_for_text`).
//! HTML is offered as an extra `text/html` target with the plain-text alternative attached as
//! `text/plain`, which is what GTK applications (LibreOffice, browsers) expect.

const std = @import("std");
const Allocator = std.mem.Allocator;

const clipboard = @import("zts_tauri").clipboard;
const gtk = @import("../native_gtk.zig");

const Error = clipboard.ClipboardError;

/// Heap payload passed as `user_data` to `gtk_clipboard_set_with_data` and freed in `clearFunc`.
const HtmlPayload = struct {
    html: []u8,
    alt: []u8,
};

/// Backing allocator for the selection payload that GTK owns until `clearFunc`.
const owned_alloc = std.heap.c_allocator;
/// Live HTML payload count for leak verification in tests.
var live_html_payloads: std.atomic.Value(usize) = .init(0);

fn readTextImpl(_: ?*anyopaque, allocator: Allocator) Error![]const u8 {
    if (!gtk.ensureInit()) return error.Unavailable;
    const raw = gtk.gtk_clipboard_wait_for_text(gtk.clipboard()) orelse return "";
    return gtk.fromGtkAlloc(allocator, raw) catch error.OutOfMemory;
}

fn setPlainText(text: []const u8, persist: bool) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    const text_z = gtk.toZ(owned_alloc, text) catch return error.OutOfMemory;
    defer owned_alloc.free(text_z);

    gtk.gtk_clipboard_set_text(gtk.clipboard(), text_z.ptr, @intCast(text.len));
    // `gtk_clipboard_store` asks the clipboard manager to keep the contents after this process
    // exits. That is right for ordinary text and exactly wrong for `write_secret`.
    if (persist) gtk.gtk_clipboard_store(gtk.clipboard());
}

fn writeTextImpl(_: ?*anyopaque, text: []const u8) Error!void {
    return setPlainText(text, true);
}

fn readHtmlImpl(_: ?*anyopaque, allocator: Allocator) Error![]const u8 {
    if (!gtk.ensureInit()) return error.Unavailable;

    const atom = gtk.gdk_atom_intern_static_string("text/html");
    const data = gtk.gtk_clipboard_wait_for_contents(gtk.clipboard(), atom) orelse return "";
    defer gtk.gtk_selection_data_free(data);

    const len = gtk.gtk_selection_data_get_length(data);
    if (len <= 0) return "";
    const ptr = gtk.gtk_selection_data_get_data(data) orelse return "";
    return allocator.dupe(u8, ptr[0..@intCast(len)]) catch error.OutOfMemory;
}

fn getFunc(_: *gtk.GtkClipboard, selection: *gtk.GtkSelectionData, info: c_uint, user_data: ?*anyopaque) callconv(.c) void {
    const payload: *const HtmlPayload = @ptrCast(@alignCast(user_data orelse return));
    const bytes: []const u8 = switch (info) {
        0 => payload.html,
        1 => payload.alt,
        else => return,
    };
    const type_atom = switch (info) {
        0 => gtk.gdk_atom_intern_static_string("text/html"),
        else => gtk.gdk_atom_intern_static_string("text/plain;charset=utf-8"),
    };
    _ = gtk.gtk_selection_data_set(selection, type_atom, 8, bytes.ptr, @intCast(bytes.len));
}

fn clearFunc(_: *gtk.GtkClipboard, user_data: ?*anyopaque) callconv(.c) void {
    const payload: *HtmlPayload = @ptrCast(@alignCast(user_data orelse return));
    owned_alloc.free(payload.html);
    owned_alloc.free(payload.alt);
    owned_alloc.destroy(payload);
    _ = live_html_payloads.fetchSub(1, .acq_rel);
}

fn writeHtmlImpl(_: ?*anyopaque, html: []const u8, alt_text: ?[]const u8) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;

    const payload = owned_alloc.create(HtmlPayload) catch return error.OutOfMemory;
    errdefer owned_alloc.destroy(payload);
    const html_copy = owned_alloc.dupe(u8, html) catch return error.OutOfMemory;
    errdefer owned_alloc.free(html_copy);
    const alt_copy = owned_alloc.dupe(u8, alt_text orelse "") catch return error.OutOfMemory;
    errdefer owned_alloc.free(alt_copy);
    payload.* = .{ .html = html_copy, .alt = alt_copy };

    var targets = [2]gtk.GtkTargetEntry{
        .{ .target = @constCast("text/html"), .flags = 0, .info = 0 },
        .{ .target = @constCast("text/plain;charset=utf-8"), .flags = 0, .info = 1 },
    };
    _ = live_html_payloads.fetchAdd(1, .monotonic);
    if (gtk.gtk_clipboard_set_with_data(gtk.clipboard(), &targets, targets.len, getFunc, clearFunc, payload) == 0) {
        // GTK does not invoke `clear_func` when `gtk_clipboard_set_with_data` returns FALSE.
        _ = live_html_payloads.fetchSub(1, .acq_rel);
        return error.Failed;
    }
    gtk.gtk_clipboard_store(gtk.clipboard());
}

fn clearImpl(_: ?*anyopaque) Error!void {
    if (!gtk.ensureInit()) return error.Unavailable;
    gtk.gtk_clipboard_clear(gtk.clipboard());
    gtk.gtk_clipboard_store(gtk.clipboard());
}

fn writeSecretImpl(_: ?*anyopaque, text: []const u8) Error!void {
    // GTK has no "concealed" flag. The closest available behaviour is to *not* hand the payload
    // to the clipboard manager: `gtk_clipboard_store` would persist it in history, the opposite
    // of what `write_secret` promises.
    return setPlainText(text, false);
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
    return .{ .ctx = null, .vtable = &vtable };
}

test "gtk clipboard round-trips text when a display is available" {
    if (!gtk.ensureInit()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    try backend().writeText("zts clipboard こんにちは");
    const text = try backend().readText(arena.allocator());
    try std.testing.expectEqualStrings("zts clipboard こんにちは", text);

    try backend().writeHtml("<b>bold</b>", "bold");
    const html = try backend().readHtml(arena.allocator());
    try std.testing.expectEqualStrings("<b>bold</b>", html);

    try backend().clear();
}

test "gtk clipboard releases HtmlPayload on overwrite and clear" {
    if (!gtk.ensureInit()) return error.SkipZigTest;

    try backend().clear();
    try std.testing.expectEqual(@as(usize, 0), live_html_payloads.load(.acquire));

    try backend().writeHtml("<p>one</p>", "one");
    try std.testing.expectEqual(@as(usize, 1), live_html_payloads.load(.acquire));

    try backend().writeHtml("<p>two</p>", "two");
    try std.testing.expectEqual(@as(usize, 1), live_html_payloads.load(.acquire));

    try backend().clear();
    try std.testing.expectEqual(@as(usize, 0), live_html_payloads.load(.acquire));
}
