// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E6c — Pine `matrix.*` core (mutable matrices).
//!
//! Source of truth: PYNE 0.7.6
//! `pynescript/ast/evaluator/builtins/matrix.py` (the `Matrix` value and pure
//! kernels) and `builtins/matrix_evaluator.py` (the dispatching handlers).
//! The 74 names in [`registered_names`] are the E6c + E6d waves: the full
//! `matrix.*` registry surface.
//!
//! # Semantics (PYNE)
//!
//! - **Soft** receivers (`get`, `set`, `rows`, `columns`, `elements_count`,
//!   `fill`) return `na` for an `na` receiver. A non-`na`, non-matrix receiver
//!   is a hard error in PYNE; the engine records one diagnostic and returns
//!   `na`. Every other handler uses `_expect_matrix`, so `na` is hard too.
//! - **Indices**: `get`/`set`/`fill` bounds use `_optional_int` — `na`/NaN
//!   means "no-op / `na`", finite floats truncate toward zero, invalid values
//!   are soft. The structural verbs (`remove_*`, `swap_*`, `reshape`,
//!   `concat`, `submatrix`, `sort`, `pow`) use `_expect_int`: `na`, NaN,
//!   infinity and non-numeric values are one diagnostic plus `na`.
//! - **Cells**: this port stores a row-major `f64` grid (E6c design). `int`,
//!   `float` and `bool` elements become `f64`; `na` becomes NaN. PYNE can
//!   store arbitrary Python objects, so `matrix.get` here always returns a
//!   float (or `na` for a NaN cell) where PYNE may return the original int.
//!   The narrowing is recorded in `docs/port/PARITY.md`.
//! - **Numeric aggregates** (`sum`, `avg`, `min`, `max`, `median`, `trace`,
//!   and the `_row`/`_col`/`_all` family)
//!   skip NaN cells, matching PYNE's `isinstance(x, int | float)` guards over
//!   `None` cells. `sum`/`avg` return the int `0` when nothing is numeric
//!   (PYNE's untyped accumulator); `min`/`max`/`median` return `na`. `mode`
//!   treats all NaN cells as one `na` group (PYNE's default cells are one
//!   shared `None` object).
//! - **Statistics** (`variance`/`stdev`) are the sample (`ddof = 1`)
//!   statistics PYNE computes via `statistics.variance`/`stdev` (exact
//!   rational arithmetic internally); the engine accumulates in `f128`,
//!   which rounds to the same f64 in every probed case. Fewer than two
//!   numeric cells return `na` (PYNE: `None`).
//! - **Eigen** (`eigenvalues`/`eigenvectors`) is a hand-rolled cyclic
//!   Jacobi sweep for *symmetric* matrices only. `na` cells read as `0.0`
//!   (PYNE's `_as_float_grid`). A non-symmetric matrix is one diagnostic
//!   and `na` — PYNE returns the real parts of numpy's complex
//!   eigendecomposition, which the engine deliberately does not emulate.
//!   Eigenvalues are returned in ascending order (numpy's order is
//!   unspecified); each eigenvector column is the matching column of the
//!   accumulated rotation, normalized so its largest-|component| entry is
//!   positive. NaN cells are not possible after the `zeroIfNa` grid pass.
//!   Eigenvectors come out as columns of a square matrix.
//! - **Predicates** follow PYNE exactly: non-square input returns `false`
//!   (no diagnostic); `na` (NaN) cells are exempt from diagonal /
//!   antidiagonal / triangular / symmetric checks the same way PYNE's
//!   `None` cells are; `is_stochastic` demands numeric, non-negative
//!   cells with row sums within `1e-9` of `1.0`; `is_binary` demands every
//!   cell be exactly `0.0` or `1.0`.
//! - **Structural** verbs follow PYNE's `Matrix` methods exactly: a 0x0
//!   matrix adopts its shape from the first `add_row`/`add_col`; a 0x0
//!   `matrix.new` has `rows == cols == 0`; `matrix.concat` treats any
//!   non-zero axis as column concatenation (PYNE's `if axis == 0 … else …`);
//!   `matrix.reverse` is a 180° rotation (row order then each row);
//!   `matrix.sort` is stable and `na` rows always sort last.
//! - **Linear algebra** is hand-rolled f64 (no external dependency): `det` is
//!   LU with partial pivoting (0x0 → 1.0), `inv` is Gauss-Jordan (singular or
//!   empty → diagnostic), `pinv` is a one-sided Jacobi SVD with numpy's
//!   `rcond = 1e-15` (empty → 0x0, a documented shape divergence), `rank` is
//!   row-echelon elimination with numpy's `max(m, n) * eps * max|a|`
//!   tolerance, `pow` is binary exponentiation (non-square or empty →
//!   diagnostic) and `kron` the Kronecker product. NaN cells read as `0.0` in
//!   every kernel, matching PYNE's `_as_float_grid` handling of `None` cells.
//! - A matrix is capped at [`value_mod.MAX_MATRIX_CELLS`] cells (engine
//!   divergence: PYNE has no cap; one diagnostic instead of unbounded
//!   allocation).
//!
//! # Ownership
//!
//! Every matrix object is allocated from [`eval.Context.runAlloc`] (the run
//! arena). Mutation is in place; copying a [`Value`] copies the handle, so
//! Pine assignment aliases matrices. `matrix.copy` is the deep-copy escape
//! hatch. No handler frees a matrix.
//!
//! # Surfaces
//!
//! Registration is shared by the interpreter and the IR (`CallDyn` dispatch
//! through [`eval.dispatch`]); there is no second implementation.

const std = @import("std");
const eval = @import("eval.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Matrix = value_mod.Matrix;
pub const Array = value_mod.Array;
pub const CallSite = eval.CallSite;
pub const Context = eval.Context;
pub const EvalError = eval.EvalError;

/// Registry names implemented by this module: exactly the 74 E6c+E6d names.
pub const registered_names = [_][]const u8{
    "matrix.new",
    "matrix.row",
    "matrix.col",
    "matrix.get",
    "matrix.set",
    "matrix.rows",
    "matrix.columns",
    "matrix.elements_count",
    "matrix.copy",
    "matrix.fill",
    "matrix.sum",
    "matrix.avg",
    "matrix.min",
    "matrix.max",
    "matrix.diff",
    "matrix.mult",
    "matrix.transpose",
    "matrix.is_square",
    "matrix.is_zero",
    "matrix.is_identity",
    "matrix.add_row",
    "matrix.add_col",
    "matrix.remove_row",
    "matrix.remove_col",
    "matrix.swap_rows",
    "matrix.swap_columns",
    "matrix.reshape",
    "matrix.concat",
    "matrix.submatrix",
    "matrix.reverse",
    "matrix.sort",
    "matrix.median",
    "matrix.mode",
    "matrix.trace",
    "matrix.det",
    "matrix.inv",
    "matrix.pinv",
    "matrix.rank",
    "matrix.kron",
    "matrix.pow",
    // E6d tail (registry order)
    "matrix.avg_all",
    "matrix.avg_col",
    "matrix.avg_row",
    "matrix.copy_col",
    "matrix.copy_row",
    "matrix.eigenvalues",
    "matrix.eigenvectors",
    "matrix.fill_col",
    "matrix.fill_diagonal",
    "matrix.fill_row",
    "matrix.is_antidiagonal",
    "matrix.is_antisymmetric",
    "matrix.is_binary",
    "matrix.is_diagonal",
    "matrix.is_stochastic",
    "matrix.is_symmetric",
    "matrix.is_triangular",
    "matrix.max_all",
    "matrix.max_col",
    "matrix.max_row",
    "matrix.min_all",
    "matrix.min_col",
    "matrix.min_row",
    "matrix.mode_all",
    "matrix.mode_col",
    "matrix.mode_row",
    "matrix.reverse_cols",
    "matrix.reverse_rows",
    "matrix.sort_indices",
    "matrix.stdev",
    "matrix.sum_all",
    "matrix.sum_col",
    "matrix.sum_row",
    "matrix.variance",
};

/// Build an empty 0x0 matrix in the run arena.
pub fn empty(ctx: *Context) EvalError!Value {
    return .{ .matrix = try Matrix.create(ctx.runAlloc()) };
}

/// Dispatch one `matrix.*` call. Unknown names are a registry bug, not a Pine
/// condition: diagnose once and return `na` (never panic).
pub fn call(ctx: *Context, site: *const CallSite) EvalError!Value {
    if (std.mem.eql(u8, site.name, "matrix.new")) return matrixNew(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.row")) return matrixRowCol(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.col")) return matrixRowCol(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.get")) return matrixGet(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.set")) return matrixSet(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.rows")) return matrixShape(ctx, site, .rows);
    if (std.mem.eql(u8, site.name, "matrix.columns")) return matrixShape(ctx, site, .columns);
    if (std.mem.eql(u8, site.name, "matrix.elements_count")) return matrixShape(ctx, site, .elements);
    if (std.mem.eql(u8, site.name, "matrix.copy")) return matrixCopy(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.fill")) return matrixFill(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.sum")) return matrixSum(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.avg")) return matrixAggregate(ctx, site, .avg);
    if (std.mem.eql(u8, site.name, "matrix.min")) return matrixAggregate(ctx, site, .min);
    if (std.mem.eql(u8, site.name, "matrix.max")) return matrixAggregate(ctx, site, .max);
    if (std.mem.eql(u8, site.name, "matrix.diff")) return matrixDiff(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.mult")) return matrixMult(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.transpose")) return matrixTranspose(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.is_square")) return matrixPredicate(ctx, site, .square);
    if (std.mem.eql(u8, site.name, "matrix.is_zero")) return matrixPredicate(ctx, site, .zero);
    if (std.mem.eql(u8, site.name, "matrix.is_identity")) return matrixPredicate(ctx, site, .identity);
    if (std.mem.eql(u8, site.name, "matrix.add_row")) return matrixAddRowCol(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.add_col")) return matrixAddRowCol(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.remove_row")) return matrixRemoveRowCol(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.remove_col")) return matrixRemoveRowCol(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.swap_rows")) return matrixSwap(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.swap_columns")) return matrixSwap(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.reshape")) return matrixReshape(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.concat")) return matrixConcat(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.submatrix")) return matrixSubmatrix(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.reverse")) return matrixReverse(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.sort")) return matrixSort(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.median")) return matrixMedian(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.mode")) return matrixMode(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.trace")) return matrixTrace(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.det")) return matrixDet(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.inv")) return matrixInv(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.pinv")) return matrixPinv(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.rank")) return matrixRank(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.kron")) return matrixKron(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.pow")) return matrixPow(ctx, site);
    // E6d tail
    if (std.mem.eql(u8, site.name, "matrix.sum_all")) return matrixUnaryAggregate(ctx, site, .sum);
    if (std.mem.eql(u8, site.name, "matrix.avg_all")) return matrixUnaryAggregate(ctx, site, .avg);
    if (std.mem.eql(u8, site.name, "matrix.min_all")) return matrixUnaryAggregate(ctx, site, .min);
    if (std.mem.eql(u8, site.name, "matrix.max_all")) return matrixUnaryAggregate(ctx, site, .max);
    if (std.mem.eql(u8, site.name, "matrix.sum_row")) return matrixLineAggregate(ctx, site, .sum, true);
    if (std.mem.eql(u8, site.name, "matrix.sum_col")) return matrixLineAggregate(ctx, site, .sum, false);
    if (std.mem.eql(u8, site.name, "matrix.avg_row")) return matrixLineAggregate(ctx, site, .avg, true);
    if (std.mem.eql(u8, site.name, "matrix.avg_col")) return matrixLineAggregate(ctx, site, .avg, false);
    if (std.mem.eql(u8, site.name, "matrix.min_row")) return matrixLineAggregate(ctx, site, .min, true);
    if (std.mem.eql(u8, site.name, "matrix.min_col")) return matrixLineAggregate(ctx, site, .min, false);
    if (std.mem.eql(u8, site.name, "matrix.max_row")) return matrixLineAggregate(ctx, site, .max, true);
    if (std.mem.eql(u8, site.name, "matrix.max_col")) return matrixLineAggregate(ctx, site, .max, false);
    if (std.mem.eql(u8, site.name, "matrix.mode_all")) return matrixModeAll(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.mode_row")) return matrixLineMode(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.mode_col")) return matrixLineMode(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.copy_row")) return matrixCopyLine(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.copy_col")) return matrixCopyLine(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.fill_row")) return matrixFillLine(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.fill_col")) return matrixFillLine(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.fill_diagonal")) return matrixFillDiagonal(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.reverse_rows")) return matrixReverseAxis(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.reverse_cols")) return matrixReverseAxis(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.sort_indices")) return matrixSortIndices(ctx, site);
    if (std.mem.eql(u8, site.name, "matrix.variance")) return matrixVariance(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.stdev")) return matrixVariance(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.eigenvalues")) return matrixEigen(ctx, site, false);
    if (std.mem.eql(u8, site.name, "matrix.eigenvectors")) return matrixEigen(ctx, site, true);
    if (std.mem.eql(u8, site.name, "matrix.is_antidiagonal")) return matrixPredicate2(ctx, site, .antidiagonal);
    if (std.mem.eql(u8, site.name, "matrix.is_antisymmetric")) return matrixPredicate2(ctx, site, .antisymmetric);
    if (std.mem.eql(u8, site.name, "matrix.is_binary")) return matrixPredicate2(ctx, site, .binary);
    if (std.mem.eql(u8, site.name, "matrix.is_diagonal")) return matrixPredicate2(ctx, site, .diagonal);
    if (std.mem.eql(u8, site.name, "matrix.is_stochastic")) return matrixPredicate2(ctx, site, .stochastic);
    if (std.mem.eql(u8, site.name, "matrix.is_symmetric")) return matrixPredicate2(ctx, site, .symmetric);
    if (std.mem.eql(u8, site.name, "matrix.is_triangular")) return matrixPredicate2(ctx, site, .triangular);
    try ctx.addCallDiagnostic(site, "unknown matrix function `{s}`", .{site.name});
    return .na;
}

