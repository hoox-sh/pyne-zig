// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Phase 5a — `enum` declarations and `input.enum`, both surfaces.
//!
//! PYNE 0.7.6 `visit_EnumDef` binds the enum name to a plain Python `dict`:
//! a member without `= value` stores the symbolic string `"Name.member"`,
//! while a member with an explicit value stores the declaration-time
//! evaluation of that expression. `Enum.member` is therefore a dict lookup,
//! `str(Enum)` is Python's `repr(dict)`, and `input.enum(defval, …)` returns
//! `defval` unchanged (overrides are a host feature this engine does not
//! model). The evaluator locks declarations after the first bar
//! (`_pine_defs_locked`), so later bars reuse the first binding.
//!
//! Every row runs through **both** `eval.evalBarsWithOptions` and `ir.run`
//! (the shared `CallDyn` dispatch seam); the two surfaces must match the
//! pinned PYNE text and agree value-for-value. A `diagnostic` row must record
//! exactly one runtime diagnostic and still surface `string(na)` = `"na"`.

const std = @import("std");
const pyne = @import("pyne");

const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

const Case = struct {
    id: []const u8,
    prelude: []const u8,
    expr: []const u8,
    expected: []const u8,
    diagnostic: bool = false,
};

const enum_direction = "enum Direction\n    Up\n    Down\n    Flat = 0\n";

const cases = [_]Case{
    // -- symbolic vs explicit members --------------------------------------
    .{ .id = "symbolic_up", .prelude = enum_direction, .expr = "Direction.Up", .expected = "Direction.Up" },
    .{ .id = "symbolic_down", .prelude = enum_direction, .expr = "Direction.Down", .expected = "Direction.Down" },
    .{ .id = "explicit_int", .prelude = enum_direction, .expr = "Direction.Flat", .expected = "0" },
    .{ .id = "enum_repr", .prelude = enum_direction, .expr = "Direction", .expected = "{'Up': 'Direction.Up', 'Down': 'Direction.Down', 'Flat': 0}" },
    .{ .id = "explicit_scalars", .prelude = "enum E\n    A = true\n    B = false\n    C = -2\n    D = 1.5\n", .expr = "E", .expected = "{'A': True, 'B': False, 'C': -2, 'D': 1.5}" },
    .{ .id = "explicit_expression", .prelude = "enum E\n    A = 1 + 2\n", .expr = "E.A", .expected = "3" },
    .{ .id = "explicit_outer_name", .prelude = "base = 5\nenum E\n    A = base\n", .expr = "E.A", .expected = "5" },
    .{ .id = "explicit_string", .prelude = "enum E\n    A = \"x\"\n", .expr = "E.A", .expected = "x" },
    .{ .id = "duplicate_member_updates", .prelude = "enum E\n    A\n    A = 7\n", .expr = "E", .expected = "{'A': 7}" },

    // -- dict equality (PYNE binds an enum as a dict) ----------------------
    .{ .id = "eq_same_member", .prelude = enum_direction, .expr = "Direction.Up == Direction.Up", .expected = "true" },
    .{ .id = "eq_other_member", .prelude = enum_direction, .expr = "Direction.Up == Direction.Down", .expected = "false" },
    .{ .id = "eq_explicit_value", .prelude = enum_direction, .expr = "Direction.Flat == 0", .expected = "true" },
    .{ .id = "eq_symbolic_string", .prelude = enum_direction, .expr = "Direction.Up == \"Direction.Up\"", .expected = "true" },

    // -- input.enum: default / explicit / symbolic -------------------------
    .{ .id = "input_symbolic_default", .prelude = enum_direction, .expr = "input.enum(Direction.Down)", .expected = "Direction.Down" },
    .{ .id = "input_explicit_default", .prelude = enum_direction, .expr = "input.enum(Direction.Flat)", .expected = "0" },
    .{ .id = "input_named_default", .prelude = enum_direction, .expr = "input.enum(defval=Direction.Up)", .expected = "Direction.Up" },
    .{ .id = "input_with_title", .prelude = enum_direction, .expr = "input.enum(Direction.Up, \"Pick\")", .expected = "Direction.Up" },
    .{ .id = "input_explicit_member", .prelude = "enum E\n    A = 1\n", .expr = "input.enum(E.A)", .expected = "1" },
    .{ .id = "input_empty", .prelude = "", .expr = "input.enum()", .expected = "" },
    .{ .id = "input_plain_value", .prelude = "", .expr = "input.enum('A', 'Choice')", .expected = "A" },

    // -- missing member: diagnostic + na -----------------------------------
    .{ .id = "missing_member", .prelude = "enum E\n    A\n", .expr = "E.Nope", .expected = "na", .diagnostic = true },

    // -- enum dicts as array elements (sort-key equality) ------------------
    .{ .id = "array_indexof_enum", .prelude = "enum E\n    A\n    B\n", .expr = "array.indexof(array.from(E), E)", .expected = "0" },
    .{ .id = "array_lastindexof_enum", .prelude = "enum E\n    A\n    B\n", .expr = "array.lastindexof(array.from(E, E), E)", .expected = "1" },
};

