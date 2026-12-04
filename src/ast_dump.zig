// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `ast_dump` — byte-for-byte port of `pynescript.ast.helper.dump` with
//! `annotate_fields=True, include_attributes=False, indent=None`, i.e. exactly
//! what `scripts/ast_dump.py` writes to `tests/golden/ast/*.txt`.
//!
//! Rules mirrored from the Python implementation:
//!   * every field prints as `name=value`, in the ASDL field order;
//!   * optionals print as `None` when unset (PYNE prints every `_fields`
//!     entry; nothing is skipped for this node set);
//!   * lists print as `[a, b]`, empty list as `[]`, elements joined by `, `;
//!   * nodes print as `ClassName(field=value, ...)`;
//!   * scalars use Python `repr`: `True`/`False`/`None`, ints bare,
//!     floats CPython shortest-roundtrip with `1e+16`-style exponents,
//!     strings single-quoted (double-quoted iff the value contains `'` and
//!     no `"`), control chars escaped as `\xHH`, `\n`, `\r`, `\t`, `\\`.
//!
//! Spans are never printed (PYNE dumps with `include_attributes=False`).
//! The output has no trailing newline, matching `tests/golden/ast/*.txt`.

const std = @import("std");
const ast = @import("ast.zig");

/// Dump a `Script` exactly as `pynescript.ast.helper.dump(script)` would.
/// The caller owns the returned slice.
pub fn dump(allocator: std.mem.Allocator, script: *const ast.Script) ![]u8 {
    var d = Dump{ .alloc = allocator };
    defer d.buf.deinit(d.alloc);
    try writeScript(&d, script);
    return d.buf.toOwnedSlice(d.alloc);
}

const Dump = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn raw(self: *Dump, s: []const u8) !void {
        try self.buf.appendSlice(self.alloc, s);
    }

    fn print(self: *Dump, comptime fmt: []const u8, args: anytype) !void {
        try self.buf.print(self.alloc, fmt, args);
    }

    fn commaSep(self: *Dump, items: []const []const u8) !void {
        for (items, 0..) |item, i| {
            if (i != 0) try self.raw(", ");
            try self.raw(item);
        }
    }
};

// ---------------------------------------------------------------------------
// Python repr scalars
// ---------------------------------------------------------------------------

/// Python `repr(str)`: single quotes, `\"` stays raw, control characters
/// escaped. Non-ASCII printable characters pass through as UTF-8.
pub fn reprStr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    const has_single = std.mem.indexOfScalar(u8, s, '\'') != null;
    const has_double = std.mem.indexOfScalar(u8, s, '"') != null;
    const quote: u8 = if (has_single and !has_double) '"' else '\'';
    try out.append(alloc, quote);
    for (s) |c| {
        switch (c) {
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20 or c == 0x7f) {
                    try out.print(alloc, "\\x{x:0>2}", .{c});
                } else {
                    // Printable bytes and non-ASCII (UTF-8) pass through;
                    // only the active quote character is backslash-escaped.
                    if (c == quote) try out.append(alloc, '\\');
                    try out.append(alloc, c);
                }
            },
        }
    }
    try out.append(alloc, quote);
}

/// CPython `repr(float)`: shortest string that round-trips; fixed notation
/// for `-4 <= exp10 < 16`, scientific otherwise (`1e+16`, `5e-324`),
/// `-0.0` preserved, `nan`/`inf` bare.
pub fn pyReprFloat(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: f64) !void {
    if (std.math.isNan(value)) return out.appendSlice(alloc, "nan");
    if (std.math.isPositiveInf(value)) return out.appendSlice(alloc, "inf");
    if (std.math.isNegativeInf(value)) return out.appendSlice(alloc, "-inf");
    if (value == 0.0) return out.appendSlice(alloc, if (std.math.signbit(value)) "-0.0" else "0.0");

    const sign: []const u8 = if (value < 0) "-" else "";
    const abs = @abs(value);

    // Zig's {e} yields the shortest round-trip digits, e.g. "1.5e0", "5e-324".
    var sci_buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&sci_buf, "{e}", .{abs}) catch unreachable; // fits: max ~25 chars for f64
    const e_idx = std.mem.indexOfScalar(u8, sci, 'e') orelse unreachable;
    const mant = sci[0..e_idx];
    const exp10 = try std.fmt.parseInt(i32, sci[e_idx + 1 ..], 10);

    // Dotless mantissa digits, trailing zeros trimmed.
    var digits_buf: [24]u8 = undefined;
    var dn: usize = 0;
    for (mant) |c| {
        if (c == '.') continue;
        digits_buf[dn] = c;
        dn += 1;
    }
    var digits: []const u8 = digits_buf[0..dn];
    while (digits.len > 0 and digits[digits.len - 1] == '0') digits = digits[0 .. digits.len - 1];
    if (digits.len == 0) digits = "0";
    const k: i32 = @intCast(digits.len);

    try out.appendSlice(alloc, sign);
    if (exp10 >= -4 and exp10 < 16) {
        // Fixed notation.
        if (exp10 >= k - 1) {
            // All digits are integer digits; pad with zeros.
            try out.appendSlice(alloc, digits);
            var i: i32 = k - 1;
            while (i < exp10) : (i += 1) try out.append(alloc, '0');
            try out.appendSlice(alloc, ".0");
        } else if (exp10 >= 0) {
            const split: usize = @intCast(exp10 + 1);
            try out.appendSlice(alloc, digits[0..split]);
            try out.append(alloc, '.');
            try out.appendSlice(alloc, digits[split..]);
        } else {
            try out.appendSlice(alloc, "0.");
            var i: i32 = 0;
            while (i < -exp10 - 1) : (i += 1) try out.append(alloc, '0');
            try out.appendSlice(alloc, digits);
        }
    } else {
        // Scientific notation, exponent signed with at least two digits.
        try out.appendSlice(alloc, digits[0..1]);
        if (digits.len > 1) {
            try out.append(alloc, '.');
            try out.appendSlice(alloc, digits[1..]);
        }
        try out.append(alloc, 'e');
        try out.append(alloc, if (exp10 < 0) '-' else '+');
        var exp_buf: [8]u8 = undefined;
        const exp_str = std.fmt.bufPrint(&exp_buf, "{d}", .{@abs(exp10)}) catch unreachable;
        if (exp_str.len < 2) try out.append(alloc, '0');
        try out.appendSlice(alloc, exp_str);
    }
}