// ---------------------------------------------------------------------------
// Argument collection and coercions
// ---------------------------------------------------------------------------

const max_params = 6;

const Args = struct {
    values: [max_params]Value = @splat(.na),
    present: [max_params]bool = @splat(false),
    /// Highest written parameter slot + 1 (canonical positional length).
    len: usize = 0,
    /// Number of written arguments (positional + named); arity checks use
    /// this so an unknown named argument cannot hide.
    written: usize = 0,

    fn get(self: *const Args, index: usize) Value {
        return if (index < self.len) self.values[index] else .na;
    }

    fn has(self: *const Args, index: usize) bool {
        return index < self.len and self.present[index];
    }
};

/// Merge positional and named arguments into a canonical positional list.
/// Omitted slots read `na`; `present` distinguishes an omitted argument from
/// an explicit `na` (PYNE's `_merge_via_kwarg_order`).
fn collectArgs(ctx: *Context, site: *const CallSite, comptime names: []const []const u8) EvalError!?Args {
    var args = Args{};
    args.written = site.positional.len + site.named.len;
    var max_index: usize = 0;
    for (site.positional, 0..) |v, i| {
        if (i >= max_params) {
            try ctx.addCallDiagnostic(site, "{s} takes too many arguments", .{site.name});
            return null;
        }
        args.values[i] = v;
        args.present[i] = true;
        max_index = @max(max_index, i + 1);
    }
    for (site.named) |n| {
        var found: ?usize = null;
        for (names, 0..) |name, i| {
            if (std.mem.eql(u8, name, n.name)) {
                found = i;
                break;
            }
        }
        const idx = found orelse {
            try ctx.addCallDiagnostic(site, "{s} has no parameter `{s}`", .{ site.name, n.name });
            return null;
        };
        if (idx >= max_params) {
            try ctx.addCallDiagnostic(site, "{s} takes too many arguments", .{site.name});
            return null;
        }
        args.values[idx] = n.value;
        args.present[idx] = true;
        max_index = @max(max_index, idx + 1);
    }
    args.len = max_index;
    return args;
}

fn arity(ctx: *Context, site: *const CallSite, args: *const Args, min: usize, max: usize) EvalError!bool {
    if (args.written >= min and args.written <= max) return true;
    if (min == max) {
        try ctx.addCallDiagnostic(site, "{s} takes exactly {d} argument(s), got {d}", .{ site.name, min, args.written });
    } else {
        try ctx.addCallDiagnostic(site, "{s} takes {d}-{d} arguments, got {d}", .{ site.name, min, max, args.written });
    }
    return false;
}

fn fail(ctx: *Context, site: *const CallSite, comptime fmt: []const u8, fmt_args: anytype) EvalError!Value {
    try ctx.addCallDiagnostic(site, fmt, fmt_args);
    return .na;
}

/// PYNE `_matrix_or_na`: matrix → handle, `na` → null (silent), anything
/// else → one diagnostic and null.
fn softMatrix(ctx: *Context, site: *const CallSite, v: Value, message: []const u8) EvalError!?*Matrix {
    return switch (v) {
        .matrix => |m| m,
        .na => null,
        else => {
            try ctx.addCallDiagnostic(site, "{s} (got {s}, expected matrix)", .{ message, v.typeName() });
            return null;
        },
    };
}

/// PYNE `_expect_matrix`: matrix → handle, anything else (including `na`) is
/// one diagnostic and null.
fn hardMatrix(ctx: *Context, site: *const CallSite, v: Value, message: []const u8) EvalError!?*Matrix {
    return switch (v) {
        .matrix => |m| m,
        .na => {
            try ctx.addCallDiagnostic(site, "{s} (got na)", .{message});
            return null;
        },
        else => {
            try ctx.addCallDiagnostic(site, "{s} (got {s}, expected matrix)", .{ message, v.typeName() });
            return null;
        },
    };
}

/// Python `round` (ties to even), used by PYNE `_float_to_period_int`.
fn pythonRound(x: f64) f64 {
    const floor = @floor(x);
    const diff = x - floor;
    if (diff < 0.5) return floor;
    if (diff > 0.5) return floor + 1.0;
    // Exactly .5: round to the nearest even integer.
    const even = @mod(floor, 2.0) == 0.0;
    return if (even) floor else floor + 1.0;
}

/// PYNE `_float_to_period_int`: a finite float near an integer rounds to it;
/// every other finite float floors. Used by `_expect_int` for dimensions.
fn periodInt(f: f64) i64 {
    const nearest = pythonRound(f);
    if (@abs(f - nearest) <= 1e-9) return @intFromFloat(nearest);
    return @intFromFloat(@floor(f));
}

fn floatToI64(f: f64) ?i64 {
    const min: f64 = @floatFromInt(std.math.minInt(i64));
    const max: f64 = @floatFromInt(std.math.maxInt(i64));
    if (!(f >= min and f < max)) return null;
    return @intFromFloat(f);
}

/// PYNE `_expect_int` (hard): int/bool, finite float (round/floor),
/// numeric string; `na`/NaN/inf/non-numeric is one diagnostic plus null.
fn expectInt(ctx: *Context, site: *const CallSite, v: Value, what: []const u8) EvalError!?i64 {
    switch (v) {
        .int => |i| return i,
        .bool => |b| return @intFromBool(b),
        .float => |f| {
            if (std.math.isNan(f)) {
                try ctx.addCallDiagnostic(site, "{s} must be int (got na)", .{what});
                return null;
            }
            if (std.math.isInf(f)) {
                try ctx.addCallDiagnostic(site, "{s} must be int (got inf)", .{what});
                return null;
            }
            if (floatToI64(f) == null) {
                try ctx.addCallDiagnostic(site, "{s} is out of integer range", .{what});
                return null;
            }
            return periodInt(f);
        },
        .string => |s| {
            const f = parseFloatLoose(s) orelse {
                try ctx.addCallDiagnostic(site, "{s} must be int", .{what});
                return null;
            };
            if (std.math.isNan(f)) {
                try ctx.addCallDiagnostic(site, "{s} must be int (got na)", .{what});
                return null;
            }
            if (std.math.isInf(f)) {
                try ctx.addCallDiagnostic(site, "{s} must be int (got inf)", .{what});
                return null;
            }
            if (floatToI64(f) == null) {
                try ctx.addCallDiagnostic(site, "{s} is out of integer range", .{what});
                return null;
            }
            return periodInt(f);
        },
        .na => {
            try ctx.addCallDiagnostic(site, "{s} must be int (got na)", .{what});
            return null;
        },
        else => {
            try ctx.addCallDiagnostic(site, "{s} must be int (got {s})", .{ what, v.typeName() });
            return null;
        },
    }
}

/// PYNE `_optional_int` (soft): `na`/NaN/inf/non-numeric → null, bool → 0/1,
/// finite float truncates toward zero (Python `int`), numeric string parses.
fn optionalInt(v: Value) ?i64 {
    switch (v) {
        .int => |i| return i,
        .bool => |b| return @intFromBool(b),
        .float => |f| {
            if (!std.math.isFinite(f)) return null;
            return floatToI64(@trunc(f));
        },
        .string => |s| {
            const f = parseFloatLoose(s) orelse return null;
            if (!std.math.isFinite(f)) return null;
            return floatToI64(@trunc(f));
        },
        else => return null,
    }
}

fn parseFloatLoose(s: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
    if (trimmed.len == 0) return null;
    return std.fmt.parseFloat(f64, trimmed) catch null;
}

/// Matrix cell coercion: int/float/bool → f64, `na` → NaN. A non-numeric
/// value is one diagnostic plus a NaN cell (PYNE would store the object; the
/// f64 grid is the documented E6c narrowing).
fn toCell(ctx: *Context, site: *const CallSite, v: Value) EvalError!f64 {
    return switch (v) {
        .na => std.math.nan(f64),
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        else => {
            try ctx.addCallDiagnostic(site, "matrix cells must be numeric (got {s})", .{v.typeName()});
            return std.math.nan(f64);
        },
    };
}

fn cellValue(m: *const Matrix, row: usize, col: usize) Value {
    const x = m.get(row, col);
    return if (std.math.isNan(x)) .na else .{ .float = x };
}

fn isArrayLike(v: Value) bool {
    return v == .array or v == .tuple;
}

/// PYNE `_expect_list`: array/tuple → a slice, otherwise one diagnostic.
fn expectList(ctx: *Context, site: *const CallSite, v: Value, message: []const u8) EvalError!?[]const Value {
    return switch (v) {
        .array => |a| a.itemsSlice(),
        .tuple => |t| t,
        .na => {
            try ctx.addCallDiagnostic(site, "{s} (got na)", .{message});
            return null;
        },
        else => {
            try ctx.addCallDiagnostic(site, "{s} (got {s}, expected array)", .{ message, v.typeName() });
            return null;
        },
    };
}

/// `rows * cols` with the engine cell cap; `null` after one diagnostic.
fn checkedShape(ctx: *Context, site: *const CallSite, rows: usize, cols: usize) EvalError!?usize {
    const n = Matrix.cellCount(rows, cols) orelse {
        try ctx.addCallDiagnostic(
            site,
            "matrix is too large ({d}x{d}; limit is {d} cells)",
            .{ rows, cols, value_mod.MAX_MATRIX_CELLS },
        );
        return null;
    };
    return n;
}

fn newSized(ctx: *Context, site: *const CallSite, rows: usize, cols: usize, default: f64) EvalError!?*Matrix {
    _ = (try checkedShape(ctx, site, rows, cols)) orelse return null;
    return try Matrix.createSized(ctx.runAlloc(), rows, cols, default);
}

fn newFromCells(ctx: *Context, site: *const CallSite, rows: usize, cols: usize, cells: []const f64) EvalError!?*Matrix {
    _ = (try checkedShape(ctx, site, rows, cols)) orelse return null;
    const m = try Matrix.create(ctx.runAlloc());
    m.rows = rows;
    m.cols = cols;
    try m.cells.appendSlice(ctx.runAlloc(), cells);
    return m;
}

