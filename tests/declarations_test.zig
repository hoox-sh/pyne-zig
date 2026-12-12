// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E9c2 — the bare names landing in this wave: registry coverage and
//! PYNE-pinned probes for `bool`, `int`, `float`, `fixnan`, `tickerid`,
//! `line`, `label`, `table`, `box`, `time` (first batch),
//! `plot`, `plotshape`, `plotchar`, `hline`, `fill`, `bgcolor`,
//! `barcolor`, `alertcondition` (plot-family batch) and `indicator`,
//! `study`, `library`, `strategy`, `timestamp`, `plotarrow`, `plotbar`,
//! `plotcandle` (third batch).
//!
//! Every probe runs through **both** surfaces — `eval.evalBarsWithOptions`
//! (interpreter) and `ir.run` (the shared `CallDyn` dispatch seam) — and the
//! two must agree value-for-value and diagnostic-for-diagnostic. One green
//! surface is not done (both-engines rule).

const std = @import("std");
const pyne = @import("pyne");

const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

const bars = [_]eval.Bar{
    .{ .open = 9, .high = 11, .low = 8, .close = 10, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 10, .high = 12, .low = 9, .close = 11, .volume = 200, .time = 1_700_086_400, .bar_index = 1 },
    .{ .open = 11, .high = 13, .low = 10, .close = 12, .volume = 300, .time = 1_700_172_800, .bar_index = 2 },
};

const Both = struct {
    parsed: pyne.parser.ParseResult,
    interp: eval.Result,
    ir_result: ir.Result,

    fn deinit(self: *Both) void {
        self.ir_result.deinit();
        self.interp.deinit();
        self.parsed.deinit();
    }
};

fn runBoth(
    alloc: std.mem.Allocator,
    source: []const u8,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) !Both {
    const script_src = try std.fmt.allocPrint(alloc, "{s}\n", .{source});
    defer alloc.free(script_src);
    var parsed = try pyne.parser.parse(alloc, script_src);
    errdefer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    var interp = try eval.evalBarsWithOptions(alloc, parsed.script, &bars, registry, options);
    errdefer interp.deinit();
    const ir_result = try ir.run(alloc, parsed.script, &bars, registry, options);
    return .{ .parsed = parsed, .interp = interp, .ir_result = ir_result };
}

fn expectValues(expected: []const Value, actual: []const Value) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        if (!Value.eql(want, got)) {
            std.debug.print("value mismatch: want {s}, got {s}\n", .{ want.typeName(), got.typeName() });
            return error.TestUnexpectedResult;
        }
    }
}

/// Run `source` on both surfaces: zero diagnostics expected, per-bar values
/// must match `expected` on both, and the surfaces must agree.
fn check(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    source: []const u8,
    expected: []const Value,
) !void {
    var run = try runBoth(alloc, source, registry, .{});
    defer run.deinit();

    for ([_][]const eval.EvalDiagnostic{ run.interp.output.diagnostics, run.ir_result.eval.output.diagnostics }) |diags| {
        for (diags) |diag| {
            std.debug.print("{s}: unexpected diagnostic: {s}\n", .{ source, diag.message });
        }
        try testing.expectEqual(@as(usize, 0), diags.len);
    }
    expectValues(expected, run.interp.output.values) catch |err| {
        std.debug.print("{s}: interpreter surface\n", .{source});
        return err;
    };
    expectValues(expected, run.ir_result.eval.output.values) catch |err| {
        std.debug.print("{s}: IR surface\n", .{source});
        return err;
    };
    try testing.expectEqual(run.interp.output.values.len, run.ir_result.eval.output.values.len);
    for (run.interp.output.values, run.ir_result.eval.output.values) |a, b| {
        try testing.expect(Value.eql(a, b));
    }
}

/// Run `source` on both surfaces: exactly one diagnostic containing `needle`
/// per surface, and every bar value is `na`.
fn checkSingleDiagnostic(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    source: []const u8,
    needle: []const u8,
) !void {
    var run = try runBoth(alloc, source, registry, .{});
    defer run.deinit();

    for ([_][]const eval.EvalDiagnostic{ run.interp.output.diagnostics, run.ir_result.eval.output.diagnostics }) |diags| {
        try testing.expectEqual(@as(usize, 1), diags.len);
        try testing.expect(std.mem.indexOf(u8, diags[0].message, needle) != null);
    }
    for (run.interp.output.values) |v| try testing.expect(v == .na);
    for (run.ir_result.eval.output.values) |v| try testing.expect(v == .na);
}

