// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `unparse` — AST → Pine Script source, byte-identical to PYNE's
//! `pynescript.ast.helper.unparse()` for every AST shape the parser produces.
//!
//! Mirrors `pynescript/ast/unparser.py` exactly: the same fill/indent model
//! (4 spaces per block, newline before every filled line after the first
//! fragment), the same precedence table (`TEST` … `ATOM`, `next()` tightens),
//! the same parenthesization test (`assigned > own`), the same `else if`
//! flattening, type-body field/method reordering, and the same literal
//! formatting (Python `repr` floats, PYNE's triple-quote / `repr` / JSON
//! string fallbacks).
//!
//! The byte target is `tests/golden/unparse/<fixture>.txt`, generated from
//! PYNE by `scripts/unparse_golden.py`; this module must reproduce it, not
//! merely re-parse. `tests/golden_unparse_test.zig` enforces both the byte
//! comparison and the `dump(parse(unparse(parse(src)))) == dump(parse(src))`
//! fixed point.
//!
//! Ownership: the returned slice is allocated with the caller's allocator and
//! must be freed by the caller. No state outlives a call; nothing panics on an
//! AST the parser can produce (unsupported constant `kind` values fall back to
//! normal literal rendering instead of Python's join-time TypeError).

const std = @import("std");
const ast = @import("ast.zig");
const ast_dump = @import("ast_dump.zig");

// Precedence levels, values identical to `pynescript.ast.unparser.Precedence`
// (higher binds tighter). `EQ` and `INEQ` are distinct levels in PYNE even
// though `CMP` is an alias for `INEQ`; keep the numbers exact because
// `next()` is plain `+1`.
const P_TEST: u8 = 1;
const P_OR: u8 = 2;
const P_AND: u8 = 3;
const P_BITOR: u8 = 4;
const P_BITXOR: u8 = 5;
const P_BITAND: u8 = 6;
const P_EQ: u8 = 7;
const P_INEQ: u8 = 8;
const P_CMP: u8 = P_INEQ;
const P_SHIFT: u8 = 9;
const P_EXPR: u8 = 10;
const P_ARITH: u8 = 11;
const P_TERM: u8 = 12;
const P_FACTOR: u8 = 13;
const P_ATOM: u8 = 14;

/// Errors from unparsing. `anyerror` is explicit on purpose: the render
/// methods are mutually recursive, and an inferred error set would form a
/// dependency loop. The only real failures are allocation errors.
pub const UnparseError = anyerror;

/// `Precedence.next()`: one level tighter, clamped at `ATOM`.
fn nextPrec(p: u8) u8 {
    return if (p >= P_ATOM) P_ATOM else p + 1;
}

/// Unparse a full script exactly as PYNE's `unparse()` would.
/// The caller owns the returned slice.
pub fn unparse(allocator: std.mem.Allocator, script: *const ast.Script) UnparseError![]u8 {
    var u = Unparser{ .alloc = allocator };
    defer u.out.deinit(allocator);
    try u.renderScript(script);
    return u.out.toOwnedSlice(allocator);
}

