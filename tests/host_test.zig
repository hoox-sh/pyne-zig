// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E8a — host-adjacent builtins: `ticker.*`, `alert` + `alert.freq_*`, `log.*`.
//! E8b — `footprint.*` / `volume_row.*` against a deterministic mock provider.
//!
//! Every expected value is generated from PYNE 0.7.6, not guessed:
//!
//! - `ticker.*` strings come from `pynescript.ast.helper.literal_eval` on the
//!   exact expression (PYNE returns `TickerInfo`; the expectation is
//!   `str(TickerInfo)`).
//! - `alert` / `log.*` records come from `NodeLiteralEvaluator` evaluating the
//!   same script once per bar with `bar_index`/`time`/OHLCV injected, then
//!   `get_triggered_alerts()` and `logging.get_logger().get_logs()`.
//!
//! The table is run through **both** surfaces (`eval.evalBarsWithOptions` and
//! `ir.run`) with the production registry; each surface is compared with the
//! PYNE expectation and the two surfaces are compared record-for-record.
//!
//! Documented engine divergences (see `docs/port/PARITY.md`): ticker metadata
//! has no carrier (only `str(TickerInfo)` is observable), alerts are recorded
//! rather than delivered, logs are recorded rather than written, and the
//! engine has no `barstate` so every bar is treated as confirmed (PYNE's
//! no-barstate default).

const std = @import("std");
const pyne = @import("pyne");

const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

