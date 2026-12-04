//! [`FileSqlDriver`] — a persistent, Pure Zig (`link_libc = false`) relational engine behind
//! `plugin:sql`.
//!
//! - `:memory:` connections never touch the disk.
//! - Any other (scope-validated, relative) path persists to `<base_dir>/<path>` as a
//!   deterministic little-endian binary dump. The dump is rewritten atomically (temp file +
//!   rename) after every successful mutating statement and on the last `close`.
//! - Opening the same path twice shares one in-memory database (reference counted), so two
//!   connections never overwrite each other's writes.
//!
//! Supported SQL is documented on [`sql_parser.Stmt`]. Comparisons follow SQLite ordering
//! (`NULL` < numbers < text < blobs); any comparison with `NULL` is `NULL` (not true).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const sql = @import("sql.zig");
const parser = @import("sql_parser.zig");
const Value = sql.Value;
const SqlError = sql.SqlError;
const Expr = parser.Expr;

/// Leading bytes of every database file (format version 1).
pub const file_magic = "ZTSSQL1\n";
/// Largest database file `open` will read.
pub const max_file_bytes: usize = 256 << 20;
/// Step budget for one `LIKE` match (guards against pathological patterns).
pub const like_step_limit: usize = 1 << 20;

const Table = struct {
    name: []u8,
    columns: [][]u8,
    /// Index of the `INTEGER PRIMARY KEY` column, if any.
    rowid_col: ?u32 = null,
    next_id: i53 = 1,
    rows: std.ArrayList([]Value) = .empty,

    fn column(t: *const Table, name: []const u8) ?usize {
        for (t.columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c, name)) return i;
        return null;
    }
};

const Db = struct {
    /// `null` for `:memory:`.
    path: ?[]u8,
    refs: u32 = 1,
    tables: std.ArrayList(Table) = .empty,

    fn find(db: *Db, name: []const u8) ?usize {
        for (db.tables.items, 0..) |t, i| if (std.ascii.eqlIgnoreCase(t.name, name)) return i;
        return null;
    }
};

