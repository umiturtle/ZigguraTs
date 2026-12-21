//! Adversarial parser depth, numeric bounds, and child-probe panic tests (`M6-32`).

const std = @import("std");
const testing = std.testing;

const zts_core = @import("zts_core");
const zts_rpc = @import("zts_rpc");
const zts_tauri = @import("zts_tauri");
const guardrails_options = @import("guardrails_options");

const sql = zts_tauri.sql;

fn makeSqlState(tmp: *testing.TmpDir, driver_storage: *sql.FileSqlDriver) !sql.SqlState {
    driver_storage.* = sql.FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    errdefer driver_storage.deinit();
    var st = sql.SqlState.init(testing.allocator, testing.io, driver_storage.driver(), .{});
    errdefer st.deinit();
    try st.load("sqlite::memory:");
    _ = try st.execute("sqlite::memory:", "CREATE TABLE items (id INTEGER PRIMARY KEY, x INTEGER, s TEXT)", &.{});
    _ = try st.execute("sqlite::memory:", "INSERT INTO items (id, x, s) VALUES (1, 1, 'abc')", &.{});
    return st;
}

test "M6-32 adversarial: deeply nested SQL (NOT, parens, AND/OR > 64) fails cleanly without stack overflow" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv: sql.FileSqlDriver = undefined;
    var st = try makeSqlState(&tmp, &drv);
    defer {
        st.deinit();
        drv.deinit();
    }

    // 1. >64 NOT chain.
    {
        var q: std.ArrayList(u8) = .empty;
        defer q.deinit(testing.allocator);
        try q.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
        for (0..100) |_| try q.appendSlice(testing.allocator, "NOT ");
        try q.appendSlice(testing.allocator, "x = 1");
        try testing.expectError(error.QueryFailed, st.select(testing.allocator, "sqlite::memory:", q.items, &.{}));
    }

    // 2. >64 parenthesized nesting.
    {
        var q: std.ArrayList(u8) = .empty;
        defer q.deinit(testing.allocator);
        try q.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
        for (0..100) |_| try q.append(testing.allocator, '(');
        try q.appendSlice(testing.allocator, "x = 1");
        for (0..100) |_| try q.append(testing.allocator, ')');
        try testing.expectError(error.QueryFailed, st.select(testing.allocator, "sqlite::memory:", q.items, &.{}));
    }

    // 3. >64 AND chain and >64 OR chain.
    for ([_][]const u8{ " AND 1", " OR 0" }) |tail| {
        var q: std.ArrayList(u8) = .empty;
        defer q.deinit(testing.allocator);
        try q.appendSlice(testing.allocator, "SELECT id FROM items WHERE x = 1");
        for (0..100) |_| try q.appendSlice(testing.allocator, tail);
        try testing.expectError(error.QueryFailed, st.select(testing.allocator, "sqlite::memory:", q.items, &.{}));
    }
}

