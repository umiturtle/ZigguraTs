//! P1 #12 — runtime updates of the `asset://` scope (`src/tauri/asset_scope.zig`).
//!
//! `ProtocolConfig.asset_allow_globs` is a build-time, immutable slice. Real apps need to grant a
//! path *after* the user picked it in a file dialog (Tauri's `persisted-scope` idea). `AssetScope`
//! is the mutable, mutex-guarded companion: globs added at runtime are checked by
//! `ProtocolRouter.handleFilesystemAsset()` and optionally persisted as a JSON array under
//! `$APPDATA`, so the grant survives a restart.
//!
//! Pure Zig, `link_libc = false`, portable across POSIX and Windows. The same object can be
//! shared between the protocol router and `FsState.withAssetScope()`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const glob = foundation.glob;

/// Errors raised while adding, removing or persisting a grant.
pub const AssetScopeError = Allocator.Error || error{
    /// The `persist_path` could not be written or opened.
    PersistFailed,
    /// The persisted grants file exists but contains invalid or non-array JSON.
    CorruptPersistFile,
    /// A glob was empty or longer than the 512-byte cap.
    InvalidGlob,
};

/// Maximum length of a single glob pattern.
pub const max_glob_len = 512;

var next_tmp_seq: std.atomic.Value(u64) = .init(0);

fn serializeGlobsFilteredAlloc(
    allocator: Allocator,
    globs: []const []u8,
    skip_idx: ?usize,
    extra: ?[]const u8,
) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    w.writeByte('[') catch return error.OutOfMemory;
    var first = true;
    for (globs, 0..) |g, i| {
        if (skip_idx != null and skip_idx.? == i) continue;
        if (!first) w.writeByte(',') catch return error.OutOfMemory;
        first = false;
        std.json.Stringify.encodeJsonString(g, .{}, w) catch return error.OutOfMemory;
    }
    if (extra) |pat| {
        if (!first) w.writeByte(',') catch return error.OutOfMemory;
        std.json.Stringify.encodeJsonString(pat, .{}, w) catch return error.OutOfMemory;
    }
    w.writeAll("]\n") catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// Serializes `globs` as a compact JSON string array ending in `\n` using a single buffer.
pub fn serializeGlobsAlloc(allocator: Allocator, globs: []const []const u8) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    w.writeByte('[') catch return error.OutOfMemory;
    for (globs, 0..) |g, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        std.json.Stringify.encodeJsonString(g, .{}, w) catch return error.OutOfMemory;
    }
    w.writeAll("]\n") catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// Mutable, mutex-guarded runtime grants for `asset://` requests.
