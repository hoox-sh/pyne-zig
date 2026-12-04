// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E9c2 tail — the 25 non-bare names that complete the PYNE 0.7.6 registry:
//!
//! - `plot.style_line`, `plot.style_linebr`, `plot.style_stepline`,
//!   `plot.style_steplinebr`, `plot.style_stepline_diamond`,
//!   `plot.style_histogram`, `plot.style_cross` — the dispatch-map string
//!   values from PYNE `plotting.py`.
//! - `timeframe.period`, `timeframe.multiplier`, and the eleven
//!   `timeframe.is*` / `timeframe.main_period` flags — `_period_flags` for
//!   D / W / M / 60 / 15S, read from `eval.Options.chart_timeframe`.
//! - `syminfo.prefix`, `syminfo.ticker` — chart symbol (`AAPL`,
//!   `NASDAQ:AAPL`) and explicit tickerid forms.
//! - `strategy.opentrades.capital_held` — open notional / leverage.
//!
//! Every probe runs through **both** surfaces — `eval.evalBarsWithOptions`
//! (interpreter) and `ir.run` (the shared `CallDyn` dispatch seam) — and the
//! two must agree value-for-value and column-for-column.
//!
//! Expected values are pinned against PYNE 0.7.6
//! `ast/evaluator/builtins/timeframe.py::_period_flags`,
//! `builtins/plotting.py::_plotting_builtin_map`, and
//! `builtins/strategy.py::StrategyState.capital_held`.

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

fn makeRegistry(alloc: std.mem.Allocator) !eval.BuiltinRegistry {
    var registry = eval.BuiltinRegistry.init();
    errdefer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);
    return registry;
}

fn runBoth(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    source: []const u8,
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

fn expectClean(run: *const Both) !void {
    for ([_][]const eval.EvalDiagnostic{ run.interp.output.diagnostics, run.ir_result.eval.output.diagnostics }) |diags| {
        for (diags) |diag| {
            std.debug.print("unexpected diagnostic: {s}\n", .{diag.message});
        }
        try testing.expectEqual(@as(usize, 0), diags.len);
    }
}

fn column(result: *const eval.Result, name: []const u8) ![]const Value {
    for (result.output.plots) |plot| {
        if (std.mem.eql(u8, plot.name, name)) return plot.values;
    }
    std.debug.print("missing plot column `{s}`\n", .{name});
    return error.MissingPlotColumn;
}

fn expectColumn(result: *const eval.Result, name: []const u8, expected: []const Value) !void {
    const got = try column(result, name);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got, 0..) |want, actual, index| {
        if (!Value.eql(want, actual)) {
            std.debug.print(
                "column `{s}`[{d}]: want {s}, got {s}\n",
                .{ name, index, want.typeName(), actual.typeName() },
            );
            return error.PlotMismatch;
        }
    }
}

fn expectSameColumns(a: *const eval.Result, b: *const eval.Result) !void {
    try testing.expectEqual(a.output.plots.len, b.output.plots.len);
    for (a.output.plots) |left| {
        const right = try column(b, left.name);
        try testing.expectEqual(left.values.len, right.len);
        for (left.values, right) |x, y| {
            if (!Value.eql(x, y)) {
                std.debug.print("surface mismatch in `{s}`\n", .{left.name});
                return error.SurfaceMismatch;
            }
        }
    }
}

fn expectSameValues(a: *const eval.Result, b: *const eval.Result) !void {
    try testing.expectEqual(a.output.bar_count, b.output.bar_count);
    try testing.expectEqual(a.output.values.len, b.output.values.len);
    for (a.output.values, b.output.values) |x, y| {
        if (!Value.eql(x, y)) return error.SurfaceValueMismatch;
    }
}

fn s(x: []const u8) Value {
    return .{ .string = x };
}

fn i(x: i64) Value {
    return .{ .int = x };
}

fn f(x: f64) Value {
    return .{ .float = x };
}

fn boolv(x: bool) Value {
    return .{ .bool = x };
}

