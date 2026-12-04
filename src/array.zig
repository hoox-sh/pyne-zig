// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E6a — Pine `array.*` core (mutable arrays).
//!
//! Source of truth: PYNE 0.7.6
//! `pynescript/ast/evaluator/builtins/arrays.py`. The handlers below mirror
//! that module's soft/hard split exactly:
//!
//! - **Soft** paths (`array.size`, `get`, `set`, `push`, `pop`, `clear`,
//!   `copy`, `concat`, `slice`, `reverse`, `first`, `last`, `includes`,
//!   `indexof`, `lastindexof`, `remove`, `insert`, `sort`, `sort_indices`,
//!   `range`, `every`, `some`, `abs`, `standardize`, `variance`, `stdev`,
//!   `avg`, `sum`, `min`, `max`, `median`, `mode`) return `na` for an `na`
//!   receiver instead of raising. PYNE raises on other type errors; the
//!   engine records one diagnostic per call site and returns `na`.
//! - **Hard** paths (`array.fill`, percentile helpers, `percentrank`,
//!   binary searches) treat an `na`/non-array receiver as an error, again a
//!   diagnostic + `na` here.
//! - Indices: `get`/`set` coerce softly (`na`/NaN/import stubs → `na`,
//!   floats truncate, numeric strings parse); `remove`/`insert`/`slice`/
//!   `fill` use the hard coercion (`na` is an error, numeric strings are
//!   integer strings only). Negative indices count from the end (Pine v6).
//! - `array.new` accepts an optional size and initial value; only integral
//!   sizes are used (PYNE returns an empty array for `2.9`, a negative size,
//!   or a non-int). The seven drawing-object constructors
//!   ([`object_constructor_names`]) shipped in E6b and the sixteen typed /
//!   camelCase constructors ([`typed_constructor_names`]) are exact aliases
//!   of `array.new`, mirroring PYNE's `_builtin_array_new_empty` routing.
//! - `array.covariance` follows PYNE's dual form: the third argument is a
//!   `biased` flag when bool (default true), or the legacy trailing-window
//!   `length` when numeric. `array.join` stringifies `na` elements as empty
//!   and a non-string separator with Python `str()`. `array.shift` removes
//!   and returns the first element; `array.unshift` prepends in place.
//! - Statistics skip `na` (PYNE's `_numeric_values` also accepts bools and
//!   numeric strings for avg/sum/min/max/median/range/percentrank, but only
//!   int/float for variance/stdev/standardize). `array.mode` uses Python
//!   3.14's `statistics.mode` (`Counter.most_common(1)`: first encountered on
//!   ties, first element when all are unique).
//! - `array.copy`/`concat`/`slice` are shallow (element handles copied), so
//!   nested arrays alias their inner lists, like Python `list.copy`.
//!
//! # Ownership
//!
//! Every array object is allocated from [`eval.Context.runAlloc`] (the run
//! arena). Mutation is in place; copying a [`Value`] copies the handle, so
//! Pine assignment aliases arrays. No handler frees an array.
//!
//! # Surfaces
//!
//! Registration is shared by the interpreter and the IR (`CallDyn` dispatch
//! through [`eval.dispatch`]); there is no second implementation.

