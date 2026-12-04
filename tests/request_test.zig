// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E3 — `request.*` provider seam on both surfaces.
//!
//! A deterministic in-memory provider supplies two symbols (`BTCUSD`,
//! `ETHUSD`) at two higher timeframes (`5`, `15`) plus one-minute bars for
//! `security_lower_tf`. No network, no I/O, no host clock.
//!
//! Every case is parsed once, run through `eval.evalBarsWithOptions` **and**
//! `ir.run` (the shared `CallDyn` dispatch seam), and compared value-for-value
//! on both surfaces. One green surface is not done (both-engines rule).

const std = @import("std");
const pyne = @import("pyne");

const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

const chart_base: i64 = 1_700_000_100; // multiple of 300 s and 900 s

fn makeChart() [10]eval.Bar {
    var out: [10]eval.Bar = undefined;
    for (&out, 0..) |*bar, i| {
        const f: f64 = @floatFromInt(i);
        bar.* = .{
            .open = 100 + f,
            .high = 200 + f,
            .low = 50 + f,
            .close = 150 + f,
            .volume = 1000 + f,
            .time = chart_base + @as(i64, @intCast(i)) * 60,
            .bar_index = @intCast(i),
        };
    }
    return out;
}

const chart = makeChart();

const btc_5m = [_]eval.Bar{
    .{ .open = 10, .high = 20, .low = 5, .close = 15, .volume = 100, .time = chart_base, .bar_index = 0 },
    .{ .open = 30, .high = 40, .low = 25, .close = 35, .volume = 200, .time = chart_base + 300, .bar_index = 1 },
};

const btc_15m = [_]eval.Bar{
    .{ .open = 50, .high = 60, .low = 45, .close = 55, .volume = 300, .time = chart_base, .bar_index = 0 },
    .{ .open = 70, .high = 80, .low = 65, .close = 75, .volume = 400, .time = chart_base + 900, .bar_index = 1 },
};

const eth_5m = [_]eval.Bar{
    .{ .open = 70, .high = 75, .low = 65, .close = 72, .volume = 500, .time = chart_base, .bar_index = 0 },
    .{ .open = 90, .high = 95, .low = 85, .close = 92, .volume = 600, .time = chart_base + 300, .bar_index = 1 },
};

const eth_15m = [_]eval.Bar{
    .{ .open = 100, .high = 110, .low = 95, .close = 105, .volume = 700, .time = chart_base, .bar_index = 0 },
};

fn makeOneMinute(comptime count: usize) [count]eval.Bar {
    var out: [count]eval.Bar = undefined;
    for (0..count) |j| {
        const f: f64 = @floatFromInt(j);
        out[j] = .{
            .open = 100 + f,
            .high = 110 + f,
            .low = 90 + f,
            .close = 10 + f,
            .volume = 1 + f,
            .time = chart_base + @as(i64, @intCast(j)) * 60,
            .bar_index = @intCast(j),
        };
    }
    return out;
}

const one_min = makeOneMinute(15);
const gappy_1m = makeOneMinute(10);

const Dataset = struct {
    symbol: []const u8,
    timeframe: []const u8,
    bars: []const eval.Bar,
};

const datasets = [_]Dataset{
    .{ .symbol = "BTCUSD", .timeframe = "5", .bars = &btc_5m },
    .{ .symbol = "BTCUSD", .timeframe = "15", .bars = &btc_15m },
    .{ .symbol = "ETHUSD", .timeframe = "5", .bars = &eth_5m },
    .{ .symbol = "ETHUSD", .timeframe = "15", .bars = &eth_15m },
    .{ .symbol = "BTCUSD", .timeframe = "1", .bars = &one_min },
    .{ .symbol = "GAPPY", .timeframe = "1", .bars = &gappy_1m },
};

/// Fixed-capacity copy of one provider-call string argument, taken while
/// the run arena is still alive, so tests can assert after the run returns.
const ParamBuf = struct {
    buf: [96]u8 = undefined,
    len: usize = 0,
    present: bool = false,

    fn set(self: *ParamBuf, text: ?[]const u8) void {
        const src = text orelse {
            self.len = 0;
            self.present = false;
            return;
        };
        const n = @min(src.len, self.buf.len);
        @memcpy(self.buf[0..n], src[0..n]);
        self.len = n;
        self.present = true;
    }

    fn value(self: *const ParamBuf) ?[]const u8 {
        if (!self.present) return null;
        return self.buf[0..self.len];
    }
};

