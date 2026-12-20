//! SQL lexer + recursive-descent parser for [`FileSqlDriver`](sql_engine.zig).
//!
//! Every node is allocated from a per-statement arena; the caller frees the arena. The parser
//! never touches storage, so it can be fuzzed or unit-tested in isolation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const sql = @import("sql.zig");
const Value = sql.Value;

/// Maximum expression nesting depth accepted by the parser and engine.
pub const max_expr_depth: usize = 64;

/// Lexer / parser failure. The engine reports all of them as `error.QueryFailed`.
pub const ParseError = error{
    /// Unexpected character, token or end of input.
    Syntax,
    /// Allocation failed.
    OutOfMemory,
};

/// Lexical category of a [`Token`].
pub const Tag = enum {
    /// Bare word (keyword or identifier).
    ident,
    /// `"double quoted"` identifier (never a keyword); `text` is the decoded name.
    quoted_ident,
    /// `'single quoted'` literal; `text` is decoded (`''` → `'`).
    string,
    /// Integer literal.
    int,
    /// Real literal.
    float,
    /// `?` or `$N` bind parameter.
    param,
    /// Comparison operator (`=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`).
    op,
    /// `(`
    lparen,
    /// `)`
    rparen,
    /// `,`
    comma,
    /// `;`
    semi,
    /// `*`
    star,
    /// `-` (only meaningful before a number)
    minus,
    /// End of input.
    eof,
};

/// One lexeme.
pub const Token = struct {
    /// Category.
    tag: Tag,
    /// Source text (decoded for strings / quoted identifiers).
    text: []const u8,
};

/// Splits `src` into tokens (terminated by one `.eof`). Handles `--` line comments.
pub fn tokenize(arena: Allocator, src: []const u8) ParseError![]Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (true) {
        while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
        if (i + 1 < src.len and src[i] == '-' and src[i + 1] == '-') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (i >= src.len) break;
        const c = src[i];
        const start = i;
        var tag: Tag = undefined;
        var text: []const u8 = undefined;
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_')) i += 1;
            tag = .ident;
            text = src[start..i];
        } else if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            var is_float = false;
            while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            if (i < src.len and src[i] == '.') {
                is_float = true;
                i += 1;
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            }
            if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                is_float = true;
                i += 1;
                if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
                if (i >= src.len or !std.ascii.isDigit(src[i])) return error.Syntax;
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            }
            tag = if (is_float) .float else .int;
            text = src[start..i];
        } else if (c == '\'' or c == '"') {
            var buf: std.ArrayList(u8) = .empty;
            i += 1;
            while (true) {
                if (i >= src.len) return error.Syntax;
                if (src[i] == c) {
                    if (i + 1 < src.len and src[i + 1] == c) {
                        try buf.append(arena, c);
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                try buf.append(arena, src[i]);
                i += 1;
            }
            tag = if (c == '\'') .string else .quoted_ident;
            text = buf.items;
        } else if (c == '?') {
            i += 1;
            tag = .param;
            text = src[start..i];
        } else if (c == '$') {
            i += 1;
            while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            if (i == start + 1) return error.Syntax;
            tag = .param;
            text = src[start..i];
        } else if (c == '=' or c == '<' or c == '>' or c == '!') {
            i += 1;
            if (i < src.len and (src[i] == '=' or (c == '<' and src[i] == '>'))) i += 1;
            if (c == '=' and i < src.len and src[i] == '=') i += 1; // `==`
            text = src[start..i];
            if (std.mem.eql(u8, text, "!")) return error.Syntax;
            tag = .op;
        } else {
            i += 1;
            text = src[start..i];
            tag = switch (c) {
                '(' => .lparen,
                ')' => .rparen,
                ',' => .comma,
                ';' => .semi,
                '*' => .star,
                '-' => .minus,
                else => return error.Syntax,
            };
        }
        try out.append(arena, .{ .tag = tag, .text = text });
    }
    try out.append(arena, .{ .tag = .eof, .text = "" });
    return out.items;
}