const one_bar = [_]eval.Bar{.{
    .open = 1.0,
    .high = 2.0,
    .low = 0.5,
    .close = 1.5,
    .volume = 10.0,
    .time = 1_700_000_000_000,
    .bar_index = 0,
}};

/// Test-local `plot` harness: records the first argument under the second.
fn plotHarness(ctx: *eval.Context, call: *const eval.CallSite) eval.EvalError!Value {
    const value = call.positionalArg(0);
    const title = switch (call.positionalArg(1)) {
        .string => |s| s,
        else => "plot",
    };
    _ = try ctx.addPlotValue(call.id, title, value);
    return value;
}

fn makeRegistry(alloc: std.mem.Allocator) !eval.BuiltinRegistry {
    var registry = eval.BuiltinRegistry.init();
    errdefer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);
    try registry.register(alloc, .{ .name = "plot", .func = plotHarness });
    return registry;
}

fn plotString(output: *const eval.EvalOutput) ![]const u8 {
    for (output.plots) |record| {
        if (!std.mem.eql(u8, record.name, "out")) continue;
        if (record.values.len != 1) return error.EnumPlotCount;
        const value = record.values[0];
        if (value != .string) {
            std.debug.print("plot out is {s}, expected string\n", .{value.typeName()});
            return error.EnumPlotType;
        }
        return value.string;
    }
    return error.EnumPlotMissing;
}

fn checkOutput(output: *const eval.EvalOutput, case: Case, surface: []const u8) !void {
    const has_diag = output.diagnostics.len != 0;
    if (has_diag != case.diagnostic) {
        std.debug.print(
            "[{s}/{s}] expected diagnostic={}, got {} ({d} diagnostics) for `{s}`\n",
            .{ case.id, surface, case.diagnostic, has_diag, output.diagnostics.len, case.expr },
        );
        for (output.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
        return error.EnumDiagnosticMismatch;
    }
    const text = try plotString(output);
    if (!std.mem.eql(u8, text, case.expected)) {
        std.debug.print(
            "[{s}/{s}] expected `{s}`, got `{s}` for `{s}`\n",
            .{ case.id, surface, case.expected, text, case.expr },
        );
        return error.EnumValueMismatch;
    }
}

test "Phase 5a enum probe: every row matches on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    for (cases) |case| {
        const source = try std.fmt.allocPrint(
            alloc,
            "{s}plot(string({s}), \"out\")\n",
            .{ case.prelude, case.expr },
        );
        defer alloc.free(source);

        var parsed = try pyne.parser.parse(alloc, source);
        defer parsed.deinit();
        if (parsed.diagnostics.len != 0) {
            std.debug.print("[{s}] parse diagnostics for `{s}`:\n", .{ case.id, source });
            for (parsed.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
            return error.EnumParse;
        }

        var interp = try eval.evalBarsWithOptions(alloc, parsed.script, &one_bar, &registry, .{});
        defer interp.deinit();
        try checkOutput(&interp.output, case, "interp");

        var ir_run = try ir.run(alloc, parsed.script, &one_bar, &registry, .{});
        defer ir_run.deinit();
        try checkOutput(&ir_run.eval.output, case, "ir");

        const interp_text = try plotString(&interp.output);
        const ir_text = try plotString(&ir_run.eval.output);
        if (!std.mem.eql(u8, interp_text, ir_text)) {
            std.debug.print(
                "[{s}] surface mismatch: interp `{s}`, ir `{s}` for `{s}`\n",
                .{ case.id, interp_text, ir_text, case.expr },
            );
            return error.EnumSurfaceMismatch;
        }
    }
}