const Both = struct {
    parsed: pyne.parser.ParseResult,
    interp: eval.Result,
    ir_run: ir.Result,

    fn deinit(self: *Both) void {
        self.ir_run.deinit();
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

fn runBothOptions(
    alloc: std.mem.Allocator,
    source: []const u8,
    bars: []const eval.Bar,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) !Both {
    var parsed = try pyne.parser.parse(alloc, source);
    errdefer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    const interp = try eval.evalBarsWithOptions(alloc, parsed.script, bars, registry, options);
    var interp_owner = interp;
    errdefer interp_owner.deinit();
    const ir_run = try ir.run(alloc, parsed.script, bars, registry, options);
    return .{ .parsed = parsed, .interp = interp_owner, .ir_run = ir_run };
}

fn runBoth(
    alloc: std.mem.Allocator,
    source: []const u8,
    bars: []const eval.Bar,
    registry: *const eval.BuiltinRegistry,
) !Both {
    return runBothOptions(alloc, source, bars, registry, .{});
}

fn threeBars() [3]eval.Bar {
    return .{
        .{ .open = 99.0, .high = 101.0, .low = 98.0, .close = 100.0, .volume = 1000.0, .time = 1_000, .bar_index = 0 },
        .{ .open = 100.5, .high = 102.0, .low = 100.0, .close = 101.5, .volume = 1100.0, .time = 2_000, .bar_index = 1 },
        .{ .open = 101.0, .high = 103.0, .low = 100.5, .close = 102.0, .volume = 1200.0, .time = 3_000, .bar_index = 2 },
    };
}

fn oneBar() [1]eval.Bar {
    return .{.{ .open = 99.0, .high = 101.0, .low = 98.0, .close = 100.0, .volume = 1000.0, .time = 1_000, .bar_index = 7 }};
}

fn expectStringValues(values: []const Value, want: []const u8) !void {
    try testing.expect(values.len > 0);
    for (values) |value| {
        if (value != .string) {
            std.debug.print("expected string {s}, got {s}\n", .{ want, value.typeName() });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqualStrings(want, value.string);
    }
}

fn expectAlertsEqual(a: []const eval.AlertRecord, b: []const eval.AlertRecord) !void {
    try testing.expectEqual(a.len, b.len);
    for (a, b) |left, right| {
        try testing.expectEqual(left.kind, right.kind);
        try testing.expectEqual(left.bar_index, right.bar_index);
        try testing.expectEqualStrings(left.message, right.message);
        try testing.expectEqualStrings(left.freq, right.freq);
    }
}

fn expectLogsEqual(a: []const eval.LogRecord, b: []const eval.LogRecord) !void {
    try testing.expectEqual(a.len, b.len);
    for (a, b) |left, right| {
        try testing.expectEqual(left.level, right.level);
        try testing.expectEqual(left.bar_index, right.bar_index);
        try testing.expectEqualStrings(left.message, right.message);
    }
}

// ---------------------------------------------------------------------------
// ticker.* — PYNE `str(TickerInfo)` expectations
// ---------------------------------------------------------------------------

const TickerCase = struct { src: []const u8, want: []const u8 };

const ticker_cases = [_]TickerCase{
    // ticker.new — prefix/ticker join, one-arg shorthand, trimming, kwargs.
    .{ .src = "ticker.new('NASDAQ', 'AAPL')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.new('NASDAQ', 'AAPL', 'regular', 'dividends')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.new('BTCUSD')", .want = "BTCUSD" },
    .{ .src = "ticker.new()", .want = "" },
    .{ .src = "ticker.new(na, 'AAPL')", .want = "AAPL" },
    .{ .src = "ticker.new('NASDAQ', na)", .want = "NASDAQ" },
    .{ .src = "ticker.new('  NASDAQ  ', '  AAPL  ')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.new(prefix='NASDAQ', ticker='AAPL')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.new(symbol='NASDAQ:AAPL')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.new('NASDAQ', ticker='AAPL')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.new('A', '')", .want = "A" },
    // ticker.heikinashi — f-string, `na` is Python `None`.
    .{ .src = "ticker.heikinashi('AAPL')", .want = "HA(AAPL)" },
    .{ .src = "ticker.heikinashi(na)", .want = "HA(None)" },
    .{ .src = "ticker.heikinashi(ticker.standard('AAPL'))", .want = "HA(AAPL)" },
    // ticker.kagi — default short=3.0, int/na formatting, named short.
    .{ .src = "ticker.kagi('AAPL')", .want = "KAGI(AAPL,3.0)" },
    .{ .src = "ticker.kagi('AAPL', 2)", .want = "KAGI(AAPL,2)" },
    .{ .src = "ticker.kagi('AAPL', na)", .want = "KAGI(AAPL,None)" },
    .{ .src = "ticker.kagi('AAPL', short=2)", .want = "KAGI(AAPL,2)" },
    // ticker.linebreak — default reversal=3.
    .{ .src = "ticker.linebreak('AAPL')", .want = "LB(AAPL,3)" },
    .{ .src = "ticker.linebreak('AAPL', 5)", .want = "LB(AAPL,5)" },
    .{ .src = "ticker.linebreak('AAPL', reversal=4)", .want = "LB(AAPL,4)" },
    // ticker.renko — default boxsize=1.0, float formatting, style dropped.
    .{ .src = "ticker.renko('AAPL')", .want = "RENKO(AAPL,1.0)" },
    .{ .src = "ticker.renko('AAPL', 2)", .want = "RENKO(AAPL,2)" },
    .{ .src = "ticker.renko('AAPL', 2.5, 'PercentageLTP')", .want = "RENKO(AAPL,2.5)" },
    .{ .src = "ticker.renko('AAPL', boxsize=2.5)", .want = "RENKO(AAPL,2.5)" },
    // ticker.pointfigure — legacy boxsize form, full source form, kwargs.
    .{ .src = "ticker.pointfigure('AAPL')", .want = "PF(AAPL,1.0)" },
    .{ .src = "ticker.pointfigure('AAPL', 2)", .want = "PF(AAPL,2.0)" },
    .{ .src = "ticker.pointfigure('AAPL', '2.5')", .want = "PF(AAPL,2.5)" },
    .{ .src = "ticker.pointfigure('AAPL', 'hl', 'Traditional', 1, 3)", .want = "PF(AAPL,1.0,hl,Traditional,3)" },
    .{ .src = "ticker.pointfigure('AAPL', 'hl', 'ATR', 14, 3)", .want = "PF(AAPL,14.0,hl,ATR,3)" },
    .{ .src = "ticker.pointfigure('AAPL', source='hl', style='ATR', param=14, reversal=3)", .want = "PF(AAPL,14.0,hl,ATR,3)" },
    .{ .src = "ticker.pointfigure('AAPL', 'hl', boxsize=2)", .want = "PF(AAPL,2.0,hl)" },
    .{ .src = "ticker.pointfigure('AAPL', 'foo')", .want = "PF(AAPL,1.0,foo)" },
    // ticker.modify — replacement/keep rules, no trimming, ticker input.
    .{ .src = "ticker.modify('NASDAQ:AAPL')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.modify('NASDAQ:AAPL', 'MSFT')", .want = "MSFT" },
    .{ .src = "ticker.modify('NASDAQ:AAPL', na, 'regular')", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.modify('NASDAQ:AAPL', '')", .want = "" },
    .{ .src = "ticker.modify('  AAPL  ')", .want = "  AAPL  " },
    .{ .src = "ticker.modify(ticker.heikinashi('AAPL'))", .want = "HA(AAPL)" },
    // ticker.inherit — one/two-argument forms, `na` target falls back.
    .{ .src = "ticker.inherit()", .want = "" },
    .{ .src = "ticker.inherit('AAPL')", .want = "AAPL" },
    .{ .src = "ticker.inherit('NASDAQ:AAPL', 'MSFT')", .want = "MSFT" },
    .{ .src = "ticker.inherit('NASDAQ:AAPL', na)", .want = "NASDAQ:AAPL" },
    .{ .src = "ticker.inherit('AAPL', '')", .want = "" },
    // ticker.standard — zero-arg/na empty, no trimming, kwargs alias.
    .{ .src = "ticker.standard()", .want = "" },
    .{ .src = "ticker.standard('AAPL')", .want = "AAPL" },
    .{ .src = "ticker.standard(na)", .want = "" },
    .{ .src = "ticker.standard('  AAPL  ')", .want = "  AAPL  " },
    .{ .src = "ticker.standard(ticker='AAPL')", .want = "AAPL" },
};

test "E8a ticker: PYNE strings on both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = threeBars();

    for (ticker_cases) |case| {
        var run = try runBoth(alloc, case.src, &bars, &registry);
        defer run.deinit();

        try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
        try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);
        try expectStringValues(run.interp.output.values, case.want);
        try expectStringValues(run.ir_run.eval.output.values, case.want);
        try testing.expectEqual(run.interp.output.values.len, run.ir_run.eval.output.values.len);
        for (run.interp.output.values, run.ir_run.eval.output.values) |left, right| {
            try testing.expect(Value.eql(left, right));
        }
    }
}

test "E8a ticker: PYNE arity/type failures become one diagnostic + na" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = oneBar();

    const bad = [_][]const u8{
        "ticker.heikinashi()",
        "ticker.heikinashi('A', 'B')",
        "ticker.heikinashi(foo='A')",
        "ticker.kagi()",
        "ticker.linebreak()",
        "ticker.renko()",
        "ticker.pointfigure()",
        "ticker.modify()",
        "ticker.modify(na)",
        "ticker.modify(42)",
    };
    for (bad) |source| {
        var run = try runBoth(alloc, source, &bars, &registry);
        defer run.deinit();

        try testing.expectEqual(@as(usize, 1), run.interp.output.diagnostics.len);
        try testing.expectEqual(@as(usize, 1), run.ir_run.eval.output.diagnostics.len);
        try testing.expect(run.interp.output.values[0].isNa());
        try testing.expect(run.ir_run.eval.output.values[0].isNa());
        try testing.expectEqualStrings(
            run.interp.output.diagnostics[0].message,
            run.ir_run.eval.output.diagnostics[0].message,
        );
    }
}

// ---------------------------------------------------------------------------
// alert — PYNE frequency gating, record-only
// ---------------------------------------------------------------------------

test "E8a alert: PYNE once-per-bar gating over three bars" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = threeBars();

    const source =
        \\alert("hi", alert.freq_all)
        \\alert("once")
        \\alert("once")
        \\alert("close", alert.freq_once_per_bar_close)
        \\alert("close", alert.freq_once_per_bar_close)
        \\alert()
        \\
    ;
    var run = try runBoth(alloc, source, &bars, &registry);
    defer run.deinit();

    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);

    const want = [_]eval.AlertRecord{
        .{ .kind = .alert, .bar_index = 0, .message = "hi", .freq = "all" },
        .{ .kind = .alert, .bar_index = 0, .message = "once", .freq = "once_per_bar" },
        .{ .kind = .alert, .bar_index = 0, .message = "close", .freq = "once_per_bar_close" },
        .{ .kind = .alert, .bar_index = 1, .message = "hi", .freq = "all" },
        .{ .kind = .alert, .bar_index = 1, .message = "once", .freq = "once_per_bar" },
        .{ .kind = .alert, .bar_index = 1, .message = "close", .freq = "once_per_bar_close" },
        .{ .kind = .alert, .bar_index = 2, .message = "hi", .freq = "all" },
        .{ .kind = .alert, .bar_index = 2, .message = "once", .freq = "once_per_bar" },
        .{ .kind = .alert, .bar_index = 2, .message = "close", .freq = "once_per_bar_close" },
    };
    try testing.expectEqual(want.len, run.interp.output.alerts.len);
    for (want, run.interp.output.alerts) |expected, actual| {
        try testing.expectEqual(expected.kind, actual.kind);
        try testing.expectEqual(expected.bar_index, actual.bar_index);
        try testing.expectEqualStrings(expected.message, actual.message);
        try testing.expectEqualStrings(expected.freq, actual.freq);
    }
    try expectAlertsEqual(run.interp.output.alerts, run.ir_run.eval.output.alerts);

    // The last statement is `alert()`, a soft no-op returning Pine void.
    for (run.interp.output.values) |value| try testing.expect(value.isNa());
    for (run.ir_run.eval.output.values) |value| try testing.expect(value.isNa());
}