fn makeRegistry(alloc: std.mem.Allocator) !eval.BuiltinRegistry {
    var registry = eval.BuiltinRegistry.init();
    errdefer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);
    return registry;
}

const three_bars = [_]Value{ .na, .na, .na };

test "E9c2 registry: the ten bare names are registered" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // The ten names landing in this wave.
    for ([_][]const u8{ "bool", "int", "float", "fixnan", "tickerid", "line", "label", "table", "box", "time" }) |name| {
        if (registry.get(name) == null) {
            std.debug.print("registry is missing `{s}`\n", .{name});
            return error.E9c2NameNotRegistered;
        }
    }
}

test "E9c2 registry: the third-batch declaration names are registered" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // The eight names landing in this wave.
    for ([_][]const u8{ "indicator", "study", "library", "strategy", "timestamp", "plotarrow", "plotbar", "plotcandle" }) |name| {
        if (registry.get(name) == null) {
            std.debug.print("registry is missing `{s}`\n", .{name});
            return error.E9c2NameNotRegistered;
        }
    }
}

test "E9c2 registry: the eight plot/alert names are registered" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // The eight names landing in this wave.
    for ([_][]const u8{ "alertcondition", "barcolor", "bgcolor", "fill", "hline", "plot", "plotchar", "plotshape" }) |name| {
        if (registry.get(name) == null) {
            std.debug.print("registry is missing `{s}`\n", .{name});
            return error.E9c2NameNotRegistered;
        }
    }
}

test "E9c2 int(1e300): out-of-range float is a diagnostic and na" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    try checkSingleDiagnostic(alloc, &registry, "int(1e300)", "out of range");
}

test "E9c2 bool cast: PYNE string rule is exact, no trim" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // Leading space is not stripped: " TRUE" lowercases to " true", which is
    // not in {"true", "yes", "1"}.
    try check(alloc, &registry, "bool(\" TRUE\")", &.{ .{ .bool = false }, .{ .bool = false }, .{ .bool = false } });
    try check(alloc, &registry, "bool(\"true\")", &.{ .{ .bool = true }, .{ .bool = true }, .{ .bool = true } });
    try check(alloc, &registry, "bool(\"yes\")", &.{ .{ .bool = true }, .{ .bool = true }, .{ .bool = true } });
}

test "E9c2 tickerid(symbol=...): the symbol keyword becomes the ticker" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const expected = [_]Value{ .{ .string = "NASDAQ:AAPL" }, .{ .string = "NASDAQ:AAPL" }, .{ .string = "NASDAQ:AAPL" } };
    try check(alloc, &registry, "tickerid(symbol=\"NASDAQ:AAPL\")", &expected);
    // Two-argument form agrees.
    try check(alloc, &registry, "tickerid(\"NASDAQ\", \"AAPL\")", &expected);
}

test "E9c2 box(na) is na" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    try check(alloc, &registry, "box(na)", &three_bars);
}

test "E9c2 identity casts return arg0" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // line / label / table / box are the PYNE `_handle_type_cast` family:
    // whatever arg0 is comes back unchanged, na included.
    try check(alloc, &registry, "line(na)", &three_bars);
    try check(alloc, &registry, "label(na)", &three_bars);
    try check(alloc, &registry, "table(na)", &three_bars);
    try check(alloc, &registry, "line(42)", &.{ .{ .int = 42 }, .{ .int = 42 }, .{ .int = 42 } });
    try check(alloc, &registry, "label(\"x\")", &.{ .{ .string = "x" }, .{ .string = "x" }, .{ .string = "x" } });
    try check(alloc, &registry, "table(1.5)", &.{ .{ .float = 1.5 }, .{ .float = 1.5 }, .{ .float = 1.5 } });
    try check(alloc, &registry, "box(true)", &.{ .{ .bool = true }, .{ .bool = true }, .{ .bool = true } });
}

