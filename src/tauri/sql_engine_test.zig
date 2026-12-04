const std = @import("std");
const testing = std.testing;

const rpc = @import("zts_rpc");
const sql = @import("sql.zig");
const FileSqlDriver = sql.FileSqlDriver;
const SqlState = sql.SqlState;
const SqlScope = sql.SqlScope;
const Commands = sql.Commands;
const Value = sql.Value;

test "FileSqlDriver: full CRUD, WHERE/ORDER/LIMIT/OFFSET, binds, and string escaping" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();

    var state = SqlState.init(testing.allocator, drv.driver(), .{ .allow = &.{"sqlite:app.db"} });
    defer state.deinit();

    try state.load("sqlite:app.db");

    _ = try state.execute(
        "sqlite:app.db",
        "CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, score REAL, note TEXT);",
        &.{},
    );
    // IF NOT EXISTS succeeds idempotently; without it fails on duplicate.
    _ = try state.execute("sqlite:app.db", "CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY);", &.{});
    try testing.expectError(error.QueryFailed, state.execute("sqlite:app.db", "CREATE TABLE items (id INT);", &.{}));

    const r1 = try state.execute(
        "sqlite:app.db",
        "INSERT INTO items (name, score, note) VALUES (?, $2, 'O''Reilly, Inc.')",
        &.{ .{ .text = "Alpha" }, .{ .float = 9.5 } },
    );
    try testing.expectEqual(@as(i53, 1), r1.rows_affected);
    try testing.expectEqual(@as(i53, 1), r1.last_insert_id);

    const r2 = try state.execute(
        "sqlite:app.db",
        "INSERT INTO items (name, score, note) VALUES (?, ?, NULL)",
        &.{ .{ .text = "Beta" }, .{ .float = 4.0 } },
    );
    try testing.expectEqual(@as(i53, 2), r2.last_insert_id);

    const r3 = try state.execute(
        "sqlite:app.db",
        "INSERT INTO items (name, score, note) VALUES ('Gamma', 7.25, 'alpha-tag')",
        &.{},
    );
    try testing.expectEqual(@as(i53, 3), r3.last_insert_id);

    // SELECT with WHERE (OR/AND/NOT/LIKE/IS NOT NULL), ORDER BY DESC, LIMIT/OFFSET.
    var rs = try state.select(
        testing.allocator,
        "sqlite:app.db",
        "SELECT name, score, note FROM items WHERE (score >= ? AND note IS NOT NULL) OR name LIKE 'b%' ORDER BY score DESC LIMIT 2 OFFSET 0",
        &.{.{ .float = 7.0 }},
    );
    defer rs.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), rs.rows.len);
    try testing.expectEqualStrings("Alpha", rs.rows[0][0].text);
    try testing.expectEqualStrings("O'Reilly, Inc.", rs.rows[0][2].text);
    try testing.expectEqualStrings("Gamma", rs.rows[1][0].text);

    // OFFSET skips top row.
    var rs_off = try state.select(
        testing.allocator,
        "sqlite:app.db",
        "SELECT name FROM items ORDER BY score ASC LIMIT 1 OFFSET 1",
        &.{},
    );
    defer rs_off.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rs_off.rows.len);
    try testing.expectEqualStrings("Gamma", rs_off.rows[0][0].text);

    // IS NULL predicate.
    var rs_null = try state.select(testing.allocator, "sqlite:app.db", "SELECT name FROM items WHERE note IS NULL", &.{});
    defer rs_null.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rs_null.rows.len);
    try testing.expectEqualStrings("Beta", rs_null.rows[0][0].text);

    // UPDATE with WHERE and bind params.
    const upd = try state.execute(
        "sqlite:app.db",
        "UPDATE items SET score = ?, note = 'updated' WHERE name = ?",
        &.{ .{ .float = 10.0 }, .{ .text = "Beta" } },
    );
    try testing.expectEqual(@as(i53, 1), upd.rows_affected);

    // DELETE with WHERE.
    const del = try state.execute("sqlite:app.db", "DELETE FROM items WHERE name = 'Gamma'", &.{});
    try testing.expectEqual(@as(i53, 1), del.rows_affected);

    var after = try state.select(testing.allocator, "sqlite:app.db", "SELECT name, score FROM items ORDER BY score DESC", &.{});
    defer after.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), after.rows.len);
    try testing.expectEqualStrings("Beta", after.rows[0][0].text);
    try testing.expectEqual(@as(f64, 10.0), after.rows[0][1].float);

    // DROP TABLE IF EXISTS.
    _ = try state.execute("sqlite:app.db", "DROP TABLE items", &.{});
    _ = try state.execute("sqlite:app.db", "DROP TABLE IF EXISTS items", &.{});
    try testing.expectError(error.QueryFailed, state.execute("sqlite:app.db", "DROP TABLE items", &.{}));
}

