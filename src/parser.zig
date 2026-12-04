// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! pyne parser — hand-written recursive-descent + Pratt parser for Pine Script v6.
//!
//! Mirrors the reference grammar (`PinescriptParser.g4` from pynescript) rule
//! for rule. Statements: recursive descent with checkpoint/rollback where the
//! grammar is ambiguous (typed vs plain loop targets, optional return types on
//! function declarations, soft keywords in statement position). Expressions:
//! precedence climbing (Pratt) over the grammar's expression rules —
//! disjunction → conjunction → bitwise-or → bitwise-xor → bitwise-and →
//! equality → inequality → shift → additive → multiplicative → unary →
//! postfix → atomic.
//!
//! Error handling: malformed input yields diagnostics plus statement-level
//! resynchronisation; the parser never panics and `parse()` only fails on
//! allocation failure. Checkpoints carry `{pos, diag_len, pending_gt}` so
//! speculative parses leave no trace.
//!
//! Annotations (`//@…`) are attached to Script/FunctionDef/TypeDef/Assign in a
//! post-pass mirroring pynescript's `helper._add_annotations`: @-comments and
//! the full statement list (source order) are merged, grouped into runs, and
//! paired (comment group, statement group); each pair attaches kind-matching
//! annotations (S→script, F→FunctionDef, T→TypeDef, V→Assign).

const std = @import("std");
const ast = @import("ast.zig");
const lexer_mod = @import("lexer.zig");

const Token = lexer_mod.Token;
const TokenKind = lexer_mod.TokenKind;

pub const Diagnostic = lexer_mod.Diagnostic;
pub const DiagnosticKind = lexer_mod.DiagnosticKind;

pub const ParseError = error{OutOfMemory};

/// Internal error set: allocation failure or a recoverable syntax error.
/// `parse` never returns Syntax — it converts escaping Syntax into a diagnostic.
const Fail = error{ OutOfMemory, Syntax };

/// Result of `parse`. Owns an arena; call `deinit`.
pub const ParseResult = struct {
    arena: std.heap.ArenaAllocator,
    /// The parsed script (possibly partial when diagnostics were recorded).
    script: *const ast.Script,
    /// Lexer + parser diagnostics, in source order. Empty for clean parses.
    diagnostics: []const Diagnostic,

    pub fn deinit(self: *ParseResult) void {
        self.arena.deinit();
    }
};

const max_diagnostics = 64;
const max_expr_depth: u32 = 200;
const max_block_depth: u32 = 64;

const Checkpoint = struct {
    pos: usize,
    diag_len: usize,
    pending_gt: u32,
};

fn setExprSpan(e: *ast.Expr, span: ast.Span) void {
    switch (e.*) {
        inline else => |*n| n.span = span,
    }
}

fn setStmtSpan(s: *ast.Stmt, span: ast.Span) void {
    switch (s.*) {
        inline else => |*n| n.span = span,
    }
}