test "E9c2 time() and time(\"D\") return the bar open on the default (daily) chart" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const expected = [_]Value{
        .{ .int = 1_700_000_000 },
        .{ .int = 1_700_086_400 },
        .{ .int = 1_700_172_800 },
    };
    try check(alloc, &registry, "time()", &expected);
    // Default chart timeframe is "D", so time("D") is chart-equivalent to
    // the bare bar time, not a bucket floor.
    try check(alloc, &registry, "time(\"D\")", &expected);
}

test "E9c2 fixnan carries the last non-na value per call site" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // bars 0/1/2 close = 10/11/12. A na on bar 1 carries bar 0's value.
    try check(alloc, &registry, "fixnan(close == 11.0 ? na : close)", &.{
        .{ .float = 10.0 },
        .{ .float = 10.0 },
        .{ .float = 12.0 },
    });
    // No prior non-na value on bar 0: stays na until the first real sample.
    try check(alloc, &registry, "fixnan(close == 10.0 ? na : close)", &.{
        .na,
        .{ .float = 11.0 },
        .{ .float = 12.0 },
    });
}

// ---------------------------------------------------------------------------
// E9c2 second batch: the plot-family declarations and `alertcondition`.
// Both surfaces must agree; records are inspected on both.
// ---------------------------------------------------------------------------

test "E9c2 plot: records the column, returns the plot-column index" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var run = try runBoth(alloc, "plot(close)", &registry, .{});
    defer run.deinit();
    const closes = [_]Value{ .{ .float = 10.0 }, .{ .float = 11.0 }, .{ .float = 12.0 } };
    for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        // plot returns the plot-column int: 0 for the first call site.
        try expectValues(&.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }, output.values);
        try testing.expectEqual(@as(usize, 1), output.plots.len);
        // PYNE's `plot` capture stores an empty title when the call omits
        // `title=` (`_builtin_plot` fast path); the host packer turns it into
        // `plot_<index>`.
        try testing.expectEqualStrings("", output.plots[0].name);
        try testing.expectEqualStrings("plot", output.plots[0].kind);
        try expectValues(&closes, output.plots[0].values);
    }
}

test "E9c2 plot: title comes from positional string or title= kwarg" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var positional = try runBoth(alloc, "plot(close, \"my plot\")", &registry, .{});
    defer positional.deinit();
    var named = try runBoth(alloc, "plot(close, title=\"kw plot\")", &registry, .{});
    defer named.deinit();
    var second = try runBoth(alloc, "plot(close)\nplot(close * 2)", &registry, .{});
    defer second.deinit();
    for ([_]eval.EvalOutput{ positional.interp.output, positional.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("my plot", output.plots[0].name);
    }
    for ([_]eval.EvalOutput{ named.interp.output, named.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("kw plot", output.plots[0].name);
    }
    for ([_]eval.EvalOutput{ second.interp.output, second.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 2), output.plots.len);
        try testing.expectEqualStrings("", output.plots[0].name);
        try testing.expectEqualStrings("", output.plots[1].name);
        // Second call site is column 1; the run's value is the last statement.
        try expectValues(&.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 } }, output.values);
        try expectValues(&.{ .{ .float = 20.0 }, .{ .float = 22.0 }, .{ .float = 24.0 } }, output.plots[1].values);
    }
}