/// What the fundamental hook last saw. Reset by assigning `.{}`.
const RecordedFundamental = struct {
    kind: pyne.request.FundamentalKind = .dividends,
    symbol: ParamBuf = .{},
    financial_id: ParamBuf = .{},
    period: ParamBuf = .{},
    column: ParamBuf = .{},
    indicator_code: ParamBuf = .{},
    from_currency: ParamBuf = .{},
    to_currency: ParamBuf = .{},
    currency: ParamBuf = .{},
    calls: usize = 0,
};

const footprint_rows_fixture = [_]pyne.request.FootprintRow{
    .{ .up_price = 101.5, .down_price = 101.0, .buy_volume = 30, .sell_volume = 40 },
    .{ .up_price = 102.5, .down_price = 102.0, .buy_volume = 10, .sell_volume = 20 },
};

const MockProvider = struct {
    /// Scalar the fundamental hook reports; `null` models "provider has no data".
    fundamental_result: ?f64 = 77.5,
    /// Rows the footprint hook reports; `&.{}` yields na, `null` models a hook
    /// with no data for this bar.
    footprint_rows: ?[]const pyne.request.FootprintRow = &footprint_rows_fixture,

    fundamental_recorded: RecordedFundamental = .{},
    footprint_num_ticks: i64 = 0,
    footprint_va: f64 = 0.0,
    footprint_symbol: ParamBuf = .{},
    footprint_calls: usize = 0,

    fn provider(self: *MockProvider) pyne.request.RequestProvider {
        return .{
            .ptr = self,
            .security_bars = securityBars,
            .fundamental = fundamental,
            .footprint = footprint,
        };
    }

    fn fundamental(
        ptr: *anyopaque,
        kind: pyne.request.FundamentalKind,
        symbol: []const u8,
        params: pyne.request.FundamentalParams,
    ) eval.EvalError!?f64 {
        const self: *MockProvider = @ptrCast(@alignCast(ptr));
        const rec = &self.fundamental_recorded;
        rec.kind = kind;
        rec.symbol.set(symbol);
        rec.financial_id.set(params.financial_id);
        rec.period.set(params.period);
        rec.column.set(params.column);
        rec.indicator_code.set(params.indicator_code);
        rec.from_currency.set(params.from_currency);
        rec.to_currency.set(params.to_currency);
        rec.currency.set(params.currency);
        rec.calls += 1;
        return self.fundamental_result;
    }

    fn footprint(
        ptr: *anyopaque,
        alloc: std.mem.Allocator,
        req: pyne.request.FootprintRequest,
    ) eval.EvalError!?[]const pyne.request.FootprintRow {
        _ = alloc;
        const self: *MockProvider = @ptrCast(@alignCast(ptr));
        self.footprint_num_ticks = req.num_ticks;
        self.footprint_va = req.va_percentage;
        self.footprint_symbol.set(req.symbol);
        self.footprint_calls += 1;
        return self.footprint_rows;
    }

    fn securityBars(
        ptr: *anyopaque,
        alloc: std.mem.Allocator,
        symbol: []const u8,
        timeframe: []const u8,
    ) eval.EvalError!?[]const eval.Bar {
        _ = alloc;
        const self: *MockProvider = @ptrCast(@alignCast(ptr));
        for (datasets) |dataset| {
            if (std.ascii.eqlIgnoreCase(dataset.symbol, symbol) and
                std.ascii.eqlIgnoreCase(dataset.timeframe, timeframe))
            {
                return dataset.bars;
            }
        }
        _ = self;
        return null;
    }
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

fn runBothWithBars(
    alloc: std.mem.Allocator,
    source: []const u8,
    bars: []const eval.Bar,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) !Both {
    const script_src = try std.fmt.allocPrint(alloc, "{s}\n", .{source});
    defer alloc.free(script_src);
    var parsed = try pyne.parser.parse(alloc, script_src);
    errdefer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    var interp = try eval.evalBarsWithOptions(alloc, parsed.script, bars, registry, options);
    errdefer interp.deinit();
    const ir_result = try ir.run(alloc, parsed.script, bars, registry, options);
    return .{ .parsed = parsed, .interp = interp, .ir_result = ir_result };
}

fn runBoth(
    alloc: std.mem.Allocator,
    source: []const u8,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) !Both {
    return runBothWithBars(alloc, source, &chart, registry, options);
}

fn expectValues(expected: []const Value, actual: []const Value) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        if (!Value.eql(want, got)) {
            if (want == .tuple and got == .tuple) {
                std.debug.print("tuple mismatch: want len {d}, got len {d}\n", .{ want.tuple.len, got.tuple.len });
                const common = @min(want.tuple.len, got.tuple.len);
                for (want.tuple[0..common], got.tuple[0..common]) |w, g| {
                    std.debug.print("  want {s} {any}, got {s} {any}\n", .{ w.typeName(), w, g.typeName(), g });
                }
            }
            std.debug.print("value mismatch: want {s}, got {s}\n", .{ want.typeName(), got.typeName() });
            return error.TestUnexpectedResult;
        }
    }
}