// ---------------------------------------------------------------------------
// Construction / shape / element access
// ---------------------------------------------------------------------------

fn matrixNew(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "rows", "columns", "initial_value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 0, 3)) return .na;
    // PYNE: zero/one-argument forms are `matrix.new<T>()` (0x0).
    if (args.written < 2) return empty(ctx);
    if (args.get(0).isStrictNa() or args.get(1).isStrictNa()) return empty(ctx);
    const rows = (try expectInt(ctx, site, args.get(0), "matrix.new rows")) orelse return .na;
    const cols = (try expectInt(ctx, site, args.get(1), "matrix.new columns")) orelse return .na;
    if (rows < 0 or cols < 0) {
        return fail(ctx, site, "matrix.new: rows and columns must be non-negative, got {d}x{d}", .{ rows, cols });
    }
    const default: f64 = if (args.written > 2) try toCell(ctx, site, args.get(2)) else std.math.nan(f64);
    const m = (try newSized(ctx, site, @intCast(rows), @intCast(cols), default)) orelse return .na;
    return .{ .matrix = m };
}

fn matrixGet(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "row", "column" })) orelse return .na;
    if (!try arity(ctx, site, &args, 3, 3)) return .na;
    const m = (try softMatrix(ctx, site, args.get(0), "matrix.get: first arg must be matrix")) orelse return .na;
    const row = optionalInt(args.get(1)) orelse return .na;
    const col = optionalInt(args.get(2)) orelse return .na;
    if (row < 0 or col < 0 or @as(usize, @intCast(row)) >= m.rows or @as(usize, @intCast(col)) >= m.cols) {
        return fail(ctx, site, "matrix.get: index out of bounds: [{d}][{d}]", .{ row, col });
    }
    return cellValue(m, @intCast(row), @intCast(col));
}

fn matrixSet(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "row", "column", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 4, 4)) return .na;
    const m = (try softMatrix(ctx, site, args.get(0), "matrix.set: first arg must be matrix")) orelse return .na;
    const row = optionalInt(args.get(1)) orelse return .na;
    const col = optionalInt(args.get(2)) orelse return .na;
    if (row < 0 or col < 0 or @as(usize, @intCast(row)) >= m.rows or @as(usize, @intCast(col)) >= m.cols) {
        return fail(ctx, site, "matrix.set: index out of bounds: [{d}][{d}]", .{ row, col });
    }
    m.set(@intCast(row), @intCast(col), try toCell(ctx, site, args.get(3)));
    return .na;
}

const ShapeKind = enum { rows, columns, elements };

fn matrixShape(ctx: *Context, site: *const CallSite, kind: ShapeKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try softMatrix(ctx, site, args.get(0), "matrix shape: arg must be matrix")) orelse return .na;
    return .{ .int = @intCast(switch (kind) {
        .rows => m.rows,
        .columns => m.cols,
        .elements => m.len(),
    }) };
}

fn matrixCopy(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.copy: arg must be matrix")) orelse return .na;
    return .{ .matrix = try m.copy(ctx.runAlloc()) };
}

