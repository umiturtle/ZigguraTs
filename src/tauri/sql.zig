//! `plugin:sql|*` — opt-in SQL databases (`@tauri-apps/plugin-sql` v2 wire compatible).
//!
//! Commands (upstream argument shapes):
//! - `load`    `{ db }` → `string` (the connection URL, used as the handle from then on)
//! - `execute` `{ db, query, values }` → `[rowsAffected, lastInsertId]`
//! - `select`  `{ db, query, values }` → `Array<Record<string, unknown>>`
//! - `close`   `{ db? }` → `boolean` (omitting `db` closes every connection)
//!
//! This plugin is **opt-in**: it is not part of `CorePluginsSchema`. Merge it explicitly with
//! `rpc.merge(.{ App, rpc.Schema(.{ .sql = sql.Commands }) })` and bind a `SqlState`.
//!
//! The file is Pure Zig: no SQLite is linked. The engine sits behind [`SqlDriver`]; a real
//! application supplies one (for example a SQLite binding living in its own module), and
//! tests use [`InMemorySqlDriver`]. [`FileSqlDriver`] is a built-in persistent Pure Zig engine. Connection URLs are checked against [`SqlScope`] and the
//! placeholder count is checked against `values` before the driver ever sees a query.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const rpc = @import("zts_rpc");

/// Persistent Pure Zig SQL engine (`:memory:` or `<base_dir>/<path>`); see `sql_engine.zig`.
pub const FileSqlDriver = @import("sql_engine.zig").FileSqlDriver;

/// Every failure `plugin:sql` can report.
pub const SqlError = error{
    /// The connection URL is outside the configured scope (traversal, absolute path, scheme).
    ScopeDenied,
    /// The connection URL is malformed (empty path, NUL byte).
    InvalidUrl,
    /// The `db` was never loaded (or was already closed).
    NotLoaded,
    /// The number of `values` differs from the placeholders in `query`.
    BindMismatch,
    /// More bound values than `SqlState.max_params` allows.
    TooManyParameters,
    /// The driver rejected or failed the statement.
    QueryFailed,
    /// Persisting the database file failed.
    PersistFailed,
    /// Allocation failed.
    OutOfMemory,
};

/// One positional bind parameter or result cell. Untagged on the wire (`null`, number, string).
pub const Value = union(enum) {
    /// SQL `NULL`.
    null: void,
    /// 53-bit-safe integer.
    int: i53,
    /// Double-precision real.
    float: f64,
    /// UTF-8 text.
    text: []const u8,
    /// Raw bytes (Base64 or number array on the wire).
    blob: rpc.types.Bytes,

    /// Wire style: the bare JSON value.
    pub const json_union = rpc.types.UnionStyle.untagged;

    /// Copy whose text / blob bytes are owned by `allocator`.
    pub fn dupe(self: Value, allocator: Allocator) Allocator.Error!Value {
        return switch (self) {
            .text => |t| .{ .text = try allocator.dupe(u8, t) },
            .blob => |b| .{ .blob = .init(try allocator.dupe(u8, b.data)) },
            else => self,
        };
    }

    /// Frees bytes previously produced by `dupe` with the same allocator.
    pub fn free(self: Value, allocator: Allocator) void {
        switch (self) {
            .text => |t| allocator.free(t),
            .blob => |b| allocator.free(b.data),
            else => {},
        }
    }

    fn writeJson(self: Value, jw: anytype) !void {
        switch (self) {
            .null => try jw.write(null),
            .int => |i| try jw.write(i),
            .float => |f| try jw.write(f),
            .text => |t| try jw.write(t),
            .blob => |b| {
                try jw.beginArray();
                for (b.data) |byte| try jw.write(byte);
                try jw.endArray();
            },
        }
    }
};

/// Rows returned by `select`. Encodes as an array of `{ column: value }` objects.
pub const ResultSet = struct {
    /// Column names, in order.
    columns: []const []const u8 = &.{},
    /// One slice per row, each `columns.len` long.
    rows: []const []const Value = &.{},

    /// Frees a set built with `allocator` (unnecessary when that allocator is an arena).
    pub fn deinit(self: ResultSet, allocator: Allocator) void {
        for (self.columns) |c| allocator.free(c);
        allocator.free(self.columns);
        for (self.rows) |row| {
            for (row) |v| v.free(allocator);
            allocator.free(row);
        }
        allocator.free(self.rows);
    }

    /// Custom wire shape matching upstream `select`.
    pub fn jsonStringify(self: ResultSet, jw: anytype) !void {
        try jw.beginArray();
        for (self.rows) |row| {
            try jw.beginObject();
            for (self.columns, row) |col, v| {
                try jw.objectField(col);
                try v.writeJson(jw);
            }
            try jw.endObject();
        }
        try jw.endArray();
    }
};

