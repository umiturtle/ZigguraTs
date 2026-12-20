const std = @import("std");
const testing = std.testing;

const rpc = @import("zts_rpc");
const sql = @import("sql.zig");
const sql_parser = @import("sql_parser.zig");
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

    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{ .allow = &.{"sqlite:app.db"} });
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
        var s1 = SqlState.init(testing.allocator, testing.io, drv1.driver(), .{ .allow = &.{"sqlite:persist.db"} });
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
        var s2 = SqlState.init(testing.allocator, testing.io, drv2.driver(), .{ .allow = &.{"sqlite:persist.db"} });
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

    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{ .allow = &.{"sqlite::memory:"} });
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
    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{ .allow = &.{"sqlite::memory:"} });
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

test "SqlState + FileSqlDriver: concurrent multi-thread operations leak 0 bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{});
    defer state.deinit();

    try state.load("sqlite:shared.db");
    _ = try state.execute("sqlite:shared.db", "CREATE TABLE log (id INTEGER PRIMARY KEY, tid INTEGER, note TEXT)", &.{});

    const Worker = struct {
        fn run(st: *SqlState, tid: usize, failed: *std.atomic.Value(bool)) void {
            var url_buf: [32]u8 = undefined;
            const local_url = std.fmt.bufPrint(&url_buf, "sqlite:w{d}.db", .{tid}) catch {
                failed.store(true, .release);
                return;
            };
            st.load("sqlite:shared.db") catch {
                failed.store(true, .release);
                return;
            };
            st.load(local_url) catch {
                failed.store(true, .release);
                return;
            };
            _ = st.execute(local_url, "CREATE TABLE scratch (k INTEGER PRIMARY KEY, v TEXT)", &.{}) catch {
                failed.store(true, .release);
                return;
            };
            for (0..8) |i| {
                const pk: i53 = @intCast(tid * 100 + i + 1);
                _ = st.execute("sqlite:shared.db", "INSERT INTO log (id, tid, note) VALUES (?, ?, ?)", &.{
                    .{ .int = pk },
                    .{ .int = @intCast(tid) },
                    .{ .text = "init" },
                }) catch {
                    failed.store(true, .release);
                    return;
                };
                _ = st.execute("sqlite:shared.db", "UPDATE log SET note = 'done' WHERE id = ?", &.{.{ .int = pk }}) catch {
                    failed.store(true, .release);
                    return;
                };
                const rs = st.select(testing.allocator, "sqlite:shared.db", "SELECT note FROM log WHERE id = ?", &.{.{ .int = pk }}) catch {
                    failed.store(true, .release);
                    return;
                };
                defer rs.deinit(testing.allocator);
                if (rs.rows.len != 1 or !std.mem.eql(u8, rs.rows[0][0].text, "done")) {
                    failed.store(true, .release);
                    return;
                }
            }
            _ = st.close(local_url);
        }
    };

    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*th, tid| {
        th.* = try std.Thread.spawn(.{}, Worker.run, .{ &state, tid, &failed });
    }
    for (threads) |th| th.join();
    try testing.expect(!failed.load(.acquire));

    const total = try state.select(testing.allocator, "sqlite:shared.db", "SELECT id FROM log", &.{});
    defer total.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 32), total.rows.len);
}

fn createBlockedTemps(dir: std.Io.Dir, io: std.Io, prefix: []const u8, start_seq: u32) !void {
    var name_buf: [128]u8 = undefined;
    for (0..64) |i| {
        const seq = start_seq +% @as(u32, @intCast(i));
        const name = try std.fmt.bufPrint(&name_buf, "{s}.tmp.{d}", .{ prefix, seq });
        try dir.writeFile(io, .{ .sub_path = name, .data = "lock" });
    }
}

fn removeBlockedTemps(dir: std.Io.Dir, io: std.Io, prefix: []const u8, start_seq: u32) void {
    var name_buf: [128]u8 = undefined;
    for (0..64) |i| {
        const seq = start_seq +% @as(u32, @intCast(i));
        const name = std.fmt.bufPrint(&name_buf, "{s}.tmp.{d}", .{ prefix, seq }) catch continue;
        dir.deleteFile(io, name) catch {};
    }
}