pub const AssetScope = struct {
    /// Allocator owning the glob strings.
    allocator: Allocator,
    /// IO reactor used for mutexes and the persist file.
    io: Io,
    /// Serializes disk persistence (read/write). Always acquire before `mu`.
    persist_mu: Io.Mutex = .init,
    /// Guards `globs` across threads. Never acquire `persist_mu` while holding `mu`.
    mu: Io.Mutex = .init,
    /// Owned glob strings, in insertion order (deterministic).
    globs: std.ArrayList([]u8) = .empty,
    /// Optional JSON file that mirrors `globs`. `null` = in-memory only.
    persist_path: ?[]const u8 = null,

    /// Creates a registry, optionally restoring saved grants.
    pub fn init(
        allocator: Allocator,
        io: Io,
        initial: []const []const u8,
        persist_path: ?[]const u8,
    ) AssetScopeError!AssetScope {
        var self: AssetScope = .{ .allocator = allocator, .io = io, .persist_path = persist_path };
        errdefer self.deinit();
        for (initial) |g| try self.appendOwned(g);
        if (persist_path != null) {
            try self.restore();
        }
        return self;
    }

    /// Frees every owned glob string.
    pub fn deinit(self: *AssetScope) void {
        for (self.globs.items) |g| self.allocator.free(g);
        self.globs.deinit(self.allocator);
    }

    fn appendOwned(self: *AssetScope, pattern: []const u8) AssetScopeError!void {
        if (pattern.len == 0 or pattern.len > max_glob_len) return error.InvalidGlob;
        const copy = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(copy);
        try self.globs.append(self.allocator, copy);
    }

    /// Adds a grant. Returns `false` when it was already present (no duplicate, no disk write).
    pub fn add(self: *AssetScope, pattern: []const u8) AssetScopeError!bool {
        if (pattern.len == 0 or pattern.len > max_glob_len) return error.InvalidGlob;
        const persist_path = self.persist_path orelse {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (self.globs.items) |g| {
                if (std.mem.eql(u8, g, pattern)) return false;
            }
            try self.appendOwned(pattern);
            return true;
        };

        self.persist_mu.lockUncancelable(self.io);
        defer self.persist_mu.unlock(self.io);

        const copy = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(copy);

        const json_bytes: []u8 = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (self.globs.items) |g| {
                if (std.mem.eql(u8, g, pattern)) {
                    self.allocator.free(copy);
                    return false;
                }
            }
            try self.globs.ensureUnusedCapacity(self.allocator, 1);
            break :blk try serializeGlobsFilteredAlloc(self.allocator, self.globs.items, null, pattern);
        };
        defer self.allocator.free(json_bytes);

        try self.writeAtomic(persist_path, json_bytes);

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.globs.appendAssumeCapacity(copy);
        return true;
    }

    /// Removes a grant. Returns `false` when it was not present.
    pub fn remove(self: *AssetScope, pattern: []const u8) AssetScopeError!bool {
        const persist_path = self.persist_path orelse {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (self.globs.items, 0..) |g, i| {
                if (std.mem.eql(u8, g, pattern)) {
                    const owned = self.globs.orderedRemove(i);
                    self.allocator.free(owned);
                    return true;
                }
            }
            return false;
        };

        self.persist_mu.lockUncancelable(self.io);
        defer self.persist_mu.unlock(self.io);

        var found_idx: usize = 0;
        const json_bytes: []u8 = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            var found = false;
            for (self.globs.items, 0..) |g, i| {
                if (std.mem.eql(u8, g, pattern)) {
                    found_idx = i;
                    found = true;
                    break;
                }
            }
            if (!found) return false;
            break :blk try serializeGlobsFilteredAlloc(self.allocator, self.globs.items, found_idx, null);
        };
        defer self.allocator.free(json_bytes);

        try self.writeAtomic(persist_path, json_bytes);

        self.mu.lockUncancelable(self.io);
        const removed = self.globs.orderedRemove(found_idx);
        self.mu.unlock(self.io);
        self.allocator.free(removed);
        return true;
    }

    /// Drops every runtime grant.
    pub fn clear(self: *AssetScope) AssetScopeError!void {
        var old: std.ArrayList([]u8) = .empty;
        if (self.persist_path) |persist_path| {
            self.persist_mu.lockUncancelable(self.io);
            defer self.persist_mu.unlock(self.io);
            try self.writeAtomic(persist_path, "[]\n");
            self.mu.lockUncancelable(self.io);
            old = self.globs;
            self.globs = .empty;
            self.mu.unlock(self.io);
        } else {
            self.mu.lockUncancelable(self.io);
            old = self.globs;
            self.globs = .empty;
            self.mu.unlock(self.io);
        }
        for (old.items) |g| self.allocator.free(g);
        old.deinit(self.allocator);
    }

    /// Whether any glob admits `path`. Called on every `asset://` request.
    pub fn allows(self: *AssetScope, path: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.globs.items) |g| {
            if (glob.match(g, path)) return true;
        }
        return false;
    }

    /// Snapshot of the current grants, deep-copied into `allocator` so concurrent mutations stay safe.
    pub fn list(self: *AssetScope, allocator: Allocator) Allocator.Error![]const []const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const out = try allocator.alloc([]const u8, self.globs.items.len);
        var initialized: usize = 0;
        errdefer {
            for (out[0..initialized]) |s| allocator.free(s);
            allocator.free(out);
        }
        for (self.globs.items, out) |g, *slot| {
            slot.* = try allocator.dupe(u8, g);
            initialized += 1;
        }
        return out;
    }

    /// Frees a slice returned by [`list`] when allocated from a non-arena allocator.
    pub fn freeList(allocator: Allocator, items: []const []const u8) void {
        for (items) |item| allocator.free(item);
        allocator.free(items);
    }

    fn writeAtomic(self: *AssetScope, path: []const u8, bytes: []const u8) AssetScopeError!void {
        var temp_path: ?[]u8 = null;
        var file: Io.File = undefined;
        var attempt: usize = 0;
        while (attempt < 64) : (attempt += 1) {
            const seq = next_tmp_seq.fetchAdd(1, .monotonic);
            const candidate = try std.fmt.allocPrint(self.allocator, "{s}.tmp.{d}", .{ path, seq });
            if (Io.Dir.cwd().createFile(self.io, candidate, .{ .exclusive = true })) |created| {
                temp_path = candidate;
                file = created;
                break;
            } else |err| {
                self.allocator.free(candidate);
                if (err == error.PathAlreadyExists) continue;
                return error.PersistFailed;
            }
        }
        const tmp = temp_path orelse return error.PersistFailed;
        defer self.allocator.free(tmp);

        var temp_unlinked = false;
        errdefer if (!temp_unlinked) {
            Io.Dir.cwd().deleteFile(self.io, tmp) catch {};
        };
        {
            var file_closed = false;
            errdefer if (!file_closed) file.close(self.io);
            file.writeStreamingAll(self.io, bytes) catch return error.PersistFailed;
            file.sync(self.io) catch return error.PersistFailed;
            file.close(self.io);
            file_closed = true;
        }
        renamePath(self.io, tmp, path) catch return error.PersistFailed;
        temp_unlinked = true;
        syncParentDir(self.io, path);
    }

    /// Loads saved grants from `persist_path`. Missing files return cleanly; corrupt JSON fails
    /// with `error.CorruptPersistFile`.
    pub fn restore(self: *AssetScope) AssetScopeError!void {
        const path = self.persist_path orelse return;
        self.persist_mu.lockUncancelable(self.io);
        defer self.persist_mu.unlock(self.io);

        const bytes = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PersistFailed,
        };
        defer self.allocator.free(bytes);
        // `Value` parsing allocates string buffers. Keep them in a scratch arena so a restored
        // grant list never leaks, while the owned glob copies live in `self.allocator`.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptPersistFile,
        };
        if (parsed != .array) return error.CorruptPersistFile;

        for (parsed.array.items) |item| {
            if (item != .string) return error.CorruptPersistFile;
            const s = item.string;
            if (s.len == 0 or s.len > max_glob_len) return error.CorruptPersistFile;
        }

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (parsed.array.items) |item| {
            const s = item.string;
            var duplicate = false;
            for (self.globs.items) |g| {
                if (std.mem.eql(u8, g, s)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) try self.appendOwned(s);
        }
    }
};

