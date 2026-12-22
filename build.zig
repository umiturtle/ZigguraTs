const std = @import("std");
const zts_build = @import("src/build_tools/mod.zig");
const support = @import("build/support.zig");
const steps = @import("build/steps.zig");

const detectSystemGtkWebkit = support.detectSystemGtkWebkit;
const withImport = support.withImport;
const NativeBackends = support.NativeBackends;
const WasmModules = support.WasmModules;
const linkWebviewNativeDeps = support.linkWebviewNativeDeps;

/// Inputs to the public `embedFrontendDir` build helper.
pub const EmbedFrontendDirOptions = struct {
    /// Frontend static build output directory (Astro `dist/`, Next.js `out/`, Vite `dist/`, ...).
    src_dir: std.Build.LazyPath,
    /// Import name of the generated `zts_web.Assets` module.
    module_name: []const u8 = "embedded_frontend",
    /// Emit deterministic gzip twins (`gzip_entries`).
    gzip: bool = true,
    /// Hash inline `<script>` / `<style>` bodies into `csp_hashes`.
    csp: bool = true,
};

/// Generated frontend module and its associated build step.
pub const EmbeddedFrontendDir = struct {
    /// The generation step (add it as a dependency of anything consuming the module).
    run: *std.Build.Step.Run,
    /// Generated module exposing `entries`, `sha256_digests` and `assets: zts_web.Assets`.
    module: *std.Build.Module,
};

/// Scans `opts.src_dir` at build time and generates a deterministic `zts_web.Assets` module
/// backed by `@embedFile`, ready for `embedFrontendDir`-based static serving / SSG export.
pub fn embedFrontendDir(
    b: *std.Build,
    web_mod: *std.Build.Module,
    opts: EmbedFrontendDirOptions,
) EmbeddedFrontendDir {
    const embedded = zts_build.embedFrontend(b, .{
        .src_dir = opts.src_dir,
        .web_mod = web_mod,
        .module_name = opts.module_name,
        .gzip = opts.gzip,
        .csp = opts.csp,
    });
    return .{ .run = embedded.run, .module = embedded.module };
}