/// Outcome of a write statement.
pub const ExecResult = struct {
    /// Rows inserted, updated or deleted.
    rows_affected: i53 = 0,
    /// Row id of the last insert, `0` when none.
    last_insert_id: i53 = 0,
};

/// Pluggable SQL engine. Connection ids are opaque to `SqlState`.
pub const SqlDriver = struct {
    /// Opaque pointer handed back to every vtable entry.
    ctx: ?*anyopaque = null,
    /// The engine implementation.
    vtable: *const VTable,

    /// The operations an engine must provide.
    pub const VTable = struct {
        /// Opens the database at the scoped `path` and returns a connection id.
        open: *const fn (ctx: ?*anyopaque, path: []const u8) SqlError!u32,
        /// Runs a write statement with already-validated positional values.
        execute: *const fn (ctx: ?*anyopaque, conn: u32, query: []const u8, values: []const Value) SqlError!ExecResult,
        /// Runs a query; the result set is allocated from `allocator`.
        select: *const fn (ctx: ?*anyopaque, conn: u32, allocator: Allocator, query: []const u8, values: []const Value) SqlError!ResultSet,
        /// Releases every resource of `conn`.
        close: *const fn (ctx: ?*anyopaque, conn: u32) void,
    };
};

/// Connection-URL allowlist. Fails closed on anything it does not recognise.
pub const SqlScope = struct {
    /// Exact URLs permitted (e.g. `"sqlite:app.db"`). When non-empty, nothing else is allowed.
    allow: []const []const u8 = &.{},
    /// With an empty `allow`, accept any relative `sqlite:` path without `..` segments.
    allow_relative_sqlite: bool = true,

    /// Validates `url` and returns the path part after `sqlite:`.
    pub fn check(self: SqlScope, url: []const u8) SqlError![]const u8 {
        const scheme = "sqlite:";
        if (!std.mem.startsWith(u8, url, scheme)) return error.ScopeDenied;
        const path = url[scheme.len..];
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidUrl;
        if (path[0] == '/' or path[0] == '\\' or (path.len >= 2 and path[1] == ':')) return error.ScopeDenied;
        var it = std.mem.tokenizeAny(u8, path, "/\\");
        while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return error.ScopeDenied;
        if (self.allow.len > 0) {
            for (self.allow) |a| if (std.mem.eql(u8, a, url)) return path;
            return error.ScopeDenied;
        }
        if (!self.allow_relative_sqlite) return error.ScopeDenied;
        return path;
    }
};

/// Placeholders `query` needs: the `?` count or the highest `$N`, ignoring quoted text.
pub fn placeholderCount(query: []const u8) usize {
    var qmarks: usize = 0;
    var max_n: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < query.len) : (i += 1) {
        const c = query[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '?') {
            qmarks += 1;
        } else if (c == '$') {
            var n: usize = 0;
            while (i + 1 < query.len and std.ascii.isDigit(query[i + 1])) : (i += 1)
                n = n *| 10 +| (query[i + 1] - '0');
            max_n = @max(max_n, n);
        }
    }
    return @max(qmarks, max_n);
}