fn checkWithBars(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    source: []const u8,
    bars: []const eval.Bar,
    expected: []const Value,
    expected_diagnostics: usize,
    options: eval.Options,
) !void {
    var run = try runBothWithBars(alloc, source, bars, registry, options);
    defer run.deinit();

    if (run.interp.output.diagnostics.len != expected_diagnostics) {
        for (run.interp.output.diagnostics) |diag| {
            std.debug.print("{s}: interpreter diagnostic: {s}\n", .{ source, diag.message });
        }
    }
    try testing.expectEqual(expected_diagnostics, run.interp.output.diagnostics.len);
    try testing.expectEqual(expected_diagnostics, run.ir_result.eval.output.diagnostics.len);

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

fn check(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    source: []const u8,
    expected: []const Value,
    options: eval.Options,
) !void {
    try checkWithBars(alloc, registry, source, &chart, expected, 0, options);
}

fn fillFloats(out: []Value, values: []const f64) void {
    for (out, values) |*slot, value| slot.* = .{ .float = value };
}

fn fillNa(out: []Value) void {
    for (out) |*slot| slot.* = .na;
}

fn providerOptions(mock: *MockProvider) eval.Options {
    return .{
        .request_provider = mock.provider(),
        .chart_symbol = "AAPL",
        .chart_timeframe = "1",
    };
}

test "E3 request.security: same-symbol chart-timeframe passthrough" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{};
    const options = providerOptions(&mock);

    var expected: [10]Value = undefined;
    for (0..10) |i| expected[i] = .{ .float = 150 + @as(f64, @floatFromInt(i)) };
    try check(alloc, &registry, "request.security('AAPL', '1', 'close')", &expected, options);

    for (0..10) |i| expected[i] = .{ .float = 200 + @as(f64, @floatFromInt(i)) };
    try check(alloc, &registry, "request.security('AAPL', '', 'high')", &expected, options);

    // A pre-evaluated chart expression passes through at the chart timeframe.
    for (0..10) |i| expected[i] = .{ .float = 150 + @as(f64, @floatFromInt(i)) };
    try check(alloc, &registry, "request.security('AAPL', '1', close)", &expected, options);

    // `EXCHANGE:TICKER` tails still identify the chart symbol.
    for (0..10) |i| expected[i] = .{ .float = 100 + @as(f64, @floatFromInt(i)) };
    try check(alloc, &registry, "request.security('NASDAQ:AAPL', '1', 'open')", &expected, options);
}

test "E3 request.security: foreign 5m gaps and lookahead alignment" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{};
    const options = providerOptions(&mock);
    var expected: [10]Value = undefined;

    // lookahead_off: the first 5m bucket completes only at chart bar 5.
    fillNa(&expected);
    for (5..10) |i| expected[i] = .{ .float = 15 };
    try check(alloc, &registry, "request.security('BTCUSD', '5', 'close')", &expected, options);

    // lookahead_on: each bucket's final value is visible from its first bar.
    for (0..5) |i| expected[i] = .{ .float = 15 };
    for (5..10) |i| expected[i] = .{ .float = 35 };
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '5', 'close', gaps=false, lookahead=true)",
        &expected,
        options,
    );

    // gaps_on + lookahead_off: value only on the first chart bar of the new bucket.
    fillNa(&expected);
    expected[5] = .{ .float = 15 };
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '5', 'close', gaps=true, lookahead=false)",
        &expected,
        options,
    );
    // Positional gaps/lookahead arguments are the same call.
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '5', 'close', true, false)",
        &expected,
        options,
    );

    // gaps_on + lookahead_on: values on forming-bucket starts, including bar 0.
    fillNa(&expected);
    expected[0] = .{ .float = 15 };
    expected[5] = .{ .float = 35 };
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '5', 'close', gaps=true, lookahead=true)",
        &expected,
        options,
    );
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '5', 'close', true, true)",
        &expected,
        options,
    );
}

