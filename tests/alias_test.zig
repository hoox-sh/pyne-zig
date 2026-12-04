// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E9c1 — bare aliases: registry identity and dual-surface parity sampling.
//!
//! E9c registers every row in `aliases.table` (the bare v3/v4 spellings) as a
//! registry entry bound to the *same handler object* as its namespaced
//! target, exactly like PYNE. Two layers of proof here:
//!
//! 1. Registry identity: for all 190 rows, `registry.get(bare).?.func` and
//!    `registry.get(target).?.func` are the same function pointer, and the
//!    bare entry is registered under the bare spelling.
//!
//! 2. Surface parity: a sampled set of calls (~60 cases across math, ta,
//!    str, ticker and request) is executed once via the bare spelling and
//!    once via the namespaced spelling inside a single script, through both
//!    `eval.evalBarsWithOptions` and `ir.run`. For each case, diagnostics
//!    must be empty on both surfaces, bare and namespaced columns must be
//!    element-wise equal on each surface, and the two surfaces must agree
//!    element-wise (eval vs ir). `request.*` cases run without a provider
//!    and must be `na` everywhere.
//!
//! Both surfaces run the same bars; per-call-site series state keys off the
//! call site, so the bare and namespaced call sites evolve independently on
//! identical input and must produce identical output.

const std = @import("std");
const pyne = @import("pyne");

const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

const bar_count = 20;

/// The same synthetic closes used by the ta golden suites.
const close = [bar_count]f64{
    100, 101, 103, 102, 100, 99,  101, 104, 106, 105,
    103, 102, 104, 107, 109, 108, 106, 105, 107, 110,
};

fn makeBars() [bar_count]eval.Bar {
    var out: [bar_count]eval.Bar = undefined;
    for (&out, 0..) |*bar, i| {
        const c = close[i];
        const fi: f64 = @floatFromInt(i);
        bar.* = .{
            .open = if (i == 0) 100.0 else close[i - 1],
            .high = c + 2.0 + @as(f64, @floatFromInt((i * 7) % 5)),
            .low = c - 2.0 - @as(f64, @floatFromInt((i * 3) % 4)),
            .close = c,
            .volume = 1000.0 + 50.0 * fi + @as(f64, @floatFromInt((i * 13) % 70)),
            .time = 1_700_000_000_000 + @as(i64, @intCast(i)) * 60_000,
            .bar_index = @intCast(i),
        };
    }
    return out;
}

/// Test-local `plot` harness, mirroring ta_test.zig: records the first
/// argument under the second; never part of the production registry.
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

test "alias registry: every bare alias shares the target handler" {
    const alloc = testing.allocator;
    try testing.expectEqual(@as(usize, 190), pyne.aliases.table.len);

    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    for (pyne.aliases.table) |row| {
        const bare = registry.get(row.bare) orelse {
            std.debug.print("missing bare alias registration: {s}\n", .{row.bare});
            return error.MissingBareAlias;
        };
        const target = registry.get(row.target) orelse {
            std.debug.print("alias target not registered: {s} (from {s})\n", .{ row.target, row.bare });
            return error.MissingTarget;
        };
        if (bare.func != target.func) {
            std.debug.print("handler split: {s} and {s} are different functions\n", .{ row.bare, row.target });
            return error.AliasHandlerMismatch;
        }
        try testing.expectEqualStrings(row.bare, bare.name);
        try testing.expectEqualStrings(row.target, target.name);
    }
}

const Case = struct {
    /// Both call expressions, e.g. `abs(close - 105)` vs `math.abs(close - 105)`.
    bare: []const u8,
    named: []const u8,
    /// Cases whose value is `na` on every bar by design (request.* without a
    /// provider; `tonumber('not-a-number')`): every value must be `na`.
    expect_na: bool = false,
};