test "FileSqlDriver: no-op DDL/DML and clean close perform zero file rewrites" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{ .allow = &.{"sqlite:noop.db"} });
    defer state.deinit();

    try state.load("sqlite:noop.db");
    _ = try state.execute("sqlite:noop.db", "CREATE TABLE items (id INTEGER PRIMARY KEY, v TEXT)", &.{});
    _ = try state.execute("sqlite:noop.db", "INSERT INTO items VALUES (1, 'keep')", &.{});

    const seq_before = drv.temp_seq;
    // Block all 64 next temp slots: any persist() call would fail with PersistFailed and advance temp_seq.
    try createBlockedTemps(tmp.dir, testing.io, "noop.db", seq_before);
    defer removeBlockedTemps(tmp.dir, testing.io, "noop.db", seq_before);

    _ = try state.execute("sqlite:noop.db", "CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY, v TEXT)", &.{});
    _ = try state.execute("sqlite:noop.db", "DROP TABLE IF EXISTS missing_tbl", &.{});
    const upd0 = try state.execute("sqlite:noop.db", "UPDATE items SET v = 'x' WHERE id = 999", &.{});
    try testing.expectEqual(@as(i53, 0), upd0.rows_affected);
    const del0 = try state.execute("sqlite:noop.db", "DELETE FROM items WHERE id = 999", &.{});
    try testing.expectEqual(@as(i53, 0), del0.rows_affected);
    const rs = try state.select(testing.allocator, "sqlite:noop.db", "SELECT v FROM items WHERE id = 1", &.{});
    defer rs.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rs.rows.len);

    try testing.expect(state.close("sqlite:noop.db"));
    try testing.expectEqual(seq_before, drv.temp_seq);
}

test "FileSqlDriver: persist failure rolls back in-memory DB to match disk with 0 leaks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{});
    defer state.deinit();

    try state.load("sqlite:rb.db");
    _ = try state.execute("sqlite:rb.db", "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)", &.{});
    _ = try state.execute("sqlite:rb.db", "INSERT INTO items VALUES (1, 'disk')", &.{});

    // Exhaust the 64 temp-file attempts on every subsequent persist().
    {
        const s = drv.temp_seq;
        try createBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        defer removeBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        try testing.expectError(error.PersistFailed, state.execute("sqlite:rb.db", "INSERT INTO items VALUES (2, 'bad')", &.{}));
    }
    {
        const s = drv.temp_seq;
        try createBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        defer removeBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        try testing.expectError(error.PersistFailed, state.execute("sqlite:rb.db", "UPDATE items SET name = 'bad' WHERE id = 1", &.{}));
    }
    {
        const s = drv.temp_seq;
        try createBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        defer removeBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        try testing.expectError(error.PersistFailed, state.execute("sqlite:rb.db", "DELETE FROM items", &.{}));
    }
    {
        const s = drv.temp_seq;
        try createBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        defer removeBlockedTemps(tmp.dir, testing.io, "rb.db", s);
        try testing.expectError(error.PersistFailed, state.execute("sqlite:rb.db", "DROP TABLE items", &.{}));
    }

    const rs = try state.select(testing.allocator, "sqlite:rb.db", "SELECT id, name FROM items", &.{});
    defer rs.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rs.rows.len);
    try testing.expectEqual(@as(i53, 1), rs.rows[0][0].int);
    try testing.expectEqualStrings("disk", rs.rows[0][1].text);

    // Also verify rollback when no file existed on disk yet.
    try state.load("sqlite:uncreated.db");
    const s2 = drv.temp_seq;
    try createBlockedTemps(tmp.dir, testing.io, "uncreated.db", s2);
    defer removeBlockedTemps(tmp.dir, testing.io, "uncreated.db", s2);
    try testing.expectError(error.PersistFailed, state.execute("sqlite:uncreated.db", "CREATE TABLE t (x INT)", &.{}));
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite:uncreated.db", "SELECT * FROM t", &.{}));
}

