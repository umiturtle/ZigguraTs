//! Pure builders and filesystem helpers for desktop custom-scheme registration.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Data used to generate Linux and Windows registration manifests.
pub const RegistrationOptions = struct {
    /// Desktop-file application id without the `.desktop` suffix.
    app_id: []const u8,
    /// Human-readable application name.
    name: []const u8,
    /// Executable path or command used to launch this application.
    executable: []const u8,
    /// Custom URI scheme to register.
    scheme: []const u8,
};

/// Invalid scheme, unsafe manifest value, or unsafe desktop-file identifier.
pub const BuildError = error{ InvalidScheme, InvalidValue, OutOfMemory };

fn validScheme(scheme: []const u8) bool {
    if (scheme.len == 0 or scheme.len > 64 or !std.ascii.isAlphabetic(scheme[0])) return false;
    for (scheme[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    const forbidden = [_][]const u8{ "javascript", "vbscript", "file", "data", "blob", "about", "filesystem", "jar" };
    for (forbidden) |item| if (std.ascii.eqlIgnoreCase(item, scheme)) return false;
    return true;
}

fn validManifestValue(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| if (c == 0 or c == '\r' or c == '\n' or c < 0x20) return false;
    return true;
}

fn validAppId(app_id: []const u8) bool {
    if (!validManifestValue(app_id) or app_id[0] == '.' or app_id[app_id.len - 1] == '.' or std.mem.indexOfScalar(u8, app_id, '.') == null) return false;
    for (app_id) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    return true;
}

/// Renders a valid XDG desktop-entry file with an URI handler action.
pub fn renderDesktopEntry(allocator: Allocator, opts: RegistrationOptions) BuildError![]u8 {
    if (!validScheme(opts.scheme)) return error.InvalidScheme;
    if (!validAppId(opts.app_id) or !validManifestValue(opts.name) or !validManifestValue(opts.executable)) return error.InvalidValue;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("[Desktop Entry]\nType=Application\nName=") catch return error.OutOfMemory;
    for (opts.name) |c| {
        if (c == '\\') w.writeAll("\\\\") catch return error.OutOfMemory else if (c == '\t') w.writeAll("\\t") catch return error.OutOfMemory else w.writeByte(c) catch return error.OutOfMemory;
    }
    w.writeAll("\nNoDisplay=true\nTerminal=false\nMimeType=x-scheme-handler/") catch return error.OutOfMemory;
    w.writeAll(opts.scheme) catch return error.OutOfMemory;
    w.writeAll(";\nExec=\"") catch return error.OutOfMemory;
    for (opts.executable) |c| {
        if (c == '"' or c == '\\' or c == '$' or c == '`') w.writeByte('\\') catch return error.OutOfMemory;
        if (c == '%') w.writeAll("%%") catch return error.OutOfMemory else w.writeByte(c) catch return error.OutOfMemory;
    }
    w.writeAll("\" %u\n") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// Installs a `.desktop` handler and sets it as the XDG default for `scheme`.
pub fn installLinuxScheme(allocator: Allocator, io: Io, applications_dir: []const u8, opts: RegistrationOptions) !void {
    const entry = try renderDesktopEntry(allocator, opts);
    defer allocator.free(entry);
    try Io.Dir.cwd().createDirPath(io, applications_dir);
    const desktop_path = try std.fmt.allocPrint(allocator, "{s}/{s}.desktop", .{ applications_dir, opts.app_id });
    defer allocator.free(desktop_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = desktop_path, .data = entry });
    const mime_path = try std.fmt.allocPrint(allocator, "{s}/mimeapps.list", .{applications_dir});
    defer allocator.free(mime_path);
    const old = Io.Dir.cwd().readFileAlloc(io, mime_path, allocator, .limited(1024 * 1024)) catch allocator.dupe(u8, "") catch return error.OutOfMemory;
    defer allocator.free(old);
    const updated = try setDefault(allocator, old, opts.scheme, opts.app_id);
    defer allocator.free(updated);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = mime_path, .data = updated });
}