const std = @import("std");
const eval = @import("eval.zig");
const stringify = @import("stringify.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Array = value_mod.Array;
pub const CallSite = eval.CallSite;
pub const Context = eval.Context;
pub const EvalError = eval.EvalError;

/// Registry names implemented by this module (44; `array.from` is registered
/// by E1b and now constructs this mutable array type). The E6b object
/// constructors ([`object_constructor_names`]) and the typed/camelCase
/// constructors ([`typed_constructor_names`]) are thin aliases of `array.new`,
/// mirroring PYNE's `_builtin_array_new_empty`, and are registered by the same
/// adapter.
pub const registered_names = [_][]const u8{
    "array.new",
    "array.size",
    "array.push",
    "array.pop",
    "array.get",
    "array.set",
    "array.clear",
    "array.copy",
    "array.covariance",
    "array.includes",
    "array.indexof",
    "array.join",
    "array.lastindexof",
    "array.remove",
    "array.insert",
    "array.concat",
    "array.slice",
    "array.reverse",
    "array.first",
    "array.last",
    "array.fill",
    "array.sort",
    "array.sort_indices",
    "array.binary_search",
    "array.binary_search_leftmost",
    "array.binary_search_rightmost",
    "array.range",
    "array.every",
    "array.some",
    "array.abs",
    "array.standardize",
    "array.percentile_linear_interpolation",
    "array.percentile_nearest_rank",
    "array.percentrank",
    "array.variance",
    "array.stdev",
    "array.avg",
    "array.sum",
    "array.min",
    "array.max",
    "array.median",
    "array.mode",
    "array.shift",
    "array.unshift",
};

/// E6b — Pine drawing-object array constructors. PYNE routes every one of
/// these to `_builtin_array_new_empty` (a plain list); the engine does the
/// same: they are exact aliases of `array.new` until E7 gives drawing
/// handles a value type. Spelled exactly as in the 0.7.6 registry, including
/// the dotted `array.new_chart.point` (there is no `array.new_chart_point`,
/// and no camelCase aliases are registered).
pub const object_constructor_names = [_][]const u8{
    "array.new_line",
    "array.new_label",
    "array.new_box",
    "array.new_polyline",
    "array.new_linefill",
    "array.new_table",
    "array.new_chart.point",
};

/// Typed and camelCase constructors from the PYNE 0.7.6 registry. Every one
/// routes to `_builtin_array_new_empty`, so they are exact aliases of
/// `array.new` (size + initial value), not type-checked constructors.
pub const typed_constructor_names = [_][]const u8{
    "array.new_bool",
    "array.new_int",
    "array.new_float",
    "array.new_string",
    "array.new_color",
    "array.newbool",
    "array.newint",
    "array.newfloat",
    "array.newstring",
    "array.newcolor",
    "array.newlabel",
    "array.newline",
    "array.newbox",
    "array.newtable",
    "array.newpolyline",
    "array.newlinefill",
};

/// Build a fresh mutable array from `values` in the run arena. Used by
/// `array.from` (builtins.zig) and by every handler that returns a new list.
pub fn fromValues(ctx: *Context, values: []const Value) EvalError!Value {
    return .{ .array = try Array.fromSlice(ctx.runAlloc(), values) };
}

/// Empty array value.
pub fn empty(ctx: *Context) EvalError!Value {
    return .{ .array = try Array.create(ctx.runAlloc()) };
}

/// Dispatch one `array.*` call. Unknown names are a registry bug, not a Pine
/// condition: diagnose once and return `na` (never panic).
pub fn call(ctx: *Context, site: *const CallSite) EvalError!Value {
    if (std.mem.eql(u8, site.name, "array.new")) return arrayNew(ctx, site);
    inline for (object_constructor_names) |name| {
        if (std.mem.eql(u8, site.name, name)) return arrayNew(ctx, site);
    }
    inline for (typed_constructor_names) |name| {
        if (std.mem.eql(u8, site.name, name)) return arrayNew(ctx, site);
    }
    if (std.mem.eql(u8, site.name, "array.size")) return arraySize(ctx, site);
    if (std.mem.eql(u8, site.name, "array.push")) return arrayPush(ctx, site);
    if (std.mem.eql(u8, site.name, "array.pop")) return arrayPop(ctx, site);
    if (std.mem.eql(u8, site.name, "array.get")) return arrayGet(ctx, site);
    if (std.mem.eql(u8, site.name, "array.set")) return arraySet(ctx, site);
    if (std.mem.eql(u8, site.name, "array.clear")) return arrayClear(ctx, site);
    if (std.mem.eql(u8, site.name, "array.copy")) return arrayCopy(ctx, site);
    if (std.mem.eql(u8, site.name, "array.covariance")) return arrayCovariance(ctx, site);
    if (std.mem.eql(u8, site.name, "array.includes")) return arrayIncludes(ctx, site);
    if (std.mem.eql(u8, site.name, "array.join")) return arrayJoin(ctx, site);
    if (std.mem.eql(u8, site.name, "array.indexof")) return arrayIndexof(ctx, site, false);
    if (std.mem.eql(u8, site.name, "array.lastindexof")) return arrayIndexof(ctx, site, true);
    if (std.mem.eql(u8, site.name, "array.remove")) return arrayRemove(ctx, site);
    if (std.mem.eql(u8, site.name, "array.insert")) return arrayInsert(ctx, site);
    if (std.mem.eql(u8, site.name, "array.concat")) return arrayConcat(ctx, site);
    if (std.mem.eql(u8, site.name, "array.slice")) return arraySlice(ctx, site);
    if (std.mem.eql(u8, site.name, "array.reverse")) return arrayReverse(ctx, site);
    if (std.mem.eql(u8, site.name, "array.first")) return arrayEdge(ctx, site, true);
    if (std.mem.eql(u8, site.name, "array.last")) return arrayEdge(ctx, site, false);
    if (std.mem.eql(u8, site.name, "array.fill")) return arrayFill(ctx, site);
    if (std.mem.eql(u8, site.name, "array.sort")) return arraySort(ctx, site);
    if (std.mem.eql(u8, site.name, "array.sort_indices")) return arraySortIndices(ctx, site);
    if (std.mem.eql(u8, site.name, "array.binary_search")) return arrayBinarySearch(ctx, site, .any);
    if (std.mem.eql(u8, site.name, "array.binary_search_leftmost")) return arrayBinarySearch(ctx, site, .left);
    if (std.mem.eql(u8, site.name, "array.binary_search_rightmost")) return arrayBinarySearch(ctx, site, .right);
    if (std.mem.eql(u8, site.name, "array.range")) return arrayRange(ctx, site);
    if (std.mem.eql(u8, site.name, "array.every")) return arrayEverySome(ctx, site, true);
    if (std.mem.eql(u8, site.name, "array.some")) return arrayEverySome(ctx, site, false);
    if (std.mem.eql(u8, site.name, "array.abs")) return arrayAbs(ctx, site);
    if (std.mem.eql(u8, site.name, "array.standardize")) return arrayStandardize(ctx, site);
    if (std.mem.eql(u8, site.name, "array.percentile_linear_interpolation"))
        return arrayPercentile(ctx, site, .linear);
    if (std.mem.eql(u8, site.name, "array.percentile_nearest_rank"))
        return arrayPercentile(ctx, site, .nearest);
    if (std.mem.eql(u8, site.name, "array.percentrank")) return arrayPercentrank(ctx, site);
    if (std.mem.eql(u8, site.name, "array.variance")) return arrayVariance(ctx, site, .variance);
    if (std.mem.eql(u8, site.name, "array.stdev")) return arrayVariance(ctx, site, .stdev);
    if (std.mem.eql(u8, site.name, "array.avg")) return arrayAvgSum(ctx, site, .avg);
    if (std.mem.eql(u8, site.name, "array.sum")) return arrayAvgSum(ctx, site, .sum);
    if (std.mem.eql(u8, site.name, "array.min")) return arrayMinMax(ctx, site, .min);
    if (std.mem.eql(u8, site.name, "array.max")) return arrayMinMax(ctx, site, .max);
    if (std.mem.eql(u8, site.name, "array.median")) return arrayMedian(ctx, site);
    if (std.mem.eql(u8, site.name, "array.mode")) return arrayMode(ctx, site);
    if (std.mem.eql(u8, site.name, "array.shift")) return arrayShift(ctx, site);
    if (std.mem.eql(u8, site.name, "array.unshift")) return arrayUnshift(ctx, site);
    try ctx.addCallDiagnostic(site, "unknown array function `{s}`", .{site.name});
    return .na;
}

// ---------------------------------------------------------------------------
// Argument collection and coercions
// ---------------------------------------------------------------------------

const max_params = 4;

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

/// Merge positional and named arguments into a canonical positional list,
/// following PYNE's `_KWARG_ORDER` merge. Omitted slots read `na`; `present`
/// distinguishes an omitted argument from an explicit `na` (needed by
/// `array.variance(a, na)`, where `bool(None)` is false).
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

fn isArrayLike(v: Value) bool {
    return v == .array or v == .tuple;
}

fn sliceOf(v: Value) ?[]const Value {
    return switch (v) {
        .array => |a| a.itemsSlice(),
        .tuple => |t| t,
        else => null,
    };
}

/// PYNE `_coerce_optional_list`: `na`/non-array → null, tuple → a fresh list
/// copy (mutating a tuple receiver never touches the tuple, exactly like
/// PYNE's `list(value)` coercion).
fn softArray(ctx: *Context, v: Value) EvalError!?*Array {
    return switch (v) {
        .array => |a| a,
        .tuple => |t| try Array.fromSlice(ctx.runAlloc(), t),
        else => null,
    };
}

/// PYNE `_expect_list`: hard error on `na`/non-array. Returns null after
/// recording the diagnostic.
fn hardArray(ctx: *Context, site: *const CallSite, v: Value, message: []const u8) EvalError!?*Array {
    switch (v) {
        .array => |a| return a,
        .tuple => |t| return try Array.fromSlice(ctx.runAlloc(), t),
        .na => {
            try ctx.addCallDiagnostic(site, "{s} (got na)", .{message});
            return null;
        },
        else => {
            try ctx.addCallDiagnostic(site, "{s} (got {s}, expected array)", .{ message, v.typeName() });
            return null;
        },
    }
}

const Index = union(enum) {
    ok: i64,
    na,
    invalid,
};

/// PYNE `_coerce_index(soft=True)`.
fn softIndex(v: Value) Index {
    return switch (v) {
        .na => .na,
        .bool => |b| .{ .ok = @intFromBool(b) },
        .int => |i| .{ .ok = i },
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) break :blk .na;
            const t = @trunc(f);
            const min: f64 = @floatFromInt(std.math.minInt(i64));
            const max: f64 = @floatFromInt(std.math.maxInt(i64));
            if (t < min or t > max) break :blk .na;
            break :blk .{ .ok = @intFromFloat(t) };
        },
        .string => |s| blk: {
            const f = parseFloatLoose(s) orelse break :blk .na;
            if (std.math.isNan(f) or std.math.isInf(f)) break :blk .na;
            const t = @trunc(f);
            const min: f64 = @floatFromInt(std.math.minInt(i64));
            const max: f64 = @floatFromInt(std.math.maxInt(i64));
            if (t < min or t > max) break :blk .na;
            break :blk .{ .ok = @intFromFloat(t) };
        },
        // PYNE fails closed when an array/map is passed as an index.
        .array, .tuple => .invalid,
        else => .na,
    };
}

