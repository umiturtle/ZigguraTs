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
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const path_mod = @import("path.zig");
const sql = @import("sql.zig");
const parser = @import("sql_parser.zig");
const sql_eval = @import("sql_eval.zig");
const Value = sql.Value;
const SqlError = sql.SqlError;
const Expr = parser.Expr;
const BoundExpr = sql_eval.BoundExpr;
const Env = sql_eval.Env;

/// Leading bytes of every database file (format version 1).
pub const file_magic = "ZTSSQL1\n";
/// Largest database file `open` will read.
pub const max_file_bytes: usize = 256 << 20;
/// Step budget for one `LIKE` match (guards against pathological patterns).
pub const like_step_limit: usize = sql_eval.like_step_limit;
/// Maximum expression nesting depth accepted by the engine.
pub const max_expr_depth: usize = sql_eval.max_expr_depth;
/// ASCII case-insensitive `LIKE` matcher re-exported from [`sql_eval`](sql_eval.zig).
pub const like = sql_eval.like;

const Table = struct {
    name: []u8,
    columns: [][]u8,
    /// Index of the `INTEGER PRIMARY KEY` column, if any.
    rowid_col: ?u32 = null,
    next_id: i53 = 1,
    rows: std.ArrayList([]Value) = .empty,
    /// Maps `INTEGER PRIMARY KEY` values to row indices in `rows`.
    rowid_index: std.AutoHashMapUnmanaged(i53, usize) = .empty,

    fn column(t: *const Table, name: []const u8) ?usize {
        for (t.columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c, name)) return i;
        return null;
    }
};