test "E8a alert: message stringification, frequency normalization, extra args" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = oneBar();

    const source =
        \\alert(42)
        \\alert(na)
        \\alert(true)
        \\alert(3.5)
        \\alert('x', 'custom_token')
        \\alert('y', '  ALL ')
        \\alert('z', 'freq_once_per_bar')
        \\alert('w', alert.freq_all, 123)
        \\
    ;
    var run = try runBoth(alloc, source, &bars, &registry);
    defer run.deinit();

    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);

    const messages = [_][]const u8{ "42", "", "True", "3.5", "x", "y", "z", "w" };
    const freqs = [_][]const u8{
        "once_per_bar", "once_per_bar", "once_per_bar", "once_per_bar",
        "custom_token", "all",          "once_per_bar", "all",
    };
    try testing.expectEqual(messages.len, run.interp.output.alerts.len);
    for (run.interp.output.alerts, 0..) |record, i| {
        try testing.expectEqual(eval.AlertKind.alert, record.kind);
        try testing.expectEqual(@as(i64, 7), record.bar_index);
        try testing.expectEqualStrings(messages[i], record.message);
        try testing.expectEqualStrings(freqs[i], record.freq);
    }
    try expectAlertsEqual(run.interp.output.alerts, run.ir_run.eval.output.alerts);
}