test "E3 request.security: 15m bucket and time field" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{};
    const options = providerOptions(&mock);
    var expected: [10]Value = undefined;

    // All ten chart bars are inside the first 15m bucket; it never completes.
    fillNa(&expected);
    try check(alloc, &registry, "request.security('BTCUSD', '15', 'close')", &expected, options);

    // lookahead_on sees the bucket's final close from bar 0.
    for (&expected) |*slot| slot.* = .{ .float = 55 };
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '15', 'close', lookahead=true)",
        &expected,
        options,
    );

    // gaps_on + lookahead_on keeps only the bucket start.
    fillNa(&expected);
    expected[0] = .{ .float = 55 };
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '15', 'close', gaps=true, lookahead=true)",
        &expected,
        options,
    );

    // The second symbol has its own 15m dataset at the same timeframe.
    for (&expected) |*slot| slot.* = .{ .float = 105 };
    try check(
        alloc,
        &registry,
        "request.security('ETHUSD', '15', 'close', lookahead=true)",
        &expected,
        options,
    );

    // `time` is the bucket's epoch-seconds start.
    for (0..5) |i| expected[i] = .{ .float = @floatFromInt(chart_base) };
    for (5..10) |i| expected[i] = .{ .float = @floatFromInt(chart_base + 300) };
    try check(
        alloc,
        &registry,
        "request.security('BTCUSD', '5', 'time', lookahead=true)",
        &expected,
        options,
    );
}

test "E3 request.security: symbol and field selection" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{};
    const options = providerOptions(&mock);
    var expected: [10]Value = undefined;

    // lookahead_off sees the last *completed* bucket: bucket 0's open.
    fillNa(&expected);
    for (5..10) |i| expected[i] = .{ .float = 70 };
    try check(alloc, &registry, "request.security('ETHUSD', '5', 'open')", &expected, options);

    for (0..5) |i| expected[i] = .{ .float = 75 }; // ETH 5m bucket 0 high
    for (5..10) |i| expected[i] = .{ .float = 95 }; // ETH 5m bucket 1 high
    try check(
        alloc,
        &registry,
        "request.security('ETHUSD', '5', 'high', lookahead=true)",
        &expected,
        options,
    );

    // Derived fields use the provider bucket aggregate.
    for (0..5) |i| expected[i] = .{ .float = (75.0 + 65.0) * 0.5 };
    for (5..10) |i| expected[i] = .{ .float = (95.0 + 85.0) * 0.5 };
    try check(
        alloc,
        &registry,
        "request.security('ETHUSD', '5', 'hl2', lookahead=true)",
        &expected,
        options,
    );
}

test "E3 request.security: no provider is honest na" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var expected: [10]Value = undefined;
    fillNa(&expected);
    try check(alloc, &registry, "request.security('BTCUSD', '5', 'close')", &expected, .{
        .chart_symbol = "AAPL",
        .chart_timeframe = "1",
    });

    // Foreign pre-evaluated expressions are never chart values.
    try check(alloc, &registry, "request.security('BTCUSD', '5', close)", &expected, .{
        .chart_symbol = "AAPL",
        .chart_timeframe = "1",
    });

    // Same-symbol chart-timeframe passthrough is host chart data, not a
    // provider request: it stays correct with no provider wired.
    for (0..10) |i| expected[i] = .{ .float = 150 + @as(f64, @floatFromInt(i)) };
    try check(alloc, &registry, "request.security('AAPL', '1', 'close')", &expected, .{});
}

test "E3 request.security: unknown field is a diagnostic, not a silent close" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{};
    const options = providerOptions(&mock);
    var expected: [10]Value = undefined;
    fillNa(&expected);
    try checkWithBars(
        alloc,
        &registry,
        "request.security('AAPL', '1', 'not_a_field')",
        &chart,
        &expected,
        1,
        options,
    );
}

test "E3 request.seed: deterministic across surfaces and runs" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{};
    const options = providerOptions(&mock);

    const source = "request.seed(7)\nmath.random()";
    var first = try runBoth(alloc, source, &registry, options);
    defer first.deinit();
    var second = try runBoth(alloc, source, &registry, options);
    defer second.deinit();

    try testing.expectEqual(@as(usize, 10), first.interp.output.values.len);
    for (first.interp.output.values) |value| {
        try testing.expect(value == .float);
        try testing.expect(Value.eql(value, first.interp.output.values[0]));
    }
    try expectValues(first.interp.output.values, second.interp.output.values);
    try expectValues(first.interp.output.values, first.ir_result.eval.output.values);

    var other = try runBoth(alloc, "request.seed(8)\nmath.random()", &registry, options);
    defer other.deinit();
    try testing.expect(!Value.eql(first.interp.output.values[0], other.interp.output.values[0]));

    // request.seed itself returns na.
    var expected: [10]Value = undefined;
    fillNa(&expected);
    try check(alloc, &registry, "request.seed(7)", &expected, options);

    // An omitted seed is PYNE's `0`, not an error or the run default.
    var defaulted = try runBoth(alloc, "request.seed()\nmath.random()", &registry, options);
    defer defaulted.deinit();
    var zeroed = try runBoth(alloc, "request.seed(0)\nmath.random()", &registry, options);
    defer zeroed.deinit();
    try expectValues(defaulted.interp.output.values, zeroed.interp.output.values);
    try expectValues(defaulted.interp.output.values, defaulted.ir_result.eval.output.values);
}

