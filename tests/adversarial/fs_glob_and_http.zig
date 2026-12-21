//! Adversarial filesystem (`asset://`, `plugin:fs`), glob, and HTTP (`plugin:http`) tests (`M6-32`).

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const zts_core = @import("zts_core");
const zts_rpc = @import("zts_rpc");
const zts_tauri = @import("zts_tauri");

const acl = zts_tauri.acl;
const fs = zts_tauri.fs;
const http = zts_tauri.http;
const ProtocolRouter = zts_tauri.ProtocolRouter;
const AssetScope = zts_tauri.AssetScope;

fn createTempRootAndSymlinks(tmp: *testing.TmpDir) !struct {
    root_abs: [:0]u8,
    allowed_abs: [:0]u8,
    outside_abs: [:0]u8,
} {
    try tmp.dir.createDirPath(testing.io, "allowed/Secret");
    try tmp.dir.createDirPath(testing.io, "outside");

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "allowed/ok.txt", .data = "safe-content" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "allowed/.ENV", .data = "API_KEY=leaked-env" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "allowed/Secret/token.txt", .data = "SECRET=leaked-token" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside/secret.txt", .data = "OUTSIDE_SECRET" });

    // Directory symlink and file symlink escaping out of `allowed/` into `outside/`.
    try tmp.dir.symLink(testing.io, "../outside", "allowed/escape_dir", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, "../outside/secret.txt", "allowed/escape_file.txt", .{});

    const root_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    errdefer testing.allocator.free(root_abs);
    const allowed_abs = try tmp.dir.realPathFileAlloc(testing.io, "allowed", testing.allocator);
    errdefer testing.allocator.free(allowed_abs);
    const outside_abs = try tmp.dir.realPathFileAlloc(testing.io, "outside", testing.allocator);
    errdefer testing.allocator.free(outside_abs);

    return .{ .root_abs = root_abs, .allowed_abs = allowed_abs, .outside_abs = outside_abs };
}

test "M6-32 adversarial: asset:// (ProtocolRouter + AssetScope) rejects symlink escapes outside allowed roots" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const layout = createTempRootAndSymlinks(&tmp) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer testing.allocator.free(layout.root_abs);
    defer testing.allocator.free(layout.allowed_abs);
    defer testing.allocator.free(layout.outside_abs);

    var dyn_scope = try AssetScope.init(testing.allocator, testing.io, &.{"**"}, null);
    defer dyn_scope.deinit();

    const Dummy = struct {
        pub fn nop() void {}
    };
    var rpc_router = zts_rpc.Schema(.{ .root = Dummy }).bind(.{});
    var rec = zts_core.RecordingHost.init(testing.allocator);
    defer rec.deinit();

    const router = ProtocolRouter.init(testing.allocator, testing.io, .{
        .asset_root_dir = layout.allowed_abs,
        .asset_scope = &dyn_scope,
    }, rpc_router.handler());

    // 1. In-scope file serves 200 OK.
    var ok_res = router.handleRequest(rec.host(), .{ .window_id = .invalid, .method = "GET", .uri = "asset://localhost/ok.txt" });
    defer ok_res.body.deinit();
    try testing.expectEqual(@as(u16, 200), ok_res.status_code);
    try testing.expectEqualStrings("safe-content", ok_res.body.slice());

    // 2. Directory symlink escape MUST be rejected with 403 and MUST NOT leak outside bytes.
    var esc_dir_res = router.handleRequest(rec.host(), .{ .window_id = .invalid, .method = "GET", .uri = "asset://localhost/escape_dir/secret.txt" });
    defer esc_dir_res.body.deinit();
    try testing.expectEqual(@as(u16, 403), esc_dir_res.status_code);
    try testing.expect(std.mem.indexOf(u8, esc_dir_res.body.slice(), "OUTSIDE_SECRET") == null);

    // 3. File symlink escape MUST be rejected with 403.
    var esc_file_res = router.handleRequest(rec.host(), .{ .window_id = .invalid, .method = "GET", .uri = "asset://localhost/escape_file.txt" });
    defer esc_file_res.body.deinit();
    try testing.expectEqual(@as(u16, 403), esc_file_res.status_code);
    try testing.expect(std.mem.indexOf(u8, esc_file_res.body.slice(), "OUTSIDE_SECRET") == null);

    // 4. Lexical traversal (`..` / `%2e%2e`) MUST be rejected with 403.
    var trav_res = router.handleRequest(rec.host(), .{ .window_id = .invalid, .method = "GET", .uri = "asset://localhost/%2e%2e/outside/secret.txt" });
    defer trav_res.body.deinit();
    try testing.expectEqual(@as(u16, 403), trav_res.status_code);
}