/// Persistent embedded SQL engine implementing [`sql.SqlDriver`].
pub const FileSqlDriver = struct {
    /// Owns every database, table, row and cell.
    allocator: Allocator,
    /// I/O implementation used for loading and persisting.
    io: Io,
    /// Directory that relative connection paths resolve against (not owned).
    base_dir: Io.Dir,
    /// Connection slots (`null` once closed); several may share one `Db`.
    conns: std.ArrayList(?*Db) = .empty,

    /// Creates a driver rooted at `base_dir`. The caller keeps `base_dir` open.
    pub fn init(allocator: Allocator, io: Io, base_dir: Io.Dir) FileSqlDriver {
        return .{ .allocator = allocator, .io = io, .base_dir = base_dir };
    }

    /// Closes (and persists) every open connection, then frees the slot list.
    pub fn deinit(self: *FileSqlDriver) void {
        for (self.conns.items, 0..) |c, i| if (c != null) closeImpl(self, @intCast(i));
        self.conns.deinit(self.allocator);
        self.* = undefined;
    }

    /// The `SqlDriver` view of `self`.
    pub fn driver(self: *FileSqlDriver) sql.SqlDriver {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = sql.SqlDriver.VTable{ .open = openImpl, .execute = executeImpl, .select = selectImpl, .close = closeImpl };

    fn cast(ctx: ?*anyopaque) *FileSqlDriver {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn getDb(self: *FileSqlDriver, id: u32) SqlError!*Db {
        if (id >= self.conns.items.len) return error.NotLoaded;
        return self.conns.items[id] orelse error.NotLoaded;
    }

    // ---- lifecycle -------------------------------------------------------------------------

    fn openImpl(ctx: ?*anyopaque, path: []const u8) SqlError!u32 {
        const self = cast(ctx);
        if (path.len == 0) return error.InvalidUrl;
        try self.conns.ensureUnusedCapacity(self.allocator, 1);
        const memory = std.mem.eql(u8, path, ":memory:");
        if (!memory) for (self.conns.items) |slot| {
            const db = slot orelse continue;
            if (db.path != null and std.mem.eql(u8, db.path.?, path)) {
                db.refs += 1;
                self.conns.appendAssumeCapacity(db);
                return @intCast(self.conns.items.len - 1);
            }
        };
        const db = try self.allocator.create(Db);
        db.* = .{ .path = null };
        errdefer self.freeDb(db);
        if (!memory) {
            db.path = try self.allocator.dupe(u8, path);
            try self.load(db);
        }
        self.conns.appendAssumeCapacity(db);
        return @intCast(self.conns.items.len - 1);
    }

    fn closeImpl(ctx: ?*anyopaque, id: u32) void {
        const self = cast(ctx);
        const db = self.getDb(id) catch return;
        self.conns.items[id] = null;
        db.refs -= 1;
        if (db.refs > 0) return;
        self.persist(db) catch {};
        self.freeDb(db);
    }

    fn freeDb(self: *FileSqlDriver, db: *Db) void {
        for (db.tables.items) |*t| self.freeTable(t);
        db.tables.deinit(self.allocator);
        if (db.path) |p| self.allocator.free(p);
        self.allocator.destroy(db);
    }

    fn freeTable(self: *FileSqlDriver, t: *Table) void {
        for (t.rows.items) |row| self.freeRow(row);
        t.rows.deinit(self.allocator);
        for (t.columns) |c| self.allocator.free(c);
        self.allocator.free(t.columns);
        self.allocator.free(t.name);
    }

    fn freeRow(self: *FileSqlDriver, row: []Value) void {
        for (row) |v| v.free(self.allocator);
        self.allocator.free(row);
    }

    // ---- statements ------------------------------------------------------------------------

    fn executeImpl(ctx: ?*anyopaque, id: u32, query: []const u8, values: []const Value) SqlError!sql.ExecResult {
        const self = cast(ctx);
        const db = try self.getDb(id);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const stmt = parser.parse(arena.allocator(), query) catch |e| return mapParse(e);
        const env: Env = .{ .params = values };
        const result: sql.ExecResult = switch (stmt) {
            .select => return .{},
            .create => |c| try self.create(db, c.name, c.columns, c.if_not_exists),
            .drop => |d| blk: {
                const idx = db.find(d.name) orelse {
                    if (d.if_exists) return .{};
                    return error.QueryFailed;
                };
                var t = db.tables.orderedRemove(idx);
                self.freeTable(&t);
                break :blk .{};
            },
            .insert => |s| try self.insert(db, s.name, s.columns, s.rows, env),
            .update => |s| try self.update(db, s.name, s.sets, s.where, env),
            .delete => |s| try self.delete(db, s.name, s.where, env),
        };
        self.persist(db) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.QueryFailed,
        };
        return result;
    }

    fn create(self: *FileSqlDriver, db: *Db, name: []const u8, defs: []const parser.ColumnDef, if_not_exists: bool) SqlError!sql.ExecResult {
        if (db.find(name) != null) {
            if (if_not_exists) return .{};
            return error.QueryFailed;
        }
        try db.tables.ensureUnusedCapacity(self.allocator, 1);
        var t: Table = .{ .name = try self.allocator.dupe(u8, name), .columns = &.{} };
        errdefer self.freeTable(&t);
        const cols = try self.allocator.alloc([]u8, defs.len);
        @memset(cols, &.{});
        t.columns = cols;
        for (defs, cols, 0..) |d, *dst, i| {
            dst.* = try self.allocator.dupe(u8, d.name);
            if (d.rowid_alias and t.rowid_col == null) t.rowid_col = @intCast(i);
        }
        db.tables.appendAssumeCapacity(t);
        return .{};
    }

    fn table(db: *Db, name: []const u8) SqlError!*Table {
        const idx = db.find(name) orelse return error.QueryFailed;
        return &db.tables.items[idx];
    }

    fn insert(self: *FileSqlDriver, db: *Db, name: []const u8, columns: ?[]const []const u8, rows: []const []const *const Expr, env: Env) SqlError!sql.ExecResult {
        const t = try table(db, name);
        // Map each supplied value to its target column index.
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const n = if (columns) |c| c.len else t.columns.len;
        const targets = try arena.allocator().alloc(usize, n);
        for (targets, 0..) |*dst, i| {
            dst.* = if (columns) |c| t.column(c[i]) orelse return error.QueryFailed else i;
            for (targets[0..i]) |prev| if (prev == dst.*) return error.QueryFailed;
        }
        var built: std.ArrayList([]Value) = .empty;
        defer built.deinit(self.allocator);
        errdefer for (built.items) |r| self.freeRow(r);
        try built.ensureTotalCapacity(self.allocator, rows.len);
        var next_id = t.next_id;
        var last_id: i53 = 0;
        for (rows) |exprs| {
            if (exprs.len != n) return error.QueryFailed;
            const row = try self.allocator.alloc(Value, t.columns.len);
            @memset(row, .null);
            built.appendAssumeCapacity(row);
            for (exprs, targets) |e, col| row[col] = try (try eval(e, env)).dupe(self.allocator);
            var rid = next_id;
            if (t.rowid_col) |rc| switch (row[rc]) {
                .null => row[rc] = .{ .int = rid },
                .int => |v| {
                    rid = v;
                    for (t.rows.items) |r| if (r[rc] == .int and r[rc].int == v) return error.QueryFailed;
                    for (built.items[0 .. built.items.len - 1]) |r| if (r[rc].int == v) return error.QueryFailed;
                },
                else => return error.QueryFailed,
            };
            if (rid >= std.math.maxInt(i53)) return error.QueryFailed;
            next_id = @max(next_id, rid + 1);
            last_id = rid;
        }
        try t.rows.appendSlice(self.allocator, built.items);
        built.clearRetainingCapacity();
        t.next_id = next_id;
        return .{ .rows_affected = @intCast(rows.len), .last_insert_id = last_id };
    }

    fn update(self: *FileSqlDriver, db: *Db, name: []const u8, sets: []const parser.Assignment, where: ?*const Expr, env_in: Env) SqlError!sql.ExecResult {
        const t = try table(db, name);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const targets = try arena.allocator().alloc(usize, sets.len);
        for (sets, targets) |s, *dst| dst.* = t.column(s.column) orelse return error.QueryFailed;
        // Phase 1: compute every new row (no mutation, so errors leave the table intact).
        const Pending = struct { idx: usize, row: []Value };
        var pending: std.ArrayList(Pending) = .empty;
        defer pending.deinit(self.allocator);
        errdefer for (pending.items) |p| self.freeRow(p.row);
        for (t.rows.items, 0..) |old, idx| {
            const env: Env = .{ .params = env_in.params, .table = t, .row = old };
            if (where) |w| if (!truthy(try eval(w, env))) continue;
            try pending.ensureUnusedCapacity(self.allocator, 1);
            const row = try self.allocator.alloc(Value, old.len);
            @memset(row, .null);
            pending.appendAssumeCapacity(.{ .idx = idx, .row = row });
            for (old, row, 0..) |v, *dst, col| {
                const src = for (targets, sets) |tc, s| {
                    if (tc == col) break try eval(s.expr, env);
                } else v;
                dst.* = try src.dupe(self.allocator);
            }
            if (t.rowid_col) |rc| if (row[rc] != .int) return error.QueryFailed;
        }
        // Verify INTEGER PRIMARY KEY uniqueness across updated and unchanged rows before mutating.
        if (t.rowid_col) |rc| {
            for (pending.items, 0..) |p, pi| {
                const new_id = p.row[rc].int;
                for (pending.items[0..pi]) |prev| {
                    if (prev.row[rc].int == new_id) return error.QueryFailed;
                }
                for (t.rows.items, 0..) |existing, ridx| {
                    const replaced = for (pending.items) |other| {
                        if (other.idx == ridx) break true;
                    } else false;
                    if (!replaced and existing[rc] == .int and existing[rc].int == new_id) {
                        return error.QueryFailed;
                    }
                }
            }
        }
        // Phase 2: commit.
        for (pending.items) |p| {
            self.freeRow(t.rows.items[p.idx]);
            t.rows.items[p.idx] = p.row;
            if (t.rowid_col) |rc| t.next_id = @max(t.next_id, p.row[rc].int +| 1);
        }
        const n = pending.items.len;
        pending.clearRetainingCapacity();
        return .{ .rows_affected = @intCast(n) };
    }

    fn delete(self: *FileSqlDriver, db: *Db, name: []const u8, where: ?*const Expr, env_in: Env) SqlError!sql.ExecResult {
        const t = try table(db, name);
        const doomed = try self.allocator.alloc(bool, t.rows.items.len);
        defer self.allocator.free(doomed);
        for (t.rows.items, doomed) |row, *d| {
            d.* = if (where) |w| truthy(try eval(w, .{ .params = env_in.params, .table = t, .row = row })) else true;
        }
        var kept: usize = 0;
        for (t.rows.items, doomed) |row, d| {
            if (d) self.freeRow(row) else {
                t.rows.items[kept] = row;
                kept += 1;
            }
        }
        const n = t.rows.items.len - kept;
        t.rows.shrinkRetainingCapacity(kept);
        return .{ .rows_affected = @intCast(n) };
    }

    fn selectImpl(ctx: ?*anyopaque, id: u32, allocator: Allocator, query: []const u8, values: []const Value) SqlError!sql.ResultSet {
        const self = cast(ctx);
        const db = try self.getDb(id);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const stmt = parser.parse(a, query) catch |e| return mapParse(e);
        if (stmt != .select) return error.QueryFailed;
        const s = stmt.select;
        const t = try table(db, s.name);
        const proj = try a.alloc(usize, if (s.columns) |c| c.len else t.columns.len);
        for (proj, 0..) |*dst, i| dst.* = if (s.columns) |c| t.column(c[i]) orelse return error.QueryFailed else i;

        var hits: std.ArrayList(usize) = .empty;
        for (t.rows.items, 0..) |row, i| {
            if (s.where) |w| if (!truthy(try eval(w, .{ .params = values, .table = t, .row = row }))) continue;
            try hits.append(a, i);
        }
        if (s.order) |o| {
            const col = t.column(o.column) orelse return error.QueryFailed;
            const SortCtx = struct {
                rows: []const []Value,
                col: usize,
                desc: bool,
                fn lessThan(c: @This(), x: usize, y: usize) bool {
                    const ord = compare(c.rows[x][c.col], c.rows[y][c.col]);
                    if (ord == .eq) return x < y; // stable, deterministic
                    return if (c.desc) ord == .gt else ord == .lt;
                }
            };
            std.mem.sort(usize, hits.items, SortCtx{ .rows = t.rows.items, .col = col, .desc = o.desc }, SortCtx.lessThan);
        }
        const env: Env = .{ .params = values };
        const offset: usize = if (s.offset) |e| try count(try eval(e, env)) else 0;
        const limit: usize = if (s.limit) |e| try count(try eval(e, env)) else std.math.maxInt(usize);
        const start = @min(offset, hits.items.len);
        const picked = hits.items[start..][0..@min(limit, hits.items.len - start)];

        const cols = try allocator.alloc([]const u8, proj.len);
        @memset(cols, "");
        const rows = allocator.alloc([]const Value, picked.len) catch |e| {
            allocator.free(cols);
            return e;
        };
        @memset(rows, &.{});
        const rs: sql.ResultSet = .{ .columns = cols, .rows = rows };
        errdefer rs.deinit(allocator);
        for (proj, cols) |p, *dst| dst.* = try allocator.dupe(u8, t.columns[p]);
        for (picked, rows) |ri, *dst| {
            const row = try allocator.alloc(Value, proj.len);
            @memset(row, .null);
            dst.* = row;
            for (proj, row) |p, *out| out.* = try t.rows.items[ri][p].dupe(allocator);
        }
        return rs;
    }

    // ---- persistence -----------------------------------------------------------------------

    fn load(self: *FileSqlDriver, db: *Db) SqlError!void {
        const bytes = self.base_dir.readFileAlloc(self.io, db.path.?, self.allocator, .limited(max_file_bytes)) catch |e| switch (e) {
            error.FileNotFound => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.QueryFailed,
        };
        defer self.allocator.free(bytes);
        var r: Reader = .{ .buf = bytes };
        if (!std.mem.eql(u8, try r.take(file_magic.len), file_magic)) return error.QueryFailed;
        const n_tables = try r.int(u32);
        for (0..n_tables) |_| {
            try db.tables.ensureUnusedCapacity(self.allocator, 1);
            var t: Table = .{ .name = try self.allocator.dupe(u8, try r.take(try r.int(u32))), .columns = &.{} };
            errdefer self.freeTable(&t);
            const n_cols = try r.int(u32);
            if (n_cols == 0 or n_cols > r.buf.len) return error.QueryFailed;
            const cols = try self.allocator.alloc([]u8, n_cols);
            @memset(cols, &.{});
            t.columns = cols;
            for (cols) |*c| c.* = try self.allocator.dupe(u8, try r.take(try r.int(u32)));
            const rc = try r.int(i32);
            if (rc >= @as(i64, n_cols)) return error.QueryFailed;
            t.rowid_col = if (rc < 0) null else @intCast(rc);
            t.next_id = try r.int53();
            const n_rows = try r.int(u32);
            if (n_rows > r.buf.len) return error.QueryFailed;
            try t.rows.ensureTotalCapacity(self.allocator, n_rows);
            for (0..n_rows) |_| {
                const row = try self.allocator.alloc(Value, n_cols);
                @memset(row, .null);
                t.rows.appendAssumeCapacity(row);
                for (row) |*cell| cell.* = switch (try r.int(u8)) {
                    0 => .null,
                    1 => .{ .int = try r.int53() },
                    2 => .{ .float = @bitCast(try r.int(u64)) },
                    3 => .{ .text = try self.allocator.dupe(u8, try r.take(try r.int(u32))) },
                    4 => .{ .blob = .init(try self.allocator.dupe(u8, try r.take(try r.int(u32)))) },
                    else => return error.QueryFailed,
                };
            }
            db.tables.appendAssumeCapacity(t);
        }
        if (r.pos != bytes.len) return error.QueryFailed;
    }

    fn persist(self: *FileSqlDriver, db: *Db) !void {
        const path = db.path orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        const w: Writer = .{ .gpa = self.allocator, .out = &out };
        try w.bytes(file_magic);
        try w.int(u32, @intCast(db.tables.items.len));
        for (db.tables.items) |t| {
            try w.str(t.name);
            try w.int(u32, @intCast(t.columns.len));
            for (t.columns) |c| try w.str(c);
            try w.int(i32, if (t.rowid_col) |rc| @intCast(rc) else -1);
            try w.int(i64, t.next_id);
            try w.int(u32, @intCast(t.rows.items.len));
            for (t.rows.items) |row| for (row) |v| switch (v) {
                .null => try w.int(u8, 0),
                .int => |i| {
                    try w.int(u8, 1);
                    try w.int(i64, i);
                },
                .float => |f| {
                    try w.int(u8, 2);
                    try w.int(u64, @bitCast(f));
                },
                .text => |s| {
                    try w.int(u8, 3);
                    try w.str(s);
                },
                .blob => |b| {
                    try w.int(u8, 4);
                    try w.str(b.data);
                },
            };
        }
        if (std.fs.path.dirname(path)) |dir| try self.base_dir.createDirPath(self.io, dir);
        const tmp = try std.mem.concat(self.allocator, u8, &.{ path, ".tmp" });
        defer self.allocator.free(tmp);
        try self.base_dir.writeFile(self.io, .{ .sub_path = tmp, .data = out.items });
        errdefer self.base_dir.deleteFile(self.io, tmp) catch {};
        try self.base_dir.rename(tmp, self.base_dir, path, self.io);
    }
};

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn take(r: *Reader, n: usize) SqlError![]const u8 {
        if (n > r.buf.len - r.pos) return error.QueryFailed;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }
    fn int(r: *Reader, comptime T: type) SqlError!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    fn int53(r: *Reader) SqlError!i53 {
        return std.math.cast(i53, try r.int(i64)) orelse error.QueryFailed;
    }
};

