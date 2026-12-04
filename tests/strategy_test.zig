// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E5a/E5b/E5c — `strategy.*` ledger, order-engine, aggregate, risk and
//! commission scenarios, both surfaces.
//!
//! Every scenario is run twice over the same bars and registry:
//!
//! - interpreter: `eval.evalBarsWithOptions`
//! - IR: `ir.run` (the shared `CallDyn` dispatch seam)
//!
//! The test asserts (1) the interpreter columns equal the expected values,
//! (2) the IR columns equal the interpreter columns bar-for-bar, and (3) the
//! two final ledgers are field-for-field equal. The ledger is the contract;
//! the columns make a failure point at the bar where it diverged.
//!
//! # Expectation provenance
//!
//! Expected numbers were generated with the PYNE 0.7.6 interpreter
//! (`pynescript.runtime.Runtime.run(..., mode="interpret")`) over the exact
//! bar arrays below. The generated scripts plot the same accessor calls this
//! test uses; the Zig scripts omit only the `strategy(...)` declaration,
//! because that declaration is still the one missing `strategy.*` name (E5c
//! registers the six risk gates and three commission constants). Settings that
//! the declaration would carry are passed through `eval.Options.strategy`,
//! which is the documented host seam.
//!
//! Two accessors intentionally differ from the PYNE interpreter, as recorded
//! in `docs/port/PARITY.md`: `strategy.closedtrades.exit_id` and
//! `.exit_comment` are populated from the closing order (the PYNE compiler
//! broker records them; the interpreter leaves them empty). Those two fields
//! are asserted against the Zig-documented value and called out at the
//! assertion. Every other field follows PYNE exactly.
//!
//! # Plot helper
//!
//! `plot` is not an E5a/E5b/E5c builtin. The test registers a recording `plot`
//! implementation so the scenario source can read like the PYNE probe. It is
//! test-only and never part of `builtins.registered_names`.

const std = @import("std");
const pyne = @import("pyne");

const eval = pyne.eval;
const ir = pyne.ir;
const strategy = pyne.strategy;
const Value = pyne.value.Value;
const testing = std.testing;

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

/// Test-only `plot(value, "title")` recorder. Never registered in production.
fn plotBuiltin(ctx: *eval.Context, call: *const eval.CallSite) eval.EvalError!Value {
    const value = call.positionalArg(0);
    const title = call.positionalArg(1);
    const name = switch (title) {
        .string => |s| s,
        else => "",
    };
    _ = try ctx.addPlotValue(call.id, name, value);
    return value;
}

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
    gpa: std.mem.Allocator,
    source: []const u8,
    bars: []const eval.Bar,
    config: strategy.Config,
) !Both {
    var parsed = try pyne.parser.parse(gpa, source);
    errdefer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(gpa);
    try pyne.builtins.registerAll(&registry, gpa);
    try registry.register(gpa, .{ .name = "plot", .func = plotBuiltin });

    const options = eval.Options{ .strategy = config };
    var interp = try eval.evalBarsWithOptions(gpa, parsed.script, bars, &registry, options);
    errdefer interp.deinit();
    var ir_result = try ir.run(gpa, parsed.script, bars, &registry, options);
    errdefer ir_result.deinit();

    return .{ .parsed = parsed, .interp = interp, .ir_result = ir_result };
}

fn column(result: *const eval.Result, name: []const u8) ![]const Value {
    for (result.output.plots) |plot| {
        if (std.mem.eql(u8, plot.name, name)) return plot.values;
    }
    std.debug.print("missing plot column `{s}`\n", .{name});
    return error.MissingPlotColumn;
}

fn f(x: f64) Value {
    return .{ .float = x };
}

fn i(x: i64) Value {
    return .{ .int = x };
}

fn strv(x: []const u8) Value {
    return .{ .string = x };
}

fn expectColumn(result: *const eval.Result, name: []const u8, expected: []const Value) !void {
    const got = try column(result, name);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got, 0..) |want, actual, index| {
        if (!Value.eql(want, actual)) {
            std.debug.print(
                "column `{s}`[{d}]: want {s} {any}, got {s} {any}\n",
                .{ name, index, want.typeName(), want, actual.typeName(), actual },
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
                std.debug.print(
                    "surface mismatch in `{s}`: interp {s} {any}, ir {s} {any}\n",
                    .{ left.name, x.typeName(), x, y.typeName(), y },
                );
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

fn expectTradeEqual(a: strategy.Trade, b: strategy.Trade) !void {
    try testing.expectEqual(a.entry_bar, b.entry_bar);
    try testing.expectEqual(a.entry_time, b.entry_time);
    try testing.expectEqual(a.entry_price, b.entry_price);
    try testing.expectEqual(a.exit_bar, b.exit_bar);
    try testing.expectEqual(a.exit_time, b.exit_time);
    try testing.expectEqual(a.exit_price, b.exit_price);
    try testing.expectEqual(a.direction, b.direction);
    try testing.expectEqual(a.size, b.size);
    try testing.expectEqual(a.profit, b.profit);
    try testing.expectEqual(a.commission, b.commission);
    try testing.expectEqualStrings(a.entry_id, b.entry_id);
    try testing.expectEqualStrings(a.exit_id, b.exit_id);
    try testing.expectEqualStrings(a.entry_comment, b.entry_comment);
    try testing.expectEqualStrings(a.exit_comment, b.exit_comment);
    try testing.expectEqual(a.max_drawdown, b.max_drawdown);
    try testing.expectEqual(a.max_runup, b.max_runup);
}

fn expectOpenTradeEqual(a: strategy.OpenTrade, b: strategy.OpenTrade) !void {
    try testing.expectEqualStrings(a.entry_id, b.entry_id);
    try testing.expectEqual(a.entry_bar, b.entry_bar);
    try testing.expectEqual(a.entry_time, b.entry_time);
    try testing.expectEqual(a.entry_price, b.entry_price);
    try testing.expectEqual(a.direction, b.direction);
    try testing.expectEqual(a.size, b.size);
    try testing.expectEqual(a.commission, b.commission);
    try testing.expectEqualStrings(a.entry_comment, b.entry_comment);
    try testing.expectEqual(a.max_drawdown, b.max_drawdown);
    try testing.expectEqual(a.max_runup, b.max_runup);
}

fn expectLedgerEqual(a: *const strategy.State, b: *const strategy.State) !void {
    try testing.expectEqual(a.position_direction, b.position_direction);
    try testing.expectEqual(a.entry_price, b.entry_price);
    try testing.expectEqual(a.entry_bar, b.entry_bar);
    try testing.expectEqual(a.entry_time, b.entry_time);
    try testing.expectEqual(a.position_size, b.position_size);
    try testing.expectEqualStrings(a.position_entry_name, b.position_entry_name);
    try testing.expectEqual(a.commission, b.commission);

    try testing.expectEqual(a.open_trades.items.len, b.open_trades.items.len);
    for (a.open_trades.items, b.open_trades.items) |x, y| try expectOpenTradeEqual(x, y);

    try testing.expectEqual(a.closed_trades.items.len, b.closed_trades.items.len);
    for (a.closed_trades.items, b.closed_trades.items) |x, y| try expectTradeEqual(x, y);

    try testing.expectEqual(a.pending_orders.items.len, b.pending_orders.items.len);
    for (a.pending_orders.items, b.pending_orders.items) |x, y| {
        try testing.expectEqualStrings(x.order_id, y.order_id);
        try testing.expectEqual(x.order_type, y.order_type);
        try testing.expectEqual(x.action, y.action);
        try testing.expectEqual(x.quantity, y.quantity);
        try testing.expectEqual(x.filled_qty, y.filled_qty);
        try testing.expectEqual(x.limit_price, y.limit_price);
        try testing.expectEqual(x.stop_price, y.stop_price);
        try testing.expectEqual(x.max_fill_per_bar, y.max_fill_per_bar);
        try testing.expectEqual(x.oca_type, y.oca_type);
        try testing.expectEqual(x.trail_offset, y.trail_offset);
        try testing.expectEqual(x.trail_activation, y.trail_activation);
        try testing.expectEqual(x.trail_active, y.trail_active);
        try testing.expectEqual(x.is_entry, y.is_entry);
        try testing.expectEqual(x.placed_bar, y.placed_bar);
        try testing.expectEqual(x.from_entry == null, y.from_entry == null);
        if (x.from_entry != null and y.from_entry != null) {
            try testing.expectEqualStrings(x.from_entry.?, y.from_entry.?);
        }
        try testing.expectEqual(x.oca_name == null, y.oca_name == null);
        if (x.oca_name != null and y.oca_name != null) {
            try testing.expectEqualStrings(x.oca_name.?, y.oca_name.?);
        }
        try testing.expectEqualStrings(x.comment, y.comment);
        try testing.expectEqual(x.exit_base == null, y.exit_base == null);
        if (x.exit_base != null and y.exit_base != null) {
            try testing.expectEqualStrings(x.exit_base.?, y.exit_base.?);
        }
    }

    // E5c risk state and configuration.
    try testing.expectEqual(a.allow_entry_in, b.allow_entry_in);
    try testing.expectEqual(a.max_position_size_percent, b.max_position_size_percent);
    try testing.expectEqual(a.max_drawdown_risk, b.max_drawdown_risk);
    try testing.expectEqual(a.max_drawdown_risk_percent, b.max_drawdown_risk_percent);
    try testing.expectEqual(a.max_intraday_loss, b.max_intraday_loss);
    try testing.expectEqual(a.max_intraday_loss_cash, b.max_intraday_loss_cash);
    try testing.expectEqual(a.max_intraday_filled_orders, b.max_intraday_filled_orders);
    try testing.expectEqual(a.max_cons_loss_days, b.max_cons_loss_days);
    try testing.expectEqual(a.entries_blocked, b.entries_blocked);
    try testing.expectEqual(a.consecutive_loss_days, b.consecutive_loss_days);
    try testing.expectEqual(a.last_trade_day, b.last_trade_day);
    try testing.expectEqual(a.day_pnl, b.day_pnl);
    try testing.expectEqual(a.fills_day, b.fills_day);
    try testing.expectEqual(a.day_filled_orders, b.day_filled_orders);
    try testing.expectEqual(a.calendar_day, b.calendar_day);
    try testing.expectEqual(a.config.commission_type, b.config.commission_type);
    try testing.expectEqual(a.config.commission_value, b.config.commission_value);
    try testing.expectEqual(a.config.slippage_ticks, b.config.slippage_ticks);
    try testing.expectEqual(a.config.process_orders_on_close, b.config.process_orders_on_close);
    try testing.expectEqual(a.config.leverage, b.config.leverage);

    try testing.expectEqual(a.closedtrades_first_index, b.closedtrades_first_index);
    try testing.expectEqual(a.netprofit, b.netprofit);
    try testing.expectEqual(a.grossprofit, b.grossprofit);
    try testing.expectEqual(a.grossloss, b.grossloss);
    try testing.expectEqual(a.wintrades, b.wintrades);
    try testing.expectEqual(a.losstrades, b.losstrades);
    try testing.expectEqual(a.eventrades, b.eventrades);

    try testing.expectEqual(a.equity_peak, b.equity_peak);
    try testing.expectEqual(a.equity_trough, b.equity_trough);
    try testing.expectEqual(a.max_drawdown, b.max_drawdown);
    try testing.expectEqual(a.max_drawdown_percent, b.max_drawdown_percent);
    try testing.expectEqual(a.max_runup, b.max_runup);
    try testing.expectEqual(a.max_runup_percent, b.max_runup_percent);
    try testing.expectEqual(a.max_contracts_held_all, b.max_contracts_held_all);
    try testing.expectEqual(a.max_contracts_held_long, b.max_contracts_held_long);
    try testing.expectEqual(a.max_contracts_held_short, b.max_contracts_held_short);

    try testing.expectEqual(a.size_hist.items.len, b.size_hist.items.len);
    for (a.size_hist.items, b.size_hist.items) |x, y| try testing.expectEqual(x, y);
    try testing.expectEqual(a.avg_price_hist.items.len, b.avg_price_hist.items.len);
    for (a.avg_price_hist.items, b.avg_price_hist.items) |x, y| {
        try testing.expect(std.math.isNan(x) and std.math.isNan(y) or x == y);
    }
    try testing.expectEqual(a.closed_trades_hist.items.len, b.closed_trades_hist.items.len);
    for (a.closed_trades_hist.items, b.closed_trades_hist.items) |x, y| try testing.expectEqual(x, y);
}

fn expectParity(run: *Both) !void {
    try expectSameValues(&run.interp, &run.ir_result.eval);
    try expectSameColumns(&run.interp, &run.ir_result.eval);
    const interp_ledger = run.interp.output.strategy orelse return error.MissingStrategyLedger;
    const ir_ledger = run.ir_result.eval.output.strategy orelse return error.MissingStrategyLedger;
    try expectLedgerEqual(interp_ledger, ir_ledger);
    try testing.expectEqual(run.interp.output.diagnostics.len, run.ir_result.eval.output.diagnostics.len);
}

/// Assert the interpreter columns and the cross-surface parity, in that order.
fn expectScenario(run: *Both) !void {
    try expectParity(run);
}

fn ledger(run: *Both) *const strategy.State {
    return run.interp.output.strategy.?;
}

// ---------------------------------------------------------------------------
// Bars (the exact arrays used by the PYNE probe)
// ---------------------------------------------------------------------------

const b5 = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 105, .low = 95, .close = 104, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 104, .high = 111, .low = 103, .close = 110, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 110, .high = 112, .low = 108, .close = 109, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
    .{ .open = 109, .high = 110, .low = 107, .close = 108, .volume = 100, .time = 1_700_000_240, .bar_index = 4 },
};

const b5_stop = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 105, .low = 95, .close = 104, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 104, .high = 105, .low = 89, .close = 90, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 90, .high = 92, .low = 88, .close = 89, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
    .{ .open = 89, .high = 90, .low = 87, .close = 88, .volume = 100, .time = 1_700_000_240, .bar_index = 4 },
};

const b4_flat = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
};

