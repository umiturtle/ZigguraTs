//! `M5-17` — a persistent Zig compiler server for `zts dev`.
//!
//! A fresh `zig build-exe` costs ~370 ms even with `-fno-emit-bin`: process startup plus semantic
//! analysis of `std` and the module graph. Zig 0.17's self-hosted backend can instead re-analyse
//! only the changed files in **a few milliseconds**, but only while the compiler process stays
//! alive. `--watch` (the build runner's own watcher) panics on this toolchain, so we drive the
//! compiler's `--listen=-` protocol ourselves: one long-lived `zig build-exe` child, one
//! `update` message per Zig edit, read back the error bundle.
//!
//! Everything here is best-effort. Any failure (verbose capture, argv parse, spawn, handshake,
//! protocol) returns an error and `runDev` falls back to `zig build check` for that edit and the
//! rest of the session. A slow correct build is always preferable to a fast wrong one.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Tokens that must be present in the captured compiler argv before we trust the split. Paths
/// containing spaces would break a naive whitespace tokenise; the required `-M…=` values are
/// checked for existence by the caller, so a broken split is detected rather than misused.
const required_tokens = [_][]const u8{
    "build-exe",
    "-fno-emit-bin",
    "--listen=-",
    "--zig-lib-dir",
    "--name",
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    child: std.process.Child,
    in_buf: [64 * 1024]u8 = undefined,
    out_buf: [4096]u8 = undefined,
    reader: std.Io.File.Reader = undefined,
    writer: std.Io.File.Writer = undefined,
    client: std.zig.Client = undefined,
    closed: bool = false,

    /// Captures the `check` step's compiler command line, spawns it as a server and verifies the
    /// protocol handshake. The third parameter is ignored (retained for caller compatibility) and
    /// a local arena owns the argv strings until `spawn` returns.
    pub fn start(gpa: Allocator, io: Io, _: Allocator, dir: []const u8, zig_path: []const u8) !*Server {
        const captured = try std.process.run(gpa, io, .{
            .argv = &.{ zig_path, "build", "check", "--verbose", "--summary", "none" },
            .cwd = .{ .path = dir },
        });
        defer gpa.free(captured.stdout);
        defer gpa.free(captured.stderr);
        if (!captured.term.success()) return error.CaptureFailed;

        var tmp_arena = std.heap.ArenaAllocator.init(gpa);
        defer tmp_arena.deinit();
        const argv = try parseArgv(tmp_arena.allocator(), captured.stdout, captured.stderr);

        return startWithArgv(gpa, io, dir, argv);
    }

    fn startWithArgv(gpa: Allocator, io: Io, dir: []const u8, argv: []const []const u8) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .child = undefined,
        };
        self.child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = dir },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });

        // `reader`/`writer` hold pointers into `self.in_buf` / `self.out_buf`; `self` is heap
        // allocated and never moved, so those pointers stay valid. Initializing them before
        // `errdefer self.deinitFields()` guarantees `deinitFields` always sees valid streams.
        self.reader = self.child.stdout.?.readerStreaming(io, &self.in_buf);
        self.writer = self.child.stdin.?.writerStreaming(io, &self.out_buf);
        self.client = .{ .in = &self.reader.interface, .out = &self.writer.interface };
        errdefer self.deinitFields();

        const hello = try self.client.receiveMessage();
        if (hello.tag != .zig_version or hello.bytes_len > self.in_buf.len) {
            return error.BadHandshake;
        }
        const version = try self.client.in.take(hello.bytes_len);
        if (!isCompatibleZigVersion(version, builtin.zig_version_string)) {
            return error.BadHandshake;
        }
        // The first `update` does the full semantic analysis and registers the file inputs that
        // later updates diff against. Paying for it here (once, at startup) means the author's
        // first edit is already a millisecond-scale re-check instead of a ~1 s first compile.
        if (!try self.update()) return error.WarmupFailed;
        return self;
    }

    /// Sends one `update` and waits for the end-of-update `error_bundle`. Returns `false` when the
    /// bundle contains compile errors (which are rendered to stderr like a normal `zig build`).
    pub fn update(self: *Server) !bool {
        if (self.closed) return error.ServerClosed;
        try self.client.serveBodylessMessage(.update);
        return readUpdateResponse(self.gpa, self.io, &self.client, self.in_buf.len);
    }

    /// Sends `exit`, closes pipes, and reaps the child without freeing `self`.
    fn deinitFields(self: *Server) void {
        if (self.closed) return;
        self.closed = true;
        self.client.serveBodylessMessage(.exit) catch {};
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        _ = self.child.wait(self.io) catch {};
        if (self.child.stdout) |f| {
            f.close(self.io);
            self.child.stdout = null;
        }
    }

    /// Sends `exit`, reaps the child and frees the server. Safe to call after a protocol error.
    pub fn close(self: *Server) void {
        const gpa = self.gpa;
        self.deinitFields();
        gpa.destroy(self);
    }
};