const Unparser = struct {
    alloc: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    indent: usize = 0,
    /// Mirrors `if self._source:` — true once any fragment (even an empty
    /// indent prefix) has been appended. The joined buffer may still be empty.
    started: bool = false,

    const spaces = "                                                                ";

    fn append(self: *Unparser, s: []const u8) UnparseError!void {
        self.started = true;
        try self.out.appendSlice(self.alloc, s);
    }

    fn appendByte(self: *Unparser, c: u8) UnparseError!void {
        self.started = true;
        try self.out.append(self.alloc, c);
    }

    fn print(self: *Unparser, comptime fmt: []const u8, args: anytype) UnparseError!void {
        self.started = true;
        try self.out.print(self.alloc, fmt, args);
    }

    /// PYNE `fill(text)`: newline only when the fragment list is non-empty,
    /// then the current indent prefix, then *text*.
    fn fill(self: *Unparser, text: []const u8) UnparseError!void {
        if (self.started) try self.out.append(self.alloc, '\n');
        self.started = true;
        var remaining = self.indent * 4;
        while (remaining > 0) {
            const chunk = @min(remaining, spaces.len);
            try self.out.appendSlice(self.alloc, spaces[0..chunk]);
            remaining -= chunk;
        }
        try self.out.appendSlice(self.alloc, text);
    }

    fn renderBlock(self: *Unparser, body: []const ast.Stmt) UnparseError!void {
        self.indent += 1;
        defer self.indent -= 1;
        try self.renderStmts(body);
    }

    fn renderCases(self: *Unparser, cases: []const ast.Case) UnparseError!void {
        self.indent += 1;
        defer self.indent -= 1;
        for (cases) |*case| try self.renderCase(case);
    }

    fn renderAnnotations(self: *Unparser, annotations: []const []const u8) UnparseError!void {
        if (annotations.len == 0) return;
        for (annotations) |annotation| try self.fill(annotation);
        try self.fill("");
    }

    // ── roots and statements ────────────────────────────────────────────

    fn renderScript(self: *Unparser, script: *const ast.Script) UnparseError!void {
        for (script.annotations) |annotation| try self.fill(annotation);
        try self.renderStmts(script.body);
    }

    fn renderStmts(self: *Unparser, body: []const ast.Stmt) UnparseError!void {
        for (body) |*stmt| try self.renderStmt(stmt);
    }

    fn renderStmt(self: *Unparser, stmt: *const ast.Stmt) UnparseError!void {
        switch (stmt.*) {
            .Expr => |*n| {
                try self.fill("");
                try self.renderExpr(n.value, P_TEST);
            },
            .Assign => |*n| {
                try self.fill("");
                try self.renderAnnotations(n.annotations);
                if (n.@"export") |value| {
                    if (value != 0) try self.append("export ");
                }
                if (n.mode) |mode| {
                    try self.append(switch (mode) {
                        .Var => "var",
                        .VarIp => "varip",
                    });
                    try self.append(" ");
                }
                if (n.type) |ty| {
                    try self.renderExpr(ty, P_TEST);
                    try self.append(" ");
                }
                try self.renderExpr(n.target, P_TEST);
                if (n.value) |value| {
                    try self.append(" = ");
                    try self.renderExpr(value, P_TEST);
                }
            },
            .ReAssign => |*n| {
                try self.fill("");
                try self.renderExpr(n.target, P_TEST);
                try self.append(" := ");
                try self.renderExpr(n.value, P_TEST);
            },
            .AugAssign => |*n| {
                try self.fill("");
                try self.renderExpr(n.target, P_TEST);
                try self.append(" ");
                try self.append(binText(n.op));
                try self.append("= ");
                try self.renderExpr(n.value, P_TEST);
            },
            .Import => |*n| {
                try self.fill("");
                try self.append("import ");
                try self.append(n.namespace);
                try self.append("/");
                try self.append(n.name);
                try self.append("/");
                try self.renderNumber(n.version);
                if (n.alias) |alias| {
                    try self.append(" as ");
                    try self.append(alias);
                }
            },
            .Break => {
                try self.fill("break");
            },
            .Continue => {
                try self.fill("continue");
            },
            .FunctionDef => |*n| {
                try self.fill("");
                try self.renderAnnotations(n.annotations);
                if (n.@"export") |value| {
                    if (value != 0) try self.append("export ");
                }
                if (n.method) |value| {
                    if (value != 0) try self.append("method ");
                }
                if (n.returns) |returns| {
                    try self.renderExpr(returns, P_TEST);
                    try self.append(" ");
                }
                try self.append(n.name);
                try self.append("(");
                for (n.args, 0..) |*param, i| {
                    if (i != 0) try self.append(", ");
                    try self.renderParam(param);
                }
                try self.append(") => ");
                if (n.body.len == 1 and n.body[0] == .Expr) {
                    try self.renderExpr(n.body[0].Expr.value, P_TEST);
                } else {
                    try self.renderBlock(n.body);
                }
            },
            .TypeDef => |*n| {
                try self.fill("");
                try self.renderAnnotations(n.annotations);
                if (n.@"export") |value| {
                    if (value != 0) try self.append("export ");
                }
                try self.append("type ");
                try self.append(n.name);
                self.indent += 1;
                defer self.indent -= 1;
                // PYNE emits fields first, then `method` members, regardless
                // of their original order in the type body.
                for (n.body) |*member| {
                    if (!isMethodDef(member)) try self.renderStmt(member);
                }
                for (n.body) |*member| {
                    if (isMethodDef(member)) try self.renderStmt(member);
                }
            },
            .EnumDef => |*n| {
                try self.fill("");
                try self.renderAnnotations(n.annotations);
                if (n.@"export") |value| {
                    if (value != 0) try self.append("export ");
                }
                try self.append("enum ");
                try self.append(n.name);
                try self.renderBlock(n.body);
            },
        }
    }

    fn renderParam(self: *Unparser, param: *const ast.Param) UnparseError!void {
        if (param.type) |ty| {
            try self.renderExpr(ty, P_TEST);
            try self.append(" ");
        }
        try self.append(param.name);
        if (param.default) |default| {
            try self.append("=");
            try self.renderExpr(default, P_TEST);
        }
    }

    fn renderArg(self: *Unparser, arg: *const ast.Arg) UnparseError!void {
        if (arg.name) |name| {
            try self.append(name);
            try self.append("=");
        }
        try self.renderExpr(arg.value, P_TEST);
    }

    fn renderCase(self: *Unparser, case: *const ast.Case) UnparseError!void {
        try self.fill("");
        if (case.pattern) |pattern| {
            switch (pattern.*) {
                .Tuple => |*tuple| {
                    if (tuple.elts.len > 0) {
                        for (tuple.elts, 0..) |*elt, i| {
                            if (i != 0) try self.append(", ");
                            try self.renderExpr(elt, P_TEST);
                        }
                    } else {
                        try self.renderExpr(pattern, P_TEST);
                    }
                },
                else => try self.renderExpr(pattern, P_TEST),
            }
            try self.append(" ");
        }
        try self.append("=> ");
        if (case.body.len == 1 and case.body[0] == .Expr) {
            try self.renderExpr(case.body[0].Expr.value, P_TEST);
        } else {
            try self.renderBlock(case.body);
        }
    }

    // ── expressions ─────────────────────────────────────────────────────

    fn renderExpr(self: *Unparser, expr: *const ast.Expr, assigned: u8) UnparseError!void {
        switch (expr.*) {
            .BoolOp => |*n| try self.renderBoolOp(n, assigned),
            .BinOp => |*n| try self.renderBinOp(n, assigned),
            .UnaryOp => |*n| try self.renderUnaryOp(n, assigned),
            .Conditional => |*n| try self.renderConditional(n, assigned),
            .Compare => |*n| try self.renderCompare(n, assigned),
            .Call => |*n| try self.renderCall(n),
            .Constant => |*n| try self.renderConstant(n),
            .Attribute => |*n| try self.renderAttribute(n),
            .Subscript => |*n| try self.renderSubscript(n),
            .Name => |*n| try self.append(n.id),
            .Tuple => |*n| try self.renderTuple(n),
            .ForTo => |*n| try self.renderForTo(n),
            .ForIn => |*n| try self.renderForIn(n),
            .While => |*n| try self.renderWhile(n),
            .If => |*n| try self.renderIf(n),
            .Switch => |*n| try self.renderSwitch(n),
            .Once => |*n| try self.renderOnce(n),
            .Qualify => |*n| try self.renderQualify(n),
            .Specialize => |*n| try self.renderSpecialize(n),
        }
    }

    fn renderBoolOp(self: *Unparser, n: *const ast.BoolOp, assigned: u8) UnparseError!void {
        const own = boolPrec(n.op);
        const needs = assigned > own;
        if (needs) try self.append("(");
        var level = own;
        for (n.values, 0..) |*value, i| {
            if (i != 0) try self.append(if (n.op == .And) " and " else " or ");
            // PYNE raises the level per operand so chains stay left-associative.
            level = nextPrec(level);
            try self.renderExpr(value, level);
        }
        if (needs) try self.append(")");
    }

    fn renderBinOp(self: *Unparser, n: *const ast.BinOp, assigned: u8) UnparseError!void {
        const own = binPrec(n.op);
        const needs = assigned > own;
        if (needs) try self.append("(");
        try self.renderExpr(n.left, own);
        try self.append(binTextSpaced(n.op));
        try self.renderExpr(n.right, nextPrec(own));
        if (needs) try self.append(")");
    }

    fn renderUnaryOp(self: *Unparser, n: *const ast.UnaryOp, assigned: u8) UnparseError!void {
        const own = P_FACTOR;
        const needs = assigned > own;
        if (needs) try self.append("(");
        try self.append(switch (n.op) {
            .Not => "not ",
            .UAdd => "+",
            .USub => "-",
            .Invert => "~",
        });
        try self.renderExpr(n.operand, own);
        if (needs) try self.append(")");
    }

    fn renderConditional(self: *Unparser, n: *const ast.Conditional, assigned: u8) UnparseError!void {
        const needs = assigned > P_TEST;
        if (needs) try self.append("(");
        const tighter = nextPrec(P_TEST);
        try self.renderExpr(n.@"test", tighter);
        try self.append(" ? ");
        try self.renderExpr(n.body, tighter);
        try self.append(" : ");
        try self.renderExpr(n.@"orelse", P_TEST);
        if (needs) try self.append(")");
    }

    fn renderCompare(self: *Unparser, n: *const ast.Compare, assigned: u8) UnparseError!void {
        const needs = assigned > P_CMP;
        if (needs) try self.append("(");
        const tighter = nextPrec(P_CMP);
        try self.renderExpr(n.left, tighter);
        for (n.ops, 0..) |op, i| {
            try self.append(cmpTextSpaced(op));
            if (i < n.comparators.len) try self.renderExpr(&n.comparators[i], tighter);
        }
        if (needs) try self.append(")");
    }

    fn renderCall(self: *Unparser, n: *const ast.Call) UnparseError!void {
        try self.renderExpr(n.func, P_ATOM);
        try self.append("(");
        for (n.args, 0..) |*arg, i| {
            if (i != 0) try self.append(", ");
            try self.renderArg(arg);
        }
        try self.append(")");
    }

    fn renderAttribute(self: *Unparser, n: *const ast.Attribute) UnparseError!void {
        try self.renderExpr(n.value, P_ATOM);
        try self.append(".");
        try self.append(n.attr);
    }

    fn renderSubscript(self: *Unparser, n: *const ast.Subscript) UnparseError!void {
        try self.renderExpr(n.value, P_ATOM);
        try self.append("[");
        if (n.slice) |slice| {
            switch (slice.*) {
                .Tuple => |*tuple| {
                    for (tuple.elts, 0..) |*elt, i| {
                        if (i != 0) try self.append(", ");
                        try self.renderExpr(elt, P_TEST);
                    }
                },
                else => try self.renderExpr(slice, P_TEST),
            }
        }
        try self.append("]");
    }

    fn renderTuple(self: *Unparser, n: *const ast.Tuple) UnparseError!void {
        try self.append("[");
        for (n.elts, 0..) |*elt, i| {
            if (i != 0) try self.append(", ");
            try self.renderExpr(elt, P_TEST);
        }
        try self.append("]");
    }

    fn renderQualify(self: *Unparser, n: *const ast.Qualify) UnparseError!void {
        try self.append(switch (n.qualifier) {
            .Const => "const",
            .Input => "input",
            .Simple => "simple",
            .Series => "series",
        });
        try self.append(" ");
        try self.renderExpr(n.value, P_TEST);
    }

    fn renderSpecialize(self: *Unparser, n: *const ast.Specialize) UnparseError!void {
        try self.renderExpr(n.value, P_ATOM);
        try self.append("<");
        switch (n.args.*) {
            .Tuple => |*tuple| {
                for (tuple.elts, 0..) |*elt, i| {
                    if (i != 0) try self.append(", ");
                    try self.renderExpr(elt, P_TEST);
                }
            },
            else => try self.renderExpr(n.args, P_TEST),
        }
        try self.append(">");
    }

    // Block statements in expression position: PYNE's visitors append the
    // head inline and fill their bodies, so `x = if ...` keeps the same
    // multiline shape.
    fn renderForTo(self: *Unparser, n: *const ast.ForTo) UnparseError!void {
        try self.append("for ");
        try self.renderExpr(n.target, P_TEST);
        try self.append(" = ");
        try self.renderExpr(n.start, P_TEST);
        try self.append(" to ");
        try self.renderExpr(n.end, P_TEST);
        if (n.step) |step| {
            try self.append(" by ");
            try self.renderExpr(step, P_TEST);
        }
        try self.renderBlock(n.body);
    }

    fn renderForIn(self: *Unparser, n: *const ast.ForIn) UnparseError!void {
        try self.append("for ");
        try self.renderExpr(n.target, P_TEST);
        try self.append(" in ");
        try self.renderExpr(n.iter, P_TEST);
        try self.renderBlock(n.body);
    }

    fn renderWhile(self: *Unparser, n: *const ast.While) UnparseError!void {
        try self.append("while ");
        try self.renderExpr(n.@"test", P_TEST);
        try self.renderBlock(n.body);
    }

    fn renderIf(self: *Unparser, n: *const ast.If) UnparseError!void {
        try self.append("if ");
        try self.renderExpr(n.@"test", P_TEST);
        try self.renderBlock(n.body);
        var node = n;
        while (elseIfValue(node.@"orelse")) |nested| {
            node = nested;
            try self.fill("else if ");
            try self.renderExpr(node.@"test", P_TEST);
            try self.renderBlock(node.body);
        }
        if (node.@"orelse".len > 0) {
            try self.fill("else");
            try self.renderBlock(node.@"orelse");
        }
    }

    fn renderSwitch(self: *Unparser, n: *const ast.Switch) UnparseError!void {
        try self.append("switch");
        if (n.subject) |subject| {
            try self.append(" ");
            try self.renderExpr(subject, P_TEST);
        }
        try self.renderCases(n.cases);
    }

    fn renderOnce(self: *Unparser, n: *const ast.Once) UnparseError!void {
        try self.append("once");
        if (n.@"test") |condition| {
            try self.append(" ");
            try self.renderExpr(condition, P_TEST);
        }
        try self.renderBlock(n.body);
    }

    // ── literals ────────────────────────────────────────────────────────

    fn renderNumber(self: *Unparser, number: ast.Number) UnparseError!void {
        switch (number) {
            .Int => |value| try self.print("{d}", .{value}),
            .Float => |value| {
                self.started = true;
                try ast_dump.pyReprFloat(&self.out, self.alloc, value);
            },
        }
    }

    fn renderConstant(self: *Unparser, n: *const ast.Constant) UnparseError!void {
        // PYNE: a truthy `kind` means the value is an already-formatted raw
        // token. Only strings can be appended there; other payloads would be a
        // TypeError in Python, so fall through to normal rendering instead.
        if (n.kind) |kind| {
            if (kind.len > 0) {
                switch (n.value) {
                    .Str => |value| {
                        try self.append(value);
                        return;
                    },
                    else => {},
                }
            }
        }
        switch (n.value) {
            .Bool => |value| try self.append(if (value) "true" else "false"),
            .Int => |value| try self.print("{d}", .{value}),
            .Float => |value| {
                self.started = true;
                try ast_dump.pyReprFloat(&self.out, self.alloc, value);
            },
            .Str => |value| try self.renderString(value),
        }
    }

    fn renderString(self: *Unparser, value: []const u8) UnparseError!void {
        if (std.mem.indexOfScalar(u8, value, '\n') != null or
            std.mem.indexOfScalar(u8, value, '\r') != null)
        {
            // PYNE prefers Pine v6 triple-quoted forms for multiline values.
            if (std.mem.indexOf(u8, value, "\"\"\"") == null) {
                try self.append("\"\"\"");
                try self.append(value);
                try self.append("\"\"\"");
            } else if (std.mem.indexOf(u8, value, "'''") == null) {
                try self.append("'''");
                try self.append(value);
                try self.append("'''");
            } else {
                try self.jsonString(value);
            }
            return;
        }
        if (isPlainString(value)) {
            try self.append("\"");
            try self.append(value);
            try self.append("\"");
        } else if (std.mem.indexOfScalar(u8, value, '"') != null and
            std.mem.indexOfScalar(u8, value, '\'') == null)
        {
            // `repr(value)`: the value contains `"` and no `'`, so Python picks
            // single quotes; ast_dump.reprStr is byte-identical for that case.
            self.started = true;
            try ast_dump.reprStr(&self.out, self.alloc, value);
        } else {
            try self.jsonString(value);
        }
    }

    /// `json.dumps(value, ensure_ascii=False)` for the fallback path.
    fn jsonString(self: *Unparser, value: []const u8) UnparseError!void {
        try self.append("\"");
        for (value) |c| {
            switch (c) {
                '"' => try self.append("\\\""),
                '\\' => try self.append("\\\\"),
                0x08 => try self.append("\\b"),
                0x0c => try self.append("\\f"),
                '\n' => try self.append("\\n"),
                '\r' => try self.append("\\r"),
                '\t' => try self.append("\\t"),
                else => {
                    if (c < 0x20) {
                        try self.print("\\u{x:0>4}", .{c});
                    } else {
                        // ensure_ascii=False: UTF-8 bytes (and DEL) pass through.
                        try self.appendByte(c);
                    }
                },
            }
        }
        try self.append("\"");
    }
};