fn matrixRowCol(ctx: *Context, site: *const CallSite, is_row: bool) EvalError!Value {
    const args = if (is_row)
        (try collectArgs(ctx, site, &.{ "id", "row" })) orelse return .na
    else
        (try collectArgs(ctx, site, &.{ "id", "column" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix.row: first arg must be matrix" else "matrix.col: first arg must be matrix")) orelse return .na;
    const index = (try expectInt(ctx, site, args.get(1), if (is_row) "matrix.row index" else "matrix.col index")) orelse return .na;
    const limit = if (is_row) m.rows else m.cols;
    if (index < 0 or @as(usize, @intCast(index)) >= limit) {
        return fail(ctx, site, "{s}: index {d} out of range", .{ site.name, index });
    }
    const out = try Array.create(ctx.runAlloc());
    const i: usize = @intCast(index);
    if (is_row) {
        var c: usize = 0;
        while (c < m.cols) : (c += 1) try out.append(cellValue(m, i, c));
    } else {
        var r: usize = 0;
        while (r < m.rows) : (r += 1) try out.append(cellValue(m, r, i));
    }
    return .{ .array = out };
}

fn matrixFill(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value", "from_row", "to_row", "from_column", "to_column" })) orelse return .na;
    // PYNE: exactly 2 or 6 arguments.
    if (args.written != 2 and args.written != 6) {
        return fail(ctx, site, "matrix.fill takes exactly 2 or 6 arguments, got {d}", .{args.written});
    }
    const m = (try softMatrix(ctx, site, args.get(0), "matrix.fill: first arg must be matrix")) orelse return .na;
    const value = try toCell(ctx, site, args.get(1));
    var r0: i64 = 0;
    var r1: i64 = @intCast(m.rows);
    var c0: i64 = 0;
    var c1: i64 = @intCast(m.cols);
    if (args.written == 6) {
        if (optionalInt(args.get(2))) |x| r0 = x;
        if (optionalInt(args.get(3))) |x| r1 = x;
        if (optionalInt(args.get(4))) |x| c0 = x;
        if (optionalInt(args.get(5))) |x| c1 = x;
    }
    r0 = @max(0, @min(r0, @as(i64, @intCast(m.rows))));
    r1 = @max(0, @min(r1, @as(i64, @intCast(m.rows))));
    c0 = @max(0, @min(c0, @as(i64, @intCast(m.cols))));
    c1 = @max(0, @min(c1, @as(i64, @intCast(m.cols))));
    var r: usize = @intCast(r0);
    const rend: usize = @intCast(r1);
    while (r < rend) : (r += 1) {
        var c: usize = @intCast(c0);
        const cend: usize = @intCast(c1);
        while (c < cend) : (c += 1) m.set(r, c, value);
    }
    return .na;
}

// ---------------------------------------------------------------------------
// Arithmetic / aggregates
// ---------------------------------------------------------------------------

fn matrixSum(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id1", "id2" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 2)) return .na;
    const a = (try hardMatrix(ctx, site, args.get(0), "matrix.sum: arg must be matrix")) orelse return .na;
    // PYNE's `sum_all` starts from an untyped `0`, so an all-`na` matrix
    // yields the int `0`, not `0.0`.
    if (args.written == 1) return if (hasNumeric(a)) .{ .float = sumAll(a) } else .{ .int = 0 };
    const b = (try hardMatrix(ctx, site, args.get(1), "matrix.sum: second arg must be matrix")) orelse return .na;
    if (a.rows != b.rows or a.cols != b.cols) {
        return fail(ctx, site, "matrix.sum: matrices must have the same dimensions ({d}x{d} vs {d}x{d})", .{ a.rows, a.cols, b.rows, b.cols });
    }
    const out = (try newSized(ctx, site, a.rows, a.cols, 0.0)) orelse return .na;
    for (a.cells.items, b.cells.items, 0..) |x, y, i| {
        out.cells.items[i] = if (std.math.isNan(x) or std.math.isNan(y)) std.math.nan(f64) else x + y;
    }
    return .{ .matrix = out };
}

fn matrixDiff(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id1", "id2" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const a = (try hardMatrix(ctx, site, args.get(0), "matrix.diff: first arg must be matrix")) orelse return .na;
    const b = (try hardMatrix(ctx, site, args.get(1), "matrix.diff: second arg must be matrix")) orelse return .na;
    if (a.rows != b.rows or a.cols != b.cols) {
        return fail(ctx, site, "matrix.diff: matrices must have the same dimensions ({d}x{d} vs {d}x{d})", .{ a.rows, a.cols, b.rows, b.cols });
    }
    const out = (try newSized(ctx, site, a.rows, a.cols, 0.0)) orelse return .na;
    for (a.cells.items, b.cells.items, 0..) |x, y, i| {
        out.cells.items[i] = if (std.math.isNan(x) or std.math.isNan(y)) std.math.nan(f64) else x - y;
    }
    return .{ .matrix = out };
}

const AggregateKind = enum { avg, min, max };

fn matrixAggregate(ctx: *Context, site: *const CallSite, kind: AggregateKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix aggregate: arg must be matrix")) orelse return .na;
    switch (kind) {
        // PYNE `avg_all` returns the int `0` when there is no numeric cell.
        .avg => return if (hasNumeric(m)) .{ .float = avgAll(m) } else .{ .int = 0 },
        .min => return if (minMaxAll(m, false)) |x| .{ .float = x } else .na,
        .max => return if (minMaxAll(m, true)) |x| .{ .float = x } else .na,
    }
}

fn hasNumeric(m: *const Matrix) bool {
    for (m.cells.items) |x| {
        if (!std.math.isNan(x)) return true;
    }
    return false;
}

fn sumAll(m: *const Matrix) f64 {
    var total: f64 = 0;
    for (m.cells.items) |x| {
        if (std.math.isNan(x)) continue;
        total += x;
    }
    return total;
}

fn avgAll(m: *const Matrix) f64 {
    var total: f64 = 0;
    var count: usize = 0;
    for (m.cells.items) |x| {
        if (std.math.isNan(x)) continue;
        total += x;
        count += 1;
    }
    if (count == 0) return 0.0;
    return total / @as(f64, @floatFromInt(count));
}

fn minMaxAll(m: *const Matrix, want_max: bool) ?f64 {
    var found = false;
    var best: f64 = 0;
    for (m.cells.items) |x| {
        if (std.math.isNan(x)) continue;
        if (!found) {
            best = x;
            found = true;
        } else {
            best = if (want_max) @max(best, x) else @min(best, x);
        }
    }
    return if (found) best else null;
}

fn matrixMult(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id1", "id2" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const a = (try hardMatrix(ctx, site, args.get(0), "matrix.mult: first arg must be matrix")) orelse return .na;
    const other = args.get(1);
    switch (other) {
        .matrix => |b| {
            if (a.cols != b.rows) {
                return fail(ctx, site, "matrix.mult: incompatible dimensions for matrix multiply ({d}x{d} * {d}x{d})", .{ a.rows, a.cols, b.rows, b.cols });
            }
            const out = (try newSized(ctx, site, a.rows, b.cols, 0.0)) orelse return .na;
            var i: usize = 0;
            while (i < a.rows) : (i += 1) {
                var j: usize = 0;
                while (j < b.cols) : (j += 1) {
                    var sum: f64 = 0;
                    var k: usize = 0;
                    while (k < a.cols) : (k += 1) {
                        sum += zeroIfNa(a.get(i, k)) * zeroIfNa(b.get(k, j));
                    }
                    out.set(i, j, sum);
                }
            }
            return .{ .matrix = out };
        },
        .array => |arr| return multVector(ctx, site, a, arr.itemsSlice()),
        .tuple => |items| return multVector(ctx, site, a, items),
        .int, .float, .bool => {
            const k: f64 = switch (other) {
                .int => |x| @floatFromInt(x),
                .float => |x| x,
                .bool => |x| if (x) 1.0 else 0.0,
                else => unreachable,
            };
            const out = (try newSized(ctx, site, a.rows, a.cols, 0.0)) orelse return .na;
            for (a.cells.items, 0..) |x, i| {
                // PYNE copies a non-numeric cell unchanged; NaN is our `na`.
                out.cells.items[i] = if (std.math.isNan(x)) std.math.nan(f64) else x * k;
            }
            return .{ .matrix = out };
        },
        else => return fail(ctx, site, "matrix.mult: second argument must be a matrix, array, or number (got {s})", .{other.typeName()}),
    }
}

fn multVector(ctx: *Context, site: *const CallSite, m: *const Matrix, vector: []const Value) EvalError!Value {
    if (vector.len != m.cols) {
        return fail(ctx, site, "matrix.mult: vector length must match matrix columns ({d} vs {d})", .{ vector.len, m.cols });
    }
    var values = std.ArrayListUnmanaged(f64).empty;
    for (vector) |v| {
        const x: f64 = switch (v) {
            .na => 0.0,
            .int => |i| @floatFromInt(i),
            .float => |f| if (std.math.isNan(f)) 0.0 else f,
            .bool => |b| if (b) 1.0 else 0.0,
            else => {
                try ctx.addCallDiagnostic(site, "matrix.mult: vector element must be numeric (got {s})", .{v.typeName()});
                return .na;
            },
        };
        try values.append(ctx.barAlloc(), x);
    }
    const out = try Array.create(ctx.runAlloc());
    var i: usize = 0;
    while (i < m.rows) : (i += 1) {
        var sum: f64 = 0;
        var j: usize = 0;
        while (j < m.cols) : (j += 1) {
            sum += zeroIfNa(m.get(i, j)) * values.items[j];
        }
        try out.append(.{ .float = sum });
    }
    return .{ .array = out };
}

fn zeroIfNa(x: f64) f64 {
    return if (std.math.isNan(x)) 0.0 else x;
}

fn matrixTranspose(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.transpose: arg must be matrix")) orelse return .na;
    const out = (try newSized(ctx, site, m.cols, m.rows, 0.0)) orelse return .na;
    var r: usize = 0;
    while (r < m.rows) : (r += 1) {
        var c: usize = 0;
        while (c < m.cols) : (c += 1) out.set(c, r, m.get(r, c));
    }
    return .{ .matrix = out };
}

// ---------------------------------------------------------------------------
// Predicates
// ---------------------------------------------------------------------------

const PredicateKind = enum { square, zero, identity };

fn matrixPredicate(ctx: *Context, site: *const CallSite, kind: PredicateKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix predicate: arg must be matrix")) orelse return .na;
    return .{ .bool = switch (kind) {
        .square => m.rows == m.cols,
        .zero => isZero(m),
        .identity => isIdentity(m),
    } };
}

fn isZero(m: *const Matrix) bool {
    for (m.cells.items) |x| {
        // NaN is `na`: PYNE's `None` cells pass the zero check.
        if (std.math.isNan(x)) continue;
        if (x != 0.0) return false;
    }
    return true;
}

fn isIdentity(m: *const Matrix) bool {
    if (m.rows != m.cols) return false;
    var r: usize = 0;
    while (r < m.rows) : (r += 1) {
        var c: usize = 0;
        while (c < m.cols) : (c += 1) {
            const expected: f64 = if (r == c) 1.0 else 0.0;
            if (m.get(r, c) != expected) return false;
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Structural mutation
// ---------------------------------------------------------------------------

fn matrixAddRowCol(ctx: *Context, site: *const CallSite, is_row: bool) EvalError!Value {
    const args = if (is_row)
        (try collectArgs(ctx, site, &.{ "id", "row", "array_id" })) orelse return .na
    else
        (try collectArgs(ctx, site, &.{ "id", "column", "array_id" })) orelse return .na;
    // PYNE's handler reads the first three arguments and ignores extras.
    if (!try arity(ctx, site, &args, 1, max_params)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix.add_row: first arg must be matrix" else "matrix.add_col: first arg must be matrix")) orelse return .na;

    var index: ?i64 = null;
    var data: ?[]const Value = null;
    if (args.written == 1) {
        // PYNE fills a whole row/column with None.
    } else if (args.written == 2) {
        if (isArrayLike(args.get(1))) {
            data = try expectList(ctx, site, args.get(1), if (is_row) "matrix.add_row: array required" else "matrix.add_col: array required");
        } else {
            index = (try expectInt(ctx, site, args.get(1), if (is_row) "matrix.add_row row index" else "matrix.add_col column index")) orelse return .na;
        }
    } else {
        index = (try expectInt(ctx, site, args.get(1), if (is_row) "matrix.add_row row index" else "matrix.add_col column index")) orelse return .na;
        data = try expectList(ctx, site, args.get(2), if (is_row) "matrix.add_row: array required" else "matrix.add_col: array required");
    }
    if (data) |items| {
        if (is_row) {
            try addRow(ctx, site, m, items, index);
        } else {
            try addCol(ctx, site, m, items, index);
        }
    } else {
        const count = if (is_row) m.cols else m.rows;
        var filled = std.ArrayListUnmanaged(Value).empty;
        try filled.appendNTimes(ctx.barAlloc(), .na, count);
        if (is_row) {
            try addRow(ctx, site, m, filled.items, index);
        } else {
            try addCol(ctx, site, m, filled.items, index);
        }
    }
    return .na;
}

fn addRow(ctx: *Context, site: *const CallSite, m: *Matrix, row_values: []const Value, index: ?i64) EvalError!void {
    var row = std.ArrayListUnmanaged(f64).empty;
    for (row_values) |v| try row.append(ctx.barAlloc(), try toCell(ctx, site, v));
    if (m.rows == 0 and m.cols == 0) {
        m.cols = row.items.len;
    } else if (row.items.len != m.cols) {
        try ctx.addCallDiagnostic(site, "matrix.add_row: row size {d} != matrix columns {d}", .{ row.items.len, m.cols });
        return;
    }
    if (index) |i| {
        if (i < 0) {
            try ctx.addCallDiagnostic(site, "matrix.add_row: row index {d} out of range", .{i});
            return;
        }
        if (@as(usize, @intCast(i)) < m.rows) {
            try m.cells.insertSlice(m.alloc, @as(usize, @intCast(i)) * m.cols, row.items);
            m.rows += 1;
            return;
        }
    }
    try m.cells.appendSlice(m.alloc, row.items);
    m.rows += 1;
}

fn addCol(ctx: *Context, site: *const CallSite, m: *Matrix, col_values: []const Value, index: ?i64) EvalError!void {
    var col = std.ArrayListUnmanaged(f64).empty;
    for (col_values) |v| try col.append(ctx.barAlloc(), try toCell(ctx, site, v));
    if (m.rows == 0 and m.cols == 0) {
        try m.cells.appendSlice(m.alloc, col.items);
        m.rows = col.items.len;
        m.cols = if (col.items.len != 0) 1 else 0;
        return;
    }
    if (col.items.len != m.rows) {
        try ctx.addCallDiagnostic(site, "matrix.add_col: column size {d} != matrix rows {d}", .{ col.items.len, m.rows });
        return;
    }
    var at: usize = m.cols;
    if (index) |i| {
        if (i < 0) {
            try ctx.addCallDiagnostic(site, "matrix.add_col: column index {d} out of range", .{i});
            return;
        }
        at = @min(@as(usize, @intCast(i)), m.cols);
    }
    var r: usize = 0;
    while (r < m.rows) : (r += 1) {
        try m.cells.insert(m.alloc, r * (m.cols + 1) + at, col.items[r]);
    }
    m.cols += 1;
}

fn matrixRemoveRowCol(ctx: *Context, site: *const CallSite, is_row: bool) EvalError!Value {
    const args = if (is_row)
        (try collectArgs(ctx, site, &.{ "id", "row" })) orelse return .na
    else
        (try collectArgs(ctx, site, &.{ "id", "column" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix.remove_row: first arg must be matrix" else "matrix.remove_col: first arg must be matrix")) orelse return .na;
    const index = (try expectInt(ctx, site, args.get(1), if (is_row) "matrix.remove_row index" else "matrix.remove_col index")) orelse return .na;
    if (is_row) {
        if (index < 0 or @as(usize, @intCast(index)) >= m.rows) {
            return fail(ctx, site, "matrix.remove_row: row index {d} out of range", .{index});
        }
        const at: usize = @as(usize, @intCast(index)) * m.cols;
        const tail = m.cells.items[at + m.cols ..];
        std.mem.copyForwards(f64, m.cells.items[at .. at + tail.len], tail);
        m.cells.shrinkRetainingCapacity(m.cells.items.len - m.cols);
        m.rows -= 1;
    } else {
        if (index < 0 or @as(usize, @intCast(index)) >= m.cols) {
            return fail(ctx, site, "matrix.remove_col: column index {d} out of range", .{index});
        }
        var r = m.rows;
        while (r > 0) {
            r -= 1;
            _ = m.cells.orderedRemove(r * m.cols + @as(usize, @intCast(index)));
        }
        m.cols -= 1;
    }
    return .na;
}

fn matrixSwap(ctx: *Context, site: *const CallSite, is_row: bool) EvalError!Value {
    const args = if (is_row)
        (try collectArgs(ctx, site, &.{ "id", "row1", "row2" })) orelse return .na
    else
        (try collectArgs(ctx, site, &.{ "id", "column1", "column2" })) orelse return .na;
    if (!try arity(ctx, site, &args, 3, 3)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix.swap_rows: first arg must be matrix" else "matrix.swap_columns: first arg must be matrix")) orelse return .na;
    const a = (try expectInt(ctx, site, args.get(1), if (is_row) "matrix.swap_rows row1" else "matrix.swap_columns col1")) orelse return .na;
    const b = (try expectInt(ctx, site, args.get(2), if (is_row) "matrix.swap_rows row2" else "matrix.swap_columns col2")) orelse return .na;
    if (is_row) {
        if (a < 0 or b < 0 or @as(usize, @intCast(a)) >= m.rows or @as(usize, @intCast(b)) >= m.rows) {
            return fail(ctx, site, "matrix.swap_rows: row index out of range: {d}, {d}", .{ a, b });
        }
        const ra: usize = @intCast(a);
        const rb: usize = @intCast(b);
        var c: usize = 0;
        while (c < m.cols) : (c += 1) {
            const tmp = m.get(ra, c);
            m.set(ra, c, m.get(rb, c));
            m.set(rb, c, tmp);
        }
    } else {
        if (a < 0 or b < 0 or @as(usize, @intCast(a)) >= m.cols or @as(usize, @intCast(b)) >= m.cols) {
            return fail(ctx, site, "matrix.swap_columns: column index out of range: {d}, {d}", .{ a, b });
        }
        const ca: usize = @intCast(a);
        const cb: usize = @intCast(b);
        var r: usize = 0;
        while (r < m.rows) : (r += 1) {
            const tmp = m.get(r, ca);
            m.set(r, ca, m.get(r, cb));
            m.set(r, cb, tmp);
        }
    }
    return .na;
}

fn matrixReshape(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "rows", "columns" })) orelse return .na;
    if (!try arity(ctx, site, &args, 3, 3)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.reshape: first arg must be matrix")) orelse return .na;
    const rows = (try expectInt(ctx, site, args.get(1), "matrix.reshape rows")) orelse return .na;
    const cols = (try expectInt(ctx, site, args.get(2), "matrix.reshape columns")) orelse return .na;
    if (rows < 0 or cols < 0) {
        return fail(ctx, site, "matrix.reshape: rows and columns must be non-negative, got {d}x{d}", .{ rows, cols });
    }
    const total = m.len();
    const target = @as(u128, @intCast(rows)) * @as(u128, @intCast(cols));
    if (target != @as(u128, @intCast(total))) {
        return fail(ctx, site, "matrix.reshape: cannot reshape {d} elements to {d}x{d}", .{ total, rows, cols });
    }
    const out = (try newFromCells(ctx, site, @intCast(rows), @intCast(cols), m.cells.items)) orelse return .na;
    return .{ .matrix = out };
}

fn matrixConcat(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id1", "id2", "axis" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 3)) return .na;
    const a = (try hardMatrix(ctx, site, args.get(0), "matrix.concat: first arg must be matrix")) orelse return .na;
    const b = (try hardMatrix(ctx, site, args.get(1), "matrix.concat: second arg must be matrix")) orelse return .na;
    const axis: i64 = if (args.written > 2)
        (try expectInt(ctx, site, args.get(2), "matrix.concat axis")) orelse return .na
    else
        0;
    if (axis == 0) {
        if (a.cols != b.cols) {
            return fail(ctx, site, "matrix.concat: column count must match for row concatenation ({d} vs {d})", .{ a.cols, b.cols });
        }
        const out = (try newSized(ctx, site, a.rows + b.rows, a.cols, 0.0)) orelse return .na;
        @memcpy(out.cells.items[0..a.cells.items.len], a.cells.items);
        @memcpy(out.cells.items[a.cells.items.len..], b.cells.items);
        return .{ .matrix = out };
    }
    if (a.rows != b.rows) {
        return fail(ctx, site, "matrix.concat: row count must match for column concatenation ({d} vs {d})", .{ a.rows, b.rows });
    }
    const out = (try newSized(ctx, site, a.rows, a.cols + b.cols, 0.0)) orelse return .na;
    var r: usize = 0;
    while (r < a.rows) : (r += 1) {
        var c: usize = 0;
        while (c < a.cols) : (c += 1) out.set(r, c, a.get(r, c));
        c = 0;
        while (c < b.cols) : (c += 1) out.set(r, a.cols + c, b.get(r, c));
    }
    return .{ .matrix = out };
}

fn matrixSubmatrix(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "from_row", "to_row", "from_col", "to_col" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 5)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.submatrix: first arg must be matrix")) orelse return .na;
    const from_row: i64 = if (args.written > 1 and !args.get(1).isStrictNa())
        (try expectInt(ctx, site, args.get(1), "matrix.submatrix from_row")) orelse return .na
    else
        0;
    const to_row: i64 = if (args.written > 2 and !args.get(2).isStrictNa())
        (try expectInt(ctx, site, args.get(2), "matrix.submatrix to_row")) orelse return .na
    else
        @intCast(m.rows);
    const from_col: i64 = if (args.written > 3 and !args.get(3).isStrictNa())
        (try expectInt(ctx, site, args.get(3), "matrix.submatrix from_col")) orelse return .na
    else
        0;
    const to_col: i64 = if (args.written > 4 and !args.get(4).isStrictNa())
        (try expectInt(ctx, site, args.get(4), "matrix.submatrix to_col")) orelse return .na
    else
        @intCast(m.cols);
    const rows: i64 = @intCast(m.rows);
    const cols: i64 = @intCast(m.cols);
    if (!(from_row >= 0 and from_row <= to_row and to_row <= rows)) {
        return fail(ctx, site, "matrix.submatrix: invalid row range {d}:{d}", .{ from_row, to_row });
    }
    if (!(from_col >= 0 and from_col <= to_col and to_col <= cols)) {
        return fail(ctx, site, "matrix.submatrix: invalid column range {d}:{d}", .{ from_col, to_col });
    }
    const out_rows: usize = @intCast(to_row - from_row);
    const out_cols: usize = @intCast(to_col - from_col);
    const out = (try newSized(ctx, site, out_rows, out_cols, 0.0)) orelse return .na;
    var i: usize = 0;
    while (i < out_rows) : (i += 1) {
        var j: usize = 0;
        while (j < out_cols) : (j += 1) {
            out.set(i, j, m.get(@intCast(from_row + @as(i64, @intCast(i))), @intCast(from_col + @as(i64, @intCast(j)))));
        }
    }
    return .{ .matrix = out };
}

fn matrixReverse(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.reverse: arg must be matrix")) orelse return .na;
    // PYNE reverses the row order, then each row: the same as reversing the
    // whole row-major flat buffer.
    std.mem.reverse(f64, m.cells.items);
    return .na;
}

// ---------------------------------------------------------------------------
// Sort
// ---------------------------------------------------------------------------

fn isDescending(v: Value) bool {
    return switch (v) {
        .na => false,
        .bool => |b| b,
        .int => |i| i < 0,
        .float => |f| f < 0,
        .string => |s| containsIgnoreCase(s, "desc"),
        else => containsIgnoreCase(v.typeName(), "desc"),
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const RowSortCtx = struct {
    keys: []const f64,
    reverse: bool,
};

fn rowLess(c: RowSortCtx, a: usize, b: usize) bool {
    if (c.reverse) return c.keys[b] < c.keys[a];
    return c.keys[a] < c.keys[b];
}

fn matrixSort(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "column", "order", "sort_field" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 4)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.sort: first arg must be matrix")) orelse return .na;
    // PYNE returns before validating the column when the matrix has no rows.
    if (m.rows == 0) return .na;
    const column: i64 = if (args.written > 1 and !args.get(1).isStrictNa())
        (try expectInt(ctx, site, args.get(1), "matrix.sort column")) orelse return .na
    else
        0;
    if (column < 0 or @as(usize, @intCast(column)) >= m.cols) {
        return fail(ctx, site, "matrix.sort: column index {d} out of range", .{column});
    }
    const reverse = if (args.written > 2) isDescending(args.get(2)) else false;
    const col: usize = @intCast(column);

    const alloc = ctx.barAlloc();
    var non_na = std.ArrayListUnmanaged(usize).empty;
    var na_rows = std.ArrayListUnmanaged(usize).empty;
    errdefer {
        non_na.deinit(alloc);
        na_rows.deinit(alloc);
    }
    for (0..m.rows) |r| {
        if (std.math.isNan(m.get(r, col))) {
            try na_rows.append(alloc, r);
        } else {
            try non_na.append(alloc, r);
        }
    }
    const keys = try alloc.alloc(f64, non_na.items.len);
    for (non_na.items, 0..) |r, i| keys[i] = m.get(r, col);

    // Stable sort: equal keys keep their original row order (Python's
    // list.sort is stable). Zig's sort is not, so compare indices on ties.
    const order = try alloc.alloc(usize, non_na.items.len);
    for (0..order.len) |i| order[i] = i;
    std.mem.sort(usize, order, RowSortCtx{ .keys = keys, .reverse = reverse }, struct {
        fn less(c: RowSortCtx, a: usize, b: usize) bool {
            if (rowLess(c, a, b)) return true;
            if (rowLess(c, b, a)) return false;
            return a < b;
        }
    }.less);

    const sorted = try alloc.alloc(f64, m.cells.items.len);
    var at: usize = 0;
    for (order) |i| {
        const r = non_na.items[i];
        @memcpy(sorted[at .. at + m.cols], m.cells.items[r * m.cols .. (r + 1) * m.cols]);
        at += m.cols;
    }
    for (na_rows.items) |r| {
        @memcpy(sorted[at .. at + m.cols], m.cells.items[r * m.cols .. (r + 1) * m.cols]);
        at += m.cols;
    }
    @memcpy(m.cells.items, sorted);
    return .na;
}

// ---------------------------------------------------------------------------
// Statistics
// ---------------------------------------------------------------------------

fn matrixMedian(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.median: arg must be matrix")) orelse return .na;
    const alloc = ctx.barAlloc();
    var values = std.ArrayListUnmanaged(f64).empty;
    for (m.cells.items) |x| {
        if (std.math.isNan(x)) continue;
        try values.append(alloc, x);
    }
    if (values.items.len == 0) return .na;
    std.mem.sort(f64, values.items, {}, struct {
        fn less(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.less);
    const n = values.items.len;
    if (n % 2 == 1) return .{ .float = values.items[n / 2] };
    return .{ .float = (values.items[n / 2 - 1] + values.items[n / 2]) / 2.0 };
}

/// Python `Counter.most_common(1)` semantics shared by `mode`, `mode_all`,
/// `mode_row` and `mode_col`: ties go to the first encountered value and all
/// NaN cells form one group. Returns the winning cell (NaN when it came from
/// the NaN group), or null for an empty line.
fn modeOfCells(cells: []const f64) ?f64 {
    if (cells.len == 0) return null;
    var best: f64 = cells[0];
    var best_count: usize = 0;
    for (cells, 0..) |x, i| {
        var count: usize = 0;
        for (cells) |y| {
            const same = (std.math.isNan(x) and std.math.isNan(y)) or x == y;
            if (same) count += 1;
        }
        if (count > best_count) {
            best_count = count;
            best = x;
        }
        _ = i;
    }
    return best;
}

fn modeValue(best: f64) Value {
    return if (std.math.isNan(best)) .na else .{ .float = best };
}

fn matrixMode(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.mode: arg must be matrix")) orelse return .na;
    const best = modeOfCells(m.cells.items) orelse return .na;
    return modeValue(best);
}

fn matrixTrace(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.trace: arg must be matrix")) orelse return .na;
    var total: f64 = 0;
    const n = @min(m.rows, m.cols);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const x = m.get(i, i);
        if (!std.math.isNan(x)) total += x;
    }
    return .{ .float = total };
}

// ---------------------------------------------------------------------------
// Linear algebra (hand-rolled f64; see the module docs)
// ---------------------------------------------------------------------------

/// Dense f64 copy of the matrix; NaN cells read as 0.0 (PYNE
/// `_as_float_grid` on `None` cells).
fn floatGrid(ctx: *Context, m: *const Matrix) EvalError![]f64 {
    const out = try ctx.barAlloc().alloc(f64, m.cells.items.len);
    for (m.cells.items, 0..) |x, i| out[i] = zeroIfNa(x);
    return out;
}

fn matrixDet(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.det: arg must be matrix")) orelse return .na;
    if (m.rows != m.cols) return fail(ctx, site, "matrix.det requires a square matrix", .{});
    const grid = try floatGrid(ctx, m);
    return .{ .float = detGrid(grid, m.rows) };
}

fn detGrid(a: []f64, n: usize) f64 {
    if (n == 0) return 1.0;
    var det: f64 = 1.0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var pivot = i;
        var r = i + 1;
        while (r < n) : (r += 1) {
            if (@abs(a[r * n + i]) > @abs(a[pivot * n + i])) pivot = r;
        }
        if (a[pivot * n + i] == 0.0) return 0.0;
        if (pivot != i) {
            var c: usize = 0;
            while (c < n) : (c += 1) {
                const tmp = a[i * n + c];
                a[i * n + c] = a[pivot * n + c];
                a[pivot * n + c] = tmp;
            }
            det = -det;
        }
        det *= a[i * n + i];
        r = i + 1;
        while (r < n) : (r += 1) {
            const factor = a[r * n + i] / a[i * n + i];
            if (factor != 0.0) {
                var c = i;
                while (c < n) : (c += 1) {
                    a[r * n + c] -= factor * a[i * n + c];
                }
            }
        }
    }
    return det;
}

fn matrixInv(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.inv: arg must be matrix")) orelse return .na;
    if (m.rows != m.cols) return fail(ctx, site, "matrix.inv requires a square matrix", .{});
    // PYNE delegates to numpy, which rejects a 0x0 array; the engine reports
    // the same hard diagnostic instead of inventing an empty inverse.
    if (m.rows == 0) return fail(ctx, site, "matrix.inv: empty matrix is not invertible", .{});
    const grid = try floatGrid(ctx, m);
    const inv = invGrid(ctx.barAlloc(), grid, m.rows) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Singular => return fail(ctx, site, "matrix.inv: matrix is singular (not invertible)", .{}),
    };
    const out = (try newFromCells(ctx, site, m.rows, m.cols, inv)) orelse return .na;
    return .{ .matrix = out };
}

const InvError = error{ OutOfMemory, Singular };

fn invGrid(alloc: std.mem.Allocator, a: []const f64, n: usize) InvError![]f64 {
    if (n == 0) return alloc.alloc(f64, 0);
    const width = 2 * n;
    var aug = try alloc.alloc(f64, n * width);
    defer alloc.free(aug);
    var max_abs: f64 = 0;
    for (a) |x| max_abs = @max(max_abs, @abs(x));
    const tol = @max(max_abs * 1e-14, std.math.floatMin(f64));
    var r: usize = 0;
    while (r < n) : (r += 1) {
        var c: usize = 0;
        while (c < n) : (c += 1) aug[r * width + c] = a[r * n + c];
        c = 0;
        while (c < n) : (c += 1) aug[r * width + n + c] = if (r == c) 1.0 else 0.0;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var pivot = i;
        r = i + 1;
        while (r < n) : (r += 1) {
            if (@abs(aug[r * width + i]) > @abs(aug[pivot * width + i])) pivot = r;
        }
        if (@abs(aug[pivot * width + i]) <= tol) return error.Singular;
        if (pivot != i) {
            var c: usize = 0;
            while (c < width) : (c += 1) {
                const tmp = aug[i * width + c];
                aug[i * width + c] = aug[pivot * width + c];
                aug[pivot * width + c] = tmp;
            }
        }
        const lead = aug[i * width + i];
        var c: usize = 0;
        while (c < width) : (c += 1) aug[i * width + c] /= lead;
        r = 0;
        while (r < n) : (r += 1) {
            if (r == i) continue;
            const factor = aug[r * width + i];
            if (factor != 0.0) {
                c = 0;
                while (c < width) : (c += 1) aug[r * width + c] -= factor * aug[i * width + c];
            }
        }
    }
    const out = try alloc.alloc(f64, n * n);
    r = 0;
    while (r < n) : (r += 1) {
        @memcpy(out[r * n .. (r + 1) * n], aug[r * width + n .. r * width + width]);
    }
    return out;
}

fn matrixPinv(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.pinv: arg must be matrix")) orelse return .na;
    // PYNE `_from_float_grid`: numpy's `(n x m)` tolist() collapses an empty
    // outer list to a 0x0 matrix.
    if (m.rows == 0 or m.cols == 0) return empty(ctx);
    const grid = try floatGrid(ctx, m);
    const pinv = try pinvGrid(ctx.barAlloc(), grid, m.rows, m.cols);
    const out = (try newFromCells(ctx, site, m.cols, m.rows, pinv)) orelse return .na;
    return .{ .matrix = out };
}

/// Moore-Penrose pseudoinverse via one-sided Jacobi SVD. Rotates the columns
/// of `a` until pairwise orthogonal; the column norms are the singular
/// values, the accumulated rotations give `V`, and `A V` gives `Σ U`.
/// Singular values at or below `1e-15 * σmax` are dropped (numpy's default
/// `rcond`). Returns the `n x m` pseudoinverse.
fn pinvGrid(alloc: std.mem.Allocator, a: []const f64, m: usize, n: usize) EvalError![]f64 {
    var u = try alloc.dupe(f64, a);
    defer alloc.free(u);
    var v = try alloc.alloc(f64, n * n);
    defer alloc.free(v);
    for (0..n) |r| {
        for (0..n) |c| v[r * n + c] = if (r == c) 1.0 else 0.0;
    }
    var iter: usize = 0;
    while (iter < 60) : (iter += 1) {
        var off: f64 = 0;
        var p: usize = 0;
        while (p + 1 < n) : (p += 1) {
            var q = p + 1;
            while (q < n) : (q += 1) {
                var alpha: f64 = 0;
                var beta: f64 = 0;
                var gamma: f64 = 0;
                for (0..m) |row| {
                    alpha += u[row * n + p] * u[row * n + p];
                    beta += u[row * n + q] * u[row * n + q];
                    gamma += u[row * n + p] * u[row * n + q];
                }
                off += gamma * gamma;
                if (gamma == 0.0 or @abs(gamma) <= 1e-16 * @sqrt(alpha * beta)) continue;
                const zeta = (beta - alpha) / (2.0 * gamma);
                const t = if (zeta >= 0.0)
                    1.0 / (zeta + @sqrt(1.0 + zeta * zeta))
                else
                    -1.0 / (-zeta + @sqrt(1.0 + zeta * zeta));
                const c = 1.0 / @sqrt(1.0 + t * t);
                const s = c * t;
                for (0..m) |row| {
                    const up = u[row * n + p];
                    const uq = u[row * n + q];
                    u[row * n + p] = c * up - s * uq;
                    u[row * n + q] = s * up + c * uq;
                }
                for (0..n) |row| {
                    const vp = v[row * n + p];
                    const vq = v[row * n + q];
                    v[row * n + p] = c * vp - s * vq;
                    v[row * n + q] = s * vp + c * vq;
                }
            }
        }
        if (off <= 1e-30) break;
    }
    var sigma = try alloc.alloc(f64, n);
    defer alloc.free(sigma);
    for (0..n) |j| {
        var sum: f64 = 0;
        for (0..m) |r| sum += u[r * n + j] * u[r * n + j];
        sigma[j] = @sqrt(sum);
    }
    var sigma_max: f64 = 0;
    for (sigma) |x| sigma_max = @max(sigma_max, x);
    const cutoff = sigma_max * 1e-15;
    const out = try alloc.alloc(f64, n * m);
    @memset(out, 0.0);
    for (0..n) |k| {
        if (sigma[k] <= cutoff) continue;
        const scale = 1.0 / (sigma[k] * sigma[k]);
        for (0..n) |i| {
            const vik = v[i * n + k] * scale;
            for (0..m) |j| out[i * m + j] += vik * u[j * n + k];
        }
    }
    return out;
}

fn matrixRank(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.rank: arg must be matrix")) orelse return .na;
    if (m.rows == 0 or m.cols == 0) return .{ .int = 0 };
    const grid = try floatGrid(ctx, m);
    return .{ .int = @intCast(rankGrid(grid, m.rows, m.cols)) };
}

fn rankGrid(a: []f64, rows: usize, cols: usize) usize {
    var max_abs: f64 = 0;
    for (a) |x| max_abs = @max(max_abs, @abs(x));
    if (max_abs == 0.0) return 0;
    const tol = max_abs * @as(f64, @floatFromInt(@max(rows, cols))) * std.math.floatEps(f64);
    var rank: usize = 0;
    var pivot_row: usize = 0;
    var col: usize = 0;
    while (col < cols) : (col += 1) {
        var pivot = pivot_row;
        var r = pivot_row + 1;
        while (r < rows) : (r += 1) {
            if (@abs(a[r * cols + col]) > @abs(a[pivot * cols + col])) pivot = r;
        }
        if (@abs(a[pivot * cols + col]) <= tol) continue;
        if (pivot != pivot_row) {
            var c: usize = 0;
            while (c < cols) : (c += 1) {
                const tmp = a[pivot_row * cols + c];
                a[pivot_row * cols + c] = a[pivot * cols + c];
                a[pivot * cols + c] = tmp;
            }
        }
        const lead = a[pivot_row * cols + col];
        r = 0;
        while (r < rows) : (r += 1) {
            if (r == pivot_row) continue;
            const factor = a[r * cols + col] / lead;
            if (factor != 0.0) {
                var c = col;
                while (c < cols) : (c += 1) {
                    a[r * cols + c] -= factor * a[pivot_row * cols + c];
                }
            }
        }
        rank += 1;
        pivot_row += 1;
        if (pivot_row == rows) break;
    }
    return rank;
}

fn matrixKron(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id1", "id2" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const a = (try hardMatrix(ctx, site, args.get(0), "matrix.kron: first arg must be matrix")) orelse return .na;
    const b = (try hardMatrix(ctx, site, args.get(1), "matrix.kron: second arg must be matrix")) orelse return .na;
    const rows = std.math.mul(usize, a.rows, b.rows) catch {
        return fail(ctx, site, "matrix.kron: result is too large", .{});
    };
    const cols = std.math.mul(usize, a.cols, b.cols) catch {
        return fail(ctx, site, "matrix.kron: result is too large", .{});
    };
    const out = (try newSized(ctx, site, rows, cols, 0.0)) orelse return .na;
    var i: usize = 0;
    while (i < a.rows) : (i += 1) {
        var j: usize = 0;
        while (j < a.cols) : (j += 1) {
            const x = zeroIfNa(a.get(i, j));
            var k: usize = 0;
            while (k < b.rows) : (k += 1) {
                var l: usize = 0;
                while (l < b.cols) : (l += 1) {
                    out.set(i * b.rows + k, j * b.cols + l, x * zeroIfNa(b.get(k, l)));
                }
            }
        }
    }
    return .{ .matrix = out };
}

fn matrixPow(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "exponent" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.pow: first arg must be matrix")) orelse return .na;
    const exponent = (try expectInt(ctx, site, args.get(1), "matrix.pow exponent")) orelse return .na;
    if (exponent < 0) return fail(ctx, site, "matrix.pow exponent must be non-negative", .{});
    if (m.rows != m.cols) return fail(ctx, site, "matrix.pow requires a square matrix", .{});
    // numpy's `matrix_power` rejects a 0x0 array; PYNE surfaces that as a
    // diagnostic, so the engine does too.
    if (m.rows == 0) return fail(ctx, site, "matrix.pow: empty matrix is not supported", .{});
    const grid = try floatGrid(ctx, m);
    const out_cells = try powGrid(ctx.barAlloc(), grid, m.rows, @intCast(exponent));
    const out = (try newFromCells(ctx, site, m.rows, m.cols, out_cells)) orelse return .na;
    return .{ .matrix = out };
}

fn powGrid(alloc: std.mem.Allocator, a: []const f64, n: usize, exponent: u64) EvalError![]f64 {
    var result = try alloc.alloc(f64, n * n);
    errdefer alloc.free(result);
    for (0..n) |r| {
        for (0..n) |c| result[r * n + c] = if (r == c) 1.0 else 0.0;
    }
    if (exponent == 0) return result;
    const base = try alloc.dupe(f64, a);
    defer alloc.free(base);
    var e = exponent;
    while (e > 0) {
        if (e & 1 == 1) {
            const product = try alloc.alloc(f64, n * n);
            matmul(result, base, n, product);
            alloc.free(result);
            result = product;
        }
        e >>= 1;
        if (e > 0) {
            const square = try alloc.alloc(f64, n * n);
            matmul(base, base, n, square);
            @memcpy(base, square);
            alloc.free(square);
        }
    }
    return result;
}

/// `out = a * b`, all `n x n` (square only; `pow` is the sole caller).
fn matmul(a: []const f64, b: []const f64, n: usize, out: []f64) void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = 0;
        while (j < n) : (j += 1) {
            var sum: f64 = 0;
            var k: usize = 0;
            while (k < n) : (k += 1) sum += a[i * n + k] * b[k * n + j];
            out[i * n + j] = sum;
        }
    }
}

// ---------------------------------------------------------------------------
// Row/column lines (E6d)
// ---------------------------------------------------------------------------

/// `_expect_int` for a 0-based line index, bounded to `limit`.
fn lineIndex(ctx: *Context, site: *const CallSite, v: Value, what: []const u8, limit: usize) EvalError!?usize {
    const index = (try expectInt(ctx, site, v, what)) orelse return null;
    if (index < 0 or @as(usize, @intCast(index)) >= limit) {
        try ctx.addCallDiagnostic(site, "{s}: index {d} out of range", .{ site.name, index });
        return null;
    }
    return @intCast(index);
}

const LineStats = struct { total: f64, count: usize, min: f64, max: f64 };

fn lineStats(m: *const Matrix, is_row: bool, index: usize) LineStats {
    var s: LineStats = .{ .total = 0, .count = 0, .min = 0, .max = 0 };
    const limit = if (is_row) m.cols else m.rows;
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        const x = if (is_row) m.get(index, i) else m.get(i, index);
        if (std.math.isNan(x)) continue;
        if (s.count == 0) {
            s.min = x;
            s.max = x;
        } else {
            if (x < s.min) s.min = x;
            if (x > s.max) s.max = x;
        }
        s.total += x;
        s.count += 1;
    }
    return s;
}

const LineKind = enum { sum, avg, min, max };

fn matrixLineAggregate(ctx: *Context, site: *const CallSite, comptime kind: LineKind, comptime is_row: bool) EvalError!Value {
    const names: []const []const u8 = if (is_row) &.{ "id", "row" } else &.{ "id", "column" };
    const args = (try collectArgs(ctx, site, names)) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix: first arg must be matrix" else "matrix: first arg must be matrix")) orelse return .na;
    const limit = if (is_row) m.rows else m.cols;
    const index = (try lineIndex(ctx, site, args.get(1), if (is_row) "row index" else "column index", limit)) orelse return .na;
    const s = lineStats(m, is_row, index);
    switch (kind) {
        // PYNE seeds the accumulator with an untyped `0`, so an all-`na` line
        // yields the int `0` for sum/avg (matching `sum_all`/`avg_all`).
        .sum => return if (s.count == 0) .{ .int = 0 } else .{ .float = s.total },
        .avg => return if (s.count == 0) .{ .int = 0 } else .{ .float = s.total / @as(f64, @floatFromInt(s.count)) },
        .min => return if (s.count == 0) .na else .{ .float = s.min },
        .max => return if (s.count == 0) .na else .{ .float = s.max },
    }
}

fn matrixLineMode(ctx: *Context, site: *const CallSite, comptime is_row: bool) EvalError!Value {
    const names: []const []const u8 = if (is_row) &.{ "id", "row" } else &.{ "id", "column" };
    const args = (try collectArgs(ctx, site, names)) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix: first arg must be matrix")) orelse return .na;
    const limit = if (is_row) m.rows else m.cols;
    const index = (try lineIndex(ctx, site, args.get(1), if (is_row) "row index" else "column index", limit)) orelse return .na;
    const len = if (is_row) m.cols else m.rows;
    if (len == 0) return .na;
    const buf = try ctx.barAlloc().alloc(f64, len);
    for (0..len) |i| buf[i] = if (is_row) m.get(index, i) else m.get(i, index);
    const best = modeOfCells(buf) orelse return .na;
    return modeValue(best);
}

fn matrixCopyLine(ctx: *Context, site: *const CallSite, comptime is_row: bool) EvalError!Value {
    const names: []const []const u8 = if (is_row) &.{ "id", "row" } else &.{ "id", "column" };
    const args = (try collectArgs(ctx, site, names)) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix.copy_row: first arg must be matrix" else "matrix.copy_col: first arg must be matrix")) orelse return .na;
    const limit = if (is_row) m.rows else m.cols;
    const index = (try lineIndex(ctx, site, args.get(1), if (is_row) "row index" else "column index", limit)) orelse return .na;
    const len = if (is_row) m.cols else m.rows;
    const out = try Array.create(ctx.runAlloc());
    for (0..len) |i| {
        try out.append(cellValue(m, if (is_row) index else i, if (is_row) i else index));
    }
    return .{ .array = out };
}

fn matrixFillLine(ctx: *Context, site: *const CallSite, comptime is_row: bool) EvalError!Value {
    const names: []const []const u8 = if (is_row) &.{ "id", "row", "value" } else &.{ "id", "column", "value" };
    const args = (try collectArgs(ctx, site, names)) orelse return .na;
    if (!try arity(ctx, site, &args, 3, 3)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix.fill_row: first arg must be matrix" else "matrix.fill_col: first arg must be matrix")) orelse return .na;
    const limit = if (is_row) m.rows else m.cols;
    const index = (try lineIndex(ctx, site, args.get(1), if (is_row) "row index" else "column index", limit)) orelse return .na;
    const value = try toCell(ctx, site, args.get(2));
    const len = if (is_row) m.cols else m.rows;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (is_row) m.set(index, i, value) else m.set(i, index, value);
    }
    return .na;
}

fn matrixFillDiagonal(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.fill_diagonal: first arg must be matrix")) orelse return .na;
    const value = try toCell(ctx, site, args.get(1));
    const n = @min(m.rows, m.cols);
    var i: usize = 0;
    while (i < n) : (i += 1) m.set(i, i, value);
    return .na;
}

fn matrixReverseAxis(ctx: *Context, site: *const CallSite, comptime is_row: bool) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (is_row) "matrix.reverse_rows: arg must be matrix" else "matrix.reverse_cols: arg must be matrix")) orelse return .na;
    if (is_row) {
        if (m.rows == 0) return .na;
        var top: usize = 0;
        var bottom: usize = m.rows - 1;
        while (top < bottom) : ({
            top += 1;
            bottom -= 1;
        }) {
            var a_idx = top * m.cols;
            var b_idx = bottom * m.cols;
            var c: usize = 0;
            while (c < m.cols) : (c += 1) {
                const tmp = m.cells.items[a_idx];
                m.cells.items[a_idx] = m.cells.items[b_idx];
                m.cells.items[b_idx] = tmp;
                a_idx += 1;
                b_idx += 1;
            }
        }
    } else {
        var r: usize = 0;
        while (r < m.rows) : (r += 1) {
            std.mem.reverse(f64, m.cells.items[r * m.cols .. (r + 1) * m.cols]);
        }
    }
    return .na;
}

// ---------------------------------------------------------------------------
// Whole-matrix aggregates (E6d)
// ---------------------------------------------------------------------------

const UnaryAggKind = enum { sum, avg, min, max };

fn matrixUnaryAggregate(ctx: *Context, site: *const CallSite, comptime kind: UnaryAggKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix: arg must be matrix")) orelse return .na;
    switch (kind) {
        // PYNE seeds the accumulator with an untyped `0`, so an all-`na`
        // matrix yields the int `0` for sum/avg (matching `matrix.sum`).
        .sum => return if (hasNumeric(m)) .{ .float = sumAll(m) } else .{ .int = 0 },
        .avg => return if (hasNumeric(m)) .{ .float = avgAll(m) } else .{ .int = 0 },
        .min => return if (minMaxAll(m, false)) |x| .{ .float = x } else .na,
        .max => return if (minMaxAll(m, true)) |x| .{ .float = x } else .na,
    }
}

fn matrixModeAll(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.mode_all: arg must be matrix")) orelse return .na;
    const best = modeOfCells(m.cells.items) orelse return .na;
    return modeValue(best);
}

/// Sample variance (`ddof = 1`) and sample stdev, matching PYNE's
/// `statistics.variance` / `statistics.stdev`. Accumulated in `f128`;
/// fewer than two numeric cells yield `na` (PYNE returns `None`).
fn matrixVariance(ctx: *Context, site: *const CallSite, comptime want_stdev: bool) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), if (want_stdev) "matrix.stdev: arg must be matrix" else "matrix.variance: arg must be matrix")) orelse return .na;
    var count: u128 = 0;
    var total: f128 = 0;
    for (m.cells.items) |x| {
        if (std.math.isNan(x)) continue;
        count += 1;
        total += @as(f128, x);
    }
    if (count < 2) return .na;
    const c: f128 = @floatFromInt(count);
    const mean = total / c;
    var devsq: f128 = 0;
    for (m.cells.items) |x| {
        if (std.math.isNan(x)) continue;
        const d = @as(f128, x) - mean;
        devsq += d * d;
    }
    var result = devsq / @as(f128, @floatFromInt(count - 1));
    if (want_stdev) result = @sqrt(result);
    return .{ .float = @floatCast(result) };
}

