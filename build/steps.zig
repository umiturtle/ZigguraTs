//! Guardrail test steps (`oom-test`, `adversarial-test`, `stress-test`) extracted from `build.zig` (`M6-46`, Issue #106).

const std = @import("std");

pub const GuardrailArgs = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    test_root_mod: *std.Build.Module,
    core_mod: *std.Build.Module,
    rpc_mod: *std.Build.Module,
    bridge_mod: *std.Build.Module,
    test_webview_mod: *std.Build.Module,
    tauri_mod: *std.Build.Module,
    bundler_mod: *std.Build.Module,
    test_step: *std.Build.Step,
    strip: ?bool,
    unwind_tables: ?std.builtin.UnwindTables,
};

pub fn addGuardrailSteps(b: *std.Build, args: GuardrailArgs) void {
    const oom_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/oom_alloc_test.zig"),
        .target = args.target,
        .optimize = args.optimize,
        .link_libc = false,
        .strip = args.strip,
        .unwind_tables = args.unwind_tables,
        .imports = &.{
            .{ .name = "zts_core", .module = args.core_mod },
            .{ .name = "zts_rpc", .module = args.rpc_mod },
            .{ .name = "zts_tauri", .module = args.tauri_mod },
            .{ .name = "zts_bundler", .module = args.bundler_mod },
        },
    }) });
    const run_oom = b.addRunArtifact(oom_tests);
    args.test_step.dependOn(&run_oom.step);
    b.step("oom-test", "Run checkAllAllocationFailures OOM suite").dependOn(&run_oom.step);

    const guardrails_strict = b.option(bool, "guardrails-strict", "Fail on known-debt probes tracked in open issues (#96)") orelse false;
    const probe_exe = b.addExecutable(.{
        .name = "zts_adversarial_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/security/adversarial/panic_probe.zig"),
            .target = args.target,
            .optimize = args.optimize,
            .link_libc = false,
            .strip = args.strip,
            .unwind_tables = args.unwind_tables,
            .imports = &.{ .{ .name = "zts_core", .module = args.core_mod }, .{ .name = "zts_tauri", .module = args.tauri_mod } },
        }),
    });
    const guardrails_opts = b.addOptions();
    guardrails_opts.addOption(bool, "strict", guardrails_strict);
    guardrails_opts.addOptionPath("probe_bin", probe_exe.getEmittedBin());
    const stress_opts = b.addOptions();
    stress_opts.addOption(bool, "strict", guardrails_strict);
    stress_opts.addOption([]const u8, "probe_bin", "");

    const adv_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/security/adversarial/root.zig"),
        .target = args.target,
        .optimize = args.optimize,
        .link_libc = false,
        .strip = args.strip,
        .unwind_tables = args.unwind_tables,
        .imports = &.{
            .{ .name = "z_ts", .module = args.test_root_mod },
            .{ .name = "zts_core", .module = args.core_mod },
            .{ .name = "zts_rpc", .module = args.rpc_mod },
            .{ .name = "zts_bridge", .module = args.bridge_mod },
            .{ .name = "zts_webview", .module = args.test_webview_mod },
            .{ .name = "zts_tauri", .module = args.tauri_mod },
            .{ .name = "guardrails_options", .module = guardrails_opts.createModule() },
        },
    }) });
    const run_adv = b.addRunArtifact(adv_tests);
    run_adv.has_side_effects = true;
    b.step("adversarial-test", "Run M6-32 adversarial security & parser DoS suite").dependOn(&run_adv.step);

    const stress_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/stress/root.zig"),
        .target = args.target,
        .optimize = args.optimize,
        .link_libc = false,
        .strip = args.strip,
        .unwind_tables = args.unwind_tables,
        .imports = &.{
            .{ .name = "z_ts", .module = args.test_root_mod },
            .{ .name = "zts_core", .module = args.core_mod },
            .{ .name = "zts_rpc", .module = args.rpc_mod },
            .{ .name = "zts_bridge", .module = args.bridge_mod },
            .{ .name = "zts_webview", .module = args.test_webview_mod },
            .{ .name = "zts_tauri", .module = args.tauri_mod },
            .{ .name = "guardrails_options", .module = stress_opts.createModule() },
        },
    }) });
    const run_stress = b.addRunArtifact(stress_tests);
    run_stress.has_side_effects = true;
    b.step("stress-test", "Run M6-32 concurrency, teardown & durability stress suite").dependOn(&run_stress.step);
}