fn setDefault(allocator: Allocator, old: []const u8, scheme: []const u8, app_id: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const key = try std.fmt.allocPrint(allocator, "x-scheme-handler/{s}=", .{scheme});
    defer allocator.free(key);
    var lines = std.mem.splitScalar(u8, old, '\n');
    var in_default = false;
    var found_section = false;
    var wrote_key = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "[")) {
            if (in_default and !wrote_key) {
                try out.writer.print("{s}{s}.desktop\n", .{ key, app_id });
                wrote_key = true;
            }
            in_default = std.mem.eql(u8, line, "[Default Applications]");
            if (in_default) found_section = true;
        }
        if (in_default and std.mem.startsWith(u8, line, key)) {
            if (!wrote_key) try out.writer.print("{s}{s}.desktop\n", .{ key, app_id });
            wrote_key = true;
        } else if (line.len != 0 or !in_default) {
            try out.writer.writeAll(line);
            try out.writer.writeByte('\n');
        }
    }
    if (!found_section) try out.writer.writeAll("[Default Applications]\n");
    if (!wrote_key) try out.writer.print("{s}{s}.desktop\n", .{ key, app_id });
    return out.toOwnedSlice();
}

/// Checks whether `mimeapps.list` points the scheme at a desktop application.
pub fn isLinuxSchemeRegistered(allocator: Allocator, io: Io, applications_dir: []const u8, scheme: []const u8) !bool {
    if (!validScheme(scheme)) return false;
    const path = try std.fmt.allocPrint(allocator, "{s}/mimeapps.list", .{applications_dir});
    defer allocator.free(path);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return false;
    defer allocator.free(bytes);
    const key = try std.fmt.allocPrint(allocator, "x-scheme-handler/{s}=", .{scheme});
    defer allocator.free(key);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var active = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "[")) active = std.mem.eql(u8, line, "[Default Applications]");
        if (active and std.mem.startsWith(u8, line, key) and line.len > key.len) return true;
    }
    return false;
}

/// Removes the application's desktop entry and its matching default mapping.
pub fn uninstallLinuxScheme(allocator: Allocator, io: Io, applications_dir: []const u8, app_id: []const u8, scheme: []const u8) !void {
    if (!validScheme(scheme) or !validAppId(app_id)) return error.InvalidValue;
    const desktop = try std.fmt.allocPrint(allocator, "{s}/{s}.desktop", .{ applications_dir, app_id });
    defer allocator.free(desktop);
    Io.Dir.cwd().deleteFile(io, desktop) catch {};
    const path = try std.fmt.allocPrint(allocator, "{s}/mimeapps.list", .{applications_dir});
    defer allocator.free(path);
    const old = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return;
    defer allocator.free(old);
    const key = try std.fmt.allocPrint(allocator, "x-scheme-handler/{s}=", .{scheme});
    defer allocator.free(key);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var active = false;
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "[")) active = std.mem.eql(u8, line, "[Default Applications]");
        if (active and std.mem.startsWith(u8, line, key) and std.mem.indexOf(u8, line, app_id) != null) continue;
        if (line.len != 0) {
            try out.writer.writeAll(line);
            try out.writer.writeByte('\n');
        }
    }
    const updated = try out.toOwnedSlice();
    defer allocator.free(updated);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = updated });
}