const Writer = struct {
    gpa: Allocator,
    out: *std.ArrayList(u8),

    fn bytes(w: Writer, b: []const u8) Allocator.Error!void {
        try w.out.appendSlice(w.gpa, b);
    }
    fn int(w: Writer, comptime T: type, v: T) Allocator.Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try w.bytes(&buf);
    }
    fn str(w: Writer, s: []const u8) Allocator.Error!void {
        try w.int(u32, @intCast(s.len));
        try w.bytes(s);
    }
};

fn mapParse(e: parser.ParseError) SqlError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Syntax => error.QueryFailed,
    };
}

// ---- expression evaluation -----------------------------------------------------------------

const Env = struct {
    params: []const Value,
    table: ?*const Table = null,
    row: []const Value = &.{},
};

const true_v: Value = .{ .int = 1 };
const false_v: Value = .{ .int = 0 };

fn boolV(b: bool) Value {
    return if (b) true_v else false_v;
}

fn truthy(v: Value) bool {
    return switch (v) {
        .int => |i| i != 0,
        .float => |f| f != 0,
        else => false,
    };
}

fn count(v: Value) SqlError!usize {
    if (v != .int or v.int < 0) return error.QueryFailed;
    return @intCast(v.int);
}

fn rank(v: Value) u8 {
    return switch (v) {
        .null => 0,
        .int, .float => 1,
        .text => 2,
        .blob => 3,
    };
}