test "E9c2 plot: wire metadata (kind/color/linewidth/style) is captured per family" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var plain = try runBoth(alloc, "plot(close)", &registry, .{});
    defer plain.deinit();
    var styled = try runBoth(
        alloc,
        "plot(close, \"t\", color=color.red, linewidth=3, style=plot.style_histogram)",
        &registry,
        .{},
    );
    defer styled.deinit();
    var band = try runBoth(alloc, "bgcolor(color.green)", &registry, .{});
    defer band.deinit();
    var level = try runBoth(alloc, "hline(42.0, \"lvl\", color=color.blue, linewidth=2)", &registry, .{});
    defer level.deinit();

    for ([_]eval.EvalOutput{ plain.interp.output, plain.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("plot", output.plots[0].kind);
        try testing.expect(output.plots[0].color == .na);
        try testing.expectEqual(@as(i64, 1), output.plots[0].linewidth);
        try testing.expectEqualStrings("", output.plots[0].style);
    }
    for ([_]eval.EvalOutput{ styled.interp.output, styled.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("plot", output.plots[0].kind);
        // `color.red` resolves to PYNE's context-constant string.
        try testing.expectEqualStrings("#F23645", output.plots[0].color.string);
        try testing.expectEqual(@as(i64, 3), output.plots[0].linewidth);
        try testing.expectEqualStrings("style_histogram", output.plots[0].style);
    }
    for ([_]eval.EvalOutput{ band.interp.output, band.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("bgcolor", output.plots[0].kind);
        try testing.expectEqualStrings("bgcolor", output.plots[0].style);
    }
    for ([_]eval.EvalOutput{ level.interp.output, level.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("hline", output.plots[0].kind);
        try testing.expectEqual(@as(i64, 2), output.plots[0].linewidth);
        // hline captures no wire style.
        try testing.expectEqualStrings("", output.plots[0].style);
    }
}

test "E9c2 bgcolor: title from kwarg else positional string, else default" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var plain = try runBoth(alloc, "bgcolor(close)", &registry, .{});
    defer plain.deinit();
    var positional = try runBoth(alloc, "bgcolor(close, \"my bg\")", &registry, .{});
    defer positional.deinit();
    var numeric = try runBoth(alloc, "bgcolor(close, 3)", &registry, .{});
    defer numeric.deinit();
    var named = try runBoth(alloc, "bgcolor(close, title=\"kw bg\")", &registry, .{});
    defer named.deinit();
    const closes = [_]Value{ .{ .float = 10.0 }, .{ .float = 11.0 }, .{ .float = 12.0 } };
    for ([_]eval.EvalOutput{ plain.interp.output, plain.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("bgcolor", output.plots[0].name);
        try expectValues(&closes, output.plots[0].values);
        // bgcolor returns na.
        for (output.values) |v| try testing.expect(v == .na);
    }
    for ([_]eval.EvalOutput{ positional.interp.output, positional.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("my bg", output.plots[0].name);
    }
    // A numeric second positional is an offset, never the title.
    for ([_]eval.EvalOutput{ numeric.interp.output, numeric.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("bgcolor", output.plots[0].name);
    }
    for ([_]eval.EvalOutput{ named.interp.output, named.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("kw bg", output.plots[0].name);
    }
}

test "E9c2 barcolor: title is keyword-only; positional 2 is the offset" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var plain = try runBoth(alloc, "barcolor(close)", &registry, .{});
    defer plain.deinit();
    var offset = try runBoth(alloc, "barcolor(close, 5)", &registry, .{});
    defer offset.deinit();
    var positional_string = try runBoth(alloc, "barcolor(close, \"not the title\")", &registry, .{});
    defer positional_string.deinit();
    var named = try runBoth(alloc, "barcolor(close, title=\"bars\")", &registry, .{});
    defer named.deinit();
    for ([_]eval.EvalOutput{ plain.interp.output, plain.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("barcolor", output.plots[0].name);
        for (output.values) |v| try testing.expect(v == .na);
    }
    for ([_]eval.EvalOutput{ offset.interp.output, offset.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("barcolor", output.plots[0].name);
    }
    // Positional string is the offset slot, not the title.
    for ([_]eval.EvalOutput{ positional_string.interp.output, positional_string.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("barcolor", output.plots[0].name);
    }
    for ([_]eval.EvalOutput{ named.interp.output, named.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("bars", output.plots[0].name);
    }
}

test "E9c2 fill: records plot-column handles, color and title; returns na" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var run = try runBoth(alloc, "p1 = plot(close)\np2 = plot(close * 2)\nfill(p1, p2, \"#FF0000\", title=\"band\")", &registry, .{});
    defer run.deinit();
    for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 3), output.fills.len);
        for (output.fills, 0..) |fill, i| {
            try testing.expectEqualStrings("0", fill.plot1);
            try testing.expectEqualStrings("1", fill.plot2);
            try testing.expectEqualStrings("band", fill.title);
            try testing.expect(Value.eql(fill.color, .{ .string = "#FF0000" }));
            try testing.expectEqual(@as(i64, @intCast(i)), fill.bar_index);
        }
        // fill returns na.
        for (output.values) |v| try testing.expect(v == .na);
    }
}

test "E9c2 fill: default title is \"fill\"" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var run = try runBoth(alloc, "p1 = plot(close)\np2 = plot(close * 2)\nfill(p1, p2)", &registry, .{});
    defer run.deinit();
    for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 3), output.fills.len);
        for (output.fills) |fill| try testing.expectEqualStrings("fill", fill.title);
    }
}

test "E9c2 hline: registers a column, returns the int handle, defaults" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var run = try runBoth(alloc, "hline(5.5)\nhline(2.5, \"upper\")\nhline()", &registry, .{});
    defer run.deinit();
    for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 3), output.plots.len);
        try testing.expectEqualStrings("hline", output.plots[0].name);
        try testing.expectEqualStrings("upper", output.plots[1].name);
        try testing.expectEqualStrings("hline", output.plots[2].name);
        // Last statement returns column 2 as int.
        try expectValues(&.{ .{ .int = 2 }, .{ .int = 2 }, .{ .int = 2 } }, output.values);
        // Bare hline() defaults the price to 0.0.
        try expectValues(&.{ .{ .float = 0.0 }, .{ .float = 0.0 }, .{ .float = 0.0 } }, output.plots[2].values);
        try expectValues(&.{ .{ .float = 5.5 }, .{ .float = 5.5 }, .{ .float = 5.5 } }, output.plots[0].values);
    }
}