// ---------------------------------------------------------------------------
// sort_indices
// ---------------------------------------------------------------------------

fn matrixSortIndices(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "column", "order", "sort_field" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 4)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix.sort_indices: first arg must be matrix")) orelse return .na;
    const out = try Array.create(ctx.runAlloc());
    // PYNE returns [] for an empty matrix without validating the column.
    if (m.rows == 0) return .{ .array = out };
    const column: i64 = if (args.written > 1 and !args.get(1).isStrictNa())
        (try expectInt(ctx, site, args.get(1), "matrix.sort_indices column")) orelse return .na
    else
        0;
    if (column < 0 or @as(usize, @intCast(column)) >= m.cols) {
        return fail(ctx, site, "matrix.sort_indices: column index {d} out of range", .{column});
    }
    const reverse = if (args.written > 2) isDescending(args.get(2)) else false;
    const col: usize = @intCast(column);

    // Same ordering as `matrix.sort`: non-`na` rows sorted stably by the
    // column, `na` rows last (in original order). `sort_field` is accepted
    // for compatibility and ignored (cells are scalar floats).
    const alloc = ctx.barAlloc();
    var non_na = std.ArrayListUnmanaged(usize).empty;
    var na_rows = std.ArrayListUnmanaged(usize).empty;
    errdefer {
        non_na.deinit(alloc);
        na_rows.deinit(alloc);
    }
    for (0..m.rows) |r| {
        if (std.math.isNan(m.get(r, col))) {
            try na_rows.append(alloc, r);
        } else {
            try non_na.append(alloc, r);
        }
    }
    const keys = try alloc.alloc(f64, non_na.items.len);
    for (non_na.items, 0..) |r, i| keys[i] = m.get(r, col);
    const order = try alloc.alloc(usize, non_na.items.len);
    for (0..order.len) |i| order[i] = i;
    std.mem.sort(usize, order, RowSortCtx{ .keys = keys, .reverse = reverse }, struct {
        fn less(c: RowSortCtx, a: usize, b: usize) bool {
            if (rowLess(c, a, b)) return true;
            if (rowLess(c, b, a)) return false;
            return a < b;
        }
    }.less);
    for (order) |i| try out.append(.{ .int = @intCast(non_na.items[i]) });
    for (na_rows.items) |r| try out.append(.{ .int = @intCast(r) });
    return .{ .array = out };
}