/// SQLite-style total order: NULL < numbers < text < blob.
fn compare(a: Value, b: Value) std.math.Order {
    const ra = rank(a);
    const rb = rank(b);
    if (ra != rb) return std.math.order(ra, rb);
    return switch (a) {
        .null => .eq,
        .int => |x| switch (b) {
            .int => |y| std.math.order(x, y),
            else => std.math.order(@as(f64, @floatFromInt(x)), b.float),
        },
        .float => |x| std.math.order(x, switch (b) {
            .int => |y| @as(f64, @floatFromInt(y)),
            else => b.float,
        }),
        .text => |x| std.mem.order(u8, x, b.text),
        .blob => |x| std.mem.order(u8, x.data, b.blob.data),
    };
}

fn eval(e: *const Expr, env: Env) SqlError!Value {
    switch (e.*) {
        .literal => |v| return v,
        .param => |i| return if (i < env.params.len) env.params[i] else error.QueryFailed,
        .column => |name| {
            const t = env.table orelse return error.QueryFailed;
            return env.row[t.column(name) orelse return error.QueryFailed];
        },
        .not => |inner| {
            const v = try eval(inner, env);
            return if (v == .null) .null else boolV(!truthy(v));
        },
        .and_ => |p| {
            const l = try eval(p[0], env);
            const r = try eval(p[1], env);
            if ((l != .null and !truthy(l)) or (r != .null and !truthy(r))) return false_v;
            return if (l == .null or r == .null) .null else true_v;
        },
        .or_ => |p| {
            const l = try eval(p[0], env);
            const r = try eval(p[1], env);
            if (truthy(l) or truthy(r)) return true_v;
            return if (l == .null or r == .null) .null else false_v;
        },
        .cmp => |c| {
            const l = try eval(c.l, env);
            const r = try eval(c.r, env);
            if (l == .null or r == .null) return .null;
            const o = compare(l, r);
            return boolV(switch (c.op) {
                .eq => o == .eq,
                .ne => o != .eq,
                .lt => o == .lt,
                .le => o != .gt,
                .gt => o == .gt,
                .ge => o != .lt,
            });
        },
        .is_null => |n| return boolV(((try eval(n.e, env)) == .null) != n.negate),
        .like => |l| {
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            const s = try likeText(try eval(l.e, env), &b1) orelse return .null;
            const p = try likeText(try eval(l.pattern, env), &b2) orelse return .null;
            return boolV((try like(s, p)) != l.negate);
        },
    }
}

