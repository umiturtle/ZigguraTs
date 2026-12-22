const std = @import("std");
const testing = std.testing;
const rpc = @import("zts_rpc");
const config_import = @import("config_import.zig");
const acl = @import("acl.zig");

const Policy = acl.Policy;
const withWindowLabel = acl.withWindowLabel;
const scopeAllowsPath = acl.scopeAllowsPath;
const scopeAllowsUrl = acl.scopeAllowsUrl;
const permissionIdFor = acl.permissionIdFor;

test "policy resolves referenced and inline capabilities, and fails closed" {
    // The inline capability's JSON tree is owned by this arena (the policy copies what it keeps).
    var json_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer json_arena.deinit();
    const file_json =
        \\[
        \\  { "identifier": "main-window", "windows": ["main"], "permissions": ["core:default", "fs:allow-read-text-file"] },
        \\  { "identifier": "remote-window", "windows": ["main"], "remote": { "urls": ["https://*.example.com"] }, "permissions": ["fs:allow-write-file"] }
        \\]
    ;
    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "main.json", .json = file_json }},
        // The inline object adds a deny that must win over `main-window`'s allow.
        .inline_entries = &.{
            .{ .reference = "main-window" },
            .{ .inline_json = try std.json.parseFromSliceLeaky(std.json.Value, json_arena.allocator(),
                \\{"identifier":"no-shell","windows":["main"],"permissions":["fs:deny-write-file"]}
            , .{}) },
        },
    });
    defer policy.deinit();

    // Allowed: a core command through `core:default`, a plugin command by exact id.
    try testing.expect(policy.allows("plugin:window|set_title", "main", "tauri://localhost"));
    try testing.expect(policy.allows("plugin:fs|read_text_file", "main", "tauri://localhost"));
    // Denied: not in any capability, wrong window, or explicitly denied.
    try testing.expect(!policy.allows("plugin:fs|write_file", "main", "tauri://localhost"));
    try testing.expect(!policy.allows("plugin:fs|read_text_file", "settings", "tauri://localhost"));
    try testing.expect(!policy.allows("", "main", "tauri://localhost"));

    // Remote origin only gets the remote capability.
    try testing.expect(policy.allows("plugin:fs|write_file", "main", "https://api.example.com"));
    try testing.expect(!policy.allows("plugin:fs|write_file", "main", "https://evil.test"));

    // Platform filtering is injectable.
    policy.withPlatform(.windows);
    try testing.expect(policy.allows("plugin:fs|read_text_file", "main", "tauri://localhost"));
}

test "authorizeCall enforces allow deny window scope and attaches only the matching scope" {
    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "acl.json", .json =
        \\[
        \\  {"identifier":"allow-scoped","windows":["main"],"permissions":[{"identifier":"fs:allow-read-text-file","allow":[{"path":"$APPDATA/**"}]}]},
        \\  {"identifier":"deny-secret","windows":["main"],"permissions":["fs:deny-read-text-file"]}
        \\]
        }},
    });
    defer policy.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    ctx.origin = "tauri://localhost";
    try testing.expect(!policy.authorizeCall(&ctx, "plugin:fs|read_text_file", "main"));
    try testing.expectEqualStrings("", ctx.acl_scope_json);

    // The explicit deny takes precedence over an allow from the same matching window.
    var allow_only = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "allow.json", .json = "{\"identifier\":\"allow\",\"windows\":[\"main\"],\"permissions\":[{\"identifier\":\"fs:allow-read-text-file\",\"allow\":[{\"path\":\"$APPDATA/**\"}]}]}" }},
    });
    defer allow_only.deinit();
    try testing.expect(!allow_only.authorizeCall(&ctx, "plugin:fs|read_text_file", "settings"));
    try testing.expect(allow_only.authorizeCall(&ctx, "plugin:fs|read_text_file", "main"));
    try testing.expect(scopeAllowsPath(&ctx, "$APPDATA/config.json"));
    try testing.expect(!scopeAllowsPath(&ctx, "$HOME/secret"));
}

test "policy rejects a dangling capability reference" {
    try testing.expectError(error.UnknownCapability, Policy.init(testing.allocator, .{
        .files = &.{},
        .inline_entries = &.{.{ .reference = "does-not-exist" }},
    }));
}

test "authorizeCtx maps a CallContext to the policy decision" {
    const resolver = struct {
        fn resolve(_: *const rpc.Ctx) ?[]const u8 {
            return "main";
        }
    }.resolve;
    withWindowLabel(resolver);
    defer withWindowLabel(struct {
        fn none(_: *const rpc.Ctx) ?[]const u8 {
            return null;
        }
    }.none);

    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "main.json", .json = "{\"identifier\":\"c\",\"windows\":[\"main\"],\"permissions\":[\"fs:allow-read-text-file\"]}" }},
    });
    defer policy.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    try testing.expect(Policy.authorizeCtx(policy.context(), &ctx, "plugin:fs|read_text_file"));
    try testing.expect(!Policy.authorizeCtx(policy.context(), &ctx, "plugin:fs|write_file"));
}