const max_error_bundle_bytes: usize = 64 * 1024 * 1024;

fn readUpdateResponse(gpa: Allocator, io: Io, client: *std.zig.Client, max_buffered: usize) !bool {
    while (true) {
        const header = try client.receiveMessage();
        switch (header.tag) {
            .error_bundle => {
                if (header.bytes_len > max_error_bundle_bytes) return error.MessageTooLarge;
                var dyn: ?[]u8 = null;
                defer if (dyn) |buf| gpa.free(buf);
                const body: []const u8 = if (header.bytes_len <= max_buffered)
                    try client.in.take(header.bytes_len)
                else blk: {
                    const buf = try gpa.alloc(u8, header.bytes_len);
                    dyn = buf;
                    try client.in.readSliceAll(buf);
                    break :blk buf;
                };
                var bundle = try std.zig.Server.allocErrorBundle(gpa, body);
                defer bundle.deinit(gpa);
                const failed = bundle.errorMessageCount() > 0;
                if (failed) bundle.renderToStderr(io, .{}, .auto) catch {};
                return !failed;
            },
            // `file_system_inputs`, `emit_digest`, `config`, … can exceed `in_buf.len`
            // (e.g. >64 KiB `file_system_inputs`); discard directly from the stream.
            else => {
                try client.in.discardAll(header.bytes_len);
            },
        }
    }
}

/// Returns `true` when `reported` shares the `major.minor.` prefix of `expected` (so e.g. a
/// `0.17.1` compiler handshake succeeds with a `0.17.0`-built `zts`), while rejecting different
/// minor releases (`0.18.0`), prefix collisions (`0.170.0`), and malformed strings (`0.17.`).
pub fn isCompatibleZigVersion(reported: []const u8, expected: []const u8) bool {
    const dot1 = std.mem.indexOfScalar(u8, expected, '.') orelse return std.mem.eql(u8, reported, expected);
    if (dot1 == 0 or dot1 + 1 >= expected.len) return std.mem.eql(u8, reported, expected);
    const dot2_rel = std.mem.indexOfScalar(u8, expected[dot1 + 1 ..], '.') orelse
        return std.mem.eql(u8, reported, expected);
    if (dot2_rel == 0) return std.mem.eql(u8, reported, expected);
    const prefix = expected[0 .. dot1 + 1 + dot2_rel + 1];
    return std.mem.startsWith(u8, reported, prefix) and
        reported.len > prefix.len and
        std.ascii.isDigit(reported[prefix.len]);
}