/// State behind `plugin:sql`: the driver, the scope and the live connections.
pub const SqlState = struct {
    /// Owns the connection-table keys.
    allocator: Allocator,
    /// I/O implementation used for mutex synchronization.
    io: Io,
    /// The engine.
    driver: SqlDriver,
    /// Which URLs `load` accepts.
    scope: SqlScope = .{},
    /// Upper bound on bound values per statement.
    max_params: u16 = 999,
    /// Guards `conns` and serializes driver calls (lock order: `SqlState.mu` -> driver lock).
    mu: Io.Mutex = .init,
    /// Loaded URL → driver connection id.
    conns: std.StringHashMapUnmanaged(u32) = .empty,

    /// Creates state with no open connections.
    pub fn init(allocator: Allocator, io: Io, driver: SqlDriver, scope: SqlScope) SqlState {
        return .{ .allocator = allocator, .io = io, .driver = driver, .scope = scope };
    }

    /// Closes every connection and frees the table.
    pub fn deinit(self: *SqlState) void {
        self.closeAll();
        self.conns.deinit(self.allocator);
        self.* = undefined;
    }

    /// Opens `url` (idempotent) after the scope check.
    pub fn load(self: *SqlState, url: []const u8) SqlError!void {
        const path = try self.scope.check(url);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.conns.contains(url)) return;
        const key = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(key);
        try self.conns.ensureUnusedCapacity(self.allocator, 1);
        const id = try self.driver.vtable.open(self.driver.ctx, path);
        self.conns.putAssumeCapacity(key, id);
    }

    fn prepare(self: *SqlState, url: []const u8, query: []const u8, values: []const Value) SqlError!u32 {
        const id = self.conns.get(url) orelse return error.NotLoaded;
        if (values.len > self.max_params) return error.TooManyParameters;
        if (placeholderCount(query) != values.len) return error.BindMismatch;
        return id;
    }

    /// Runs a write statement on a loaded connection.
    pub fn execute(self: *SqlState, url: []const u8, query: []const u8, values: []const Value) SqlError!ExecResult {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const id = try self.prepare(url, query, values);
        return self.driver.vtable.execute(self.driver.ctx, id, query, values);
    }

    /// Runs a query on a loaded connection; rows are allocated from `allocator`.
    pub fn select(self: *SqlState, allocator: Allocator, url: []const u8, query: []const u8, values: []const Value) SqlError!ResultSet {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const id = try self.prepare(url, query, values);
        return self.driver.vtable.select(self.driver.ctx, id, allocator, query, values);
    }

    /// Closes one connection; `false` when it was not loaded.
    pub fn close(self: *SqlState, url: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const kv = self.conns.fetchRemove(url) orelse return false;
        self.driver.vtable.close(self.driver.ctx, kv.value);
        self.allocator.free(kv.key);
        return true;
    }

    /// Closes every connection.
    pub fn closeAll(self: *SqlState) void {
        _ = self.closeAllReturningHad();
    }

    /// Closes every connection and reports whether at least one was open.
    pub fn closeAllReturningHad(self: *SqlState) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const had = self.conns.count() > 0;
        var it = self.conns.iterator();
        while (it.next()) |e| {
            self.driver.vtable.close(self.driver.ctx, e.value_ptr.*);
            self.allocator.free(e.key_ptr.*);
        }
        self.conns.clearRetainingCapacity();
        return had;
    }
};

/// `plugin:sql|*` RPC command namespace (`Schema` key: `.sql`).
pub const Commands = struct {
    /// Every command in this namespace starts with this prefix.
    pub const rpc_prefix = "plugin:sql|";
    /// The state type `zts_rpc` resolves per app.
    pub const RpcState = SqlState;

    /// `plugin:sql|load` — opens a scoped database and returns its URL.
    pub fn load(ctx: *rpc.Ctx, state: *SqlState, args: struct { db: []const u8 }) SqlError![]const u8 {
        _ = ctx;
        try state.load(args.db);
        return args.db;
    }

    /// `plugin:sql|execute` — runs a write statement; returns `[rowsAffected, lastInsertId]`.
    pub fn execute(ctx: *rpc.Ctx, state: *SqlState, args: struct { db: []const u8, query: []const u8, values: []const Value = &.{} }) SqlError![2]i53 {
        _ = ctx;
        const r = try state.execute(args.db, args.query, args.values);
        return .{ r.rows_affected, r.last_insert_id };
    }

    /// `plugin:sql|select` — runs a query; returns one object per row.
    pub fn select(ctx: *rpc.Ctx, state: *SqlState, args: struct { db: []const u8, query: []const u8, values: []const Value = &.{} }) SqlError!ResultSet {
        return state.select(ctx.scratch, args.db, args.query, args.values);
    }

    /// `plugin:sql|close` — closes `db`, or every connection when omitted.
    pub fn close(ctx: *rpc.Ctx, state: *SqlState, args: struct { db: ?[]const u8 = null }) bool {
        _ = ctx;
        if (args.db) |db| return state.close(db);
        return state.closeAllReturningHad();
    }
};

