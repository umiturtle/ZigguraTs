//! Shared build helpers extracted from `build.zig` (`M6-46`, Issue #106).

const std = @import("std");

pub fn detectSystemGtkWebkit(b: *std.Build) bool {
    var code: u8 = 0;
    _ = b.runAllowFail(&.{ "pkg-config", "--exists", "webkit2gtk-4.1", "gtk+-3.0" }, &code, .ignore) catch return false;
    return code == 0;
}

// Private variants reuse the public module's settings and read-only link inputs (including the
// macOS shim), but have their own import table. Each artifact uses only one variant of a source.
pub fn withImport(b: *std.Build, base: *const std.Build.Module, name: []const u8, replacement: *std.Build.Module) *std.Build.Module {
    const variant = b.createModule(.{});
    variant.init(b, .{ .existing = base });
    variant.cached_graph = .{ .modules = &.{}, .names = &.{} };
    variant.import_table = .empty;
    for (base.import_table.keys(), base.import_table.values()) |key, mod| {
        variant.addImport(key, if (std.mem.eql(u8, key, name)) replacement else mod);
    }
    return variant;
}

pub const NativeBackends = struct {
    gtk: bool,
    macos: bool,
    windows: bool,

    pub fn addOptions(self: NativeBackends, opts: *std.Build.Step.Options) void {
        opts.addOption(bool, "enable_gtk", self.gtk);
        opts.addOption(bool, "enable_macos", self.macos);
        opts.addOption(bool, "enable_windows", self.windows);
    }
};

pub fn linkWebviewNativeDeps(mod: *std.Build.Module, native: NativeBackends) void {
    if (native.gtk) {
        for ([_][]const u8{ "gtk+-3.0", "webkit2gtk-4.1", "libsoup-3.0", "javascriptcoregtk-4.1" }) |lib|
            mod.linkSystemLibrary(lib, .{});
    }
    if (native.macos) {
        mod.linkFramework("Cocoa", .{});
        mod.linkFramework("WebKit", .{});
        mod.linkFramework("Foundation", .{});
    }
    if (native.windows) {
        for ([_][]const u8{ "user32", "kernel32", "ole32", "oleaut32", "shlwapi", "dwmapi", "advapi32", "gdi32", "shell32", "comdlg32" }) |lib|
            mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    }
}

pub const WasmModules = struct {
    core: *std.Build.Module,
    rpc: *std.Build.Module,
    tauri: *std.Build.Module,
    wasm: *std.Build.Module,

    pub fn create(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.Optimize,
        strip: ?bool,
        unwind_tables: ?std.builtin.UnwindTables,
    ) WasmModules {
        const agora_core_mod = b.dependency("agora", .{ .target = target, .optimize = optimize }).module("agora_core");
        // Zig 0.17.1 crashes with SIGSEGV when a submodule explicitly passes `-fno-strip`
        // (`strip = false`) inside a `wasm32-freestanding` `-Osmall` compilation.
        if (agora_core_mod.strip == false) agora_core_mod.strip = null;
        const Ctx = struct {
            b: *std.Build,
            target: std.Build.ResolvedTarget,
            optimize: std.builtin.Optimize,
            strip: ?bool,
            unwind_tables: ?std.builtin.UnwindTables,
            fn mod(self: @This(), root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {
                return self.b.createModule(.{
                    .root_source_file = self.b.path(root),
                    .target = self.target,
                    .optimize = self.optimize,
                    .strip = self.strip,
                    .unwind_tables = self.unwind_tables,
                    .link_libc = false,
                    .imports = imports,
                });
            }
        };
        const ctx: Ctx = .{ .b = b, .target = target, .optimize = optimize, .strip = strip, .unwind_tables = unwind_tables };
        const cast_import: std.Build.Module.Import = .{ .name = "zts_safe_cast", .module = ctx.mod("src/core/safe_cast.zig", &.{}) };
        const escape_import: std.Build.Module.Import = .{ .name = "zts_escape", .module = ctx.mod("src/core/escape.zig", &.{}) };
        const foundation = ctx.mod("src/core/foundation.zig", &.{ cast_import, escape_import, .{ .name = "agora_core", .module = agora_core_mod } });
        const web = ctx.mod("src/core/web.zig", &.{.{ .name = "zts_foundation", .module = foundation }});
        const rpc = ctx.mod("src/rpc/mod.zig", &.{ cast_import, escape_import, .{ .name = "zts_foundation", .module = foundation } });
        const core = ctx.mod("src/core/mod.zig", &.{ .{ .name = "zts_foundation", .module = foundation }, .{ .name = "zts_web", .module = web } });
        const tauri = ctx.mod("src/tauri/mod.zig", &.{ .{ .name = "zts_foundation", .module = foundation }, .{ .name = "zts_web", .module = web }, .{ .name = "zts_core", .module = core }, .{ .name = "zts_rpc", .module = rpc } });
        const wasm = ctx.mod("src/wasm/mod.zig", &.{ cast_import, escape_import, .{ .name = "zts_foundation", .module = foundation }, .{ .name = "zts_core", .module = core }, .{ .name = "zts_rpc", .module = rpc }, .{ .name = "zts_tauri", .module = tauri } });
        return .{ .core = core, .rpc = rpc, .tauri = tauri, .wasm = wasm };
    }
};