fn writeConstantValue(d: *Dump, v: ast.ConstantValue) !void {
    switch (v) {
        .Int => |i| try d.print("{d}", .{i}),
        .Float => |f| try pyReprFloat(&d.buf, d.alloc, f),
        .Bool => |b| try d.raw(if (b) "True" else "False"),
        .Str => |s| try reprStr(&d.buf, d.alloc, s),
    }
}

fn writeNumber(d: *Dump, v: ast.Number) !void {
    switch (v) {
        .Int => |i| try d.print("{d}", .{i}),
        .Float => |f| try pyReprFloat(&d.buf, d.alloc, f),
    }
}

fn writeOptStr(d: *Dump, s: ?[]const u8) !void {
    if (s) |v| try reprStr(&d.buf, d.alloc, v) else try d.raw("None");
}

fn writeOptInt(d: *Dump, v: ?i64) !void {
    if (v) |i| try d.print("{d}", .{i}) else try d.raw("None");
}

/// Write `key=` (the field name half of `key=value`).
fn field(d: *Dump, name: []const u8) !void {
    try d.raw(name);
    try d.raw("=");
}

fn optExpr(d: *Dump, e: ?*const ast.Expr) !void {
    if (e) |x| try writeExpr(d, x) else try d.raw("None");
}

// ---------------------------------------------------------------------------
// Leaf enums → `Name()`
// ---------------------------------------------------------------------------

fn writeExprCtx(d: *Dump, c: ast.ExprCtx) !void {
    try d.raw(switch (c) {
        .Load => "Load()",
        .Store => "Store()",
    });
}

fn writeDeclMode(d: *Dump, m: ast.DeclMode) !void {
    try d.raw(switch (m) {
        .Var => "Var()",
        .VarIp => "VarIp()",
    });
}

fn writeOptDeclMode(d: *Dump, m: ?ast.DeclMode) !void {
    if (m) |x| try writeDeclMode(d, x) else try d.raw("None");
}

fn writeTypeQual(d: *Dump, q: ast.TypeQual) !void {
    try d.raw(switch (q) {
        .Const => "Const()",
        .Input => "Input()",
        .Simple => "Simple()",
        .Series => "Series()",
    });
}

fn writeBinOpKind(d: *Dump, op: ast.BinOpKind) !void {
    try d.raw(switch (op) {
        .Add => "Add()",
        .Sub => "Sub()",
        .Mult => "Mult()",
        .Div => "Div()",
        .Mod => "Mod()",
        .BitAnd => "BitAnd()",
        .BitOr => "BitOr()",
        .BitXor => "BitXor()",
        .LShift => "LShift()",
        .RShift => "RShift()",
    });
}

fn writeBoolOpKind(d: *Dump, op: ast.BoolOpKind) !void {
    try d.raw(switch (op) {
        .And => "And()",
        .Or => "Or()",
    });
}

fn writeUnaryOpKind(d: *Dump, op: ast.UnaryOpKind) !void {
    try d.raw(switch (op) {
        .Not => "Not()",
        .UAdd => "UAdd()",
        .USub => "USub()",
        .Invert => "Invert()",
    });
}

fn writeCmpOp(d: *Dump, op: ast.CmpOp) !void {
    try d.raw(switch (op) {
        .Eq => "Eq()",
        .NotEq => "NotEq()",
        .Lt => "Lt()",
        .LtE => "LtE()",
        .Gt => "Gt()",
        .GtE => "GtE()",
    });
}

fn writeStringList(d: *Dump, items: []const []const u8) !void {
    try d.raw("[");
    for (items, 0..) |item, i| {
        if (i != 0) try d.raw(", ");
        try reprStr(&d.buf, d.alloc, item);
    }
    try d.raw("]");
}

fn writeExprList(d: *Dump, items: []const ast.Expr) !void {
    try d.raw("[");
    for (items, 0..) |*item, i| {
        if (i != 0) try d.raw(", ");
        try writeExpr(d, item);
    }
    try d.raw("]");
}

fn writeCmpOpList(d: *Dump, items: []const ast.CmpOp) !void {
    try d.raw("[");
    for (items, 0..) |item, i| {
        if (i != 0) try d.raw(", ");
        try writeCmpOp(d, item);
    }
    try d.raw("]");
}

fn writeStmtList(d: *Dump, items: []const ast.Stmt) !void {
    try d.raw("[");
    for (items, 0..) |*item, i| {
        if (i != 0) try d.raw(", ");
        try writeStmt(d, item);
    }
    try d.raw("]");
}

fn writeParamList(d: *Dump, items: []const ast.Param) !void {
    try d.raw("[");
    for (items, 0..) |*item, i| {
        if (i != 0) try d.raw(", ");
        try writeParam(d, item);
    }
    try d.raw("]");
}