/// Deterministic toy engine for tests and headless demos. Understands exactly:
/// `CREATE TABLE t (a, b)`, `INSERT INTO t VALUES (?, $2, NULL)`, `SELECT * FROM t`,
/// `DELETE FROM t`. Owns every stored byte; `deinit` releases everything.
pub const InMemorySqlDriver = if (builtin.is_test) struct {
    /// Allocator for tables, rows and cells.
    allocator: Allocator,
    /// Connection slots; `null` once closed.
    conns: std.ArrayList(?*Conn) = .empty,
    /// Connections opened over the driver's lifetime.
    opened: usize = 0,
    /// Connections currently open.
    open_count: usize = 0,

    const Table = struct {
        name: []u8,
        columns: [][]u8,
        rows: std.ArrayList([]Value) = .empty,
    };
    const Conn = struct { tables: std.ArrayList(Table) = .empty };

    /// Creates a driver with no connections.
    pub fn init(allocator: Allocator) InMemorySqlDriver {
        return .{ .allocator = allocator };
    }

    /// Closes any remaining connection and frees the slot list.
    pub fn deinit(self: *InMemorySqlDriver) void {
        for (self.conns.items, 0..) |c, i| if (c != null) closeImpl(self, @intCast(i));
        self.conns.deinit(self.allocator);
        self.* = undefined;
    }

    /// The `SqlDriver` view of `self`.
    pub fn driver(self: *InMemorySqlDriver) SqlDriver {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = SqlDriver.VTable{ .open = openImpl, .execute = executeImpl, .select = selectImpl, .close = closeImpl };

    fn cast(ctx: ?*anyopaque) *InMemorySqlDriver {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn openImpl(ctx: ?*anyopaque, path: []const u8) SqlError!u32 {
        _ = path;
        const self = cast(ctx);
        var free_slot: ?u32 = null;
        for (self.conns.items, 0..) |slot, i| {
            if (slot == null) {
                free_slot = @intCast(i);
                break;
            }
        }
        if (free_slot == null) try self.conns.ensureUnusedCapacity(self.allocator, 1);
        const conn = try self.allocator.create(Conn);
        conn.* = .{};
        self.opened += 1;
        self.open_count += 1;
        if (free_slot) |idx| {
            self.conns.items[idx] = conn;
            return idx;
        }
        self.conns.appendAssumeCapacity(conn);
        return @intCast(self.conns.items.len - 1);
    }

    fn closeImpl(ctx: ?*anyopaque, id: u32) void {
        const self = cast(ctx);
        const conn = self.conns.items[id] orelse return;
        for (conn.tables.items) |*t| self.freeTable(t);
        conn.tables.deinit(self.allocator);
        self.allocator.destroy(conn);
        self.conns.items[id] = null;
        self.open_count -= 1;
    }

    fn freeTable(self: *InMemorySqlDriver, t: *Table) void {
        for (t.rows.items) |row| self.freeRow(row);
        t.rows.deinit(self.allocator);
        for (t.columns) |c| self.allocator.free(c);
        self.allocator.free(t.columns);
        self.allocator.free(t.name);
    }

    fn freeRow(self: *InMemorySqlDriver, row: []Value) void {
        for (row) |v| v.free(self.allocator);
        self.allocator.free(row);
    }

    const max_tokens = 64;

    fn tokenize(query: []const u8, out: *[max_tokens][]const u8) SqlError![]const []const u8 {
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, query, " \t\r\n(),;");
        while (it.next()) |tok| : (n += 1) {
            if (n == max_tokens) return error.QueryFailed;
            out[n] = tok;
        }
        return out[0..n];
    }

    fn kw(tok: []const u8, word: []const u8) bool {
        return std.ascii.eqlIgnoreCase(tok, word);
    }

    fn findTable(self: *InMemorySqlDriver, id: u32, name: []const u8) SqlError!*Table {
        const conn = self.conns.items[id] orelse return error.NotLoaded;
        for (conn.tables.items) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return error.QueryFailed;
    }

    fn executeImpl(ctx: ?*anyopaque, id: u32, query: []const u8, values: []const Value) SqlError!ExecResult {
        const self = cast(ctx);
        const conn = self.conns.items[id] orelse return error.NotLoaded;
        var buf: [max_tokens][]const u8 = undefined;
        const t = try tokenize(query, &buf);
        if (t.len >= 4 and kw(t[0], "CREATE") and kw(t[1], "TABLE")) {
            const cols = try self.allocator.alloc([]u8, t.len - 3);
            var made: usize = 0;
            errdefer {
                for (cols[0..made]) |c| self.allocator.free(c);
                self.allocator.free(cols);
            }
            for (t[3..], cols) |src, *dst| {
                dst.* = try self.allocator.dupe(u8, src);
                made += 1;
            }
            const name = try self.allocator.dupe(u8, t[2]);
            errdefer self.allocator.free(name);
            try conn.tables.append(self.allocator, .{ .name = name, .columns = cols });
            return .{};
        }
        if (t.len >= 4 and kw(t[0], "INSERT") and kw(t[1], "INTO") and kw(t[3], "VALUES")) {
            const table = try self.findTable(id, t[2]);
            const cells = t[4..];
            if (cells.len != table.columns.len) return error.QueryFailed;
            const row = try self.allocator.alloc(Value, cells.len);
            var made: usize = 0;
            errdefer {
                for (row[0..made]) |v| v.free(self.allocator);
                self.allocator.free(row);
            }
            var next: usize = 0;
            for (cells, row) |cell, *dst| {
                const v: Value = if (std.mem.eql(u8, cell, "?")) blk: {
                    next += 1;
                    break :blk values[next - 1];
                } else if (cell[0] == '$') blk: {
                    const n = std.fmt.parseInt(usize, cell[1..], 10) catch return error.QueryFailed;
                    if (n == 0 or n > values.len) return error.QueryFailed;
                    break :blk values[n - 1];
                } else if (kw(cell, "NULL")) .null else return error.QueryFailed;
                dst.* = try v.dupe(self.allocator);
                made += 1;
            }
            try table.rows.append(self.allocator, row);
            return .{ .rows_affected = 1, .last_insert_id = @intCast(table.rows.items.len) };
        }
        if (t.len == 3 and kw(t[0], "DELETE") and kw(t[1], "FROM")) {
            const table = try self.findTable(id, t[2]);
            const n = table.rows.items.len;
            for (table.rows.items) |row| self.freeRow(row);
            table.rows.clearRetainingCapacity();
            return .{ .rows_affected = @intCast(n) };
        }
        return error.QueryFailed;
    }

    fn selectImpl(ctx: ?*anyopaque, id: u32, allocator: Allocator, query: []const u8, values: []const Value) SqlError!ResultSet {
        _ = values;
        const self = cast(ctx);
        var buf: [max_tokens][]const u8 = undefined;
        const t = try tokenize(query, &buf);
        if (!(t.len == 4 and kw(t[0], "SELECT") and std.mem.eql(u8, t[1], "*") and kw(t[2], "FROM")))
            return error.QueryFailed;
        const table = try self.findTable(id, t[3]);
        const cols = try allocator.alloc([]const u8, table.columns.len);
        @memset(cols, "");
        const rows = allocator.alloc([]const Value, table.rows.items.len) catch |e| {
            allocator.free(cols);
            return e;
        };
        @memset(rows, &.{});
        const rs: ResultSet = .{ .columns = cols, .rows = rows };
        errdefer rs.deinit(allocator);
        for (table.columns, cols) |src, *dst| dst.* = try allocator.dupe(u8, src);
        for (table.rows.items, rows) |src, *dst| {
            const row = try allocator.alloc(Value, src.len);
            @memset(row, .null);
            dst.* = row;
            for (src, row) |v, *out| out.* = try v.dupe(allocator);
        }
        return rs;
    }
} else struct {};

test {
    _ = @import("sql_parser.zig");
    _ = @import("sql_engine.zig");
    _ = @import("sql_engine_test.zig");
}

test "SqlScope fails closed on traversal, absolute paths, schemes and unlisted URLs" {
    const open: SqlScope = .{};
    try testing.expectEqualStrings("app.db", try open.check("sqlite:app.db"));
    try testing.expectEqualStrings("data/x.db", try open.check("sqlite:data/x.db"));
    try testing.expectError(error.ScopeDenied, open.check("sqlite:../x.db"));
    try testing.expectError(error.ScopeDenied, open.check("sqlite:a/..\\..\\x.db"));
    try testing.expectError(error.ScopeDenied, open.check("sqlite:/etc/passwd"));
    try testing.expectError(error.ScopeDenied, open.check("sqlite:C:\\x.db"));
    try testing.expectError(error.ScopeDenied, open.check("postgres://h/db"));
    try testing.expectError(error.InvalidUrl, open.check("sqlite:"));
    const listed: SqlScope = .{ .allow = &.{"sqlite:app.db"} };
    try testing.expectEqualStrings("app.db", try listed.check("sqlite:app.db"));
    try testing.expectError(error.ScopeDenied, listed.check("sqlite:other.db"));
    try testing.expectError(error.ScopeDenied, (SqlScope{ .allow_relative_sqlite = false }).check("sqlite:a.db"));
}

test "placeholderCount handles ?, $N and quoted text" {
    try testing.expectEqual(@as(usize, 2), placeholderCount("INSERT INTO t VALUES (?, ?)"));
    try testing.expectEqual(@as(usize, 3), placeholderCount("SELECT $3, $1"));
    try testing.expectEqual(@as(usize, 1), placeholderCount("SELECT '?', \"$9\", ?"));
}

test "SqlState: load, execute, select, bind checks, close, 0 leaks" {
    var mem = InMemorySqlDriver.init(testing.allocator);
    defer mem.deinit();
    var state = SqlState.init(testing.allocator, testing.io, mem.driver(), .{});
    state.max_params = 3;
    defer state.deinit();

    try testing.expectError(error.NotLoaded, state.execute("sqlite:a.db", "DELETE FROM t", &.{}));
    try testing.expectError(error.ScopeDenied, state.load("sqlite:../a.db"));
    try state.load("sqlite:a.db");
    try state.load("sqlite:a.db");
    try testing.expectEqual(@as(usize, 1), mem.open_count);

    _ = try state.execute("sqlite:a.db", "CREATE TABLE t (id, name, raw)", &.{});
    const r = try state.execute("sqlite:a.db", "INSERT INTO t VALUES ($1, $2, $3)", &.{ .{ .int = 7 }, .{ .text = "zig" }, .{ .blob = .init("\x01\x02") } });
    try testing.expectEqual(@as(i53, 1), r.rows_affected);
    try testing.expectError(error.BindMismatch, state.execute("sqlite:a.db", "INSERT INTO t VALUES (?, ?, NULL)", &.{.{ .int = 1 }}));
    try testing.expectError(error.TooManyParameters, state.execute("sqlite:a.db", "SELECT ?, ?, ?, ?", &.{ .null, .null, .null, .null }));

    const rs = try state.select(testing.allocator, "sqlite:a.db", "SELECT * FROM t", &.{});
    defer rs.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rs.rows.len);
    try testing.expectEqualStrings("zig", rs.rows[0][1].text);

    try testing.expect(state.close("sqlite:a.db"));
    try testing.expect(!state.close("sqlite:a.db"));
    try testing.expectEqual(@as(usize, 0), mem.open_count);
    try state.load("sqlite:b.db"); // left open on purpose: `deinit` must release it.
}

