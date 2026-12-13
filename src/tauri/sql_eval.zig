//! Expression binding and evaluation helpers for [`FileSqlDriver`](sql_engine.zig).
//!
//! Splits AST column binding, 3-valued SQL expression evaluation, SQLite-style comparison,
//! and bounded `LIKE` matching out of `sql_engine.zig` without introducing circular imports.

const std = @import("std");
const Allocator = std.mem.Allocator;

const sql = @import("sql.zig");
const parser = @import("sql_parser.zig");
const Value = sql.Value;
const SqlError = sql.SqlError;
const Expr = parser.Expr;

/// Step budget for one `LIKE` match (guards against pathological patterns).
pub const like_step_limit: usize = 1 << 20;
/// Maximum expression nesting depth accepted by the engine.
pub const max_expr_depth: usize = parser.max_expr_depth;

/// Pre-bound expression tree with column names resolved to positional row indices.
pub const BoundExpr = union(enum) {
    /// Inline constant SQL value.
    literal: Value,
    /// Zero-based positional bind parameter index.
    param: usize,
    /// Zero-based positional column index in the target table row.
    column: usize,
    /// Logical negation of the inner bound expression.
    not: *const BoundExpr,
    /// Short-circuiting logical conjunction (`lhs AND rhs`).
    and_: [2]*const BoundExpr,
    /// Short-circuiting logical disjunction (`lhs OR rhs`).
    or_: [2]*const BoundExpr,
    /// Binary comparison (`=`, `!=`, `<`, `<=`, `>`, `>=`) under SQLite ordering.
    cmp: struct { op: parser.CmpOp, l: *const BoundExpr, r: *const BoundExpr },
    /// Null-check predicate (`IS NULL` / `IS NOT NULL`).
    is_null: struct { e: *const BoundExpr, negate: bool },
    /// Case-insensitive wildcard match predicate (`LIKE` / `NOT LIKE`).
    like: struct { e: *const BoundExpr, pattern: *const BoundExpr, negate: bool },
};

/// Evaluation environment for bound expressions.
pub const Env = struct {
    /// Bound query parameter values aligned to AST parameter slots.
    params: []const Value,
    /// Current table row values aligned to resolved column indices.
    row: []const Value = &.{},
};

/// Canonical SQL integer literal representing boolean `TRUE` (`1`).
pub const true_v: Value = .{ .int = 1 };
/// Canonical SQL integer literal representing boolean `FALSE` (`0`).
pub const false_v: Value = .{ .int = 0 };

/// Looks up `name` (case-insensitive ASCII) in `columns`.
pub fn findColumn(columns: []const []u8, name: []const u8) ?usize {
    for (columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c, name)) return i;
    return null;
}

/// Resolves column names in `e` against `columns` and caps recursion depth at `max_expr_depth`.
pub fn bindExpr(a: Allocator, e: *const Expr, columns: []const []u8, depth: usize) SqlError!*const BoundExpr {
    if (depth > max_expr_depth) return error.QueryFailed;
    const node = try a.create(BoundExpr);
    node.* = switch (e.*) {
        .literal => |v| .{ .literal = v },
        .param => |i| .{ .param = i },
        .column => |name| .{ .column = findColumn(columns, name) orelse return error.QueryFailed },
        .not => |inner| .{ .not = try bindExpr(a, inner, columns, depth + 1) },
        .and_ => |p| .{ .and_ = .{ try bindExpr(a, p[0], columns, depth + 1), try bindExpr(a, p[1], columns, depth + 1) } },
        .or_ => |p| .{ .or_ = .{ try bindExpr(a, p[0], columns, depth + 1), try bindExpr(a, p[1], columns, depth + 1) } },
        .cmp => |c| .{ .cmp = .{ .op = c.op, .l = try bindExpr(a, c.l, columns, depth + 1), .r = try bindExpr(a, c.r, columns, depth + 1) } },
        .is_null => |n| .{ .is_null = .{ .e = try bindExpr(a, n.e, columns, depth + 1), .negate = n.negate } },
        .like => |l| .{ .like = .{ .e = try bindExpr(a, l.e, columns, depth + 1), .pattern = try bindExpr(a, l.pattern, columns, depth + 1), .negate = l.negate } },
    };
    return node;
}

/// Returns whether `e` references any table column.
pub fn hasColumn(e: *const BoundExpr) bool {
    return switch (e.*) {
        .literal, .param => false,
        .column => true,
        .not => |inner| hasColumn(inner),
        .and_, .or_ => |p| hasColumn(p[0]) or hasColumn(p[1]),
        .cmp => |c| hasColumn(c.l) or hasColumn(c.r),
        .is_null => |n| hasColumn(n.e),
        .like => |l| hasColumn(l.e) or hasColumn(l.pattern),
    };
}