fn writeArgList(d: *Dump, items: []const ast.Arg) !void {
    try d.raw("[");
    for (items, 0..) |*item, i| {
        if (i != 0) try d.raw(", ");
        try writeArg(d, item);
    }
    try d.raw("]");
}

fn writeCaseList(d: *Dump, items: []const ast.Case) !void {
    try d.raw("[");
    for (items, 0..) |*item, i| {
        if (i != 0) try d.raw(", ");
        try writeCase(d, item);
    }
    try d.raw("]");
}

// ---------------------------------------------------------------------------
// Node writers (field order = ASDL field order)
// ---------------------------------------------------------------------------

fn writeParam(d: *Dump, p: *const ast.Param) !void {
    try d.raw("Param(");
    try field(d, "name");
    try reprStr(&d.buf, d.alloc, p.name);
    try d.raw(", ");
    try field(d, "default");
    try optExpr(d, p.default);
    try d.raw(", ");
    try field(d, "type");
    try optExpr(d, p.type);
    try d.raw(")");
}

fn writeArg(d: *Dump, a: *const ast.Arg) !void {
    try d.raw("Arg(");
    try field(d, "value");
    try writeExpr(d, a.value);
    try d.raw(", ");
    try field(d, "name");
    try writeOptStr(d, a.name);
    try d.raw(")");
}

fn writeCase(d: *Dump, c: *const ast.Case) !void {
    try d.raw("Case(");
    try field(d, "body");
    try writeStmtList(d, c.body);
    try d.raw(", ");
    try field(d, "pattern");
    try optExpr(d, c.pattern);
    try d.raw(")");
}

fn writeExpr(d: *Dump, e: *const ast.Expr) anyerror!void {
    switch (e.*) {
        .BoolOp => |n| {
            try d.raw("BoolOp(");
            try field(d, "op");
            try writeBoolOpKind(d, n.op);
            try d.raw(", ");
            try field(d, "values");
            try writeExprList(d, n.values);
            try d.raw(")");
        },
        .BinOp => |n| {
            try d.raw("BinOp(");
            try field(d, "left");
            try writeExpr(d, n.left);
            try d.raw(", ");
            try field(d, "op");
            try writeBinOpKind(d, n.op);
            try d.raw(", ");
            try field(d, "right");
            try writeExpr(d, n.right);
            try d.raw(")");
        },
        .UnaryOp => |n| {
            try d.raw("UnaryOp(");
            try field(d, "op");
            try writeUnaryOpKind(d, n.op);
            try d.raw(", ");
            try field(d, "operand");
            try writeExpr(d, n.operand);
            try d.raw(")");
        },
        .Conditional => |n| {
            try d.raw("Conditional(");
            try field(d, "test");
            try writeExpr(d, n.@"test");
            try d.raw(", ");
            try field(d, "body");
            try writeExpr(d, n.body);
            try d.raw(", ");
            try field(d, "orelse");
            try writeExpr(d, n.@"orelse");
            try d.raw(")");
        },
        .Compare => |n| {
            try d.raw("Compare(");
            try field(d, "left");
            try writeExpr(d, n.left);
            try d.raw(", ");
            try field(d, "ops");
            try writeCmpOpList(d, n.ops);
            try d.raw(", ");
            try field(d, "comparators");
            try writeExprList(d, n.comparators);
            try d.raw(")");
        },
        .Call => |n| {
            try d.raw("Call(");
            try field(d, "func");
            try writeExpr(d, n.func);
            try d.raw(", ");
            try field(d, "args");
            try writeArgList(d, n.args);
            try d.raw(")");
        },
        .Constant => |n| {
            try d.raw("Constant(");
            try field(d, "value");
            try writeConstantValue(d, n.value);
            try d.raw(", ");
            try field(d, "kind");
            try writeOptStr(d, n.kind);
            try d.raw(")");
        },
        .Attribute => |n| {
            try d.raw("Attribute(");
            try field(d, "value");
            try writeExpr(d, n.value);
            try d.raw(", ");
            try field(d, "attr");
            try reprStr(&d.buf, d.alloc, n.attr);
            try d.raw(", ");
            try field(d, "ctx");
            try writeExprCtx(d, n.ctx);
            try d.raw(")");
        },
        .Subscript => |n| {
            try d.raw("Subscript(");
            try field(d, "value");
            try writeExpr(d, n.value);
            try d.raw(", ");
            try field(d, "slice");
            try optExpr(d, n.slice);
            try d.raw(", ");
            try field(d, "ctx");
            if (n.ctx) |ctx| try writeExprCtx(d, ctx) else try d.raw("None");
            try d.raw(")");
        },
        .Name => |n| {
            try d.raw("Name(");
            try field(d, "id");
            try reprStr(&d.buf, d.alloc, n.id);
            try d.raw(", ");
            try field(d, "ctx");
            try writeExprCtx(d, n.ctx);
            try d.raw(")");
        },
        .Tuple => |n| {
            try d.raw("Tuple(");
            try field(d, "elts");
            try writeExprList(d, n.elts);
            try d.raw(", ");
            try field(d, "ctx");
            try writeExprCtx(d, n.ctx);
            try d.raw(")");
        },
        .ForTo => |n| {
            try d.raw("ForTo(");
            try field(d, "target");
            try writeExpr(d, n.target);
            try d.raw(", ");
            try field(d, "start");
            try writeExpr(d, n.start);
            try d.raw(", ");
            try field(d, "end");
            try writeExpr(d, n.end);
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(", ");
            try field(d, "step");
            try optExpr(d, n.step);
            try d.raw(")");
        },
        .ForIn => |n| {
            try d.raw("ForIn(");
            try field(d, "target");
            try writeExpr(d, n.target);
            try d.raw(", ");
            try field(d, "iter");
            try writeExpr(d, n.iter);
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(")");
        },
        .While => |n| {
            try d.raw("While(");
            try field(d, "test");
            try writeExpr(d, n.@"test");
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(")");
        },
        .If => |n| {
            try d.raw("If(");
            try field(d, "test");
            try writeExpr(d, n.@"test");
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(", ");
            try field(d, "orelse");
            try writeStmtList(d, n.@"orelse");
            try d.raw(")");
        },
        .Switch => |n| {
            try d.raw("Switch(");
            try field(d, "cases");
            try writeCaseList(d, n.cases);
            try d.raw(", ");
            try field(d, "subject");
            try optExpr(d, n.subject);
            try d.raw(")");
        },
        .Once => |n| {
            try d.raw("Once(");
            try field(d, "test");
            try optExpr(d, n.@"test");
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(")");
        },
        .Qualify => |n| {
            try d.raw("Qualify(");
            try field(d, "qualifier");
            try writeTypeQual(d, n.qualifier);
            try d.raw(", ");
            try field(d, "value");
            try writeExpr(d, n.value);
            try d.raw(")");
        },
        .Specialize => |n| {
            try d.raw("Specialize(");
            try field(d, "value");
            try writeExpr(d, n.value);
            try d.raw(", ");
            try field(d, "args");
            try writeExpr(d, n.args);
            try d.raw(")");
        },
    }
}

