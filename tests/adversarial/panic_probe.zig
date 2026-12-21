//! Isolated child probe for adversarial panic / numeric-bound tests (`M6-32`, Issue #89).
//!
//! Spawns in a child process so safety panics on known-debt cases (Issue #96) do not abort
//! the parent test runner and can be reported as `[KNOWN_DEBT #96]` (or failed under
//! `-Dguardrails-strict=true`).

const std = @import("std");
const zts_core = @import("zts_core");
const zts_tauri = @import("zts_tauri");

const RpcCtx = @typeInfo(@FieldType(zts_tauri.AuthorizedCall, "ctx")).pointer.child;

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) return error.InvalidArguments;

    const mode = argv[1];
    if (std.mem.eql(u8, mode, "positioner-1e20")) {
        var rpc_ctx = RpcCtx.init(init.io, arena);
        var state = try zts_tauri.plugins.PluginState.init(arena, init.io, .{});
        defer state.deinit();
        const pt = zts_tauri.plugins.PositionerCommands.move_window(&rpc_ctx, &state, .{
            .position = .center,
            .monitor_x = 0,
            .monitor_y = 0,
            .monitor_width = 1920,
            .monitor_height = 1080,
            .window_width = 1e20,
            .window_height = 600,
        });
        std.mem.doNotOptimizeAway(pt);
        try std.Io.File.stdout().writeStreamingAll(init.io, "OK:positioner-1e20\n");
        return;
    }

    if (std.mem.eql(u8, mode, "http-range-68b")) {
        const r: zts_core.http_range.ByteRange = .{
            .start = 10_000_000_000_000_000_000,
            .end_inclusive = 18_446_744_073_709_551_614,
        };
        var buf: [64]u8 = undefined;
        const header = r.formatContentRange(&buf, 18_446_744_073_709_551_615);
        std.mem.doNotOptimizeAway(header);
        try std.Io.File.stdout().writeStreamingAll(init.io, "OK:http-range-68b\n");
        return;
    }

    return error.UnknownProbe;
}