/// PYNE `_coerce_index(soft=False)`: `na` stays `na`, non-numeric is invalid.
fn hardIndex(v: Value) Index {
    return switch (v) {
        .na => .na,
        .bool => |b| .{ .ok = @intFromBool(b) },
        .int => |i| .{ .ok = i },
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) break :blk .na;
            const t = @trunc(f);
            const min: f64 = @floatFromInt(std.math.minInt(i64));
            const max: f64 = @floatFromInt(std.math.maxInt(i64));
            if (t < min or t > max) break :blk .invalid;
            break :blk .{ .ok = @intFromFloat(t) };
        },
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
            const i = std.fmt.parseInt(i64, trimmed, 10) catch break :blk .invalid;
            break :blk .{ .ok = i };
        },
        else => .invalid,
    };
}

fn resolveIndex(raw: i64, len: usize) ?usize {
    const n: i64 = @intCast(len);
    const idx = if (raw < 0) n + raw else raw;
    if (idx < 0 or idx >= n) return null;
    return @intCast(idx);
}

/// Parse a Python-ish float for `_numeric_values`' `float(item)` step.
/// Whitespace is trimmed; `inf`/`nan` are accepted. Underscores are not
/// (PYNE's `float()` accepts them; array numeric strings in the corpus do
/// not use them).
fn parseFloatLoose(s: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
    if (trimmed.len == 0) return null;
    return std.fmt.parseFloat(f64, trimmed) catch null;
}

/// PYNE `_numeric_values`: skip `na`/NaN, bool → 1/0, int/float → f64,
/// numeric strings → f64, everything else skipped.
fn numericValues(ctx: *Context, items: []const Value) EvalError![]f64 {
    var out = std.ArrayListUnmanaged(f64).empty;
    for (items) |item| {
        switch (item) {
            .na => continue,
            .int => |i| try out.append(ctx.barAlloc(), @floatFromInt(i)),
            .float => |f| {
                if (std.math.isNan(f)) continue;
                try out.append(ctx.barAlloc(), f);
            },
            .bool => |b| try out.append(ctx.barAlloc(), if (b) 1.0 else 0.0),
            .string => |s| {
                const f = parseFloatLoose(s) orelse continue;
                if (std.math.isNan(f)) continue;
                try out.append(ctx.barAlloc(), f);
            },
            else => continue,
        }
    }
    return out.toOwnedSlice(ctx.barAlloc());
}

/// PYNE variance/stdev/standardize filter: int/float only (bool excluded),
/// `na` skipped, NaN floats kept (they make the result NaN).
fn floatValues(ctx: *Context, items: []const Value) EvalError![]f64 {
    var out = std.ArrayListUnmanaged(f64).empty;
    for (items) |item| {
        switch (item) {
            .int => |i| try out.append(ctx.barAlloc(), @floatFromInt(i)),
            .float => |f| try out.append(ctx.barAlloc(), f),
            else => continue,
        }
    }
    return out.toOwnedSlice(ctx.barAlloc());
}

/// `statistics.mean` equivalent (f128 accumulation, rounded once to f64).
fn mean(nums: []const f64) f64 {
    var sum: f128 = 0;
    for (nums) |n| sum += @as(f128, n);
    return @floatCast(sum / @as(f128, @floatFromInt(nums.len)));
}