fn writeStmt(d: *Dump, s: *const ast.Stmt) anyerror!void {
    switch (s.*) {
        .Expr => |n| {
            try d.raw("Expr(");
            try field(d, "value");
            try writeExpr(d, n.value);
            try d.raw(")");
        },
        .Assign => |n| {
            try d.raw("Assign(");
            try field(d, "target");
            try writeExpr(d, n.target);
            try d.raw(", ");
            try field(d, "value");
            try optExpr(d, n.value);
            try d.raw(", ");
            try field(d, "type");
            try optExpr(d, n.type);
            try d.raw(", ");
            try field(d, "mode");
            try writeOptDeclMode(d, n.mode);
            try d.raw(", ");
            try field(d, "export");
            try writeOptInt(d, n.@"export");
            try d.raw(", ");
            try field(d, "annotations");
            try writeStringList(d, n.annotations);
            try d.raw(")");
        },
        .ReAssign => |n| {
            try d.raw("ReAssign(");
            try field(d, "target");
            try writeExpr(d, n.target);
            try d.raw(", ");
            try field(d, "value");
            try writeExpr(d, n.value);
            try d.raw(")");
        },
        .AugAssign => |n| {
            try d.raw("AugAssign(");
            try field(d, "target");
            try writeExpr(d, n.target);
            try d.raw(", ");
            try field(d, "op");
            try writeBinOpKind(d, n.op);
            try d.raw(", ");
            try field(d, "value");
            try writeExpr(d, n.value);
            try d.raw(")");
        },
        .Import => |n| {
            try d.raw("Import(");
            try field(d, "namespace");
            try reprStr(&d.buf, d.alloc, n.namespace);
            try d.raw(", ");
            try field(d, "name");
            try reprStr(&d.buf, d.alloc, n.name);
            try d.raw(", ");
            try field(d, "version");
            try writeNumber(d, n.version);
            try d.raw(", ");
            try field(d, "alias");
            try writeOptStr(d, n.alias);
            try d.raw(")");
        },
        .Break => try d.raw("Break()"),
        .Continue => try d.raw("Continue()"),
        .FunctionDef => |n| {
            try d.raw("FunctionDef(");
            try field(d, "name");
            try reprStr(&d.buf, d.alloc, n.name);
            try d.raw(", ");
            try field(d, "args");
            try writeParamList(d, n.args);
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(", ");
            try field(d, "returns");
            try optExpr(d, n.returns);
            try d.raw(", ");
            try field(d, "method");
            try writeOptInt(d, n.method);
            try d.raw(", ");
            try field(d, "export");
            try writeOptInt(d, n.@"export");
            try d.raw(", ");
            try field(d, "annotations");
            try writeStringList(d, n.annotations);
            try d.raw(")");
        },
        .TypeDef => |n| {
            try d.raw("TypeDef(");
            try field(d, "name");
            try reprStr(&d.buf, d.alloc, n.name);
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(", ");
            try field(d, "export");
            try writeOptInt(d, n.@"export");
            try d.raw(", ");
            try field(d, "annotations");
            try writeStringList(d, n.annotations);
            try d.raw(")");
        },
        .EnumDef => |n| {
            try d.raw("EnumDef(");
            try field(d, "name");
            try reprStr(&d.buf, d.alloc, n.name);
            try d.raw(", ");
            try field(d, "body");
            try writeStmtList(d, n.body);
            try d.raw(", ");
            try field(d, "export");
            try writeOptInt(d, n.@"export");
            try d.raw(", ");
            try field(d, "annotations");
            try writeStringList(d, n.annotations);
            try d.raw(")");
        },
    }
}

fn writeScript(d: *Dump, s: *const ast.Script) !void {
    try d.raw("Script(");
    try field(d, "body");
    try writeStmtList(d, s.body);
    try d.raw(", ");
    try field(d, "annotations");
    try writeStringList(d, s.annotations);
    try d.raw(")");
}