// ---------------------------------------------------------------------------
// Predicates (E6d)
// ---------------------------------------------------------------------------

const Predicate2Kind = enum { antidiagonal, antisymmetric, binary, diagonal, stochastic, symmetric, triangular };

fn matrixPredicate2(ctx: *Context, site: *const CallSite, comptime kind: Predicate2Kind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const m = (try hardMatrix(ctx, site, args.get(0), "matrix predicate: arg must be matrix")) orelse return .na;
    return .{ .bool = switch (kind) {
        .antidiagonal => isAntidiagonal(m),
        .antisymmetric => isAntisymmetric(m),
        .binary => isBinary(m),
        .diagonal => isDiagonal(m),
        .stochastic => isStochastic(m),
        .symmetric => isSymmetric(m),
        .triangular => isTriangular(m),
    } };
}

/// `is_antidiagonal`: square matrix whose off-anti-diagonal cells are zero or
/// `na`. Numeric non-zero cells off the anti-diagonal fail; `na` cells pass.
/// PYNE does not reject non-numeric cells here (unlike `is_diagonal`), which
/// the f64 grid cannot distinguish anyway.
fn isAntidiagonal(m: *const Matrix) bool {
    if (m.rows != m.cols) return false;
    const n = m.rows;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = 0;
        while (j < n) : (j += 1) {
            if (i + j == n - 1) continue;
            const x = m.get(i, j);
            if (!std.math.isNan(x) and x != 0.0) return false;
        }
    }
    return true;
}