test "E9c2 plotshape and plotchar: records and return codes" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var shape = try runBoth(alloc, "plotshape(close)", &registry, .{});
    defer shape.deinit();
    for ([_]eval.EvalOutput{ shape.interp.output, shape.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqualStrings("shape", output.plots[0].name);
        try expectValues(&.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }, output.values);
        try expectValues(&.{ .{ .float = 10.0 }, .{ .float = 11.0 }, .{ .float = 12.0 } }, output.plots[0].values);
    }
    var char = try runBoth(alloc, "plotchar(close, \"x\")", &registry, .{});
    defer char.deinit();
    for ([_]eval.EvalOutput{ char.interp.output, char.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("x", output.plots[0].name);
        try expectValues(&.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }, output.values);
    }
    var named = try runBoth(alloc, "plotshape(close, title=\"sig\")\nplotchar(close, title=\"ch\")", &registry, .{});
    defer named.deinit();
    for ([_]eval.EvalOutput{ named.interp.output, named.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("sig", output.plots[0].name);
        try testing.expectEqualStrings("ch", output.plots[1].name);
        // Second call site is column 1.
        try expectValues(&.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 } }, output.values);
    }
}

test "E9c2 alertcondition: title/message recorded, once per bar per key" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // Condition true on every bar (close > 9): two identical call sites must
    // still yield exactly one alert per bar (keyed on title/message/freq).
    var dup = try runBoth(alloc, "alertcondition(close > 9, title=\"up\", message=\"m\")\nalertcondition(close > 9, title=\"up\", message=\"m\")", &registry, .{});
    defer dup.deinit();
    for ([_]eval.EvalOutput{ dup.interp.output, dup.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 3), output.alerts.len);
        for (output.alerts, 0..) |alert, i| {
            try testing.expectEqual(@as(i64, @intCast(i)), alert.bar_index);
            try testing.expectEqualStrings("up", alert.title);
            try testing.expectEqualStrings("m", alert.message);
            try testing.expectEqualStrings("once_per_bar", alert.freq);
            try testing.expect(alert.kind == .alertcondition);
        }
    }
}

