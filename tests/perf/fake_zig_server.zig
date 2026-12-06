//! Cross-platform fake `zig` compiler server for testing `cli/check_server.zig`
//! with a 128 KiB `--listen=-` protocol payload (`M6-31`).

const std = @import("std");
const builtin = @import("builtin");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try init.minimal.args.toSlice(arena);

    // Phase 1: `zig build check --verbose --summary none`
    if (argv.len >= 3 and std.mem.eql(u8, argv[1], "build") and std.mem.eql(u8, argv[2], "check")) {
        var err_buf: [2048]u8 = undefined;
        var err_w = std.Io.File.stderr().writerStreaming(io, &err_buf);
        try err_w.interface.print(
            "check: {s} build-exe -fno-emit-bin --listen=- --zig-lib-dir /tmp --name perf_stub\n",
            .{argv[0]},
        );
        try err_w.interface.flush();
        return;
    }

    // Phase 2: `zig build-exe ... --listen=- ...`
    var in_buf: [4096]u8 = undefined;
    var out_buf: [8192]u8 = undefined;
    var stdin_r = std.Io.File.stdin().readerStreaming(io, &in_buf);
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);

    try sendMessage(&stdout_w.interface, .zig_version, builtin.zig_version_string);
    try stdout_w.interface.flush();

    const big_payload = try gpa.alloc(u8, 128 * 1024);
    defer gpa.free(big_payload);
    @memset(big_payload, 'a');
    big_payload[0] = 1;
    big_payload[big_payload.len - 1] = 0;

    const empty_bundle = std.mem.zeroes(std.zig.Server.Message.ErrorBundle);

    while (true) {
        const hdr = stdin_r.interface.takeStruct(std.zig.Client.Message.Header, .little) catch break;
        if (hdr.bytes_len > 0) {
            stdin_r.interface.discardAll(hdr.bytes_len) catch break;
        }
        switch (hdr.tag) {
            .exit => break,
            .update => {
                // Emit a 128 KiB `file_system_inputs` message before `error_bundle`.
                try sendMessage(&stdout_w.interface, .file_system_inputs, big_payload);
                try sendMessage(&stdout_w.interface, .error_bundle, std.mem.asBytes(&empty_bundle));
                try stdout_w.interface.flush();
            },
            else => {},
        }
    }
}

fn sendMessage(w: *std.Io.Writer, tag: std.zig.Server.Message.Tag, body: []const u8) !void {
    const hdr: std.zig.Server.Message.Header = .{
        .tag = tag,
        .bytes_len = @intCast(body.len),
    };
    try w.writeAll(std.mem.asBytes(&hdr));
    if (body.len > 0) try w.writeAll(body);
}