test "FileSqlDriver: rowid_index fast-path SELECT, PK vs non-PK UPDATE, and DELETE compaction" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{ .allow = &.{"sqlite::memory:"} });
    defer state.deinit();
    try state.load("sqlite::memory:");

    _ = try state.execute("sqlite::memory:", "CREATE TABLE pk (id INTEGER PRIMARY KEY, v TEXT)", &.{});
    _ = try state.execute("sqlite::memory:", "INSERT INTO pk VALUES (10, 'a'), (20, 'b'), (30, 'c'), (40, 'd')", &.{});

    // Fast-path SELECT (both column = param and literal = column), plus float/null/text edge cases.
    {
        const rs1 = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE id = ?", &.{.{ .int = 30 }});
        defer rs1.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), rs1.rows.len);
        try testing.expectEqualStrings("c", rs1.rows[0][0].text);

        const rs2 = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE 20 = id", &.{});
        defer rs2.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), rs2.rows.len);
        try testing.expectEqualStrings("b", rs2.rows[0][0].text);

        const rs_f = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE id = 20.0", &.{});
        defer rs_f.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), rs_f.rows.len);

        const rs_n = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE id = NULL", &.{});
        defer rs_n.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), rs_n.rows.len);

        const rs_t = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE id = '10'", &.{});
        defer rs_t.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), rs_t.rows.len);
    }

    // PK UPDATE conflict vs valid PK update vs non-PK bulk update.
    try testing.expectError(error.QueryFailed, state.execute("sqlite::memory:", "UPDATE pk SET id = 10 WHERE id = 20", &.{}));
    _ = try state.execute("sqlite::memory:", "UPDATE pk SET id = 25, v = 'b2' WHERE id = 20", &.{});
    _ = try state.execute("sqlite::memory:", "UPDATE pk SET v = 'bulk' WHERE id >= 30", &.{});

    // DELETE compaction reindexes remaining rows accurately.
    const del = try state.execute("sqlite::memory:", "DELETE FROM pk WHERE id = 10 OR id = 30", &.{});
    try testing.expectEqual(@as(i53, 2), del.rows_affected);

    const r25 = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE id = 25", &.{});
    defer r25.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r25.rows.len);
    try testing.expectEqualStrings("b2", r25.rows[0][0].text);

    const r40 = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE id = 40", &.{});
    defer r40.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r40.rows.len);
    try testing.expectEqualStrings("bulk", r40.rows[0][0].text);

    const r10 = try state.select(testing.allocator, "sqlite::memory:", "SELECT v FROM pk WHERE id = 10", &.{});
    defer r10.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r10.rows.len);
}

test "sql_parser + FileSqlDriver: recursion depth cap (>64), LIMIT/OFFSET bounds, and :memory: slot reuse" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{ .allow = &.{"sqlite::memory:"} });
    defer state.deinit();

    // Repeated :memory: open/close cycles must reuse slot 0 without growing drv.conns.
    for (0..50) |_| {
        try state.load("sqlite::memory:");
        _ = try state.execute("sqlite::memory:", "CREATE TABLE t (a INT)", &.{});
        _ = try state.execute("sqlite::memory:", "INSERT INTO t VALUES (1)", &.{});
        try testing.expect(state.close("sqlite::memory:"));
        try testing.expectEqual(@as(usize, 1), drv.conns.items.len);
    }

    try state.load("sqlite::memory:");
    _ = try state.execute("sqlite::memory:", "CREATE TABLE t (a INT)", &.{});
    _ = try state.execute("sqlite::memory:", "INSERT INTO t VALUES (1)", &.{});

    // Depth 64 nested parens and NOT succeed; depth 65 fails parser (Syntax) & engine (QueryFailed).
    var q_buf: [512]u8 = undefined;
    {
        const prefix = "SELECT a FROM t WHERE ";
        @memcpy(q_buf[0..prefix.len], prefix);
        var pos = prefix.len;
        @memset(q_buf[pos .. pos + 64], '(');
        pos += 64;
        const mid = "1";
        @memcpy(q_buf[pos .. pos + mid.len], mid);
        pos += mid.len;
        @memset(q_buf[pos .. pos + 64], ')');
        pos += 64;
        const ok_rs = try state.select(testing.allocator, "sqlite::memory:", q_buf[0..pos], &.{});
        ok_rs.deinit(testing.allocator);

        pos = prefix.len;
        @memset(q_buf[pos .. pos + 65], '(');
        pos += 65;
        @memcpy(q_buf[pos .. pos + mid.len], mid);
        pos += mid.len;
        @memset(q_buf[pos .. pos + 65], ')');
        pos += 65;
        var pa: std.heap.ArenaAllocator = .init(testing.allocator);
        defer pa.deinit();
        try testing.expectError(error.Syntax, sql_parser.parse(pa.allocator(), q_buf[0..pos]));
        try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", q_buf[0..pos], &.{}));
    }
    {
        const prefix = "SELECT a FROM t WHERE ";
        @memcpy(q_buf[0..prefix.len], prefix);
        var pos = prefix.len;
        for (0..64) |_| {
            @memcpy(q_buf[pos .. pos + 4], "NOT ");
            pos += 4;
        }
        q_buf[pos] = '0';
        pos += 1;
        const ok_not = try state.select(testing.allocator, "sqlite::memory:", q_buf[0..pos], &.{});
        ok_not.deinit(testing.allocator);

        @memcpy(q_buf[pos - 1 .. pos + 4], "NOT 0");
        pos += 4;
        var pa: std.heap.ArenaAllocator = .init(testing.allocator);
        defer pa.deinit();
        try testing.expectError(error.Syntax, sql_parser.parse(pa.allocator(), q_buf[0..pos]));
        try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", q_buf[0..pos], &.{}));
    }
    // Predicate (cmp / IS NULL / LIKE) counts toward max_expr_depth in parser too:
    // 63 chained NOTs + predicate (depth 64) succeeds; 64 chained NOTs + predicate fails parse with Syntax.
    for ([_][]const u8{ "a = 1", "a IS NULL", "a LIKE 'x%'" }) |pred| {
        const prefix = "SELECT a FROM t WHERE ";
        @memcpy(q_buf[0..prefix.len], prefix);
        var pos = prefix.len;
        for (0..63) |_| {
            @memcpy(q_buf[pos .. pos + 4], "NOT ");
            pos += 4;
        }
        @memcpy(q_buf[pos .. pos + pred.len], pred);
        const ok_rs = try state.select(testing.allocator, "sqlite::memory:", q_buf[0 .. pos + pred.len], &.{});
        ok_rs.deinit(testing.allocator);

        var pos64 = prefix.len;
        for (0..64) |_| {
            @memcpy(q_buf[pos64 .. pos64 + 4], "NOT ");
            pos64 += 4;
        }
        @memcpy(q_buf[pos64 .. pos64 + pred.len], pred);
        var pa: std.heap.ArenaAllocator = .init(testing.allocator);
        defer pa.deinit();
        try testing.expectError(error.Syntax, sql_parser.parse(pa.allocator(), q_buf[0 .. pos64 + pred.len]));
        try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", q_buf[0 .. pos64 + pred.len], &.{}));
    }

    // Negative / oversized / non-integer LIMIT and OFFSET.
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT a FROM t LIMIT -1", &.{}));
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT a FROM t LIMIT 1 OFFSET -1", &.{}));
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT a FROM t LIMIT 99999999999999999999", &.{}));
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT a FROM t LIMIT ?", &.{.{ .int = -5 }}));
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT a FROM t LIMIT ?", &.{.{ .float = 1.5 }}));
    try testing.expectError(error.QueryFailed, state.select(testing.allocator, "sqlite::memory:", "SELECT a FROM t LIMIT 1 OFFSET ?", &.{.{ .int = -2 }}));
}