// ---------------------------------------------------------------------------
// Scenarios
// ---------------------------------------------------------------------------

test "E5a strategy: market entry fills next bar open; close fills the bar after" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=2)
        \\if bar_index == 2
        \\    strategy.close("C")
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.position_entry_name, "pen")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.closedtrades.entry_price(0), "cep")
        \\plot(strategy.closedtrades.exit_price(0), "cxp")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.closedtrades.size(0), "cs")
        \\plot(strategy.closedtrades.entry_bar_index(0), "ceb")
        \\plot(strategy.closedtrades.exit_bar_index(0), "cxb")
        \\plot(strategy.closedtrades.entry_time(0), "cet")
        \\plot(strategy.closedtrades.exit_time(0), "cxt")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(2), f(2), f(0), f(0) });
    try expectColumn(&run.interp, "ct", &.{ i(0), i(0), i(0), i(1), i(1) });
    try expectColumn(&run.interp, "ot", &.{ i(0), i(1), i(1), i(0), i(0) });
    try expectColumn(&run.interp, "cep", &.{ f(0), f(0), f(0), f(100), f(100) });
    try expectColumn(&run.interp, "cxp", &.{ f(0), f(0), f(0), f(110), f(110) });
    try expectColumn(&run.interp, "cp", &.{ f(0), f(0), f(0), f(20), f(20) });
    try expectColumn(&run.interp, "cs", &.{ f(0), f(0), f(0), f(2), f(2) });
    try expectColumn(&run.interp, "ceb", &.{ i(0), i(0), i(0), i(1), i(1) });
    try expectColumn(&run.interp, "cxb", &.{ i(0), i(0), i(0), i(3), i(3) });
    try expectColumn(&run.interp, "cet", &.{ i(0), i(0), i(0), i(1_700_000_060), i(1_700_000_060) });
    try expectColumn(&run.interp, "cxt", &.{ i(0), i(0), i(0), i(1_700_000_180), i(1_700_000_180) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(strategy.Direction.flat, state.position_direction);
    try testing.expectEqual(@as(usize, 0), state.open_trades.items.len);
    try testing.expectEqual(@as(usize, 1), state.closed_trades.items.len);
    const trade = state.closed_trades.items[0];
    try testing.expectEqualStrings("L", trade.entry_id);
    try testing.expectEqualStrings("", trade.entry_comment);
    // Documented divergence: PYNE's interpreter leaves exit_id/comment empty;
    // the Zig ledger records the closing order (PYNE's compiler broker does).
    try testing.expectEqualStrings("C", trade.exit_id);
    try testing.expectEqualStrings("", trade.exit_comment);
    try testing.expectEqual(@as(f64, 100), trade.entry_price);
    try testing.expectEqual(@as(f64, 110), trade.exit_price);
    try testing.expectEqual(@as(f64, 2), trade.size);
    try testing.expectEqual(@as(f64, 20), trade.profit);
}

test "E5a strategy: pyramiding appends legs up to the cap and merges VWAP" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L1", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.entry("L2", strategy.long, qty=1)
        \\if bar_index == 2
        \\    strategy.entry("L3", strategy.long, qty=1)
        \\if bar_index == 3
        \\    strategy.entry("L4", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.position_avg_price, "avg")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.opentrades.entry_price(0), "px0")
        \\plot(strategy.opentrades.size(0), "sz0")
        \\plot(strategy.opentrades.entry_bar_index(0), "b0")
        \\plot(strategy.opentrades.entry_price(1), "px1")
        \\plot(strategy.opentrades.size(1), "sz1")
        \\plot(strategy.opentrades.entry_bar_index(1), "b1")
        \\plot(strategy.opentrades.entry_price(2), "px2")
        \\plot(strategy.opentrades.size(2), "sz2")
        \\plot(strategy.opentrades.entry_bar_index(2), "b2")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{ .pyramiding = 2 });
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(1), f(2), f(3), f(3) });
    try expectColumn(&run.interp, "avg", &.{ .na, f(100), f(102), f(104.66666666666667), f(104.66666666666667) });
    try expectColumn(&run.interp, "ot", &.{ i(0), i(1), i(2), i(3), i(3) });
    try expectColumn(&run.interp, "px0", &.{ f(0), f(100), f(100), f(100), f(100) });
    try expectColumn(&run.interp, "sz0", &.{ f(0), f(1), f(1), f(1), f(1) });
    try expectColumn(&run.interp, "b0", &.{ i(0), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "px1", &.{ f(0), f(0), f(104), f(104), f(104) });
    try expectColumn(&run.interp, "sz1", &.{ f(0), f(0), f(1), f(1), f(1) });
    try expectColumn(&run.interp, "b1", &.{ i(0), i(0), i(2), i(2), i(2) });
    try expectColumn(&run.interp, "px2", &.{ f(0), f(0), f(0), f(110), f(110) });
    try expectColumn(&run.interp, "sz2", &.{ f(0), f(0), f(0), f(1), f(1) });
    try expectColumn(&run.interp, "b2", &.{ i(0), i(0), i(0), i(3), i(3) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(strategy.Direction.long, state.position_direction);
    try testing.expectEqual(@as(f64, 3), state.position_size);
    try testing.expectEqual(@as(usize, 3), state.open_trades.items.len);
    try testing.expectEqualStrings("L1", state.open_trades.items[0].entry_id);
    try testing.expectEqualStrings("L2", state.open_trades.items[1].entry_id);
    try testing.expectEqualStrings("L3", state.open_trades.items[2].entry_id);
    try testing.expectEqual(@as(f64, 104.66666666666667), state.entry_price);
    // The fourth entry is rejected at the pyramiding cap; no order is queued.
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
}

test "E5a strategy: opposite entry reverses the position at the next open" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=2)
        \\if bar_index == 1
        \\    strategy.entry("S", strategy.short, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.position_avg_price, "avg")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.closedtrades.entry_price(0), "cep")
        \\plot(strategy.closedtrades.exit_price(0), "cxp")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(2), f(-1), f(-1), f(-1) });
    try expectColumn(&run.interp, "avg", &.{ .na, f(100), f(104), f(104), f(104) });
    try expectColumn(&run.interp, "ot", &.{ i(0), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "ct", &.{ i(0), i(0), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "cp", &.{ f(0), f(0), f(8), f(8), f(8) });
    try expectColumn(&run.interp, "cep", &.{ f(0), f(0), f(100), f(100), f(100) });
    try expectColumn(&run.interp, "cxp", &.{ f(0), f(0), f(104), f(104), f(104) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(strategy.Direction.short, state.position_direction);
    try testing.expectEqual(@as(f64, 1), state.position_size);
    try testing.expectEqual(@as(f64, 104), state.entry_price);
    try testing.expectEqual(@as(usize, 1), state.open_trades.items.len);
    try testing.expectEqualStrings("S", state.open_trades.items[0].entry_id);
    try testing.expectEqual(@as(usize, 1), state.closed_trades.items.len);
    try testing.expectEqualStrings("L", state.closed_trades.items[0].entry_id);
    try testing.expectEqualStrings("S", state.closed_trades.items[0].exit_id);
    try testing.expectEqual(@as(f64, 8), state.closed_trades.items[0].profit);
}

test "E5a strategy: exit bracket fills the limit leg and OCA-cancels the stop" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.exit("X", "L", limit=110, stop=90)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.exit_price(0), "cxp")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.closedtrades.exit_bar_index(0), "cxb")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(1), f(0), f(0), f(0) });
    try expectColumn(&run.interp, "ct", &.{ i(0), i(0), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "cxp", &.{ f(0), f(0), f(110), f(110), f(110) });
    try expectColumn(&run.interp, "cp", &.{ f(0), f(0), f(10), f(10), f(10) });
    try expectColumn(&run.interp, "cxb", &.{ i(0), i(0), i(2), i(2), i(2) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    const trade = state.closed_trades.items[0];
    try testing.expectEqualStrings("L", trade.entry_id);
    try testing.expectEqualStrings("X", trade.exit_id); // documented divergence
    try testing.expectEqual(@as(f64, 10), trade.profit);
}

test "E5a strategy: exit bracket fills the stop leg and OCA-cancels the limit" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.exit("X", "L", limit=120, stop=90)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.exit_price(0), "cxp")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.closedtrades.exit_bar_index(0), "cxb")
    ;
    var run = try runBoth(testing.allocator, source, &b5_stop, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(1), f(0), f(0), f(0) });
    try expectColumn(&run.interp, "ct", &.{ i(0), i(0), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "cxp", &.{ f(0), f(0), f(90), f(90), f(90) });
    try expectColumn(&run.interp, "cp", &.{ f(0), f(0), f(-10), f(-10), f(-10) });
    try expectColumn(&run.interp, "cxb", &.{ i(0), i(0), i(2), i(2), i(2) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    try testing.expectEqual(@as(f64, -10), state.closed_trades.items[0].profit);
}

test "E5a strategy: cancel removes a resting entry before it can fill" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1, limit=90)
        \\if bar_index == 1
        \\    strategy.cancel("L")
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(0), f(0), f(0), f(0) });
    try expectColumn(&run.interp, "ot", &.{ i(0), i(0), i(0), i(0), i(0) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    try testing.expectEqual(@as(usize, 0), state.open_trades.items.len);
    try testing.expectEqual(strategy.Direction.flat, state.position_direction);
}

test "E5a strategy: OCA cancel drops the sibling order" {
    const source =
        \\if bar_index == 0
        \\    strategy.order("A", strategy.long, qty=1, limit=95, oca_name="g", oca_type=strategy.oca.cancel)
        \\    strategy.order("B", strategy.long, qty=3, limit=96, oca_name="g", oca_type=strategy.oca.cancel)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.opentrades.size(0), "sz0")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(1), f(1), f(1), f(1) });
    try expectColumn(&run.interp, "ot", &.{ i(0), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "sz0", &.{ f(0), f(1), f(1), f(1), f(1) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    try testing.expectEqual(@as(f64, 1), state.position_size);
}

test "E5a strategy: OCA reduce shrinks the sibling by the filled quantity" {
    const source =
        \\if bar_index == 0
        \\    strategy.order("A", strategy.long, qty=1, limit=95, oca_name="g", oca_type=strategy.oca.reduce)
        \\    strategy.order("B", strategy.long, qty=3, limit=96, oca_name="g", oca_type=strategy.oca.reduce)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.opentrades.size(0), "sz0")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(3), f(3), f(3), f(3) });
    try expectColumn(&run.interp, "ot", &.{ i(0), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "sz0", &.{ f(0), f(3), f(3), f(3), f(3) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    try testing.expectEqual(@as(f64, 3), state.position_size);
}

test "E5a strategy: OCA none leaves both sibling orders to fill" {
    const source =
        \\if bar_index == 0
        \\    strategy.order("A", strategy.long, qty=1, limit=95, oca_name="g", oca_type=strategy.oca.none)
        \\    strategy.order("B", strategy.long, qty=3, limit=96, oca_name="g", oca_type=strategy.oca.none)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.opentrades.size(0), "sz0")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(4), f(4), f(4), f(4) });
    try expectColumn(&run.interp, "ot", &.{ i(0), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "sz0", &.{ f(0), f(4), f(4), f(4), f(4) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    try testing.expectEqual(@as(f64, 4), state.position_size);
}

test "E5a strategy: a break-even close increments eventrades" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.close("C")
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.eventrades, "et")
        \\plot(strategy.closedtrades.profit(0), "cp")
    ;
    var run = try runBoth(testing.allocator, source, &b4_flat, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(1), f(0), f(0) });
    try expectColumn(&run.interp, "ct", &.{ i(0), i(0), i(1), i(1) });
    try expectColumn(&run.interp, "et", &.{ i(0), i(0), i(1), i(1) });
    try expectColumn(&run.interp, "cp", &.{ f(0), f(0), f(0), f(0) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(i64, 1), state.eventrades);
    try testing.expectEqual(@as(i64, 0), state.wintrades);
    try testing.expectEqual(@as(i64, 0), state.losstrades);
    try testing.expectEqual(@as(f64, 0), state.netprofit);
}

