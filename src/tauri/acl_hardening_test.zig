//! Hardening & Performance Tests for `src/tauri/acl.zig` (`src/tauri/acl_hardening_test.zig`).

const std = @import("std");
const testing = std.testing;

const rpc = @import("zts_rpc");
const acl = @import("acl.zig");
const acl_scope = @import("acl_scope.zig");

const Policy = acl.Policy;
const Capability = acl.Capability;
const Platform = acl.Platform;

fn capAllows(identifier: []const u8, cmd: []const u8) bool {
    const c: Capability = .{
        .identifier = "test",
        .windows = &.{"main"},
        .permissions = &.{.{ .identifier = identifier }},
    };
    return c.allows(cmd, "main", "tauri://localhost");
}

test "permission identifiers are derived from the wire command (kebab-case, core prefix)" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings(
        "fs:allow-read-text-file",
        acl.permissionIdFor("plugin:fs|read_text_file", false, false, &buf).?,
    );
    try testing.expectEqualStrings(
        "core:window:allow-set-title",
        acl.permissionIdFor("plugin:window|set_title", true, false, &buf).?,
    );
    try testing.expectEqualStrings(
        "core:menu:allow-set-as-app-menu",
        acl.permissionIdFor("plugin:menu|set_as_app_menu", true, false, &buf).?,
    );
    try testing.expectEqualStrings(
        "dialog:deny-open",
        acl.permissionIdFor("plugin:dialog|open", false, true, &buf).?,
    );
    try testing.expect(acl.permissionIdFor("no-pipe", false, false, &buf) == null);
}

test "capability matching: window globs, platforms, local vs remote" {
    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "main.json",
            .json =
            \\{
            \\  "identifier": "main-window",
            \\  "windows": ["main", "plugin-*"],
            \\  "platforms": ["linux", "macOS"],
            \\  "permissions": ["core:default", "fs:allow-read-text-file"]
            \\}
            ,
        }},
    });
    defer policy.deinit();

    const capability = policy.capabilities[0];
    try testing.expect(capability.matchesWindow("main"));
    try testing.expect(capability.matchesWindow("plugin-media"));
    try testing.expect(!capability.matchesWindow("settings"));
    try testing.expect(capability.matchesPlatform(.linux));
    try testing.expect(capability.matchesPlatform(.macos));
    try testing.expect(!capability.matchesPlatform(.windows));

    try testing.expect(capability.matchesOrigin("tauri://localhost"));
    try testing.expect(!capability.matchesOrigin("https://evil.example"));
    try testing.expect(capability.allows("plugin:fs|read_text_file", "main", "tauri://localhost"));
    try testing.expect(capability.allows("plugin:window|set_title", "main", "tauri://localhost"));
    try testing.expect(!capability.allows("plugin:fs|write_file", "main", "tauri://localhost"));
    try testing.expect(!capability.allows("plugin:fs|read_text_file", "settings", "tauri://localhost"));
}

test "isLocalOrigin rejects empty, file://, about:, null, and userinfo smuggling" {
    try testing.expect(!acl.isLocalOrigin(""));
    try testing.expect(!acl.isLocalOrigin("file:///etc/passwd"));
    try testing.expect(!acl.isLocalOrigin("FILE:///C:/Windows/win.ini"));
    try testing.expect(!acl.isLocalOrigin("about:blank"));
    try testing.expect(!acl.isLocalOrigin("about:srcdoc"));
    try testing.expect(!acl.isLocalOrigin("null"));
    try testing.expect(!acl.isLocalOrigin("tauri://user@localhost"));
    try testing.expect(!acl.isLocalOrigin("http://evil@tauri.localhost"));
    try testing.expect(!acl.isLocalOrigin("http://tauri.localhost:notaport"));

    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "local.json", .json = "{\"identifier\":\"local\",\"windows\":[\"main\"],\"permissions\":[\"core:default\"]}" }},
    });
    defer policy.deinit();
    try testing.expect(!policy.allows("plugin:window|set_title", "main", ""));
    try testing.expect(!policy.allows("plugin:window|set_title", "main", "file:///index.html"));
    try testing.expect(!policy.allows("plugin:window|set_title", "main", "about:blank"));
    try testing.expect(policy.allows("plugin:window|set_title", "main", "tauri://localhost"));
}