test "Phase 5a enum probe: table size is pinned" {
    try testing.expectEqual(@as(usize, 23), cases.len);
}

test "Phase 5a enum: missing member diagnoses and returns na on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source = "enum E\n    A\nplot(string(E.Nope), \"out\")\n";
    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    var interp = try eval.evalBarsWithOptions(alloc, parsed.script, &one_bar, &registry, .{});
    defer interp.deinit();
    try testing.expectEqual(@as(usize, 1), interp.output.diagnostics.len);
    try testing.expectEqualStrings(
        "enum member `Nope` not found in enum `E`",
        interp.output.diagnostics[0].message,
    );
    try testing.expectEqualStrings("na", try plotString(&interp.output));

    var ir_run = try ir.run(alloc, parsed.script, &one_bar, &registry, .{});
    defer ir_run.deinit();
    try testing.expectEqual(@as(usize, 1), ir_run.eval.output.diagnostics.len);
    try testing.expectEqualStrings(
        "enum member `Nope` not found in enum `E`",
        ir_run.eval.output.diagnostics[0].message,
    );
    try testing.expectEqualStrings("na", try plotString(&ir_run.eval.output));
}

test "Phase 5a enum: declarations lock after the first bar" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const bars = [_]eval.Bar{
        .{ .open = 1.0, .high = 2.0, .low = 0.5, .close = 1.5, .volume = 10.0, .time = 1_700_000_000_000, .bar_index = 0 },
        .{ .open = 2.0, .high = 3.0, .low = 1.5, .close = 2.5, .volume = 20.0, .time = 1_700_000_060_000, .bar_index = 1 },
    };
    const source = "enum E\n    A = close\nplot(string(E.A), \"out\")\n";

    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    var interp = try eval.evalBarsWithOptions(alloc, parsed.script, &bars, &registry, .{});
    defer interp.deinit();
    try testing.expectEqual(@as(usize, 0), interp.output.diagnostics.len);
    const interp_values = try plotValues(&interp.output);
    defer testing.allocator.free(interp_values);
    try testing.expectEqual(@as(usize, 2), interp_values.len);
    try testing.expectEqualStrings("1.5", interp_values[0]);
    try testing.expectEqualStrings("1.5", interp_values[1]);

    var ir_run = try ir.run(alloc, parsed.script, &bars, &registry, .{});
    defer ir_run.deinit();
    try testing.expectEqual(@as(usize, 0), ir_run.eval.output.diagnostics.len);
    const ir_values = try plotValues(&ir_run.eval.output);
    defer testing.allocator.free(ir_values);
    try testing.expectEqual(@as(usize, 2), ir_values.len);
    try testing.expectEqualStrings("1.5", ir_values[0]);
    try testing.expectEqualStrings("1.5", ir_values[1]);
}

fn plotValues(output: *const eval.EvalOutput) ![]const []const u8 {
    for (output.plots) |record| {
        if (!std.mem.eql(u8, record.name, "out")) continue;
        const values = try std.testing.allocator.alloc([]const u8, record.values.len);
        for (record.values, 0..) |value, i| {
            if (value != .string) return error.EnumPlotType;
            values[i] = value.string;
        }
        return values;
    }
    return error.EnumPlotMissing;
}