/// Extracts the `zig build-exe … -fno-emit-bin … --listen=-` command from `--verbose` output and
/// adds the flags the incremental self-hosted backend needs. Verbose output goes to stderr in
/// Zig 0.17, but both streams are searched so a future version that moves it to stdout still works.
///
/// Module paths are deliberately NOT checked for existence here: Zig's generated files can live in
/// the global cache or be rewritten by a cached step, so a stat against the project dir produces
/// false negatives (it did on GitHub Actions). A bogus argv is caught instead by the handshake
/// and the warm `update`, which fail and trigger the ordinary `zig build check` fallback.
pub fn parseArgv(arena: Allocator, stdout: []const u8, stderr: []const u8) ![]const []const u8 {
    const line = findLine(stdout) orelse findLine(stderr) orelse return error.NoVerboseLine;
    const colon = std.mem.indexOf(u8, line, ": ") orelse return error.NoVerbosePrefix;
    const command = std.mem.trimStart(u8, line[colon + 2 ..], " \t");

    var tokens: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, command, " \t\r\n");
    while (it.next()) |tok| try tokens.append(arena, try arena.dupe(u8, tok));

    if (tokens.items.len < 8) return error.TooFewArgvTokens;
    if (!std.mem.eql(u8, tokens.items[1], "build-exe")) return error.NotBuildExe;
    for (required_tokens) |want| {
        var found = false;
        for (tokens.items) |tok| {
            if (std.mem.eql(u8, tok, want)) found = true;
        }
        if (!found) return error.MissingArgvToken;
    }
    // `-fno-llvm` (the Debug default) plus `-fincremental` is the combination that keeps the
    // analysed module graph in memory and re-checks only changed files on the next `update`.
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try out.append(arena, tokens.items[0]);
    try out.append(arena, tokens.items[1]);
    try out.append(arena, "-fno-llvm");
    try out.append(arena, "-fincremental");
    for (tokens.items[2..]) |tok| try out.append(arena, tok);
    return out.items;
}

fn findLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "build-exe") == null) continue;
        if (std.mem.indexOf(u8, line, "-fno-emit-bin") == null) continue;
        if (std.mem.indexOf(u8, line, "--listen=-") == null) continue;
        return line;
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

const SliceChunkReader = struct {
    data: []const u8,
    pos: usize = 0,
    buf: [4096]u8 = undefined,
    reader: std.Io.Reader = undefined,

    fn start(self: *SliceChunkReader) *std.Io.Reader {
        self.reader = .{
            .vtable = &.{ .stream = stream },
            .buffer = &self.buf,
            .seek = 0,
            .end = 0,
        };
        return &self.reader;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *SliceChunkReader = @alignCast(@fieldParentPtr("reader", r));
        if (self.pos >= self.data.len) return error.EndOfStream;
        const avail = self.data[self.pos..];
        const slice = limit.sliceConst(avail);
        const n = try w.write(slice);
        self.pos += n;
        return n;
    }
};

fn appendProtocolMessage(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), tag: std.zig.Server.Message.Tag, body: []const u8) !void {
    const hdr: std.zig.Server.Message.Header = .{
        .tag = tag,
        .bytes_len = @intCast(body.len),
    };
    try out.appendSlice(alloc, std.mem.asBytes(&hdr));
    try out.appendSlice(alloc, body);
}

test "parseArgv extracts the check command and adds incremental flags" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Use the real repository sources as the module paths so the existence check passes.
    const verbose = try std.fmt.allocPrint(arena, "info(verbose): /usr/local/bin/zig build-exe -Odebug --dep embedded_frontend " ++
        "-Mroot=src/cli/main.zig -fno-emit-bin --cache-dir .zig-cache " ++
        "--global-cache-dir /home/user/.cache/zig --name app_check " ++
        "--zig-lib-dir /tmp/zig/lib/ --listen=-\n", .{});
    const argv = try parseArgv(arena, "", verbose);
    try testing.expectEqualStrings("build-exe", argv[1]);
    try testing.expectEqualStrings("-fno-llvm", argv[2]);
    try testing.expectEqualStrings("-fincremental", argv[3]);
    try testing.expectEqualStrings("--listen=-", argv[argv.len - 1]);
    var has_no_emit = false;
    var has_root = false;
    for (argv) |tok| {
        if (std.mem.eql(u8, tok, "-fno-emit-bin")) has_no_emit = true;
        if (std.mem.eql(u8, tok, "-Mroot=src/cli/main.zig")) has_root = true;
    }
    try testing.expect(has_no_emit);
    try testing.expect(has_root);
}

test "parseArgv rejects output without a compiler command" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.NoVerboseLine, parseArgv(arena_state.allocator(), "", "OK build-tools embed files=1\n"));
}