test "unscoped allow preserves deny scopes from other capabilities and folds case on Windows/macOS" {
    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "combined.json",
            .json =
            \\[
            \\  {"identifier":"restricted","windows":["main"],"permissions":[
            \\    {"identifier":"fs:allow-read-text-file","allow":["/app/**"],"deny":["/app/secret/**"]}
            \\  ]},
            \\  {"identifier":"broad","windows":["main"],"permissions":["fs:allow-read-text-file"]}
            \\]
            ,
        }},
    });
    defer policy.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // On Linux: unscoped allow opens `/tmp/ok.txt`, while `/app/secret/key` remains DENIED.
    policy.withPlatform(.linux);
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    ctx.origin = "tauri://localhost";
    try testing.expect(policy.authorizeCall(&ctx, "plugin:fs|read_text_file", "main"));
    try testing.expect(acl.scopeAllowsPath(&ctx, "/tmp/ok.txt"));
    try testing.expect(!acl.scopeAllowsPath(&ctx, "/app/secret/key.txt"));
    try testing.expect(acl.scopeAllowsPath(&ctx, "/app/SECRET/key.txt"));

    // On Windows and macOS: case-variant `/app/SECRET/key.txt` MUST ALSO BE DENIED.
    for ([_]Platform{ .macos, .windows }) |plat| {
        policy.withPlatform(plat);
        var pctx = rpc.Ctx.init(testing.io, arena.allocator());
        pctx.origin = "tauri://localhost";
        try testing.expect(policy.authorizeCall(&pctx, "plugin:fs|read_text_file", "main"));
        try testing.expect(acl.scopeAllowsPath(&pctx, "/tmp/ok.txt"));
        try testing.expect(!acl.scopeAllowsPath(&pctx, "/app/SECRET/key.txt"));
        try testing.expect(!acl.scopeAllowsPath(&pctx, "\\app\\SeCrEt\\key.txt"));
    }

    // Explicit platform override works for raw JSON scopes too.
    var raw_ctx = rpc.Ctx.init(testing.io, arena.allocator());
    raw_ctx.acl_scope_json = "[{\"deny\":[{\"path\":\"/app/secret/**\"},{\"path\":\"C:/app/secret/**\"}]}]";
    try testing.expectEqual(@as(?bool, false), acl.scopeVerdictForPlatform(&raw_ctx, "/app/SECRET/a", false, .macos));
    try testing.expectEqual(@as(?bool, false), acl.scopeVerdictForPlatform(&raw_ctx, "\\app\\SECRET\\a", false, .windows));
    try testing.expectEqual(@as(?bool, false), acl.scopeVerdictForPlatform(&raw_ctx, "C:\\app\\SECRET\\a", false, .windows));
    try testing.expectEqual(@as(?bool, true), acl.scopeVerdictForPlatform(&raw_ctx, "/app/SECRET/a", false, .linux));
}

test "single-scope authorizeCall + scopeAllowsPath performs zero per-request allocations" {
    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "fast.json",
            .json =
            \\{"identifier":"fast","windows":["main"],"permissions":[
            \\  {"identifier":"fs:allow-read-text-file","allow":[{"path":"/app/data/**"}],"deny":[{"path":"/app/data/secret/**"}]}
            \\]}
            ,
        }},
    });
    defer policy.deinit();

    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var ctx = rpc.Ctx.init(testing.io, failing.allocator());
    ctx.origin = "tauri://localhost";

    try testing.expect(policy.authorizeCall(&ctx, "plugin:fs|read_text_file", "main"));
    try testing.expect(acl.scopeAllowsPath(&ctx, "/app/data/notes.txt"));
    try testing.expect(!acl.scopeAllowsPath(&ctx, "/app/data/secret/key.pem"));
    try testing.expect(!acl.scopeAllowsPath(&ctx, "/etc/passwd"));
    try testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "destructive and privileged commands require explicit permissions and are never in :default" {
    const destructive = [_][]const u8{
        "plugin:window|create",
        "plugin:window|close",
        "plugin:window|destroy",
        "plugin:window|emit_window_event",
        "plugin:webview|create_webview_window",
        "plugin:webview|create_webview",
        "plugin:webview|close",
        "plugin:webview|eval",
        "plugin:webview|clear_all_browsing_data",
        "plugin:app|exit",
        "plugin:app|remove_data_store",
        "plugin:fs|write_file",
        "plugin:fs|write_text_file",
        "plugin:fs|remove",
        "plugin:fs|rename",
        "plugin:fs|copy_file",
        "plugin:fs|mkdir",
        "plugin:fs|create",
        "plugin:fs|open",
        "plugin:fs|truncate",
        "plugin:fs|ftruncate",
        "plugin:fs|write",
        "plugin:fs|asset_scope_add",
        "plugin:fs|asset_scope_remove",
        "plugin:fs|asset_scope_clear",
        "plugin:dialog|open",
        "plugin:dialog|save",
        "plugin:opener|open_url",
        "plugin:opener|open_path",
        "plugin:process|exit",
        "plugin:single-instance|request_lock",
        "plugin:store|set",
        "plugin:store|delete",
        "plugin:store|clear",
        "plugin:store|save",
        "plugin:log|clear",
        "plugin:notification|notify",
        "plugin:updater|download_and_install",
        "plugin:sql|load",
        "plugin:sql|execute",
        "plugin:http|fetch",
        "plugin:http|fetch_send",
        "plugin:clipboard-manager|read_text",
        "plugin:clipboard-manager|write_text",
    };
    for (destructive) |cmd| {
        try testing.expect(!capAllows("core:default", cmd));
        try testing.expect(!capAllows("fs:default", cmd));
        try testing.expect(!capAllows("store:default", cmd));
        try testing.expect(!capAllows("sql:default", cmd));
        try testing.expect(!capAllows("http:default", cmd));
        try testing.expect(!capAllows("updater:default", cmd));
        try testing.expect(!capAllows("clipboard-manager:default", cmd));
        try testing.expect(!capAllows("dialog:default", cmd));
    }

    // Explicit grants still resolve; getters stay in `:default`.
    try testing.expect(capAllows("core:app:allow-exit", "plugin:app|exit"));
    try testing.expect(capAllows("fs:allow-remove", "plugin:fs|remove"));
    try testing.expect(capAllows("updater:allow-download-and-install", "plugin:updater|download_and_install"));
    try testing.expect(capAllows("sql:allow-execute", "plugin:sql|execute"));
    try testing.expect(capAllows("http:allow-fetch", "plugin:http|fetch"));
    try testing.expect(capAllows("core:default", "plugin:window|set_title"));
    try testing.expect(capAllows("core:default", "plugin:webview|get_all_webviews"));
    try testing.expect(capAllows("store:default", "plugin:store|get"));
}

