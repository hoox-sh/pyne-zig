// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! AST for the PYNE Pine Script v6 dialect (slice 2a).
//!
//! Mirrors `pynescript.ast` node-for-node: class names, field names and
//! field order match the PYNE ASDL (`Pinescript.asdl`) and the `ast.dump`
//! output captured in `tests/golden/ast/*.txt`. The renderer that produces
//! those bytes lives in `ast_dump.zig`; spans are never printed (PYNE dumps
//! with `include_attributes=False`).
//!
//! Ownership: nodes are arena-allocated. Children are `*Expr` / `[]Stmt`
//! slices into the same arena; nothing here frees individually. Use one
//! `std.heap.ArenaAllocator` per parse and let it go out of scope.
//!
//! Every node carries `span` (byte offsets into the LF-normalized source,
//! 1-based line, 0-based column in Unicode code points — the lexer's
//! convention). Spans are lifetime/diagnostic metadata; they do not affect
//! `ast_dump`.

const std = @import("std");

/// Byte-offset span + 1-based line / 0-based column (code points) of the
/// first token of the node. Byte offsets are into the LF-normalized source.
pub const Span = struct {
    /// Byte offset of the first token.
    start: usize = 0,
    /// Byte offset one past the last token.
    end: usize = 0,
    /// 1-based line of the first token.
    line: u32 = 1,
    /// 0-based column of the first token, in Unicode code points.
    column: u32 = 0,

    pub fn join(a: Span, b: Span) Span {
        return .{ .start = a.start, .end = b.end, .line = a.line, .column = a.column };
    }
};

/// `expr_context` in the ASDL.
pub const ExprCtx = enum { Load, Store };

/// `decl_mode` in the ASDL (`Accumulate` does not exist; Pine has var/varip).
pub const DeclMode = enum { Var, VarIp };

/// `type_qual` in the ASDL.
pub const TypeQual = enum { Const, Input, Simple, Series };

/// `operator` in the ASDL.
pub const BinOpKind = enum { Add, Sub, Mult, Div, Mod, BitAnd, BitOr, BitXor, LShift, RShift };
/// `bool_op` in the ASDL.
pub const BoolOpKind = enum { And, Or };
/// `unary_op` in the ASDL.
pub const UnaryOpKind = enum { Not, UAdd, USub, Invert };
/// `compare_op` in the ASDL.
pub const CmpOp = enum { Eq, NotEq, Lt, LtE, Gt, GtE };

/// Number literal payload. Pine has int and float literals; PYNE stores
/// Python numbers, so the dump prints ints bare (`1`) and floats Python-repr
/// (`2.0`, `1e+16`). Keeping the two distinct preserves that byte-exactly.
pub const Number = union(enum) {
    Int: i64,
    Float: f64,
};

/// `Constant.value` payload. `kind` (unused by PYNE yet) stays a sibling field.
pub const ConstantValue = union(enum) {
    Int: i64,
    Float: f64,
    Bool: bool,
    Str: []const u8,
};

// ---------------------------------------------------------------------------
// Statements and roots
// ---------------------------------------------------------------------------

/// `Script` — the `mod` root of an exec-mode parse. (The ASDL `Expression`
/// root is intentionally not modelled in slice 2a; nothing in the parser
/// fixtures needs it yet.)
pub const Script = struct {
    span: Span = .{},
    body: []const Stmt,
    annotations: []const []const u8 = &.{},
};

/// `stmt` — `Expr(value=...)`.
pub const ExprStmt = struct {
    span: Span = .{},
    value: *Expr,
};

pub const Assign = struct {
    span: Span = .{},
    target: *Expr,
    value: ?*Expr = null,
    type: ?*Expr = null,
    mode: ?DeclMode = null,
    @"export": ?i64 = null,
    annotations: []const []const u8 = &.{},
};

pub const ReAssign = struct {
    span: Span = .{},
    target: *Expr,
    value: *Expr,
};

pub const AugAssign = struct {
    span: Span = .{},
    target: *Expr,
    op: BinOpKind,
    value: *Expr,
};

pub const Import = struct {
    span: Span = .{},
    namespace: []const u8,
    name: []const u8,
    version: Number,
    alias: ?[]const u8 = null,
};

pub const Break = struct {
    span: Span = .{},
};

pub const Continue = struct {
    span: Span = .{},
};

pub const FunctionDef = struct {
    span: Span = .{},
    name: []const u8,
    args: []const Param,
    body: []const Stmt,
    returns: ?*Expr = null,
    method: ?i64 = null,
    @"export": ?i64 = null,
    annotations: []const []const u8 = &.{},
};

pub const TypeDef = struct {
    span: Span = .{},
    name: []const u8,
    body: []const Stmt,
    @"export": ?i64 = null,
    annotations: []const []const u8 = &.{},
};

pub const EnumDef = struct {
    span: Span = .{},
    name: []const u8,
    body: []const Stmt,
    @"export": ?i64 = null,
    annotations: []const []const u8 = &.{},
};