test "E5a strategy: direction and OCA constants are the PYNE strings" {
    const source =
        \\plot(strategy.long == "long" ? 1 : 0, "long")
        \\plot(strategy.short == "short" ? 1 : 0, "short")
        \\plot(strategy.direction.all == "all" ? 1 : 0, "all")
        \\plot(strategy.oca.none == "none" ? 1 : 0, "none")
        \\plot(strategy.oca.cancel == "cancel" ? 1 : 0, "cancel")
        \\plot(strategy.oca.reduce == "reduce" ? 1 : 0, "reduce")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    for ([_][]const u8{ "long", "short", "all", "none", "cancel", "reduce" }) |name| {
        try expectColumn(&run.interp, name, &.{ i(1), i(1), i(1), i(1), i(1) });
    }
    try expectScenario(&run);
}

test "E5a strategy: position_size and closedtrades history read end-of-bar snapshots" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=2)
        \\if bar_index == 2
        \\    strategy.close("C")
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.position_size[1], "ps1")
        \\plot(strategy.position_size[2], "ps2")
        \\plot(strategy.position_avg_price[1], "avg1")
        \\plot(strategy.closedtrades[1], "ct1")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ps", &.{ f(0), f(2), f(2), f(0), f(0) });
    try expectColumn(&run.interp, "ps1", &.{ .na, f(0), f(2), f(2), f(0) });
    try expectColumn(&run.interp, "ps2", &.{ .na, .na, f(0), f(2), f(2) });
    try expectColumn(&run.interp, "avg1", &.{ .na, .na, f(100), f(100), .na });
    try expectColumn(&run.interp, "ct1", &.{ .na, f(0), f(0), f(0), f(1) });
    try expectScenario(&run);
}