fn sortedNumbers(ctx: *Context, nums: []const f64) EvalError![]f64 {
    const copy = try ctx.barAlloc().dupe(f64, nums);
    std.mem.sort(f64, copy, {}, struct {
        fn less(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.less);
    return copy;
}

// ---------------------------------------------------------------------------
// Python ordering helpers (sort / binary search / percentrank)
// ---------------------------------------------------------------------------

const SortKey = union(enum) {
    none,
    number: f64,
    text: []const u8,
    sequence: []const Value,
    /// Non-sequence container (map): PYNE's `(str(type), str(value))`
    /// fallback orders it by type name; equality stays identity, as PYNE's
    /// `Map` defines no value `__eq__`.
    map: *value_mod.Map,
    /// Non-sequence container (matrix): same type-name fallback and identity
    /// equality as a map (PYNE's `Matrix` defines no `__eq__`).
    matrix: *value_mod.Matrix,
    /// Drawing handle (E7a): PYNE's `_sort_with_na_last` catches the
    /// dataclass `<` TypeError and orders by `(str(type), str(value))`; the
    /// port keeps the type-name half and compares fields for equality.
    drawing: *value_mod.DrawingRecord,
    /// Chart point (E7a): same type-name fallback as a drawing handle.
    point: *value_mod.ChartPoint,
    /// Footprint (E8b): same type-name fallback as a drawing handle.
    footprint: *const value_mod.Footprint,
    /// Volume row (E8b): same type-name fallback as a drawing handle.
    volume_row: *const value_mod.VolumeRow,
    /// Enum value: a Python `dict` (not orderable; type-name fallback).
    enum_value: *const value_mod.EnumObject,
    /// User type object (Phase 5b): Python class (not orderable; fallback).
    type_value: *const value_mod.TypeObject,
    /// UDT instance (Phase 5b): Python dataclass (not orderable; fallback).
    object_value: *const value_mod.UdtInstance,
};

fn sortKeyOf(v: Value) SortKey {
    return switch (v) {
        .na => .none,
        .int => |i| .{ .number = @floatFromInt(i) },
        .float => |f| .{ .number = f },
        .bool => |b| .{ .number = if (b) 1.0 else 0.0 },
        .string => |s| .{ .text = s },
        .color => |s| .{ .text = s },
        .tuple => |t| .{ .sequence = t },
        .array => |a| .{ .sequence = a.itemsSlice() },
        .map => |m| .{ .map = m },
        .matrix => |m| .{ .matrix = m },
        .line, .label, .linefill, .box, .polyline, .table => |rec| .{ .drawing = rec },
        .chart_point => |p| .{ .point = p },
        .footprint => |f| .{ .footprint = f },
        .volume_row => |r| .{ .volume_row = r },
        .enum_value => |e| .{ .enum_value = e },
        .type_object => |t| .{ .type_value = t },
        .udt_instance => |o| .{ .object_value = o },
    };
}

fn fallbackName(key: SortKey) []const u8 {
    return switch (key) {
        .none => "NoneType",
        // Python's type-name fallback: all numeric types sort before lists
        // and strings ("bool"/"float"/"int" < "list" < "str"). Using "int"
        // for the numeric group reproduces the only cross-group order that
        // can occur (numbers never fall back against each other).
        .number => "int",
        .text => "str",
        .sequence => "list",
        .map => "Map",
        .matrix => "Matrix",
        // PYNE's type-name fallback uses the dataclass class name; these
        // spellings keep the same relative order (ChartPoint < Label < Line
        // < LineFill) for mixed drawing arrays.
        .drawing => |rec| switch (rec.kind) {
            .line => "Line",
            .label => "Label",
            .linefill => "LineFill",
            .box => "Box",
            .table => "Table",
            .polyline => "Polyline",
        },
        .point => "ChartPoint",
        // PYNE's dataclass class names, appended after the drawing names.
        .footprint => "Footprint",
        .volume_row => "VolumeRow",
        // Python `type(dict)` name; an enum dict is never orderable.
        .enum_value => "dict",
        // Python class/dataclass type names; the relative order is
        // irrelevant because these never compare against another kind.
        .type_value => "type",
        .object_value => |o| o.type_name,
    };
}

fn keyLess(a: SortKey, b: SortKey) bool {
    if (a == .none) return false;
    if (b == .none) return true;
    if (a == .number and b == .number) return a.number < b.number;
    if (a == .text and b == .text) return std.mem.order(u8, a.text, b.text) == .lt;
    if (a == .sequence and b == .sequence) return sequenceLess(a.sequence, b.sequence);
    return std.mem.order(u8, fallbackName(a), fallbackName(b)) == .lt;
}

fn keyEq(a: SortKey, b: SortKey) bool {
    if (a == .none or b == .none) return a == .none and b == .none;
    if (a == .number and b == .number) return a.number == b.number;
    if (a == .text and b == .text) return std.mem.eql(u8, a.text, b.text);
    if (a == .sequence and b == .sequence) return sequenceEq(a.sequence, b.sequence);
    if (a == .map and b == .map) return a.map == b.map;
    if (a == .matrix and b == .matrix) return a.matrix == b.matrix;
    if (a == .drawing and b == .drawing) return value_mod.drawingEquals(a.drawing, b.drawing, a.drawing.kind);
    if (a == .point and b == .point) return a.point.eql(b.point.*);
    if (a == .footprint and b == .footprint) return value_mod.footprintEquals(a.footprint, b.footprint);
    if (a == .volume_row and b == .volume_row) return value_mod.volumeRowEquals(a.volume_row, b.volume_row);
    // PYNE binds an enum as a plain dict; Python `dict == dict` compares the
    // member maps (order-insensitive), which is exactly `enumEquals`.
    if (a == .enum_value and b == .enum_value) return value_mod.enumEquals(a.enum_value, b.enum_value);
    // Python classes/instances use identity equality.
    if (a == .type_value and b == .type_value) return a.type_value == b.type_value;
    if (a == .object_value and b == .object_value) return a.object_value == b.object_value;
    return false;
}

fn sequenceLess(a: []const Value, b: []const Value) bool {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ka = sortKeyOf(a[i]);
        const kb = sortKeyOf(b[i]);
        if (keyEq(ka, kb)) continue;
        return keyLess(ka, kb);
    }
    return a.len < b.len;
}

fn sequenceEq(a: []const Value, b: []const Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!keyEq(sortKeyOf(x), sortKeyOf(y))) return false;
    }
    return true;
}

fn valueLess(a: Value, b: Value) bool {
    return keyLess(sortKeyOf(a), sortKeyOf(b));
}

fn valueEq(a: Value, b: Value) bool {
    return keyEq(sortKeyOf(a), sortKeyOf(b));
}

fn pythonContains(items: []const Value, needle: Value) bool {
    for (items) |item| {
        if (value_mod.pythonEquals(item, needle)) return true;
    }
    return false;
}

fn pythonIndexOf(items: []const Value, needle: Value, from_end: bool) ?usize {
    if (from_end) {
        var i = items.len;
        while (i > 0) {
            i -= 1;
            if (value_mod.pythonEquals(items[i], needle)) return i;
        }
        return null;
    }
    for (items, 0..) |item, i| {
        if (value_mod.pythonEquals(item, needle)) return i;
    }
    return null;
}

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

const SortSpec = struct {
    reverse: bool = false,
};

/// Sort context for `array.sort_indices`: the element slice plus the order
/// spec. A named type keeps the comparator signature identical to the
/// `std.mem.sort` context argument.
const SortIndicesCtx = struct {
    items: []const Value,
    spec: SortSpec,
};

/// PYNE `_parse_sort_args` for primitive arrays (the UDT `sort_field` has no
/// effect here; a non-order second argument is treated as a field and
/// ignored, exactly like `_udt_field_key` on non-UDT values).
fn parseSortSpec(args: *const Args) SortSpec {
    var spec = SortSpec{};
    if (args.len <= 1) return spec;
    if (args.len >= 3) {
        spec.reverse = isDescending(args.get(1));
        return spec;
    }
    const second = args.get(1);
    switch (second) {
        .na => {},
        .string => |s| {
            const low = s;
            if (std.ascii.eqlIgnoreCase(low, "ascending") or std.ascii.eqlIgnoreCase(low, "asc") or
                std.ascii.eqlIgnoreCase(low, "descending") or std.ascii.eqlIgnoreCase(low, "desc"))
            {
                spec.reverse = isDescending(second);
            }
            // Otherwise it is a UDT field name; ignored for primitives.
        },
        .int => |i| {
            if (i == 1 or i == -1) spec.reverse = isDescending(second);
        },
        .float => |f| {
            if (f == 1.0 or f == -1.0) spec.reverse = isDescending(second);
        },
        else => spec.reverse = isDescending(second),
    }
    return spec;
}

fn lessThanValue(spec: SortSpec, a: Value, b: Value) bool {
    return if (spec.reverse) valueLess(b, a) else valueLess(a, b);
}

fn sortValues(ctx: *Context, items: []Value, spec: SortSpec) void {
    _ = ctx;
    std.mem.sort(Value, items, spec, struct {
        fn less(s: SortSpec, a: Value, b: Value) bool {
            return lessThanValue(s, a, b);
        }
    }.less);
}

fn lessThanIndex(items: []const Value, spec: SortSpec, a: usize, b: usize) bool {
    return if (spec.reverse) valueLess(items[b], items[a]) else valueLess(items[a], items[b]);
}

// ---------------------------------------------------------------------------
// Construction / size
// ---------------------------------------------------------------------------

fn arrayNew(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "size", "initial_value" })) orelse return .na;
    const arr = try Array.create(ctx.runAlloc());
    if (args.written == 0) return .{ .array = arr };
    const size = newSize(args.get(0)) orelse return .{ .array = arr };
    const initial: Value = if (args.written > 1) args.get(1) else .na;
    var i: usize = 0;
    while (i < size) : (i += 1) try arr.append(initial);
    return .{ .array = arr };
}