test "E9c2 tail: plot.style_* values match PYNE on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source =
        \\plot(plot.style_line, "style_line")
        \\plot(plot.style_linebr, "style_linebr")
        \\plot(plot.style_stepline, "style_stepline")
        \\plot(plot.style_steplinebr, "style_steplinebr")
        \\plot(plot.style_stepline_diamond, "style_stepline_diamond")
        \\plot(plot.style_histogram, "style_histogram")
        \\plot(plot.style_cross, "style_cross")
    ;
    var run = try runBoth(alloc, &registry, source, .{});
    defer run.deinit();
    try expectClean(&run);

    const styles = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "style_line", .value = "style_line" },
        .{ .name = "style_linebr", .value = "style_linebr" },
        .{ .name = "style_stepline", .value = "style_stepline" },
        .{ .name = "style_steplinebr", .value = "style_steplinebr" },
        .{ .name = "style_stepline_diamond", .value = "style_stepline_diamond" },
        .{ .name = "style_histogram", .value = "style_histogram" },
        .{ .name = "style_cross", .value = "style_cross" },
    };
    for (styles) |style| {
        const expected = [_]Value{ s(style.value), s(style.value), s(style.value) };
        try expectColumn(&run.interp, style.name, &expected);
        try expectColumn(&run.ir_result.eval, style.name, &expected);
    }
    try expectSameColumns(&run.interp, &run.ir_result.eval);
    try expectSameValues(&run.interp, &run.ir_result.eval);
}

const TimeframeExpected = struct {
    period: []const u8,
    multiplier: i64,
    isseconds: bool,
    isinseconds: bool,
    isminutes: bool,
    ishours: bool,
    isintraday: bool,
    isdaily: bool,
    isweekly: bool,
    ismonthly: bool,
    isdwm: bool,
};

const timeframe_source =
    \\plot(timeframe.period, "period")
    \\plot(timeframe.main_period, "main_period")
    \\plot(timeframe.multiplier, "multiplier")
    \\plot(timeframe.isseconds, "isseconds")
    \\plot(timeframe.isinseconds, "isinseconds")
    \\plot(timeframe.isminutes, "isminutes")
    \\plot(timeframe.ishours, "ishours")
    \\plot(timeframe.isintraday, "isintraday")
    \\plot(timeframe.isdaily, "isdaily")
    \\plot(timeframe.isweekly, "isweekly")
    \\plot(timeframe.ismonthly, "ismonthly")
    \\plot(timeframe.isdwm, "isdwm")
;

fn checkTimeframe(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    tf: []const u8,
    expected: TimeframeExpected,
) !void {
    var run = try runBoth(alloc, registry, timeframe_source, .{ .chart_timeframe = tf });
    defer run.deinit();
    try expectClean(&run);

    const period = [_]Value{ s(expected.period), s(expected.period), s(expected.period) };
    const multiplier = [_]Value{ i(expected.multiplier), i(expected.multiplier), i(expected.multiplier) };
    const flags = [_]struct { name: []const u8, value: bool }{
        .{ .name = "isseconds", .value = expected.isseconds },
        .{ .name = "isinseconds", .value = expected.isinseconds },
        .{ .name = "isminutes", .value = expected.isminutes },
        .{ .name = "ishours", .value = expected.ishours },
        .{ .name = "isintraday", .value = expected.isintraday },
        .{ .name = "isdaily", .value = expected.isdaily },
        .{ .name = "isweekly", .value = expected.isweekly },
        .{ .name = "ismonthly", .value = expected.ismonthly },
        .{ .name = "isdwm", .value = expected.isdwm },
    };
    for ([_]*const eval.Result{ &run.interp, &run.ir_result.eval }) |surface| {
        try expectColumn(surface, "period", &period);
        try expectColumn(surface, "main_period", &period);
        try expectColumn(surface, "multiplier", &multiplier);
        for (flags) |flag| {
            const want = [_]Value{ boolv(flag.value), boolv(flag.value), boolv(flag.value) };
            try expectColumn(surface, flag.name, &want);
        }
    }
    try expectSameColumns(&run.interp, &run.ir_result.eval);
    try expectSameValues(&run.interp, &run.ir_result.eval);
}