/// Detects `rowid_col = <column-free expr>` or `<column-free expr> = rowid_col` for O(1) lookup.
pub fn matchRowidEq(w: *const BoundExpr, rc: usize, env: Env) SqlError!?Value {
    if (w.* != .cmp or w.cmp.op != .eq) return null;
    const val_expr: *const BoundExpr = if (w.cmp.l.* == .column and w.cmp.l.column == rc and !hasColumn(w.cmp.r))
        w.cmp.r
    else if (w.cmp.r.* == .column and w.cmp.r.column == rc and !hasColumn(w.cmp.l))
        w.cmp.l
    else
        return null;
    return try eval(val_expr, env, 0);
}

/// Converts a Zig boolean into a SQL `1` / `0` integer value.
pub fn boolV(b: bool) Value {
    return if (b) true_v else false_v;
}

/// SQL truthiness: non-zero numbers are true; `0`, `NULL`, text and blobs are false.
pub fn truthy(v: Value) bool {
    return switch (v) {
        .int => |i| i != 0,
        .float => |f| f != 0,
        else => false,
    };
}

/// Converts a `LIMIT` / `OFFSET` value to a non-negative `usize`, rejecting negatives and non-ints.
pub fn count(v: Value) SqlError!usize {
    if (v != .int or v.int < 0) return error.QueryFailed;
    return std.math.cast(usize, v.int) orelse error.QueryFailed;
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
pub fn compare(a: Value, b: Value) std.math.Order {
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

/// Evaluates `e` in `env` with 3-valued SQL logic and a recursion depth cap of `max_expr_depth`.
pub fn eval(e: *const BoundExpr, env: Env, depth: usize) SqlError!Value {
    if (depth > max_expr_depth) return error.QueryFailed;
    switch (e.*) {
        .literal => |v| return v,
        .param => |i| return if (i < env.params.len) env.params[i] else error.QueryFailed,
        .column => |idx| return if (idx < env.row.len) env.row[idx] else error.QueryFailed,
        .not => |inner| {
            const v = try eval(inner, env, depth + 1);
            return if (v == .null) .null else boolV(!truthy(v));
        },
        .and_ => |p| {
            const l = try eval(p[0], env, depth + 1);
            const r = try eval(p[1], env, depth + 1);
            if ((l != .null and !truthy(l)) or (r != .null and !truthy(r))) return false_v;
            return if (l == .null or r == .null) .null else true_v;
        },
        .or_ => |p| {
            const l = try eval(p[0], env, depth + 1);
            const r = try eval(p[1], env, depth + 1);
            if (truthy(l) or truthy(r)) return true_v;
            return if (l == .null or r == .null) .null else false_v;
        },
        .cmp => |c| {
            const l = try eval(c.l, env, depth + 1);
            const r = try eval(c.r, env, depth + 1);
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
        .is_null => |n| return boolV(((try eval(n.e, env, depth + 1)) == .null) != n.negate),
        .like => |l| {
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            const s = try likeText(try eval(l.e, env, depth + 1), &b1) orelse return .null;
            const p = try likeText(try eval(l.pattern, env, depth + 1), &b2) orelse return .null;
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

test "bindExpr and eval enforce max_expr_depth and safe count" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Build depth == max_expr_depth (allowed) and max_expr_depth + 1 (rejected).
    var raw: Expr = .{ .literal = .{ .int = 1 } };
    var bound: BoundExpr = .{ .literal = .{ .int = 1 } };
    for (0..max_expr_depth) |_| {
        const next_raw = try a.create(Expr);
        next_raw.* = raw;
        raw = .{ .not = next_raw };

        const next_bound = try a.create(BoundExpr);
        next_bound.* = bound;
        bound = .{ .not = next_bound };
    }
    const ok_bound = try bindExpr(a, &raw, &.{}, 0);
    _ = try eval(ok_bound, .{ .params = &.{} }, 0);
    _ = try eval(&bound, .{ .params = &.{} }, 0);

    const too_deep_raw = try a.create(Expr);
    too_deep_raw.* = raw;
    const fail_raw: Expr = .{ .not = too_deep_raw };
    try t.expectError(error.QueryFailed, bindExpr(a, &fail_raw, &.{}, 0));

    const too_deep_bound = try a.create(BoundExpr);
    too_deep_bound.* = bound;
    const fail_bound: BoundExpr = .{ .not = too_deep_bound };
    try t.expectError(error.QueryFailed, eval(&fail_bound, .{ .params = &.{} }, 0));

    try t.expectEqual(@as(usize, 0), try count(.{ .int = 0 }));
    try t.expectError(error.QueryFailed, count(.{ .int = -1 }));
    try t.expectError(error.QueryFailed, count(.{ .float = 1.0 }));
    try t.expectError(error.QueryFailed, count(.null));
}