const Parser = struct {
    alloc: std.mem.Allocator, // arena
    tokens: []const Token,
    pos: usize = 0,
    /// Synthetic GREATER tokens owed to enclosing templates after an RSHIFT was
    /// consumed as a double close (`array<array<int>>`).
    pending_gt: u32 = 0,
    gt_token: Token = undefined,
    diags: std.ArrayList(Diagnostic),
    expr_depth: u32 = 0,
    block_depth: u32 = 0,

    const empty_stmts: []const ast.Stmt = &.{};

    // ── token plumbing ──────────────────────────────────────────────────

    fn syntheticGreater(self: *const Parser) Token {
        var t = self.gt_token;
        t.kind = .GREATER;
        t.text = ">";
        return t;
    }

    fn peek(self: *const Parser) Token {
        if (self.pending_gt > 0) return self.syntheticGreater();
        if (self.pos < self.tokens.len) return self.tokens[self.pos];
        return self.tokens[self.tokens.len - 1]; // EOF sentinel (lexer always appends EOF)
    }

    fn peekKind(self: *const Parser) TokenKind {
        return self.peek().kind;
    }

    fn peekAt(self: *const Parser, n: usize) Token {
        var pending = self.pending_gt;
        var idx = self.pos;
        var i: usize = 0;
        while (true) {
            if (pending > 0) {
                if (i == n) return self.syntheticGreater();
                pending -= 1;
            } else {
                const t = if (idx < self.tokens.len) self.tokens[idx] else self.tokens[self.tokens.len - 1];
                if (i == n) return t;
                idx += 1;
            }
            i += 1;
        }
    }

    fn advance(self: *Parser) Token {
        const t = self.peek();
        if (self.pending_gt > 0) {
            self.pending_gt -= 1;
        } else if (self.pos < self.tokens.len) {
            self.pos += 1;
        }
        return t;
    }

    fn checkpoint(self: *const Parser) Checkpoint {
        return .{ .pos = self.pos, .diag_len = self.diags.items.len, .pending_gt = self.pending_gt };
    }

    fn restore(self: *Parser, cp: Checkpoint) void {
        self.pos = cp.pos;
        self.pending_gt = cp.pending_gt;
        self.diags.items.len = cp.diag_len;
    }

    fn spanFrom(self: *const Parser, start_pos: usize) ast.Span {
        const sp = @min(start_pos, self.tokens.len - 1);
        const first = self.tokens[sp];
        const last = if (self.pos > 0) self.tokens[@min(self.pos - 1, self.tokens.len - 1)] else first;
        return .{ .start = first.start, .end = last.end, .line = first.line, .column = first.column };
    }

    // ── diagnostics ─────────────────────────────────────────────────────

    fn report(self: *Parser, tok: Token, comptime fmt: []const u8, args: anytype) void {
        if (self.diags.items.len >= max_diagnostics) return;
        const msg = std.fmt.allocPrint(self.alloc, fmt, args) catch return;
        self.diags.append(self.alloc, .{
            .kind = .syntax,
            .message = msg,
            .line = tok.line,
            .column = tok.column,
        }) catch {};
    }

    /// Skip to the next statement boundary (after NEWLINE, or at DEDENT/EOF).
    fn resync(self: *Parser) void {
        while (true) {
            switch (self.peekKind()) {
                .EOF, .DEDENT => return,
                .NEWLINE => {
                    _ = self.advance();
                    return;
                },
                else => _ = self.advance(),
            }
        }
    }

    // ── small kind predicates ───────────────────────────────────────────

    fn isNameKind(k: TokenKind) bool {
        return switch (k) {
            .NAME,
            .TYPE,
            .METHOD,
            .CONST,
            .INPUT,
            .SIMPLE,
            .SERIES,
            .ENUM,
            .AS,
            .BY,
            .TO,
            .VAR,
            .SWITCH,
            .ONCE,
            => true,
            else => false,
        };
    }

    fn isAugOp(k: TokenKind) bool {
        return switch (k) {
            .STAREQUAL, .SLASHEQUAL, .PERCENTEQUAL, .PLUSEQUAL, .MINEQUAL => true,
            else => false,
        };
    }

    fn augOpKind(k: TokenKind) ast.BinOpKind {
        return switch (k) {
            .STAREQUAL => .Mult,
            .SLASHEQUAL => .Div,
            .PERCENTEQUAL => .Mod,
            .PLUSEQUAL => .Add,
            .MINEQUAL => .Sub,
            else => .Add, // unreachable in practice; callers gate on isAugOp
        };
    }

    fn qualifierKind(k: TokenKind) ?ast.TypeQual {
        return switch (k) {
            .CONST => .Const,
            .INPUT => .Input,
            .SIMPLE => .Simple,
            .SERIES => .Series,
            else => null,
        };
    }

    fn binOpForEqlEq(k: TokenKind) ?ast.CmpOp {
        return switch (k) {
            .EQEQUAL => .Eq,
            .NOTEQUAL => .NotEq,
            else => null,
        };
    }

    fn binOpForIneq(k: TokenKind) ?ast.CmpOp {
        return switch (k) {
            .LESSEQUAL => .LtE,
            .LESS => .Lt,
            .GREATEREQUAL => .GtE,
            .GREATER => .Gt,
            else => null,
        };
    }

    // ── allocation helpers ──────────────────────────────────────────────

    fn newExpr(self: *Parser, expr: ast.Expr) Fail!*ast.Expr {
        const p = try self.alloc.create(ast.Expr);
        p.* = expr;
        return p;
    }

    fn newExprSpan(self: *Parser, start_pos: usize, expr: ast.Expr) Fail!*ast.Expr {
        const p = try self.newExpr(expr);
        setExprSpan(p, self.spanFrom(start_pos));
        return p;
    }

    fn newStmt(self: *Parser, start_pos: usize, stmt: ast.Stmt) Fail!ast.Stmt {
        var s = stmt;
        switch (s) {
            inline else => |*n| n.span = self.spanFrom(start_pos),
        }
        return s;
    }

    fn sliceExprs(self: *Parser, items: *std.ArrayList(ast.Expr)) Fail![]const ast.Expr {
        return items.toOwnedSlice(self.alloc);
    }

    fn sliceStmts(self: *Parser, items: *std.ArrayList(ast.Stmt)) Fail![]const ast.Stmt {
        return items.toOwnedSlice(self.alloc);
    }

    // ── literals ────────────────────────────────────────────────────────

    fn parseNumberValue(self: *Parser, tok: Token) ast.ConstantValue {
        var text: []const u8 = tok.text;
        var invalid = false;

        // Trailing imaginary-unit marker (not supported by PYNE either).
        if (text.len > 0 and (text[text.len - 1] == 'j' or text[text.len - 1] == 'J')) {
            invalid = true;
            text = text[0 .. text.len - 1];
        }
        // Underscore separators: legal to lex, rejected by PYNE semantics.
        var stripped_buf: [128]u8 = undefined;
        if (std.mem.indexOfScalar(u8, text, '_') != null) {
            invalid = true;
            var n: usize = 0;
            for (text) |c| {
                if (c != '_' and n < stripped_buf.len) {
                    stripped_buf[n] = c;
                    n += 1;
                }
            }
            text = stripped_buf[0..n];
        }
        // Radix-prefixed literals: lexed, rejected by PYNE semantics.
        const lower = blk: {
            var buf: [3]u8 = undefined;
            const n = @min(text.len, 3);
            for (text[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
            break :blk buf[0..n];
        };
        if (std.mem.startsWith(u8, lower, "0x") or std.mem.startsWith(u8, lower, "0b") or std.mem.startsWith(u8, lower, "0o")) {
            invalid = true;
            self.report(tok, "invalid numeric literal '{s}'", .{tok.text});
            return .{ .Int = 0 };
        }
        if (invalid) self.report(tok, "invalid numeric literal '{s}'", .{tok.text});

        var all_digits = text.len > 0;
        for (text) |c| {
            if (c < '0' or c > '9') {
                all_digits = false;
                break;
            }
        }
        if (all_digits) {
            if (std.fmt.parseInt(i64, text, 10)) |v| {
                return .{ .Int = v };
            } else |_| {
                if (std.fmt.parseFloat(f64, text)) |f| return .{ .Float = f } else |_| {}
                return .{ .Int = 0 };
            }
        }
        if (std.fmt.parseFloat(f64, text)) |f| {
            return .{ .Float = f };
        } else |_| {
            self.report(tok, "invalid numeric literal '{s}'", .{tok.text});
            return .{ .Int = 0 };
        }
    }

    fn decodeString(self: *Parser, tok: Token) Fail![]const u8 {
        const text = tok.text;
        // Triple-quoted: raw interior, delimiters stripped only.
        const triple_dq = "\"\"\"";
        const triple_sq = "'''";
        if (text.len >= 6 and (std.mem.startsWith(u8, text, triple_dq) or std.mem.startsWith(u8, text, triple_sq))) {
            return self.alloc.dupe(u8, text[3 .. text.len - 3]);
        }
        // Single/double quoted with Python-style escapes.
        if (text.len < 2) return self.alloc.dupe(u8, text);
        const body = text[1 .. text.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < body.len) {
            const c = body[i];
            if (c != '\\') {
                try out.append(self.alloc, c);
                i += 1;
                continue;
            }
            if (i + 1 >= body.len) {
                try out.append(self.alloc, '\\');
                break;
            }
            const esc = body[i + 1];
            switch (esc) {
                'n' => try out.append(self.alloc, '\n'),
                'r' => try out.append(self.alloc, '\r'),
                't' => try out.append(self.alloc, '\t'),
                'b' => try out.append(self.alloc, 0x08),
                'f' => try out.append(self.alloc, 0x0C),
                'v' => try out.append(self.alloc, 0x0B),
                '0' => try out.append(self.alloc, 0),
                'x' => {
                    if (i + 3 < body.len + 1 and i + 2 < body.len) {
                        const hex = body[i + 2 .. @min(i + 4, body.len)];
                        if (std.fmt.parseInt(u8, hex, 16)) |v| {
                            try out.append(self.alloc, v);
                            i += 2;
                        } else |_| {
                            try out.append(self.alloc, 'x');
                        }
                    } else {
                        try out.append(self.alloc, 'x');
                    }
                },
                else => try out.append(self.alloc, esc), // \\ \' \" and unknown escapes: keep the escaped char
            }
            i += 2;
        }
        return out.toOwnedSlice(self.alloc);
    }

    // ── expressions ─────────────────────────────────────────────────────

    fn parseExpression(self: *Parser) Fail!*ast.Expr {
        return self.parseTernary();
    }

    fn parseTernary(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        const cond = try self.parseDisjunction();
        if (self.peekKind() != .QUESTION) return cond;
        _ = self.advance(); // '?'
        const body = try self.parseExpression();
        if (self.peekKind() != .COLON) {
            self.report(self.peek(), "expected ':' in conditional expression, found '{s}'", .{self.peek().text});
            return error.Syntax;
        }
        _ = self.advance();
        const alt_expr = try self.parseExpression();
        return self.newExprSpan(start, .{ .Conditional = .{ .span = undefined, .@"test" = cond, .body = body, .@"orelse" = alt_expr } });
    }

    fn parseDisjunction(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        const first = try self.parseConjunction();
        if (self.peekKind() != .OR) return first;
        var values: std.ArrayList(ast.Expr) = .empty;
        try values.append(self.alloc, first.*);
        while (self.peekKind() == .OR) {
            _ = self.advance();
            const rhs = try self.parseConjunction();
            try values.append(self.alloc, rhs.*);
        }
        return self.newExprSpan(start, .{ .BoolOp = .{ .span = undefined, .op = .Or, .values = try self.sliceExprs(&values) } });
    }

    fn parseConjunction(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        const first = try self.parseBitwiseOr();
        if (self.peekKind() != .AND) return first;
        var values: std.ArrayList(ast.Expr) = .empty;
        try values.append(self.alloc, first.*);
        while (self.peekKind() == .AND) {
            _ = self.advance();
            const rhs = try self.parseBitwiseOr();
            try values.append(self.alloc, rhs.*);
        }
        return self.newExprSpan(start, .{ .BoolOp = .{ .span = undefined, .op = .And, .values = try self.sliceExprs(&values) } });
    }

    fn parseBitwiseOr(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var left = try self.parseBitwiseXor();
        while (self.peekKind() == .PIPE) {
            _ = self.advance();
            const rhs = try self.parseBitwiseXor();
            left = try self.newExprSpan(start, .{ .BinOp = .{ .span = undefined, .left = left, .op = .BitOr, .right = rhs } });
        }
        return left;
    }

    fn parseBitwiseXor(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var left = try self.parseBitwiseAnd();
        while (self.peekKind() == .CARET) {
            _ = self.advance();
            const rhs = try self.parseBitwiseAnd();
            left = try self.newExprSpan(start, .{ .BinOp = .{ .span = undefined, .left = left, .op = .BitXor, .right = rhs } });
        }
        return left;
    }

    fn parseBitwiseAnd(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var left = try self.parseEquality();
        while (self.peekKind() == .AMP) {
            _ = self.advance();
            const rhs = try self.parseEquality();
            left = try self.newExprSpan(start, .{ .BinOp = .{ .span = undefined, .left = left, .op = .BitAnd, .right = rhs } });
        }
        return left;
    }

    fn parseEquality(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        const left = try self.parseInequality();
        var ops: std.ArrayList(ast.CmpOp) = .empty;
        var comparators: std.ArrayList(ast.Expr) = .empty;
        while (binOpForEqlEq(self.peekKind())) |op| {
            _ = self.advance();
            try ops.append(self.alloc, op);
            try comparators.append(self.alloc, (try self.parseInequality()).*);
        }
        if (ops.items.len == 0) return left;
        return self.newExprSpan(start, .{ .Compare = .{
            .span = undefined,
            .left = left,
            .ops = try self.alloc.dupe(ast.CmpOp, ops.items),
            .comparators = try comparators.toOwnedSlice(self.alloc),
        } });
    }

    fn parseInequality(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        const left = try self.parseShift();
        var ops: std.ArrayList(ast.CmpOp) = .empty;
        var comparators: std.ArrayList(ast.Expr) = .empty;
        while (binOpForIneq(self.peekKind())) |op| {
            _ = self.advance();
            try ops.append(self.alloc, op);
            try comparators.append(self.alloc, (try self.parseShift()).*);
        }
        if (ops.items.len == 0) return left;
        return self.newExprSpan(start, .{ .Compare = .{
            .span = undefined,
            .left = left,
            .ops = try self.alloc.dupe(ast.CmpOp, ops.items),
            .comparators = try comparators.toOwnedSlice(self.alloc),
        } });
    }

    fn parseShift(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var left = try self.parseAdditive();
        while (self.peekKind() == .LSHIFT or self.peekKind() == .RSHIFT) {
            const op: ast.BinOpKind = if (self.peekKind() == .LSHIFT) .LShift else .RShift;
            _ = self.advance();
            const rhs = try self.parseAdditive();
            left = try self.newExprSpan(start, .{ .BinOp = .{ .span = undefined, .left = left, .op = op, .right = rhs } });
        }
        return left;
    }

    fn parseAdditive(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var left = try self.parseMultiplicative();
        while (self.peekKind() == .PLUS or self.peekKind() == .MINUS) {
            const op: ast.BinOpKind = if (self.peekKind() == .PLUS) .Add else .Sub;
            _ = self.advance();
            const rhs = try self.parseMultiplicative();
            left = try self.newExprSpan(start, .{ .BinOp = .{ .span = undefined, .left = left, .op = op, .right = rhs } });
        }
        return left;
    }

    fn parseMultiplicative(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var left = try self.parseUnary();
        while (true) {
            const op: ast.BinOpKind = switch (self.peekKind()) {
                .STAR => .Mult,
                .SLASH => .Div,
                .PERCENT => .Mod,
                else => break,
            };
            _ = self.advance();
            const rhs = try self.parseUnary();
            left = try self.newExprSpan(start, .{ .BinOp = .{ .span = undefined, .left = left, .op = op, .right = rhs } });
        }
        return left;
    }

    fn parseUnary(self: *Parser) Fail!*ast.Expr {
        if (self.expr_depth >= max_expr_depth) {
            self.report(self.peek(), "expression too deeply nested", .{});
            return error.Syntax;
        }
        const k = self.peekKind();
        const op: ?ast.UnaryOpKind = switch (k) {
            .NOT => .Not,
            .PLUS => .UAdd,
            .MINUS => .USub,
            .TILDE => .Invert,
            else => null,
        };
        if (op) |o| {
            const start = self.pos;
            _ = self.advance();
            self.expr_depth += 1;
            defer self.expr_depth -= 1;
            const operand = try self.parseUnary();
            return self.newExprSpan(start, .{ .UnaryOp = .{ .span = undefined, .op = o, .operand = operand } });
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var expr = try self.parsePrimary();
        while (true) {
            switch (self.peekKind()) {
                .DOT => {
                    _ = self.advance();
                    if (!isNameKind(self.peekKind())) {
                        self.report(self.peek(), "expected attribute name after '.', found '{s}'", .{self.peek().text});
                        return error.Syntax;
                    }
                    const attr = self.advance();
                    expr = try self.newExprSpan(start, .{ .Attribute = .{
                        .span = undefined,
                        .value = expr,
                        .attr = attr.text,
                        .ctx = .Load,
                    } });
                },
                .LPAR => {
                    expr = try self.finishCall(start, expr);
                },
                .LESS => {
                    // Possibly a template-specialized call: `callee<T...>(...)`.
                    // Only a template if it is followed by a matching '>' and '(';
                    // otherwise '<' belongs to a comparison upstream.
                    const cp = self.checkpoint();
                    if (self.tryTemplateArgs()) |targs| {
                        if (self.peekKind() == .LPAR) {
                            expr = try self.newExprSpan(start, .{ .Specialize = .{ .span = undefined, .value = expr, .args = targs } });
                            expr = try self.finishCall(start, expr);
                        } else {
                            self.restore(cp);
                            break;
                        }
                    } else {
                        self.restore(cp);
                        break;
                    }
                },
                .LSQB => {
                    _ = self.advance();
                    const slice = try self.parseSubscriptSlice();
                    if (self.peekKind() != .RSQB) {
                        self.report(self.peek(), "expected ']' after subscript, found '{s}'", .{self.peek().text});
                        return error.Syntax;
                    }
                    _ = self.advance();
                    expr = try self.newExprSpan(start, .{ .Subscript = .{ .span = undefined, .value = expr, .slice = slice, .ctx = .Load } });
                },
                else => break,
            }
        }
        return expr;
    }

    fn finishCall(self: *Parser, start: usize, callee: *ast.Expr) Fail!*ast.Expr {
        _ = self.advance(); // '('
        var args: std.ArrayList(ast.Arg) = .empty;
        if (self.peekKind() != .RPAR) {
            while (true) {
                // argument: (name '=')? expression
                var name: ?[]const u8 = null;
                if (isNameKind(self.peekKind()) and self.peekAt(1).kind == .EQUAL) {
                    name = self.advance().text;
                    _ = self.advance(); // '='
                }
                const value = try self.parseExpression();
                try args.append(self.alloc, .{
                    .value = value,
                    .name = name,
                    .span = self.spanFrom(self.pos),
                });
                if (self.peekKind() == .COMMA) {
                    _ = self.advance();
                    if (self.peekKind() == .RPAR) break; // trailing comma
                    continue;
                }
                break;
            }
        }
        if (self.peekKind() != .RPAR) {
            self.report(self.peek(), "expected ')' after arguments, found '{s}'", .{self.peek().text});
            return error.Syntax;
        }
        _ = self.advance(); // ')'
        return self.newExprSpan(start, .{ .Call = .{
            .span = undefined,
            .func = callee,
            .args = try args.toOwnedSlice(self.alloc),
        } });
    }

    fn parseSubscriptSlice(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        const first = try self.parseExpression();
        if (self.peekKind() != .COMMA) return first;
        var items: std.ArrayList(ast.Expr) = .empty;
        try items.append(self.alloc, first.*);
        while (self.peekKind() == .COMMA) {
            _ = self.advance();
            if (self.peekKind() == .RSQB) break; // trailing comma
            try items.append(self.alloc, (try self.parseExpression()).*);
        }
        return self.newExprSpan(start, .{ .Tuple = .{ .span = undefined, .elts = try self.sliceExprs(&items), .ctx = .Load } });
    }

    fn parsePrimary(self: *Parser) Fail!*ast.Expr {
        if (self.expr_depth >= max_expr_depth) {
            self.report(self.peek(), "expression too deeply nested", .{});
            return error.Syntax;
        }
        const start = self.pos;
        const tok = self.peek();
        switch (tok.kind) {
            .NAME,
            .TYPE,
            .METHOD,
            .CONST,
            .INPUT,
            .SIMPLE,
            .SERIES,
            .ENUM,
            .AS,
            .BY,
            .TO,
            .VAR,
            .SWITCH,
            .ONCE,
            => {
                _ = self.advance();
                return self.newExprSpan(start, .{ .Name = .{ .span = undefined, .id = tok.text, .ctx = .Load } });
            },
            .TRUE, .FALSE => {
                _ = self.advance();
                return self.newExprSpan(start, .{ .Constant = .{ .span = undefined, .value = .{ .Bool = tok.kind == .TRUE }, .kind = null } });
            },
            .NUMBER => {
                _ = self.advance();
                return self.newExprSpan(start, .{ .Constant = .{ .span = undefined, .value = self.parseNumberValue(tok), .kind = null } });
            },
            .STRING => {
                _ = self.advance();
                const decoded = try self.decodeString(tok);
                return self.newExprSpan(start, .{ .Constant = .{ .span = undefined, .value = .{ .Str = decoded }, .kind = null } });
            },
            .COLOR => {
                _ = self.advance();
                return self.newExprSpan(start, .{ .Constant = .{ .span = undefined, .value = .{ .Str = tok.text }, .kind = "#" } });
            },
            .LPAR => {
                _ = self.advance();
                self.expr_depth += 1;
                defer self.expr_depth -= 1;
                const e = try self.parseExpression();
                if (self.peekKind() != .RPAR) {
                    self.report(self.peek(), "expected ')' after expression, found '{s}'", .{self.peek().text});
                    return error.Syntax;
                }
                _ = self.advance();
                return e;
            },
            .LSQB => {
                _ = self.advance();
                var elts: std.ArrayList(ast.Expr) = .empty;
                if (self.peekKind() != .RSQB) {
                    while (true) {
                        try elts.append(self.alloc, (try self.parseExpression()).*);
                        if (self.peekKind() == .COMMA) {
                            _ = self.advance();
                            if (self.peekKind() == .RSQB) break;
                            continue;
                        }
                        break;
                    }
                }
                if (self.peekKind() != .RSQB) {
                    self.report(self.peek(), "expected ']' after tuple elements, found '{s}'", .{self.peek().text});
                    return error.Syntax;
                }
                _ = self.advance();
                return self.newExprSpan(start, .{ .Tuple = .{ .span = undefined, .elts = try self.sliceExprs(&elts), .ctx = .Load } });
            },
            else => {
                self.report(tok, "expected expression, found '{s}'", .{tok.text});
                return error.Syntax;
            },
        }
    }

    // ── type specifications ─────────────────────────────────────────────

    fn parseAngleClose(self: *Parser) Fail!void {
        if (self.pending_gt > 0) {
            self.pending_gt -= 1;
            return;
        }
        const t = self.peek();
        switch (t.kind) {
            .GREATER => _ = self.advance(),
            .RSHIFT => {
                // `>>` closes this template and credits one synthetic '>' for
                // the enclosing one (PinescriptParser.g4: rshift_closed_type_args).
                _ = self.advance();
                self.pending_gt += 1;
                self.gt_token = t;
            },
            else => {
                self.report(t, "expected '>' to close template arguments, found '{s}'", .{t.text});
                return error.Syntax;
            },
        }
    }

    fn atAngleClose(self: *const Parser) bool {
        if (self.pending_gt > 0) return true;
        const k = self.peekKind();
        return k == .GREATER or k == .RSHIFT;
    }

    /// Parse a `<...>`-delimited type argument list following the consumed '<'.
    /// Returns the single argument, or a Load-Tuple of arguments.
    fn parseTypeArgs(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        var items: std.ArrayList(ast.Expr) = .empty;
        if (self.atAngleClose()) {
            self.report(self.peek(), "expected type argument", .{});
            return error.Syntax;
        }
        while (true) {
            const arg = try self.parseRequiredTypeSpec();
            try items.append(self.alloc, arg.*);
            if (self.peekKind() == .COMMA) {
                _ = self.advance();
                if (self.atAngleClose()) break; // trailing comma
                continue;
            }
            break;
        }
        try self.parseAngleClose();
        if (items.items.len == 1) {
            const p = try self.alloc.create(ast.Expr);
            p.* = items.items[0];
            return p;
        }
        return self.newExprSpan(start, .{ .Tuple = .{ .span = undefined, .elts = try self.sliceExprs(&items), .ctx = .Load } });
    }

    /// Entry for `x<...>` template argument lists in expression position.
    /// Returns null (without consuming anything) when the upcoming tokens do
    /// not form a complete template-argument list followed by a resolution
    /// signal; caller decides what to do (commit or backtrack).
    fn tryTemplateArgs(self: *Parser) ?*ast.Expr {
        if (self.peekKind() != .LESS) return null;
        const cp = self.checkpoint();
        _ = self.advance(); // '<'
        const args = self.parseTypeArgs() catch {
            self.restore(cp);
            return null;
        };
        return args;
    }

    /// `attributed_type_name: name_load (DOT name_load)*`
    fn parseAttributedTypeName(self: *Parser) Fail!?*ast.Expr {
        const start = self.pos;
        if (!isNameKind(self.peekKind())) return null;
        const first = self.advance();
        var e = try self.newExprSpan(start, .{ .Name = .{ .span = undefined, .id = first.text, .ctx = .Load } });
        while (self.peekKind() == .DOT) {
            _ = self.advance();
            if (!isNameKind(self.peekKind())) {
                self.report(self.peek(), "expected name after '.', found '{s}'", .{self.peek().text});
                return error.Syntax;
            }
            const attr = self.advance();
            e = try self.newExprSpan(start, .{ .Attribute = .{ .span = undefined, .value = e, .attr = attr.text, .ctx = .Load } });
        }
        return e;
    }

    /// Full `type_specification`. Returns null — consuming nothing — when the
    /// current position does not start a type. Errors from malformed
    /// type-lookalikes propagate to the caller, which either recovers at a
    /// statement boundary or (via `tryTypeSpec`) rolls back to nothing.
    fn parseTypeSpecInner(self: *Parser) Fail!?*ast.Expr {
        const start = self.pos;
        var qual: ?ast.TypeQual = null;
        if (qualifierKind(self.peekKind())) |q| {
            qual = q;
            _ = self.advance();
        }
        var expr = (try self.parseAttributedTypeName()) orelse {
            if (qual != null) {
                self.report(self.peek(), "expected type name after qualifier, found '{s}'", .{self.peek().text});
                return error.Syntax;
            }
            return null;
        };
        if (self.peekKind() == .LESS) {
            _ = self.advance();
            const args = try self.parseTypeArgs();
            expr = try self.newExprSpan(start, .{ .Specialize = .{ .span = undefined, .value = expr, .args = args } });
        }
        if (self.peekKind() == .LSQB and self.peekAt(1).kind == .RSQB) {
            _ = self.advance();
            _ = self.advance();
            expr = try self.newExprSpan(start, .{ .Subscript = .{ .span = undefined, .value = expr, .slice = null, .ctx = null } });
        }
        if (qual) |q| {
            expr = try self.newExprSpan(start, .{ .Qualify = .{ .span = undefined, .qualifier = q, .value = expr } });
        }
        return expr;
    }

    /// Non-destructive wrapper around `parseTypeSpecInner`: rolls back on any
    /// failure and returns null, so callers can fall back to another path.
    fn tryTypeSpec(self: *Parser) Fail!?*ast.Expr {
        const cp = self.checkpoint();
        const r = self.parseTypeSpecInner() catch |e| {
            self.restore(cp);
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        return r;
    }

    fn parseRequiredTypeSpec(self: *Parser) Fail!*ast.Expr {
        const e = (try self.parseTypeSpecInner()) orelse {
            self.report(self.peek(), "expected type, found '{s}'", .{self.peek().text});
            return error.Syntax;
        };
        return e;
    }

    // ── blocks and statements ───────────────────────────────────────────

    fn parseStatements(self: *Parser, in_block: bool) Fail![]const ast.Stmt {
        var out: std.ArrayList(ast.Stmt) = .empty;
        var guard: u64 = 0;
        while (true) {
            while (self.peekKind() == .NEWLINE) _ = self.advance();
            const k = self.peekKind();
            if (k == .EOF) break;
            if (k == .DEDENT) break;
            if (in_block and k == .ELSE) break;
            guard += 1;
            if (guard > 1_000_000) {
                self.report(self.peek(), "statement limit exceeded", .{});
                break;
            }
            const before = self.pos;
            // A Syntax escaping a statement boundary keeps the statements
            // accumulated so far; the raiser already reported a diagnostic.
            const line = self.parseStatementLine() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => {
                    self.resync();
                    continue;
                },
            };
            for (line) |s| try out.append(self.alloc, s);
            if (line.len == 0 and self.pos == before) _ = self.advance(); // guarantee progress
        }
        return out.toOwnedSlice(self.alloc);
    }

    fn parseLocalBlock(self: *Parser) Fail![]const ast.Stmt {
        if (self.peekKind() == .NEWLINE) {
            while (self.peekKind() == .NEWLINE) _ = self.advance();
            if (self.peekKind() != .INDENT) {
                self.report(self.peek(), "expected indented block, found '{s}'", .{self.peek().text});
                return &.{};
            }
            _ = self.advance(); // INDENT
            if (self.block_depth >= max_block_depth) {
                self.report(self.peek(), "block nesting too deep", .{});
                return &.{};
            }
            self.block_depth += 1;
            const body = try self.parseStatements(true);
            self.block_depth -= 1;
            if (self.peekKind() == .DEDENT) {
                _ = self.advance();
            } else if (self.peekKind() != .EOF) {
                self.report(self.peek(), "expected dedent after block, found '{s}'", .{self.peek().text});
            }
            return body;
        }
        // Inline block: one logical line (possibly comma-separated statements).
        return self.parseStatementLine();
    }

    /// One logical line: simple statements with comma chains, or a trailing
    /// structure. Recovers to the next statement boundary on error.
    fn parseStatementLine(self: *Parser) Fail![]const ast.Stmt {
        const k = self.peekKind();
        // Hard-keyword structures: on failure, recover at statement boundary.
        if (k == .IF or k == .FOR or k == .WHILE) {
            const s = self.parseStructureExpr() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => {
                    self.resync();
                    return &.{};
                },
            };
            return self.oneStmt(.{ .Expr = .{ .span = s.span(), .value = s } });
        }
        // Compound declarations & assignments (handles EXPORT? prefix).
        if (try self.tryCompound()) |s| return self.oneStmt(s);
        // Soft keywords that also act as structure heads; fall back to simple.
        if (k == .SWITCH or k == .ONCE) {
            const cp = self.checkpoint();
            if (self.parseStructureExpr()) |s| {
                return self.oneStmt(.{ .Expr = .{ .span = s.span(), .value = s } });
            } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => self.restore(cp),
            }
        }
        return self.parseSimpleLine();
    }

    fn oneStmt(self: *Parser, stmt: ast.Stmt) Fail![]const ast.Stmt {
        const arr = try self.alloc.alloc(ast.Stmt, 1);
        arr[0] = stmt;
        return arr;
    }

    fn parseSimpleLine(self: *Parser) Fail![]const ast.Stmt {
        var out: std.ArrayList(ast.Stmt) = .empty;
        while (true) {
            const before = self.pos;
            const maybe = try self.parseSimpleStatement();
            if (maybe) |s| {
                try out.append(self.alloc, s);
            } else {
                if (self.pos == before and self.peekKind() != .EOF and self.peekKind() != .DEDENT and self.peekKind() != .NEWLINE)
                    _ = self.advance(); // guarantee progress
                break;
            }
            if (self.peekKind() == .COMMA) {
                _ = self.advance();
                const k = self.peekKind();
                if (k == .NEWLINE or k == .EOF or k == .DEDENT) break; // trailing comma
                if (k == .IF or k == .FOR or k == .WHILE or k == .SWITCH or k == .ONCE) {
                    // `a = 1, if ...` — trailing structure ends the line.
                    const s = self.parseStructureExpr() catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Syntax => {
                            self.resync();
                            return out.toOwnedSlice(self.alloc);
                        },
                    };
                    try out.append(self.alloc, .{ .Expr = .{ .span = s.span(), .value = s } });
                    break;
                }
                continue;
            }
            break;
        }
        // Consume the line terminator if present.
        if (self.peekKind() == .NEWLINE) {
            _ = self.advance();
        } else if (self.peekKind() != .EOF and self.peekKind() != .DEDENT and self.peekKind() != .ELSE) {
            self.report(self.peek(), "expected newline, found '{s}'", .{self.peek().text});
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// A single simple statement (or `null` after diagnostics + resync).
    fn parseSimpleStatement(self: *Parser) Fail!?ast.Stmt {
        const start = self.pos;
        const cp = self.checkpoint();

        var export_flag = false;
        if (self.peekKind() == .EXPORT) {
            _ = self.advance();
            export_flag = true;
        }

        const k = self.peekKind();

        if (k == .IMPORT) {
            const r = try self.parseImport(start);
            if (r == null) self.resync();
            return r;
        }
        if (k == .BREAK) {
            _ = self.advance();
            return ast.Stmt{ .Break = .{ .span = self.spanFrom(start) } };
        }
        if (k == .CONTINUE) {
            _ = self.advance();
            return ast.Stmt{ .Continue = .{ .span = self.spanFrom(start) } };
        }

        if (export_flag and k == .LSQB) {
            // export applies to name initialisations only
            self.report(self.peek(), "unexpected 'export'", .{});
            self.resync();
            return null;
        }

        // Tuple-target initialization: [a, b] = expr
        if (self.peekKind() == .LSQB) {
            if (try self.tryTupleStore()) |tuple| {
                if (self.peekKind() == .EQUAL) {
                    _ = self.advance();
                    const value = (try self.parseValueOrStructure()) orelse {
                        self.resync();
                        return null;
                    };
                    return ast.Stmt{ .Assign = .{
                        .span = self.spanFrom(start),
                        .target = tuple,
                        .value = value,
                        .type = null,
                        .mode = null,
                        .@"export" = if (export_flag) 1 else null,
                        .annotations = &.{},
                    } };
                }
                // Not an assignment: fall through to expression statement.
                self.restore(cp);
            } else {
                self.restore(cp);
            }
        }

        // Declaration-style: [mode] [type] name = expr
        if (!export_flag or true) {
            if (try self.tryVarDecl()) |decl| {
                if (self.peekKind() == .EQUAL) {
                    _ = self.advance();
                    const value = (try self.parseValueOrStructure()) orelse {
                        self.resync();
                        return null;
                    };
                    const target = try self.newExprSpan(decl.name_pos, .{ .Name = .{ .span = undefined, .id = decl.name, .ctx = .Store } });
                    return ast.Stmt{ .Assign = .{
                        .span = self.spanFrom(start),
                        .target = target,
                        .value = value,
                        .type = decl.type_expr,
                        .mode = decl.mode,
                        .@"export" = if (export_flag) 1 else null,
                        .annotations = &.{},
                    } };
                }
                // No '=' — not an assignment; undo and fall through.
                self.restore(cp);
            }
        }

        if (export_flag) {
            self.report(self.tokens[cp.pos], "unexpected 'export'", .{});
            self.resync();
            return null;
        }

        // Repetition target forms: primary (EQUAL|COLONEQUAL|augop) value
        // A leading unary operator (or any non-postfix start) is not an
        // assignment target: fall through to the expression-statement path,
        // which handles unary operators. restore() drops the speculation's
        // diagnostics.
        target_attempt: {
            if (!self.peekStartsPrimary()) break :target_attempt;
            const target_cp = self.checkpoint();
            const target = self.parsePostfix() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => {
                    self.restore(target_cp);
                    break :target_attempt;
                },
            };
            switch (self.peekKind()) {
                .EQUAL => {
                    if (!self.isStoreTarget(target)) {
                        self.report(self.peek(), "cannot assign to this expression", .{});
                        self.resync();
                        return null;
                    }
                    _ = self.advance();
                    const value = (try self.parseValueOrStructure()) orelse {
                        self.resync();
                        return null;
                    };
                    return ast.Stmt{ .ReAssign = .{ .span = self.spanFrom(start), .target = target, .value = value } };
                },
                .COLONEQUAL => {
                    _ = self.advance();
                    self.setStoreCtx(target);
                    const value = (try self.parseValueOrStructure()) orelse {
                        self.resync();
                        return null;
                    };
                    return ast.Stmt{ .ReAssign = .{ .span = self.spanFrom(start), .target = target, .value = value } };
                },
                else => |ak| {
                    if (isAugOp(ak)) {
                        const op = augOpKind(ak);
                        _ = self.advance();
                        self.setStoreCtx(target);
                        const value = (try self.parseValueOrStructure()) orelse {
                            self.resync();
                            return null;
                        };
                        return ast.Stmt{ .AugAssign = .{ .span = self.spanFrom(start), .target = target, .op = op, .value = value } };
                    }
                    // Not an assignment at all: fall through to expression statement.
                    self.restore(target_cp);
                },
            }
        }

        // Expression statement.
        const value = self.parseExpression() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {
                self.resync();
                return null;
            },
        };
        return ast.Stmt{ .Expr = .{ .span = self.spanFrom(start), .value = value } };
    }

    fn peekStartsPrimary(self: *const Parser) bool {
        const k = self.peekKind();
        return isNameKind(k) or k == .NUMBER or k == .STRING or k == .COLOR or
            k == .TRUE or k == .FALSE or k == .LPAR or k == .LSQB or
            k == .NOT or k == .MINUS or k == .PLUS or k == .TILDE;
    }

    /// True if this expression can legally be a reassignment target with '='.
    fn isStoreTarget(_: *const Parser, e: *ast.Expr) bool {
        return switch (e.*) {
            .Name, .Attribute, .Subscript => true,
            else => false,
        };
    }

    /// Flip an assignment-target subtree to Store context (recursive for tuples).
    fn setStoreCtx(self: *Parser, e: *ast.Expr) void {
        switch (e.*) {
            .Name => |*n| n.ctx = .Store,
            .Attribute => |*n| n.ctx = .Store,
            .Subscript => |*n| n.ctx = .Store,
            .Tuple => |*t| {
                t.ctx = .Store;
                const elts: []ast.Expr = @constCast(t.elts);
                for (elts) |*elt| self.setStoreCtx(elt);
            },
            else => {},
        }
    }

    // ── compound constructs (declarations, structured assignments) ─────

    const VarDecl = struct {
        name: []const u8,
        name_pos: usize,
        type_expr: ?*ast.Expr,
        mode: ?ast.DeclMode,
    };

    /// `declaration_mode? type_specification? name_store` — restores and
    /// returns null when the input is not a variable declaration prefix.
    fn tryVarDecl(self: *Parser) Fail!?VarDecl {
        const cp = self.checkpoint();
        var mode: ?ast.DeclMode = null;
        if (self.peekKind() == .VAR) {
            _ = self.advance();
            mode = .Var;
        } else if (self.peekKind() == .VARIP) {
            _ = self.advance();
            mode = .VarIp;
        }
        const after_mode = self.checkpoint();
        // Phase A: full type_specification followed by the declared name
        // (`int x`, `const string x`, `array<float> x`, ...).
        if (try self.tryTypeSpec()) |t| {
            if (isNameKind(self.peekKind())) {
                const name_pos = self.pos;
                const name_tok = self.advance();
                return VarDecl{ .name = name_tok.text, .name_pos = name_pos, .type_expr = t, .mode = mode };
            }
        }
        self.restore(after_mode);
        // Phase B: a lone leading qualifier is the type *name* — `const cs = "x"`
        // has type Name('const'), name `cs` (qualifiers are names in pynescript).
        if (qualifierKind(self.peekKind()) != null) {
            const type_pos = self.pos;
            const type_tok = self.advance();
            if (isNameKind(self.peekKind())) {
                const t = try self.newExprSpan(type_pos, .{ .Name = .{ .span = undefined, .id = type_tok.text, .ctx = .Load } });
                const name_pos = self.pos;
                const name_tok = self.advance();
                return VarDecl{ .name = name_tok.text, .name_pos = name_pos, .type_expr = t, .mode = mode };
            }
            self.restore(after_mode);
        }
        // Phase C: no type at all — a plain declared name (`plain = 0`).
        if (!isNameKind(self.peekKind())) {
            self.restore(cp);
            return null;
        }
        const name_pos = self.pos;
        const name_tok = self.advance();
        return VarDecl{ .name = name_tok.text, .name_pos = name_pos, .type_expr = null, .mode = mode };
    }

    /// Tuple target with Store ctx: `[a, b]`.
    fn tryTupleStore(self: *Parser) Fail!?*ast.Expr {
        if (self.peekKind() != .LSQB) return null;
        const start = self.pos;
        const cp = self.checkpoint();
        _ = self.advance(); // '['
        var items: std.ArrayList(ast.Expr) = .empty;
        if (self.peekKind() != .RSQB) {
            while (true) {
                if (!isNameKind(self.peekKind())) {
                    self.restore(cp);
                    return null;
                }
                const tok_pos = self.pos;
                const tok = self.advance();
                const e = try self.newExprSpan(tok_pos, .{ .Name = .{ .span = undefined, .id = tok.text, .ctx = .Store } });
                try items.append(self.alloc, e.*);
                if (self.peekKind() == .COMMA) {
                    _ = self.advance();
                    if (self.peekKind() == .RSQB) break;
                    continue;
                }
                break;
            }
        }
        if (self.peekKind() != .RSQB) {
            self.restore(cp);
            return null;
        }
        _ = self.advance(); // ']'
        const elts = try self.sliceExprs(&items);
        return try self.newExprSpan(start, .{ .Tuple = .{ .span = undefined, .elts = elts, .ctx = .Store } });
    }

    fn parseValueOrStructure(self: *Parser) Fail!?*ast.Expr {
        const k = self.peekKind();
        if (k == .IF or k == .FOR or k == .WHILE or k == .SWITCH) {
            return self.parseStructureExpr() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => return null,
            };
        }
        return self.parseExpression() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => return null,
        };
    }

    /// Attempt the compound-statement alternatives. Restores on failure.
    fn tryCompound(self: *Parser) Fail!?ast.Stmt {
        if (try self.tryFunctionDecl()) |s| return s;
        if (try self.tryTypeDecl()) |s| return s;
        if (try self.tryEnumDecl()) |s| return s;
        if (try self.tryCompoundAssign()) |s| return s;
        return null;
    }

    const FnParts = struct {
        is_export: bool,
        is_method: bool,
        returns: ?*ast.Expr,
        name: []const u8,
        name_pos: usize,
        args: []const ast.Param,
        body_start: usize,
    };

    fn tryFunctionDecl(self: *Parser) Fail!?ast.Stmt {
        const cp = self.checkpoint();
        var is_export = false;
        if (self.peekKind() == .EXPORT) {
            _ = self.advance();
            is_export = true;
        }
        var is_method = false;
        if (self.peekKind() == .METHOD) {
            _ = self.advance();
            is_method = true;
        }

        // Optional return type: `type_specification name LPAR ...`
        var returns: ?*ast.Expr = null;
        {
            const cp2 = self.checkpoint();
            if (try self.tryTypeSpec()) |ts| {
                if (isNameKind(self.peekKind())) {
                    returns = ts;
                } else {
                    self.restore(cp2);
                }
            }
        }

        if (!isNameKind(self.peekKind())) {
            self.restore(cp);
            return null;
        }
        const name_tok = self.advance();
        if (self.peekKind() != .LPAR) {
            self.restore(cp);
            return null;
        }
        _ = self.advance(); // '('
        const args = (try self.parseParamList()) orelse {
            self.restore(cp);
            return null;
        };
        if (self.peekKind() != .RARROW) {
            self.restore(cp);
            return null;
        }
        _ = self.advance(); // '=>'
        const body = try self.parseLocalBlock();
        const span = self.spanFrom(cp.pos);
        return ast.Stmt{ .FunctionDef = .{
            .span = span,
            .name = name_tok.text,
            .args = args,
            .body = body,
            .returns = returns,
            .method = if (is_method) 1 else 0,
            .@"export" = if (is_export) 1 else 0,
            .annotations = &.{},
        } };
    }

    fn parseParamList(self: *Parser) Fail!?[]const ast.Param {
        // Assumes '(' already consumed.
        var params: std.ArrayList(ast.Param) = .empty;
        if (self.peekKind() == .RPAR) {
            _ = self.advance();
            const owned: []const ast.Param = try params.toOwnedSlice(self.alloc);
            return owned;
        }
        while (true) {
            const cp = self.checkpoint();
            var pname: ?[]const u8 = null;
            var ptype: ?*ast.Expr = null;
            if (try self.tryTypeSpec()) |ts| {
                if (isNameKind(self.peekKind())) {
                    const t = self.advance();
                    pname = t.text;
                    ptype = ts;
                } else {
                    self.restore(cp);
                }
            }
            if (pname == null) {
                if (!isNameKind(self.peekKind())) {
                    self.restore(cp);
                    return null;
                }
                pname = self.advance().text;
            }
            var pdefault: ?*ast.Expr = null;
            if (self.peekKind() == .EQUAL) {
                _ = self.advance();
                pdefault = (self.parseExpression() catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Syntax => {
                        self.restore(cp);
                        return null;
                    },
                });
            }
            try params.append(self.alloc, .{
                .name = pname.?,
                .default = pdefault,
                .type = ptype,
                .span = self.spanFrom(cp.pos),
            });
            if (self.peekKind() == .COMMA) {
                _ = self.advance();
                if (self.peekKind() == .RPAR) break; // trailing comma
                continue;
            }
            break;
        }
        if (self.peekKind() != .RPAR) {
            self.report(self.peek(), "expected ')' after parameters, found '{s}'", .{self.peek().text});
            return null;
        }
        _ = self.advance();
        const owned: []const ast.Param = try params.toOwnedSlice(self.alloc);
        return owned;
    }

    fn tryTypeDecl(self: *Parser) Fail!?ast.Stmt {
        const cp = self.checkpoint();
        var is_export = false;
        if (self.peekKind() == .EXPORT) {
            _ = self.advance();
            is_export = true;
        }
        if (self.peekKind() != .TYPE) {
            self.restore(cp);
            return null;
        }
        _ = self.advance(); // TYPE
        if (!isNameKind(self.peekKind())) {
            self.restore(cp);
            return null;
        }
        const name_tok = self.advance();
        // NEWLINE INDENT fields DEDENT
        if (self.peekKind() != .NEWLINE) {
            self.restore(cp);
            return null;
        }
        while (self.peekKind() == .NEWLINE) _ = self.advance();
        if (self.peekKind() != .INDENT) {
            self.restore(cp);
            return null;
        }
        _ = self.advance(); // INDENT
        var body: std.ArrayList(ast.Stmt) = .empty;
        var guard: u64 = 0;
        while (true) {
            while (self.peekKind() == .NEWLINE) _ = self.advance();
            const k = self.peekKind();
            if (k == .DEDENT or k == .EOF) break;
            guard += 1;
            if (guard > 10000) break;
            const f = self.parseField() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => blk: {
                    self.resync();
                    break :blk null;
                },
            };
            if (f) |fs| try body.append(self.alloc, fs);
        }
        if (self.peekKind() == .DEDENT) _ = self.advance();
        return ast.Stmt{ .TypeDef = .{
            .span = self.spanFrom(cp.pos),
            .name = name_tok.text,
            .body = try body.toOwnedSlice(self.alloc),
            .@"export" = if (is_export) 1 else 0,
            .annotations = &.{},
        } };
    }

    /// VARIP? type_specification name_store (EQUAL expression)? NEWLINE
    fn parseField(self: *Parser) Fail!?ast.Stmt {
        const start = self.pos;
        var mode: ?ast.DeclMode = null;
        if (self.peekKind() == .VARIP) {
            _ = self.advance();
            mode = .VarIp;
        }
        const tspec = try self.parseRequiredTypeSpec();
        if (!isNameKind(self.peekKind())) {
            self.report(self.peek(), "expected field name, found '{s}'", .{self.peek().text});
            return error.Syntax;
        }
        const name_tok = self.advance();
        const target = try self.newExprSpan(self.pos - 1, .{ .Name = .{ .span = undefined, .id = name_tok.text, .ctx = .Store } });
        var value: ?*ast.Expr = null;
        if (self.peekKind() == .EQUAL) {
            _ = self.advance();
            value = try self.parseExpression();
        }
        // consume trailing NEWLINE if present
        if (self.peekKind() == .NEWLINE) _ = self.advance();
        return ast.Stmt{ .Assign = .{
            .span = self.spanFrom(start),
            .target = target,
            .value = value,
            .type = tspec,
            .mode = mode,
            .@"export" = null,
            .annotations = &.{},
        } };
    }

    fn tryEnumDecl(self: *Parser) Fail!?ast.Stmt {
        const cp = self.checkpoint();
        var is_export = false;
        if (self.peekKind() == .EXPORT) {
            _ = self.advance();
            is_export = true;
        }
        if (self.peekKind() != .ENUM) {
            self.restore(cp);
            return null;
        }
        _ = self.advance(); // ENUM
        if (!isNameKind(self.peekKind())) {
            self.restore(cp);
            return null;
        }
        const name_tok = self.advance();
        if (self.peekKind() != .NEWLINE) {
            self.restore(cp);
            return null;
        }
        while (self.peekKind() == .NEWLINE) _ = self.advance();
        if (self.peekKind() != .INDENT) {
            self.restore(cp);
            return null;
        }
        _ = self.advance(); // INDENT
        var body: std.ArrayList(ast.Stmt) = .empty;
        var guard: u64 = 0;
        while (true) {
            while (self.peekKind() == .NEWLINE) _ = self.advance();
            const k = self.peekKind();
            if (k == .DEDENT or k == .EOF) break;
            guard += 1;
            if (guard > 10000) break;
            const start = self.pos;
            if (!isNameKind(self.peekKind())) {
                self.report(self.peek(), "expected enum member name, found '{s}'", .{self.peek().text});
                self.resync();
                continue;
            }
            const name_tok2 = self.advance();
            const target = try self.newExprSpan(start, .{ .Name = .{ .span = undefined, .id = name_tok2.text, .ctx = .Store } });
            var value: ?*ast.Expr = null;
            if (self.peekKind() == .EQUAL) {
                _ = self.advance();
                value = self.parseExpression() catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Syntax => blk: {
                        self.resync();
                        break :blk null;
                    },
                };
            }
            if (self.peekKind() == .NEWLINE) _ = self.advance();
            try body.append(self.alloc, .{ .Assign = .{
                .span = self.spanFrom(start),
                .target = target,
                .value = value,
                .type = null,
                .mode = null,
                .@"export" = null,
                .annotations = &.{},
            } });
        }
        if (self.peekKind() == .DEDENT) _ = self.advance();
        return ast.Stmt{ .EnumDef = .{
            .span = self.spanFrom(cp.pos),
            .name = name_tok.text,
            .body = try body.toOwnedSlice(self.alloc),
            .@"export" = if (is_export) 1 else 0,
            .annotations = &.{},
        } };
    }

    /// compound_variable_initialization / compound_tuple_initialization /
    /// compound_reassignment / compound_augassignment.
    fn tryCompoundAssign(self: *Parser) Fail!?ast.Stmt {
        const cp = self.checkpoint();
        var is_export = false;
        if (self.peekKind() == .EXPORT) {
            _ = self.advance();
            is_export = true;
        }
        // Tuple initialization with structure/expression RHS
        if (!is_export and self.peekKind() == .LSQB) {
            if (try self.tryTupleStore()) |tuple| {
                if (self.peekKind() == .EQUAL) {
                    _ = self.advance();
                    const value = (try self.parseValueOrStructure()) orelse {
                        self.restore(cp);
                        return null;
                    };
                    return @as(?ast.Stmt, try self.finishAssign(cp, tuple, null, null, value, null));
                }
                self.restore(cp);
                return null;
            }
            self.restore(cp);
            return null;
        }
        // Declaration-style with structure RHS (or plain expression RHS — same node).
        if (try self.tryVarDecl()) |decl| {
            if (self.peekKind() == .EQUAL) {
                _ = self.advance();
                const value = (try self.parseValueOrStructure()) orelse {
                    self.restore(cp);
                    return null;
                };
                const target = try self.newExprSpan(decl.name_pos, .{ .Name = .{ .span = undefined, .id = decl.name, .ctx = .Store } });
                return @as(?ast.Stmt, try self.finishAssign(cp, target, decl.type_expr, decl.mode, value, if (is_export) @as(?i64, 1) else null));
            }
            self.restore(cp);
            // Fall through to primary-expression forms.
        }
        // Primary-expression based: `x := v`, `x += v`, `a.b = v` (allowed here
        // too — same diagnostics either way), always as *structured* RHS candidates.
        if (self.peekStartsPrimary()) {
            const target = self.parsePostfix() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => {
                    self.restore(cp);
                    return null;
                },
            };
            switch (self.peekKind()) {
                .COLONEQUAL => {
                    _ = self.advance();
                    self.setStoreCtx(target);
                    const value = (try self.parseValueOrStructure()) orelse {
                        self.restore(cp);
                        return null;
                    };
                    return @as(?ast.Stmt, try self.finishReAssign(cp.pos, target, value));
                },
                .EQUAL => {
                    if (self.isStoreTarget(target)) {
                        _ = self.advance();
                        self.setStoreCtx(target);
                        const value = (try self.parseValueOrStructure()) orelse {
                            self.restore(cp);
                            return null;
                        };
                        return @as(?ast.Stmt, try self.finishReAssign(cp.pos, target, value));
                    }
                    self.restore(cp);
                    return null;
                },
                else => |ak| {
                    if (isAugOp(ak)) {
                        const op = augOpKind(ak);
                        _ = self.advance();
                        self.setStoreCtx(target);
                        const value = (try self.parseValueOrStructure()) orelse {
                            self.restore(cp);
                            return null;
                        };
                        return @as(?ast.Stmt, try self.finishAugAssign(cp.pos, target, op, value));
                    }
                    self.restore(cp);
                    return null;
                },
            }
        }
        self.restore(cp);
        return null;
    }

    fn finishAssign(self: *Parser, cp: Checkpoint, target: *ast.Expr, type_: ?*ast.Expr, mode: ?ast.DeclMode, value: *ast.Expr, export_: ?i64) Fail!ast.Stmt {
        return ast.Stmt{ .Assign = .{
            .span = self.spanFrom(cp.pos),
            .target = target,
            .value = value,
            .type = type_,
            .mode = mode,
            .@"export" = export_,
            .annotations = &.{},
        } };
    }

    fn finishReAssign(self: *Parser, start: usize, target: *ast.Expr, value: *ast.Expr) Fail!ast.Stmt {
        return ast.Stmt{ .ReAssign = .{ .span = self.spanFrom(start), .target = target, .value = value } };
    }

    fn finishAugAssign(self: *Parser, start: usize, target: *ast.Expr, op: ast.BinOpKind, value: *ast.Expr) Fail!ast.Stmt {
        return ast.Stmt{ .AugAssign = .{ .span = self.spanFrom(start), .target = target, .op = op, .value = value } };
    }

    fn parseImport(self: *Parser, start: usize) Fail!?ast.Stmt {
        _ = self.advance(); // IMPORT
        const ns = self.parseNameText() orelse {
            self.report(self.peek(), "expected module namespace after 'import'", .{});
            return null;
        };
        if (self.peekKind() != .SLASH) {
            self.report(self.peek(), "expected '/' in import path, found '{s}'", .{self.peek().text});
            return null;
        }
        _ = self.advance();
        const name = self.parseNameText() orelse {
            self.report(self.peek(), "expected module name after '/', found '{s}'", .{self.peek().text});
            return null;
        };
        if (self.peekKind() != .SLASH) {
            self.report(self.peek(), "expected '/' before import version, found '{s}'", .{self.peek().text});
            return null;
        }
        _ = self.advance();
        if (self.peekKind() != .NUMBER) {
            self.report(self.peek(), "expected version number, found '{s}'", .{self.peek().text});
            return null;
        }
        const num_tok = self.advance();
        const version: ast.Number = switch (self.parseNumberValue(num_tok)) {
            .Int => |v| .{ .Int = v },
            .Float => |v| .{ .Float = v },
            .Bool, .Str => .{ .Int = 0 },
        };
        var alias: ?[]const u8 = null;
        if (self.peekKind() == .AS) {
            _ = self.advance();
            alias = self.parseNameText() orelse {
                self.report(self.peek(), "expected alias name after 'as'", .{});
                return null;
            };
        }
        return ast.Stmt{ .Import = .{
            .span = self.spanFrom(start),
            .namespace = ns,
            .name = name,
            .version = version,
            .alias = alias,
        } };
    }

    fn parseNameText(self: *Parser) ?[]const u8 {
        if (!isNameKind(self.peekKind())) return null;
        return self.advance().text;
    }

    // ── structures ─────────────────────────────────────────────────────

    fn parseStructureExpr(self: *Parser) Fail!*ast.Expr {
        const start = self.pos;
        return switch (self.peekKind()) {
            .IF => self.parseIfStructure(start),
            .FOR => self.parseForStructure(start),
            .WHILE => self.parseWhileStructure(start),
            .SWITCH => self.parseSwitchStructure(start),
            .ONCE => self.parseOnceStructure(start),
            else => {
                self.report(self.peek(), "expected structure, found '{s}'", .{self.peek().text});
                return error.Syntax;
            },
        };
    }

    fn parseIfStructure(self: *Parser, start: usize) Fail!*ast.Expr {
        _ = self.advance(); // IF
        const test_expr = try self.parseExpression();
        const body = try self.parseLocalBlock();
        var orelse_stmts: []const ast.Stmt = &.{};
        if (self.peekKind() == .ELSE) {
            _ = self.advance();
            if (self.peekKind() == .IF) {
                const inner_start = self.pos;
                const inner = try self.parseIfStructure(inner_start);
                const arr = try self.alloc.alloc(ast.Stmt, 1);
                arr[0] = .{ .Expr = .{ .span = inner.span(), .value = inner } };
                orelse_stmts = arr;
            } else {
                orelse_stmts = try self.parseLocalBlock();
            }
        }
        return self.newExprSpan(start, .{ .If = .{ .span = undefined, .@"test" = test_expr, .body = body, .@"orelse" = orelse_stmts } });
    }

    fn parseForStructure(self: *Parser, start: usize) Fail!*ast.Expr {
        _ = self.advance(); // FOR
        var target: *ast.Expr = undefined;
        if (self.peekKind() == .LSQB) {
            target = (try self.tryTupleStore()) orelse {
                self.report(self.peek(), "expected loop target names in '['", .{});
                return error.Syntax;
            };
        } else {
            const cp = self.checkpoint();
            const tspec = try self.tryTypeSpec();
            if (tspec != null and isNameKind(self.peekKind())) {
                const tok = self.advance();
                target = try self.newExprSpan(self.pos - 1, .{ .Name = .{ .span = undefined, .id = tok.text, .ctx = .Store } });
            } else {
                self.restore(cp);
                if (!isNameKind(self.peekKind())) {
                    self.report(self.peek(), "expected loop variable, found '{s}'", .{self.peek().text});
                    return error.Syntax;
                }
                const tok = self.advance();
                target = try self.newExprSpan(self.pos - 1, .{ .Name = .{ .span = undefined, .id = tok.text, .ctx = .Store } });
            }
        }
        if (self.peekKind() == .EQUAL) {
            _ = self.advance();
            const start_expr = try self.parseExpression();
            if (self.peekKind() != .TO) {
                self.report(self.peek(), "expected 'to' in for loop, found '{s}'", .{self.peek().text});
                return error.Syntax;
            }
            _ = self.advance();
            const end_expr = try self.parseExpression();
            var step: ?*ast.Expr = null;
            if (self.peekKind() == .BY) {
                _ = self.advance();
                step = try self.parseExpression();
            }
            const body = try self.parseLocalBlock();
            return self.newExprSpan(start, .{ .ForTo = .{ .span = undefined, .target = target, .start = start_expr, .end = end_expr, .body = body, .step = step } });
        } else if (self.peekKind() == .IN) {
            _ = self.advance();
            const iter = try self.parseExpression();
            const body = try self.parseLocalBlock();
            return self.newExprSpan(start, .{ .ForIn = .{ .span = undefined, .target = target, .iter = iter, .body = body } });
        } else {
            self.report(self.peek(), "expected '=' or 'in' after loop variable, found '{s}'", .{self.peek().text});
            return error.Syntax;
        }
    }

    fn parseWhileStructure(self: *Parser, start: usize) Fail!*ast.Expr {
        _ = self.advance(); // WHILE
        const test_expr = try self.parseExpression();
        const body = try self.parseLocalBlock();
        return self.newExprSpan(start, .{ .While = .{ .span = undefined, .@"test" = test_expr, .body = body } });
    }

    fn parseOnceStructure(self: *Parser, start: usize) Fail!*ast.Expr {
        _ = self.advance(); // ONCE
        var test_expr: ?*ast.Expr = null;
        if (self.peekKind() != .NEWLINE and self.peekKind() != .EOF and self.peekKind() != .DEDENT) {
            test_expr = try self.parseExpression();
        }
        const body = try self.parseLocalBlock();
        return self.newExprSpan(start, .{ .Once = .{ .span = undefined, .@"test" = test_expr, .body = body } });
    }

    fn parseSwitchStructure(self: *Parser, start: usize) Fail!*ast.Expr {
        _ = self.advance(); // SWITCH
        var subject: ?*ast.Expr = null;
        if (self.peekKind() != .NEWLINE) {
            subject = try self.parseExpression();
        }
        while (self.peekKind() == .NEWLINE) _ = self.advance();
        if (self.peekKind() != .INDENT) {
            // Tolerate a switch with no indented body: empty case list.
            return self.newExprSpan(start, .{ .Switch = .{ .span = undefined, .cases = &.{}, .subject = subject } });
        }
        _ = self.advance(); // INDENT
        var cases: std.ArrayList(ast.Case) = .empty;
        var guard: u64 = 0;
        while (true) {
            while (self.peekKind() == .NEWLINE) _ = self.advance();
            const k = self.peekKind();
            if (k == .DEDENT or k == .EOF) break;
            guard += 1;
            if (guard > 1000) break;
            const case_start = self.pos;
            var pattern: ?*ast.Expr = null;
            if (self.peekKind() == .RARROW) {
                _ = self.advance();
            } else {
                var pats: std.ArrayList(ast.Expr) = .empty;
                const first = self.parseExpression() catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Syntax => blk: {
                        self.resync();
                        break :blk null;
                    },
                };
                if (first) |f| {
                    try pats.append(self.alloc, f.*);
                    while (self.peekKind() == .COMMA) {
                        _ = self.advance();
                        const next = self.parseExpression() catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Syntax => break,
                        };
                        try pats.append(self.alloc, next.*);
                    }
                    pattern = if (pats.items.len == 1)
                        try self.newExprSpan(case_start, pats.items[0])
                    else
                        try self.newExprSpan(case_start, .{ .Tuple = .{ .span = undefined, .elts = try self.sliceExprs(&pats), .ctx = .Load } });
                } else continue;
                if (self.peekKind() != .RARROW) {
                    self.report(self.peek(), "expected '=>' after switch pattern, found '{s}'", .{self.peek().text});
                    self.resync();
                    continue;
                }
                _ = self.advance(); // '=>'
            }
            const body = try self.parseLocalBlock();
            try cases.append(self.alloc, .{
                .span = self.spanFrom(case_start),
                .body = body,
                .pattern = pattern,
            });
        }
        if (self.peekKind() == .DEDENT) _ = self.advance();
        return self.newExprSpan(start, .{ .Switch = .{ .span = undefined, .cases = try cases.toOwnedSlice(self.alloc), .subject = subject } });
    }

    // ── annotation comments ─────────────────────────────────────────────

    const AnnKind = enum { s, f, t, v };
    const AnnComment = struct {
        line: u32,
        col: u32,
        kind: AnnKind,
        text: []const u8,
    };

    fn skipWs(text: []const u8, i_in: usize) usize {
        var i = i_in;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
        return i;
    }

    fn wordAt(text: []const u8, i_in: usize) struct { word: []const u8, next: usize } {
        var i = i_in;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
        return .{ .word = text[i_in..i], .next = i };
    }

    /// Classify an `//`-comment per PinescriptCommentParser. Returns the
    /// attachment kind, or null when the comment is not an annotation.
    fn classifyComment(text: []const u8) ?AnnKind {
        if (text.len < 3 or !std.mem.startsWith(u8, text, "//")) return null;
        var i = skipWs(text, 2);
        if (i >= text.len or text[i] != '@') return null;
        i = skipWs(text, i + 1);
        const w = wordAt(text, i);
        const word = w.word;
        i = w.next;
        const eqlW = std.mem.eql;
        // //@version = X   — script-scoped
        if (eqlW(u8, word, "version")) {
            var j = skipWs(text, i);
            if (j < text.len and text[j] == '=') {
                j = skipWs(text, j + 1);
                if (j < text.len) return .s;
            }
            return null;
        }
        // Simple form: //@name <text>
        const simple: ?AnnKind = blk: {
            if (eqlW(u8, word, "description") or eqlW(u8, word, "strategy_alert_message")) break :blk .s;
            if (eqlW(u8, word, "function") or eqlW(u8, word, "returns")) break :blk .f;
            if (eqlW(u8, word, "type")) break :blk .t;
            if (eqlW(u8, word, "variable")) break :blk .v;
            break :blk null;
        };
        if (simple) |kind| {
            const j = skipWs(text, i);
            if (j > i and j < text.len) return kind;
            return null;
        }
        // Named form: //@param <name> <text> / //@field <name> <text>
        if (eqlW(u8, word, "param") or eqlW(u8, word, "field")) {
            const kind: AnnKind = if (eqlW(u8, word, "param")) .f else .t;
            var j = skipWs(text, i);
            if (j == i) return null; // require \s+
            const w2 = wordAt(text, j);
            if (w2.word.len == 0) return null;
            j = skipWs(text, w2.next);
            if (j == w2.next) return null;
            if (j < text.len) return kind;
            return null;
        }
        return null;
    }

    const AnnItem = struct {
        line: u32,
        col: u32,
        seq: u32,
        is_comment: bool,
        comment_idx: usize = 0,
        stmt: ?*ast.Stmt = null,
    };

    const AnnGroup = struct {
        is_comment: bool,
        items: []const AnnItem,
    };

    fn collectStmts(alloc: std.mem.Allocator, items: *std.ArrayList(AnnItem), body: []const ast.Stmt, seq: *u32) error{OutOfMemory}!void {
        for (@constCast(body)) |*stmt| {
            const s: *ast.Stmt = stmt;
            try items.append(alloc, .{ .line = s.span().line, .col = s.span().column, .seq = seq.*, .is_comment = false, .stmt = s });
            seq.* += 2;
            switch (s.*) {
                .FunctionDef => |*d| try collectStmts(alloc, items, d.body, seq),
                .TypeDef => |*d| try collectStmts(alloc, items, d.body, seq),
                .EnumDef => |*d| try collectStmts(alloc, items, d.body, seq),
                .Expr => |*e| try collectExprStmts(alloc, items, e.value, seq),
                .Assign => |*a| if (a.value) |v| try collectExprStmts(alloc, items, v, seq),
                .ReAssign => |*a| try collectExprStmts(alloc, items, a.value, seq),
                .AugAssign => |*a| try collectExprStmts(alloc, items, a.value, seq),
                else => {},
            }
        }
    }

    fn collectExprStmts(alloc: std.mem.Allocator, items: *std.ArrayList(AnnItem), e: *ast.Expr, seq: *u32) error{OutOfMemory}!void {
        switch (e.*) {
            .If => |*n| {
                try collectStmts(alloc, items, n.body, seq);
                try collectStmts(alloc, items, n.@"orelse", seq);
            },
            .ForTo => |*n| try collectStmts(alloc, items, n.body, seq),
            .ForIn => |*n| try collectStmts(alloc, items, n.body, seq),
            .While => |*n| try collectStmts(alloc, items, n.body, seq),
            .Once => |*n| try collectStmts(alloc, items, n.body, seq),
            .Switch => |*n| {
                for (@constCast(n.cases)) |*case| try collectStmts(alloc, items, case.body, seq);
            },
            else => {},
        }
    }

    fn attachAnnotations(alloc: std.mem.Allocator, script: *ast.Script, comments: []const AnnComment) error{OutOfMemory}!void {
        if (comments.len == 0) return;

        var items: std.ArrayList(AnnItem) = .empty;
        var seq: u32 = 0;
        // Statements are enumerated (source order per child) — sort keeps order stable.
        try collectStmts(alloc, &items, script.body, &seq);
        for (items.items) |*item| {
            item.seq = item.seq * 2 + 1; // statements sort after comments at equal position
        }
        for (comments, 0..) |c, i| {
            try items.append(alloc, .{
                .line = c.line,
                .col = c.col,
                .seq = @intCast(i * 2),
                .is_comment = true,
                .comment_idx = i,
            });
        }
        std.mem.sort(AnnItem, items.items, {}, struct {
            fn lt(_: void, a: AnnItem, b: AnnItem) bool {
                if (a.line != b.line) return a.line < b.line;
                if (a.col != b.col) return a.col < b.col;
                return a.seq < b.seq;
            }
        }.lt);

        // Group consecutive same-kind items; statement groups keep first stmt.
        var groups: std.ArrayList(AnnGroup) = .empty;
        var gi: usize = 0;
        while (gi < items.items.len) {
            const is_comment = items.items[gi].is_comment;
            var gj = gi;
            while (gj < items.items.len and items.items[gj].is_comment == is_comment) gj += 1;
            const slice = items.items[gi..gj];
            try groups.append(alloc, .{
                .is_comment = is_comment,
                .items = slice,
            });
            gi = gj;
        }

        // Ensure the first group is a comment group (empty if needed).
        if (groups.items.len > 0 and !groups.items[0].is_comment) {
            try groups.insert(alloc, 0, .{ .is_comment = true, .items = &.{} });
        }

        const collectKind = struct {
            fn run(alloc2: std.mem.Allocator, group: AnnGroup, kind: AnnKind, cs: []const AnnComment) ![]const []const u8 {
                if (!group.is_comment) return &.{};
                var out: std.ArrayList([]const u8) = .empty;
                for (group.items) |item| {
                    const c = cs[item.comment_idx];
                    if (c.kind == kind) try out.append(alloc2, c.text);
                }
                return out.toOwnedSlice(alloc2);
            }
        };

        // Pair (comment group, statement group); first group also feeds the script.
        var script_anns: ?[]const []const u8 = null;
        {
            const first = groups.items[0];
            const s = try collectKind.run(alloc, first, .s, comments);
            if (s.len > 0) script_anns = s;
        }

        var gi2: usize = 0;
        while (gi2 + 1 < groups.items.len) : (gi2 += 2) {
            const cgroup = groups.items[gi2];
            const sgroup = groups.items[gi2 + 1];
            if (!cgroup.is_comment or sgroup.is_comment) continue;
            if (sgroup.items.len == 0) continue;
            const stmt = sgroup.items[0].stmt.?;
            switch (stmt.*) {
                .FunctionDef => {
                    const a = try collectKind.run(alloc, cgroup, .f, comments);
                    if (a.len > 0) stmt.FunctionDef.annotations = a;
                },
                .TypeDef => {
                    const a = try collectKind.run(alloc, cgroup, .t, comments);
                    if (a.len > 0) stmt.TypeDef.annotations = a;
                },
                .Assign => {
                    const a = try collectKind.run(alloc, cgroup, .v, comments);
                    if (a.len > 0) stmt.Assign.annotations = a;
                },
                else => {},
            }
        }

        // Trailing comment group: its script-scoped annotations are appended.
        if (groups.items.len > 1 and groups.items.len % 2 == 1) {
            const last = groups.items[groups.items.len - 1];
            if (last.is_comment) {
                const extra = try collectKind.run(alloc, last, .s, comments);
                if (extra.len > 0) {
                    if (script_anns) |existing| {
                        var merged: std.ArrayList([]const u8) = .empty;
                        try merged.appendSlice(alloc, existing);
                        try merged.appendSlice(alloc, extra);
                        script_anns = try merged.toOwnedSlice(alloc);
                    } else {
                        script_anns = extra;
                    }
                }
            }
        }
        if (script_anns) |s| script.annotations = s;
    }
};