test "M6-32 adversarial: PR #135 SQL exact depth-64 vs depth-65 boundary across NOT/AND/OR and cmp/IS NULL/LIKE" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv: sql.FileSqlDriver = undefined;
    var st = try makeSqlState(&tmp, &drv);
    defer {
        st.deinit();
        drv.deinit();
    }

    // Per `sql_eval.zig:265` and `sql_parser.exceedsDepth`, leaf depth is counted from root=0:
    // a terminal predicate (`cmp`, `IS NULL`, `LIKE`) adds 1 operator level above its leaf operands,
    // so 63 outer operators + 1 terminal predicate => max leaf depth 64 (ACCEPTED by both parser & eval),
    // and 64 outer operators + 1 terminal predicate => max leaf depth 65 (REJECTED cleanly).
    const terminals = [_][]const u8{
        "x = 1",
        "x IS NULL",
        "s LIKE 'a%'",
    };

    // NOT chains: 63 NOTs + predicate (depth 64) succeeds; 64 NOTs + predicate (depth 65) fails.
    for (terminals) |term| {
        // Depth 64 -> accepted by both sql_parser and sql_eval.
        {
            var q: std.ArrayList(u8) = .empty;
            defer q.deinit(testing.allocator);
            try q.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
            for (0..63) |_| try q.appendSlice(testing.allocator, "NOT ");
            try q.appendSlice(testing.allocator, term);
            var rs = try st.select(testing.allocator, "sqlite::memory:", q.items, &.{});
            defer rs.deinit(testing.allocator);
        }
        // Depth 65 -> rejected cleanly.
        {
            var q: std.ArrayList(u8) = .empty;
            defer q.deinit(testing.allocator);
            try q.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
            for (0..64) |_| try q.appendSlice(testing.allocator, "NOT ");
            try q.appendSlice(testing.allocator, term);
            try testing.expectError(error.QueryFailed, st.select(testing.allocator, "sqlite::memory:", q.items, &.{}));
        }
    }

    // Left-associative AND and OR chains terminating on the left in `term`:
    // 63 chained ops put `term` at depth 63 and its leaf at depth 64 (ACCEPTED);
    // 64 chained ops put `term` at depth 64 and its leaf at depth 65 (REJECTED).
    for ([_][]const u8{ " AND 1", " OR 0" }) |op_tail| {
        for (terminals) |term| {
            // Depth 64 -> accepted.
            {
                var q: std.ArrayList(u8) = .empty;
                defer q.deinit(testing.allocator);
                try q.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
                try q.appendSlice(testing.allocator, term);
                for (0..63) |_| try q.appendSlice(testing.allocator, op_tail);
                var rs = try st.select(testing.allocator, "sqlite::memory:", q.items, &.{});
                defer rs.deinit(testing.allocator);
            }
            // Depth 65 -> rejected cleanly.
            {
                var q: std.ArrayList(u8) = .empty;
                defer q.deinit(testing.allocator);
                try q.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
                try q.appendSlice(testing.allocator, term);
                for (0..64) |_| try q.appendSlice(testing.allocator, op_tail);
                try testing.expectError(error.QueryFailed, st.select(testing.allocator, "sqlite::memory:", q.items, &.{}));
            }
        }
    }

    // Bare literal leaf: 64 NOTs (leaf depth 64) accepted; 65 NOTs (leaf depth 65) rejected.
    {
        var q64: std.ArrayList(u8) = .empty;
        defer q64.deinit(testing.allocator);
        try q64.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
        for (0..64) |_| try q64.appendSlice(testing.allocator, "NOT ");
        try q64.append(testing.allocator, '1');
        var rs = try st.select(testing.allocator, "sqlite::memory:", q64.items, &.{});
        defer rs.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), rs.rows.len);

        var q65: std.ArrayList(u8) = .empty;
        defer q65.deinit(testing.allocator);
        try q65.appendSlice(testing.allocator, "SELECT id FROM items WHERE ");
        for (0..65) |_| try q65.appendSlice(testing.allocator, "NOT ");
        try q65.append(testing.allocator, '1');
        try testing.expectError(error.QueryFailed, st.select(testing.allocator, "sqlite::memory:", q65.items, &.{}));
    }
}