test "E9c2 tail: timeframe flags for D/W/M/60/15S on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const cases = [_]struct { tf: []const u8, expected: TimeframeExpected }{
        .{ .tf = "D", .expected = .{
            .period = "D",
            .multiplier = 1,
            .isseconds = false,
            .isinseconds = false,
            .isminutes = false,
            .ishours = false,
            .isintraday = false,
            .isdaily = true,
            .isweekly = false,
            .ismonthly = false,
            .isdwm = true,
        } },
        .{ .tf = "W", .expected = .{
            .period = "W",
            .multiplier = 1,
            .isseconds = false,
            .isinseconds = false,
            .isminutes = false,
            .ishours = false,
            .isintraday = false,
            .isdaily = false,
            .isweekly = true,
            .ismonthly = false,
            .isdwm = true,
        } },
        .{ .tf = "M", .expected = .{
            .period = "M",
            .multiplier = 1,
            .isseconds = false,
            .isinseconds = false,
            .isminutes = false,
            .ishours = false,
            .isintraday = false,
            .isdaily = false,
            .isweekly = false,
            .ismonthly = true,
            .isdwm = true,
        } },
        .{ .tf = "60", .expected = .{
            .period = "60",
            .multiplier = 60,
            .isseconds = false,
            .isinseconds = false,
            .isminutes = false,
            .ishours = true,
            .isintraday = true,
            .isdaily = false,
            .isweekly = false,
            .ismonthly = false,
            .isdwm = false,
        } },
        .{ .tf = "15S", .expected = .{
            .period = "15S",
            .multiplier = 15,
            .isseconds = true,
            .isinseconds = true,
            .isminutes = false,
            .ishours = false,
            .isintraday = true,
            .isdaily = false,
            .isweekly = false,
            .ismonthly = false,
            .isdwm = false,
        } },
    };
    for (cases) |case| try checkTimeframe(alloc, &registry, case.tf, case.expected);
}

test "E9c2 tail: timeframe conversion and change helpers on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source =
        \\plot(timeframe.in_seconds(), "in_seconds_chart")
        \\plot(timeframe.in_seconds("D"), "in_seconds_d")
        \\plot(timeframe.in_seconds("15S"), "in_seconds_15s")
        \\plot(timeframe.from_seconds(90), "from_seconds_90")
        \\plot(timeframe.from_seconds(3600), "from_seconds_3600")
        \\plot(timeframe.from_seconds(86400), "from_seconds_86400")
        \\plot(timeframe.change("D"), "change_d")
        \\plot(timeframe.change("W"), "change_w")
        \\plot(timeframe.change(), "change_bare")
    ;
    // Bars are 2023-11-14/15/16 UTC: three days, one ISO week. Chart tf 60
    // makes the no-argument in_seconds() default 3600.
    var run = try runBoth(alloc, &registry, source, .{ .chart_timeframe = "60" });
    defer run.deinit();
    try expectClean(&run);

    const in_seconds_chart = [_]Value{ i(3600), i(3600), i(3600) };
    const in_seconds_d = [_]Value{ i(86400), i(86400), i(86400) };
    const in_seconds_15s = [_]Value{ i(15), i(15), i(15) };
    const from_seconds_90 = [_]Value{ s("1"), s("1"), s("1") };
    const from_seconds_3600 = [_]Value{ s("1H"), s("1H"), s("1H") };
    const from_seconds_86400 = [_]Value{ s("1D"), s("1D"), s("1D") };
    const change_d = [_]Value{ boolv(true), boolv(true), boolv(true) };
    const change_w = [_]Value{ boolv(true), boolv(false), boolv(false) };
    const change_bare = [_]Value{ boolv(false), boolv(false), boolv(false) };
    for ([_]*const eval.Result{ &run.interp, &run.ir_result.eval }) |surface| {
        try expectColumn(surface, "in_seconds_chart", &in_seconds_chart);
        try expectColumn(surface, "in_seconds_d", &in_seconds_d);
        try expectColumn(surface, "in_seconds_15s", &in_seconds_15s);
        try expectColumn(surface, "from_seconds_90", &from_seconds_90);
        try expectColumn(surface, "from_seconds_3600", &from_seconds_3600);
        try expectColumn(surface, "from_seconds_86400", &from_seconds_86400);
        try expectColumn(surface, "change_d", &change_d);
        try expectColumn(surface, "change_w", &change_w);
        try expectColumn(surface, "change_bare", &change_bare);
    }
    try expectSameColumns(&run.interp, &run.ir_result.eval);
    try expectSameValues(&run.interp, &run.ir_result.eval);
}