fn renamePath(io: Io, from: []const u8, to: []const u8) Io.Dir.RenameError!void {
    if (std.fs.path.isAbsolute(from) and std.fs.path.isAbsolute(to)) {
        return Io.Dir.renameAbsolute(from, to, io);
    }
    return Io.Dir.cwd().rename(from, Io.Dir.cwd(), to, io);
}

fn syncParentDir(io: Io, path: []const u8) void {
    if (builtin.os.tag == .windows) return;
    const parent_path = std.fs.path.dirname(path) orelse ".";
    var parent_dir = Io.Dir.cwd().openDir(io, parent_path, .{ .iterate = true }) catch return;
    defer parent_dir.close(io);
    while (true) {
        switch (std.posix.errno(std.posix.system.fsync(parent_dir.handle))) {
            .INTR => continue,
            else => return,
        }
    }
}

test "P1 #12: runtime grants are checked, de-duplicated, removed and listed deterministically" {
    var scope = try AssetScope.init(testing.allocator, testing.io, &.{"allowed/**"}, null);
    defer scope.deinit();

    try testing.expect(scope.allows("allowed/pic.png"));
    try testing.expect(!scope.allows("private/secret.txt"));

    try testing.expect(try scope.add("private/**"));
    try testing.expect(!try scope.add("private/**")); // duplicate is a no-op
    try testing.expect(scope.allows("private/secret.txt"));
    const list = try scope.list(testing.allocator);
    defer AssetScope.freeList(testing.allocator, list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("allowed/**", list[0]);
    try testing.expectEqualStrings("private/**", list[1]);

    try testing.expect(try scope.remove("private/**"));
    try testing.expect(!try scope.remove("private/**"));
    try testing.expect(!scope.allows("private/secret.txt"));
    try testing.expectError(error.InvalidGlob, scope.add(""));
    var too_long: [513]u8 = undefined;
    @memset(&too_long, 'a');
    try testing.expectError(error.InvalidGlob, scope.add(&too_long));

    try scope.clear();
    try testing.expect(!scope.allows("allowed/pic.png"));
}

test "P1 #12: grants are persisted to JSON and restored on the next launch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = "asset-scope.json";
    // Use an absolute path inside the sandbox-visible temp dir.
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try tmp.dir.realPath(testing.io, &path_buf);
    const abs = path_buf[0..abs_len];
    const full = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ abs, rel });
    defer testing.allocator.free(full);

    {
        var scope = try AssetScope.init(testing.allocator, testing.io, &.{}, full);
        defer scope.deinit();
        try testing.expect(try scope.add("pictures/**"));
        try testing.expect(try scope.add("$APPDATA/**"));
        const saved = try tmp.dir.readFileAlloc(testing.io, rel, testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(saved);
        try testing.expect(std.mem.indexOf(u8, saved, "pictures/**") != null);
    }
    {
        var scope = try AssetScope.init(testing.allocator, testing.io, &.{}, full);
        defer scope.deinit();
        try testing.expect(scope.allows("pictures/cat.png"));
        try testing.expect(scope.allows("$APPDATA/config.json"));
        try testing.expect(!scope.allows("../../etc/passwd"));
    }
}

