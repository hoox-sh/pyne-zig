// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Phase 5b — IR language constructs and legacy/bare lowering parity.
//!
//! The IR executes the same AST through the shared evaluator kernel; the IR
//! trace wraps every builtin call as `CallDyn` and dispatches through
//! `eval.dispatch`. This battery proves the two observable surfaces stay
//! equal for the constructs that used to be E0 diagnostics:
//!
//! - `export type` declarations: field validation, construction (`P(...)` /
//!   `P.new(...)`), field read/write, `<type T>` rendering and the run's
//!   `EvalOutput.exports` records.
//! - `for … in …`: array `[index, value]`, map `[key, value]`, single-name
//!   arrays, `break`/`continue`, entry snapshots and the non-iterable error.
//! - the 97 bare legacy names from pyne-rust `ir_legacy_40a.rs`, plus the
//!   handler-identity property for all 190 `aliases.table` rows.
//! - a differential sweep of `tests/golden/eval/{builtins,scalar}.tsv`
//!   through both surfaces (values, diagnostics and spans, plots, exports).
//!
//! Every value/error assertion runs through **both** `eval.evalBarsWithOptions`
//! and `ir.run`; a surface divergence is a test failure, never a skip.

const std = @import("std");
const pyne = @import("pyne");

const ast = pyne.ast;
const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

const pinned_options = eval.Options{
    .timenow = 1_700_000_000,
    .random_seed = 0x5EED_5EED_5EED_5EED,
};

const one_bar = [_]eval.Bar{.{
    .open = 1.0,
    .high = 2.0,
    .low = 0.5,
    .close = 1.5,
    .volume = 10.0,
    .time = 1_700_000_000,
    .bar_index = 0,
}};

/// Eight bars shared with the pyne-rust legacy battery: close =
/// [10, 20, 30, 40, 35, 15, 25, 30], high = close + 1.5, low = close - 1.5,
/// open = close, volume = 1000.
const eight_bars = blk: {
    const closes = [8]f64{ 10.0, 20.0, 30.0, 40.0, 35.0, 15.0, 25.0, 30.0 };
    var bars: [8]eval.Bar = undefined;
    for (closes, 0..) |close, i| {
        bars[i] = .{
            .open = close,
            .high = close + 1.5,
            .low = close - 1.5,
            .close = close,
            .volume = 1000.0,
            .time = @as(i64, @intCast(i + 1)) * 1000,
            .bar_index = @as(i64, @intCast(i)),
        };
    }
    break :blk bars;
};

fn makeRegistry(alloc: std.mem.Allocator) !eval.BuiltinRegistry {
    var registry = eval.BuiltinRegistry.init();
    errdefer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);
    return registry;
}

const Pair = struct {
    interp: eval.Result,
    traced: ir.Result,

    fn deinit(self: *Pair) void {
        self.interp.deinit();
        self.traced.deinit();
    }
};

fn runBoth(
    alloc: std.mem.Allocator,
    script: *const ast.Script,
    bars: []const eval.Bar,
    registry: *const eval.BuiltinRegistry,
) !Pair {
    var interp = try eval.evalBarsWithOptions(alloc, script, bars, registry, pinned_options);
    errdefer interp.deinit();
    const traced = try ir.run(alloc, script, bars, registry, pinned_options);
    return .{ .interp = interp, .traced = traced };
}

fn renderValue(alloc: std.mem.Allocator, value: Value) ![]const u8 {
    return pyne.stringify.pythonStr(alloc, value, "na");
}

fn reportMismatch(comptime what: []const u8, label: []const u8, a: []const u8, b: []const u8) void {
    std.debug.print("[{s}] {s}: interp=`{s}` ir=`{s}`\n", .{ label, what, a, b });
}