/// `stmt` union, tag names identical to the ASDL class names.
pub const Stmt = union(enum) {
    Expr: ExprStmt,
    Assign: Assign,
    ReAssign: ReAssign,
    AugAssign: AugAssign,
    Import: Import,
    Break: Break,
    Continue: Continue,
    FunctionDef: FunctionDef,
    TypeDef: TypeDef,
    EnumDef: EnumDef,

    pub fn span(self: Stmt) Span {
        return switch (self) {
            inline else => |s| s.span,
        };
    }
};

// ---------------------------------------------------------------------------
// Expressions
// ---------------------------------------------------------------------------

/// `Param` — function parameter (`param` in the ASDL).
pub const Param = struct {
    span: Span = .{},
    name: []const u8,
    default: ?*Expr = null,
    type: ?*Expr = null,
};

/// `Arg` — call argument (`arg` in the ASDL). `name != null` marks a
/// keyword argument.
pub const Arg = struct {
    span: Span = .{},
    value: *Expr,
    name: ?[]const u8 = null,
};

pub const BoolOp = struct {
    span: Span = .{},
    op: BoolOpKind,
    values: []const Expr,
};

pub const BinOp = struct {
    span: Span = .{},
    left: *Expr,
    op: BinOpKind,
    right: *Expr,
};

pub const UnaryOp = struct {
    span: Span = .{},
    op: UnaryOpKind,
    operand: *Expr,
};

pub const Conditional = struct {
    span: Span = .{},
    @"test": *Expr,
    body: *Expr,
    @"orelse": *Expr,
};

pub const Compare = struct {
    span: Span = .{},
    left: *Expr,
    ops: []const CmpOp,
    comparators: []const Expr,
};

pub const Call = struct {
    span: Span = .{},
    func: *Expr,
    args: []const Arg,
};

pub const Constant = struct {
    span: Span = .{},
    value: ConstantValue,
    kind: ?[]const u8 = null,
};

pub const Attribute = struct {
    span: Span = .{},
    value: *Expr,
    attr: []const u8,
    ctx: ExprCtx,
};

/// `slice` and `ctx` are optional: type-position subscripts dump as
/// `Subscript(value=..., slice=None, ctx=None)` (see tests/golden/ast/type_specs.txt).
pub const Subscript = struct {
    span: Span = .{},
    value: *Expr,
    slice: ?*Expr = null,
    ctx: ?ExprCtx = null,
};

pub const Name = struct {
    span: Span = .{},
    id: []const u8,
    ctx: ExprCtx,
};

pub const Tuple = struct {
    span: Span = .{},
    elts: []const Expr,
    ctx: ExprCtx,
};

pub const ForTo = struct {
    span: Span = .{},
    target: *Expr,
    start: *Expr,
    end: *Expr,
    body: []const Stmt,
    step: ?*Expr = null,
};

pub const ForIn = struct {
    span: Span = .{},
    target: *Expr,
    iter: *Expr,
    body: []const Stmt,
};

pub const While = struct {
    span: Span = .{},
    @"test": *Expr,
    body: []const Stmt,
};

pub const If = struct {
    span: Span = .{},
    @"test": *Expr,
    body: []const Stmt,
    @"orelse": []const Stmt,
};

/// `case = Case(stmt* body, expr? pattern)`.
pub const Case = struct {
    span: Span = .{},
    body: []const Stmt,
    pattern: ?*Expr = null,
};

pub const Switch = struct {
    span: Span = .{},
    cases: []const Case,
    subject: ?*Expr = null,
};

pub const Once = struct {
    span: Span = .{},
    @"test": ?*Expr = null,
    body: []const Stmt,
};

/// `Qualify(qualifier=Series(), value=...)` — a type qualifier applied to a
/// type expression (`series int`, `simple string`, ...).
pub const Qualify = struct {
    span: Span = .{},
    qualifier: TypeQual,
    value: *Expr,
};

/// `Specialize(value=..., args=...)` — a generic applied to its type
/// arguments, e.g. `array<int>`. `args` is a single type expression
/// (`Name` or `Tuple` for multiple).
pub const Specialize = struct {
    span: Span = .{},
    value: *Expr,
    args: *Expr,
};

/// `expr` union, tag names identical to the ASDL class names.
pub const Expr = union(enum) {
    BoolOp: BoolOp,
    BinOp: BinOp,
    UnaryOp: UnaryOp,
    Conditional: Conditional,
    Compare: Compare,
    Call: Call,
    Constant: Constant,
    Attribute: Attribute,
    Subscript: Subscript,
    Name: Name,
    Tuple: Tuple,
    ForTo: ForTo,
    ForIn: ForIn,
    While: While,
    If: If,
    Switch: Switch,
    Once: Once,
    Qualify: Qualify,
    Specialize: Specialize,

    pub fn span(self: Expr) Span {
        return switch (self) {
            inline else => |e| e.span,
        };
    }
};