/// Renders a Windows Registry Editor v5 file for the current user.
pub fn renderWindowsRegFile(allocator: Allocator, opts: RegistrationOptions) BuildError![]u8 {
    if (!validScheme(opts.scheme)) return error.InvalidScheme;
    if (!validManifestValue(opts.executable)) return error.InvalidValue;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("Windows Registry Editor Version 5.00\r\n\r\n[HKEY_CURRENT_USER\\Software\\Classes\\") catch return error.OutOfMemory;
    w.writeAll(opts.scheme) catch return error.OutOfMemory;
    w.writeAll("]\r\n@=\"URL:") catch return error.OutOfMemory;
    w.writeAll(opts.scheme) catch return error.OutOfMemory;
    w.writeAll(" Protocol\"\r\n\"URL Protocol\"=\"\"\r\n\r\n[HKEY_CURRENT_USER\\Software\\Classes\\") catch return error.OutOfMemory;
    w.writeAll(opts.scheme) catch return error.OutOfMemory;
    w.writeAll("\\shell\\open\\command]\r\n@=\"") catch return error.OutOfMemory;
    for (opts.executable) |c| {
        if (c == '"' or c == '\\') w.writeByte('\\') catch return error.OutOfMemory;
        w.writeByte(c) catch return error.OutOfMemory;
    }
    w.writeAll("\" \"%1\"\r\n") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// Returns true when a plist's `CFBundleURLSchemes` array contains the requested scheme.
pub fn plistDeclaresScheme(plist_xml: []const u8, scheme: []const u8) bool {
    if (!validScheme(scheme)) return false;
    const key = std.mem.indexOf(u8, plist_xml, "<key>CFBundleURLSchemes</key>") orelse return false;
    const arr = std.mem.indexOfPos(u8, plist_xml, key, "<array>") orelse return false;
    const end = std.mem.indexOfPos(u8, plist_xml, arr, "</array>") orelse return false;
    var pos = arr;
    while (std.mem.indexOfPos(u8, plist_xml, pos, "<string>")) |start| {
        if (start >= end) return false;
        const value_start = start + "<string>".len;
        const value_end = std.mem.indexOfPos(u8, plist_xml, value_start, "</string>") orelse return false;
        if (value_end > end) return false;
        if (std.ascii.eqlIgnoreCase(plist_xml[value_start..value_end], scheme)) return true;
        pos = value_end + "</string>".len;
    }
    return false;
}

test "deep link OS builders validate schemes and render registration formats" {
    const opts: RegistrationOptions = .{ .app_id = "org.example.app", .name = "Example App", .executable = "/opt/Example App", .scheme = "example" };
    const desktop = try renderDesktopEntry(testing.allocator, opts);
    defer testing.allocator.free(desktop);
    try testing.expect(std.mem.indexOf(u8, desktop, "MimeType=x-scheme-handler/example;") != null);
    try testing.expect(std.mem.indexOf(u8, desktop, "Exec=\"/opt/Example App\" %u") != null);
    const reg = try renderWindowsRegFile(testing.allocator, opts);
    defer testing.allocator.free(reg);
    try testing.expect(std.mem.indexOf(u8, reg, "HKEY_CURRENT_USER\\Software\\Classes\\example") != null);
    try testing.expect(std.mem.indexOf(u8, reg, "URL Protocol") != null);
    var escaped = opts;
    escaped.executable = "C:\\Program Files\\Example \"quoted\".exe";
    const escaped_reg = try renderWindowsRegFile(testing.allocator, escaped);
    defer testing.allocator.free(escaped_reg);
    try testing.expect(std.mem.indexOf(u8, escaped_reg, "Example \\\"quoted\\\".exe") != null);
    try testing.expect(plistDeclaresScheme("<key>CFBundleURLSchemes</key><array><string>example</string></array>", "example"));
    try testing.expect(!plistDeclaresScheme("<key>CFBundleURLSchemes</key><array><string>other</string></array>", "example"));
    var invalid = opts;
    invalid.scheme = "javascript";
    try testing.expectError(error.InvalidScheme, renderDesktopEntry(testing.allocator, invalid));
    invalid.scheme = "bad scheme";
    try testing.expectError(error.InvalidScheme, renderWindowsRegFile(testing.allocator, invalid));
    invalid = opts;
    invalid.app_id = "../unsafe";
    try testing.expectError(error.InvalidValue, renderDesktopEntry(testing.allocator, invalid));
}

test "linux scheme install register and uninstall in temporary directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &path_buf);
    const root = path_buf[0..root_len];
    const app_dir = try std.fmt.allocPrint(testing.allocator, "{s}/applications", .{root});
    defer testing.allocator.free(app_dir);
    const opts: RegistrationOptions = .{ .app_id = "org.example.app", .name = "Example", .executable = "/bin/example", .scheme = "example" };
    try installLinuxScheme(testing.allocator, testing.io, app_dir, opts);
    try testing.expect(try isLinuxSchemeRegistered(testing.allocator, testing.io, app_dir, "example"));
    const desktop_path = try std.fmt.allocPrint(testing.allocator, "{s}/org.example.app.desktop", .{app_dir});
    defer testing.allocator.free(desktop_path);
    const desktop = try Io.Dir.cwd().readFileAlloc(testing.io, desktop_path, testing.allocator, .limited(4096));
    defer testing.allocator.free(desktop);
    try testing.expect(std.mem.indexOf(u8, desktop, "MimeType=x-scheme-handler/example;") != null);
    try uninstallLinuxScheme(testing.allocator, testing.io, app_dir, opts.app_id, opts.scheme);
    try testing.expect(!try isLinuxSchemeRegistered(testing.allocator, testing.io, app_dir, "example"));
}