test "every command of the real core schema maps onto a distinct permission identifier" {
    const mod = @import("mod.zig");
    var buf: [160]u8 = undefined;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |key| testing.allocator.free(key.*);
        seen.deinit(testing.allocator);
    }

    // `CorePluginsSchema` is the schema `withCorePlugins` ships, so this covers `window`, `event`,
    // `path`, `app`, `resources`, `menu` and `tray` exactly as an app would bind them.
    inline for (mod.CorePluginsSchema.commands) |command| {
        // The internal `plugin:__TAURI_CHANNEL__|fetch` is ACL-exempt (see `Policy.allows`).
        if (comptime std.mem.startsWith(u8, command.wire_name, "plugin:__TAURI_CHANNEL__|")) continue;
        const id = permissionIdFor(command.wire_name, true, false, &buf) orelse {
            std.debug.print("no permission id for {s}\n", .{command.wire_name});
            return error.TestUnexpectedResult;
        };
        try testing.expect(std.mem.startsWith(u8, id, "core:"));
        try testing.expect(std.mem.indexOfScalar(u8, id, '_') == null);
        // Uniqueness: two commands must never share one permission id, or an allow would
        // silently grant a second command.
        try testing.expect(!seen.contains(id));
        try seen.put(testing.allocator, try testing.allocator.dupe(u8, id), {});
    }
    try testing.expect(seen.count() >= 40);
}

test "end to end: an imported tauri project yields a working policy" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "tauri.conf.json",
        .data =
        \\{"identifier":"jp.zts.migrated","app":{
        \\  "windows":[{"label":"main"},{"label":"settings"}],
        \\  "security":{"capabilities":["main-window"]}}}
        ,
    });
    try tmp.dir.createDirPath(testing.io, "capabilities");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "capabilities/main-window.json",
        .data =
        \\{"identifier":"main-window","windows":["main"],
        \\ "permissions":["core:default","fs:allow-read-text-file"]}
        ,
    });

    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    var imported = try config_import.load(testing.allocator, testing.io, dir_path);
    defer imported.deinit();

    var policy = try Policy.fromImported(testing.allocator, &imported);
    defer policy.deinit();

    // `main` gets the referenced capability; `settings` has none → fail-closed.
    try testing.expect(policy.allows("plugin:fs|read_text_file", "main", "tauri://localhost"));
    try testing.expect(policy.allows("plugin:window|set_title", "main", "tauri://localhost"));
    try testing.expect(!policy.allows("plugin:fs|read_text_file", "settings", "tauri://localhost"));
    try testing.expect(!policy.allows("plugin:fs|write_file", "main", "tauri://localhost"));
}

test "P0-2: a scoped capability grants only its own paths" {
    const resolver = struct {
        fn main(_: *const rpc.Ctx) ?[]const u8 {
            return "main";
        }
    }.main;
    withWindowLabel(resolver);
    defer withWindowLabel(struct {
        fn none(_: *const rpc.Ctx) ?[]const u8 {
            return null;
        }
    }.none);

    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "scoped.json", .json =
        \\{"identifier":"files","windows":["main"],"permissions":[
        \\  {"identifier":"fs:allow-read-text-file","allow":[{"path":"/app/data/**"}]}
        \\]}
        }},
    });
    defer policy.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    try testing.expect(Policy.authorizeCtx(policy.context(), &ctx, "plugin:fs|read_text_file"));
    try testing.expect(ctx.acl_scope_json.len > 0);
    try testing.expect(scopeAllowsPath(&ctx, "/app/data/notes.txt"));
    try testing.expect(!scopeAllowsPath(&ctx, "/etc/passwd"));
    try testing.expect(!scopeAllowsUrl(&ctx, "https://example.com/data/notes.txt"));
}

test "P0-2: deny wins over allow, and an unscoped grant removes the restriction" {
    const resolver = struct {
        fn main(_: *const rpc.Ctx) ?[]const u8 {
            return "main";
        }
    }.main;
    withWindowLabel(resolver);
    defer withWindowLabel(struct {
        fn none(_: *const rpc.Ctx) ?[]const u8 {
            return null;
        }
    }.none);

    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "deny.json", .json =
        \\{"identifier":"files","windows":["main"],"permissions":[
        \\  {"identifier":"fs:allow-read-text-file","allow":["/app/**"],"deny":["/app/secret/**"]}
        \\]}
        }},
    });
    defer policy.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    try testing.expect(Policy.authorizeCtx(policy.context(), &ctx, "plugin:fs|read_text_file"));
    try testing.expect(scopeAllowsPath(&ctx, "/app/public.txt"));
    try testing.expect(!scopeAllowsPath(&ctx, "/app/secret/key.txt"));

    var open_policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "open.json", .json =
        \\{"identifier":"files","windows":["main"],"permissions":[
        \\  {"identifier":"fs:allow-read-text-file","allow":["/app/**"]},
        \\  "fs:allow-read-text-file"
        \\]}
        }},
    });
    defer open_policy.deinit();
    var ctx2 = rpc.Ctx.init(testing.io, arena.allocator());
    try testing.expect(Policy.authorizeCtx(open_policy.context(), &ctx2, "plugin:fs|read_text_file"));
    try testing.expectEqualStrings("", ctx2.acl_scope_json);
    try testing.expect(scopeAllowsPath(&ctx2, "/etc/passwd"));
}