/// Configures the public modules, executables, and repository test steps.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_release_strip = (optimize == .small or optimize == .fast);
    const strip: ?bool = if (is_release_strip) true else null;

    const is_linux = target.result.os.tag == .linux;
    const enable_gtk = b.option(
        bool,
        "gtk",
        "Enable native Linux GTK3 + WebKit2GTK 4.1 backend (default: auto-detected via pkg-config)",
    ) orelse (is_linux and target.query.isNative() and detectSystemGtkWebkit(b));

    // macOS native backend (`Cocoa` + `WKWebView`, `M3-01`). Auto-enabled for macOS targets;
    // the Objective-C shim is NEVER compiled on Linux/Windows (`-Dmacos=false` keeps it out).
    const is_macos = target.result.os.tag == .macos;
    const enable_macos = b.option(
        bool,
        "macos",
        "Enable native macOS Cocoa + WKWebView backend (default: auto-detected from the target OS)",
    ) orelse is_macos;

    // Windows native backend (`Win32` + Direct `WebView2`, `M3-02`). Auto-enabled for Windows
    // targets; the Win32/COM declarations are never analyzed on other OSes.
    const is_windows = target.result.os.tag == .windows;
    const unwind_tables: ?std.builtin.UnwindTables = if (optimize == .small and !is_windows) .none else null;
    const enable_windows = b.option(
        bool,
        "windows",
        "Enable native Windows Win32 + Direct WebView2 backend (default: auto-detected from the target OS)",
    ) orelse is_windows;

    const backends: NativeBackends = .{
        .gtk = is_linux and enable_gtk,
        .macos = is_macos and enable_macos,
        .windows = is_windows and enable_windows,
    };
    const has_native_webview = backends.gtk or backends.macos or backends.windows;
    const enable_headless_mock = b.option(
        bool,
        "headless-mock",
        "Include the HeadlessMock WebView (default: off for native ReleaseSmall/ReleaseFast)",
    ) orelse (!is_release_strip or !has_native_webview);

    // Tauri's native plugins only need the OS flags. WebView variants add their own flags so
    // the test and C ABI artifacts can keep the mock without changing the public module.
    const native_opts = b.addOptions();
    backends.addOptions(native_opts);
    const webview_opts = b.addOptions();
    backends.addOptions(webview_opts);
    webview_opts.addOption(bool, "enable_headless_mock", enable_headless_mock);
    webview_opts.addOption(bool, "export_c_api", false);

    // Standalone public modules: each source file has one owner in the import graph.
    const safe_cast_mod = b.addModule("zts_safe_cast", .{ .root_source_file = b.path("src/core/safe_cast.zig"), .target = target, .optimize = optimize, .strip = strip, .unwind_tables = unwind_tables, .link_libc = false });
    const escape_mod = b.addModule("zts_escape", .{ .root_source_file = b.path("src/core/escape.zig"), .target = target, .optimize = optimize, .strip = strip, .unwind_tables = unwind_tables, .link_libc = false });
    const cast_import: std.Build.Module.Import = .{ .name = "zts_safe_cast", .module = safe_cast_mod };
    const escape_import: std.Build.Module.Import = .{ .name = "zts_escape", .module = escape_mod };
    const agora_dep = b.dependency("agora", .{ .target = target, .optimize = optimize });
    const agora_core_mod = agora_dep.module("agora_core");
    if (agora_core_mod.strip == false) agora_core_mod.strip = null;
    const foundation_mod = b.addModule("zts_foundation", .{
        .root_source_file = b.path("src/core/foundation.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ cast_import, escape_import, .{ .name = "agora_core", .module = agora_core_mod } },
    });
    // Level 1a: `zts_web` — Standalone embedded asset server, RFC 9110 `206` HTTP Range, MIME & CSP.
    const web_mod = b.addModule("zts_web", .{
        .root_source_file = b.path("src/core/web.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{.{ .name = "zts_foundation", .module = foundation_mod }},
    });
    // Level 1b: `zts_rpc` — Standalone `comptime` JSON/Binary RPC router, codec & `tsgen`.
    const rpc_mod = b.addModule("zts_rpc", .{
        .root_source_file = b.path("src/rpc/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ cast_import, escape_import, .{ .name = "zts_foundation", .module = foundation_mod } },
    });

    // Level 1c: `zts_bridge` — Standalone pure-Zig HTTP/1.1 + `206` Range + triple-CSRF RPC + SSE server.
    // Zero OS GUI / WebView dependencies (consumable standalone by engines, streaming tools & servers).
    const bridge_mod = b.addModule("zts_bridge", .{
        .root_source_file = b.path("src/bridge/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_foundation", .module = foundation_mod }, .{ .name = "zts_web", .module = web_mod }, .{ .name = "zts_rpc", .module = rpc_mod } },
    });

    // Level 1d: `zts_webview` — Standalone minimal native WebView (`GTK3 + WebKit2GTK 4.1`),
    // `HeadlessMock`, and flat C ABI (`include/zts_webview.h`). Zero JSON / RPC / Tauri coupling!
    const webview_mod = b.addModule("zts_webview", .{
        .root_source_file = b.path("src/webview/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = has_native_webview,
        .imports = &.{ .{ .name = "zts_foundation", .module = foundation_mod }, .{ .name = "webview_options", .module = webview_opts.createModule() } },
    });

    // The Linux/macOS/Windows link-library list lives here, ONCE. `zts_webview` itself uses it, and
    // because a static archive does not propagate the OS libraries its objects need, every *consumer*
    // of `libzts_webview` (the strict C99 ABI check and `examples/c_embed`) applies it as well.
    // Windows: the same import libraries Microsoft's `WebView2Loader.lib` declares, resolved from the
    // Zig 0.17 toolchain's bundled `x86_64-windows-gnu` import libs (no SDK / MSVC needed).
    // `use_pkg_config = .no` is mandatory: the GitHub-hosted Windows runners have no `pkg-config`
    // executable, and Zig's default (`.yes`) turns every `kernel32` lookup into a hard configure
    // error before the linker ever runs.
    linkWebviewNativeDeps(webview_mod, backends);
    if (backends.macos) {
        // Pure C ABI Objective-C shim: no `@cImport`, no `addTranslateC`, ~2s cold link.
        webview_mod.addCSourceFile(.{
            .file = b.path("src/webview/macos_shim.m"),
            .flags = &.{ "-fobjc-arc", "-fno-objc-arc-exceptions", "-Wall", "-Wextra" },
        });
    }

    // Level 1e: `zts_core` — Desktop framework core (`zts_foundation` + `zts_web` + Window `Host` VTable).
    const core_mod = b.addModule("zts_core", .{
        .root_source_file = b.path("src/core/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_foundation", .module = foundation_mod }, .{ .name = "zts_web", .module = web_mod } },
    });
    // Level 1f: `zts_tauri` — Pure-Zig Tauri v2 wire protocol, `Channel(T)`, JS bootstrap & core plugins.
    const tauri_mod = b.addModule("zts_tauri", .{
        .root_source_file = b.path("src/tauri/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_foundation", .module = foundation_mod }, .{ .name = "zts_web", .module = web_mod }, .{ .name = "zts_core", .module = core_mod }, .{ .name = "zts_rpc", .module = rpc_mod } },
    });

    // Level 1f-bis: `zts_tauri_native` — OS dialog & clipboard backends for `zts_tauri` plugins
    // (`M4-01`). This is the ONLY module that links GTK / Cocoa / Win32 on behalf of `zts_tauri`;
    // the plugin wire layer and its `Mock` backends stay Pure Zig.
    const tauri_native_mod = b.addModule("zts_tauri_native", .{
        .root_source_file = b.path("src/tauri/native.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = has_native_webview,
        .imports = &.{
            // The backends consume the plugin vtables and snapshot types from the public
            // `zts_tauri` module; importing them by name (not by file path) keeps every file
            // owned by exactly one module, which is what lets an app import both modules.
            .{ .name = "zts_tauri", .module = tauri_mod },
            .{ .name = "native_options", .module = native_opts.createModule() },
        },
    });
    if (backends.gtk) {
        tauri_native_mod.linkSystemLibrary("gtk+-3.0", .{});
        tauri_native_mod.linkSystemLibrary("gdk-3.0", .{});
        tauri_native_mod.linkSystemLibrary("glib-2.0", .{});
    }
    if (backends.macos) {
        tauri_native_mod.addCSourceFile(.{
            .file = b.path("src/tauri/native_macos_shim.m"),
            .flags = &.{ "-fobjc-arc", "-fno-objc-arc-exceptions", "-Wall", "-Wextra" },
        });
        tauri_native_mod.addCSourceFile(.{
            .file = b.path("src/tauri/menu/native_macos_shim.m"),
            .flags = &.{ "-fobjc-arc", "-fno-objc-arc-exceptions", "-Wall", "-Wextra" },
        });
        // `NSStatusItem` tray shim (`M4-06`); reuses the menu shim's `zts_menu_init`.
        tauri_native_mod.addCSourceFile(.{
            .file = b.path("src/tauri/tray/native_macos_shim.m"),
            .flags = &.{ "-fobjc-arc", "-fno-objc-arc-exceptions", "-Wall", "-Wextra" },
        });
        tauri_native_mod.linkFramework("Cocoa", .{});
        tauri_native_mod.linkFramework("Foundation", .{});
        // `native_macos_shim.m` maps filter extensions to UTIs (`UTType`), not the deprecated
        // LaunchServices APIs.
        tauri_native_mod.linkFramework("UniformTypeIdentifiers", .{});
    }
    if (backends.windows) {
        for ([_][]const u8{
            // `comctl32` provides `SetWindowSubclass`, which is how `plugin:menu` learns about
            // `WM_COMMAND` without the webview having to know about menus.
            "user32", "kernel32", "comctl32", "ole32", "oleaut32", "shlwapi", "shell32",
        }) |lib| tauri_native_mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    }

    // Level 1g: `zts_wasm` — Isomorphic `wasm32-freestanding` runtime (`WasmHost`, `Instance`, C ABI exports).
    const wasm_mod = b.addModule("zts_wasm", .{
        .root_source_file = b.path("src/wasm/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ cast_import, escape_import, .{ .name = "zts_foundation", .module = foundation_mod }, .{ .name = "zts_core", .module = core_mod }, .{ .name = "zts_rpc", .module = rpc_mod }, .{ .name = "zts_tauri", .module = tauri_mod } },
    });

    // Level 1h: `zts_ssg` — Bidirectional SSG toolkit (`embedFrontendDir` manifest generation +
    // subpath-safe static `dist/` exporter with pre-rendering & scoped asset bundling).
    const ssg_mod = b.addModule("zts_ssg", .{
        .root_source_file = b.path("src/ssg/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_foundation", .module = foundation_mod }, .{ .name = "zts_web", .module = web_mod }, .{ .name = "zts_wasm", .module = wasm_mod } },
    });

    // Level 2: `z_ts` — Full umbrella module re-exporting all orthogonal layers + `BridgeHost`, `WebviewHost` & `DesktopRuntime`.
    const root_mod = b.addModule("z_ts", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .imports = &.{
            .{ .name = "zts_foundation", .module = foundation_mod },
            .{ .name = "zts_web", .module = web_mod },
            .{ .name = "zts_core", .module = core_mod },
            .{ .name = "zts_rpc", .module = rpc_mod },
            .{ .name = "zts_bridge", .module = bridge_mod },
            .{ .name = "zts_webview", .module = webview_mod },
            .{ .name = "zts_tauri", .module = tauri_mod },
            .{ .name = "zts_wasm", .module = wasm_mod },
            .{ .name = "zts_ssg", .module = ssg_mod },
        },
    });

    // Level 2b: `zts_runtime_native` — the OPTIONAL bridge between `z_ts.DesktopRuntime` and
    // `zts_tauri_native`. Kept out of `z_ts` so a headless / HTTP / WASM consumer never links
    // GTK, Cocoa or Win32. Applications that want native menus, trays, dialogs and clipboard
    // depend on this module and call `NativeRuntime.init(rt)`.
    const runtime_native_mod = b.addModule("zts_runtime_native", .{
        .root_source_file = b.path("src/runtime_native/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = has_native_webview,
        .imports = &.{
            .{ .name = "z_ts", .module = root_mod },
            .{ .name = "zts_core", .module = core_mod },
            .{ .name = "zts_rpc", .module = rpc_mod },
            .{ .name = "zts_tauri", .module = tauri_mod },
            .{ .name = "zts_tauri_native", .module = tauri_native_mod },
        },
    });

    // Reuse the public graph when it already includes the mock. Otherwise substitute the
    // same mock-enabled webview everywhere in the test graph, even with -Dheadless-mock=false.
    const test_webview_mod = if (enable_headless_mock) webview_mod else blk: {
        const test_webview_opts = b.addOptions();
        backends.addOptions(test_webview_opts);
        test_webview_opts.addOption(bool, "enable_headless_mock", true);
        test_webview_opts.addOption(bool, "export_c_api", false);
        break :blk withImport(b, webview_mod, "webview_options", test_webview_opts.createModule());
    };
    const test_root_mod = if (enable_headless_mock) root_mod else withImport(b, root_mod, "zts_webview", test_webview_mod);
    const test_runtime_native_mod = if (enable_headless_mock) runtime_native_mod else withImport(b, runtime_native_mod, "z_ts", test_root_mod);

    // Standalone external-consumer simulation: links ONLY standalone foundation modules
    // WITHOUT `zts_core` or `z_ts`!
    const standalone_consumer_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration/standalone_modules.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{
            .{ .name = "zts_foundation", .module = foundation_mod },
            .{ .name = "zts_web", .module = web_mod },
            .{ .name = "zts_rpc", .module = rpc_mod },
            .{ .name = "zts_bridge", .module = bridge_mod },
            .{ .name = "zts_webview", .module = test_webview_mod },
        },
    });

    // SSG / WebAssembly E2E: the same app spec as the native tests, driven by `@tauri-apps/api` in Node 22.
    const wasm_optimize = b.option(
        std.builtin.Optimize,
        "wasm-optimize",
        "Optimize mode for the wasm32-freestanding SSG demo bundle (debug/safe/fast/small; default small)",
    ) orelse .small;

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.generic },
    });

    const wasm_strip: ?bool = if (wasm_optimize == .small or wasm_optimize == .fast) true else null;
    const wasm_unwind: ?std.builtin.UnwindTables = if (wasm_optimize == .small) .none else null;
    const wasm_deps = WasmModules.create(b, wasm_target, wasm_optimize, wasm_strip, wasm_unwind);

    const wasm_app_mod = b.createModule(.{
        .root_source_file = b.path("tests/e2e/ssg/wasm_app.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .strip = wasm_strip,
        .unwind_tables = wasm_unwind,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_core", .module = wasm_deps.core }, .{ .name = "zts_rpc", .module = wasm_deps.rpc }, .{ .name = "zts_tauri", .module = wasm_deps.tauri }, .{ .name = "zts_wasm", .module = wasm_deps.wasm } },
    });
    const wasm_app_exe = b.addExecutable(.{ .name = "zts_ssg_app", .root_module = wasm_app_mod });
    // Zig 0.17 only forwards `export` / `@export` symbols into the wasm export section under
    // `-rdynamic`; without it the linker keeps just `memory` + `_start`.
    wasm_app_exe.rdynamic = true;
    wasm_app_exe.entry = .disabled;

    // Native copy of the very same spec (`std.testing.allocator` zero-leak lifecycle proof).
    const wasm_app_native_mod = b.createModule(.{
        .root_source_file = b.path("tests/e2e/ssg/wasm_app.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_core", .module = core_mod }, .{ .name = "zts_rpc", .module = rpc_mod }, .{ .name = "zts_tauri", .module = tauri_mod }, .{ .name = "zts_wasm", .module = wasm_mod } },
    });
    const wasm_app_native_tests = b.addTest(.{ .root_module = wasm_app_native_mod });

    // Inbound SSG: generate an `zts_web.Assets` module from a multi-page frontend build tree.
    const embedded_frontend = embedFrontendDir(b, web_mod, .{ .src_dir = b.path("tests/e2e/ssg/fixtures/site"), .module_name = "embedded_frontend" });
    const embedded_consumer_mod = b.createModule(.{
        .root_source_file = b.path("tests/e2e/ssg/embedded_consumer.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_web", .module = web_mod }, .{ .name = "embedded_frontend", .module = embedded_frontend.module } },
    });
    const embedded_consumer_tests = b.addTest(.{ .root_module = embedded_consumer_mod });

    // Native SSG exporter CLI (reads the compiled `.wasm`, writes `dist/`).
    const export_demo_mod = b.createModule(.{
        .root_source_file = b.path("tests/e2e/ssg/export_demo.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ .{ .name = "zts_web", .module = web_mod }, .{ .name = "zts_ssg", .module = ssg_mod } },
    });
    const export_demo_exe = b.addExecutable(.{ .name = "zts_ssg_export_demo", .root_module = export_demo_mod });

    const run_export = b.addRunArtifact(export_demo_exe);
    run_export.addArg("--wasm");
    run_export.addFileArg(wasm_app_exe.getEmittedBin());
    run_export.addArg("--assets");
    run_export.addArg("tests/e2e/ssg/fixtures/assets");
    run_export.addArg("--out");
    const dist_dir = run_export.addOutputDirectoryArg("dist");

    // Strict C99 ABI consumer executable verifying `include/zts_webview.h` layout & exported symbols!
    const c_abi_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = true,
    });
    c_abi_mod.addIncludePath(b.path("include"));
    c_abi_mod.addCSourceFile(.{
        .file = b.path("tests/integration/verify_c_abi.c"),
        .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" },
    });
    // The static archive is the only production artifact that forces the flat C entry points.
    const c_api_webview_opts = b.addOptions();
    backends.addOptions(c_api_webview_opts);
    c_api_webview_opts.addOption(bool, "enable_headless_mock", true);
    c_api_webview_opts.addOption(bool, "export_c_api", true);
    const c_abi_lib = b.addLibrary(.{
        .name = "zts_webview_static",
        .linkage = .static,
        .root_module = withImport(b, webview_mod, "webview_options", c_api_webview_opts.createModule()),
    });
    c_abi_mod.linkLibrary(c_abi_lib);
    linkWebviewNativeDeps(c_abi_mod, backends);
    const c_abi_exe = b.addExecutable(.{
        .name = "verify_webview_c_abi",
        .root_module = c_abi_mod,
    });

    // `M3-03`: a **pure C99** host that owns its own window + event loop and mounts `zts_webview`
    // as an overlay child. Only built where a native backend exists (it opens a real window).
    var c_embed_run: ?*std.Build.Step.Run = null;
    if (has_native_webview) {
        const c_embed_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = unwind_tables,
            .link_libc = true,
        });
        c_embed_mod.addIncludePath(b.path("include"));
        c_embed_mod.addCSourceFile(.{
            .file = b.path("examples/c_embed/main.c"),
            .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" },
        });
        c_embed_mod.linkLibrary(c_abi_lib);
        linkWebviewNativeDeps(c_embed_mod, backends);
        const c_embed_exe = b.addExecutable(.{
            .name = "zts_c_embed",
            .root_module = c_embed_mod,
        });
        b.installArtifact(c_embed_exe);
        c_embed_run = b.addRunArtifact(c_embed_exe);
    }

    // Declared outside the Windows block so the `test` step can depend on it conditionally.
    var windows_e2e_run: ?*std.Build.Step.Run = null;

    // `M3-02` deployment proof: a **single** self-contained `.exe` (no `WebView2Loader.dll`).
    // Built for every Windows target — including Linux -> `-Dtarget=x86_64-windows-gnu` — and
    // installed so `ci-windows` can execute the exact shipped binary.
    if (backends.windows) {
        const smoke_mod = b.createModule(.{
            .root_source_file = b.path("tests/e2e/webview/windows_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = unwind_tables,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zts_webview", .module = webview_mod },
            },
        });
        const smoke_exe = b.addExecutable(.{
            .name = "zts_webview2_smoke",
            .root_module = smoke_mod,
        });
        b.installArtifact(smoke_exe);

        // The E2E runs as a *standalone executable*, not as a `test` block: a crash inside a COM or
        // browser callback must surface as plain stderr in the CI log (and not as an opaque
        // "1 crash" in the test runner's accounting). `zig build test` depends on it below.
        const e2e_mod = b.createModule(.{
            .root_source_file = b.path("tests/e2e/webview/windows_e2e.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = unwind_tables,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zts_webview", .module = webview_mod },
            },
        });
        const e2e_exe = b.addExecutable(.{
            .name = "zts_webview2_e2e",
            .root_module = e2e_mod,
        });
        const run_e2e = b.addRunArtifact(e2e_exe);
        windows_e2e_run = run_e2e;
    }

    const foundation_tests = b.addTest(.{ .root_module = foundation_mod });
    const web_tests = b.addTest(.{ .root_module = web_mod });
    const rpc_tests = b.addTest(.{ .root_module = rpc_mod });
    const bridge_tests = b.addTest(.{ .root_module = bridge_mod });
    const webview_tests = b.addTest(.{ .root_module = test_webview_mod });
    const core_tests = b.addTest(.{ .root_module = core_mod });
    const tauri_tests = b.addTest(.{ .root_module = tauri_mod });
    const tauri_native_tests = b.addTest(.{ .root_module = tauri_native_mod });
    const runtime_native_tests = b.addTest(.{ .root_module = test_runtime_native_mod });
    const native_integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration/native.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        // The test reads one environment escape hatch (`ZTS_SKIP_NATIVE_WEBKIT`) via `std.c.getenv`,
        // so it always links libc even on a `-Dgtk=false` build.
        .link_libc = true,
        .imports = &.{
            .{ .name = "z_ts", .module = test_root_mod },
            .{ .name = "zts_core", .module = core_mod },
            .{ .name = "zts_tauri", .module = tauri_mod },
            .{ .name = "zts_webview", .module = test_webview_mod },
            .{ .name = "zts_tauri_native", .module = tauri_native_mod },
            .{ .name = "zts_runtime_native", .module = test_runtime_native_mod },
        },
    });
    const native_integration_tests = b.addTest(.{ .root_module = native_integration_mod });
    const wasm_tests = b.addTest(.{ .root_module = wasm_mod });
    const ssg_tests = b.addTest(.{ .root_module = ssg_mod });
    const standalone_tests = b.addTest(.{ .root_module = standalone_consumer_mod });
    const umbrella_tests = b.addTest(.{ .root_module = test_root_mod });

    // Bundle unmodified upstream `@tauri-apps/api` v2 (`tsc --noEmit --strict` + `esbuild`) and
    // run full live E2E tests against BOTH `BridgeServer`+Node22 (all 3 OSes) AND `WebKit2GTK 4.1`!
    const prepare_tauri_js = b.addSystemCommand(&.{ "node", "scripts/ci/prepare-tauri-e2e.mjs" });
    const bundled_tauri_js = prepare_tauri_js.addOutputFileArg("e2e_suite.bundle.js");
    // Invalidate bundle whenever TS sources or lockfile change
    prepare_tauri_js.addFileInput(b.path("tests/e2e/tauri/src/e2e_suite.ts"));
    prepare_tauri_js.addFileInput(b.path("tests/e2e/tauri/src/generated_api.ts"));
    prepare_tauri_js.addFileInput(b.path("tests/e2e/tauri/package.json"));

    const tauri_e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/e2e/tauri/e2e_live.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .imports = &.{
            .{ .name = "z_ts", .module = test_root_mod },
            .{ .name = "e2e_bundle", .module = b.createModule(.{ .root_source_file = bundled_tauri_js }) },
        },
    });
    // 4-mode isomorphism gate: run the SAME `@tauri-apps/api` v2 bundle against the
    // serverless `wasm32-freestanding` build over a static-file host (static CDN semantics).
    const run_wasm_e2e = b.addSystemCommand(&.{ "node", "tests/e2e/ssg/node_wasm_runner.mjs" });
    run_wasm_e2e.addDirectoryArg(dist_dir);
    run_wasm_e2e.addFileArg(bundled_tauri_js);

    const tauri_e2e_tests = b.addTest(.{ .root_module = tauri_e2e_mod });

    // -------------------------------------------------------------------------
    // `M5-01`: `bindings.gen.ts` is generated from the counter schema at build time.
    //   `zig build tsgen`           -> writes `examples/counter/web/bindings.gen.ts`
    //   `zig build check-bindings`  -> fails when the committed file is stale (CI runs this)
    // -------------------------------------------------------------------------
    const counter_schema_mod = b.createModule(.{
        .root_source_file = b.path("examples/counter/src/bindings_schema.zig"),
        .target = b.graph.host,
        .optimize = .safe,
        .imports = &.{ .{ .name = "zts_core", .module = core_mod }, .{ .name = "zts_rpc", .module = rpc_mod }, .{ .name = "zts_tauri", .module = tauri_mod }, .{ .name = "zts_wasm", .module = wasm_mod } },
    });
    const bindings_path = "examples/counter/web/bindings.gen.ts";
    const tsgen_runner = zts_build.tsgenRunner(b, counter_schema_mod, null);

    const tsgen = zts_build.tsgenBindings(b, .{
        .schema_mod = counter_schema_mod,
        .output_path = bindings_path,
        .runner = tsgen_runner,
    });
    const tsgen_step = b.step("tsgen", "Regenerate examples/counter/web/bindings.gen.ts from the counter schema");
    tsgen_step.dependOn(tsgen.step);

    const check_bindings = zts_build.tsgenBindings(b, .{
        .schema_mod = counter_schema_mod,
        .output_path = bindings_path,
        .check = true,
        .runner = tsgen_runner,
    });
    const check_bindings_step = b.step("check-bindings", "Fail when bindings.gen.ts is out of date");
    check_bindings_step.dependOn(check_bindings.step);

    // `src/build_tools/{assets,embed_main}.zig` are std-only, so their tests run on every host.
    const build_tools_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/build_tools/assets.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
    }) });
    const embed_main_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/build_tools/embed_main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
    }) });

    // Documentation site (`M5-06`): the Markdown renderer and the site builder are std-only, so
    // their tests run everywhere; `zig build docs` renders docs/**/*.md into zig-out/docs.
    const docsite_mod = b.createModule(.{
        .root_source_file = b.path("src/docsite/mod.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = false,
        .imports = &.{ cast_import, escape_import },
    });
    const docsite_tests = b.addTest(.{ .root_module = docsite_mod });
    const docsite_exe = b.addExecutable(.{
        .name = "zts_docsite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/docsite/main.zig"),
            .target = b.graph.host,
            .optimize = .safe,
            .link_libc = false,
            .imports = &.{
                .{ .name = "zts_escape", .module = b.createModule(.{ .root_source_file = b.path("src/core/escape.zig"), .link_libc = false }) },
                .{ .name = "zts_safe_cast", .module = b.createModule(.{ .root_source_file = b.path("src/core/safe_cast.zig"), .link_libc = false }) },
            },
        }),
    });
    const run_docsite = b.addRunArtifact(docsite_exe);
    run_docsite.has_side_effects = true;
    run_docsite.setCwd(b.path("."));
    run_docsite.addArg("--out");
    run_docsite.addArg("zig-out/docs");
    b.step("docs", "Render the documentation site into zig-out/docs").dependOn(&run_docsite.step);

    const zts_root = b.pathResolve(&.{ b.root.root_dir.path orelse ".", b.root.sub_path });
    const cli_options = b.addOptions();
    const pkg_url = b.option([]const u8, "zts-pkg-url", "Published ziggurats archive URL baked into `zts init`") orelse "";
    const pkg_hash = b.option([]const u8, "zts-pkg-hash", "`zig fetch` hash of --zts-pkg-url") orelse "";
    if ((pkg_url.len == 0) != (pkg_hash.len == 0)) std.debug.panic("-Dzts-pkg-url and -Dzts-pkg-hash must be passed together", .{});
    cli_options.addOption([]const u8, "zts_root", if (pkg_url.len > 0) "" else zts_root);
    cli_options.addOption([]const u8, "zts_pkg_url", pkg_url);
    cli_options.addOption([]const u8, "zts_pkg_hash", pkg_hash);

    const bundler_mod = b.addModule("zts_bundler", .{ .root_source_file = b.path("src/bundler/mod.zig"), .target = target, .optimize = optimize, .strip = strip, .unwind_tables = unwind_tables, .link_libc = false, .imports = &.{ cast_import, escape_import } });
    const cli_mod = b.createModule(.{ .root_source_file = b.path("src/cli/mod.zig"), .target = target, .optimize = optimize, .strip = strip, .unwind_tables = unwind_tables, .link_libc = false, .imports = &.{ cast_import, escape_import } });
    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    const bundler_tests = b.addTest(.{ .root_module = bundler_mod });

    const zts_exe = b.addExecutable(.{
        .name = "zts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = unwind_tables,
            .link_libc = false,
            .imports = &.{ cast_import, escape_import, .{ .name = "zts_cli_options", .module = cli_options.createModule() }, .{ .name = "zts_bundler", .module = bundler_mod } },
        }),
    });
    b.installArtifact(zts_exe);

    const test_step = b.step("test", "Run isolated standalone package tests + C99 ABI check + full ziggurats & Tauri v2 E2E suite");
    for ([_]*std.Build.Module{ safe_cast_mod, escape_mod }) |mod| test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    for ([_]*std.Build.Step.Compile{ foundation_tests, web_tests, rpc_tests, bridge_tests, webview_tests, core_tests, tauri_tests }) |t| test_step.dependOn(&b.addRunArtifact(t).step);
    // Keep side-effecting so CI can grep stdout markers (`OK menu-win32`, `OK tray-cocoa`, etc.).
    for ([_]*std.Build.Step.Compile{ tauri_native_tests, runtime_native_tests, native_integration_tests }) |t| {
        const run = b.addRunArtifact(t);
        run.has_side_effects = true;
        test_step.dependOn(&run.step);
    }
    for ([_]*std.Build.Step.Compile{ wasm_tests, ssg_tests, build_tools_tests, embed_main_tests, cli_tests, bundler_tests, docsite_tests, standalone_tests, c_abi_exe, umbrella_tests, tauri_e2e_tests, wasm_app_native_tests, embedded_consumer_tests }) |t| test_step.dependOn(&b.addRunArtifact(t).step);
    test_step.dependOn(check_bindings.step);
    test_step.dependOn(&run_wasm_e2e.step);
    if (windows_e2e_run) |run_e2e| test_step.dependOn(&run_e2e.step);
    if (c_embed_run) |run_embed| test_step.dependOn(&run_embed.step);
    b.step("test-native-integration", "Run the OS boundary integration tests").dependOn(&b.addRunArtifact(native_integration_tests).step);

    steps.addGuardrailSteps(b, .{
        .target = target,
        .optimize = optimize,
        .test_root_mod = test_root_mod,
        .core_mod = core_mod,
        .rpc_mod = rpc_mod,
        .bridge_mod = bridge_mod,
        .test_webview_mod = test_webview_mod,
        .tauri_mod = tauri_mod,
        .bundler_mod = bundler_mod,
        .test_step = test_step,
        .strip = strip,
        .unwind_tables = unwind_tables,
    });
}