/// Compare the observable run shape shared by both surfaces: per-bar values,
/// diagnostics (message + span), plots (name + values) and exports.
fn compareOutputs(
    alloc: std.mem.Allocator,
    interp: *const eval.EvalOutput,
    traced: *const eval.EvalOutput,
    label: []const u8,
) !void {
    if (interp.values.len != traced.values.len) {
        std.debug.print("[{s}] bar count: interp={d} ir={d}\n", .{ label, interp.values.len, traced.values.len });
        return error.SurfaceBarCount;
    }
    for (interp.values, traced.values, 0..) |a, b, i| {
        const at = try renderValue(alloc, a);
        defer alloc.free(at);
        const bt = try renderValue(alloc, b);
        defer alloc.free(bt);
        if (!std.mem.eql(u8, at, bt)) {
            std.debug.print("[{s}] value bar {d}: interp=`{s}` ir=`{s}`\n", .{ label, i, at, bt });
            return error.SurfaceValueMismatch;
        }
    }

    if (interp.diagnostics.len != traced.diagnostics.len) {
        std.debug.print("[{s}] diagnostics: interp={d} ir={d}\n", .{ label, interp.diagnostics.len, traced.diagnostics.len });
        return error.SurfaceDiagnosticCount;
    }
    for (interp.diagnostics, traced.diagnostics, 0..) |a, b, i| {
        if (!std.mem.eql(u8, a.message, b.message)) {
            reportMismatch("diagnostic message", label, a.message, b.message);
            return error.SurfaceDiagnosticMismatch;
        }
        if (!std.meta.eql(a.span, b.span)) {
            std.debug.print("[{s}] diagnostic {d} span: interp={any} ir={any}\n", .{ label, i, a.span, b.span });
            return error.SurfaceSpanMismatch;
        }
    }

    if (interp.plots.len != traced.plots.len) {
        std.debug.print("[{s}] plots: interp={d} ir={d}\n", .{ label, interp.plots.len, traced.plots.len });
        return error.SurfacePlotCount;
    }
    for (interp.plots, traced.plots) |a, b| {
        if (!std.mem.eql(u8, a.name, b.name) or a.values.len != b.values.len) {
            std.debug.print("[{s}] plot shape mismatch\n", .{label});
            return error.SurfacePlotShape;
        }
        for (a.values, b.values, 0..) |av, bv, i| {
            const at = try renderValue(alloc, av);
            defer alloc.free(at);
            const bt = try renderValue(alloc, bv);
            defer alloc.free(bt);
            if (!std.mem.eql(u8, at, bt)) {
                std.debug.print("[{s}] plot `{s}` bar {d}: interp=`{s}` ir=`{s}`\n", .{ label, a.name, i, at, bt });
                return error.SurfacePlotValue;
            }
        }
    }

    if (interp.exports.len != traced.exports.len) {
        std.debug.print("[{s}] exports: interp={d} ir={d}\n", .{ label, interp.exports.len, traced.exports.len });
        return error.SurfaceExportCount;
    }
    for (interp.exports, traced.exports) |a, b| {
        if (!std.mem.eql(u8, a.name, b.name) or a.kind != b.kind) {
            std.debug.print("[{s}] export mismatch: interp=({s},{s}) ir=({s},{s})\n", .{
                label, a.name, @tagName(a.kind), b.name, @tagName(b.kind),
            });
            return error.SurfaceExportMismatch;
        }
    }
}