test "isCompatibleZigVersion matches major.minor prefix across patch versions" {
    try testing.expect(isCompatibleZigVersion("0.17.0", "0.17.0"));
    try testing.expect(isCompatibleZigVersion("0.17.1", "0.17.0"));
    try testing.expect(isCompatibleZigVersion("0.17.2-dev.42+abc", "0.17.0"));
    try testing.expect(isCompatibleZigVersion("0.17.0", "0.17.1"));

    try testing.expect(!isCompatibleZigVersion("0.18.0", "0.17.0"));
    try testing.expect(!isCompatibleZigVersion("1.17.0", "0.17.0"));
    try testing.expect(!isCompatibleZigVersion("0.170.0", "0.17.0"));
    try testing.expect(!isCompatibleZigVersion("0.17.", "0.17.0"));
    try testing.expect(!isCompatibleZigVersion("0.17", "0.17.0"));
    try testing.expect(!isCompatibleZigVersion("", "0.17.0"));
}

test "Server.startWithArgv cleans up child and memory without double-free on handshake failure" {
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd.exe", "/c", "exit", "0" }
    else
        &.{ "/bin/sh", "-c", "exit 0" };

    const res = Server.startWithArgv(testing.allocator, testing.io, ".", argv);
    try testing.expect(std.meta.isError(res));
}

test "readUpdateResponse discards 128 KiB ignored payload before error_bundle using 4 KiB buffer" {
    const gpa = testing.allocator;
    var stream_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer stream_bytes.deinit(gpa);

    const big_inputs = try gpa.alloc(u8, 128 * 1024);
    defer gpa.free(big_inputs);
    @memset(big_inputs, 'x');
    try appendProtocolMessage(gpa, &stream_bytes, .file_system_inputs, big_inputs);

    const empty_bundle = std.mem.zeroes(std.zig.Server.Message.ErrorBundle);
    try appendProtocolMessage(gpa, &stream_bytes, .error_bundle, std.mem.asBytes(&empty_bundle));

    var chunk_reader: SliceChunkReader = .{ .data = stream_bytes.items };
    var client: std.zig.Client = .{ .in = chunk_reader.start(), .out = undefined };
    const ok = try readUpdateResponse(gpa, testing.io, &client, chunk_reader.buf.len);
    try testing.expect(ok);
}

test "readUpdateResponse dynamically reads >64 KiB error_bundle using 4 KiB buffer with 0 leaks" {
    const gpa = testing.allocator;
    var stream_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer stream_bytes.deinit(gpa);

    const extra = [_]u32{ 0, 0, 0 };
    const str_len: usize = 70 * 1024;
    const bundle_hdr: std.zig.Server.Message.ErrorBundle = .{
        .extra_len = extra.len,
        .string_bytes_len = str_len,
    };
    const body = try gpa.alloc(u8, @sizeOf(std.zig.Server.Message.ErrorBundle) + extra.len * @sizeOf(u32) + str_len);
    defer gpa.free(body);
    @memset(body, 0);
    @memcpy(body[0..@sizeOf(std.zig.Server.Message.ErrorBundle)], std.mem.asBytes(&bundle_hdr));
    @memcpy(body[@sizeOf(std.zig.Server.Message.ErrorBundle)..][0 .. extra.len * @sizeOf(u32)], std.mem.sliceAsBytes(&extra));

    try appendProtocolMessage(gpa, &stream_bytes, .error_bundle, body);

    var chunk_reader: SliceChunkReader = .{ .data = stream_bytes.items };
    var client: std.zig.Client = .{ .in = chunk_reader.start(), .out = undefined };
    const ok = try readUpdateResponse(gpa, testing.io, &client, chunk_reader.buf.len);
    try testing.expect(ok);

    // Also reject oversized error bundles before allocating.
    var huge_hdr_bytes: [@sizeOf(std.zig.Server.Message.Header)]u8 = undefined;
    const huge_hdr: std.zig.Server.Message.Header = .{
        .tag = .error_bundle,
        .bytes_len = @intCast(max_error_bundle_bytes + 1),
    };
    @memcpy(&huge_hdr_bytes, std.mem.asBytes(&huge_hdr));
    var huge_reader: SliceChunkReader = .{ .data = &huge_hdr_bytes };
    var huge_client: std.zig.Client = .{ .in = huge_reader.start(), .out = undefined };
    try testing.expectError(error.MessageTooLarge, readUpdateResponse(gpa, testing.io, &huge_client, huge_reader.buf.len));
}