/// PYNE `_builtin_array_new_empty` size rule: bool → int; integral float →
/// int; any other value (including a fractional float or negative int) means
/// "empty array".
fn newSize(v: Value) ?usize {
    const raw: i64 = switch (v) {
        .bool => |b| @intFromBool(b),
        .int => |i| i,
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) return null;
            const t = @trunc(f);
            if (t != f) return null;
            const min: f64 = @floatFromInt(std.math.minInt(i64));
            const max: f64 = @floatFromInt(std.math.maxInt(i64));
            if (t < min or t > max) return null;
            break :blk @intFromFloat(t);
        },
        else => return null,
    };
    if (raw < 0) return null;
    return @intCast(raw);
}

fn arraySize(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    return .{ .int = @intCast(items.len) };
}

// ---------------------------------------------------------------------------
// Element access / mutation
// ---------------------------------------------------------------------------

fn arrayGet(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "index" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const raw = softIndex(args.get(1));
    switch (raw) {
        .na => return .na,
        .invalid => return fail(ctx, site, "array.get takes array and index", .{}),
        .ok => |i| {
            const idx = resolveIndex(i, items.len) orelse return .na;
            return items[idx];
        },
    }
}

fn arraySet(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "index", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 3, 3)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    const raw = softIndex(args.get(1));
    switch (raw) {
        .na => return .{ .array = arr },
        .invalid => return fail(ctx, site, "array.set takes array, index, and value", .{}),
        .ok => |i| {
            const n: i64 = @intCast(arr.len());
            if (i < 0) {
                const resolved = n + i;
                if (resolved < 0 or resolved >= n) return .{ .array = arr };
                arr.items.items[@intCast(resolved)] = args.get(2);
                return .{ .array = arr };
            }
            if (i >= n and i < 1_000_000) {
                var fill: i64 = n;
                while (fill <= i) : (fill += 1) try arr.append(.na);
            }
            if (i >= @as(i64, @intCast(arr.len()))) return .{ .array = arr };
            arr.items.items[@intCast(i)] = args.get(2);
            return .{ .array = arr };
        },
    }
}

fn arrayPush(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value" })) orelse return .na;
    if (args.written == 0) return .na;
    if (args.written == 1) {
        // PYNE returns the coerced list (or None for a non-array).
        return if (try softArray(ctx, args.get(0))) |arr| .{ .array = arr } else .na;
    }
    const arr = (try softArray(ctx, args.get(0))) orelse {
        if (args.get(0) == .na) return .na;
        return fail(ctx, site, "array.push takes array and value (got {s}, expected array)", .{args.get(0).typeName()});
    };
    try arr.append(args.get(1));
    return .{ .array = arr };
}

fn arrayPop(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    return arr.pop() orelse .na;
}

/// PYNE `_builtin_array_shift`: remove and return the first element; `na`
/// receiver or an empty array → `na` (soft).
fn arrayShift(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    if (arr.len() == 0) return .na;
    return arr.orderedRemove(0);
}

/// PYNE `_builtin_array_unshift`: prepend in place and return the array;
/// `na` receiver → `na`.
fn arrayUnshift(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    try arr.insert(0, args.get(1));
    return .{ .array = arr };
}

fn arrayClear(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    arr.clear();
    return .{ .array = arr };
}

fn arrayCopy(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    return .{ .array = try Array.fromSlice(ctx.runAlloc(), arr.itemsSlice()) };
}

/// PYNE `MIN_ARRAY_SIZE`: both statistics paths require at least two values.
const MIN_ARRAY_SIZE: usize = 2;

/// PYNE `_as_scalar` for the covariance third argument: an array contributes
/// its last element unless that element is `na` (then the array itself, whose
/// Python truthiness is "non-empty"). Tuples are not lists in PYNE, so they
/// stay as-is.
fn covarianceThird(v: Value) Value {
    if (v == .array) {
        const items = v.array.itemsSlice();
        if (items.len > 0 and !items[items.len - 1].isStrictNa()) return items[items.len - 1];
    }
    return v;
}

/// PYNE `_builtin_array_covariance`: `(id1, id2, biased=true)`, plus the
/// legacy `(series1, series2, length)` ternary form when the third argument
/// is numeric rather than bool.
fn arrayCovariance(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id1", "id2", "biased" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 3)) return .na;
    const series1 = (try softArray(ctx, args.get(0))) orelse return .na;
    const series2 = (try softArray(ctx, args.get(1))) orelse return .na;

    var biased = true;
    var length: ?usize = null;
    if (args.written > 2) {
        const third = covarianceThird(args.get(2));
        switch (third) {
            .bool => |b| biased = b,
            .int => |i| {
                if (i < @as(i64, @intCast(MIN_ARRAY_SIZE))) return .na;
                length = @intCast(i);
            },
            .float => |f| {
                if (std.math.isNan(f)) return .na;
                if (!std.math.isFinite(f)) {
                    return fail(ctx, site, "array.covariance length is not finite", .{});
                }
                const t = @trunc(f);
                if (t < @as(f64, @floatFromInt(MIN_ARRAY_SIZE)) or
                    t > @as(f64, @floatFromInt(std.math.maxInt(i64))))
                {
                    return .na;
                }
                length = @intCast(@as(i64, @intFromFloat(t)));
            },
            else => biased = third.pythonTruthy(),
        }
    }

    var nums1 = try numericValues(ctx, series1.itemsSlice());
    var nums2 = try numericValues(ctx, series2.itemsSlice());
    if (length) |want| {
        if (nums1.len < want or nums2.len < want) return .na;
        nums1 = nums1[nums1.len - want ..];
        nums2 = nums2[nums2.len - want ..];
    }
    const n = @min(nums1.len, nums2.len);
    if (n < MIN_ARRAY_SIZE) return .na;

    const a = nums1[0..n];
    const b = nums2[0..n];
    const mean1 = mean(a);
    const mean2 = mean(b);
    var numerator: f64 = 0;
    for (a, b) |x, y| numerator += (x - mean1) * (y - mean2);
    const denom: f64 = if (biased)
        @floatFromInt(n)
    else
        @floatFromInt(n - 1);
    if (denom <= 0) return .na;
    return .{ .float = numerator / denom };
}

/// PYNE `_builtin_array_join`: `na` id → `na`; missing/`na` separator → `""`;
/// a non-string separator is `str()`-coerced; `na` elements join as empty.
fn arrayJoin(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "separator" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 2)) return .na;
    const sequence = (try softArray(ctx, args.get(0))) orelse return .na;

    var separator: []const u8 = "";
    if (args.written > 1) {
        const raw = args.get(1);
        if (!raw.isStrictNa()) separator = try stringify.pythonStr(ctx.runAlloc(), raw, "None");
    }

    var buf = std.ArrayListUnmanaged(u8).empty;
    for (sequence.itemsSlice(), 0..) |item, i| {
        if (i != 0) try buf.appendSlice(ctx.runAlloc(), separator);
        if (item.isStrictNa()) continue;
        try stringify.appendPythonStr(&buf, ctx.runAlloc(), item, "None");
    }
    return .{ .string = try buf.toOwnedSlice(ctx.runAlloc()) };
}