/// `is_antisymmetric`: square matrix with `A == -Aᵀ`. Diagonal cells must be
/// zero or `na`; off-diagonal pairs must be exact negations when both are
/// numeric. A mixed `na`/numeric pair fails (PYNE's `a != b` path); two `na`
/// cells pass.
fn isAntisymmetric(m: *const Matrix) bool {
    if (m.rows != m.cols) return false;
    const n = m.rows;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = i;
        while (j < n) : (j += 1) {
            const a = m.get(i, j);
            const b = m.get(j, i);
            if (i == j) {
                if (!std.math.isNan(a) and a != 0.0) return false;
                continue;
            }
            const a_na = std.math.isNan(a);
            const b_na = std.math.isNan(b);
            if (!a_na and !b_na) {
                if (a != -b) return false;
            } else if (a_na != b_na) {
                return false;
            }
        }
    }
    return true;
}

/// `is_binary`: every cell is numeric and exactly `0` or `1`. `na` fails.
/// The empty matrix is vacuously binary.
fn isBinary(m: *const Matrix) bool {
    for (m.cells.items) |x| {
        if (std.math.isNan(x)) return false;
        if (x != 0.0 and x != 1.0) return false;
    }
    return true;
}

/// `is_diagonal`: square matrix whose off-diagonal cells are zero or `na`.
fn isDiagonal(m: *const Matrix) bool {
    if (m.rows != m.cols) return false;
    const n = m.rows;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = 0;
        while (j < n) : (j += 1) {
            if (i == j) continue;
            const x = m.get(i, j);
            if (!std.math.isNan(x) and x != 0.0) return false;
        }
    }
    return true;
}

/// `is_stochastic`: every row is non-negative and sums to `1` within `1e-9`.
/// A `na` cell breaks the row. The empty matrix is vacuously stochastic; a
/// matrix with zero columns (but rows) is not (row sum `0 != 1`).
fn isStochastic(m: *const Matrix) bool {
    var i: usize = 0;
    while (i < m.rows) : (i += 1) {
        var total: f64 = 0.0;
        var j: usize = 0;
        while (j < m.cols) : (j += 1) {
            const x = m.get(i, j);
            if (std.math.isNan(x)) return false;
            if (x < 0.0) return false;
            total += x;
        }
        if (@abs(total - 1.0) > 1e-9) return false;
    }
    return true;
}