test "M6-35: missing persist file succeeds and corrupt JSON fails without modifying disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try tmp.dir.realPath(testing.io, &path_buf);
    const abs = path_buf[0..abs_len];

    const missing_path = try std.fmt.allocPrint(testing.allocator, "{s}/missing.json", .{abs});
    defer testing.allocator.free(missing_path);
    {
        var scope = try AssetScope.init(testing.allocator, testing.io, &.{"init/**"}, missing_path);
        defer scope.deinit();
        try testing.expect(scope.allows("init/ok.txt"));
        try testing.expectError(error.FileNotFound, tmp.dir.openFile(testing.io, "missing.json", .{}));
    }

    const corrupt_path = try std.fmt.allocPrint(testing.allocator, "{s}/corrupt.json", .{abs});
    defer testing.allocator.free(corrupt_path);
    for ([_][]const u8{ "{bad", "123", "{}", "[123]", "[null]", "[\"\"]", "[\"ok/**\",123]" }) |payload| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "corrupt.json", .data = payload });
        try testing.expectError(
            error.CorruptPersistFile,
            AssetScope.init(testing.allocator, testing.io, &.{"init/**"}, corrupt_path),
        );
        const on_disk = try tmp.dir.readFileAlloc(testing.io, "corrupt.json", testing.allocator, .limited(1024));
        defer testing.allocator.free(on_disk);
        try testing.expectEqualStrings(payload, on_disk);
    }
}

test "M6-35: special characters round-trip via serializeGlobsAlloc and restore" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try tmp.dir.realPath(testing.io, &path_buf);
    const full = try std.fmt.allocPrint(testing.allocator, "{s}/special.json", .{path_buf[0..abs_len]});
    defer testing.allocator.free(full);

    const patterns = [_][]const u8{
        "dir/with\"quote/**",
        "win\\slash\\file.png",
        "line1\nline2\r\ntab\t/*",
    };
    const encoded = try serializeGlobsAlloc(testing.allocator, &patterns);
    defer testing.allocator.free(encoded);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "special.json", .data = encoded });

    var scope = try AssetScope.init(testing.allocator, testing.io, &.{}, full);
    defer scope.deinit();
    const restored = try scope.list(testing.allocator);
    defer AssetScope.freeList(testing.allocator, restored);
    try testing.expectEqual(patterns.len, restored.len);
    for (patterns, restored) |expected, actual| {
        try testing.expectEqualStrings(expected, actual);
    }
}

test "M6-35: leftover .tmp.0 and colliding temp files do not block add" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try tmp.dir.realPath(testing.io, &path_buf);
    const full = try std.fmt.allocPrint(testing.allocator, "{s}/collide.json", .{path_buf[0..abs_len]});
    defer testing.allocator.free(full);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "collide.json.tmp.0", .data = "stale0" });
    const base_seq = next_tmp_seq.load(.monotonic);
    for (0..2) |offset| {
        const name = try std.fmt.allocPrint(testing.allocator, "collide.json.tmp.{d}", .{base_seq + offset});
        defer testing.allocator.free(name);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "stale" });
    }

    var scope = try AssetScope.init(testing.allocator, testing.io, &.{}, full);
    defer scope.deinit();
    try testing.expect(try scope.add("safe/**"));
    try testing.expect(scope.allows("safe/file.png"));

    const saved = try tmp.dir.readFileAlloc(testing.io, "collide.json", testing.allocator, .limited(1024));
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings("[\"safe/**\"]\n", saved);
}