/// Parse, run both surfaces, compare, and return the shared last value text.
/// The parse arena lives for the whole call.
fn runSource(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    bars: []const eval.Bar,
    source: []const u8,
    expected: []const u8,
    expect_diagnostics: bool,
) !void {
    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    if (parsed.diagnostics.len != 0) {
        std.debug.print("parse diagnostics for `{s}`:\n", .{source});
        for (parsed.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
        return error.ConstructParse;
    }

    var pair = try runBoth(alloc, parsed.script, bars, registry);
    defer pair.deinit();
    try compareOutputs(alloc, &pair.interp.output, &pair.traced.eval.output, source);

    for ([_]*const eval.EvalOutput{ &pair.interp.output, &pair.traced.eval.output }) |output| {
        const has_diag = output.diagnostics.len != 0;
        if (has_diag != expect_diagnostics) {
            std.debug.print("`{s}`: expected diagnostics={}, got {d}\n", .{ source, expect_diagnostics, output.diagnostics.len });
            for (output.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
            return error.ConstructDiagnosticMismatch;
        }
        if (output.values.len != 1) return error.ConstructBarCount;
        const text = try renderValue(alloc, output.values[0]);
        defer alloc.free(text);
        if (!std.mem.eql(u8, text, expected)) {
            std.debug.print("`{s}`: expected `{s}`, got `{s}`\n", .{ source, expected, text });
            return error.ConstructValueMismatch;
        }
    }
}

fn expectDiagnosticText(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    bars: []const eval.Bar,
    source: []const u8,
    needle: []const u8,
) !void {
    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    if (parsed.diagnostics.len != 0) {
        std.debug.print("parse diagnostics for `{s}`:\n", .{source});
        for (parsed.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
        return error.ConstructParse;
    }

    var pair = try runBoth(alloc, parsed.script, bars, registry);
    defer pair.deinit();
    try compareOutputs(alloc, &pair.interp.output, &pair.traced.eval.output, source);

    for ([_]*const eval.EvalOutput{ &pair.interp.output, &pair.traced.eval.output }) |output| {
        if (output.diagnostics.len == 0) {
            std.debug.print("`{s}`: expected a diagnostic containing `{s}`\n", .{ source, needle });
            return error.ConstructMissingDiagnostic;
        }
        var found = false;
        for (output.diagnostics) |diag| {
            if (std.mem.indexOf(u8, diag.message, needle) != null) found = true;
        }
        if (!found) {
            std.debug.print("`{s}`: no diagnostic contains `{s}`; got:\n", .{ source, needle });
            for (output.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
            return error.ConstructWrongDiagnostic;
        }
    }
}

// ---------------------------------------------------------------------------
// export type
// ---------------------------------------------------------------------------

const TypeCase = struct {
    id: []const u8,
    source: []const u8,
    expected: []const u8,
};

const type_cases = [_]TypeCase{
    .{
        .id = "construct_and_read",
        .source = "export type Point\n    float x\n    float y\np = Point.new(2, 3)\np.x * 10 + p.y\n",
        .expected = "23",
    },
    .{
        .id = "declaration_value",
        .source = "export type T\n    float x\n",
        .expected = "<type T>",
    },
    .{
        .id = "default_value",
        .source = "type P\n    float x = 1.5\nP.new().x\n",
        .expected = "1.5",
    },
    .{
        .id = "bare_call_constructs",
        .source = "type P\n    float x\nP(7).x\n",
        .expected = "7",
    },
    .{
        .id = "named_arguments",
        .source = "type P\n    float x\n    float y\nP.new(y=2, x=1).x * 10 + P.new(y=2, x=1).y\n",
        .expected = "12",
    },
    .{
        .id = "field_reassign",
        .source = "type P\n    float x\np = P.new(1)\np.x := 5\np.x\n",
        .expected = "5",
    },
    .{
        .id = "field_assign",
        .source = "type P\n    float x\np = P.new(1)\np.x = 6\np.x\n",
        .expected = "6",
    },
    .{
        .id = "field_augassign",
        .source = "type P\n    float x\np = P.new(1)\np.x += 4\np.x\n",
        .expected = "5",
    },
    .{
        .id = "instance_display",
        .source = "type P\n    float x\np = P.new(1)\nstring(p)\n",
        .expected = "P(x=1)",
    },
    .{
        .id = "field_default_na",
        .source = "type P\n    float x = na\nstring(P.new().x)\n",
        .expected = "na",
    },
    .{
        .id = "field_default_math_constant",
        .source = "type P\n    float x = math.pi\nP.new().x\n",
        .expected = "3.141592653589793",
    },
};

test "Phase 5b: export type constructs match on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    for (type_cases) |case| {
        runSource(alloc, &registry, &one_bar, case.source, case.expected, false) catch |err| {
            std.debug.print("[{s}] failed\n", .{case.id});
            return err;
        };
    }
    try testing.expectEqual(@as(usize, 11), type_cases.len);
}

test "Phase 5b: export type records exactly one type export per declaration" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source = "export type Point\n    float x\n    float y\np = Point.new(2, 3)\np.x + p.y\n";
    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    var pair = try runBoth(alloc, parsed.script, &one_bar, &registry);
    defer pair.deinit();
    try compareOutputs(alloc, &pair.interp.output, &pair.traced.eval.output, source);

    for ([_]*const eval.EvalOutput{ &pair.interp.output, &pair.traced.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 1), output.exports.len);
        try testing.expectEqualStrings("Point", output.exports[0].name);
        try testing.expectEqual(eval.ExportKind.type, output.exports[0].kind);
        const text = try renderValue(alloc, output.values[0]);
        defer alloc.free(text);
        try testing.expectEqualStrings("5", text);
    }
}

test "Phase 5b: enum and variable exports use the same record list" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source = "export enum E\n    A\n    B\nexport x = 5\nx\n";
    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    var pair = try runBoth(alloc, parsed.script, &one_bar, &registry);
    defer pair.deinit();
    try compareOutputs(alloc, &pair.interp.output, &pair.traced.eval.output, source);

    for ([_]*const eval.EvalOutput{ &pair.interp.output, &pair.traced.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 2), output.exports.len);
        try testing.expectEqualStrings("E", output.exports[0].name);
        try testing.expectEqual(eval.ExportKind.type, output.exports[0].kind);
        try testing.expectEqualStrings("x", output.exports[1].name);
        try testing.expectEqual(eval.ExportKind.variable, output.exports[1].kind);
    }
}