test "Commands over the wire: values decode, rows encode as objects" {
    var mem = InMemorySqlDriver.init(testing.allocator);
    defer mem.deinit();
    var state = SqlState.init(testing.allocator, testing.io, mem.driver(), .{ .allow = &.{"sqlite:app.db"} });
    defer state.deinit();

    const S = rpc.Schema(.{ .sql = Commands });
    var router = S.bind(.{ .sql = &state });
    const h = router.handler();
    const Case = struct { cmd: []const u8, body: []const u8, want: []const u8, ok: bool = true };
    const cases = [_]Case{
        .{ .cmd = "plugin:sql|load", .body = "{\"db\":\"sqlite:evil.db\"}", .want = "", .ok = false },
        .{ .cmd = "plugin:sql|load", .body = "{\"db\":\"sqlite:app.db\"}", .want = "\"sqlite:app.db\"" },
        .{ .cmd = "plugin:sql|execute", .body = "{\"db\":\"sqlite:app.db\",\"query\":\"CREATE TABLE t (a, b)\",\"values\":[]}", .want = "[0,0]" },
        .{ .cmd = "plugin:sql|execute", .body = "{\"db\":\"sqlite:app.db\",\"query\":\"INSERT INTO t VALUES ($1, $2)\",\"values\":[null,\"hi\"]}", .want = "[1,1]" },
        .{ .cmd = "plugin:sql|execute", .body = "{\"db\":\"sqlite:app.db\",\"query\":\"INSERT INTO t VALUES (?, ?)\",\"values\":[1]}", .want = "", .ok = false },
        .{ .cmd = "plugin:sql|select", .body = "{\"db\":\"sqlite:app.db\",\"query\":\"SELECT * FROM t\"}", .want = "[{\"a\":null,\"b\":\"hi\"}]" },
        .{ .cmd = "plugin:sql|close", .body = "{}", .want = "true" },
    };
    for (cases) |c| {
        var resp = h.invoke(testing.allocator, testing.io, c.cmd, c.body);
        defer resp.deinit();
        if (!c.ok) {
            try testing.expectEqual(@import("zts_core").IpcStatus.err, resp.status);
            continue;
        }
        try testing.expectEqual(@import("zts_core").IpcStatus.ok, resp.status);
        try testing.expectEqualStrings(c.want, resp.body.slice());
    }
    try testing.expectEqual(@as(usize, 0), mem.open_count);
}