fn likeText(v: Value, buf: []u8) SqlError!?[]const u8 {
    return switch (v) {
        .null => null,
        .text => |t| t,
        .int => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch unreachable,
        .float => |f| std.fmt.bufPrint(buf, "{d}", .{f}) catch error.QueryFailed,
        .blob => |b| b.data,
    };
}

/// ASCII case-insensitive `LIKE` with `%` / `_`. Iterative single-backtrack matcher:
/// O(len(s) * len(p)) worst case, additionally capped at `like_step_limit` steps.
pub fn like(s: []const u8, p: []const u8) SqlError!bool {
    var si: usize = 0;
    var pi: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    var steps: usize = 0;
    while (si < s.len) {
        steps += 1;
        if (steps > like_step_limit) return error.QueryFailed;
        if (pi < p.len and p[pi] == '%') {
            star = pi;
            pi += 1;
            mark = si;
        } else if (pi < p.len and (p[pi] == '_' or std.ascii.toLower(p[pi]) == std.ascii.toLower(s[si]))) {
            pi += 1;
            si += 1;
        } else if (star) |st| {
            pi = st + 1;
            mark += 1;
            si = mark;
        } else return false;
    }
    while (pi < p.len and p[pi] == '%') pi += 1;
    return pi == p.len;
}

test "like: wildcards, case folding, anchoring and the step budget" {
    const t = std.testing;
    try t.expect(try like("Hello World", "hello%"));
    try t.expect(try like("Hello World", "%WORLD"));
    try t.expect(try like("abc", "a_c"));
    try t.expect(try like("", "%"));
    try t.expect(!try like("abc", "ab"));
    try t.expect(!try like("abc", "a_"));
    try t.expect(try like("a%b", "a%b"));
    var hay: [2500]u8 = undefined;
    @memset(&hay, 'a');
    var pat: [1002]u8 = undefined;
    pat[0] = '%';
    @memset(pat[1..1001], 'a');
    pat[1001] = 'b';
    try t.expectError(error.QueryFailed, like(&hay, &pat));
}

test "compare: SQLite ordering across types" {
    const t = std.testing;
    try t.expectEqual(std.math.Order.lt, compare(.null, .{ .int = 0 }));
    try t.expectEqual(std.math.Order.eq, compare(.{ .int = 2 }, .{ .float = 2.0 }));
    try t.expectEqual(std.math.Order.lt, compare(.{ .float = 9e9 }, .{ .text = "" }));
    try t.expectEqual(std.math.Order.gt, compare(.{ .text = "b" }, .{ .text = "a" }));
}