test "Phase 5b: type runtime errors diagnose identically on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const cases = [_]struct { source: []const u8, needle: []const u8 }{
        .{ .source = "type P\n    float x\np = P.new(1)\np.nope\n", .needle = "no field or method `nope` on type `P`" },
        .{ .source = "type P\n    float x\nP.new(1, 2)\n", .needle = "`P` takes at most 1 field argument(s), got 2" },
        .{ .source = "type P\n    float x\nP.new(x=1, x=2)\n", .needle = "duplicate argument `x` for type `P`" },
        .{ .source = "type P\n    float x\nP.new(z=1)\n", .needle = "unknown argument `z` for type `P`" },
        .{ .source = "type P\n    float x\nP.nope\n", .needle = "unknown member `nope` on type `P` (only `.new` is supported)" },
        .{ .source = "type P\n    float x = close[1]\n", .needle = "field `x` default must be a literal value or a built-in variable" },
        .{ .source = "type P\n    float x\np = P.new(1)\np.nope := 2\n", .needle = "no field `nope` on type `P`" },
        .{ .source = "type P\n    float x\np = 1\np.x := 2\n", .needle = "cannot assign member on int (only UDT instances support field assignment)" },
    };
    for (cases) |case| {
        try expectDiagnosticText(alloc, &registry, &one_bar, case.source, case.needle);
    }
}

// ---------------------------------------------------------------------------
// for … in …
// ---------------------------------------------------------------------------

const ForInCase = struct {
    id: []const u8,
    source: []const u8,
    expected: []const u8,
};

const for_in_cases = [_]ForInCase{
    .{ .id = "array_index_value", .source = "s = 0\nfor [i, v] in [10, 20, 30]\n    s += i + v\ns\n", .expected = "63" },
    .{ .id = "array_continue", .source = "s = 0\nfor [i, v] in [5, 6, 7]\n    if i == 1\n        continue\n    s += v\ns\n", .expected = "12" },
    .{ .id = "array_break", .source = "s = 0\nfor [i, v] in [5, 6, 7]\n    if i == 2\n        break\n    s += v\ns\n", .expected = "11" },
    .{ .id = "array_single_name", .source = "for v in [1, 2]\n    v\n", .expected = "2" },
    .{ .id = "array_na_zero", .source = "s = 0\nfor [i, v] in na\n    s += 1\ns\n", .expected = "0" },
    .{ .id = "array_snapshot_push", .source = "a = array.from(1, 2)\ns = 0\nfor v in a\n    if v == 1\n        array.push(a, 3)\n    s += v\ns\n", .expected = "3" },
    .{ .id = "array_snapshot_set", .source = "a = array.from(10, 20)\ns = 0\nfor [i, v] in a\n    if i == 0\n        array.set(a, 1, 99)\n    s += v\ns\n", .expected = "30" },
    .{ .id = "array_nested", .source = "s = 0\nfor [i, v] in [1, 2]\n    for [j, w] in [10, 20]\n        s += i + j + v + w\ns\n", .expected = "70" },
    .{ .id = "map_sum", .source = "m = map.new<string, int>()\nmap.put(m, \"a\", 10)\nmap.put(m, \"b\", 20)\ntotal = 0\nfor [k, v] in m\n    total += v\ntotal\n", .expected = "30" },
    .{ .id = "map_keys_order", .source = "m = map.new<string, int>()\nmap.put(m, \"a\", 10)\nmap.put(m, \"b\", 20)\ns = \"\"\nfor [k, v] in m\n    s += k\ns\n", .expected = "ab" },
    .{ .id = "map_last_value", .source = "m = map.new<string, int>()\nmap.put(m, \"a\", 10)\nmap.put(m, \"b\", 20)\nfor [k, v] in m\n    v\n", .expected = "20" },
    .{ .id = "map_insertion_order", .source = "m = map.new<string, int>()\nmap.put(m, \"c\", 30)\nmap.put(m, \"a\", 10)\nmap.put(m, \"b\", 20)\ns = \"\"\nfor [k, v] in m\n    s += k\ns\n", .expected = "cab" },
    .{ .id = "map_update_keeps_position", .source = "m = map.new<string, int>()\nmap.put(m, \"a\", 10)\nmap.put(m, \"b\", 20)\nmap.put(m, \"a\", 30)\ns = \"\"\nfor [k, v] in m\n    s += k\ns\n", .expected = "ab" },
    .{ .id = "map_update_uses_latest", .source = "m = map.new<string, int>()\nmap.put(m, \"a\", 10)\nmap.put(m, \"b\", 20)\nmap.put(m, \"a\", 30)\ntotal = 0\nfor [k, v] in m\n    total += v\ntotal\n", .expected = "50" },
    .{ .id = "map_numeric_keys", .source = "m = map.new<int, int>()\nmap.put(m, 3, 30)\nmap.put(m, 1, 10)\nmap.put(m, 2, 20)\nacc = 0\nfor [k, v] in m\n    acc := acc * 10 + k\nacc\n", .expected = "312" },
    .{ .id = "map_nested", .source = "a = map.new<string, int>()\nmap.put(a, \"x\", 2)\nb = map.new<string, int>()\nmap.put(b, \"y\", 3)\nmap.put(b, \"z\", 4)\ns = 0\nfor [k1, v1] in a\n    for [k2, v2] in b\n        s += v1 * v2\ns\n", .expected = "14" },
    .{ .id = "map_empty", .source = "m = map.new<string, int>()\nn = 0\nfor [k, v] in m\n    n += 1\nn\n", .expected = "0" },
    .{ .id = "map_na_zero", .source = "n = 0\nfor [k, v] in na\n    n += 1\nn\n", .expected = "0" },
    .{ .id = "map_break", .source = "m = map.new<int, int>()\nmap.put(m, 1, 10)\nmap.put(m, 2, 20)\nmap.put(m, 3, 30)\ns = 0\nfor [k, v] in m\n    if k == 2\n        break\n    s += v\ns\n", .expected = "10" },
    .{ .id = "map_continue", .source = "m = map.new<int, int>()\nmap.put(m, 1, 10)\nmap.put(m, 2, 20)\nmap.put(m, 3, 30)\ns = 0\nfor [k, v] in m\n    if k == 2\n        continue\n    s += v\ns\n", .expected = "40" },
    .{ .id = "map_snapshot_put", .source = "m = map.new<int, int>()\nmap.put(m, 1, 10)\nmap.put(m, 2, 20)\ns = 0\nfor [k, v] in m\n    if k == 1\n        map.put(m, 3, 30)\n    s += v\ns\n", .expected = "30" },
    .{ .id = "map_snapshot_remove", .source = "m = map.new<int, int>()\nmap.put(m, 1, 10)\nmap.put(m, 2, 20)\ns = 0\nfor [k, v] in m\n    if k == 1\n        map.remove(m, 2)\n    s += v\ns\n", .expected = "30" },
    .{ .id = "array_regression", .source = "s = 0\nfor [i, v] in [10, 20, 30]\n    s += i + v\ns\n", .expected = "63" },
};