test "E8a alert: named arguments and frequency constants are values" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = oneBar();

    const constants = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "alert.freq_all", .want = "all" },
        .{ .src = "alert.freq_once_per_bar", .want = "once_per_bar" },
        .{ .src = "alert.freq_once_per_bar_close", .want = "once_per_bar_close" },
    };
    for (constants) |case| {
        var run = try runBoth(alloc, case.src, &bars, &registry);
        defer run.deinit();
        try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
        try expectStringValues(run.interp.output.values, case.want);
        try expectStringValues(run.ir_run.eval.output.values, case.want);
    }

    const source =
        \\alert('m', freq=alert.freq_all)
        \\alert(message='m2', freq=alert.freq_all)
        \\
    ;
    var run = try runBoth(alloc, source, &bars, &registry);
    defer run.deinit();
    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 2), run.interp.output.alerts.len);
    try testing.expectEqualStrings("m", run.interp.output.alerts[0].message);
    try testing.expectEqualStrings("all", run.interp.output.alerts[0].freq);
    try testing.expectEqualStrings("m2", run.interp.output.alerts[1].message);
    try testing.expectEqualStrings("all", run.interp.output.alerts[1].freq);
    try expectAlertsEqual(run.interp.output.alerts, run.ir_run.eval.output.alerts);
}

// ---------------------------------------------------------------------------
// log.* — PYNE format_log_message, record-only
// ---------------------------------------------------------------------------

test "E8a log: PYNE formatted records over two bars" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = threeBars();

    const source =
        \\log.info("hello")
        \\log.warning("w={0}", 7)
        \\log.error("x=%s", close)
        \\log.info("a", 1, 2)
        \\log.info(na)
        \\log.info("{0} {1}", 1, 2)
        \\log.info("{}", 5)
        \\log.info("{{x}}", 1)
        \\log.warning("w=%f", open)
        \\
    ;
    var run = try runBoth(alloc, source, bars[0..2], &registry);
    defer run.deinit();

    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);

    const want = [_]eval.LogRecord{
        .{ .level = .info, .bar_index = 0, .message = "hello" },
        .{ .level = .warning, .bar_index = 0, .message = "w=7" },
        .{ .level = .@"error", .bar_index = 0, .message = "x=100.0" },
        .{ .level = .info, .bar_index = 0, .message = "a 1 2" },
        .{ .level = .info, .bar_index = 0, .message = "na" },
        .{ .level = .info, .bar_index = 0, .message = "1 2" },
        .{ .level = .info, .bar_index = 0, .message = "5" },
        .{ .level = .info, .bar_index = 0, .message = "{x}" },
        .{ .level = .warning, .bar_index = 0, .message = "w=99.000000" },
        .{ .level = .info, .bar_index = 1, .message = "hello" },
        .{ .level = .warning, .bar_index = 1, .message = "w=7" },
        .{ .level = .@"error", .bar_index = 1, .message = "x=101.5" },
        .{ .level = .info, .bar_index = 1, .message = "a 1 2" },
        .{ .level = .info, .bar_index = 1, .message = "na" },
        .{ .level = .info, .bar_index = 1, .message = "1 2" },
        .{ .level = .info, .bar_index = 1, .message = "5" },
        .{ .level = .info, .bar_index = 1, .message = "{x}" },
        .{ .level = .warning, .bar_index = 1, .message = "w=100.500000" },
    };
    try testing.expectEqual(want.len, run.interp.output.logs.len);
    for (want, run.interp.output.logs) |expected, actual| {
        try testing.expectEqual(expected.level, actual.level);
        try testing.expectEqual(expected.bar_index, actual.bar_index);
        try testing.expectEqualStrings(expected.message, actual.message);
    }
    try expectLogsEqual(run.interp.output.logs, run.ir_run.eval.output.logs);
}