const cases = [_]Case{
    // math.* (19)
    .{ .bare = "abs(close - 105)", .named = "math.abs(close - 105)" },
    .{ .bare = "acos(0.5)", .named = "math.acos(0.5)" },
    .{ .bare = "asin(0.5)", .named = "math.asin(0.5)" },
    .{ .bare = "atan(0.5)", .named = "math.atan(0.5)" },
    .{ .bare = "avg(close, open, high)", .named = "math.avg(close, open, high)" },
    .{ .bare = "ceil(close / 7)", .named = "math.ceil(close / 7)" },
    .{ .bare = "cos(close / 100)", .named = "math.cos(close / 100)" },
    .{ .bare = "exp(0.5)", .named = "math.exp(0.5)" },
    .{ .bare = "floor(close / 7)", .named = "math.floor(close / 7)" },
    .{ .bare = "log10(close)", .named = "math.log10(close)" },
    .{ .bare = "max(close, open)", .named = "math.max(close, open)" },
    .{ .bare = "min(close, open)", .named = "math.min(close, open)" },
    .{ .bare = "pow(close / 100, 2)", .named = "math.pow(close / 100, 2)" },
    .{ .bare = "round(close)", .named = "math.round(close)" },
    .{ .bare = "sign(close - 103)", .named = "math.sign(close - 103)" },
    .{ .bare = "sin(close / 100)", .named = "math.sin(close / 100)" },
    .{ .bare = "sqrt(close)", .named = "math.sqrt(close)" },
    .{ .bare = "sum(close, 3)", .named = "math.sum(close, 3)" },
    .{ .bare = "tan(close / 100)", .named = "math.tan(close / 100)" },
    // ta.* (29)
    .{ .bare = "sma(close, 3)", .named = "ta.sma(close, 3)" },
    .{ .bare = "ema(close, 3)", .named = "ta.ema(close, 3)" },
    .{ .bare = "rma(close, 3)", .named = "ta.rma(close, 3)" },
    .{ .bare = "wma(close, 3)", .named = "ta.wma(close, 3)" },
    .{ .bare = "change(close, 2)", .named = "ta.change(close, 2)" },
    .{ .bare = "mom(close, 2)", .named = "ta.mom(close, 2)" },
    .{ .bare = "roc(close, 2)", .named = "ta.roc(close, 2)" },
    .{ .bare = "cum(close)", .named = "ta.cum(close)" },
    .{ .bare = "highest(high, 3)", .named = "ta.highest(high, 3)" },
    .{ .bare = "lowest(low, 3)", .named = "ta.lowest(low, 3)" },
    .{ .bare = "highestbars(high, 3)", .named = "ta.highestbars(high, 3)" },
    .{ .bare = "lowestbars(low, 3)", .named = "ta.lowestbars(low, 3)" },
    .{ .bare = "rsi(close, 3)", .named = "ta.rsi(close, 3)" },
    .{ .bare = "atr(3)", .named = "ta.atr(3)" },
    .{ .bare = "cmo(close, 3)", .named = "ta.cmo(close, 3)" },
    .{ .bare = "cci(3)", .named = "ta.cci(3)" },
    .{ .bare = "obv()", .named = "ta.obv()" },
    .{ .bare = "ad()", .named = "ta.accdist()" }, // `ad` aliases `ta.accdist`
    .{ .bare = "wvad(3)", .named = "ta.wvad(3)" },
    .{ .bare = "correlation(close, high, 5)", .named = "ta.correlation(close, high, 5)" },
    .{ .bare = "cross(close, open)", .named = "ta.cross(close, open)" },
    .{ .bare = "crossover(close, open)", .named = "ta.crossover(close, open)" },
    .{ .bare = "crossunder(close, open)", .named = "ta.crossunder(close, open)" },
    .{ .bare = "wpr(3)", .named = "ta.wpr(3)" },
    .{ .bare = "willr(3)", .named = "ta.wpr(3)" }, // `willr` aliases `ta.wpr`
    .{ .bare = "stdev(close, 3)", .named = "ta.stdev(close, 3)" },
    .{ .bare = "median(close, 3)", .named = "ta.median(close, 3)" },
    .{ .bare = "percentrank(close, 5)", .named = "ta.percentrank(close, 5)" },
    .{ .bare = "linreg(close, 5)", .named = "ta.linreg(close, 5)" },
    // str.* (4)
    .{ .bare = "tonumber('42.5')", .named = "str.tonumber('42.5')" },
    .{ .bare = "tonumber('not-a-number')", .named = "str.tonumber('not-a-number')", .expect_na = true }, // na by design
    .{ .bare = "tostring(close)", .named = "str.tostring(close)" },
    .{ .bare = "tostring(close, '0.00')", .named = "str.tostring(close, '0.00')" },
    // ticker.* (5)
    .{ .bare = "heikinashi('AAPL')", .named = "ticker.heikinashi('AAPL')" },
    .{ .bare = "kagi('AAPL')", .named = "ticker.kagi('AAPL')" },
    .{ .bare = "linebreak('NASDAQ:INTC')", .named = "ticker.linebreak('NASDAQ:INTC')" },
    .{ .bare = "pointfigure('AAPL')", .named = "ticker.pointfigure('AAPL')" },
    .{ .bare = "renko('AAPL')", .named = "ticker.renko('AAPL')" },
    // request.* (3) — no provider configured: every bar must be na on both surfaces.
    .{ .bare = "security('BTCUSD', '5', 'close')", .named = "request.security('BTCUSD', '5', 'close')", .expect_na = true },
    .{ .bare = "security('BTCUSD', '5', 'close', gaps=true, lookahead=true)", .named = "request.security('BTCUSD', '5', 'close', gaps=true, lookahead=true)", .expect_na = true },
    .{ .bare = "security_lower_tf('BTCUSD', '1', 'close')", .named = "request.security_lower_tf('BTCUSD', '1', 'close')", .expect_na = true },
};