test "E5a strategy: opentrades accessors carry entry data, extremes and live profit" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=2, comment="hello")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.opentrades.entry_bar_index(0), "eb")
        \\plot(strategy.opentrades.entry_time(0), "et")
        \\plot(strategy.opentrades.entry_price(0), "ep")
        \\plot(strategy.opentrades.size(0), "sz")
        \\plot(strategy.opentrades.commission(0), "cm")
        \\plot(strategy.opentrades.max_drawdown(0), "dd")
        \\plot(strategy.opentrades.max_runup(0), "ru")
        \\plot(strategy.opentrades.profit(0), "pf")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ot", &.{ i(0), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "eb", &.{ i(0), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "et", &.{ i(0), i(1_700_000_060), i(1_700_000_060), i(1_700_000_060), i(1_700_000_060) });
    try expectColumn(&run.interp, "ep", &.{ f(0), f(100), f(100), f(100), f(100) });
    try expectColumn(&run.interp, "sz", &.{ f(0), f(2), f(2), f(2), f(2) });
    try expectColumn(&run.interp, "cm", &.{ f(0), f(0), f(0), f(0), f(0) });
    try expectColumn(&run.interp, "dd", &.{ f(0), f(10), f(10), f(10), f(10) });
    try expectColumn(&run.interp, "ru", &.{ f(0), f(10), f(22), f(24), f(24) });
    try expectColumn(&run.interp, "pf", &.{ f(0), f(8), f(20), f(18), f(16) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 1), state.open_trades.items.len);
    try testing.expectEqualStrings("L", state.open_trades.items[0].entry_id);
    try testing.expectEqualStrings("hello", state.open_trades.items[0].entry_comment);
    try testing.expectEqual(@as(f64, 2), state.open_trades.items[0].size);
}

test "E5a strategy: closedtrades accessors carry both sides of the round trip" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=2, comment="hello")
        \\if bar_index == 2
        \\    strategy.close("C", comment="bye")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.first_index, "fi")
        \\plot(strategy.closedtrades.entry_bar_index(0), "eb")
        \\plot(strategy.closedtrades.entry_time(0), "et")
        \\plot(strategy.closedtrades.entry_price(0), "ep")
        \\plot(strategy.closedtrades.exit_bar_index(0), "xb")
        \\plot(strategy.closedtrades.exit_time(0), "xt")
        \\plot(strategy.closedtrades.exit_price(0), "xp")
        \\plot(strategy.closedtrades.size(0), "sz")
        \\plot(strategy.closedtrades.commission(0), "cm")
        \\plot(strategy.closedtrades.max_drawdown(0), "dd")
        \\plot(strategy.closedtrades.max_runup(0), "ru")
        \\plot(strategy.closedtrades.profit(0), "pf")
    ;
    var run = try runBoth(testing.allocator, source, &b5, .{});
    defer run.deinit();

    try expectColumn(&run.interp, "ct", &.{ i(0), i(0), i(0), i(1), i(1) });
    try expectColumn(&run.interp, "fi", &.{ i(0), i(0), i(0), i(0), i(0) });
    try expectColumn(&run.interp, "eb", &.{ i(0), i(0), i(0), i(1), i(1) });
    try expectColumn(&run.interp, "et", &.{ i(0), i(0), i(0), i(1_700_000_060), i(1_700_000_060) });
    try expectColumn(&run.interp, "ep", &.{ f(0), f(0), f(0), f(100), f(100) });
    try expectColumn(&run.interp, "xb", &.{ i(0), i(0), i(0), i(3), i(3) });
    try expectColumn(&run.interp, "xt", &.{ i(0), i(0), i(0), i(1_700_000_180), i(1_700_000_180) });
    try expectColumn(&run.interp, "xp", &.{ f(0), f(0), f(0), f(110), f(110) });
    try expectColumn(&run.interp, "sz", &.{ f(0), f(0), f(0), f(2), f(2) });
    try expectColumn(&run.interp, "cm", &.{ f(0), f(0), f(0), f(0), f(0) });
    try expectColumn(&run.interp, "dd", &.{ f(0), f(0), f(0), f(10), f(10) });
    try expectColumn(&run.interp, "ru", &.{ f(0), f(0), f(0), f(24), f(24) });
    try expectColumn(&run.interp, "pf", &.{ f(0), f(0), f(0), f(20), f(20) });
    try expectScenario(&run);

    const state = ledger(&run);
    const trade = state.closed_trades.items[0];
    try testing.expectEqualStrings("L", trade.entry_id);
    try testing.expectEqualStrings("hello", trade.entry_comment);
    // Documented divergence: the closing order's id/comment are recorded.
    try testing.expectEqualStrings("C", trade.exit_id);
    try testing.expectEqualStrings("bye", trade.exit_comment);
}

// ---------------------------------------------------------------------------
// E5b — performance aggregates
// ---------------------------------------------------------------------------

const b12_agg = [_]eval.Bar{
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 110, .high = 110, .low = 110, .close = 110, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 110, .high = 110, .low = 110, .close = 110, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
    .{ .open = 110, .high = 110, .low = 110, .close = 110, .volume = 100, .time = 1_700_000_240, .bar_index = 4 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_300, .bar_index = 5 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_360, .bar_index = 6 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_420, .bar_index = 7 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_480, .bar_index = 8 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_540, .bar_index = 9 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_600, .bar_index = 10 },
    .{ .open = 120, .high = 120, .low = 120, .close = 120, .volume = 100, .time = 1_700_000_660, .bar_index = 11 },
};

const b7_leverage = [_]eval.Bar{
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 120, .high = 120, .low = 120, .close = 120, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
    .{ .open = 120, .high = 120, .low = 120, .close = 120, .volume = 100, .time = 1_700_000_240, .bar_index = 4 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_300, .bar_index = 5 },
    .{ .open = 100, .high = 100, .low = 100, .close = 100, .volume = 100, .time = 1_700_000_360, .bar_index = 6 },
};