/// Comparison operators.
pub const CmpOp = enum {
    /// `=` / `==`
    eq,
    /// `!=` / `<>`
    ne,
    /// `<`
    lt,
    /// `<=`
    le,
    /// `>`
    gt,
    /// `>=`
    ge,
};

/// Expression tree node.
pub const Expr = union(enum) {
    /// Constant (text points into the statement arena).
    literal: Value,
    /// Zero-based bind parameter index.
    param: usize,
    /// Column reference.
    column: []const u8,
    /// `NOT e`
    not: *const Expr,
    /// `l AND r`
    and_: [2]*const Expr,
    /// `l OR r`
    or_: [2]*const Expr,
    /// `l <op> r`
    cmp: struct { op: CmpOp, l: *const Expr, r: *const Expr },
    /// `e IS [NOT] NULL`
    is_null: struct { e: *const Expr, negate: bool },
    /// `e [NOT] LIKE pattern`
    like: struct { e: *const Expr, pattern: *const Expr, negate: bool },
};

/// `ORDER BY` clause.
pub const OrderBy = struct {
    /// Sort column.
    column: []const u8,
    /// `DESC` when true.
    desc: bool = false,
};

/// `SET col = expr` item.
pub const Assignment = struct {
    /// Target column.
    column: []const u8,
    /// New value (evaluated against the old row).
    expr: *const Expr,
};

/// A column declared by `CREATE TABLE`.
pub const ColumnDef = struct {
    /// Column name.
    name: []const u8,
    /// `INTEGER PRIMARY KEY` (rowid alias, auto-assigned when NULL).
    rowid_alias: bool = false,
};

/// One parsed statement.
pub const Stmt = union(enum) {
    /// `CREATE TABLE [IF NOT EXISTS] name (cols...)`
    create: struct { name: []const u8, columns: []const ColumnDef, if_not_exists: bool },
    /// `DROP TABLE [IF EXISTS] name`
    drop: struct { name: []const u8, if_exists: bool },
    /// `INSERT INTO name [(cols)] VALUES (...)[, (...)]`
    insert: struct { name: []const u8, columns: ?[]const []const u8, rows: []const []const *const Expr },
    /// `SELECT ... FROM name [WHERE] [ORDER BY] [LIMIT [OFFSET]]`
    select: struct {
        columns: ?[]const []const u8,
        name: []const u8,
        where: ?*const Expr = null,
        order: ?OrderBy = null,
        limit: ?*const Expr = null,
        offset: ?*const Expr = null,
    },
    /// `UPDATE name SET ... [WHERE]`
    update: struct { name: []const u8, sets: []const Assignment, where: ?*const Expr },
    /// `DELETE FROM name [WHERE]`
    delete: struct { name: []const u8, where: ?*const Expr },

    /// Whether running the statement can change stored data.
    pub fn mutates(self: Stmt) bool {
        return self != .select;
    }
};