fn arrayIncludes(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    return .{ .bool = pythonContains(items, args.get(1)) };
}

fn arrayIndexof(ctx: *Context, site: *const CallSite, from_end: bool) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const found = pythonIndexOf(items, args.get(1), from_end);
    return .{ .int = if (found) |i| @intCast(i) else -1 };
}

fn arrayRemove(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "index" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    const raw = hardIndex(args.get(1));
    const i = switch (raw) {
        .na, .invalid => return fail(ctx, site, "array.remove takes array and valid index", .{}),
        .ok => |x| x,
    };
    const idx = resolveIndex(i, arr.len()) orelse
        return fail(ctx, site, "array.remove takes array and valid index", .{});
    return arr.orderedRemove(idx);
}

fn arrayInsert(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "index", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 3, 3)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    const raw = hardIndex(args.get(1));
    const i = switch (raw) {
        .na => return fail(ctx, site, "array.insert index must be int (got na)", .{}),
        .invalid => return fail(ctx, site, "array.insert index must be int", .{}),
        .ok => |x| x,
    };
    const n: i64 = @intCast(arr.len());
    var idx = i;
    if (idx < 0) {
        idx = n + idx;
        if (idx < 0) {
            return fail(ctx, site, "array.insert index out of bounds: {d} (size={d})", .{ idx, n });
        }
    }
    // Python list.insert clamps an index past the end to the end.
    const at: usize = @intCast(@min(idx, n));
    try arr.insert(at, args.get(2));
    return .{ .array = arr };
}

fn arrayConcat(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id1", "id2" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const left = (try softArray(ctx, args.get(0))) orelse return .na;
    const right = (try softArray(ctx, args.get(1))) orelse return .na;
    const out = try Array.create(ctx.runAlloc());
    try out.appendSlice(left.itemsSlice());
    try out.appendSlice(right.itemsSlice());
    return .{ .array = out };
}

fn arraySlice(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "index_from", "index_to" })) orelse return .na;
    if (!try arity(ctx, site, &args, 3, 3)) return .na;
    const items = sliceOf(args.get(0)) orelse return empty(ctx);
    const start_raw = hardIndex(args.get(1));
    const end_raw = hardIndex(args.get(2));
    if (start_raw == .na or end_raw == .na) return empty(ctx);
    if (start_raw == .invalid or end_raw == .invalid) {
        return fail(ctx, site, "array.slice takes array, start, end", .{});
    }
    var start = start_raw.ok;
    const end = end_raw.ok;
    if (start < 0) start = 0;
    if (end < start) return empty(ctx);
    const from: usize = @intCast(@min(start, @as(i64, @intCast(items.len))));
    const to: usize = @intCast(@min(@max(end, 0), @as(i64, @intCast(items.len))));
    if (to < from) return empty(ctx);
    return .{ .array = try Array.fromSlice(ctx.runAlloc(), items[from..to]) };
}

fn arrayReverse(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    arr.reverse();
    return .{ .array = arr };
}

fn arrayEdge(ctx: *Context, site: *const CallSite, first: bool) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    if (items.len == 0) {
        return fail(ctx, site, "{s} takes non-empty array", .{site.name});
    }
    return if (first) items[0] else items[items.len - 1];
}

fn arrayFill(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value", "index_from", "index_to" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 4)) return .na;
    const arr = (try hardArray(ctx, site, args.get(0), "array.fill takes array and fill value")) orelse return .na;
    const n = arr.len();
    var start: i64 = 0;
    var end: i64 = @intCast(n);
    if (args.written > 2) {
        switch (hardIndex(args.get(2))) {
            .na => start = 0,
            .invalid => return fail(ctx, site, "array.fill index_from must be int", .{}),
            .ok => |i| start = i,
        }
    }
    if (args.written > 3) {
        switch (hardIndex(args.get(3))) {
            .na => end = @intCast(n),
            .invalid => return fail(ctx, site, "array.fill index_to must be int", .{}),
            .ok => |i| end = i,
        }
    }
    start = @max(start, 0);
    end = @min(end, @as(i64, @intCast(n)));
    if (end >= start) {
        var i: usize = @intCast(start);
        const last: usize = @intCast(end);
        while (i < last) : (i += 1) arr.items.items[i] = args.get(1);
    }
    return .{ .array = arr };
}

// ---------------------------------------------------------------------------
// Sorting / search
// ---------------------------------------------------------------------------

fn arraySort(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "order", "sort_field" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 3)) return .na;
    const arr = (try softArray(ctx, args.get(0))) orelse return .na;
    const spec = parseSortSpec(&args);
    var non_na = std.ArrayListUnmanaged(Value).empty;
    var na_items = std.ArrayListUnmanaged(Value).empty;
    for (arr.itemsSlice()) |item| {
        if (item.isStrictNa()) {
            try na_items.append(ctx.barAlloc(), item);
        } else {
            try non_na.append(ctx.barAlloc(), item);
        }
    }
    sortValues(ctx, non_na.items, spec);
    try non_na.appendSlice(ctx.barAlloc(), na_items.items);
    @memcpy(arr.items.items, non_na.items);
    return .{ .array = arr };
}

fn arraySortIndices(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "order", "sort_field" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 3)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const spec = parseSortSpec(&args);
    var non_na = std.ArrayListUnmanaged(usize).empty;
    var na_idx = std.ArrayListUnmanaged(usize).empty;
    for (items, 0..) |item, i| {
        if (item.isStrictNa()) {
            try na_idx.append(ctx.barAlloc(), i);
        } else {
            try non_na.append(ctx.barAlloc(), i);
        }
    }
    std.mem.sort(usize, non_na.items, SortIndicesCtx{ .items = items, .spec = spec }, struct {
        fn less(ctx2: SortIndicesCtx, a: usize, b: usize) bool {
            return lessThanIndex(ctx2.items, ctx2.spec, a, b);
        }
    }.less);
    const out = try Array.create(ctx.runAlloc());
    for (non_na.items) |i| try out.append(.{ .int = @intCast(i) });
    for (na_idx.items) |i| try out.append(.{ .int = @intCast(i) });
    return .{ .array = out };
}

const SearchSide = enum { any, left, right };