// ---------------------------------------------------------------------------
// Tests — the renderer is the slice-2a contract with pynescript's dump();
// these pin it down node by node against Python-produced output.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn dumpScript(script: *const ast.Script) ![]u8 {
    return dump(testing.allocator, script);
}

fn expectDump(script: *const ast.Script, expected: []const u8) !void {
    const actual = try dumpScript(script);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

fn constStr(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    return arena.dupe(u8, s);
}

fn oneExpr(allocator: std.mem.Allocator, e: ast.Expr) !*ast.Expr {
    const p = try allocator.create(ast.Expr);
    p.* = e;
    return p;
}

fn exprSlice(allocator: std.mem.Allocator, items: []const ast.Expr) ![]const ast.Expr {
    return allocator.dupe(ast.Expr, items);
}

fn stmtSlice(allocator: std.mem.Allocator, items: []const ast.Stmt) ![]const ast.Stmt {
    return allocator.dupe(ast.Stmt, items);
}

fn nameLoad(allocator: std.mem.Allocator, id: []const u8) !*ast.Expr {
    return oneExpr(allocator, .{ .Name = .{ .id = id, .ctx = .Load } });
}

fn constInt(allocator: std.mem.Allocator, v: i64) !*ast.Expr {
    return oneExpr(allocator, .{ .Constant = .{ .value = .{ .Int = v } } });
}

test "pyReprFloat matches CPython repr" {
    const cases = [_]struct { v: f64, want: []const u8 }{
        .{ .v = 0.0, .want = "0.0" },
        .{ .v = -0.0, .want = "-0.0" },
        .{ .v = 1.0, .want = "1.0" },
        .{ .v = 2.5, .want = "2.5" },
        .{ .v = 1.5, .want = "1.5" },
        .{ .v = 0.1, .want = "0.1" },
        .{ .v = 0.30000000000000004, .want = "0.30000000000000004" },
        .{ .v = 100.0, .want = "100.0" },
        .{ .v = 2.0, .want = "2.0" },
        .{ .v = 3.5, .want = "3.5" },
        .{ .v = 1e15, .want = "1000000000000000.0" },
        .{ .v = 1e16, .want = "1e+16" },
        .{ .v = 1e-4, .want = "0.0001" },
        .{ .v = 1e-5, .want = "1e-05" },
        .{ .v = 5e-324, .want = "5e-324" },
        .{ .v = 1e100, .want = "1e+100" },
        .{ .v = 1e308, .want = "1e+308" },
        .{ .v = 123456.789, .want = "123456.789" },
        .{ .v = 0.0025, .want = "0.0025" },
        .{ .v = 12345.0, .want = "12345.0" },
        .{ .v = 123456.0, .want = "123456.0" },
        .{ .v = 1234567.0, .want = "1234567.0" },
        .{ .v = 12345678.0, .want = "12345678.0" },
        .{ .v = 123456789.0, .want = "123456789.0" },
        .{ .v = 1234567890.0, .want = "1234567890.0" },
        .{ .v = 12345678901.0, .want = "12345678901.0" },
        .{ .v = 123456789012.0, .want = "123456789012.0" },
        .{ .v = 1234567890123.0, .want = "1234567890123.0" },
        .{ .v = 12345678901234.0, .want = "12345678901234.0" },
        .{ .v = 123456789012345.0, .want = "123456789012345.0" },
        .{ .v = 1234567890123456.0, .want = "1234567890123456.0" },
        .{ .v = 1.2345678901234568e16, .want = "1.2345678901234568e+16" },
        .{ .v = 0.00001, .want = "1e-05" },
        .{ .v = 0.0001, .want = "0.0001" },
        .{ .v = 1234.5, .want = "1234.5" },
        .{ .v = 12345.6, .want = "12345.6" },
        .{ .v = 123456.7, .want = "123456.7" },
        .{ .v = 1234567.8, .want = "1234567.8" },
        .{ .v = 12345678.9, .want = "12345678.9" },
        .{ .v = 16.0, .want = "16.0" },
        .{ .v = 1e6, .want = "1000000.0" },
        .{ .v = 1e7, .want = "10000000.0" },
        .{ .v = 1e14, .want = "100000000000000.0" },
        .{ .v = 12345.678, .want = "12345.678" },
    };
    for (cases) |case| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try pyReprFloat(&buf, testing.allocator, case.v);
        try testing.expectEqualStrings(case.want, buf.items);
    }
}

test "pyReprFloat nan/inf match Python" {
    const inf = std.math.inf(f64);
    const cases = [_]struct { v: f64, want: []const u8 }{
        .{ .v = std.math.nan(f64), .want = "nan" },
        .{ .v = inf, .want = "inf" },
        .{ .v = -inf, .want = "-inf" },
    };
    for (cases) |case| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try pyReprFloat(&buf, testing.allocator, case.v);
        try testing.expectEqualStrings(case.want, buf.items);
    }
}