test "E9c2 alertcondition: defaults are \"Alert\"/\"Alert\"; distinct titles fire independently" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var defaults = try runBoth(alloc, "alertcondition(close > 9)", &registry, .{});
    defer defaults.deinit();
    for ([_]eval.EvalOutput{ defaults.interp.output, defaults.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 3), output.alerts.len);
        for (output.alerts) |alert| {
            try testing.expectEqualStrings("Alert", alert.title);
            try testing.expectEqualStrings("Alert", alert.message);
            try testing.expectEqualStrings("once_per_bar", alert.freq);
        }
    }

    var distinct = try runBoth(alloc, "alertcondition(close > 9, title=\"a\")\nalertcondition(close > 9, title=\"b\")", &registry, .{});
    defer distinct.deinit();
    for ([_]eval.EvalOutput{ distinct.interp.output, distinct.ir_result.eval.output }) |output| {
        // Two distinct keys -> two alerts per bar.
        try testing.expectEqual(@as(usize, 6), output.alerts.len);
        var a: usize = 0;
        var b: usize = 0;
        for (output.alerts) |alert| {
            if (std.mem.eql(u8, alert.title, "a")) a += 1;
            if (std.mem.eql(u8, alert.title, "b")) b += 1;
        }
        try testing.expectEqual(@as(usize, 3), a);
        try testing.expectEqual(@as(usize, 3), b);
    }
}

test "E9c2 alertcondition: false condition records nothing" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    var run = try runBoth(alloc, "alertcondition(close > 100, title=\"never\", message=\"nope\")", &registry, .{});
    defer run.deinit();
    for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.alerts.len);
    }
}

test "E9c2 alertcondition: fires only on the bars where the condition holds" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // close > 11 is true only on bar 2 (close == 12).
    var run = try runBoth(alloc, "alertcondition(close > 11, title=\"high\", message=\"m\")", &registry, .{});
    defer run.deinit();
    for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 1), output.alerts.len);
        try testing.expectEqual(@as(i64, 2), output.alerts[0].bar_index);
        try testing.expectEqualStrings("high", output.alerts[0].title);
    }
}

// ---------------------------------------------------------------------------
// E9c2 third batch: declarations, bare strategy/timestamp, OHLC plots.
// Both surfaces must agree; records are inspected on both.
// Timestamp note: this engine returns epoch **seconds**; PYNE returns
// milliseconds. The pins below are second-precision by design.
// ---------------------------------------------------------------------------

test "E9c2 indicator/study/library: any args accepted, na returned, nothing recorded" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    inline for (.{ "indicator", "study", "library" }) |name| {
        for ([_][]const u8{
            name ++ "(\"My Script\")",
            name ++ "(\"My Script\", overlay=true, precision=2)",
            name ++ "()",
            name ++ "(42, true, na)",
        }) |source| {
            var run = try runBoth(alloc, source, &registry, .{});
            defer run.deinit();
            for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
                try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
                try testing.expectEqual(@as(usize, 0), output.plots.len);
                try testing.expectEqual(@as(usize, 0), output.fills.len);
                try testing.expectEqual(@as(usize, 0), output.alerts.len);
                for (output.values) |v| try testing.expect(v == .na);
            }
        }
    }
}

test "E9c2 strategy: declaration applies to the ledger; the call itself returns na" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // The declaration drives strategy.* accessors on both surfaces.
    var declared = try runBoth(alloc, "strategy(\"T\", initial_capital=4321, leverage=3)\nplot(strategy.initial_capital, \"ic\")\nplot(strategy.leverage, \"lev\")", &registry, .{});
    defer declared.deinit();
    for ([_]eval.EvalOutput{ declared.interp.output, declared.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 2), output.plots.len);
        try testing.expectEqualStrings("ic", output.plots[0].name);
        try testing.expectEqualStrings("lev", output.plots[1].name);
        try expectValues(&.{ .{ .float = 4321.0 }, .{ .float = 4321.0 }, .{ .float = 4321.0 } }, output.plots[0].values);
        try expectValues(&.{ .{ .float = 3.0 }, .{ .float = 3.0 }, .{ .float = 3.0 } }, output.plots[1].values);
    }

    // The declaration statement itself yields na and records nothing.
    var bare = try runBoth(alloc, "strategy(\"T\", initial_capital=1000)", &registry, .{});
    defer bare.deinit();
    for ([_]eval.EvalOutput{ bare.interp.output, bare.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 0), output.plots.len);
        for (output.values) |v| try testing.expect(v == .na);
    }
}