test "Phase 5b: for-in array and map destructuring match on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    for (for_in_cases) |case| {
        runSource(alloc, &registry, &one_bar, case.source, case.expected, false) catch |err| {
            std.debug.print("[{s}] failed\n", .{case.id});
            return err;
        };
    }
    try testing.expectEqual(@as(usize, 23), for_in_cases.len);
}

test "Phase 5b: for-in errors diagnose identically on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const cases = [_]struct { source: []const u8, needle: []const u8 }{
        .{ .source = "for [i, v] in 5\n    i\n", .needle = "for-in over int is not supported (expected an array or map)" },
        .{ .source = "for x in 5\n    x\n", .needle = "for-in over int is not supported (expected an array or map)" },
        .{ .source = "for [i, v] in \"x\"\n    i\n", .needle = "for-in over string is not supported (expected an array or map)" },
        .{ .source = "for [a, b, c] in [1, 2]\n    a\n", .needle = "for-in destructuring target must be [index, value] names" },
        .{ .source = "for x in map.new<string, int>()\n    x\n", .needle = "for-in over a map requires [key, value] destructuring" },
    };
    for (cases) |case| {
        try expectDiagnosticText(alloc, &registry, &one_bar, case.source, case.needle);
    }
}

// ---------------------------------------------------------------------------
// Legacy / bare lowering
// ---------------------------------------------------------------------------

/// pyne-rust `tests/ir_legacy_40a.rs` case table (97 names, batches 1–7),
/// with the same arguments. In pyne-zig these are bare aliases of `ta.*`
/// (93), the legacy trio (`box`, `fixnan`, `tickerid`) and the host `alert`.
/// The assertion is interp == IR, not a new PYNE value pin: the per-name
/// PYNE goldens live in `ta_test5.zig` / `alias_test.zig` / `host_test.zig`.
const LegacyCase = struct {
    name: []const u8,
    args: []const u8,
};