test "reprStr matches CPython repr" {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "", .want = "''" },
        .{ .in = "plain", .want = "'plain'" },
        .{ .in = "a'b", .want = "\"a'b\"" },
        .{ .in = "a\"b", .want = "'a\"b'" },
        .{ .in = "a'b\"c", .want = "'a\\'b\"c'" },
        .{ .in = "a\\b", .want = "'a\\\\b'" },
        .{ .in = "a\nb", .want = "'a\\nb'" },
        .{ .in = "a\tb", .want = "'a\\tb'" },
        .{ .in = "a\rb", .want = "'a\\rb'" },
        .{ .in = "\x07\x1f\x7f", .want = "'\\x07\\x1f\\x7f'" },
        .{ .in = "héllo", .want = "'héllo'" },
        .{ .in = "'\\\"", .want = "'\\'\\\\\"'" },
    };
    for (cases) |case| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try reprStr(&buf, testing.allocator, case.in);
        try testing.expectEqualStrings(case.want, buf.items);
    }
}
// ---------------------------------------------------------------------------
// Golden reconstruction tests: hand-built ASTs dumped byte-for-byte against
// the checked-in PYNE goldens (tests/golden/ast/*.txt). These pin the
// renderer against real pynescript output, not just my reading of it.
// ---------------------------------------------------------------------------

fn aexpr(arena: std.mem.Allocator, e: ast.Expr) !*ast.Expr {
    const p = try arena.create(ast.Expr);
    p.* = e;
    return p;
}

fn nameExpr(arena: std.mem.Allocator, id: []const u8, ctx: ast.ExprCtx) !*ast.Expr {
    return aexpr(arena, .{ .Name = .{ .id = try arena.dupe(u8, id), .ctx = ctx } });
}

fn constStrExpr(arena: std.mem.Allocator, value: []const u8) !*ast.Expr {
    return aexpr(arena, .{ .Constant = .{ .value = .{ .Str = try arena.dupe(u8, value) } } });
}

fn constIntExpr(arena: std.mem.Allocator, value: i64) !*ast.Expr {
    return aexpr(arena, .{ .Constant = .{ .value = .{ .Int = value } } });
}

fn constFloatExpr(arena: std.mem.Allocator, value: f64) !*ast.Expr {
    return aexpr(arena, .{ .Constant = .{ .value = .{ .Float = value } } });
}

fn callExpr(arena: std.mem.Allocator, func: *ast.Expr, args: []const ast.Arg) !*ast.Expr {
    return aexpr(arena, .{ .Call = .{ .func = func, .args = args } });
}

fn callArgs(allocator: std.mem.Allocator, items: []const ast.Arg) ![]const ast.Arg {
    return allocator.dupe(ast.Arg, items);
}

fn exprList(allocator: std.mem.Allocator, items: []const ast.Expr) ![]const ast.Expr {
    return allocator.dupe(ast.Expr, items);
}

fn stmtList(allocator: std.mem.Allocator, items: []const ast.Stmt) ![]const ast.Stmt {
    return allocator.dupe(ast.Stmt, items);
}

fn strList(allocator: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    return allocator.dupe([]const u8, items);
}

fn callArg(value: *ast.Expr, name: ?[]const u8) ast.Arg {
    return .{ .value = value, .name = name };
}

fn scriptOf(allocator: std.mem.Allocator, body: []const ast.Stmt, annotations: []const []const u8) !*ast.Script {
    const s = try allocator.create(ast.Script);
    s.* = .{ .body = body, .annotations = annotations };
    return s;
}

fn expectDumpEqualsGolden(allocator: std.mem.Allocator, script: *const ast.Script, expected: []const u8) !void {
    const actual = try dump(allocator, script);
    defer allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

const PLOT_CLOSE_GOLDEN =
    "Script(body=[Expr(value=Call(func=Name(id='indicator', ctx=Load()), args=[Arg(value=Constant(value='fp_plot_close', kind=None), name=None)])), Expr(value=Call(func=Name(id='plot', ctx=Load()), args=[Arg(value=Name(id='close', ctx=Load()), name=None), Arg(value=Constant(value='close', kind=None), name='title')]))], annotations=['//@version=5'])";

const IMPORT_VERSIONS_GOLDEN =
    "Script(body=[Import(namespace='a', name='b', version=1, alias=None), Import(namespace='c', name='d', version=2.5, alias=None), Import(namespace='e', name='f', version=10, alias='ef'), Expr(value=Call(func=Name(id='indicator', ctx=Load()), args=[Arg(value=Constant(value='import_versions', kind=None), name=None)])), Expr(value=Call(func=Name(id='plot', ctx=Load()), args=[Arg(value=Name(id='close', ctx=Load()), name=None)]))], annotations=['//@version=5'])";

const ANNOTATIONS_GOLDEN =
    "Script(body=[Expr(value=Call(func=Name(id='indicator', ctx=Load()), args=[Arg(value=Constant(value='annotations', kind=None), name=None)])), Expr(value=Call(func=Name(id='plot', ctx=Load()), args=[Arg(value=Name(id='close', ctx=Load()), name=None)]))], annotations=['//@version=5', '//@description \"annotation probe\"'])";

const EXPORT_ASSIGN_GOLDEN =
    "Script(body=[Assign(target=Name(id='x', ctx=Store()), value=Constant(value=42, kind=None), type=None, mode=None, export=1, annotations=[]), Assign(target=Name(id='message', ctx=Store()), value=Constant(value='hi', kind=None), type=Name(id='const', ctx=Load()), mode=None, export=1, annotations=[]), Assign(target=Name(id='counter', ctx=Store()), value=Constant(value=0, kind=None), type=None, mode=Var(), export=1, annotations=[]), Expr(value=Call(func=Name(id='plot', ctx=Load()), args=[Arg(value=Name(id='close', ctx=Load()), name=None)]))], annotations=['//@version=5'])";

const TYPES_GOLDEN =
    "Script(body=[Expr(value=Call(func=Name(id='indicator', ctx=Load()), args=[Arg(value=Constant(value='types', kind=None), name=None)])), TypeDef(name='Point', body=[Assign(target=Name(id='x', ctx=Store()), value=None, type=Name(id='float', ctx=Load()), mode=None, export=None, annotations=[]), Assign(target=Name(id='y', ctx=Store()), value=Constant(value=1.5, kind=None), type=Name(id='float', ctx=Load()), mode=None, export=None, annotations=[]), Assign(target=Name(id='samples', ctx=Store()), value=None, type=Specialize(value=Name(id='array', ctx=Load()), args=Name(id='int', ctx=Load())), mode=None, export=None, annotations=[])], export=0, annotations=[]), Expr(value=Call(func=Name(id='plot', ctx=Load()), args=[Arg(value=Name(id='close', ctx=Load()), name=None)]))], annotations=['//@version=5'])";

const FUNCTION_ANNOTATIONS_GOLDEN =
    "Script(body=[FunctionDef(name='double', args=[Param(name='source', default=None, type=None)], body=[Expr(value=BinOp(left=Name(id='source', ctx=Load()), op=Mult(), right=Constant(value=2, kind=None)))], returns=None, method=0, export=0, annotations=['//@function doubles the input', '//@param source the source series']), Expr(value=Call(func=Name(id='plot', ctx=Load()), args=[Arg(value=Call(func=Name(id='double', ctx=Load()), args=[Arg(value=Name(id='close', ctx=Load()), name=None)]), name=None)]))], annotations=['//@version=5'])";

test "dump matches golden plot_close.txt" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const indicator_call = try callExpr(arena, try nameExpr(arena, "indicator", .Load), try callArgs(arena, &.{
        callArg(try constStrExpr(arena, "fp_plot_close"), null),
    }));
    const plot_call = try callExpr(arena, try nameExpr(arena, "plot", .Load), try callArgs(arena, &.{
        callArg(try nameExpr(arena, "close", .Load), null),
        callArg(try constStrExpr(arena, "close"), "title"),
    }));

    const body = try stmtList(arena, &.{
        .{ .Expr = .{ .value = indicator_call } },
        .{ .Expr = .{ .value = plot_call } },
    });
    const anns = try strList(arena, &.{"//@version=5"});
    const script = try scriptOf(arena, body, anns);

    try expectDumpEqualsGolden(arena, script, PLOT_CLOSE_GOLDEN);
}