test "FileSqlDriver: rollbackDb reload failure poisons Db without overwriting valid/existing disk file, and UPDATE blocks maxInt(i53)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. UPDATE PK to std.math.maxInt(i53) is rejected, keeping auto-ID INSERT working.
    {
        var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
        defer drv.deinit();
        var state = SqlState.init(testing.allocator, testing.io, drv.driver(), .{ .allow = &.{"sqlite:pk.db"} });
        defer state.deinit();
        try state.load("sqlite:pk.db");
        _ = try state.execute("sqlite:pk.db", "CREATE TABLE items (id INTEGER PRIMARY KEY, v TEXT)", &.{});
        _ = try state.execute("sqlite:pk.db", "INSERT INTO items (id, v) VALUES (1, 'a')", &.{});
        try testing.expectError(error.QueryFailed, state.execute("sqlite:pk.db", "UPDATE items SET id = ?", &.{.{ .int = std.math.maxInt(i53) }}));
        const r = try state.execute("sqlite:pk.db", "INSERT INTO items (v) VALUES ('b')", &.{});
        try testing.expectEqual(@as(i53, 2), r.last_insert_id);
    }

    // 2. When persist() AND rollbackDb() reload both fail, Db becomes poisoned (refuses later execute/select/close writes).
    {
        var drv1 = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
        defer drv1.deinit();
        var s1 = SqlState.init(testing.allocator, testing.io, drv1.driver(), .{ .allow = &.{"sqlite:poison.db"} });
        defer s1.deinit();
        try s1.load("sqlite:poison.db");
        _ = try s1.execute("sqlite:poison.db", "CREATE TABLE items (id INTEGER PRIMARY KEY, v TEXT)", &.{});
        _ = try s1.execute("sqlite:poison.db", "INSERT INTO items VALUES (1, 'ok')", &.{});
        _ = s1.close("sqlite:poison.db");
    }

    {
        var drv2 = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
        defer drv2.deinit();
        var s2 = SqlState.init(testing.allocator, testing.io, drv2.driver(), .{ .allow = &.{"sqlite:poison.db"} });
        defer s2.deinit();
        try s2.load("sqlite:poison.db");

        // Replace on-disk file with corrupt sentinel bytes so reload fails, and block 64 tmp names so persist fails.
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "poison.db", .data = "SENTINEL-UNTOUCHED" });
        const start_seq = drv2.temp_seq;
        var names: [64][32]u8 = undefined;
        var name_slices: [64][]const u8 = undefined;
        for (0..64) |i| {
            name_slices[i] = try std.fmt.bufPrint(&names[i], "poison.db.tmp.{d}", .{start_seq +% @as(u32, @intCast(i))});
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name_slices[i], .data = "lock" });
        }
        errdefer for (name_slices) |nm| tmp.dir.deleteFile(testing.io, nm) catch {};

        try testing.expectError(error.PersistFailed, s2.execute("sqlite:poison.db", "UPDATE items SET v = 'new' WHERE id = 1", &.{}));

        // Remove temp blockers; poisoned Db must still refuse execute, select, re-open, and skip persist on close.
        for (name_slices) |nm| tmp.dir.deleteFile(testing.io, nm) catch {};
        try testing.expectError(error.PersistFailed, s2.execute("sqlite:poison.db", "INSERT INTO items VALUES (2, 'x')", &.{}));
        try testing.expectError(error.PersistFailed, s2.select(testing.allocator, "sqlite:poison.db", "SELECT * FROM items", &.{}));
        _ = s2.close("sqlite:poison.db");

        const disk = try tmp.dir.readFileAlloc(testing.io, "poison.db", testing.allocator, .limited(256));
        defer testing.allocator.free(disk);
        try testing.expectEqualStrings("SENTINEL-UNTOUCHED", disk);
    }
}