fn arrayBinarySearch(ctx: *Context, site: *const CallSite, side: SearchSide) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value", "sort_field" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 3)) return .na;
    const items = sliceOf(args.get(0)) orelse {
        return fail(ctx, site, "{s} takes array and value", .{site.name});
    };
    const target = args.get(1);

    // PYNE's primitive + na fallback: if the target is na or the array
    // contains na, leftmost/rightmost use a linear Python `list.index`.
    if (side != .any) {
        var has_na = target.isStrictNa();
        if (!has_na) {
            for (items) |item| {
                if (item.isStrictNa()) {
                    has_na = true;
                    break;
                }
            }
        }
        if (has_na) {
            const found = pythonIndexOf(items, target, side == .right);
            return .{ .int = if (found) |i| @intCast(i) else -1 };
        }
    }

    const n = items.len;
    if (side == .left) {
        var left: usize = 0;
        var right: usize = n;
        while (left < right) {
            const mid = left + (right - left) / 2;
            if (valueLess(items[mid], target)) {
                left = mid + 1;
            } else {
                right = mid;
            }
        }
        if (left < n and valueEq(items[left], target)) return .{ .int = @intCast(left) };
        return .{ .int = -1 };
    }
    if (side == .right) {
        var left: usize = 0;
        var right: usize = n;
        while (left < right) {
            const mid = left + (right - left) / 2;
            if (valueLess(target, items[mid])) {
                right = mid;
            } else {
                left = mid + 1;
            }
        }
        if (left > 0 and valueEq(items[left - 1], target)) return .{ .int = @intCast(left - 1) };
        return .{ .int = -1 };
    }
    if (n == 0) return .{ .int = -1 };
    var lo: usize = 0;
    var hi: usize = n - 1;
    while (lo <= hi) {
        const mid = lo + (hi - lo) / 2;
        if (valueEq(items[mid], target)) return .{ .int = @intCast(mid) };
        if (valueLess(items[mid], target)) {
            lo = mid + 1;
        } else {
            if (mid == 0) break;
            hi = mid - 1;
        }
    }
    return .{ .int = -1 };
}

// ---------------------------------------------------------------------------
// Predicates / statistics
// ---------------------------------------------------------------------------

fn arrayRange(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const nums = try numericValues(ctx, items);
    if (nums.len == 0) return .na;
    var lo = nums[0];
    var hi = nums[0];
    for (nums[1..]) |n| {
        lo = @min(lo, n);
        hi = @max(hi, n);
    }
    return .{ .float = hi - lo };
}

fn arrayEverySome(ctx: *Context, site: *const CallSite, every: bool) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "predicate" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 2)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    if (args.written == 1) {
        for (items) |item| {
            if (every) {
                if (!item.pythonTruthy()) return .{ .bool = false };
            } else if (item.pythonTruthy()) {
                return .{ .bool = true };
            }
        }
        return .{ .bool = every };
    }
    // No function values exist yet. PYNE's `every` falls back to truthiness
    // for a non-callable predicate; `some` is a hard error.
    if (!every) {
        return fail(ctx, site, "array.some takes array and predicate", .{});
    }
    for (items) |item| {
        if (!item.pythonTruthy()) return .{ .bool = false };
    }
    return .{ .bool = true };
}

fn arrayAbs(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const out = try Array.create(ctx.runAlloc());
    for (items) |item| {
        switch (item) {
            .na => try out.append(.na),
            .int => |i| {
                if (i == std.math.minInt(i64)) {
                    return fail(ctx, site, "array.abs integer overflow", .{});
                }
                try out.append(.{ .int = if (i < 0) -i else i });
            },
            .float => |f| {
                if (std.math.isNan(f)) {
                    try out.append(.na);
                } else {
                    try out.append(.{ .float = @abs(f) });
                }
            },
            // Python `abs(bool)` is the int 0/1.
            .bool => |b| try out.append(.{ .int = @intFromBool(b) }),
            else => return fail(ctx, site, "array.abs requires numeric elements (got {s})", .{item.typeName()}),
        }
    }
    return .{ .array = out };
}

fn arrayStandardize(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;

    var nums = std.ArrayListUnmanaged(f64).empty;
    for (items) |item| {
        switch (item) {
            .int => |i| try nums.append(ctx.barAlloc(), @floatFromInt(i)),
            .float => |f| {
                if (!std.math.isNan(f)) try nums.append(ctx.barAlloc(), f);
            },
            else => {},
        }
    }
    if (nums.items.len < 2) return .na;
    const m = mean(nums.items);
    var ss: f64 = 0;
    for (nums.items) |x| {
        const d = x - m;
        ss += d * d;
    }
    const stdev = @sqrt(ss / @as(f64, @floatFromInt(nums.items.len - 1)));
    if (stdev == 0) return .na;

    const out = try Array.create(ctx.runAlloc());
    for (items) |item| {
        switch (item) {
            .na => try out.append(.na),
            .int => |i| try out.append(.{ .float = (@as(f64, @floatFromInt(i)) - m) / stdev }),
            .float => |f| {
                if (std.math.isNan(f)) {
                    try out.append(.na);
                } else {
                    try out.append(.{ .float = (f - m) / stdev });
                }
            },
            else => try out.append(.na),
        }
    }
    return .{ .array = out };
}

const PercentileKind = enum { linear, nearest };

fn percentileArg(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        else => null,
    };
}

fn arrayPercentile(ctx: *Context, site: *const CallSite, kind: PercentileKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "percentile" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const items = sliceOf(args.get(0)) orelse {
        return fail(ctx, site, "{s} takes array and percentile", .{site.name});
    };
    const percentile = percentileArg(args.get(1)) orelse
        return fail(ctx, site, "Percentile must be between 0 and 100", .{});
    if (!(percentile >= 0 and percentile <= 100) or std.math.isNan(percentile)) {
        return fail(ctx, site, "Percentile must be between 0 and 100", .{});
    }
    if (items.len == 0) {
        return fail(ctx, site, "{s} requires non-empty array", .{site.name});
    }

    var values = std.ArrayListUnmanaged(Value).empty;
    for (items) |item| {
        if (item.isStrictNa()) continue;
        try values.append(ctx.barAlloc(), item);
    }
    if (values.items.len == 0) return .na;
    sortValues(ctx, values.items, .{});

    if (kind == .nearest) {
        const n: f64 = @floatFromInt(values.items.len);
        var rank: i64 = @intFromFloat(@trunc((percentile / 100.0) * n + 0.5));
        rank = @max(rank, 1);
        const idx: usize = @intCast(rank - 1);
        if (idx >= values.items.len) return values.items[values.items.len - 1];
        return values.items[idx];
    }

    const n = values.items.len;
    const h = (percentile / 100.0) * @as(f64, @floatFromInt(n - 1));
    const floor = @floor(h);
    const h_floor: i64 = @intFromFloat(floor);
    const h_frac = h - floor;
    if (h_floor >= @as(i64, @intCast(n - 1))) {
        const last = try valueAsFloat(ctx, site, values.items[n - 1]);
        // A non-numeric element diagnoses above; PYNE's TypeError surfaces as
        // `na` after the evaluator records the error, never as a NaN float.
        return if (std.math.isNan(last)) .na else .{ .float = last };
    }
    if (h_floor < 0) {
        const first = try valueAsFloat(ctx, site, values.items[0]);
        return if (std.math.isNan(first)) .na else .{ .float = first };
    }
    const lo = try valueAsFloat(ctx, site, values.items[@intCast(h_floor)]);
    const hi = try valueAsFloat(ctx, site, values.items[@intCast(h_floor + 1)]);
    if (std.math.isNan(lo) or std.math.isNan(hi)) return .na;
    return .{ .float = lo * (1.0 - h_frac) + hi * h_frac };
}