test "dump matches golden import_versions.txt" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const import_a = ast.Stmt{ .Import = .{ .namespace = "a", .name = "b", .version = .{ .Int = 1 } } };
    const import_c = ast.Stmt{ .Import = .{ .namespace = "c", .name = "d", .version = .{ .Float = 2.5 } } };
    const import_e = ast.Stmt{ .Import = .{ .namespace = "e", .name = "f", .version = .{ .Int = 10 }, .alias = "ef" } };

    const indicator_call = try callExpr(arena, try nameExpr(arena, "indicator", .Load), try callArgs(arena, &.{
        callArg(try constStrExpr(arena, "import_versions"), null),
    }));
    const plot_call = try callExpr(arena, try nameExpr(arena, "plot", .Load), try callArgs(arena, &.{
        callArg(try nameExpr(arena, "close", .Load), null),
    }));

    const body = try stmtList(arena, &.{
        import_a,
        import_c,
        import_e,
        .{ .Expr = .{ .value = indicator_call } },
        .{ .Expr = .{ .value = plot_call } },
    });
    const anns = try strList(arena, &.{"//@version=5"});
    const script = try scriptOf(arena, body, anns);

    try expectDumpEqualsGolden(arena, script, IMPORT_VERSIONS_GOLDEN);
}

test "dump matches golden annotations.txt" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const indicator_call = try callExpr(arena, try nameExpr(arena, "indicator", .Load), try callArgs(arena, &.{
        callArg(try constStrExpr(arena, "annotations"), null),
    }));
    const plot_call = try callExpr(arena, try nameExpr(arena, "plot", .Load), try callArgs(arena, &.{
        callArg(try nameExpr(arena, "close", .Load), null),
    }));

    const body = try stmtList(arena, &.{
        .{ .Expr = .{ .value = indicator_call } },
        .{ .Expr = .{ .value = plot_call } },
    });
    const anns = try strList(arena, &.{ "//@version=5", "//@description \"annotation probe\"" });
    const script = try scriptOf(arena, body, anns);

    try expectDumpEqualsGolden(arena, script, ANNOTATIONS_GOLDEN);
}

test "dump matches golden export_assign.txt" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const assign1 = ast.Stmt{ .Assign = .{
        .target = try nameExpr(arena, "x", .Store),
        .value = try constIntExpr(arena, 42),
        .@"export" = 1,
    } };
    const assign2 = ast.Stmt{ .Assign = .{
        .target = try nameExpr(arena, "message", .Store),
        .value = try constStrExpr(arena, "hi"),
        .type = try nameExpr(arena, "const", .Load),
        .@"export" = 1,
    } };
    const assign3 = ast.Stmt{ .Assign = .{
        .target = try nameExpr(arena, "counter", .Store),
        .value = try constIntExpr(arena, 0),
        .mode = .Var,
        .@"export" = 1,
    } };
    const plot_call = try callExpr(arena, try nameExpr(arena, "plot", .Load), try callArgs(arena, &.{
        callArg(try nameExpr(arena, "close", .Load), null),
    }));

    const body = try stmtList(arena, &.{
        assign1,
        assign2,
        assign3,
        .{ .Expr = .{ .value = plot_call } },
    });
    const anns = try strList(arena, &.{"//@version=5"});
    const script = try scriptOf(arena, body, anns);

    try expectDumpEqualsGolden(arena, script, EXPORT_ASSIGN_GOLDEN);
}