test "E9c2 tail: syminfo.prefix/ticker chart symbol and explicit tickerid on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source =
        \\plot(syminfo.prefix, "prefix")
        \\plot(syminfo.ticker, "ticker")
        \\plot(syminfo.prefix("NASDAQ:AAPL"), "prefix_arg")
        \\plot(syminfo.ticker("NASDAQ:AAPL"), "ticker_arg")
    ;
    const cases = [_]struct { symbol: []const u8, prefix: []const u8, ticker: []const u8 }{
        .{ .symbol = "AAPL", .prefix = "", .ticker = "AAPL" },
        .{ .symbol = "NASDAQ:AAPL", .prefix = "NASDAQ", .ticker = "AAPL" },
    };
    for (cases) |case| {
        var run = try runBoth(alloc, &registry, source, .{ .chart_symbol = case.symbol });
        defer run.deinit();
        try expectClean(&run);

        const prefix = [_]Value{ s(case.prefix), s(case.prefix), s(case.prefix) };
        const ticker = [_]Value{ s(case.ticker), s(case.ticker), s(case.ticker) };
        const prefix_arg = [_]Value{ s("NASDAQ"), s("NASDAQ"), s("NASDAQ") };
        const ticker_arg = [_]Value{ s("AAPL"), s("AAPL"), s("AAPL") };
        for ([_]*const eval.Result{ &run.interp, &run.ir_result.eval }) |surface| {
            try expectColumn(surface, "prefix", &prefix);
            try expectColumn(surface, "ticker", &ticker);
            try expectColumn(surface, "prefix_arg", &prefix_arg);
            try expectColumn(surface, "ticker_arg", &ticker_arg);
        }
        try expectSameColumns(&run.interp, &run.ir_result.eval);
        try expectSameValues(&run.interp, &run.ir_result.eval);
    }
}

test "E9c2 tail: strategy.opentrades.capital_held is open notional / leverage" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=2)
        \\plot(strategy.opentrades.capital_held, "ch")
    ;
    // Entry queued on bar 0 fills at bar 1's open (10) for qty 2:
    // notional 20, default leverage 1 -> capital held 20.
    {
        var run = try runBoth(alloc, &registry, source, .{});
        defer run.deinit();
        try expectClean(&run);
        const expected = [_]Value{ f(0), f(20), f(20) };
        try expectColumn(&run.interp, "ch", &expected);
        try expectColumn(&run.ir_result.eval, "ch", &expected);
        try expectSameColumns(&run.interp, &run.ir_result.eval);
        try expectSameValues(&run.interp, &run.ir_result.eval);
    }
    // Leverage 10 holds 10% of the notional: 20 / 10 = 2.
    {
        var run = try runBoth(alloc, &registry, source, .{ .strategy = .{ .leverage = 10 } });
        defer run.deinit();
        try expectClean(&run);
        const expected = [_]Value{ f(0), f(2), f(2) };
        try expectColumn(&run.interp, "ch", &expected);
        try expectColumn(&run.ir_result.eval, "ch", &expected);
        try expectSameColumns(&run.interp, &run.ir_result.eval);
        try expectSameValues(&run.interp, &run.ir_result.eval);
    }
}