test "unscoped allow + deny URL fails closed on >2048B URLs, glob step-limit overflow, and leading-dot wildcards" {
    // 1. Leading/double-dot wildcard host bypasses are rejected; genuine subdomains match.
    try testing.expect(!acl.urlPatternMatch("https://*.example.com", "https://.example.com"));
    try testing.expect(!acl.urlPatternMatch("https://*.example.com", "https://..example.com"));
    try testing.expect(!acl.urlPatternMatch("https://*.example.com", "https://.a.example.com"));
    try testing.expect(!acl.urlPatternMatch("https://*.example.com", "https://a..example.com"));
    try testing.expect(acl.urlPatternMatch("https://*.example.com", "https://sub.example.com"));

    // 2. Unscoped allow + scoped URL deny via Policy.authorizeCall (compiled blob) and legacy JSON.
    var policy = try Policy.init(testing.allocator, .{
        .files = &.{.{
            .file_name = "url-deny.json",
            .json =
            \\[
            \\  {"identifier":"scoped-deny","windows":["main"],"permissions":[
            \\    {"identifier":"http:allow-fetch","deny":[{"url":"https://secret.example.com/**"}]}
            \\  ]},
            \\  {"identifier":"unscoped","windows":["main"],"permissions":["http:allow-fetch"]}
            \\]
            ,
        }},
    });
    defer policy.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());
    ctx.origin = "tauri://localhost";
    try testing.expect(policy.authorizeCall(&ctx, "plugin:http|fetch", "main"));

    const a2050: [2050]u8 = @splat('a');
    const over_url = "https://secret.example.com/" ++ a2050;
    try testing.expect(acl.scopeAllowsUrl(&ctx, "https://public.example.com/ok"));
    try testing.expect(!acl.scopeAllowsUrl(&ctx, "https://secret.example.com/token"));
    try testing.expect(!acl.scopeAllowsUrl(&ctx, over_url));

    var legacy_ctx = rpc.Ctx.init(testing.io, arena.allocator());
    legacy_ctx.acl_scope_json = "[{\"deny\":[{\"url\":\"https://secret.example.com/**\"}]}]";
    try testing.expect(!acl.scopeAllowsUrl(&legacy_ctx, over_url));

    // 3. globMatchFoldResult step-limit overflow returns .eval_error and fails closed under deny.
    const a300: [300]u8 = @splat('a');
    const a1000: [1000]u8 = @splat('a');
    const evil_lbl = "*" ++ a300 ++ "b";
    const long_lbl: []const u8 = &a1000;
    try testing.expectEqual(acl_scope.MatchResult.eval_error, acl_scope.globMatchFoldResult(evil_lbl, long_lbl, false));

    const host_deny_url = "https://" ++ evil_lbl ++ ".example.com/**";
    const target_host_url = "https://" ++ a1000 ++ ".example.com/secret";
    var host_deny_json_buf: [1024]u8 = undefined;
    const host_deny_json = try std.fmt.bufPrint(
        &host_deny_json_buf,
        "[{{\"identifier\":\"host-deny\",\"windows\":[\"main\"],\"permissions\":[{{\"identifier\":\"http:allow-fetch\",\"deny\":[{{\"url\":\"{s}\"}}]}}]}},{{\"identifier\":\"broad\",\"windows\":[\"main\"],\"permissions\":[\"http:allow-fetch\"]}}]",
        .{host_deny_url},
    );
    var host_policy = try Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "host-deny.json", .json = host_deny_json }},
    });
    defer host_policy.deinit();

    var hctx = rpc.Ctx.init(testing.io, arena.allocator());
    hctx.origin = "tauri://localhost";
    try testing.expect(host_policy.authorizeCall(&hctx, "plugin:http|fetch", "main"));
    try testing.expect(!acl.scopeAllowsUrl(&hctx, target_host_url));
}