const Parser = struct {
    arena: Allocator,
    toks: []const Token,
    pos: usize = 0,
    next_qmark: usize = 0,
    depth: usize = 0,

    fn peek(p: *Parser) Token {
        return p.toks[p.pos];
    }
    fn advance(p: *Parser) Token {
        const t = p.toks[p.pos];
        if (t.tag != .eof) p.pos += 1;
        return t;
    }
    fn isKw(t: Token, word: []const u8) bool {
        return t.tag == .ident and std.ascii.eqlIgnoreCase(t.text, word);
    }
    fn acceptKw(p: *Parser, word: []const u8) bool {
        if (!isKw(p.peek(), word)) return false;
        p.pos += 1;
        return true;
    }
    fn expectKw(p: *Parser, word: []const u8) ParseError!void {
        if (!p.acceptKw(word)) return error.Syntax;
    }
    fn accept(p: *Parser, tag: Tag) bool {
        if (p.peek().tag != tag) return false;
        p.pos += 1;
        return true;
    }
    fn expect(p: *Parser, tag: Tag) ParseError!void {
        if (!p.accept(tag)) return error.Syntax;
    }
    fn name(p: *Parser) ParseError![]const u8 {
        const t = p.advance();
        if (t.tag == .quoted_ident or t.tag == .ident) return t.text;
        return error.Syntax;
    }
    fn node(p: *Parser, e: Expr) ParseError!*const Expr {
        const n = try p.arena.create(Expr);
        n.* = e;
        return n;
    }

    fn nameList(p: *Parser) ParseError![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        while (true) {
            try list.append(p.arena, try p.name());
            if (!p.accept(.comma)) break;
        }
        return list.items;
    }

    fn statement(p: *Parser) ParseError!Stmt {
        const t = p.advance();
        if (isKw(t, "CREATE")) return p.create();
        if (isKw(t, "DROP")) {
            try p.expectKw("TABLE");
            const if_exists = p.acceptKw("IF");
            if (if_exists) try p.expectKw("EXISTS");
            return .{ .drop = .{ .name = try p.name(), .if_exists = if_exists } };
        }
        if (isKw(t, "INSERT")) return p.insert();
        if (isKw(t, "SELECT")) return p.select();
        if (isKw(t, "UPDATE")) return p.update();
        if (isKw(t, "DELETE")) {
            try p.expectKw("FROM");
            const n = try p.name();
            return .{ .delete = .{ .name = n, .where = try p.optWhere() } };
        }
        return error.Syntax;
    }

    fn create(p: *Parser) ParseError!Stmt {
        try p.expectKw("TABLE");
        var if_not_exists = false;
        if (p.acceptKw("IF")) {
            try p.expectKw("NOT");
            try p.expectKw("EXISTS");
            if_not_exists = true;
        }
        const table = try p.name();
        try p.expect(.lparen);
        var cols: std.ArrayList(ColumnDef) = .empty;
        while (true) {
            const first = p.peek();
            const constraint = for ([_][]const u8{ "PRIMARY", "UNIQUE", "CHECK", "FOREIGN", "CONSTRAINT" }) |kw| {
                if (isKw(first, kw)) break true;
            } else false;
            var def: ColumnDef = .{ .name = "" };
            if (!constraint) def.name = try p.name();
            // Skip type / constraint tokens up to the next top-level `,` or `)`.
            var depth: usize = 0;
            var saw_integer = false;
            var idx: usize = 0;
            while (true) : (idx += 1) {
                const tok = p.peek();
                if (tok.tag == .eof) return error.Syntax;
                if (depth == 0 and (tok.tag == .comma or tok.tag == .rparen)) break;
                if (tok.tag == .lparen) depth += 1;
                if (tok.tag == .rparen) depth -= 1;
                if (!constraint and depth == 0) {
                    if (idx == 0 and isKw(tok, "INTEGER")) saw_integer = true;
                    if (saw_integer and isKw(tok, "PRIMARY")) def.rowid_alias = true;
                }
                p.pos += 1;
            }
            if (!constraint) {
                for (cols.items) |c| if (std.ascii.eqlIgnoreCase(c.name, def.name)) return error.Syntax;
                try cols.append(p.arena, def);
            }
            if (!p.accept(.comma)) break;
        }
        try p.expect(.rparen);
        if (cols.items.len == 0) return error.Syntax;
        return .{ .create = .{ .name = table, .columns = cols.items, .if_not_exists = if_not_exists } };
    }

    fn insert(p: *Parser) ParseError!Stmt {
        try p.expectKw("INTO");
        const table = try p.name();
        var columns: ?[]const []const u8 = null;
        if (p.accept(.lparen)) {
            columns = try p.nameList();
            try p.expect(.rparen);
        }
        try p.expectKw("VALUES");
        var rows: std.ArrayList([]const *const Expr) = .empty;
        while (true) {
            try p.expect(.lparen);
            var row: std.ArrayList(*const Expr) = .empty;
            while (true) {
                try row.append(p.arena, try p.topExpr());
                if (!p.accept(.comma)) break;
            }
            try p.expect(.rparen);
            if (columns) |c| if (c.len != row.items.len) return error.Syntax;
            try rows.append(p.arena, row.items);
            if (!p.accept(.comma)) break;
        }
        return .{ .insert = .{ .name = table, .columns = columns, .rows = rows.items } };
    }

    fn select(p: *Parser) ParseError!Stmt {
        const columns: ?[]const []const u8 = if (p.accept(.star)) null else try p.nameList();
        try p.expectKw("FROM");
        const table = try p.name();
        const where = try p.optWhere();
        var order: ?OrderBy = null;
        if (p.acceptKw("ORDER")) {
            try p.expectKw("BY");
            order = .{ .column = try p.name() };
            if (p.acceptKw("DESC")) order.?.desc = true else _ = p.acceptKw("ASC");
        }
        var limit: ?*const Expr = null;
        var offset: ?*const Expr = null;
        if (p.acceptKw("LIMIT")) {
            limit = try p.operand();
            if (p.acceptKw("OFFSET")) offset = try p.operand();
        }
        return .{ .select = .{ .columns = columns, .name = table, .where = where, .order = order, .limit = limit, .offset = offset } };
    }

    fn update(p: *Parser) ParseError!Stmt {
        const table = try p.name();
        try p.expectKw("SET");
        var sets: std.ArrayList(Assignment) = .empty;
        while (true) {
            const col = try p.name();
            const eq = p.advance();
            if (eq.tag != .op or !std.mem.eql(u8, eq.text, "=")) return error.Syntax;
            try sets.append(p.arena, .{ .column = col, .expr = try p.topExpr() });
            if (!p.accept(.comma)) break;
        }
        return .{ .update = .{ .name = table, .sets = sets.items, .where = try p.optWhere() } };
    }

    fn optWhere(p: *Parser) ParseError!?*const Expr {
        return if (p.acceptKw("WHERE")) try p.topExpr() else null;
    }

    /// Parses a complete expression and enforces `max_expr_depth` on the *finished* tree, counting
    /// left subtrees of left-associative `OR` / `AND` chains, exactly as `sql_eval.bindExpr` does.
    /// The incremental `p.depth` checks only bound recursion; they ignore the height of the left operand.
    fn topExpr(p: *Parser) ParseError!*const Expr {
        const e = try p.expr();
        if (exceedsDepth(e, 0)) return error.Syntax;
        return e;
    }

    /// Whether some path from `e` holds more than `max_expr_depth` operator nodes below `above`
    /// ancestors. Recursion is capped at `max_expr_depth + 1` frames.
    fn exceedsDepth(e: *const Expr, above: usize) bool {
        const children: [2]?*const Expr = switch (e.*) {
            .literal, .param, .column => return false,
            .not => |i| .{ i, null },
            .and_, .or_ => |c| .{ c[0], c[1] },
            .cmp => |c| .{ c.l, c.r },
            .is_null => |n| .{ n.e, null },
            .like => |l| .{ l.e, l.pattern },
        };
        if (above >= max_expr_depth) return true;
        for (children) |maybe| if (maybe) |c| if (exceedsDepth(c, above + 1)) return true;
        return false;
    }

    fn expr(p: *Parser) ParseError!*const Expr {
        var l = try p.andExpr();
        var chained: usize = 0;
        defer p.depth -= chained;
        while (p.acceptKw("OR")) {
            if (p.depth >= max_expr_depth) return error.Syntax;
            p.depth += 1;
            chained += 1;
            l = try p.node(.{ .or_ = .{ l, try p.andExpr() } });
        }
        return l;
    }

    fn andExpr(p: *Parser) ParseError!*const Expr {
        var l = try p.notExpr();
        var chained: usize = 0;
        defer p.depth -= chained;
        while (p.acceptKw("AND")) {
            if (p.depth >= max_expr_depth) return error.Syntax;
            p.depth += 1;
            chained += 1;
            l = try p.node(.{ .and_ = .{ l, try p.notExpr() } });
        }
        return l;
    }

    fn notExpr(p: *Parser) ParseError!*const Expr {
        if (p.acceptKw("NOT")) {
            if (p.depth >= max_expr_depth) return error.Syntax;
            p.depth += 1;
            defer p.depth -= 1;
            return p.node(.{ .not = try p.notExpr() });
        }
        return p.predicate();
    }

    fn predicate(p: *Parser) ParseError!*const Expr {
        const l = try p.operand();
        const t = p.peek();
        if (t.tag == .op) {
            if (p.depth >= max_expr_depth) return error.Syntax;
            p.depth += 1;
            defer p.depth -= 1;
            p.pos += 1;
            const op: CmpOp = if (std.mem.eql(u8, t.text, "=") or std.mem.eql(u8, t.text, "=="))
                .eq
            else if (std.mem.eql(u8, t.text, "!=") or std.mem.eql(u8, t.text, "<>"))
                .ne
            else if (std.mem.eql(u8, t.text, "<"))
                .lt
            else if (std.mem.eql(u8, t.text, "<="))
                .le
            else if (std.mem.eql(u8, t.text, ">"))
                .gt
            else if (std.mem.eql(u8, t.text, ">="))
                .ge
            else
                return error.Syntax;
            return p.node(.{ .cmp = .{ .op = op, .l = l, .r = try p.operand() } });
        }
        if (p.acceptKw("IS")) {
            if (p.depth >= max_expr_depth) return error.Syntax;
            p.depth += 1;
            defer p.depth -= 1;
            const negate = p.acceptKw("NOT");
            try p.expectKw("NULL");
            return p.node(.{ .is_null = .{ .e = l, .negate = negate } });
        }
        const negate = p.acceptKw("NOT");
        if (p.acceptKw("LIKE")) {
            if (p.depth >= max_expr_depth) return error.Syntax;
            p.depth += 1;
            defer p.depth -= 1;
            return p.node(.{ .like = .{ .e = l, .pattern = try p.operand(), .negate = negate } });
        }
        if (negate) return error.Syntax;
        return l;
    }

    fn operand(p: *Parser) ParseError!*const Expr {
        const t = p.advance();
        switch (t.tag) {
            .lparen => {
                if (p.depth >= max_expr_depth) return error.Syntax;
                p.depth += 1;
                defer p.depth -= 1;
                const e = try p.expr();
                try p.expect(.rparen);
                return e;
            },
            .string => return p.node(.{ .literal = .{ .text = t.text } }),
            .int, .float => return p.node(.{ .literal = try number(t, false) }),
            .minus => {
                const n = p.advance();
                if (n.tag != .int and n.tag != .float) return error.Syntax;
                return p.node(.{ .literal = try number(n, true) });
            },
            .param => {
                if (t.text[0] == '?') {
                    p.next_qmark += 1;
                    return p.node(.{ .param = p.next_qmark - 1 });
                }
                const n = std.fmt.parseInt(usize, t.text[1..], 10) catch return error.Syntax;
                if (n == 0) return error.Syntax;
                return p.node(.{ .param = n - 1 });
            },
            .quoted_ident => return p.node(.{ .column = t.text }),
            .ident => {
                if (std.ascii.eqlIgnoreCase(t.text, "NULL")) return p.node(.{ .literal = .null });
                if (std.ascii.eqlIgnoreCase(t.text, "TRUE")) return p.node(.{ .literal = .{ .int = 1 } });
                if (std.ascii.eqlIgnoreCase(t.text, "FALSE")) return p.node(.{ .literal = .{ .int = 0 } });
                for ([_][]const u8{ "AND", "OR", "NOT", "IS", "LIKE", "WHERE", "FROM", "SELECT", "ORDER", "LIMIT", "OFFSET", "SET", "VALUES" }) |kw|
                    if (std.ascii.eqlIgnoreCase(t.text, kw)) return error.Syntax;
                return p.node(.{ .column = t.text });
            },
            else => return error.Syntax,
        }
    }

    fn number(t: Token, neg: bool) ParseError!Value {
        if (t.tag == .int) {
            if (std.fmt.parseInt(i53, t.text, 10)) |v| return .{ .int = if (neg) -v else v } else |_| {}
        }
        const f = std.fmt.parseFloat(f64, t.text) catch return error.Syntax;
        return .{ .float = if (neg) -f else f };
    }
};