fn valueAsFloat(ctx: *Context, site: *const CallSite, v: Value) EvalError!f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        .string => |s| parseFloatLoose(s) orelse {
            try ctx.addCallDiagnostic(site, "array percentile requires numeric elements", .{});
            return std.math.nan(f64);
        },
        else => {
            try ctx.addCallDiagnostic(site, "array percentile requires numeric elements", .{});
            return std.math.nan(f64);
        },
    };
}

fn arrayPercentrank(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "value" })) orelse return .na;
    if (!try arity(ctx, site, &args, 2, 2)) return .na;
    const arr = (try hardArray(ctx, site, args.get(0), "array.percentrank takes array and value")) orelse return .na;
    if (arr.len() == 0) {
        return fail(ctx, site, "array.percentrank requires non-empty array", .{});
    }
    const target = args.get(1);
    if (target.isStrictNa()) return .na;

    var count: usize = 0;
    var n: usize = 0;
    for (arr.itemsSlice()) |item| {
        if (item.isStrictNa()) continue;
        n += 1;
        if (compareLe(item, target)) |le| {
            if (le) count += 1;
        } else {
            return .na;
        }
    }
    if (n == 0) return .na;
    if (n == 1) return .{ .float = 0.0 };
    const c: f64 = @floatFromInt(count);
    const total: f64 = @floatFromInt(n - 1);
    return .{ .float = ((c - 1.0) / total) * 100.0 };
}

fn compareLe(a: Value, b: Value) ?bool {
    const ka = sortKeyOf(a);
    const kb = sortKeyOf(b);
    if (ka == .number and kb == .number) return ka.number <= kb.number;
    if (ka == .text and kb == .text) return std.mem.order(u8, ka.text, kb.text) != .gt;
    if (ka == .sequence and kb == .sequence) return !sequenceLess(kb.sequence, ka.sequence);
    return null;
}

const StatKind = enum { variance, stdev };

fn arrayVariance(ctx: *Context, site: *const CallSite, kind: StatKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "biased" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 2)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const biased = if (args.written < 2) true else args.get(1).pythonTruthy();
    const nums = try floatValues(ctx, items);
    if (nums.len < 2) return .na;
    const m = mean(nums);
    var ss: f64 = 0;
    for (nums) |x| {
        const d = x - m;
        ss += d * d;
    }
    const denom: f64 = if (biased) @floatFromInt(nums.len) else @floatFromInt(nums.len - 1);
    const variance = ss / denom;
    return .{ .float = if (kind == .stdev) @sqrt(variance) else variance };
}

const AvgSumKind = enum { avg, sum };

fn arrayAvgSum(ctx: *Context, site: *const CallSite, kind: AvgSumKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const nums = try numericValues(ctx, items);
    if (nums.len == 0) return .na;
    if (kind == .avg) return .{ .float = mean(nums) };
    var sum: f64 = 0;
    for (nums) |n| sum += n;
    return .{ .float = sum };
}

const MinMaxKind = enum { min, max };

fn arrayMinMax(ctx: *Context, site: *const CallSite, kind: MinMaxKind) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "id", "nth" })) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 2)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const nums = try numericValues(ctx, items);
    if (nums.len == 0) return .na;
    if (args.written == 1) {
        var best = nums[0];
        for (nums[1..]) |n| {
            best = if (kind == .min) @min(best, n) else @max(best, n);
        }
        return .{ .float = best };
    }
    const nth_raw = args.get(1);
    const nth: i64 = switch (nth_raw) {
        .bool => return fail(ctx, site, "array.{s} nth must be int", .{if (kind == .min) "min" else "max"}),
        .int => |i| i,
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) {
                return fail(ctx, site, "array.{s} nth must be int", .{if (kind == .min) "min" else "max"});
            }
            const t = @trunc(f);
            if (t != f) {
                return fail(ctx, site, "array.{s} nth must be int", .{if (kind == .min) "min" else "max"});
            }
            break :blk @intFromFloat(t);
        },
        else => return fail(ctx, site, "array.{s} nth must be int", .{if (kind == .min) "min" else "max"}),
    };
    if (nth < 0) return .na;
    const sorted = try sortedNumbers(ctx, nums);
    if (kind == .max) std.mem.reverse(f64, sorted);
    const idx: usize = @intCast(nth);
    if (idx >= sorted.len) return .na;
    return .{ .float = sorted[idx] };
}

fn arrayMedian(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    const nums = try numericValues(ctx, items);
    if (nums.len == 0) return .na;
    const sorted = try sortedNumbers(ctx, nums);
    const n = sorted.len;
    if (n % 2 == 1) return .{ .float = sorted[n / 2] };
    return .{ .float = (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0 };
}

fn arrayMode(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"id"})) orelse return .na;
    if (!try arity(ctx, site, &args, 1, 1)) return .na;
    const items = sliceOf(args.get(0)) orelse return .na;
    if (items.len == 0) return .na;
    // Python 3.14 `statistics.mode` = `Counter.most_common(1)`: ties go to
    // the first encountered value; all-unique returns the first element.
    var best_idx: usize = 0;
    var best_count: usize = 0;
    for (items, 0..) |item, i| {
        var count: usize = 0;
        for (items) |other| {
            if (value_mod.pythonEquals(item, other)) count += 1;
        }
        if (count > best_count) {
            best_count = count;
            best_idx = i;
        }
    }
    return items[best_idx];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn makeTestArray(alloc: std.mem.Allocator, values: []const Value) !*Array {
    return Array.fromSlice(alloc, values);
}

test "array: mutable handle aliases, copy is shallow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const inner = try makeTestArray(alloc, &.{.{ .int = 1 }});
    const arr = try makeTestArray(alloc, &.{.{ .array = inner }});
    const handle: Value = .{ .array = arr };
    const alias = handle;
    try arr.append(.{ .int = 2 });
    try testing.expectEqual(@as(usize, 2), alias.array.len());
    const shallow = try Array.fromSlice(alloc, arr.itemsSlice());
    try inner.append(.{ .int = 9 });
    try testing.expectEqual(@as(usize, 2), shallow.itemsSlice()[0].array.len());
}

test "array: pythonEquals matches list membership rules" {
    try testing.expect(value_mod.pythonEquals(.na, .na));
    try testing.expect(!value_mod.pythonEquals(.na, .{ .int = 1 }));
    try testing.expect(value_mod.pythonEquals(.{ .int = 1 }, .{ .float = 1.0 }));
    try testing.expect(value_mod.pythonEquals(.{ .bool = true }, .{ .int = 1 }));
    try testing.expect(!value_mod.pythonEquals(.{ .float = std.math.nan(f64) }, .{ .float = std.math.nan(f64) }));
    try testing.expect(value_mod.pythonEquals(.{ .string = "a" }, .{ .color = "a" }));
}

test "array: inventory is exactly the E6a scope" {
    try testing.expectEqual(@as(usize, 44), registered_names.len);
    for (registered_names) |name| {
        try testing.expect(std.mem.startsWith(u8, name, "array."));
        try testing.expect(!std.mem.eql(u8, name, "array.from"));
    }
}