test "E9c2 timestamp: component form returns epoch seconds" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    // 2021-12-01 00:00:00 UTC; engine unit is seconds, not PYNE milliseconds.
    try check(alloc, &registry, "timestamp(2021, 12, 1)", &.{ .{ .int = 1638316800 }, .{ .int = 1638316800 }, .{ .int = 1638316800 } });
    try check(alloc, &registry, "timestamp(2021, 12, 1, 10, 30)", &.{ .{ .int = 1638354600 }, .{ .int = 1638354600 }, .{ .int = 1638354600 } });
    try check(alloc, &registry, "timestamp(2021, 12, 1, 10, 30, 15)", &.{ .{ .int = 1638354615 }, .{ .int = 1638354615 }, .{ .int = 1638354615 } });
    // Leap day.
    try check(alloc, &registry, "timestamp(2024, 2, 29)", &.{ .{ .int = 1709164800 }, .{ .int = 1709164800 }, .{ .int = 1709164800 } });
}

test "E9c2 timestamp: date strings and fixed-offset timezones" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    try check(alloc, &registry, "timestamp(\"2021-12-01\")", &.{ .{ .int = 1638316800 }, .{ .int = 1638316800 }, .{ .int = 1638316800 } });
    try check(alloc, &registry, "timestamp(\"2021-12-01 10:30:00\")", &.{ .{ .int = 1638354600 }, .{ .int = 1638354600 }, .{ .int = 1638354600 } });
    // Explicit zone argument: fixed offsets only (no IANA database).
    try check(alloc, &registry, "timestamp(\"UTC\", 2021, 12, 1)", &.{ .{ .int = 1638316800 }, .{ .int = 1638316800 }, .{ .int = 1638316800 } });
    try check(alloc, &registry, "timestamp(\"+02:00\", 2021, 12, 1)", &.{ .{ .int = 1638309600 }, .{ .int = 1638309600 }, .{ .int = 1638309600 } });
    try check(alloc, &registry, "timestamp(\"GMT+0200\", 2021, 12, 1)", &.{ .{ .int = 1638309600 }, .{ .int = 1638309600 }, .{ .int = 1638309600 } });
    // Trailing zone suffix on a date-time string.
    try check(alloc, &registry, "timestamp(\"2021-12-01 10:30:00 +02:00\")", &.{ .{ .int = 1638347400 }, .{ .int = 1638347400 }, .{ .int = 1638347400 } });
}

test "E9c2 timestamp: integer passthrough and na propagation" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    try check(alloc, &registry, "timestamp(1638316800)", &.{ .{ .int = 1638316800 }, .{ .int = 1638316800 }, .{ .int = 1638316800 } });
    try check(alloc, &registry, "timestamp(na)", &three_bars);
}

test "E9c2 timestamp: no arguments is a diagnostic" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    try checkSingleDiagnostic(alloc, &registry, "timestamp()", "requires");
}

test "E9c2 plotarrow: records the series, returns the plot-column int" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const closes = [_]Value{ .{ .float = 10.0 }, .{ .float = 11.0 }, .{ .float = 12.0 } };
    var plain = try runBoth(alloc, "plotarrow(close)", &registry, .{});
    defer plain.deinit();
    var titled = try runBoth(alloc, "plotarrow(close, \"up\")\nplotarrow(close, title=\"kw\")", &registry, .{});
    defer titled.deinit();
    for ([_]eval.EvalOutput{ plain.interp.output, plain.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 1), output.plots.len);
        try testing.expectEqualStrings("arrow", output.plots[0].name);
        try expectValues(&closes, output.plots[0].values);
        try expectValues(&.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }, output.values);
    }
    for ([_]eval.EvalOutput{ titled.interp.output, titled.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 2), output.plots.len);
        try testing.expectEqualStrings("up", output.plots[0].name);
        try testing.expectEqualStrings("kw", output.plots[1].name);
        // Last statement's value: the second plot site is column 1.
        try expectValues(&.{ .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 } }, output.values);
    }
}