test "alias surface parity: bare vs namespaced match on eval and ir" {
    const alloc = testing.allocator;
    const bars = makeBars();

    var registry = try makeRegistry(alloc);
    defer registry.deinit(alloc);

    for (cases, 0..) |case, i| {
        const script_text = try std.fmt.allocPrint(
            alloc,
            "plot({s}, \"bare\")\nplot({s}, \"named\")\n",
            .{ case.bare, case.named },
        );
        defer alloc.free(script_text);

        var parsed = try pyne.parser.parse(alloc, script_text);
        defer parsed.deinit();
        if (parsed.diagnostics.len != 0) {
            for (parsed.diagnostics) |diag| std.debug.print("  parse: {s}\n", .{diag.message});
            std.debug.print("case {d} ({s}): parse diagnostics\n", .{ i, case.bare });
            return error.AliasCaseParseFailed;
        }

        var interp = try eval.evalBarsWithOptions(alloc, parsed.script, &bars, &registry, .{});
        defer interp.deinit();
        var traced = try ir.run(alloc, parsed.script, &bars, &registry, .{});
        defer traced.deinit();

        for ([_]struct { label: []const u8, out: *const eval.EvalOutput }{
            .{ .label = "eval", .out = &interp.output },
            .{ .label = "ir", .out = &traced.eval.output },
        }) |surface| {
            if (surface.out.diagnostics.len != 0) {
                for (surface.out.diagnostics) |diag| {
                    std.debug.print("  {s}: {s}\n", .{ surface.label, diag.message });
                }
                std.debug.print("case {d} ({s}): diagnostics on {s} surface\n", .{ i, case.bare, surface.label });
                return error.AliasCaseDiagnostics;
            }
        }

        // Both surfaces must record exactly the two plots.
        try testing.expectEqual(@as(usize, 2), interp.output.plots.len);
        try testing.expectEqual(@as(usize, 2), traced.eval.output.plots.len);

        const bare_eval = findInPlots(interp.output.plots, "bare", bar_count) orelse return error.MissingBarePlot;
        const named_eval = findInPlots(interp.output.plots, "named", bar_count) orelse return error.MissingNamedPlot;
        const bare_ir = findInPlots(traced.eval.output.plots, "bare", bar_count) orelse return error.MissingBarePlot;
        const named_ir = findInPlots(traced.eval.output.plots, "named", bar_count) orelse return error.MissingNamedPlot;

        for (0..bar_count) |bar| {
            if (!Value.eql(bare_eval[bar], named_eval[bar])) {
                std.debug.print(
                    "case {d} {s} vs {s}: eval bar {d}: bare {s} != namespaced {s}\n",
                    .{ i, case.bare, case.named, bar, bare_eval[bar].typeName(), named_eval[bar].typeName() },
                );
                return error.AliasBareNamedMismatch;
            }
            if (!Value.eql(bare_ir[bar], named_ir[bar])) {
                std.debug.print(
                    "case {d} {s} vs {s}: ir bar {d}: bare {s} != namespaced {s}\n",
                    .{ i, case.bare, case.named, bar, bare_ir[bar].typeName(), named_ir[bar].typeName() },
                );
                return error.AliasBareNamedMismatch;
            }
            if (!Value.eql(bare_eval[bar], bare_ir[bar])) {
                std.debug.print(
                    "case {d} {s}: eval vs ir bar {d}: {s} != {s}\n",
                    .{ i, case.bare, bar, bare_eval[bar].typeName(), bare_ir[bar].typeName() },
                );
                return error.AliasSurfaceMismatch;
            }
            if (!Value.eql(named_eval[bar], named_ir[bar])) {
                std.debug.print(
                    "case {d} {s}: eval vs ir bar {d}: {s} != {s}\n",
                    .{ i, case.named, bar, named_eval[bar].typeName(), named_ir[bar].typeName() },
                );
                return error.AliasSurfaceMismatch;
            }
            if (case.expect_na) {
                try testing.expect(bare_eval[bar] == .na);
                try testing.expect(named_eval[bar] == .na);
                try testing.expect(bare_ir[bar] == .na);
                try testing.expect(named_ir[bar] == .na);
            }
        }

        // Vacuous-parity guard: non-request cases must produce at least one
        // non-na value in the namespaced column (otherwise the case proved nothing).
        if (!case.expect_na) {
            var any_non_na = false;
            for (named_eval) |v| {
                if (v != .na) any_non_na = true;
            }
            if (!any_non_na) {
                std.debug.print("case {d} ({s}): all values na on a non-request case\n", .{ i, case.named });
                return error.AliasCaseVacuous;
            }
        }
    }

    std.debug.print("alias surface parity: {d} cases x 2 surfaces, diagnostics empty, bare == namespaced\n", .{cases.len});
}

fn findInPlots(plots: []const eval.PlotRecord, name: []const u8, expected_len: usize) ?[]const Value {
    for (plots) |plot| {
        if (std.mem.eql(u8, plot.name, name)) {
            if (plot.values.len != expected_len) {
                std.debug.print("plot {s}: expected {d} bars, got {d}\n", .{ name, expected_len, plot.values.len });
                return null;
            }
            return plot.values;
        }
    }
    return null;
}