test "dump matches golden types.txt (TypeDef, Specialize, Var mode)" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const typedef_body = try stmtList(arena, &.{
        .{ .Assign = .{
            .target = try nameExpr(arena, "x", .Store),
            .type = try nameExpr(arena, "float", .Load),
        } },
        .{ .Assign = .{
            .target = try nameExpr(arena, "y", .Store),
            .value = try constFloatExpr(arena, 1.5),
            .type = try nameExpr(arena, "float", .Load),
        } },
        .{ .Assign = .{
            .target = try nameExpr(arena, "samples", .Store),
            .type = try aexpr(arena, .{ .Specialize = .{
                .value = try nameExpr(arena, "array", .Load),
                .args = try nameExpr(arena, "int", .Load),
            } }),
        } },
    });
    const typedef_stmt = ast.Stmt{ .TypeDef = .{
        .name = "Point",
        .body = typedef_body,
        .@"export" = 0,
    } };

    const indicator_call = try callExpr(arena, try nameExpr(arena, "indicator", .Load), try callArgs(arena, &.{
        callArg(try constStrExpr(arena, "types"), null),
    }));
    const plot_call = try callExpr(arena, try nameExpr(arena, "plot", .Load), try callArgs(arena, &.{
        callArg(try nameExpr(arena, "close", .Load), null),
    }));

    const body = try stmtList(arena, &.{
        .{ .Expr = .{ .value = indicator_call } },
        typedef_stmt,
        .{ .Expr = .{ .value = plot_call } },
    });
    const anns = try strList(arena, &.{"//@version=5"});
    const script = try scriptOf(arena, body, anns);

    try expectDumpEqualsGolden(arena, script, TYPES_GOLDEN);
}

test "dump matches golden function_annotations.txt (FunctionDef with annotations)" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const fn_body = try stmtList(arena, &.{
        .{ .Expr = .{ .value = try aexpr(arena, .{ .BinOp = .{
            .left = try nameExpr(arena, "source", .Load),
            .op = .Mult,
            .right = try constIntExpr(arena, 2),
        } }) } },
    });
    const params = try arena.dupe(ast.Param, &.{
        .{ .name = "source" },
    });
    const fn_anns = try strList(arena, &.{
        "//@function doubles the input",
        "//@param source the source series",
    });
    const fn_stmt = ast.Stmt{ .FunctionDef = .{
        .name = "double",
        .args = params,
        .body = fn_body,
        .method = 0,
        .@"export" = 0,
        .annotations = fn_anns,
    } };

    const double_call = try callExpr(arena, try nameExpr(arena, "double", .Load), try callArgs(arena, &.{
        callArg(try nameExpr(arena, "close", .Load), null),
    }));
    const plot_call = try callExpr(arena, try nameExpr(arena, "plot", .Load), try callArgs(arena, &.{
        callArg(double_call, null),
    }));

    const body = try stmtList(arena, &.{
        fn_stmt,
        .{ .Expr = .{ .value = plot_call } },
    });
    const anns = try strList(arena, &.{"//@version=5"});
    const script = try scriptOf(arena, body, anns);

    try expectDumpEqualsGolden(arena, script, FUNCTION_ANNOTATIONS_GOLDEN);
}

test "inline: tuple store target, conditional expr, compare and bool-op" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const tuple = try aexpr(arena, .{ .Tuple = .{
        .elts = try exprList(arena, &.{
            (try nameExpr(arena, "st", .Store)).*,
            (try nameExpr(arena, "dir", .Store)).*,
        }),
        .ctx = .Store,
    } });
    const target_call = try callExpr(arena, try nameExpr(arena, "supertrend", .Load), try callArgs(arena, &.{
        callArg(try constFloatExpr(arena, 3.0), null),
        callArg(try constIntExpr(arena, 10), null),
    }));
    const assign = ast.Stmt{ .Assign = .{
        .target = tuple,
        .value = target_call,
    } };

    const cond = try aexpr(arena, .{ .Conditional = .{
        .@"test" = try aexpr(arena, .{ .Compare = .{
            .left = try nameExpr(arena, "close", .Load),
            .ops = try arena.dupe(ast.CmpOp, &.{.Gt}),
            .comparators = try exprList(arena, &.{(try nameExpr(arena, "open", .Load)).*}),
        } }),
        .body = try constIntExpr(arena, 5),
        .@"orelse" = try constIntExpr(arena, 0),
    } });

    const anns = try strList(arena, &.{});
    const body = try stmtList(arena, &.{
        assign,
        .{ .Assign = .{
            .target = try nameExpr(arena, "x", .Store),
            .value = cond,
        } },
    });
    const script = try scriptOf(arena, body, anns);

    const dumped = try dump(arena, script);
    try testing.expectEqualStrings(
        "Script(body=[Assign(target=Tuple(elts=[Name(id='st', ctx=Store()), Name(id='dir', ctx=Store())], ctx=Store()), value=Call(func=Name(id='supertrend', ctx=Load()), args=[Arg(value=Constant(value=3.0, kind=None), name=None), Arg(value=Constant(value=10, kind=None), name=None)]), type=None, mode=None, export=None, annotations=[]), Assign(target=Name(id='x', ctx=Store()), value=Conditional(test=Compare(left=Name(id='close', ctx=Load()), ops=[Gt()], comparators=[Name(id='open', ctx=Load())]), body=Constant(value=5, kind=None), orelse=Constant(value=0, kind=None)), type=None, mode=None, export=None, annotations=[])], annotations=[])",
        dumped,
    );
}