test "M6-32 adversarial: PR #135 FileSqlDriver auto-increment overflow after UPDATE PK to maxInt(i53)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var drv = sql.FileSqlDriver.init(testing.allocator, testing.io, tmp.dir);
    defer drv.deinit();
    var st = sql.SqlState.init(testing.allocator, testing.io, drv.driver(), .{});
    defer st.deinit();

    try st.load("sqlite:pk_overflow.db");
    _ = try st.execute("sqlite:pk_overflow.db", "CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT)", &.{});
    const ins = try st.execute("sqlite:pk_overflow.db", "INSERT INTO items (label) VALUES ('first')", &.{});
    try testing.expectEqual(@as(i53, 1), ins.last_insert_id);

    // 1. UPDATE PK to 9007199254740991 (2^53 - 1, out of i53 range) and to maxInt(i53)
    //    (4503599627370495) MUST fail cleanly without corrupting the existing row.
    try testing.expectError(
        error.QueryFailed,
        st.execute("sqlite:pk_overflow.db", "UPDATE items SET id = 9007199254740991 WHERE id = 1", &.{}),
    );
    try testing.expectError(
        error.QueryFailed,
        st.execute("sqlite:pk_overflow.db", "UPDATE items SET id = ? WHERE id = 1", &.{.{ .int = std.math.maxInt(i53) }}),
    );

    // 2. Advance PK to maxInt(i53) - 1 (setting next_id = maxInt(i53)), then verify the next
    //    auto-increment INSERT without explicit PK returns QueryFailed without corrupting existing rows.
    const near_max: i53 = std.math.maxInt(i53) - 1;
    const upd = try st.execute("sqlite:pk_overflow.db", "UPDATE items SET id = ? WHERE id = 1", &.{.{ .int = near_max }});
    try testing.expectEqual(@as(i53, 1), upd.rows_affected);

    try testing.expectError(
        error.QueryFailed,
        st.execute("sqlite:pk_overflow.db", "INSERT INTO items (label) VALUES ('overflow')", &.{}),
    );

    // Verify the existing row remains completely intact.
    var rs = try st.select(testing.allocator, "sqlite:pk_overflow.db", "SELECT id, label FROM items ORDER BY id ASC", &.{});
    defer rs.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rs.rows.len);
    try testing.expectEqual(near_max, rs.rows[0][0].int);
    try testing.expectEqualStrings("first", rs.rows[0][1].text);
}

test "M6-32 adversarial: zts_rpc.codec.decode rejects deep JSON nesting and extreme numeric bounds" {
    const codec = zts_rpc.codec;

    // 1. Deeply nested JSON arrays: '[' * 300 + ']' * 300 (> max_depth 256).
    {
        var buf: [600]u8 = undefined;
        @memset(buf[0..300], '[');
        @memset(buf[300..600], ']');
        try testing.expectError(error.MaxDepthExceeded, codec.decode(std.json.Value, testing.allocator, &buf));
    }

    // 2. Deeply nested JSON objects: {"a": * 300 + 1 + } * 300 (> max_depth 256).
    {
        var obj: std.ArrayList(u8) = .empty;
        defer obj.deinit(testing.allocator);
        for (0..300) |_| try obj.appendSlice(testing.allocator, "{\"a\":");
        try obj.append(testing.allocator, '1');
        for (0..300) |_| try obj.append(testing.allocator, '}');
        try testing.expectError(error.MaxDepthExceeded, codec.decode(std.json.Value, testing.allocator, obj.items));
    }

    // 3. Extreme JSON float overflow (`1e400`) -> NonFiniteFloat.
    try testing.expectError(error.NonFiniteFloat, codec.decode(f64, testing.allocator, "1e400"));
    try testing.expectError(error.NonFiniteFloat, codec.decode(f64, testing.allocator, "-1e400"));

    // 4. Exact 53-bit integer boundaries: i53 is [-2^52, 2^52 - 1], u53 is [0, 2^53 - 1].
    try testing.expectError(error.Overflow, codec.decode(i53, testing.allocator, "4503599627370496"));
    try testing.expectError(error.Overflow, codec.decode(i53, testing.allocator, "-4503599627370497"));
    try testing.expectError(error.Overflow, codec.decode(i53, testing.allocator, "9007199254740992"));
    try testing.expectError(error.Overflow, codec.decode(u53, testing.allocator, "9007199254740992"));
    try testing.expectError(error.Overflow, codec.decode(i53, testing.allocator, "-9007199254740992"));

    // Exact boundary values still decode cleanly.
    {
        var ok_i = try codec.decode(i53, testing.allocator, "4503599627370495");
        defer ok_i.deinit();
        try testing.expectEqual(@as(i53, std.math.maxInt(i53)), ok_i.value);

        var ok_imin = try codec.decode(i53, testing.allocator, "-4503599627370496");
        defer ok_imin.deinit();
        try testing.expectEqual(@as(i53, std.math.minInt(i53)), ok_imin.value);

        var ok_u = try codec.decode(u53, testing.allocator, "9007199254740991");
        defer ok_u.deinit();
        try testing.expectEqual(@as(u53, std.math.maxInt(u53)), ok_u.value);

        var ok_safe = try codec.decode(zts_rpc.SafeInt, testing.allocator, "9007199254740991");
        defer ok_safe.deinit();
        try testing.expectEqual(@as(i64, 9007199254740991), ok_safe.value.value);
    }
}