test "E8a log: named argument uses PYNE's list-style merge" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = oneBar();

    var run = try runBoth(alloc, "log.info(message='named')", &bars, &registry);
    defer run.deinit();
    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 1), run.interp.output.logs.len);
    try testing.expectEqual(eval.LogLevel.info, run.interp.output.logs[0].level);
    try testing.expectEqualStrings("named", run.interp.output.logs[0].message);
    try expectLogsEqual(run.interp.output.logs, run.ir_run.eval.output.logs);
}

test "E8a log: bare `log` is PYNE's math-log alias, not a recorder" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    const bars = oneBar();

    const cases = [_]struct { src: []const u8, want: f64 }{
        .{ .src = "log(8, 2)", .want = 3.0 },
        .{ .src = "log(1)", .want = 0.0 },
    };
    for (cases) |case| {
        var run = try runBoth(alloc, case.src, &bars, &registry);
        defer run.deinit();
        try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
        try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);
        try testing.expectEqual(@as(usize, 0), run.interp.output.logs.len);
        try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.logs.len);
        for ([_]Value{ run.interp.output.values[0], run.ir_run.eval.output.values[0] }) |value| {
            try testing.expect(Value.eql(.{ .float = case.want }, value));
        }
    }
}

// ---------------------------------------------------------------------------
// E8b — footprint.* / volume_row.* (deterministic mock provider)
// ---------------------------------------------------------------------------

/// Five ascending price levels. Aggregates: buy 160, sell 80, delta +80,
/// total 240. Per-row totals: 100/20/40/40/40, so the POC is row 0 and at
/// va=70 (target 168) the value area is {rows 0, 2, 3}; at va=50 (target
/// 120) it is {rows 0, 2}. POC/VA ties break to the lower-priced row.
const e8b_rows = [_]pyne.request.FootprintRow{
    .{ .up_price = 101.0, .down_price = 100.0, .buy_volume = 90, .sell_volume = 10 },
    .{ .up_price = 102.0, .down_price = 101.0, .buy_volume = 10, .sell_volume = 10 },
    .{ .up_price = 103.0, .down_price = 102.0, .buy_volume = 30, .sell_volume = 10 },
    .{ .up_price = 104.0, .down_price = 103.0, .buy_volume = 10, .sell_volume = 30 },
    .{ .up_price = 105.0, .down_price = 104.0, .buy_volume = 20, .sell_volume = 20 },
};

/// Two rows with equal totals (50 each) to pin the POC tie-break.
const e8b_tie_rows = [_]pyne.request.FootprintRow{
    .{ .up_price = 101.0, .down_price = 100.0, .buy_volume = 30, .sell_volume = 20 },
    .{ .up_price = 102.0, .down_price = 101.0, .buy_volume = 20, .sell_volume = 30 },
};

/// Value-side twins of the provider rows above, derived at comptime. The
/// engine copies provider rows into the arena as `value.VolumeRow`, so
/// `Value.eql` on `.volume_row` compares against these — not against the
/// provider table. Derived (not duplicated) so the tables cannot drift.
fn toValueRows(comptime src: []const pyne.request.FootprintRow) [src.len]pyne.value.VolumeRow {
    var out: [src.len]pyne.value.VolumeRow = undefined;
    for (src, 0..) |row, i| {
        out[i] = .{ .up_price = row.up_price, .down_price = row.down_price, .buy_volume = row.buy_volume, .sell_volume = row.sell_volume };
    }
    return out;
}
const e8b_value_rows = toValueRows(&e8b_rows);
const e8b_value_tie_rows = toValueRows(&e8b_tie_rows);