test "FileSqlDriver: persists atomically to disk across close and separate driver instances" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var drv1 = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
        defer drv1.deinit();
        var s1 = SqlState.init(testing.allocator, drv1.driver(), .{ .allow = &.{"sqlite:persist.db"} });
        defer s1.deinit();
        try s1.load("sqlite:persist.db");
        _ = try s1.execute("sqlite:persist.db", "CREATE TABLE kv (k TEXT, v INT, raw BLOB)", &.{});
        _ = try s1.execute(
            "sqlite:persist.db",
            "INSERT INTO kv VALUES (?, ?, ?)",
            &.{ .{ .text = "answer" }, .{ .int = 42 }, .{ .blob = .init(&.{ 1, 2, 3 }) } },
        );
        try testing.expect(s1.close("sqlite:persist.db"));
    }

    // Reopen from a brand-new FileSqlDriver instance.
    {
        var drv2 = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
        defer drv2.deinit();
        var s2 = SqlState.init(testing.allocator, drv2.driver(), .{ .allow = &.{"sqlite:persist.db"} });
        defer s2.deinit();
        try s2.load("sqlite:persist.db");
        var rs = try s2.select(testing.allocator, "sqlite:persist.db", "SELECT k, v, raw FROM kv WHERE v = ?", &.{.{ .int = 42 }});
        defer rs.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), rs.rows.len);
        try testing.expectEqualStrings("answer", rs.rows[0][0].text);
        try testing.expectEqual(@as(i53, 42), rs.rows[0][1].int);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, rs.rows[0][2].blob.data);
    }
}

test "FileSqlDriver: :memory: stays purely in-memory and works through RPC Commands" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();

    var state = SqlState.init(testing.allocator, drv.driver(), .{ .allow = &.{"sqlite::memory:"} });
    defer state.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = rpc.Ctx.init(testing.io, arena.allocator());

    const handle = try Commands.load(&ctx, &state, .{ .db = "sqlite::memory:" });
    try testing.expectEqualStrings("sqlite::memory:", handle);
    _ = try Commands.execute(&ctx, &state, .{ .db = handle, .query = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)" });
    const ins = try Commands.execute(&ctx, &state, .{
        .db = handle,
        .query = "INSERT INTO notes (body) VALUES ($1)",
        .values = &.{.{ .text = "hello" }},
    });
    try testing.expectEqual(@as(i53, 1), ins[0]);
    try testing.expectEqual(@as(i53, 1), ins[1]);

    const rs = try Commands.select(&ctx, &state, .{ .db = handle, .query = "SELECT body FROM notes WHERE NOT (body = 'other')" });
    try testing.expectEqual(@as(usize, 1), rs.rows.len);
    try testing.expectEqualStrings("hello", rs.rows[0][0].text);
    try testing.expect(Commands.close(&ctx, &state, .{ .db = handle }));

    // Confirm nothing was created on disk for :memory: (portable across POSIX and Windows NTFS).
    var it = tmp.dir.iterate();
    try testing.expect((try it.next(testing.io)) == null);
}

test "FileSqlDriver: rejects missing tables, unknown columns, and malformed SQL cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    var state = SqlState.init(testing.allocator, drv.driver(), .{ .allow = &.{"sqlite::memory:"} });
    defer state.deinit();
    try state.load("sqlite::memory:");

    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT * FROM nope", &.{}));
    try testing.expectError(error.QueryFailed, state.execute("sqlite::memory:", "NOT VALID SQL AT ALL", &.{}));
    _ = try state.execute("sqlite::memory:", "CREATE TABLE t (a INT)", &.{});
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT unknown_col FROM t", &.{}));
    try testing.expectError(error.BindMismatch, state.execute("sqlite::memory:", "INSERT INTO t VALUES (?)", &.{}));

    _ = try state.execute("sqlite::memory:", "CREATE TABLE pk (id INTEGER PRIMARY KEY, v TEXT)", &.{});
    _ = try state.execute("sqlite::memory:", "INSERT INTO pk (id, v) VALUES (1, 'a'), (2, 'b')", &.{});
    try testing.expectError(error.QueryFailed, state.execute("sqlite::memory:", "UPDATE pk SET id = 1 WHERE id = 2", &.{}));
    try testing.expectError(error.QueryFailed, state.execute("sqlite::memory:", "UPDATE pk SET id = 99", &.{}));
}