test "E5b strategy: performance aggregates track wins, losses, break-evens and the open position" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L1", strategy.long, qty=2)
        \\if bar_index == 2
        \\    strategy.close("C1")
        \\if bar_index == 3
        \\    strategy.entry("L2", strategy.long, qty=1)
        \\if bar_index == 5
        \\    strategy.close("C2")
        \\if bar_index == 6
        \\    strategy.entry("L3", strategy.long, qty=1)
        \\if bar_index == 8
        \\    strategy.close("C3")
        \\if bar_index == 9
        \\    strategy.entry("L4", strategy.long, qty=1)
        \\plot(strategy.netprofit, "np")
        \\plot(strategy.grossprofit, "gp")
        \\plot(strategy.grossloss, "gl")
        \\plot(strategy.wintrades, "wt")
        \\plot(strategy.losstrades, "lt")
        \\plot(strategy.eventrades, "et")
        \\plot(strategy.avg_trade, "at")
        \\plot(strategy.avg_winning_trade, "awt")
        \\plot(strategy.avg_losing_trade, "alt")
        \\plot(strategy.netprofit_percent, "npp")
        \\plot(strategy.grossprofit_percent, "gpp")
        \\plot(strategy.grossloss_percent, "glp")
        \\plot(strategy.avg_trade_percent, "atp")
        \\plot(strategy.avg_winning_trade_percent, "awtp")
        \\plot(strategy.avg_losing_trade_percent, "altp")
        \\plot(strategy.openprofit, "op")
        \\plot(strategy.openprofit_percent, "opp")
        \\plot(strategy.equity, "eq")
        \\plot(strategy.cash, "cash")
        \\plot(strategy.initial_capital, "ic")
        \\plot(strategy.account_currency, "ac")
        \\plot(strategy.leverage, "lev")
        \\plot(strategy.max_contracts_held_all, "mca")
        \\plot(strategy.max_contracts_held_long, "mcl")
        \\plot(strategy.max_contracts_held_short, "mcs")
        \\plot(strategy.max_drawdown, "mdd")
        \\plot(strategy.max_drawdown_percent, "mddp")
        \\plot(strategy.max_runup, "mru")
        \\plot(strategy.max_runup_percent, "mrup")
        \\plot(strategy.margin_liquidation_price, "mlp")
        \\plot(strategy.default_entry_qty(50), "deq50")
        \\plot(strategy.default_entry_qty(), "deq")
        \\plot(strategy.convert_to_account(42.5), "cta")
        \\plot(strategy.convert_to_symbol(7.25), "cts")
        \\plot(strategy.convert_to_account(), "cta0")
        \\plot(strategy.avg_price_futures == "futures" ? 1 : 0, "apf")
        \\plot(strategy.avg_price_inverse == "inverse" ? 1 : 0, "api")
        \\plot(strategy.avg_price_stock == "stock" ? 1 : 0, "aps")
        \\plot(strategy.fixed == "fixed" ? 1 : 0, "fx")
        \\plot(strategy.percent_of_equity == "percent_of_equity" ? 1 : 0, "poe")
    ;
    var run = try runBoth(testing.allocator, source, &b12_agg, .{});
    defer run.deinit();

    // Generated with the PYNE 0.7.6 interpreter over the exact bar array
    // (the `strategy()` declaration is omitted; defaults are the host config).
    try expectColumn(&run.interp, "np", &.{ f(0.0), f(0.0), f(0.0), f(20.0), f(20.0), f(20.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0) });
    try expectColumn(&run.interp, "gp", &.{ f(0.0), f(0.0), f(0.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0) });
    try expectColumn(&run.interp, "gl", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0) });
    try expectColumn(&run.interp, "wt", &.{ i(0), i(0), i(0), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "lt", &.{ i(0), i(0), i(0), i(0), i(0), i(0), i(1), i(1), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "et", &.{ i(0), i(0), i(0), i(0), i(0), i(0), i(0), i(0), i(0), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "at", &.{ f(0.0), f(0.0), f(0.0), f(20.0), f(20.0), f(20.0), f(5.0), f(5.0), f(5.0), f(3.3333333333333335), f(3.3333333333333335), f(3.3333333333333335) });
    try expectColumn(&run.interp, "awt", &.{ f(0.0), f(0.0), f(0.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0) });
    try expectColumn(&run.interp, "alt", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0) });
    try expectColumn(&run.interp, "npp", &.{ f(0.0), f(0.0), f(0.0), f(0.002), f(0.002), f(0.002), f(0.001), f(0.001), f(0.001), f(0.001), f(0.001), f(0.001) });
    try expectColumn(&run.interp, "gpp", &.{ f(0.0), f(0.0), f(0.0), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002) });
    try expectColumn(&run.interp, "glp", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.001), f(0.001), f(0.001), f(0.001), f(0.001), f(0.001) });
    try expectColumn(&run.interp, "atp", &.{ f(0.0), f(0.0), f(0.0), f(0.002), f(0.002), f(0.002), f(0.0005), f(0.0005), f(0.0005), f(0.0003333333333333334), f(0.0003333333333333334), f(0.0003333333333333334) });
    try expectColumn(&run.interp, "awtp", &.{ f(0.0), f(0.0), f(0.0), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002) });
    try expectColumn(&run.interp, "altp", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.001), f(0.001), f(0.001), f(0.001), f(0.001), f(0.001) });
    try expectColumn(&run.interp, "op", &.{ f(0.0), f(0.0), f(20.0), f(0.0), f(0.0), f(-10.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(20.0) });
    try expectColumn(&run.interp, "opp", &.{ f(0.0), f(0.0), f(0.002), f(0.0), f(0.0), f(-0.001), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.002) });
    try expectColumn(&run.interp, "eq", &.{ f(1000000.0), f(1000000.0), f(1000020.0), f(1000020.0), f(1000020.0), f(1000010.0), f(1000010.0), f(1000010.0), f(1000010.0), f(1000010.0), f(1000010.0), f(1000030.0) });
    try expectColumn(&run.interp, "cash", &.{ f(1000000.0), f(999800.0), f(999820.0), f(1000020.0), f(999910.0), f(999900.0), f(1000010.0), f(999910.0), f(999910.0), f(1000010.0), f(999910.0), f(999930.0) });
    try expectColumn(&run.interp, "ic", &.{ f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0), f(1000000.0) });
    try expectColumn(&run.interp, "ac", &.{ strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD"), strv("USD") });
    try expectColumn(&run.interp, "lev", &.{ f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0) });
    try expectColumn(&run.interp, "mca", &.{ f(0.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0) });
    try expectColumn(&run.interp, "mcl", &.{ f(0.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0), f(2.0) });
    try expectColumn(&run.interp, "mcs", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0) });
    try expectColumn(&run.interp, "mdd", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0), f(10.0) });
    try expectColumn(&run.interp, "mddp", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.000999980000399992), f(0.000999980000399992), f(0.000999980000399992), f(0.000999980000399992), f(0.000999980000399992), f(0.000999980000399992), f(0.000999980000399992) });
    try expectColumn(&run.interp, "mru", &.{ f(0.0), f(0.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(20.0), f(30.0) });
    try expectColumn(&run.interp, "mrup", &.{ f(0.0), f(0.0), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.002), f(0.003) });
    try expectColumn(&run.interp, "mlp", &.{ .na, .na, .na, .na, .na, .na, .na, .na, .na, .na, .na, .na });
    try expectColumn(&run.interp, "deq50", &.{ f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0), f(5000.0) });
    try expectColumn(&run.interp, "deq", &.{ f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0), f(10000.0) });
    try expectColumn(&run.interp, "cta", &.{ f(42.5), f(42.5), f(42.5), f(42.5), f(42.5), f(42.5), f(42.5), f(42.5), f(42.5), f(42.5), f(42.5), f(42.5) });
    try expectColumn(&run.interp, "cts", &.{ f(7.25), f(7.25), f(7.25), f(7.25), f(7.25), f(7.25), f(7.25), f(7.25), f(7.25), f(7.25), f(7.25), f(7.25) });
    try expectColumn(&run.interp, "cta0", &.{ f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0) });
    try expectColumn(&run.interp, "apf", &.{ i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "api", &.{ i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "aps", &.{ i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "fx", &.{ i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1) });
    try expectColumn(&run.interp, "poe", &.{ i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1), i(1) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(f64, 10), state.netprofit);
    try testing.expectEqual(@as(f64, 20), state.grossprofit);
    try testing.expectEqual(@as(f64, 10), state.grossloss);
    try testing.expectEqual(@as(i64, 1), state.wintrades);
    try testing.expectEqual(@as(i64, 1), state.losstrades);
    try testing.expectEqual(@as(i64, 1), state.eventrades);
    try testing.expectEqual(@as(usize, 3), state.closed_trades.items.len);
    try testing.expectEqual(@as(usize, 1), state.open_trades.items.len);
    try testing.expectEqual(@as(f64, 2), state.max_contracts_held_all);
    try testing.expectEqual(@as(f64, 2), state.max_contracts_held_long);
    try testing.expectEqual(@as(f64, 0), state.max_contracts_held_short);
    try testing.expectEqual(@as(f64, 10), state.max_drawdown);
    try testing.expectEqual(@as(f64, 30), state.max_runup);
    try testing.expectEqual(@as(f64, 1_000_030), state.equity_peak);
    try testing.expectEqual(@as(f64, 1_000_000), state.equity_trough);
}

test "E5b strategy: leverage, liquidation, cash and runup use the configured capital and currency" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 2
        \\    strategy.entry("S", strategy.short, qty=1)
        \\if bar_index == 4
        \\    strategy.close_all()
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.leverage, "lev")
        \\plot(strategy.margin_liquidation_price, "mlp")
        \\plot(strategy.equity, "eq")
        \\plot(strategy.cash, "cash")
        \\plot(strategy.initial_capital, "ic")
        \\plot(strategy.account_currency, "ac")
        \\plot(strategy.max_contracts_held_all, "mca")
        \\plot(strategy.max_contracts_held_long, "mcl")
        \\plot(strategy.max_contracts_held_short, "mcs")
        \\plot(strategy.netprofit, "np")
        \\plot(strategy.max_runup, "mru")
        \\plot(strategy.max_runup_percent, "mrup")
        \\plot(strategy.max_drawdown, "mdd")
        \\plot(strategy.default_entry_qty(50), "deq50")
        \\plot(strategy.default_entry_qty(), "deq")
    ;
    var run = try runBoth(testing.allocator, source, &b7_leverage, .{
        .initial_capital = 50_000,
        .leverage = 5,
        .account_currency = "EUR",
    });
    defer run.deinit();

    // Generated with PYNE 0.7.6 and the declaration
    // `strategy("T", initial_capital=50000, leverage=5, currency="EUR")`;
    // the Zig run pins the same settings through `eval.Options.strategy`.
    try expectColumn(&run.interp, "ps", &.{ f(0.0), f(1.0), f(1.0), f(-1.0), f(-1.0), f(0.0), f(0.0) });
    try expectColumn(&run.interp, "lev", &.{ f(5.0), f(5.0), f(5.0), f(5.0), f(5.0), f(5.0), f(5.0) });
    try expectColumn(&run.interp, "mlp", &.{ .na, f(80.0), f(80.0), f(144.0), f(144.0), .na, .na });
    try expectColumn(&run.interp, "eq", &.{ f(50000.0), f(50000.0), f(50000.0), f(50020.0), f(50020.0), f(50040.0), f(50040.0) });
    try expectColumn(&run.interp, "cash", &.{ f(50000.0), f(49980.0), f(49980.0), f(49996.0), f(49996.0), f(50040.0), f(50040.0) });
    try expectColumn(&run.interp, "ic", &.{ f(50000.0), f(50000.0), f(50000.0), f(50000.0), f(50000.0), f(50000.0), f(50000.0) });
    try expectColumn(&run.interp, "ac", &.{ strv("EUR"), strv("EUR"), strv("EUR"), strv("EUR"), strv("EUR"), strv("EUR"), strv("EUR") });
    try expectColumn(&run.interp, "mca", &.{ f(0.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0) });
    try expectColumn(&run.interp, "mcl", &.{ f(0.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0), f(1.0) });
    try expectColumn(&run.interp, "mcs", &.{ f(0.0), f(0.0), f(0.0), f(1.0), f(1.0), f(1.0), f(1.0) });
    try expectColumn(&run.interp, "np", &.{ f(0.0), f(0.0), f(0.0), f(20.0), f(20.0), f(40.0), f(40.0) });
    try expectColumn(&run.interp, "mru", &.{ f(0.0), f(0.0), f(0.0), f(20.0), f(20.0), f(40.0), f(40.0) });
    try expectColumn(&run.interp, "mrup", &.{ f(0.0), f(0.0), f(0.0), f(0.04), f(0.04), f(0.08), f(0.08) });
    try expectColumn(&run.interp, "mdd", &.{ f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0), f(0.0) });
    try expectColumn(&run.interp, "deq50", &.{ f(250.0), f(250.0), f(250.0), f(250.0), f(250.0), f(250.0), f(250.0) });
    try expectColumn(&run.interp, "deq", &.{ f(500.0), f(500.0), f(500.0), f(500.0), f(500.0), f(500.0), f(500.0) });
    try expectScenario(&run);

    const state = ledger(&run);
    try testing.expectEqual(@as(f64, 40), state.netprofit);
    try testing.expectEqual(@as(f64, 1), state.max_contracts_held_all);
    try testing.expectEqual(@as(f64, 1), state.max_contracts_held_long);
    try testing.expectEqual(@as(f64, 1), state.max_contracts_held_short);
    try testing.expectEqual(@as(f64, 40), state.max_runup);
    try testing.expectEqual(@as(f64, 0), state.max_drawdown);
    try testing.expectEqual(@as(f64, 50_040), state.equity_peak);
    try testing.expectEqual(@as(f64, 50_000), state.equity_trough);
}