const FootprintMock = struct {
    /// Rows to serve; `null` models a hook that has no data this bar.
    rows: ?[]const pyne.request.FootprintRow = &e8b_rows,
    /// False models a provider with no footprint hook wired at all.
    hook: bool = true,
    calls: usize = 0,

    fn provider(self: *FootprintMock) pyne.request.RequestProvider {
        return .{
            .ptr = self,
            .security_bars = securityBars,
            .footprint = if (self.hook) footprint else null,
        };
    }

    fn providerOptions(self: *FootprintMock) eval.Options {
        return .{
            .request_provider = self.provider(),
            .chart_symbol = "ES",
            .chart_timeframe = "1",
        };
    }

    fn securityBars(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
        _: []const u8,
    ) eval.EvalError!?[]const eval.Bar {
        return null;
    }

    fn footprint(
        ptr: *anyopaque,
        alloc: std.mem.Allocator,
        req: pyne.request.FootprintRequest,
    ) eval.EvalError!?[]const pyne.request.FootprintRow {
        _ = alloc;
        _ = req;
        const self: *FootprintMock = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        return self.rows;
    }
};

/// The engine surface most of the E8b tests run on: one bar, provider wired.
fn footprintRunBoth(
    alloc: std.mem.Allocator,
    source: []const u8,
    registry: *const eval.BuiltinRegistry,
    mock: *FootprintMock,
) !Both {
    const bars = oneBar();
    return runBothOptions(alloc, source, &bars, registry, mock.providerOptions());
}

/// `[a, b]` is a PYNE array literal, so E8b outputs are `.array` values.
fn expectArrayFloats(value: Value, want: []const f64) !void {
    try testing.expect(value == .array);
    const values = value.array.itemsSlice();
    try testing.expectEqual(want.len, values.len);
    for (want, values) |w, v| {
        try testing.expect(Value.eql(.{ .float = w }, v));
    }
}

fn expectArrayValues(value: Value, want: []const Value) !void {
    try testing.expect(value == .array);
    const values = value.array.itemsSlice();
    try testing.expectEqual(want.len, values.len);
    for (want, values) |w, v| try testing.expect(Value.eql(w, v));
}

fn expectCrossSurface(run: anytype) !void {
    try testing.expectEqual(run.interp.output.values.len, run.ir_run.eval.output.values.len);
    for (run.interp.output.values, run.ir_run.eval.output.values) |a, b| {
        try testing.expect(Value.eql(a, b));
    }
}

test "E8b footprint: aggregates, poc, vah/val at the default 70% value area" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    var mock = FootprintMock{};

    var run = try footprintRunBoth(alloc,
        \\fp = request.footprint()
        \\[footprint.buy_volume(fp), footprint.sell_volume(fp), footprint.delta(fp), footprint.total_volume(fp)]
    , &registry, &mock);
    defer run.deinit();

    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);
    try expectArrayFloats(run.interp.output.values[0], &.{ 160.0, 80.0, 80.0, 240.0 });
    try expectArrayFloats(run.ir_run.eval.output.values[0], &.{ 160.0, 80.0, 80.0, 240.0 });
    try expectCrossSurface(run);

    var run_poc = try footprintRunBoth(alloc,
        \\fp = request.footprint()
        \\[footprint.poc(fp), footprint.vah(fp), footprint.val(fp)]
    , &registry, &mock);
    defer run_poc.deinit();

    const poc_want = [_]Value{
        .{ .volume_row = &e8b_value_rows[0] },
        .{ .volume_row = &e8b_value_rows[3] },
        .{ .volume_row = &e8b_value_rows[0] },
    };
    try testing.expectEqual(@as(usize, 0), run_poc.interp.output.diagnostics.len);
    try expectArrayValues(run_poc.interp.output.values[0], &poc_want);
    try expectArrayValues(run_poc.ir_run.eval.output.values[0], &poc_want);
}

test "E8b footprint: va_percentage 50 selects a smaller value area" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    var mock = FootprintMock{};

    // At va=50 (target 120) the selection is rows {0, 2}: vah = row 2
    // (up 103), val = row 0 (down 100). POC is unchanged (row 0).
    var run = try footprintRunBoth(alloc,
        \\fp = request.footprint(100, 50)
        \\[footprint.vah(fp), footprint.val(fp), footprint.poc(fp)]
    , &registry, &mock);
    defer run.deinit();

    const want = [_]Value{
        .{ .volume_row = &e8b_value_rows[2] },
        .{ .volume_row = &e8b_value_rows[0] },
        .{ .volume_row = &e8b_value_rows[0] },
    };
    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);
    try expectArrayValues(run.interp.output.values[0], &want);
    try expectArrayValues(run.ir_run.eval.output.values[0], &want);
}