test "M6-32 adversarial: plugin:fs rejects symlink escapes and case-folded deny bypasses (.ENV, Secret/token.txt)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const layout = createTempRootAndSymlinks(&tmp) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer testing.allocator.free(layout.root_abs);
    defer testing.allocator.free(layout.allowed_abs);
    defer testing.allocator.free(layout.outside_abs);

    const scope = try fs.Scope.initCanonical(testing.allocator, testing.io, .current(), &.{
        .{ .path = layout.allowed_abs, .recursive = true },
    });
    var resources = zts_tauri.ResourceTable.init(testing.allocator, testing.io);
    defer resources.deinit();
    var paths: zts_tauri.PathState = .{ .data_dir = layout.allowed_abs, .cwd = layout.allowed_abs };
    var fs_state = fs.FsState.init(testing.allocator, testing.io, scope, &resources, &paths);
    defer fs_state.deinit();

    // Direct fs.Scope symlink escape checks.
    const esc_dir_path = try std.fmt.allocPrint(testing.allocator, "{s}/escape_dir/secret.txt", .{layout.allowed_abs});
    defer testing.allocator.free(esc_dir_path);
    const esc_file_path = try std.fmt.allocPrint(testing.allocator, "{s}/escape_file.txt", .{layout.allowed_abs});
    defer testing.allocator.free(esc_file_path);
    const ok_path = try std.fmt.allocPrint(testing.allocator, "{s}/ok.txt", .{layout.allowed_abs});
    defer testing.allocator.free(ok_path);
    const env_upper_path = try std.fmt.allocPrint(testing.allocator, "{s}/.ENV", .{layout.allowed_abs});
    defer testing.allocator.free(env_upper_path);
    const secret_mixed_path = try std.fmt.allocPrint(testing.allocator, "{s}/Secret/token.txt", .{layout.allowed_abs});
    defer testing.allocator.free(secret_mixed_path);

    try testing.expectError(error.OutOfScope, fs_state.scope.resolveAlloc(testing.io, testing.allocator, esc_dir_path, layout.allowed_abs));
    try testing.expectError(error.OutOfScope, fs_state.scope.resolveAlloc(testing.io, testing.allocator, esc_file_path, layout.allowed_abs));

    // ACL policy with deny rules `**/.env` and `**/secret/**` evaluated with case-folding platforms
    // (macOS / Windows) MUST block `.ENV` and `Secret/token.txt` through `fs.Commands.read_text_file`.
    const allowed_norm = try testing.allocator.dupe(u8, layout.allowed_abs);
    defer testing.allocator.free(allowed_norm);
    std.mem.replaceScalar(u8, allowed_norm, '\\', '/');
    const allow_glob = try std.fmt.allocPrint(testing.allocator, "{s}/**", .{allowed_norm});
    defer testing.allocator.free(allow_glob);
    const allow_glob_json = try std.json.Stringify.valueAlloc(testing.allocator, allow_glob, .{});
    defer testing.allocator.free(allow_glob_json);

    const cap_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"identifier\":\"fs-adv\",\"windows\":[\"main\"],\"permissions\":[{{\"identifier\":\"fs:allow-read-text-file\",\"allow\":[{{\"path\":{s}}}],\"deny\":[{{\"path\":\"**/.env\"}},{{\"path\":\"**/secret/**\"}}]}}]}}",
        .{allow_glob_json},
    );
    defer testing.allocator.free(cap_json);

    for ([_]acl.Platform{ .macos, .windows }) |plat| {
        var policy = try acl.Policy.init(testing.allocator, .{
            .files = &.{.{ .file_name = "fs-adv.json", .json = cap_json }},
        });
        defer policy.deinit();
        policy.withPlatform(plat);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var ctx = zts_rpc.Ctx.init(testing.io, arena.allocator());
        ctx.origin = "tauri://localhost";
        try testing.expect(policy.authorizeCall(&ctx, "plugin:fs|read_text_file", "main"));

        // Safe file allowed.
        const text = try fs.Commands.read_text_file(&ctx, &fs_state, .{ .path = ok_path });
        try testing.expectEqualStrings("safe-content", text);

        // Symlink escapes denied.
        try testing.expectError(error.OutOfScope, fs.Commands.read_text_file(&ctx, &fs_state, .{ .path = esc_dir_path }));
        try testing.expectError(error.OutOfScope, fs.Commands.read_text_file(&ctx, &fs_state, .{ .path = esc_file_path }));

        // Case-folded deny bypasses MUST be rejected!
        try testing.expect(!acl.scopeAllowsPath(&ctx, env_upper_path));
        try testing.expect(!acl.scopeAllowsPath(&ctx, secret_mixed_path));
        try testing.expectError(error.OutOfScope, fs.Commands.read_text_file(&ctx, &fs_state, .{ .path = env_upper_path }));
        try testing.expectError(error.OutOfScope, fs.Commands.read_text_file(&ctx, &fs_state, .{ .path = secret_mixed_path }));
    }
}