// ---------------------------------------------------------------------------
// E5c — risk gates, commission, trailing and fill-model scenarios
// ---------------------------------------------------------------------------
//
// Every expectation below was generated by the PYNE 0.7.6 interpreter from
// `/tmp/opencode/e5c_probe.py` over the exact bar arrays defined here. The
// probe scripts carry the `strategy(...)` declaration; the Zig scripts omit it
// and pin the same settings through `eval.Options.strategy`, exactly like the
// E5a/E5b tests above.

const ColumnExpectation = struct {
    name: []const u8,
    values: []const Value,
};

/// Run one probe scenario, assert its interpreter columns, then assert the IR
/// surface and the final ledger are identical. Returns the run for optional
/// ledger-level assertions.
fn expectProbe(
    source: []const u8,
    bars: []const eval.Bar,
    config: strategy.Config,
    expected: []const ColumnExpectation,
) !Both {
    var run = try runBoth(testing.allocator, source, bars, config);
    errdefer run.deinit();
    for (expected) |col| try expectColumn(&run.interp, col.name, col.values);
    try expectScenario(&run);
    return run;
}

const comm_src =
    \\if bar_index == 0
    \\    strategy.entry("L", strategy.long, qty=2)
    \\if bar_index == 2
    \\    strategy.close("C")
    \\plot(strategy.position_size, "ps")
    \\plot(strategy.closedtrades, "ct")
    \\plot(strategy.closedtrades.profit(0), "cp")
    \\plot(strategy.closedtrades.commission(0), "cm")
    \\plot(strategy.opentrades.commission(0), "ocm")
    \\plot(strategy.netprofit, "np")
    \\plot(strategy.equity, "eq")
;

test "E5c strategy: commission percent, cash-per-order and cash-per-contract" {
    var percent = try expectProbe(comm_src, &b5, .{
        .commission_type = .percent,
        .commission_value = 1,
    }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(2), f(2), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(1), i(1) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(0), f(15.8), f(15.8) } },
        .{ .name = "cm", .values = &.{ f(0), f(0), f(0), f(4.2), f(4.2) } },
        .{ .name = "ocm", .values = &.{ f(0), f(2), f(2), f(0), f(0) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(0), f(15.8), f(15.8) } },
        .{ .name = "eq", .values = &.{ f(1_000_000), f(1_000_006), f(1_000_018), f(1_000_015.8), f(1_000_015.8) } },
    });
    defer percent.deinit();
    try testing.expectEqual(@as(f64, 4.2), ledger(&percent).closed_trades.items[0].commission);
    try testing.expectEqual(@as(f64, 15.8), ledger(&percent).netprofit);

    var cash_order = try expectProbe(comm_src, &b5, .{
        .commission_type = .cash_per_order,
        .commission_value = 5,
    }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(2), f(2), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(1), i(1) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(0), f(10), f(10) } },
        .{ .name = "cm", .values = &.{ f(0), f(0), f(0), f(10), f(10) } },
        .{ .name = "ocm", .values = &.{ f(0), f(5), f(5), f(0), f(0) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(0), f(10), f(10) } },
        .{ .name = "eq", .values = &.{ f(1_000_000), f(1_000_003), f(1_000_015), f(1_000_010), f(1_000_010) } },
    });
    defer cash_order.deinit();
    try testing.expectEqual(@as(f64, 10), ledger(&cash_order).closed_trades.items[0].commission);

    var cash_contract = try expectProbe(comm_src, &b5, .{
        .commission_type = .cash_per_contract,
        .commission_value = 0.5,
    }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(2), f(2), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(1), i(1) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(0), f(18), f(18) } },
        .{ .name = "cm", .values = &.{ f(0), f(0), f(0), f(2), f(2) } },
        .{ .name = "ocm", .values = &.{ f(0), f(1), f(1), f(0), f(0) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(0), f(18), f(18) } },
        .{ .name = "eq", .values = &.{ f(1_000_000), f(1_000_007), f(1_000_019), f(1_000_018), f(1_000_018) } },
    });
    defer cash_contract.deinit();
    try testing.expectEqual(@as(f64, 2), ledger(&cash_contract).closed_trades.items[0].commission);
}

test "E5c strategy: allow_entry_in filters entries by direction" {
    const source =
        \\strategy.risk.allow_entry_in(strategy.short)
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.entry("S", strategy.short, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.position_avg_price, "avg")
    ;
    var run = try expectProbe(source, &b5, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(0), f(-1), f(-1), f(-1) } },
        .{ .name = "ot", .values = &.{ i(0), i(0), i(1), i(1), i(1) } },
        .{ .name = "avg", .values = &.{ .na, .na, f(104), f(104), f(104) } },
    });
    defer run.deinit();

    const state = ledger(&run);
    try testing.expectEqual(strategy.AllowEntry.short, state.allow_entry_in);
    try testing.expectEqual(strategy.Direction.short, state.position_direction);
    try testing.expectEqual(@as(f64, 104), state.entry_price);
    try testing.expectEqual(@as(usize, 1), state.open_trades.items.len);
}

test "E5c strategy: max_position_size caps the entry quantity" {
    const source =
        \\strategy.risk.max_position_size(10)
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=5000)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.position_avg_price, "avg")
        \\plot(strategy.opentrades.size(0), "sz")
    ;
    var run = try expectProbe(source, &b5, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1000), f(1000), f(1000), f(1000) } },
        .{ .name = "avg", .values = &.{ .na, f(100), f(100), f(100), f(100) } },
        .{ .name = "sz", .values = &.{ f(0), f(1000), f(1000), f(1000), f(1000) } },
    });
    defer run.deinit();

    const state = ledger(&run);
    try testing.expectEqual(@as(f64, 10), state.max_position_size_percent.?);
    try testing.expectEqual(@as(f64, 1000), state.position_size);
    try testing.expectEqual(@as(f64, 1000), state.open_trades.items[0].size);
}

const mdd_src =
    \\strategy.risk.max_drawdown(5)
    \\if bar_index == 0
    \\    strategy.entry("L", strategy.long, qty=1)
    \\if bar_index == 2
    \\    strategy.close("C")
    \\if bar_index == 3
    \\    strategy.entry("L2", strategy.long, qty=1)
    \\plot(strategy.position_size, "ps")
    \\plot(strategy.closedtrades, "ct")
    \\plot(strategy.netprofit, "np")
    \\plot(strategy.max_drawdown, "mdd")
;

test "E5c strategy: max_drawdown halts entries in absolute and percent modes" {
    var absolute = try expectProbe(mdd_src, &b5_stop, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(1), i(1) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(0), f(-10), f(-10) } },
        .{ .name = "mdd", .values = &.{ f(0), f(0), f(14), f(14), f(14) } },
    });
    defer absolute.deinit();
    try testing.expectEqual(@as(f64, 5), ledger(&absolute).max_drawdown_risk.?);
    try testing.expectEqual(@as(f64, 14), ledger(&absolute).max_drawdown);
    try testing.expectEqual(@as(usize, 0), ledger(&absolute).pending_orders.items.len);

    const percent_src =
        \\strategy.risk.max_drawdown(0.0005, "percent")
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 2
        \\    strategy.close("C")
        \\if bar_index == 3
        \\    strategy.entry("L2", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.netprofit, "np")
        \\plot(strategy.max_drawdown, "mdd")
    ;
    var percent = try expectProbe(percent_src, &b5_stop, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(1), i(1) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(0), f(-10), f(-10) } },
        .{ .name = "mdd", .values = &.{ f(0), f(0), f(14), f(14), f(14) } },
    });
    defer percent.deinit();
    try testing.expectEqual(@as(f64, 0.0005), ledger(&percent).max_drawdown_risk_percent.?);
    try testing.expectEqual(@as(f64, 14), ledger(&percent).max_drawdown);
}