const legacy_cases = [_]LegacyCase{
    .{ .name = "ao", .args = "" },
    .{ .name = "apo", .args = "close" },
    .{ .name = "aroon", .args = "" },
    .{ .name = "bb_pct", .args = "" },
    .{ .name = "cmo", .args = "close" },
    .{ .name = "dev", .args = "close" },
    .{ .name = "dpo", .args = "" },
    .{ .name = "emv", .args = "" },
    .{ .name = "stochrsi", .args = "" },
    .{ .name = "uo", .args = "" },
    .{ .name = "kst", .args = "" },
    .{ .name = "klinger", .args = "" },
    .{ .name = "donchian", .args = "" },
    .{ .name = "ichimoku", .args = "" },
    .{ .name = "cmf", .args = "" },
    .{ .name = "garman_klass", .args = "" },
    .{ .name = "parkinson", .args = "" },
    .{ .name = "atr_normalized", .args = "" },
    .{ .name = "sma_weighted", .args = "close" },
    .{ .name = "beta", .args = "close, open" },
    .{ .name = "r_squared", .args = "close, open" },
    .{ .name = "kurtosis", .args = "close" },
    .{ .name = "skewness", .args = "close" },
    .{ .name = "expected_value", .args = "array.from(1.0, 2.0, 3.0), array.from(0.2, 0.3, 0.5)" },
    .{ .name = "stoch_smooth", .args = "" },
    .{ .name = "rsi_divergence", .args = "" },
    .{ .name = "momentum_divergence", .args = "" },
    .{ .name = "fractal", .args = "" },
    .{ .name = "zigzag", .args = "" },
    .{ .name = "engulfing", .args = "" },
    .{ .name = "hammer", .args = "" },
    .{ .name = "inside_bar_pattern", .args = "" },
    .{ .name = "double_top_bottom", .args = "" },
    .{ .name = "gap_detector", .args = "" },
    .{ .name = "cumulative_delta", .args = "" },
    .{ .name = "atr_stop", .args = "" },
    .{ .name = "alert", .args = "\"hello\"" },
    .{ .name = "box", .args = "na" },
    .{ .name = "adx", .args = "14" },
    .{ .name = "fixnan", .args = "close" },
    .{ .name = "tickerid", .args = "\"NASDAQ\", \"AAPL\"" },
    .{ .name = "macd_signal", .args = "close, open" },
    .{ .name = "trend_strength", .args = "20, 55, 14" },
    .{ .name = "risk_reward_ratio", .args = "100, 95, 110" },
    .{ .name = "liquidity_score", .args = "1000, 0.02, 0.05, 3" },
    .{ .name = "volume_momentum", .args = "volume, 3" },
    .{ .name = "momentum_filter", .args = "close, volume, 3" },
    .{ .name = "kelly_criterion", .args = "0.6, 2, 1" },
    .{ .name = "position_sizing", .args = "10000, 1, 100, 95" },
    .{ .name = "order_flow_imbalance", .args = "high, low, close, volume, 3" },
    .{ .name = "profit_lock_level", .args = "100, 110, 0.05, 1" },
    .{ .name = "probability_of_movement", .args = "100, 110, 2, 5" },
    .{ .name = "mean_reversion_score", .args = "close, close, 1, 3" },
    .{ .name = "fear_greed_index", .args = "50, 2, 1, 0.5" },
    .{ .name = "gamma_levels", .args = "0.02, 100, 5" },
    .{ .name = "acceleration_factor", .args = "close, 3" },
    .{ .name = "bid_ask_imbalance", .args = "100, 80, 10, 10.1" },
    .{ .name = "breakeven_level", .args = "100, 10, 5, 0.1, 1" },
    .{ .name = "pullback_bounce_level", .args = "high, low, close, 1, 3" },
    .{ .name = "risk_reward_asymmetry", .args = "100, 95, 110, 0.6" },
    .{ .name = "spread_analysis", .args = "10, 10.1, 3" },
    .{ .name = "trailing_exit_level", .args = "100, 110, 0.05, 1, 3" },
    .{ .name = "volume_profile_high", .args = "array.from(10.0, 20.0), array.from(100.0, 200.0)" },
    .{ .name = "volume_profile_low", .args = "array.from(10.0, 20.0), array.from(100.0, 200.0), 2, 4" },
    .{ .name = "breakout_detection", .args = "close, 100, 1" },
    .{ .name = "divergence_detector", .args = "close, close, 1" },
    .{ .name = "ema_cross_signal", .args = "close, close, 0.1" },
    .{ .name = "strategy_score", .args = "55, 0.1, true, 60" },
    .{ .name = "trend_confirmation_score", .args = "1, 2, 3, 4, 5, 6" },
    .{ .name = "volume_weighted_momentum", .args = "close, volume, 3" },
    .{ .name = "volume_thrust", .args = "close, volume, 1, 3" },
    .{ .name = "comovement", .args = "close, open, 3" },
    .{ .name = "crowd_sentiment", .args = "0.8, 0.7, 0.9" },
    .{ .name = "market_condition", .args = "close, 2, 3, 3" },
    .{ .name = "max_loss_level", .args = "100, 10000, 2" },
    .{ .name = "smart_money_flow", .args = "0.5, 1000, 10, 20" },
    .{ .name = "voi", .args = "1000, 800" },
    .{ .name = "volatility_regime", .args = "2, 3" },
    .{ .name = "advanced_breakout_detector", .args = "array.from(100.0, 110.0), array.from(1000.0, 2000.0), 105.0, 2, 0.5" },
    .{ .name = "contrarian_signal", .args = "90, 3, 2" },
    .{ .name = "correlation_filter", .args = "1, 2, 3, 4, 0.5" },
    .{ .name = "drawdown_recovery_level", .args = "100, 90, 1, 5" },
    .{ .name = "economic_impact_score", .args = "1, 2, 3" },
    .{ .name = "employment_cycle_indicator", .args = "1, 2, 3" },
    .{ .name = "gdp_growth_proxy", .args = "1, 2, 3" },
    .{ .name = "inflation_proxy_indicator", .args = "1, 2, 3" },
    .{ .name = "intelligent_strategy_synthesizer", .args = "0.1, 0.2, 0.3, 0.4, \"ranging\", \"balanced\"" },
    .{ .name = "market_structure_pivot", .args = "high, low, close, 3, 0" },
    .{ .name = "market_timing_index", .args = "1, 2, 3, 4" },
    .{ .name = "mean_reversion_entry", .args = "100, 95, 5, 3, 2" },
    .{ .name = "multi_timeframe_signal", .args = "1, 2, 3, 0.3, 0.3, 0.4" },
    .{ .name = "optimal_entry_zone", .args = "1, 2, 3, 3" },
    .{ .name = "position_sizing_score", .args = "1, 2, 3, 4" },
    .{ .name = "regime_adaptive_signal", .args = "0.7, \"normal\", \"trending\", 5" },
    .{ .name = "rsi_oversold_overbought", .args = "25, 30, 70" },
    .{ .name = "signal_confluence", .args = "array.from(1.0, -1.0)" },
    .{ .name = "volatility_regime_score", .args = "1, 2, 3, 4" },
};