test "E3 request.security_lower_tf: per-chart-bar arrays" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{};
    const options = eval.Options{
        .request_provider = mock.provider(),
        .chart_symbol = "AAPL",
        .chart_timeframe = "5",
    };

    const five_min = [_]eval.Bar{
        .{ .open = 1, .high = 2, .low = 1, .close = 1, .volume = 1, .time = chart_base, .bar_index = 0 },
        .{ .open = 2, .high = 3, .low = 2, .close = 2, .volume = 2, .time = chart_base + 300, .bar_index = 1 },
        .{ .open = 3, .high = 4, .low = 3, .close = 3, .volume = 3, .time = chart_base + 600, .bar_index = 2 },
    };

    // 15 one-minute provider bars: 5 in each chart bucket.
    var expected: [3]Value = undefined;
    var bucket0: [5]Value = undefined;
    var bucket1: [5]Value = undefined;
    var bucket2: [5]Value = undefined;
    fillFloats(&bucket0, &.{ 10, 11, 12, 13, 14 });
    fillFloats(&bucket1, &.{ 15, 16, 17, 18, 19 });
    fillFloats(&bucket2, &.{ 20, 21, 22, 23, 24 });
    expected[0] = .{ .tuple = &bucket0 };
    expected[1] = .{ .tuple = &bucket1 };
    expected[2] = .{ .tuple = &bucket2 };
    try checkWithBars(
        alloc,
        &registry,
        "request.security_lower_tf('BTCUSD', '1', 'close')",
        &five_min,
        &expected,
        0,
        options,
    );

    var open0: [5]Value = undefined;
    var open1: [5]Value = undefined;
    var open2: [5]Value = undefined;
    fillFloats(&open0, &.{ 100, 101, 102, 103, 104 });
    fillFloats(&open1, &.{ 105, 106, 107, 108, 109 });
    fillFloats(&open2, &.{ 110, 111, 112, 113, 114 });
    expected[0] = .{ .tuple = &open0 };
    expected[1] = .{ .tuple = &open1 };
    expected[2] = .{ .tuple = &open2 };
    try checkWithBars(
        alloc,
        &registry,
        "request.security_lower_tf('BTCUSD', '1', 'open')",
        &five_min,
        &expected,
        0,
        options,
    );

    // GAPPY has no bars in the last chart interval: an empty tuple, not na.
    var empty: [0]Value = .{};
    expected[0] = .{ .tuple = &bucket0 };
    expected[1] = .{ .tuple = &bucket1 };
    expected[2] = .{ .tuple = &empty };
    try checkWithBars(
        alloc,
        &registry,
        "request.security_lower_tf('GAPPY', '1', 'close')",
        &five_min,
        &expected,
        0,
        options,
    );

    // No provider: na, not an empty array.
    var na_expected: [3]Value = undefined;
    fillNa(&na_expected);
    try checkWithBars(
        alloc,
        &registry,
        "request.security_lower_tf('BTCUSD', '1', 'close')",
        &five_min,
        &na_expected,
        0,
        .{ .chart_symbol = "AAPL", .chart_timeframe = "5" },
    );
}

// ---------------------------------------------------------------------------
// E3b — request fundamentals and footprint
// ---------------------------------------------------------------------------

fn expectNaBars(expected: []Value) void {
    for (expected) |*slot| slot.* = .na;
}

fn expectFloatBars(expected: []Value, value: f64) void {
    for (expected) |*slot| slot.* = .{ .float = value };
}

fn expectOptStr(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected == null or actual == null) {
        try testing.expectEqual(expected, actual);
        return;
    }
    try testing.expectEqualStrings(expected.?, actual.?);
}