/// `_STR_SPECIAL`: characters that force PYNE's slow string paths.
fn isPlainString(value: []const u8) bool {
    for (value) |c| {
        switch (c) {
            '\\', '"', '\n', '\r', '\t', 0x08, 0x0c => return false,
            else => {},
        }
    }
    return true;
}

fn isMethodDef(stmt: *const ast.Stmt) bool {
    return switch (stmt.*) {
        .FunctionDef => |*n| if (n.method) |value| value != 0 else false,
        else => false,
    };
}

/// PYNE's `else if` flattening test: `orelse` is exactly one Expr whose value
/// is an If node.
fn elseIfValue(body: []const ast.Stmt) ?*const ast.If {
    if (body.len != 1) return null;
    return switch (body[0]) {
        .Expr => |*n| switch (n.value.*) {
            .If => |*nested| nested,
            else => null,
        },
        else => null,
    };
}

fn boolPrec(op: ast.BoolOpKind) u8 {
    return switch (op) {
        .And => P_AND,
        .Or => P_OR,
    };
}

fn binPrec(op: ast.BinOpKind) u8 {
    return switch (op) {
        .Add, .Sub => P_ARITH,
        .Mult, .Div, .Mod => P_TERM,
        .BitAnd => P_BITAND,
        .BitOr => P_BITOR,
        .BitXor => P_BITXOR,
        .LShift, .RShift => P_SHIFT,
    };
}