test "E5c strategy: risk gate re-checks drawdown at fill time" {
    const source =
        \\strategy.risk.max_drawdown(5)
        \\if bar_index == 0
        \\    strategy.entry("A", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.entry("B", strategy.long, qty=1, limit=90)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.max_drawdown, "mdd")
    ;
    var run = try expectProbe(source, &b5_stop, .{ .pyramiding = 1 }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(1), f(1) } },
        .{ .name = "ot", .values = &.{ i(0), i(1), i(1), i(1), i(1) } },
        .{ .name = "mdd", .values = &.{ f(0), f(10), f(14), f(15), f(16) } },
    });
    defer run.deinit();

    const state = ledger(&run);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    try testing.expectEqual(@as(usize, 1), state.open_trades.items.len);
    try testing.expectEqual(@as(f64, 16), state.max_drawdown);
}

const intraday_bars = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060_000, .bar_index = 1 },
    .{ .open = 90, .high = 91, .low = 89, .close = 90, .volume = 100, .time = 1_700_000_120_000, .bar_index = 2 },
    .{ .open = 90, .high = 91, .low = 89, .close = 90, .volume = 100, .time = 1_700_086_400_000, .bar_index = 3 },
    .{ .open = 90, .high = 91, .low = 89, .close = 90, .volume = 100, .time = 1_700_086_460_000, .bar_index = 4 },
};

test "E5c strategy: max_intraday_loss blocks the rest of the day in percent and cash modes" {
    const source =
        \\strategy.risk.max_intraday_loss(0.001)
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.close("C")
        \\if bar_index == 2
        \\    strategy.entry("L2", strategy.long, qty=1)
        \\if bar_index == 3
        \\    strategy.entry("L3", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.netprofit, "np")
    ;
    var percent = try expectProbe(source, &intraday_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(0), f(0), f(1) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1), i(1) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(-10), f(-10), f(-10) } },
    });
    defer percent.deinit();
    try testing.expectEqual(@as(f64, 0.001), ledger(&percent).max_intraday_loss.?);
    try testing.expectEqual(@as(usize, 1), ledger(&percent).closed_trades.items.len);

    const cash_src =
        \\strategy.risk.max_intraday_loss(5, "cash")
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.close("C")
        \\if bar_index == 2
        \\    strategy.entry("L2", strategy.long, qty=1)
        \\if bar_index == 3
        \\    strategy.entry("L3", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.netprofit, "np")
    ;
    var cash = try expectProbe(cash_src, &intraday_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(0), f(0), f(1) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1), i(1) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(-10), f(-10), f(-10) } },
    });
    defer cash.deinit();
    try testing.expectEqual(@as(f64, 5), ledger(&cash).max_intraday_loss_cash.?);
    try testing.expectEqual(@as(f64, -10), ledger(&cash).netprofit);
}

const intraday_filled_bars = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060_000, .bar_index = 1 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_120_000, .bar_index = 2 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_086_400_000, .bar_index = 3 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_086_460_000, .bar_index = 4 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_086_520_000, .bar_index = 5 },
};

test "E5c strategy: max_intraday_filled_orders resets on the next UTC day" {
    const source =
        \\strategy.risk.max_intraday_filled_orders(2)
        \\if bar_index == 0
        \\    strategy.entry("A", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.entry("B", strategy.long, qty=1)
        \\if bar_index == 2
        \\    strategy.entry("C", strategy.long, qty=1)
        \\if bar_index == 3
        \\    strategy.entry("D", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.netprofit, "np")
    ;
    var run = try expectProbe(source, &intraday_filled_bars, .{ .pyramiding = 2 }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(2), f(2), f(3), f(3) } },
        .{ .name = "ot", .values = &.{ i(0), i(1), i(2), i(2), i(3), i(3) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(0), f(0), f(0), f(0) } },
    });
    defer run.deinit();

    const state = ledger(&run);
    try testing.expectEqual(@as(i64, 2), state.max_intraday_filled_orders.?);
    try testing.expectEqual(@as(usize, 3), state.open_trades.items.len);
    try testing.expectEqual(@as(f64, 3), state.position_size);
}

const cons_loss_bars = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060_000, .bar_index = 1 },
    .{ .open = 90, .high = 91, .low = 89, .close = 90, .volume = 100, .time = 1_700_000_120_000, .bar_index = 2 },
    .{ .open = 90, .high = 91, .low = 89, .close = 90, .volume = 100, .time = 1_700_086_400_000, .bar_index = 3 },
    .{ .open = 90, .high = 91, .low = 89, .close = 90, .volume = 100, .time = 1_700_086_460_000, .bar_index = 4 },
    .{ .open = 80, .high = 81, .low = 79, .close = 80, .volume = 100, .time = 1_700_086_520_000, .bar_index = 5 },
    .{ .open = 80, .high = 81, .low = 79, .close = 80, .volume = 100, .time = 1_700_172_800_000, .bar_index = 6 },
    .{ .open = 80, .high = 81, .low = 79, .close = 80, .volume = 100, .time = 1_700_172_860_000, .bar_index = 7 },
};

test "E5c strategy: max_cons_loss_days blocks entries after two losing days" {
    const source =
        \\strategy.risk.max_cons_loss_days(2)
        \\if bar_index == 0
        \\    strategy.entry("L1", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.close("C1")
        \\if bar_index == 3
        \\    strategy.entry("L2", strategy.long, qty=1)
        \\if bar_index == 4
        \\    strategy.close("C2")
        \\if bar_index == 6
        \\    strategy.entry("L3", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.netprofit, "np")
    ;
    var run = try expectProbe(source, &cons_loss_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(0), f(0), f(1), f(0), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1), i(1), i(2), i(2), i(2) } },
        .{ .name = "np", .values = &.{ f(0), f(0), f(-10), f(-10), f(-10), f(-20), f(-20), f(-20) } },
    });
    defer run.deinit();

    const state = ledger(&run);
    try testing.expectEqual(@as(i64, 2), state.max_cons_loss_days.?);
    try testing.expectEqual(@as(i64, 2), state.consecutive_loss_days);
    try testing.expect(state.entries_blocked);
    try testing.expectEqual(@as(f64, -20), state.netprofit);
}

const trail_bars = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 112, .high = 112, .low = 110, .close = 111, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 111, .high = 112, .low = 110, .close = 111, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
};

const trail_activation_bars = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 104, .high = 104, .low = 100, .close = 103, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 106, .high = 106, .low = 105, .close = 105.5, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
    .{ .open = 105, .high = 106, .low = 104, .close = 105, .volume = 100, .time = 1_700_000_240, .bar_index = 4 },
};

const short_trail_bars = [_]eval.Bar{
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
    .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
    .{ .open = 88, .high = 90, .low = 88, .close = 89, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
    .{ .open = 89, .high = 90, .low = 88, .close = 89, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
};

const trail_long_src =
    \\if bar_index == 0
    \\    strategy.entry("L", strategy.long, qty=1)
    \\if bar_index == 1
    \\    strategy.exit("X", "L", trail_points=10)
    \\plot(strategy.position_size, "ps")
    \\plot(strategy.closedtrades, "ct")
    \\plot(strategy.closedtrades.exit_price(0), "xp")
    \\plot(strategy.closedtrades.profit(0), "cp")
    \\plot(strategy.closedtrades.exit_bar_index(0), "xb")
;

test "E5c strategy: trailing stop long, short, activation and limit OCA" {
    var long = try expectProbe(trail_long_src, &trail_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1) } },
        .{ .name = "xp", .values = &.{ f(0), f(0), f(111.9), f(111.9) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(11.900000000000006), f(11.900000000000006) } },
        .{ .name = "xb", .values = &.{ i(0), i(0), i(2), i(2) } },
    });
    defer long.deinit();
    try testing.expectEqual(@as(f64, 111.9), ledger(&long).closed_trades.items[0].exit_price);
    try testing.expectEqual(@as(f64, 11.900000000000006), ledger(&long).closed_trades.items[0].profit);

    const short_src =
        \\if bar_index == 0
        \\    strategy.entry("S", strategy.short, qty=1)
        \\if bar_index == 1
        \\    strategy.exit("X", "S", trail_points=10)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.exit_price(0), "xp")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.closedtrades.exit_bar_index(0), "xb")
    ;
    var short = try expectProbe(short_src, &short_trail_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(-1), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1) } },
        .{ .name = "xp", .values = &.{ f(0), f(0), f(88.10000000000001), f(88.10000000000001) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(11.899999999999991), f(11.899999999999991) } },
        .{ .name = "xb", .values = &.{ i(0), i(0), i(2), i(2) } },
    });
    defer short.deinit();
    try testing.expectEqual(@as(f64, 88.10000000000001), ledger(&short).closed_trades.items[0].exit_price);

    const activation_src =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.exit("X", "L", trail_price=105, trail_points=10)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.exit_price(0), "xp")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.closedtrades.exit_bar_index(0), "xb")
    ;
    var activation = try expectProbe(activation_src, &trail_activation_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(1), i(1) } },
        .{ .name = "xp", .values = &.{ f(0), f(0), f(0), f(105.9), f(105.9) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(0), f(5.900000000000006), f(5.900000000000006) } },
        .{ .name = "xb", .values = &.{ i(0), i(0), i(0), i(3), i(3) } },
    });
    defer activation.deinit();
    try testing.expectEqual(@as(f64, 105.9), ledger(&activation).closed_trades.items[0].exit_price);

    const limit_src =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.exit("X", "L", limit=120, trail_points=10)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.exit_price(0), "xp")
        \\plot(strategy.closedtrades.profit(0), "cp")
    ;
    var limit = try expectProbe(limit_src, &trail_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1) } },
        .{ .name = "xp", .values = &.{ f(0), f(0), f(111.9), f(111.9) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(11.900000000000006), f(11.900000000000006) } },
    });
    defer limit.deinit();
    try testing.expectEqual(@as(f64, 111.9), ledger(&limit).closed_trades.items[0].exit_price);
}