test "E3b fundamentals: PYNE default arguments reach the hook unchanged" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{ .fundamental_result = 77.5 };
    const options = providerOptions(&mock);
    var expected: [10]Value = undefined;
    expectFloatBars(&expected, 77.5);

    try check(alloc, &registry, "request.dividends()", &expected, options);
    try testing.expectEqual(pyne.request.FundamentalKind.dividends, mock.fundamental_recorded.kind);
    try expectOptStr("AAPL", mock.fundamental_recorded.symbol.value());
    try expectOptStr(null, mock.fundamental_recorded.currency.value());

    try check(alloc, &registry, "request.earnings()", &expected, options);
    try testing.expectEqual(pyne.request.FundamentalKind.earnings, mock.fundamental_recorded.kind);
    try expectOptStr("AAPL", mock.fundamental_recorded.symbol.value());

    try check(alloc, &registry, "request.splits()", &expected, options);
    try testing.expectEqual(pyne.request.FundamentalKind.splits, mock.fundamental_recorded.kind);
    try expectOptStr("AAPL", mock.fundamental_recorded.symbol.value());

    try check(alloc, &registry, "request.financial()", &expected, options);
    try testing.expectEqual(pyne.request.FundamentalKind.financial, mock.fundamental_recorded.kind);
    try expectOptStr("AAPL", mock.fundamental_recorded.symbol.value());
    try expectOptStr("REVENUE", mock.fundamental_recorded.financial_id.value());
    try expectOptStr("FY", mock.fundamental_recorded.period.value());

    try check(alloc, &registry, "request.quandl()", &expected, options);
    try testing.expectEqual(pyne.request.FundamentalKind.quandl, mock.fundamental_recorded.kind);
    try expectOptStr("EIA/PET_RWTC_D", mock.fundamental_recorded.symbol.value());
    try expectOptStr("Value", mock.fundamental_recorded.column.value());

    try check(alloc, &registry, "request.economic()", &expected, options);
    try testing.expectEqual(pyne.request.FundamentalKind.economic, mock.fundamental_recorded.kind);
    try expectOptStr("US", mock.fundamental_recorded.symbol.value());
    try expectOptStr("UNRATE", mock.fundamental_recorded.indicator_code.value());

    try check(alloc, &registry, "request.currency_rate()", &expected, options);
    try testing.expectEqual(pyne.request.FundamentalKind.currency_rate, mock.fundamental_recorded.kind);
    try expectOptStr("USD/EUR", mock.fundamental_recorded.symbol.value());
    try expectOptStr("USD", mock.fundamental_recorded.from_currency.value());
    try expectOptStr("EUR", mock.fundamental_recorded.to_currency.value());
}