test "M6-35: unwritable persist_path returns PersistFailed and preserves RAM == disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try tmp.dir.realPath(testing.io, &path_buf);
    const abs = path_buf[0..abs_len];

    // Missing parent directory fails cleanly and leaves in-memory grants untouched.
    {
        const bad_path = try std.fmt.allocPrint(testing.allocator, "{s}/missing_dir/scope.json", .{abs});
        defer testing.allocator.free(bad_path);
        var scope = try AssetScope.init(testing.allocator, testing.io, &.{"keep/**"}, bad_path);
        defer scope.deinit();

        try testing.expectError(error.PersistFailed, scope.add("new/**"));
        try testing.expect(!scope.allows("new/x"));
        try testing.expectError(error.PersistFailed, scope.remove("keep/**"));
        try testing.expect(scope.allows("keep/x"));
        try testing.expectError(error.PersistFailed, scope.clear());
        try testing.expect(scope.allows("keep/x"));
    }

    // Colliding temp space against an existing persisted file preserves RAM == disk across failures.
    const full = try std.fmt.allocPrint(testing.allocator, "{s}/rollback.json", .{abs});
    defer testing.allocator.free(full);
    var scope = try AssetScope.init(testing.allocator, testing.io, &.{}, full);
    defer scope.deinit();
    try testing.expect(try scope.add("first/**"));
    try testing.expect(try scope.add("second/**"));

    const blockNextBatch = struct {
        fn run(dir: Io.Dir, io: Io) !void {
            const start = next_tmp_seq.load(.monotonic);
            for (0..64) |offset| {
                const name = try std.fmt.allocPrint(testing.allocator, "rollback.json.tmp.{d}", .{start + offset});
                defer testing.allocator.free(name);
                try dir.writeFile(io, .{ .sub_path = name, .data = "" });
            }
        }
    }.run;

    try blockNextBatch(tmp.dir, testing.io);
    try testing.expectError(error.PersistFailed, scope.add("third/**"));
    try testing.expect(!scope.allows("third/a"));

    try blockNextBatch(tmp.dir, testing.io);
    try testing.expectError(error.PersistFailed, scope.remove("first/**"));
    try testing.expect(scope.allows("first/a"));

    try blockNextBatch(tmp.dir, testing.io);
    try testing.expectError(error.PersistFailed, scope.clear());

    const list = try scope.list(testing.allocator);
    defer AssetScope.freeList(testing.allocator, list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("first/**", list[0]);
    try testing.expectEqualStrings("second/**", list[1]);

    const on_disk = try tmp.dir.readFileAlloc(testing.io, "rollback.json", testing.allocator, .limited(1024));
    defer testing.allocator.free(on_disk);
    try testing.expectEqualStrings("[\"first/**\",\"second/**\"]\n", on_disk);
}

test "M6-35: concurrent allows/list readers and add/remove writer are UAF-free and leak zero bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try tmp.dir.realPath(testing.io, &path_buf);
    const full = try std.fmt.allocPrint(testing.allocator, "{s}/concurrent.json", .{path_buf[0..abs_len]});
    defer testing.allocator.free(full);

    var scope = try AssetScope.init(testing.allocator, testing.io, &.{"always/**"}, full);
    defer scope.deinit();

    const ReaderCtx = struct {
        scope: *AssetScope,
        stop: std.atomic.Value(bool) = .init(false),
        ok: std.atomic.Value(bool) = .init(true),

        fn run(ctx: *@This()) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            while (!ctx.stop.load(.acquire)) {
                if (!ctx.scope.allows("always/logo.png")) {
                    ctx.ok.store(false, .release);
                }
                _ = ctx.scope.allows("ephemeral/item.bin");
                if (ctx.scope.list(arena.allocator())) |snap| {
                    for (snap) |pat| {
                        if (pat.len == 0) ctx.ok.store(false, .release);
                    }
                } else |_| ctx.ok.store(false, .release);
                _ = arena.reset(.retain_capacity);
            }
        }
    };

    var ctx: ReaderCtx = .{ .scope = &scope };
    const reader = try std.Thread.spawn(.{}, ReaderCtx.run, .{&ctx});
    errdefer {
        ctx.stop.store(true, .release);
        reader.join();
    }

    for (0..12) |_| {
        try testing.expect(try scope.add("ephemeral/**"));
        try testing.expect(scope.allows("ephemeral/item.bin"));
        try testing.expect(try scope.remove("ephemeral/**"));
        try testing.expect(!scope.allows("ephemeral/item.bin"));
    }

    ctx.stop.store(true, .release);
    reader.join();
    try testing.expect(ctx.ok.load(.acquire));

    var reloaded = try AssetScope.init(testing.allocator, testing.io, &.{}, full);
    defer reloaded.deinit();
    try testing.expect(reloaded.allows("always/logo.png"));
    try testing.expect(!reloaded.allows("ephemeral/item.bin"));
}