test "P0-2 fix: capability globs use '/' but a Windows canonical path uses '\\'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = rpc.Ctx.init(testing.io, a);
    ctx.acl_scope_json =
        \\[{"identifier":"fs:allow-read-text-file","allow":[{"path":"**/hello.txt"}],"deny":[{"path":"**/private/**"}]}]
    ;
    try testing.expect(scopeAllowsPath(&ctx, "C:\\Users\\me\\hello.txt"));
    try testing.expect(scopeAllowsPath(&ctx, "/home/me/hello.txt"));
    try testing.expect(!scopeAllowsPath(&ctx, "C:\\Users\\me\\private\\secret.txt"));
    try testing.expect(!scopeAllowsPath(&ctx, "C:\\Users\\me\\other.txt"));

    // A scope-less call is unrestricted.
    var plain = rpc.Ctx.init(testing.io, a);
    try testing.expect(scopeAllowsPath(&plain, "C:\\anything"));
    // URLs keep their own matching rules (no path-separator rewriting).
    plain.acl_scope_json =
        \\[{"identifier":"fs:allow-read-text-file","allow":[{"url":"https://example.com/api/*"}]}]
    ;
    try testing.expect(scopeAllowsUrl(&plain, "https://example.com/api/v1"));
    try testing.expect(!scopeAllowsUrl(&plain, "https://evil.example/api/v1"));
}

test "mailto scopes bind the recipient and combine with HTTPS allow and deny rules" {
    var ctx = rpc.Ctx.init(testing.io, testing.allocator);
    ctx.acl_scope_json =
        \\[  {"allow":[{"url":"mailto:*@example.com"},{"url":"mailto:exact@partner.test"},{"url":"https://example.com/**"}],
        \\    "deny":[{"url":"mailto:admin@example.com"},{"url":"https://example.com/admin/**"}]} ]
    ;
    for ([_][]const u8{ "mailto:user@EXAMPLE.com?subject=Hello%20there", "mailto:exact@partner.test", "https://example.com/ok" }) |allowed| {
        try testing.expect(scopeAllowsUrl(&ctx, allowed));
    }
    for ([_][]const u8{
        "mailto:admin@EXAMPLE.com",                "mailto:other@partner.test",                  "mailto:Exact@partner.test",
        "mailto:user@example.com.evil.test",       "https://example.com/admin/secret",           "mailto:user@example.com\r\n",
        "mailto:user@example.com\\",               "mailto:user@example.com,other@partner.test", "mailto:user@example.com?bcc=other@partner.test",
        "mailto:user@example.com?subject=x%0d%0a", "mailto:user%40other.test@example.com",
    }) |denied| try testing.expect(!scopeAllowsUrl(&ctx, denied));
    try testing.expect(acl.urlPatternMatch("mailto:*", "mailto:hello@partner.test"));
    try testing.expect(!acl.urlPatternMatch("mailto:*", "https://partner.test/"));
    try testing.expect(!acl.urlPatternMatch("mailto:*\r\n", "mailto:hello@partner.test"));
    try testing.expect(!acl.urlPatternMatch("mailto:*\\@partner.test", "mailto:hello@partner.test"));
}

test "local origin matching rejects hostile authority suffixes" {
    try testing.expect(acl.isLocalOrigin("tauri://localhost"));
    try testing.expect(acl.isLocalOrigin("HTTP://TAURI.LOCALHOST:1420/path"));
    try testing.expect(!acl.isLocalOrigin("http://tauri.localhost.evil.example"));
    try testing.expect(!acl.isLocalOrigin("tauri://localhost.evil"));
    try testing.expect(!acl.isLocalOrigin("asset://localhost.evil"));
}

test "a deny in a later capability overrides an earlier grant in diagnostics" {
    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "precedence.json", .json =
        \\[
        \\  {"identifier":"grant","permissions":["fs:allow-read-text-file"]},
        \\  {"identifier":"deny","permissions":["fs:deny-read-text-file"]}
        \\]
        }},
    });
    defer policy.deinit();
    try testing.expect(!policy.allows("plugin:fs|read_text_file", "main", "tauri://localhost"));
    try testing.expect(policy.grantingCapability("plugin:fs|read_text_file", "main", "tauri://localhost") == null);
}

test "glob matcher bounds adversarial backtracking and releases generated inputs" {
    const allocator = testing.allocator;
    const pattern = try allocator.alloc(u8, 258);
    defer allocator.free(pattern);
    pattern[0] = '*';
    @memset(pattern[1..257], 'a');
    pattern[257] = 'b';
    const text = try allocator.alloc(u8, 20_000);
    defer allocator.free(text);
    @memset(text, 'a');
    try testing.expect(!acl.globMatch(pattern, text));
}