test "M6-32 adversarial: zts_core.glob.match rejects character-class prefix bypasses and malformed brackets" {
    const glob = zts_core.glob;

    // Exact char-class match vs prefix bypass on non-match.
    try testing.expect(glob.match("/[a-z]/ok", "/a/ok"));
    try testing.expect(!glob.match("/[a-z]/ok", "/9/a/ok"));
    try testing.expect(!glob.match("/[a-z]/ok", "/9a/ok"));
    try testing.expect(!glob.match("/[a-z]/ok", "/ab/ok"));
    try testing.expect(!glob.match("/[a-z]/ok", "/A/ok"));
    try testing.expect(!glob.match("/[a-z]/ok", "//ok"));

    // Negated classes (`[!...]` and `[^...]`) must never match `/` or bypass prefix.
    try testing.expect(glob.match("/[!a-z]/ok", "/9/ok"));
    try testing.expect(!glob.match("/[!a-z]/ok", "/a/ok"));
    try testing.expect(!glob.match("/[!a-z]/ok", "//ok"));
    try testing.expect(!glob.match("/[!a-z]/ok", "/a/9/ok"));
    try testing.expect(glob.match("/[^a-z]/ok", "/9/ok"));
    try testing.expect(!glob.match("/[^a-z]/ok", "/z/ok"));
    try testing.expect(!glob.match("/[^a-z]/ok", "//ok"));

    // Malformed brackets: unclosed `[`, empty `[]`, reversed range `[z-a]`.
    try testing.expect(glob.match("/[abc", "/[abc"));
    try testing.expect(!glob.match("/[abc", "/a"));
    try testing.expect(!glob.match("/[", "/a"));
    try testing.expect(glob.match("/[", "/["));
    try testing.expect(!glob.match("/[]/ok", "/a/ok"));
    try testing.expect(!glob.match("/[z-a]/ok", "/m/ok"));
}

test "M6-32 adversarial: plugin:http std_transport.Candidates blocks post-DNS private IPs and mixed-record poisoning" {
    const Candidates = http.std_transport.Candidates;
    const pub1 = try Io.net.IpAddress.parse("93.184.216.34", 443);
    const pub2 = try Io.net.IpAddress.parse("1.1.1.1", 443);
    const pub_v6 = try Io.net.IpAddress.parse("2606:2800:220:1:248:1893:25c8:1946", 443);

    // Pure public answers are clean.
    var clean: Candidates = .{};
    clean.add(pub1, true);
    clean.add(pub2, true);
    clean.add(pub_v6, true);
    try testing.expect(!clean.saw_private);
    try testing.expectEqual(@as(usize, 3), clean.len);

    // Any single private IP (loopback, RFC1918, cloud IMDS link-local, ULA, IPv4-mapped loopback)
    // poisons the entire lookup even when mixed with public records before or after it.
    const private_ips = [_][]const u8{
        "127.0.0.1",
        "10.0.0.1",
        "172.16.0.1",
        "192.168.1.1",
        "169.254.169.254",
        "::1",
        "fc00::1",
        "fe80::1",
        "::ffff:127.0.0.1",
    };

    for (private_ips) |ip_str| {
        const priv = try Io.net.IpAddress.parse(ip_str, 443);

        // Public first, then private -> poisoned!
        var mix_after: Candidates = .{};
        mix_after.add(pub1, true);
        mix_after.add(priv, true);
        mix_after.add(pub2, true);
        try testing.expect(mix_after.saw_private);

        // Private first, then public -> poisoned!
        var mix_before: Candidates = .{};
        mix_before.add(priv, true);
        mix_before.add(pub1, true);
        try testing.expect(mix_before.saw_private);
    }
}