/// Parse Pine Script source. Never fails on bad syntax; diagnostics are
/// attached to the result. Only allocation failure is fatal.
pub fn parse(gpa: std.mem.Allocator, source: []const u8) ParseError!ParseResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const lex = lexer_mod.tokenize(a, source) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
    };

    var tokens: std.ArrayList(Token) = .empty;
    var comments: std.ArrayList(Parser.AnnComment) = .empty;
    for (lex.tokens) |tok| {
        switch (tok.channel) {
            .default => try tokens.append(a, tok),
            .comment => {
                if (Parser.classifyComment(tok.text)) |kind| {
                    try comments.append(a, .{ .line = tok.line, .col = tok.column, .kind = kind, .text = tok.text });
                }
            },
            .hidden => {},
        }
    }

    var diags: std.ArrayList(Diagnostic) = .empty;
    try diags.appendSlice(a, lex.diagnostics);

    var parser = Parser{
        .alloc = a,
        .tokens = try tokens.toOwnedSlice(a),
        .diags = diags,
    };

    // Backstop: per-statement errors are already recovered inside
    // parseStatements; if a Syntax ever escapes, degrade to a partial
    // script with a diagnostic instead of failing the whole parse.
    const body = parser.parseStatements(false) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => blk: {
            parser.report(parser.peek(), "syntax error", .{});
            break :blk @as([]const ast.Stmt, &.{});
        },
    };

    // Stray DEDENTs at top level (unbalanced indentation already diagnosed by the lexer).
    while (parser.peekKind() == .DEDENT) {
        parser.report(parser.peek(), "unexpected dedent", .{});
        _ = parser.advance();
    }

    const script = try a.create(ast.Script);
    script.* = .{
        .span = .{ .start = 0, .end = source.len, .line = 1, .column = 0 },
        .body = body,
        .annotations = &.{},
    };

    try Parser.attachAnnotations(a, script, comments.items);

    return .{
        .arena = arena,
        .script = script,
        .diagnostics = parser.diags.items,
    };
}