test "FileSqlDriver: equivalent relative paths share one Db instance" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var drv = FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    const d = drv.driver();
    const a = try d.vtable.open(d.ctx, "app.db");
    const b = try d.vtable.open(d.ctx, "./app.db");
    const c = try d.vtable.open(d.ctx, "sub//../app.db");
    const other = try d.vtable.open(d.ctx, "other.db");
    try testing.expect(a != b and b != c and a != other);

    _ = try d.vtable.execute(d.ctx, a, "CREATE TABLE t (x INT)", &.{});
    _ = try d.vtable.execute(d.ctx, b, "INSERT INTO t VALUES (7)", &.{});
    // The write through `b` is visible through `c`: one shared table, not diverging copies.
    var rs = try d.vtable.select(d.ctx, c, testing.allocator, "SELECT x FROM t", &.{});
    defer rs.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rs.rows.len);
    try testing.expectEqual(@as(i53, 7), rs.rows[0][0].int);
    // `other.db` is a different file and stays empty of that table.
    try testing.expectError(error.QueryFailed, d.vtable.select(d.ctx, other, testing.allocator, "SELECT x FROM t", &.{}));
    for ([_]u32{ a, b, c, other }) |id| d.vtable.close(d.ctx, id);
}

test "sql_parser: left subtree height counts toward max_expr_depth for OR/AND chains" {
    var pa: std.heap.ArenaAllocator = .init(testing.allocator);
    defer pa.deinit();
    const a = pa.allocator();
    const Case = struct { left: []const u8, op: []const u8, ok_chain: usize };
    // `left` has operator height 2, so at most 62 chained operators still fit in 64 levels.
    const cases = [_]Case{
        .{ .left = "a = 1 AND b = 2", .op = " OR c = 3", .ok_chain = 62 },
        .{ .left = "(a = 1 OR b = 2)", .op = " AND c = 3", .ok_chain = 62 },
    };
    for (cases) |c| {
        for ([_]usize{ c.ok_chain, c.ok_chain + 1, 64 }) |n| {
            var aw: std.Io.Writer.Allocating = .init(testing.allocator);
            defer aw.deinit();
            try aw.writer.print("SELECT a FROM t WHERE {s}", .{c.left});
            for (0..n) |_| try aw.writer.writeAll(c.op);
            const res = sql_parser.parse(a, aw.written());
            if (n <= c.ok_chain) _ = try res else try testing.expectError(error.Syntax, res);
        }
    }
}

test "FileSqlDriver.sqlPathsEqual: Windows is ASCII case-insensitive, POSIX is case-sensitive" {
    try testing.expect(FileSqlDriver.sqlPathsEqual(.windows, "app.db", "App.DB"));
    try testing.expect(FileSqlDriver.sqlPathsEqual(.windows, "app.db", "app.db"));
    try testing.expect(!FileSqlDriver.sqlPathsEqual(.windows, "app.db", "app2.db"));
    try testing.expect(!FileSqlDriver.sqlPathsEqual(.posix, "app.db", "App.DB"));
    try testing.expect(FileSqlDriver.sqlPathsEqual(.posix, "app.db", "app.db"));
}