/// Parses exactly one statement (an optional trailing `;` is allowed).
pub fn parse(arena: Allocator, query: []const u8) ParseError!Stmt {
    const toks = try tokenize(arena, query);
    var p: Parser = .{ .arena = arena, .toks = toks };
    const stmt = try p.statement();
    while (p.accept(.semi)) {}
    if (p.peek().tag != .eof) return error.Syntax;
    return stmt;
}

test "tokenize: strings with '' escapes, numbers, params, operators, comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const toks = try tokenize(arena.allocator(), "x = 'it''s, ok' AND y<>-1.5e2 -- tail\n$12 ? <= \"Col\"");
    const want = [_]Tag{ .ident, .op, .string, .ident, .ident, .op, .minus, .float, .param, .param, .op, .quoted_ident, .eof };
    try testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, t| try testing.expectEqual(w, t.tag);
    try testing.expectEqualStrings("it's, ok", toks[2].text);
    try testing.expectEqualStrings("<>", toks[5].text);
    try testing.expectEqualStrings("$12", toks[8].text);
    try testing.expectError(error.Syntax, tokenize(arena.allocator(), "'open"));
    try testing.expectError(error.Syntax, tokenize(arena.allocator(), "a ! b"));
    try testing.expectError(error.Syntax, tokenize(arena.allocator(), "a # b"));
}