test "E5c strategy: short bracket, entry limit and entry stop" {
    const bracket_src =
        \\if bar_index == 0
        \\    strategy.entry("S", strategy.short, qty=1)
        \\if bar_index == 1
        \\    strategy.exit("X", "S", limit=90, stop=110)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.exit_price(0), "xp")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.closedtrades.exit_bar_index(0), "xb")
    ;
    var bracket = try expectProbe(bracket_src, &b5_stop, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(-1), f(0), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1), i(1) } },
        .{ .name = "xp", .values = &.{ f(0), f(0), f(90), f(90), f(90) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(10), f(10), f(10) } },
        .{ .name = "xb", .values = &.{ i(0), i(0), i(2), i(2), i(2) } },
    });
    defer bracket.deinit();
    try testing.expectEqual(@as(f64, 90), ledger(&bracket).closed_trades.items[0].exit_price);

    const entry_limit_src =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1, limit=95)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.position_avg_price, "avg")
        \\plot(strategy.opentrades.entry_bar_index(0), "eb")
    ;
    var entry_limit = try expectProbe(entry_limit_src, &b5, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(1), f(1) } },
        .{ .name = "avg", .values = &.{ .na, f(95), f(95), f(95), f(95) } },
        .{ .name = "eb", .values = &.{ i(0), i(1), i(1), i(1), i(1) } },
    });
    defer entry_limit.deinit();
    try testing.expectEqual(@as(f64, 95), ledger(&entry_limit).entry_price);

    const entry_stop_src =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1, stop=102)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.position_avg_price, "avg")
        \\plot(strategy.opentrades.entry_bar_index(0), "eb")
    ;
    var entry_stop = try expectProbe(entry_stop_src, &b5, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(1), f(1) } },
        .{ .name = "avg", .values = &.{ .na, f(102), f(102), f(102), f(102) } },
        .{ .name = "eb", .values = &.{ i(0), i(1), i(1), i(1), i(1) } },
    });
    defer entry_stop.deinit();
    try testing.expectEqual(@as(f64, 102), ledger(&entry_stop).entry_price);
}

test "E5c strategy: qty_percent, OCA reduce and the raw pyramiding cap" {
    const qty_pct_src =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=2)
        \\if bar_index == 1
        \\    strategy.exit("X", "L", qty_percent=50, limit=110)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.size(0), "csz")
        \\plot(strategy.closedtrades.profit(0), "cp")
        \\plot(strategy.opentrades.size(0), "osz")
    ;
    var qty_percent = try expectProbe(qty_pct_src, &b5, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(2), f(1), f(1), f(1) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(1), i(1), i(1) } },
        .{ .name = "csz", .values = &.{ f(0), f(0), f(1), f(1), f(1) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(10), f(10), f(10) } },
        .{ .name = "osz", .values = &.{ f(0), f(2), f(1), f(1), f(1) } },
    });
    defer qty_percent.deinit();
    try testing.expectEqual(@as(f64, 1), ledger(&qty_percent).position_size);
    try testing.expectEqual(@as(f64, 1), ledger(&qty_percent).closed_trades.items[0].size);

    const oca_bars = [_]eval.Bar{
        .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
        .{ .open = 100, .high = 101, .low = 95, .close = 96, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
        .{ .open = 95, .high = 96, .low = 90, .close = 91, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
        .{ .open = 91, .high = 92, .low = 89, .close = 90, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
        .{ .open = 90, .high = 91, .low = 89, .close = 90, .volume = 100, .time = 1_700_000_240, .bar_index = 4 },
    };
    const oca_src =
        \\if bar_index == 0
        \\    strategy.order("A", strategy.long, qty=1, limit=95, oca_name="g", oca_type=strategy.oca.reduce)
        \\    strategy.order("B", strategy.long, qty=3, limit=90, oca_name="g", oca_type=strategy.oca.reduce)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.opentrades.size(0), "sz")
        \\plot(strategy.closedtrades, "ct")
    ;
    var oca = try expectProbe(oca_src, &oca_bars, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(3), f(3), f(3) } },
        .{ .name = "ot", .values = &.{ i(0), i(1), i(1), i(1), i(1) } },
        .{ .name = "sz", .values = &.{ f(0), f(1), f(3), f(3), f(3) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(0), i(0) } },
    });
    defer oca.deinit();
    try testing.expectEqual(@as(f64, 3), ledger(&oca).position_size);
    try testing.expectEqual(@as(usize, 0), ledger(&oca).pending_orders.items.len);

    const pyr_bars = [_]eval.Bar{
        .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_000, .bar_index = 0 },
        .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_060, .bar_index = 1 },
        .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_120, .bar_index = 2 },
        .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_180, .bar_index = 3 },
        .{ .open = 100, .high = 101, .low = 99, .close = 100, .volume = 100, .time = 1_700_000_240, .bar_index = 4 },
    };
    const pyr_src =
        \\if bar_index == 0
        \\    strategy.order("A", strategy.long, qty=1)
        \\if bar_index == 1
        \\    strategy.order("B", strategy.long, qty=1)
        \\if bar_index == 2
        \\    strategy.order("C", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.position_avg_price, "avg")
    ;
    var pyramid = try expectProbe(pyr_src, &pyr_bars, .{ .pyramiding = 1 }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(2), f(2), f(2) } },
        .{ .name = "ot", .values = &.{ i(0), i(1), i(2), i(2), i(2) } },
        .{ .name = "avg", .values = &.{ .na, f(100), f(100), f(100), f(100) } },
    });
    defer pyramid.deinit();
    try testing.expectEqual(@as(usize, 2), ledger(&pyramid).open_trades.items.len);
    try testing.expectEqual(@as(f64, 2), ledger(&pyramid).position_size);
}

test "E5c strategy: max_fill_per_bar fills a resting entry across bars" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=5, limit=95, max_fill_per_bar=2)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.opentrades, "ot")
        \\plot(strategy.opentrades.size(0), "sz")
    ;
    var run = try expectProbe(source, &b5_stop, .{}, &.{
        .{ .name = "ps", .values = &.{ f(0), f(2), f(4), f(5), f(5) } },
        .{ .name = "ot", .values = &.{ i(0), i(1), i(1), i(1), i(1) } },
        .{ .name = "sz", .values = &.{ f(0), f(2), f(4), f(5), f(5) } },
    });
    defer run.deinit();

    const state = ledger(&run);
    try testing.expectEqual(@as(f64, 5), state.position_size);
    try testing.expectEqual(@as(usize, 0), state.pending_orders.items.len);
    try testing.expectEqual(@as(f64, 5), state.open_trades.items[0].size);
}

test "E5c strategy: slippage shifts every fill adversely" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\if bar_index == 2
        \\    strategy.close("C")
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.closedtrades, "ct")
        \\plot(strategy.closedtrades.entry_price(0), "ep")
        \\plot(strategy.closedtrades.exit_price(0), "xp")
        \\plot(strategy.closedtrades.profit(0), "cp")
    ;
    var run = try expectProbe(source, &b5, .{ .slippage_ticks = 2 }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(0), f(0) } },
        .{ .name = "ct", .values = &.{ i(0), i(0), i(0), i(1), i(1) } },
        .{ .name = "ep", .values = &.{ f(0), f(0), f(0), f(100.02), f(100.02) } },
        .{ .name = "xp", .values = &.{ f(0), f(0), f(0), f(109.98), f(109.98) } },
        .{ .name = "cp", .values = &.{ f(0), f(0), f(0), f(9.960000000000008), f(9.960000000000008) } },
    });
    defer run.deinit();

    const trade = ledger(&run).closed_trades.items[0];
    try testing.expectEqual(@as(f64, 100.02), trade.entry_price);
    try testing.expectEqual(@as(f64, 109.98), trade.exit_price);
}

test "E5c strategy: margin_long derives leverage, cash and liquidation price" {
    const source =
        \\if bar_index == 0
        \\    strategy.entry("L", strategy.long, qty=1)
        \\plot(strategy.position_size, "ps")
        \\plot(strategy.leverage, "lev")
        \\plot(strategy.margin_liquidation_price, "mlp")
        \\plot(strategy.cash, "cash")
        \\plot(strategy.equity, "eq")
    ;
    var run = try expectProbe(source, &b5, .{ .margin_long = 50 }, &.{
        .{ .name = "ps", .values = &.{ f(0), f(1), f(1), f(1), f(1) } },
        .{ .name = "lev", .values = &.{ f(2), f(2), f(2), f(2), f(2) } },
        .{ .name = "mlp", .values = &.{ .na, f(50), f(50), f(50), f(50) } },
        .{ .name = "cash", .values = &.{ f(1_000_000), f(999_954), f(999_960), f(999_959), f(999_958) } },
        .{ .name = "eq", .values = &.{ f(1_000_000), f(1_000_004), f(1_000_010), f(1_000_009), f(1_000_008) } },
    });
    defer run.deinit();

    const state = ledger(&run);
    try testing.expectEqual(@as(f64, 2), state.config.leverage);
    try testing.expectEqual(@as(f64, 50), state.marginLiquidationPrice().?);
}