test "E8b footprint: poc breaks ties toward the lower-priced row" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    var mock = FootprintMock{ .rows = &e8b_tie_rows };

    var run = try footprintRunBoth(alloc,
        \\fp = request.footprint()
        \\footprint.poc(fp)
    , &registry, &mock);
    defer run.deinit();

    const want: Value = .{ .volume_row = &e8b_value_tie_rows[0] };
    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expect(Value.eql(run.interp.output.values[0], want));
    try testing.expect(Value.eql(run.ir_run.eval.output.values[0], want));
}

test "E8b volume_row: all eight accessors over every row" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    const expected = [_][8]Value{
        .{ .{ .float = 101.0 }, .{ .float = 100.0 }, .{ .float = 90.0 }, .{ .float = 10.0 }, .{ .float = 80.0 }, .{ .float = 100.0 }, .{ .bool = true }, .{ .bool = false } },
        .{ .{ .float = 102.0 }, .{ .float = 101.0 }, .{ .float = 10.0 }, .{ .float = 10.0 }, .{ .float = 0.0 }, .{ .float = 20.0 }, .{ .bool = false }, .{ .bool = false } },
        .{ .{ .float = 103.0 }, .{ .float = 102.0 }, .{ .float = 30.0 }, .{ .float = 10.0 }, .{ .float = 20.0 }, .{ .float = 40.0 }, .{ .bool = true }, .{ .bool = false } },
        .{ .{ .float = 104.0 }, .{ .float = 103.0 }, .{ .float = 10.0 }, .{ .float = 30.0 }, .{ .float = -20.0 }, .{ .float = 40.0 }, .{ .bool = false }, .{ .bool = true } },
        .{ .{ .float = 105.0 }, .{ .float = 104.0 }, .{ .float = 20.0 }, .{ .float = 20.0 }, .{ .float = 0.0 }, .{ .float = 40.0 }, .{ .bool = false }, .{ .bool = false } },
    };

    for (0..e8b_value_rows.len) |i| {
        var mock = FootprintMock{};
        const src = try std.fmt.allocPrint(alloc,
            \\fp = request.footprint()
            \\rows = footprint.rows(fp)
            \\row = array.get(rows, {d})
            \\[array.size(rows), volume_row.up_price(row), volume_row.down_price(row), volume_row.buy_volume(row), volume_row.sell_volume(row), volume_row.delta(row), volume_row.total_volume(row), volume_row.has_buy_imbalance(row), volume_row.has_sell_imbalance(row)]
        , .{i});
        defer alloc.free(src);

        var run = try footprintRunBoth(alloc, src, &registry, &mock);
        defer run.deinit();

        try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
        try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);
        for ([_]Value{ run.interp.output.values[0], run.ir_run.eval.output.values[0] }) |value| {
            try testing.expect(value == .array);
            const items = value.array.itemsSlice();
            try testing.expectEqual(@as(usize, 9), items.len);
            try testing.expect(Value.eql(.{ .int = 5 }, items[0]));
            for (expected[i], 1..) |want, j| {
                try testing.expect(Value.eql(want, items[j]));
            }
        }
    }
}

test "E8b footprint.rows: fresh array, shared row pointers, na without a provider" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    var mock = FootprintMock{};

    // No provider at all: request.footprint is na, no diagnostic.
    {
        const bars = oneBar();
        var run = try runBothOptions(alloc, "request.footprint()", &bars, &registry, .{
            .chart_symbol = "ES",
            .chart_timeframe = "1",
        });
        defer run.deinit();
        try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
        try testing.expect(run.interp.output.values[0].isNa());
        try testing.expect(run.ir_run.eval.output.values[0].isNa());
    }

    // Hook present but reporting no data: na as well.
    {
        var empty_mock = FootprintMock{ .rows = &.{} };
        var run = try footprintRunBoth(alloc, "request.footprint()", &registry, &empty_mock);
        defer run.deinit();
        try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
        try testing.expect(run.interp.output.values[0].isNa());
        try testing.expect(run.ir_run.eval.output.values[0].isNa());
    }

    // The rows array carries the footprint's own records.
    {
        var run = try footprintRunBoth(alloc,
            \\fp = request.footprint()
            \\rows = footprint.rows(fp)
            \\[array.size(rows), array.get(rows, 0), array.get(rows, 4)]
        , &registry, &mock);
        defer run.deinit();

        const want = [_]Value{
            .{ .int = 5 },
            .{ .volume_row = &e8b_value_rows[0] },
            .{ .volume_row = &e8b_value_rows[4] },
        };
        try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
        for ([_]Value{ run.interp.output.values[0], run.ir_run.eval.output.values[0] }) |value| {
            try expectArrayValues(value, &want);
        }
    }
}