test "E3b fundamentals: named and positional arguments reach the hook" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var mock = MockProvider{ .fundamental_result = 12.5 };
    const options = providerOptions(&mock);
    var expected: [10]Value = undefined;
    expectFloatBars(&expected, 12.5);

    // currency_rate: the pair is upper-cased and slash-joined; both legs are
    // upper-cased in the params, too.
    try check(alloc, &registry, "request.currency_rate('usd', 'jpy')", &expected, options);
    try expectOptStr("USD/JPY", mock.fundamental_recorded.symbol.value());
    try expectOptStr("USD", mock.fundamental_recorded.from_currency.value());
    try expectOptStr("JPY", mock.fundamental_recorded.to_currency.value());

    try check(alloc, &registry, "request.currency_rate(from_currency='eur', to_currency='gbp')", &expected, options);
    try expectOptStr("EUR/GBP", mock.fundamental_recorded.symbol.value());
    try expectOptStr("EUR", mock.fundamental_recorded.from_currency.value());
    try expectOptStr("GBP", mock.fundamental_recorded.to_currency.value());

    // Only the from leg given: to_currency keeps PYNE's default.
    try check(alloc, &registry, "request.currency_rate('gbp')", &expected, options);
    try expectOptStr("GBP/EUR", mock.fundamental_recorded.symbol.value());
    try expectOptStr("GBP", mock.fundamental_recorded.from_currency.value());
    try expectOptStr("EUR", mock.fundamental_recorded.to_currency.value());

    // financial: positional order (symbol, financial_id, period).
    try check(alloc, &registry, "request.financial('msft', 'gross_profit', 'fq')", &expected, options);
    try expectOptStr("MSFT", mock.fundamental_recorded.symbol.value());
    try expectOptStr("gross_profit", mock.fundamental_recorded.financial_id.value());
    try expectOptStr("fq", mock.fundamental_recorded.period.value());

    // financial: named args in any order; omitted financial_id keeps the default.
    try check(alloc, &registry, "request.financial('msft', period='FQ')", &expected, options);
    try expectOptStr("REVENUE", mock.fundamental_recorded.financial_id.value());
    try expectOptStr("FQ", mock.fundamental_recorded.period.value());

    // quandl: the code is upper-cased like a symbol, the column is verbatim.
    try check(alloc, &registry, "request.quandl('wiki/aapl')", &expected, options);
    try expectOptStr("WIKI/AAPL", mock.fundamental_recorded.symbol.value());
    try expectOptStr("Value", mock.fundamental_recorded.column.value());

    try check(alloc, &registry, "request.quandl('norse/crypto', column='AdjClose')", &expected, options);
    try expectOptStr("NORSE/CRYPTO", mock.fundamental_recorded.symbol.value());
    try expectOptStr("AdjClose", mock.fundamental_recorded.column.value());

    // economic: country upper-cased, indicator verbatim.
    try check(alloc, &registry, "request.economic('de', 'gdp')", &expected, options);
    try expectOptStr("DE", mock.fundamental_recorded.symbol.value());
    try expectOptStr("gdp", mock.fundamental_recorded.indicator_code.value());

    try check(alloc, &registry, "request.economic(country='jp', indicator_code='CPI')", &expected, options);
    try expectOptStr("JP", mock.fundamental_recorded.symbol.value());
    try expectOptStr("CPI", mock.fundamental_recorded.indicator_code.value());

    // earnings / splits: optional currency passes through, positional and named.
    try check(alloc, &registry, "request.earnings('tsla', 'USD')", &expected, options);
    try expectOptStr("TSLA", mock.fundamental_recorded.symbol.value());
    try expectOptStr("USD", mock.fundamental_recorded.currency.value());

    try check(alloc, &registry, "request.splits('tsla', currency='usd')", &expected, options);
    try expectOptStr("TSLA", mock.fundamental_recorded.symbol.value());
    try expectOptStr("usd", mock.fundamental_recorded.currency.value());

    // dividends: named currency.
    try check(alloc, &registry, "request.dividends('brk', currency='EUR')", &expected, options);
    try expectOptStr("BRK", mock.fundamental_recorded.symbol.value());
    try expectOptStr("EUR", mock.fundamental_recorded.currency.value());
}

test "E3b: no provider resolves all eight requests to na" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    const options = eval.Options{ .chart_symbol = "AAPL", .chart_timeframe = "1" };
    var expected: [10]Value = undefined;
    expectNaBars(&expected);

    const sources = [_][]const u8{
        "request.dividends()",
        "request.earnings()",
        "request.splits()",
        "request.financial()",
        "request.quandl()",
        "request.economic()",
        "request.currency_rate()",
        "request.footprint()",
    };
    for (sources) |source| {
        try check(alloc, &registry, source, &expected, options);
    }
}

test "E3b: a provider hook reporting no data yields na" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var expected: [10]Value = undefined;
    expectNaBars(&expected);

    // Fundamental hook present but answering "no data".
    var null_mock = MockProvider{ .fundamental_result = null };
    const null_options = providerOptions(&null_mock);
    for ([_][]const u8{
        "request.dividends()",
        "request.earnings()",
        "request.splits()",
        "request.financial()",
        "request.quandl()",
        "request.economic()",
        "request.currency_rate()",
    }) |source| {
        try check(alloc, &registry, source, &expected, null_options);
    }

    // Footprint hook present but answering "no data this bar".
    var no_footprint = MockProvider{ .footprint_rows = null };
    try check(alloc, &registry, "request.footprint(20)", &expected, providerOptions(&no_footprint));

    // Footprint hook answering with an empty row set.
    var empty_rows = MockProvider{ .footprint_rows = &.{} };
    try check(alloc, &registry, "request.footprint(20)", &expected, providerOptions(&empty_rows));
}