test "M6-32 adversarial: plugin:http PR #135 SSRF regressions, scope/redirect rules, and cross-origin credential stripping" {
    // 1. PR #135 review regressions: trailing-dot localhost variants, RFC 8215 NAT64, 6to4 loopback, SIIT loopback.
    const open_public: http.HttpScope = .{
        .allow = &.{ "http://**", "https://**" },
        .block_private_hosts = true,
    };
    // Positive control: public hosts pass.
    try open_public.checkUrl("https://example.com/");
    const ssrf_urls = [_][]const u8{
        "http://localhost../",
        "http://localhost.../",
        "http://LOCALHOST/",
        "http://foo.localhost/",
        "http://0.0.0.0/",
        "http://[::]/",
        "http://100.64.0.1/",
        "http://[64:ff9b::7f00:1]/",
        "http://[64:ff9b:1::8.8.8.8]/",
        "http://[2002:7f00:0001::]/",
        "http://[::ffff:0:127.0.0.1]/",
    };
    for (ssrf_urls) |bad_url| {
        try testing.expectError(error.PrivateAddressBlocked, open_public.checkUrl(bad_url));
    }
    try testing.expectError(error.InvalidUrl, open_public.checkUrl("http://a@127.0.0.1/"));

    // 2. HttpScope.checkRedirect enforces .deny, .same_origin, and .in_scope + deny globs.
    const deny_redir: http.HttpScope = .{
        .allow = &.{"https://api.example.com/**"},
        .redirect_policy = .deny,
    };
    try testing.expectError(error.RedirectNotAllowed, deny_redir.checkRedirect("https://api.example.com/a", "https://api.example.com/b"));

    const same_orig: http.HttpScope = .{
        .allow = &.{"https://**.example.com/**"},
        .redirect_policy = .same_origin,
    };
    try same_orig.checkRedirect("https://api.example.com/a", "https://api.example.com/b");
    try testing.expectError(error.RedirectNotAllowed, same_orig.checkRedirect("https://api.example.com/a", "https://other.example.com/b"));

    // 3. Mock transport verifying Authorization / Cookie / Proxy-Authorization are:
    //    - KEPT on same-origin redirects
    //    - STRIPPED on cross-origin redirects
    //    - Blocked by acl.scopeAllowsUrl when redirect target hits an ACL deny rule.
    const MockTransport = struct {
        hop: usize = 0,
        redirect_to: []const u8 = "",
        loc_headers: [1]http.Header = undefined,
        saw_auth_on_second: bool = false,
        saw_cookie_on_second: bool = false,
        saw_proxy_auth_on_second: bool = false,
        saw_custom_on_second: bool = false,

        fn readFn(_: ?*anyopaque, _: []u8) http.TransportError!usize {
            return 0;
        }
        fn closeFn(_: ?*anyopaque) void {}
        const empty_body_vtable: http.Body.VTable = .{ .read = readFn, .close = closeFn };

        fn sendFn(ctx: ?*anyopaque, req: *const http.Request) http.TransportError!http.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.hop += 1;
            if (self.hop == 1) {
                self.loc_headers[0] = .{ .name = "Location", .value = self.redirect_to };
                return .{
                    .status = 302,
                    .headers = &self.loc_headers,
                    .body = .{ .ctx = null, .vtable = &empty_body_vtable },
                };
            }
            for (req.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) self.saw_auth_on_second = true;
                if (std.ascii.eqlIgnoreCase(h.name, "cookie")) self.saw_cookie_on_second = true;
                if (std.ascii.eqlIgnoreCase(h.name, "proxy-authorization")) self.saw_proxy_auth_on_second = true;
                if (std.ascii.eqlIgnoreCase(h.name, "x-trace")) self.saw_custom_on_second = true;
            }
            return .{
                .status = 200,
                .body = .{ .ctx = null, .vtable = &empty_body_vtable },
            };
        }

        fn transport(self: *@This()) http.Transport {
            return .{ .ctx = self, .vtable = &.{ .send = sendFn } };
        }
    };

    const acl_cap =
        \\{
        \\  "identifier": "http-adv",
        \\  "windows": ["main"],
        \\  "permissions": [{
        \\    "identifier": "http:allow-fetch-send",
        \\    "allow": [
        \\      { "url": "https://a.example.com/**" },
        \\      { "url": "https://b.example.com/**" }
        \\    ],
        \\    "deny": [
        \\      { "url": "https://b.example.com/blocked/**" }
        \\    ]
        \\  }]
        \\}
    ;
    var policy = try acl.Policy.init(testing.allocator, .{
        .files = &.{.{ .file_name = "http-adv.json", .json = acl_cap }},
    });
    defer policy.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = zts_rpc.Ctx.init(testing.io, arena.allocator());
    ctx.origin = "tauri://localhost";
    try testing.expect(policy.authorizeCall(&ctx, "plugin:http|fetch_send", "main"));

    const http_scope: http.HttpScope = .{
        .allow = &.{ "https://a.example.com/**", "https://b.example.com/**" },
        .redirect_policy = .in_scope,
    };

    const sensitive_headers: []const []const []const u8 = &.{
        &.{ "Authorization", "Bearer top-secret" },
        &.{ "Cookie", "sid=secret-cookie" },
        &.{ "Proxy-Authorization", "Basic c2VjcmV0" },
        &.{ "X-Trace", "keep-me" },
    };

    // 3a. Cross-origin redirect strips Authorization, Cookie, Proxy-Authorization while keeping X-Trace.
    {
        var mock: MockTransport = .{ .redirect_to = "https://b.example.com/landing" };
        var st = http.HttpState.init(testing.allocator, testing.io, mock.transport(), http_scope);
        defer st.deinit();

        const rid = try st.createRequest(.{
            .method = "GET",
            .url = "https://a.example.com/start",
            .headers = sensitive_headers,
        });
        var final_url: []u8 = undefined;
        const resp = try st.sendChecked(rid, &final_url, &ctx);
        defer testing.allocator.free(final_url);
        defer resp.body.close();

        try testing.expectEqual(@as(u16, 200), resp.status);
        try testing.expectEqualStrings("https://b.example.com/landing", final_url);
        try testing.expect(!mock.saw_auth_on_second);
        try testing.expect(!mock.saw_cookie_on_second);
        try testing.expect(!mock.saw_proxy_auth_on_second);
        try testing.expect(mock.saw_custom_on_second);
    }

    // 3b. Same-origin redirect keeps Authorization, Cookie, Proxy-Authorization.
    {
        var mock: MockTransport = .{ .redirect_to = "https://a.example.com/next" };
        var st = http.HttpState.init(testing.allocator, testing.io, mock.transport(), http_scope);
        defer st.deinit();

        const rid = try st.createRequest(.{
            .method = "GET",
            .url = "https://a.example.com/start",
            .headers = sensitive_headers,
        });
        var final_url: []u8 = undefined;
        const resp = try st.sendChecked(rid, &final_url, &ctx);
        defer testing.allocator.free(final_url);
        defer resp.body.close();

        try testing.expectEqual(@as(u16, 200), resp.status);
        try testing.expect(mock.saw_auth_on_second);
        try testing.expect(mock.saw_cookie_on_second);
        try testing.expect(mock.saw_proxy_auth_on_second);
        try testing.expect(mock.saw_custom_on_second);
    }

    // 3c. Redirect into ACL-denied URL fails with UrlNotAllowed even though HttpScope allowed b.example.com/**.
    {
        var mock: MockTransport = .{ .redirect_to = "https://b.example.com/blocked/secret" };
        var st = http.HttpState.init(testing.allocator, testing.io, mock.transport(), http_scope);
        defer st.deinit();

        const rid = try st.createRequest(.{
            .method = "GET",
            .url = "https://a.example.com/start",
        });
        var final_url: []u8 = undefined;
        try testing.expectError(error.UrlNotAllowed, st.sendChecked(rid, &final_url, &ctx));
    }
}