fn binText(op: ast.BinOpKind) []const u8 {
    return switch (op) {
        .Add => "+",
        .Sub => "-",
        .Mult => "*",
        .Div => "/",
        .Mod => "%",
        .BitAnd => "&",
        .BitOr => "|",
        .BitXor => "^",
        .LShift => "<<",
        .RShift => ">>",
    };
}

fn binTextSpaced(op: ast.BinOpKind) []const u8 {
    return switch (op) {
        .Add => " + ",
        .Sub => " - ",
        .Mult => " * ",
        .Div => " / ",
        .Mod => " % ",
        .BitAnd => " & ",
        .BitOr => " | ",
        .BitXor => " ^ ",
        .LShift => " << ",
        .RShift => " >> ",
    };
}

fn cmpTextSpaced(op: ast.CmpOp) []const u8 {
    return switch (op) {
        .Eq => " == ",
        .NotEq => " != ",
        .Lt => " < ",
        .LtE => " <= ",
        .Gt => " > ",
        .GtE => " >= ",
    };
}

comptime {
    // Keep the table values honest if someone edits the constants.
    if (P_TEST != 1 or P_OR != 2 or P_AND != 3 or P_BITOR != 4 or
        P_BITXOR != 5 or P_BITAND != 6 or P_EQ != 7 or P_INEQ != 8 or
        P_SHIFT != 9 or P_EXPR != 10 or P_ARITH != 11 or P_TERM != 12 or
        P_FACTOR != 13 or P_ATOM != 14)
    {
        @compileError("Precedence constants must match pynescript.ast.unparser.Precedence");
    }
}