test "E9c2 plotcandle: records the OHLC tuple, returns the plot-column int" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const tuples = [_]Value{
        .{ .tuple = &.{ .{ .float = 9.0 }, .{ .float = 11.0 }, .{ .float = 8.0 }, .{ .float = 10.0 } } },
        .{ .tuple = &.{ .{ .float = 10.0 }, .{ .float = 12.0 }, .{ .float = 9.0 }, .{ .float = 11.0 } } },
        .{ .tuple = &.{ .{ .float = 11.0 }, .{ .float = 13.0 }, .{ .float = 10.0 }, .{ .float = 12.0 } } },
    };
    var run = try runBoth(alloc, "plotcandle(open, high, low, close)", &registry, .{});
    defer run.deinit();
    for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqual(@as(usize, 1), output.plots.len);
        try testing.expectEqualStrings("candles", output.plots[0].name);
        try expectValues(&tuples, output.plots[0].values);
        try expectValues(&.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }, output.values);
    }

    // Positional title slot and title= keyword.
    var titled = try runBoth(alloc, "plotcandle(open, high, low, close, \"my candles\")\nplotcandle(open, high, low, close, title=\"kw candles\")", &registry, .{});
    defer titled.deinit();
    for ([_]eval.EvalOutput{ titled.interp.output, titled.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("my candles", output.plots[0].name);
        try testing.expectEqualStrings("kw candles", output.plots[1].name);
    }
}

test "E9c2 plotcandle/plotbar: missing OHLC arguments record 4 x na, no error" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const cases = [_]struct { source: []const u8, tuples: [3]Value }{
        .{
            .source = "plotcandle()",
            .tuples = .{
                .{ .tuple = &.{ .na, .na, .na, .na } },
                .{ .tuple = &.{ .na, .na, .na, .na } },
                .{ .tuple = &.{ .na, .na, .na, .na } },
            },
        },
        .{
            .source = "plotcandle(open)",
            .tuples = .{
                .{ .tuple = &.{ .{ .float = 9.0 }, .na, .na, .na } },
                .{ .tuple = &.{ .{ .float = 10.0 }, .na, .na, .na } },
                .{ .tuple = &.{ .{ .float = 11.0 }, .na, .na, .na } },
            },
        },
        .{
            .source = "plotbar()",
            .tuples = .{
                .{ .tuple = &.{ .na, .na, .na, .na } },
                .{ .tuple = &.{ .na, .na, .na, .na } },
                .{ .tuple = &.{ .na, .na, .na, .na } },
            },
        },
        .{
            .source = "plotbar(open, high)",
            .tuples = .{
                .{ .tuple = &.{ .{ .float = 9.0 }, .{ .float = 11.0 }, .na, .na } },
                .{ .tuple = &.{ .{ .float = 10.0 }, .{ .float = 12.0 }, .na, .na } },
                .{ .tuple = &.{ .{ .float = 11.0 }, .{ .float = 13.0 }, .na, .na } },
            },
        },
    };
    for (cases) |case| {
        var run = try runBoth(alloc, case.source, &registry, .{});
        defer run.deinit();
        for ([_]eval.EvalOutput{ run.interp.output, run.ir_result.eval.output }) |output| {
            try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
            try testing.expectEqual(@as(usize, 1), output.plots.len);
            try expectValues(&case.tuples, output.plots[0].values);
            try expectValues(&.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }, output.values);
        }
    }
}

test "E9c2 plotbar: records the OHLC tuple, default and titled" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const tuples = [_]Value{
        .{ .tuple = &.{ .{ .float = 9.0 }, .{ .float = 11.0 }, .{ .float = 8.0 }, .{ .float = 10.0 } } },
        .{ .tuple = &.{ .{ .float = 10.0 }, .{ .float = 12.0 }, .{ .float = 9.0 }, .{ .float = 11.0 } } },
        .{ .tuple = &.{ .{ .float = 11.0 }, .{ .float = 13.0 }, .{ .float = 10.0 }, .{ .float = 12.0 } } },
    };
    var plain = try runBoth(alloc, "plotbar(open, high, low, close)", &registry, .{});
    defer plain.deinit();
    for ([_]eval.EvalOutput{ plain.interp.output, plain.ir_result.eval.output }) |output| {
        try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
        try testing.expectEqualStrings("bars", output.plots[0].name);
        try expectValues(&tuples, output.plots[0].values);
        try expectValues(&.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }, output.values);
    }
    var titled = try runBoth(alloc, "plotbar(open, high, low, close, \"my bars\")", &registry, .{});
    defer titled.deinit();
    for ([_]eval.EvalOutput{ titled.interp.output, titled.ir_result.eval.output }) |output| {
        try testing.expectEqualStrings("my bars", output.plots[0].name);
    }
}