test "E8b footprint.get_row_by_price: containment, boundary, type coercion" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    var mock = FootprintMock{};

    var run = try footprintRunBoth(alloc,
        \\fp = request.footprint()
        \\[footprint.get_row_by_price(fp, 102.5), footprint.get_row_by_price(fp, 103.0), footprint.get_row_by_price(fp, 100.0), footprint.get_row_by_price(fp, 105.0), footprint.get_row_by_price(fp, 99.5), footprint.get_row_by_price(fp, 106.0), footprint.get_row_by_price(fp, na), footprint.get_row_by_price(fp, "104.5"), footprint.get_row_by_price(fp, "nope")]
    , &registry, &mock);
    defer run.deinit();

    const want = [_]Value{
        .{ .volume_row = &e8b_value_rows[2] }, // interior hit
        .{ .volume_row = &e8b_value_rows[2] }, // 103.0 is the shared boundary; first row wins
        .{ .volume_row = &e8b_value_rows[0] }, // lower inclusive boundary
        .{ .volume_row = &e8b_value_rows[4] }, // upper inclusive boundary
        .na, // below the footprint
        .na, // above the footprint
        .na, // na price
        .{ .volume_row = &e8b_value_rows[4] }, // numeric string coerces like PYNE float()
        .na, // non-numeric string
    };
    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), run.ir_run.eval.output.diagnostics.len);
    for ([_]Value{ run.interp.output.values[0], run.ir_run.eval.output.values[0] }) |value| {
        try expectArrayValues(value, &want);
    }
}

test "E8b wrong receiver: one diagnostic plus na, both surfaces" {
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    var mock = FootprintMock{};

    const cases = [_][]const u8{
        "footprint.rows(42)",
        "footprint.buy_volume('ES')",
        "footprint.poc(na)",
        "footprint.get_row_by_price(true, 101.0)",
        "volume_row.up_price(42)",
        "volume_row.has_sell_imbalance('row')",
        "footprint.vah(array.get(footprint.rows(request.footprint()), 0))",
    };
    for (cases) |source| {
        var run = try footprintRunBoth(alloc, source, &registry, &mock);
        defer run.deinit();
        try testing.expectEqual(@as(usize, 1), run.interp.output.diagnostics.len);
        try testing.expectEqual(@as(usize, 1), run.ir_run.eval.output.diagnostics.len);
        try testing.expect(run.interp.output.values[0].isNa());
        try testing.expect(run.ir_run.eval.output.values[0].isNa());
        try testing.expectEqualStrings(
            run.interp.output.diagnostics[0].message,
            run.ir_run.eval.output.diagnostics[0].message,
        );
    }
}

test "E8b footprint macros agree across the five rows' imbalance truth table" {
    // buy-heavy, tie, buy-heavy, sell-heavy, tie — strict majority wins.
    const alloc = testing.allocator;
    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);
    var mock = FootprintMock{};

    var run = try footprintRunBoth(alloc,
        \\fp = request.footprint()
        \\rows = footprint.rows(fp)
        \\[volume_row.has_buy_imbalance(array.get(rows, 0)), volume_row.has_buy_imbalance(array.get(rows, 1)), volume_row.has_buy_imbalance(array.get(rows, 2)), volume_row.has_buy_imbalance(array.get(rows, 3)), volume_row.has_buy_imbalance(array.get(rows, 4)), volume_row.has_sell_imbalance(array.get(rows, 0)), volume_row.has_sell_imbalance(array.get(rows, 1)), volume_row.has_sell_imbalance(array.get(rows, 2)), volume_row.has_sell_imbalance(array.get(rows, 3)), volume_row.has_sell_imbalance(array.get(rows, 4))]
    , &registry, &mock);
    defer run.deinit();

    const want = [_]Value{
        .{ .bool = true },  .{ .bool = false }, .{ .bool = true },  .{ .bool = false }, .{ .bool = false },
        .{ .bool = false }, .{ .bool = false }, .{ .bool = false }, .{ .bool = true },  .{ .bool = false },
    };
    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    for ([_]Value{ run.interp.output.values[0], run.ir_run.eval.output.values[0] }) |value| {
        try expectArrayValues(value, &want);
    }
}