test "parse: statements, constraints, precedence and malformed input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(a, "create table if not exists t (id INTEGER PRIMARY KEY, name TEXT NOT NULL, v VARCHAR(20), PRIMARY KEY (id));");
    try testing.expect(c.create.if_not_exists);
    try testing.expectEqual(@as(usize, 3), c.create.columns.len);
    try testing.expect(c.create.columns[0].rowid_alias);
    try testing.expect(!c.create.columns[1].rowid_alias);
    const s = try parse(a, "SELECT a, b FROM t WHERE a = 1 OR NOT b IS NULL AND c LIKE 'x%' ORDER BY a DESC LIMIT ? OFFSET $1");
    try testing.expect(s.select.where.?.* == .or_);
    try testing.expect(s.select.where.?.or_[1].* == .and_);
    try testing.expect(s.select.order.?.desc);
    try testing.expectEqual(@as(usize, 0), s.select.limit.?.param);
    const ins = try parse(a, "INSERT INTO t (a, b) VALUES (?, 'x'), (?, NULL)");
    try testing.expectEqual(@as(usize, 2), ins.insert.rows.len);
    try testing.expectEqual(@as(usize, 1), ins.insert.rows[1][0].param);
    try testing.expect(!(try parse(a, "SELECT * FROM t")).mutates());
    for ([_][]const u8{ "", "SELECT", "SELECT * FROM", "INSERT INTO t (a) VALUES (1, 2)", "CREATE TABLE t ()", "CREATE TABLE t (a, A)", "DELETE t", "UPDATE t SET a 1", "SELECT * FROM t WHERE", "SELECT * FROM t; SELECT 1", "SELECT * FROM t WHERE a NOT 1", "INSERT INTO t VALUES ($0)" }) |bad|
        try testing.expectError(error.Syntax, parse(a, bad));
}