/// `is_symmetric`: square matrix with `A == Aᵀ`. Two `na` cells mirror each
/// other; a mixed pair fails (PYNE's `None != 1.0` path). Exact equality.
fn isSymmetric(m: *const Matrix) bool {
    if (m.rows != m.cols) return false;
    const n = m.rows;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = i + 1;
        while (j < n) : (j += 1) {
            const a = m.get(i, j);
            const b = m.get(j, i);
            const a_na = std.math.isNan(a);
            const b_na = std.math.isNan(b);
            if (a_na and b_na) continue;
            if (a_na != b_na) return false;
            if (a != b) return false;
        }
    }
    return true;
}

/// `is_triangular`: upper- or lower-triangular. Strictly-lower cells must
/// be zero or `na` for the upper case (and vice versa); `na` cells count as
/// zero. The empty matrix is vacuously triangular.
fn isTriangular(m: *const Matrix) bool {
    if (m.rows != m.cols) return false;
    const n = m.rows;
    var upper = true;
    var lower = true;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = 0;
        while (j < n) : (j += 1) {
            if (i == j) continue;
            const x = m.get(i, j);
            if (std.math.isNan(x) or x == 0.0) continue;
            if (i > j) upper = false else lower = false;
        }
    }
    return upper or lower;
}

// ---------------------------------------------------------------------------
// Eigendecomposition (symmetric; hand-rolled cyclic Jacobi)
// ---------------------------------------------------------------------------

fn gridIsSymmetric(grid: []const f64, n: usize, rel_tol: f64) bool {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = i + 1;
        while (j < n) : (j += 1) {
            const a = grid[i * n + j];
            const b = grid[j * n + i];
            const d = @abs(a - b);
            const scale = @max(@max(@abs(a), @abs(b)), 1.0);
            if (d > rel_tol * scale) return false;
        }
    }
    return true;
}

const JacobiResult = struct { values: []f64, vectors: []f64 };

/// Cyclic Jacobi sweep for a real symmetric `n x n` grid (NaN already
/// zeroed). Returns eigenvalues in ascending order plus the eigenvector
/// matrix (column `k` is the eigenvector for `values[k]`), with each vector
/// normalized so its largest-|component| entry is positive (first wins on
/// ties) — a deterministic sign convention PYNE does not fix, since numpy's
/// signs are LAPACK-internal. Allocates from `alloc`; never freed.
fn jacobiEigen(alloc: std.mem.Allocator, grid: []const f64, n: usize) EvalError!JacobiResult {
    const a = try alloc.alloc(f64, n * n);
    @memcpy(a, grid);
    const v = try alloc.alloc(f64, n * n);
    for (0..n) |i| {
        for (0..n) |j| v[i * n + j] = if (i == j) 1.0 else 0.0;
    }
    var sweep: usize = 0;
    while (sweep < 100) : (sweep += 1) {
        var off2: f64 = 0;
        var p: usize = 0;
        while (p < n) : (p += 1) {
            var q: usize = p + 1;
            while (q < n) : (q += 1) {
                const x = a[p * n + q];
                off2 += x * x;
            }
        }
        if (off2 <= 1e-30) break;
        p = 0;
        while (p < n) : (p += 1) {
            var q: usize = p + 1;
            while (q < n) : (q += 1) {
                const apq = a[p * n + q];
                if (apq == 0.0) continue;
                const app = a[p * n + p];
                const aqq = a[q * n + q];
                const theta = (aqq - app) / (2.0 * apq);
                const t = if (theta >= 0.0)
                    1.0 / (theta + @sqrt(theta * theta + 1.0))
                else
                    -1.0 / (-theta + @sqrt(theta * theta + 1.0));
                const c = 1.0 / @sqrt(1.0 + t * t);
                const s = t * c;
                var k: usize = 0;
                while (k < n) : (k += 1) {
                    if (k == p or k == q) continue;
                    const akp = a[k * n + p];
                    const akq = a[k * n + q];
                    const nkp = c * akp - s * akq;
                    const nkq = s * akp + c * akq;
                    a[k * n + p] = nkp;
                    a[p * n + k] = nkp;
                    a[k * n + q] = nkq;
                    a[q * n + k] = nkq;
                }
                a[p * n + p] = c * c * app - 2.0 * s * c * apq + s * s * aqq;
                a[q * n + q] = s * s * app + 2.0 * s * c * apq + c * c * aqq;
                a[p * n + q] = 0.0;
                a[q * n + p] = 0.0;
                k = 0;
                while (k < n) : (k += 1) {
                    const vkp = v[k * n + p];
                    const vkq = v[k * n + q];
                    v[k * n + p] = c * vkp - s * vkq;
                    v[k * n + q] = s * vkp + c * vkq;
                }
            }
        }
    }
    // Ascending order by eigenvalue (insertion sort; n is tiny).
    const order = try alloc.alloc(usize, n);
    for (0..n) |i| order[i] = i;
    var i: usize = 1;
    while (i < n) : (i += 1) {
        var j: usize = i;
        while (j > 0) : (j -= 1) {
            const wj = a[order[j] * n + order[j]];
            const wp = a[order[j - 1] * n + order[j - 1]];
            if (wj >= wp) break;
            const tmp = order[j];
            order[j] = order[j - 1];
            order[j - 1] = tmp;
        }
    }
    const values = try alloc.alloc(f64, n);
    const vectors = try alloc.alloc(f64, n * n);
    for (0..n) |col| {
        const src = order[col];
        values[col] = a[src * n + src];
        var max_i: usize = 0;
        var max_abs: f64 = 0.0;
        for (0..n) |r| {
            const x = @abs(v[r * n + src]);
            if (x > max_abs) {
                max_abs = x;
                max_i = r;
            }
        }
        const sign: f64 = if (v[max_i * n + src] < 0.0) -1.0 else 1.0;
        for (0..n) |r| vectors[r * n + col] = v[r * n + src] * sign;
    }
    return .{ .values = values, .vectors = vectors };
}

fn matrixEigen(ctx: *Context, site: *const CallSite, comptime want_vectors: bool) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const label = if (want_vectors) "matrix.eigenvectors" else "matrix.eigenvalues";
    const m = (try hardMatrix(ctx, site, args.get(0), label ++ ": arg must be matrix")) orelse return .na;
    if (m.rows != m.cols) {
        return fail(ctx, site, "{s}: matrix must be square, got {d}x{d}", .{ label, m.rows, m.cols });
    }
    const n = m.rows;
    if (n == 0) {
        // PYNE hands `np.array([])` to numpy, which raises; the diagnostic is
        // the honest port of that failure.
        return fail(ctx, site, "{s}: empty matrix is not supported", .{label});
    }
    const grid = try floatGrid(ctx, m);
    if (!gridIsSymmetric(grid, n, 1e-12)) {
        // PYNE delegates to numpy's general eigensolver and silently keeps
        // the real parts; the engine refuses rather than invent digits.
        return fail(ctx, site, "{s}: matrix must be symmetric", .{label});
    }
    const eig = try jacobiEigen(ctx.barAlloc(), grid, n);
    if (!want_vectors) {
        const out = try Array.create(ctx.runAlloc());
        for (eig.values) |w| try out.append(.{ .float = w });
        return .{ .array = out };
    }
    const out = (try newFromCells(ctx, site, n, n, eig.vectors)) orelse return .na;
    return .{ .matrix = out };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "matrix: inventory is exactly the E6c+E6d scope" {
    try testing.expectEqual(@as(usize, 74), registered_names.len);
    for (registered_names) |name| {
        try testing.expect(std.mem.startsWith(u8, name, "matrix."));
    }
}

test "matrix: value aliases, copy is deep, equality is identity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const m = try Matrix.createSized(alloc, 2, 2, 0.0);
    const handle: Value = .{ .matrix = m };
    const alias = handle;
    m.set(0, 0, 1.0);
    try testing.expectEqual(@as(f64, 1.0), alias.matrix.get(0, 0));
    const copy = try m.copy(alloc);
    try testing.expect(Value.eql(handle, .{ .matrix = copy }));
    m.set(0, 0, 2.0);
    try testing.expectEqual(@as(f64, 1.0), copy.get(0, 0));
    try testing.expect(!Value.equals(handle, .{ .matrix = copy }));
    try testing.expect(!Value.eql(handle, .{ .matrix = copy }));
    try testing.expect(handle.truthy());
}

test "matrix: LU determinant and Gauss-Jordan inverse are known-answer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const m = try Matrix.createSized(alloc, 2, 2, 0.0);
    m.set(0, 0, 1.0);
    m.set(0, 1, 2.0);
    m.set(1, 0, 3.0);
    m.set(1, 1, 4.0);
    const grid = [_]f64{ 1, 2, 3, 4 };
    try testing.expectApproxEqAbs(@as(f64, -2.0), detGrid(try alloc.dupe(f64, &grid), 2), 1e-12);
    const inv = try invGrid(alloc, &grid, 2);
    try testing.expectApproxEqAbs(@as(f64, -2.0), inv[0], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.0), inv[1], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.5), inv[2], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -0.5), inv[3], 1e-12);
    const singular = [_]f64{ 1, 2, 2, 4 };
    try testing.expectError(error.Singular, invGrid(alloc, &singular, 2));
}

test "matrix: jacobi eigendecomposition is known-answer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // [[2, 1, 0], [1, 2, 0], [0, 0, 3]]: eigenvalues exactly 1, 3, 3.
    const grid = [_]f64{ 2, 1, 0, 1, 2, 0, 0, 0, 3 };
    const eig = try jacobiEigen(alloc, @constCast(&grid), 3);
    try testing.expectApproxEqAbs(@as(f64, 1.0), eig.values[0], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 3.0), eig.values[1], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 3.0), eig.values[2], 1e-12);
    // Columns are unit eigenvectors: A * v == lambda * v.
    for (0..3) |col| {
        var norm_sq: f64 = 0;
        for (0..3) |r| norm_sq += eig.vectors[r * 3 + col] * eig.vectors[r * 3 + col];
        try testing.expectApproxEqAbs(@as(f64, 1.0), norm_sq, 1e-12);
        for (0..3) |r| {
            var av: f64 = 0;
            for (0..3) |k| av += grid[r * 3 + k] * eig.vectors[k * 3 + col];
            try testing.expectApproxEqAbs(eig.values[col] * eig.vectors[r * 3 + col], av, 1e-12);
        }
        // Sign convention: largest-|component| of each eigenvector is positive.
        var max_i: usize = 0;
        var max_abs: f64 = 0;
        for (0..3) |r| {
            const x = @abs(eig.vectors[r * 3 + col]);
            if (x > max_abs) {
                max_abs = x;
                max_i = r;
            }
        }
        try testing.expect(eig.vectors[max_i * 3 + col] > 0);
    }
    // Symmetry gate: a non-symmetric grid is rejected by the handler, and the
    // predicate behind it agrees.
    const skew = [_]f64{ 0, 2, 0, 0.5 };
    try testing.expect(!gridIsSymmetric(@constCast(&skew), 2, 1e-12));
    try testing.expect(gridIsSymmetric(@constCast(&grid), 3, 1e-12));
}

test "matrix: pinv/rank/pow kernels are known-answer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const diag = [_]f64{ 2, 0, 0, 4 };
    const pinv = try pinvGrid(alloc, &diag, 2, 2);
    try testing.expectApproxEqAbs(@as(f64, 0.5), pinv[0], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.25), pinv[3], 1e-12);
    const deficient = [_]f64{ 1, 2, 2, 4 };
    try testing.expectEqual(@as(usize, 1), rankGrid(try alloc.dupe(f64, &deficient), 2, 2));
    const pow = try powGrid(alloc, &[_]f64{ 1, 1, 0, 1 }, 2, 3);
    try testing.expectApproxEqAbs(@as(f64, 1.0), pow[0], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 3.0), pow[1], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.0), pow[2], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.0), pow[3], 1e-12);
}