test "E3b footprint: provider rows surface as a footprint value" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    const want_rows = [_]pyne.value.VolumeRow{
        .{ .up_price = 101.5, .down_price = 101.0, .buy_volume = 30, .sell_volume = 40 },
        .{ .up_price = 102.5, .down_price = 102.0, .buy_volume = 10, .sell_volume = 20 },
    };
    // POC row 0 (total 70 > 30); VA at any percentage >= the largest row's
    // share of the total (row 0 alone carries 70% at va = 70) collapses to
    // row 0; below that it is {row0} too (nearest larger share). Aggregates
    // are sums, delta = buy - sell.
    const buildExpected = struct {
        fn build(num_ticks: i64, va_percentage: f64, rows: []const pyne.value.VolumeRow) pyne.value.Footprint {
            return .{
                .num_ticks = num_ticks,
                .va_percentage = va_percentage,
                .rows = rows,
                .buy_volume = 40,
                .sell_volume = 60,
                .delta = -20,
                .total_volume = 100,
                .poc = 0,
                .vah = 0,
                .val = 0,
            };
        }
    }.build;

    // Default arguments: num_ticks PYNE default 100, va_percentage 70, chart symbol.
    // `check` runs both surfaces over 10 bars, so the hook sees 20 calls.
    {
        var mock = MockProvider{};
        const fp = buildExpected(100, 70.0, &want_rows);
        const want: Value = .{ .footprint = &fp };
        var expected: [10]Value = undefined;
        for (&expected) |*slot| slot.* = want;
        try check(alloc, &registry, "request.footprint()", &expected, providerOptions(&mock));
        try testing.expectEqual(@as(i64, 100), mock.footprint_num_ticks);
        try testing.expectEqual(@as(f64, 70.0), mock.footprint_va);
        try expectOptStr("AAPL", mock.footprint_symbol.value());
        try testing.expectEqual(@as(usize, 20), mock.footprint_calls);
    }

    // Explicit num_ticks and va_percentage reach the hook; symbol is upper-cased.
    {
        var mock = MockProvider{};
        const fp = buildExpected(24, 60.0, &want_rows);
        const want: Value = .{ .footprint = &fp };
        var expected: [10]Value = undefined;
        for (&expected) |*slot| slot.* = want;
        try check(alloc, &registry, "request.footprint(24, 60.0, 'btcusd')", &expected, providerOptions(&mock));
        try testing.expectEqual(@as(i64, 24), mock.footprint_num_ticks);
        try testing.expectEqual(@as(f64, 60.0), mock.footprint_va);
        try expectOptStr("BTCUSD", mock.footprint_symbol.value());
    }

    // Named arguments, any order.
    {
        var mock = MockProvider{};
        const fp = buildExpected(8, 25.5, &want_rows);
        const want: Value = .{ .footprint = &fp };
        var expected: [10]Value = undefined;
        for (&expected) |*slot| slot.* = want;
        try check(
            alloc,
            &registry,
            "request.footprint(symbol='ETHUSD', va_percentage=25.5, num_ticks=8)",
            &expected,
            providerOptions(&mock),
        );
        try testing.expectEqual(@as(i64, 8), mock.footprint_num_ticks);
        try testing.expectEqual(@as(f64, 25.5), mock.footprint_va);
        try expectOptStr("ETHUSD", mock.footprint_symbol.value());
    }

    // va_percentage is clamped to [0, 100] (PYNE clamps too).
    {
        var mock = MockProvider{};
        const fp = buildExpected(10, 100.0, &want_rows);
        const want: Value = .{ .footprint = &fp };
        var expected: [10]Value = undefined;
        for (&expected) |*slot| slot.* = want;
        try check(alloc, &registry, "request.footprint(10, 150.0)", &expected, providerOptions(&mock));
        try testing.expectEqual(@as(f64, 100.0), mock.footprint_va);
    }
    {
        var mock = MockProvider{};
        const fp = buildExpected(10, 0.0, &want_rows);
        const want: Value = .{ .footprint = &fp };
        var expected: [10]Value = undefined;
        for (&expected) |*slot| slot.* = want;
        try check(alloc, &registry, "request.footprint(10, -5.0)", &expected, providerOptions(&mock));
        try testing.expectEqual(@as(f64, 0.0), mock.footprint_va);
    }

    // An explicit na va_percentage falls back to PYNE's default of 70.
    {
        var mock = MockProvider{};
        const fp = buildExpected(10, 70.0, &want_rows);
        const want: Value = .{ .footprint = &fp };
        var expected: [10]Value = undefined;
        for (&expected) |*slot| slot.* = want;
        try check(alloc, &registry, "request.footprint(10, na)", &expected, providerOptions(&mock));
        try testing.expectEqual(@as(f64, 70.0), mock.footprint_va);
    }
}

test "E3b footprint: invalid num_ticks is na with exactly one diagnostic" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var expected: [10]Value = undefined;
    expectNaBars(&expected);

    for ([_][]const u8{
        "request.footprint(0)",
        "request.footprint(2.5)",
        "request.footprint(1001)",
    }) |source| {
        var mock = MockProvider{};
        const options = providerOptions(&mock);
        try checkWithBars(alloc, &registry, source, &chart, &expected, 1, options);
        // The provider is never asked for the invalid ladder.
        try testing.expectEqual(@as(usize, 0), mock.footprint_calls);
    }
}