test "Phase 5b: every bare legacy name matches the interpreter on the IR surface" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    try testing.expectEqual(@as(usize, 97), legacy_cases.len);

    var with_values: usize = 0;
    var with_na: usize = 0;
    var with_sequence: usize = 0;
    for (legacy_cases) |case| {
        const source = try std.fmt.allocPrint(alloc, "{s}({s})\n", .{ case.name, case.args });
        defer alloc.free(source);

        // The name must actually be registered: a missing registry row is the
        // "unknown-function gap" this battery exists to catch.
        try testing.expect(registry.get(case.name) != null);

        var parsed = try pyne.parser.parse(alloc, source);
        defer parsed.deinit();
        if (parsed.diagnostics.len != 0) {
            std.debug.print("{s}: parse diagnostics for `{s}`\n", .{ case.name, source });
            for (parsed.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
            return error.LegacyParse;
        }

        var pair = try runBoth(alloc, parsed.script, &eight_bars, &registry);
        defer pair.deinit();
        compareOutputs(alloc, &pair.interp.output, &pair.traced.eval.output, source) catch |err| {
            std.debug.print("{s}: surface divergence (`{s}`)\n", .{ case.name, source });
            return err;
        };

        var has_value = false;
        var has_na = false;
        var has_sequence = false;
        for (pair.interp.output.values) |value| {
            if (!value.isStrictNa()) has_value = true;
            if (value.isStrictNa()) has_na = true;
            // pyne-rust has a single sequence value (`Value::Array`) for
            // multi-output returns. pyne-zig keeps literal arrays (`.array`)
            // separate from multi-value builtin returns (`.tuple`), so the
            // port of the Rust assertion counts both sequence containers.
            if (value == .array or value == .tuple) has_sequence = true;
        }
        if (has_value) with_values += 1;
        if (has_na) with_na += 1;
        if (has_sequence) with_sequence += 1;
    }
    std.debug.print(
        "legacy IR parity: {d}/97 value columns, {d}/97 with na, {d}/97 sequence-valued (array/tuple)\n",
        .{ with_values, with_na, with_sequence },
    );
    // A sample, not a handler-internals contract. The fixture is built to
    // exercise warm-up na, real values and multi-output returns; the per-bar
    // comparison above is the real assertion.
    try testing.expect(with_values >= 60);
    try testing.expect(with_na >= 20);
    try testing.expect(with_sequence >= 10);
}