const Db = struct {
    /// `null` for `:memory:`.
    path: ?[]u8,
    refs: u32 = 1,
    dirty: bool = false,
    poisoned: bool = false,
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
    /// Guards all driver state (strict lock order: `SqlState.mu` -> `FileSqlDriver.mu`).
    mu: Io.Mutex = .init,
    /// Monotonic suffix for exclusive temporary dump files.
    temp_seq: u32 = 0,
    /// Connection slots (`null` once closed); several may share one `Db`.
    conns: std.ArrayList(?*Db) = .empty,

    /// Creates a driver rooted at `base_dir`. The caller keeps `base_dir` open.
    pub fn init(allocator: Allocator, io: Io, base_dir: Io.Dir) FileSqlDriver {
        return .{ .allocator = allocator, .io = io, .base_dir = base_dir };
    }

    /// Closes (and persists if dirty) every open connection, then frees the slot list.
    pub fn deinit(self: *FileSqlDriver) void {
        self.mu.lockUncancelable(self.io);
        for (self.conns.items, 0..) |c, i| if (c != null) self.closeLocked(@intCast(i));
        self.conns.deinit(self.allocator);
        self.mu.unlock(self.io);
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

    fn findFreeSlot(self: *const FileSqlDriver) ?u32 {
        for (self.conns.items, 0..) |slot, i| if (slot == null) return @intCast(i);
        return null;
    }

    fn assignSlot(self: *FileSqlDriver, free_slot: ?u32, db: *Db) u32 {
        if (free_slot) |idx| {
            self.conns.items[idx] = db;
            return idx;
        }
        self.conns.appendAssumeCapacity(db);
        return @intCast(self.conns.items.len - 1);
    }

    /// Path identity for connection sharing: ASCII case-insensitive on Windows, exact elsewhere.
    pub fn sqlPathsEqual(style: path_mod.PathStyle, a: []const u8, b: []const u8) bool {
        return if (style == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
    }

    fn openImpl(ctx: ?*anyopaque, path: []const u8) SqlError!u32 {
        const self = cast(ctx);
        if (path.len == 0) return error.InvalidUrl;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const free_slot = self.findFreeSlot();
        if (free_slot == null) try self.conns.ensureUnusedCapacity(self.allocator, 1);

        const memory = std.mem.eql(u8, path, ":memory:");
        // Lexically normalize (`./`, duplicate and mixed separators, `..`) so `app.db` and `./app.db`
        // name one file and therefore share one `Db`, instead of two diverging in-memory copies.
        const norm: []u8 = if (memory) &.{} else try path_mod.normalizeWithStyle(self.allocator, .current(), path);
        defer if (!memory) self.allocator.free(norm);
        if (!memory) for (self.conns.items) |slot| {
            const db = slot orelse continue;
            if (db.path != null and sqlPathsEqual(.current(), db.path.?, norm)) {
                if (db.poisoned) return error.PersistFailed;
                if (db.refs == std.math.maxInt(u32)) return error.QueryFailed;
                db.refs += 1;
                return self.assignSlot(free_slot, db);
            }
        };
        const db = try self.allocator.create(Db);
        db.* = .{ .path = null };
        errdefer self.freeDb(db);
        if (!memory) {
            db.path = try self.allocator.dupe(u8, norm);
            try self.load(db);
        }
        return self.assignSlot(free_slot, db);
    }

    fn closeImpl(ctx: ?*anyopaque, id: u32) void {
        const self = cast(ctx);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.closeLocked(id);
    }

    fn closeLocked(self: *FileSqlDriver, id: u32) void {
        const db = self.getDb(id) catch return;
        self.conns.items[id] = null;
        db.refs -= 1;
        if (db.refs > 0) return;
        if (db.dirty and !db.poisoned) {
            self.persist(db) catch {};
            db.dirty = false;
        }
        self.freeDb(db);
    }

    fn freeDb(self: *FileSqlDriver, db: *Db) void {
        for (db.tables.items) |*t| self.freeTable(t);
        db.tables.deinit(self.allocator);
        if (db.path) |p| self.allocator.free(p);
        self.allocator.destroy(db);
    }

    fn freeTable(self: *FileSqlDriver, t: *Table) void {
        t.rowid_index.deinit(self.allocator);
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
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const db = try self.getDb(id);
        if (db.poisoned) return error.PersistFailed;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const stmt = parser.parse(a, query) catch |e| return mapParse(e);
        const env: Env = .{ .params = values };
        var mutated = false;
        const result: sql.ExecResult = switch (stmt) {
            .select => return .{},
            .create => |c| blk: {
                mutated = try self.create(db, c.name, c.columns, c.if_not_exists);
                break :blk .{};
            },
            .drop => |d| blk: {
                const idx = db.find(d.name) orelse {
                    if (d.if_exists) return .{};
                    return error.QueryFailed;
                };
                var t = db.tables.orderedRemove(idx);
                self.freeTable(&t);
                mutated = true;
                break :blk .{};
            },
            .insert => |s| blk: {
                const res = try self.insert(a, db, s.name, s.columns, s.rows, env);
                mutated = res.rows_affected > 0;
                break :blk res;
            },
            .update => |s| blk: {
                const res = try self.update(a, db, s.name, s.sets, s.where, env);
                mutated = res.rows_affected > 0;
                break :blk res;
            },
            .delete => |s| blk: {
                const res = try self.delete(a, db, s.name, s.where, env);
                mutated = res.rows_affected > 0;
                break :blk res;
            },
        };
        if (mutated) {
            db.dirty = true;
            self.persist(db) catch {
                self.rollbackDb(db);
                return error.PersistFailed;
            };
            db.dirty = false;
        }
        return result;
    }

    fn rollbackDb(self: *FileSqlDriver, db: *Db) void {
        if (db.path == null) {
            for (db.tables.items) |*t| self.freeTable(t);
            db.tables.clearRetainingCapacity();
            db.dirty = false;
            return;
        }
        var reloaded: Db = .{ .path = db.path };
        self.load(&reloaded) catch {
            for (reloaded.tables.items) |*t| self.freeTable(t);
            reloaded.tables.deinit(self.allocator);
            db.dirty = false;
            db.poisoned = true;
            return;
        };
        for (db.tables.items) |*t| self.freeTable(t);
        db.tables.deinit(self.allocator);
        db.tables = reloaded.tables;
        db.dirty = false;
        db.poisoned = false;
    }

    fn create(self: *FileSqlDriver, db: *Db, name: []const u8, defs: []const parser.ColumnDef, if_not_exists: bool) SqlError!bool {
        if (db.find(name) != null) {
            if (if_not_exists) return false;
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
        return true;
    }

    fn table(db: *Db, name: []const u8) SqlError!*Table {
        const idx = db.find(name) orelse return error.QueryFailed;
        return &db.tables.items[idx];
    }

    fn insert(self: *FileSqlDriver, a: Allocator, db: *Db, name: []const u8, columns: ?[]const []const u8, rows: []const []const *const Expr, env: Env) SqlError!sql.ExecResult {
        const t = try table(db, name);
        const n = if (columns) |c| c.len else t.columns.len;
        const targets = try a.alloc(usize, n);
        for (targets, 0..) |*dst, i| {
            dst.* = if (columns) |c| t.column(c[i]) orelse return error.QueryFailed else i;
            for (targets[0..i]) |prev| if (prev == dst.*) return error.QueryFailed;
        }
        var built: std.ArrayList([]Value) = .empty;
        defer built.deinit(self.allocator);
        errdefer for (built.items) |r| self.freeRow(r);
        try built.ensureTotalCapacity(self.allocator, rows.len);

        var seen_ids: std.AutoHashMapUnmanaged(i53, void) = .empty;
        if (t.rowid_col != null and rows.len > 1) {
            try seen_ids.ensureTotalCapacity(a, std.math.cast(u32, rows.len) orelse return error.OutOfMemory);
        }
        var next_id = t.next_id;
        var last_id: i53 = 0;
        for (rows) |exprs| {
            if (exprs.len != n) return error.QueryFailed;
            const row = try self.allocator.alloc(Value, t.columns.len);
            @memset(row, .null);
            built.appendAssumeCapacity(row);
            for (exprs, targets) |e, col| {
                const be = try sql_eval.bindExpr(a, e, &.{}, 0);
                row[col] = try (try sql_eval.eval(be, env, 0)).dupe(self.allocator);
            }
            var rid = next_id;
            if (t.rowid_col) |rc| {
                switch (row[rc]) {
                    .null => row[rc] = .{ .int = rid },
                    .int => |v| rid = v,
                    else => return error.QueryFailed,
                }
                if (t.rowid_index.contains(rid) or (rows.len > 1 and seen_ids.contains(rid))) return error.QueryFailed;
                if (rows.len > 1) seen_ids.putAssumeCapacity(rid, {});
            }
            if (rid >= std.math.maxInt(i53)) return error.QueryFailed;
            next_id = @max(next_id, rid + 1);
            last_id = rid;
        }
        try t.rows.ensureUnusedCapacity(self.allocator, built.items.len);
        if (t.rowid_col != null) {
            try t.rowid_index.ensureUnusedCapacity(self.allocator, std.math.cast(u32, built.items.len) orelse return error.OutOfMemory);
        }
        const base = t.rows.items.len;
        t.rows.appendSliceAssumeCapacity(built.items);
        if (t.rowid_col) |rc| {
            for (built.items, 0..) |row, i| t.rowid_index.putAssumeCapacity(row[rc].int, base + i);
        }
        built.clearRetainingCapacity();
        t.next_id = next_id;
        return .{ .rows_affected = std.math.cast(i53, rows.len) orelse return error.QueryFailed, .last_insert_id = last_id };
    }

    fn update(self: *FileSqlDriver, a: Allocator, db: *Db, name: []const u8, sets: []const parser.Assignment, where: ?*const Expr, env_in: Env) SqlError!sql.ExecResult {
        const t = try table(db, name);
        const targets = try a.alloc(usize, sets.len);
        const bound_sets = try a.alloc(*const BoundExpr, sets.len);
        var updates_rowid = false;
        var rowid_set_pos: usize = 0;
        for (sets, targets, bound_sets, 0..) |s, *dst, *be, si| {
            const col = t.column(s.column) orelse return error.QueryFailed;
            dst.* = col;
            be.* = try sql_eval.bindExpr(a, s.expr, t.columns, 0);
            if (t.rowid_col) |rc| if (col == rc) {
                updates_rowid = true;
                rowid_set_pos = si;
            };
        }
        const where_bound: ?*const BoundExpr = if (where) |w| try sql_eval.bindExpr(a, w, t.columns, 0) else null;

        var matched: std.ArrayList(usize) = .empty;
        var new_vals: std.ArrayList(Value) = .empty;
        var committed = false;
        errdefer if (!committed) for (new_vals.items) |v| v.free(self.allocator);

        for (t.rows.items, 0..) |old, idx| {
            const env: Env = .{ .params = env_in.params, .row = old };
            if (where_bound) |w| if (!sql_eval.truthy(try sql_eval.eval(w, env, 0))) continue;
            try matched.append(a, idx);
            try new_vals.ensureUnusedCapacity(a, sets.len);
            for (bound_sets, targets) |be, tc| {
                const v = try sql_eval.eval(be, env, 0);
                if (t.rowid_col) |rc| if (tc == rc and v != .int) return error.QueryFailed;
                new_vals.appendAssumeCapacity(try v.dupe(self.allocator));
            }
        }
        if (matched.items.len == 0) return .{ .rows_affected = 0 };

        if (updates_rowid) {
            const rc = t.rowid_col.?;
            const matched_u32 = std.math.cast(u32, matched.items.len) orelse return error.OutOfMemory;
            var replaced_ids: std.AutoHashMapUnmanaged(i53, void) = .empty;
            try replaced_ids.ensureTotalCapacity(a, matched_u32);
            for (matched.items) |ridx| replaced_ids.putAssumeCapacity(t.rows.items[ridx][rc].int, {});
            var new_ids: std.AutoHashMapUnmanaged(i53, void) = .empty;
            try new_ids.ensureTotalCapacity(a, matched_u32);
            for (0..matched.items.len) |k| {
                const new_id = new_vals.items[k * sets.len + rowid_set_pos].int;
                if (new_id >= std.math.maxInt(i53)) return error.QueryFailed;
                if (new_ids.contains(new_id)) return error.QueryFailed;
                if (t.rowid_index.contains(new_id) and !replaced_ids.contains(new_id)) return error.QueryFailed;
                new_ids.putAssumeCapacity(new_id, {});
            }
            try t.rowid_index.ensureUnusedCapacity(self.allocator, matched_u32);
        }

        committed = true;
        if (updates_rowid) {
            const rc = t.rowid_col.?;
            for (matched.items) |ridx| _ = t.rowid_index.remove(t.rows.items[ridx][rc].int);
        }
        for (matched.items, 0..) |ridx, k| {
            const row = t.rows.items[ridx];
            const base = k * sets.len;
            for (targets, 0..) |tc, j| {
                row[tc].free(self.allocator);
                row[tc] = new_vals.items[base + j];
            }
            if (updates_rowid) {
                const new_id = row[t.rowid_col.?].int;
                t.rowid_index.putAssumeCapacity(new_id, ridx);
                t.next_id = @max(t.next_id, new_id +| 1);
            }
        }
        return .{ .rows_affected = @intCast(matched.items.len) };
    }

    fn delete(self: *FileSqlDriver, a: Allocator, db: *Db, name: []const u8, where: ?*const Expr, env_in: Env) SqlError!sql.ExecResult {
        const t = try table(db, name);
        const where_bound: ?*const BoundExpr = if (where) |w| try sql_eval.bindExpr(a, w, t.columns, 0) else null;
        const doomed = try a.alloc(bool, t.rows.items.len);
        for (t.rows.items, doomed) |row, *d| {
            d.* = if (where_bound) |w| sql_eval.truthy(try sql_eval.eval(w, .{ .params = env_in.params, .row = row }, 0)) else true;
        }
        var kept: usize = 0;
        for (t.rows.items, doomed, 0..) |row, d, orig_idx| {
            if (d) {
                if (t.rowid_col) |rc| _ = t.rowid_index.remove(row[rc].int);
                self.freeRow(row);
            } else {
                t.rows.items[kept] = row;
                if (kept != orig_idx) {
                    if (t.rowid_col) |rc| if (t.rowid_index.getPtr(row[rc].int)) |ptr| {
                        ptr.* = kept;
                    };
                }
                kept += 1;
            }
        }
        const n = t.rows.items.len - kept;
        t.rows.shrinkRetainingCapacity(kept);
        return .{ .rows_affected = @intCast(n) };
    }

    fn selectImpl(ctx: ?*anyopaque, id: u32, allocator: Allocator, query: []const u8, values: []const Value) SqlError!sql.ResultSet {
        const self = cast(ctx);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const db = try self.getDb(id);
        if (db.poisoned) return error.PersistFailed;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const stmt = parser.parse(a, query) catch |e| return mapParse(e);
        if (stmt != .select) return error.QueryFailed;
        const s = stmt.select;
        const t = try table(db, s.name);
        const proj = try a.alloc(usize, if (s.columns) |c| c.len else t.columns.len);
        for (proj, 0..) |*dst, i| dst.* = if (s.columns) |c| t.column(c[i]) orelse return error.QueryFailed else i;

        const where_bound: ?*const BoundExpr = if (s.where) |w| try sql_eval.bindExpr(a, w, t.columns, 0) else null;
        const order_col: ?usize = if (s.order) |o| t.column(o.column) orelse return error.QueryFailed else null;
        const const_env: Env = .{ .params = values };
        const offset: usize = if (s.offset) |e| try sql_eval.count(try sql_eval.eval(try sql_eval.bindExpr(a, e, &.{}, 0), const_env, 0)) else 0;
        const limit: ?usize = if (s.limit) |e| try sql_eval.count(try sql_eval.eval(try sql_eval.bindExpr(a, e, &.{}, 0), const_env, 0)) else null;
        const stop_at: ?usize = if (order_col == null and limit != null) (if (limit.? == 0) @as(usize, 0) else offset +| limit.?) else null;

        var hits: std.ArrayList(usize) = .empty;
        var used_fast_path = false;
        if (t.rowid_col) |rc| {
            if (where_bound) |w| if (try sql_eval.matchRowidEq(w, rc, const_env)) |target| {
                switch (target) {
                    .int => |pk| {
                        used_fast_path = true;
                        if (t.rowid_index.get(pk)) |ri| try hits.append(a, ri);
                    },
                    .null, .text, .blob => used_fast_path = true,
                    .float => {},
                }
            };
        }
        if (!used_fast_path) {
            for (t.rows.items, 0..) |row, i| {
                if (stop_at) |cap| if (hits.items.len >= cap) break;
                if (where_bound) |w| if (!sql_eval.truthy(try sql_eval.eval(w, .{ .params = values, .row = row }, 0))) continue;
                try hits.append(a, i);
            }
        }
        if (order_col) |col| {
            const SortCtx = struct {
                rows: []const []Value,
                col: usize,
                desc: bool,
                fn lessThan(c: @This(), x: usize, y: usize) bool {
                    const ord = sql_eval.compare(c.rows[x][c.col], c.rows[y][c.col]);
                    if (ord == .eq) return x < y; // stable, deterministic
                    return if (c.desc) ord == .gt else ord == .lt;
                }
            };
            std.mem.sort(usize, hits.items, SortCtx{ .rows = t.rows.items, .col = col, .desc = s.order.?.desc }, SortCtx.lessThan);
        }
        const start = @min(offset, hits.items.len);
        const avail = hits.items.len - start;
        const take = if (limit) |lim| @min(lim, avail) else avail;
        const picked = hits.items[start..][0..take];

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
            if (n_cols == 0 or n_cols > (r.buf.len - r.pos) / 4) return error.QueryFailed;
            const cols = try self.allocator.alloc([]u8, n_cols);
            @memset(cols, &.{});
            t.columns = cols;
            for (cols) |*c| c.* = try self.allocator.dupe(u8, try r.take(try r.int(u32)));
            const rc = try r.int(i32);
            if (rc >= @as(i64, n_cols)) return error.QueryFailed;
            t.rowid_col = if (rc < 0) null else @intCast(rc);
            t.next_id = try r.int53();
            const n_rows = try r.int(u32);
            if (n_rows > (r.buf.len - r.pos) / n_cols) return error.QueryFailed;
            try t.rows.ensureTotalCapacity(self.allocator, n_rows);
            if (t.rowid_col != null and n_rows > 0) try t.rowid_index.ensureTotalCapacity(self.allocator, n_rows);
            for (0..n_rows) |ri| {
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
                if (t.rowid_col) |pk_col| {
                    if (row[pk_col] != .int) return error.QueryFailed;
                    if (t.rowid_index.contains(row[pk_col].int)) return error.QueryFailed;
                    t.rowid_index.putAssumeCapacity(row[pk_col].int, ri);
                }
            }
            db.tables.appendAssumeCapacity(t);
        }
        if (r.pos != bytes.len) return error.QueryFailed;
    }

    fn persist(self: *FileSqlDriver, db: *Db) !void {
        const path = db.path orelse return;
        if (std.fs.path.dirname(path)) |dir| try self.base_dir.createDirPath(self.io, dir);

        var tmp_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var tmp_path: ?[]const u8 = null;
        var file: Io.File = undefined;
        var attempt: usize = 0;
        while (attempt < 64) : (attempt += 1) {
            const seq = self.temp_seq;
            self.temp_seq +%= 1;
            const candidate = std.fmt.bufPrint(&tmp_buf, "{s}.tmp.{d}", .{ path, seq }) catch return error.NameTooLong;
            if (self.base_dir.createFile(self.io, candidate, .{ .exclusive = true, .truncate = true })) |created| {
                tmp_path = candidate;
                file = created;
                break;
            } else |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            }
        }
        const tmp = tmp_path orelse return error.PathAlreadyExists;

        var renamed = false;
        errdefer if (!renamed) self.base_dir.deleteFile(self.io, tmp) catch {};
        {
            var file_closed = false;
            errdefer if (!file_closed) file.close(self.io);

            var buf: [8192]u8 = undefined;
            var fw = file.writer(self.io, &buf);
            try writeDb(.{ .out = &fw.interface }, db);
            try fw.interface.flush();
            try file.sync(self.io);
            file.close(self.io);
            file_closed = true;
        }
        try self.base_dir.rename(tmp, self.base_dir, path, self.io);
        renamed = true;
        syncParentDir(self.base_dir, self.io, path);
    }
};

fn syncParentDir(base_dir: Io.Dir, io: Io, path: []const u8) void {
    if (builtin.os.tag == .windows) return;
    const parent_path = std.fs.path.dirname(path) orelse ".";
    var parent_dir = base_dir.openDir(io, parent_path, .{ .iterate = true }) catch return;
    defer parent_dir.close(io);
    while (true) {
        switch (std.posix.errno(std.posix.system.fsync(parent_dir.handle))) {
            .INTR => continue,
            else => return,
        }
    }
}

fn writeDb(w: BinWriter, db: *const Db) Io.Writer.Error!void {
    try w.bytes(file_magic);
    try w.int(u32, std.math.cast(u32, db.tables.items.len) orelse return error.WriteFailed);
    for (db.tables.items) |t| {
        try w.str(t.name);
        try w.int(u32, std.math.cast(u32, t.columns.len) orelse return error.WriteFailed);
        for (t.columns) |c| try w.str(c);
        try w.int(i32, if (t.rowid_col) |rc| @intCast(rc) else -1);
        try w.int(i64, t.next_id);
        try w.int(u32, std.math.cast(u32, t.rows.items.len) orelse return error.WriteFailed);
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
}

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

const BinWriter = struct {
    out: *Io.Writer,

    fn bytes(w: BinWriter, b: []const u8) Io.Writer.Error!void {
        try w.out.writeAll(b);
    }
    fn int(w: BinWriter, comptime T: type, v: T) Io.Writer.Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try w.bytes(&buf);
    }
    fn str(w: BinWriter, s: []const u8) Io.Writer.Error!void {
        try w.int(u32, std.math.cast(u32, s.len) orelse return error.WriteFailed);
        try w.bytes(s);
    }
};

fn mapParse(e: parser.ParseError) SqlError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Syntax => error.QueryFailed,
    };
}

test {
    _ = sql_eval;
}
