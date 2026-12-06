//! Isolated child probe for `boundary-check-server-128k` (`M6-31`, Issue #88).
//!
//! Runs `cli.check_server.Server.start` against `fake_zig_server` (which emits a 128 KiB
//! `file_system_inputs` message). Running in a child process isolates the `std.Io.Reader.rebase`
//! assertion panic on pre-fix `check_server.zig` (`in_buf: [64 * 1024]u8`) so the rest of
//! `tests/perf/` still executes and reports telemetry cleanly.

const std = @import("std");
const cli = @import("zts_cli");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 3) return 2;

    const dir_path = argv[1];
    const fake_zig_path = argv[2];

    const srv = cli.check_server.Server.start(gpa, io, arena, dir_path, fake_zig_path) catch return 1;
    defer srv.close();

    const ok = srv.update() catch return 1;
    return if (ok) 0 else 1;
}