test "Phase 5b: every bare alias shares its target handler and the legacy trio is registered" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    for (pyne.aliases.table) |row| {
        const bare = registry.get(row.bare) orelse {
            std.debug.print("bare alias `{s}` is not registered\n", .{row.bare});
            return error.MissingAlias;
        };
        const target = registry.get(row.target) orelse {
            std.debug.print("alias target `{s}` is not registered\n", .{row.target});
            return error.MissingAliasTarget;
        };
        try testing.expectEqual(target.func, bare.func);
    }
    for (pyne.legacy.names) |name| {
        try testing.expect(registry.get(name) != null);
    }
    try testing.expectEqual(@as(usize, 190), pyne.aliases.table.len);
}

test "Phase 5b: a qualified legacy namespace is not invented on either surface" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source = "legacy.ao(1)\n";
    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    var pair = try runBoth(alloc, parsed.script, &one_bar, &registry);
    defer pair.deinit();
    try compareOutputs(alloc, &pair.interp.output, &pair.traced.eval.output, source);
    for ([_]*const eval.EvalOutput{ &pair.interp.output, &pair.traced.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 1), output.diagnostics.len);
        try testing.expectEqualStrings("unknown function `legacy.ao`", output.diagnostics[0].message);
    }
}

// ---------------------------------------------------------------------------
// Golden-table differential sweep
// ---------------------------------------------------------------------------

const builtins_tsv = @embedFile("golden/eval/builtins.tsv");
const scalar_tsv = @embedFile("golden/eval/scalar.tsv");

fn sweepTsv(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    tsv: []const u8,
    table_name: []const u8,
) !struct { total: usize, checked: usize, parse_skipped: usize } {
    var total: usize = 0;
    var checked: usize = 0;
    var parse_skipped: usize = 0;

    var lines = std.mem.splitScalar(u8, tsv, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        total += 1;

        var fields = std.mem.splitScalar(u8, line, '\t');
        const id = fields.next() orelse return error.BadRow;
        const expr = fields.next() orelse return error.BadRow;
        _ = fields.next() orelse return error.BadRow;

        const source = try std.fmt.allocPrint(alloc, "{s}\n", .{expr});
        defer alloc.free(source);

        var parsed = try pyne.parser.parse(alloc, source);
        defer parsed.deinit();
        if (parsed.diagnostics.len != 0) {
            parse_skipped += 1;
            continue;
        }

        var pair = try runBoth(alloc, parsed.script, &one_bar, registry);
        defer pair.deinit();
        compareOutputs(alloc, &pair.interp.output, &pair.traced.eval.output, source) catch |err| {
            std.debug.print("{s}:{d} `{s}` ({s}) diverges\n", .{ table_name, line_no, id, expr });
            return err;
        };
        checked += 1;
    }
    return .{ .total = total, .checked = checked, .parse_skipped = parse_skipped };
}

test "Phase 5b: golden eval tables are IR/interpreter-equal" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const builtins = try sweepTsv(alloc, &registry, builtins_tsv, "builtins.tsv");
    const scalar = try sweepTsv(alloc, &registry, scalar_tsv, "scalar.tsv");
    std.debug.print(
        "golden differential: builtins {d}/{d} checked ({d} parse-skipped), scalar {d}/{d} checked ({d} parse-skipped)\n",
        .{
            builtins.checked, builtins.total, builtins.parse_skipped,
            scalar.checked,   scalar.total,   scalar.parse_skipped,
        },
    );

    // The tables are checked in; a dropped row must be a deliberate edit.
    try testing.expectEqual(@as(usize, 244), builtins.total);
    try testing.expectEqual(@as(usize, 169), scalar.total);
    try testing.expect(builtins.checked >= 230);
    try testing.expect(scalar.checked >= 150);
}