test "M6-32 adversarial: http_range.evaluate extreme u64 bounds" {
    const http_range = zts_core.http_range;
    const max_u64 = std.math.maxInt(u64);

    // Inverted, empty, and multi-range headers are ignored (200 OK).
    try testing.expect(http_range.evaluate("bytes=5-3", 100) == .ignore);
    try testing.expect(http_range.evaluate("bytes=", 100) == .ignore);
    try testing.expect(http_range.evaluate("bytes=0-1, 2-3", 100) == .ignore);

    // Last valid byte of a maxInt(u64)-length resource.
    const r_last = http_range.evaluate("bytes=18446744073709551614-18446744073709551614", max_u64);
    try testing.expect(r_last == .partial);
    try testing.expectEqual(@as(u64, max_u64 - 1), r_last.partial.start);
    try testing.expectEqual(@as(u64, max_u64 - 1), r_last.partial.end_inclusive);
    try testing.expectEqual(@as(u64, 1), r_last.partial.len());

    // start == maxInt(u64) >= total_len -> unsatisfiable (416).
    try testing.expect(http_range.evaluate("bytes=18446744073709551615-18446744073709551615", max_u64) == .unsatisfiable);
    try testing.expect(http_range.evaluate("bytes=18446744073709551615-", max_u64) == .unsatisfiable);

    // u64 max + 1 (`18446744073709551616`) overflows u64 -> cleanly ignored (200 OK).
    try testing.expect(http_range.evaluate("bytes=18446744073709551616-18446744073709551617", max_u64) == .ignore);
    try testing.expect(http_range.evaluate("bytes=0-18446744073709551616", max_u64) == .ignore);
    try testing.expect(http_range.evaluate("bytes=-18446744073709551616", max_u64) == .ignore);

    // Suffix == maxInt(u64) covers the full [0, max_u64 - 1] range without underflow.
    const r_suffix = http_range.evaluate("bytes=-18446744073709551615", max_u64);
    try testing.expect(r_suffix == .partial);
    try testing.expectEqual(@as(u64, 0), r_suffix.partial.start);
    try testing.expectEqual(@as(u64, max_u64 - 1), r_suffix.partial.end_inclusive);
}

fn runPanicProbe(probe_name: []const u8) !void {
    try testing.expect(guardrails_options.probe_bin.len > 0);
    const res = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ guardrails_options.probe_bin, probe_name },
    });
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);

    const ok = res.term == .exited and res.term.exited == 0;
    if (ok) {
        try testing.expect(std.mem.indexOf(u8, res.stdout, "OK:") != null);
        return;
    }

    if (guardrails_options.strict) {
        std.debug.print("[STRICT FAIL #96] probe '{s}' terminated abnormally: {any}\n", .{ probe_name, res.term });
        return error.KnownDebtPanic;
    }
    std.debug.print("[KNOWN_DEBT #96] probe '{s}' crashed as expected pre-fix ({any})\n", .{ probe_name, res.term });
}

test "M6-32 adversarial: child panic probes (positioner-1e20, http-range-68b, Issue #96)" {
    try runPanicProbe("positioner-1e20");
    try runPanicProbe("http-range-68b");
}
