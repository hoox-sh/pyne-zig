// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Bare v3/v4 builtin spellings that resolve to an implemented namespaced
//! handler.
//!
//! PYNE 0.7.6 registers both the bare spelling and the namespaced spelling to
//! the **same handler object** for every row here (verified by comparing
//! `BuiltinEvaluator._build_builtin_map()` entries). E9c therefore does not
//! duplicate formulas: the bare name is a dispatch alias to the already
//! implemented target, preserving the call-site id so per-call-site series
//! state stays independent, exactly as PYNE keys it.
//!
//! Two sources, both checked in:
//!
//! - `parity/bare-aliases.tsv` `bucket == alias` (99 rows still missing when
//!   E9c started; `log` was already the math-log alias).
//! - the bare legacy names from the PYNE-parity survey that have an
//!   implemented `ta.<name>` target (91 rows). `box`, `fixnan` and
//!   `tickerid` have no namespaced target and live in `builtins.zig`.
//!
//! `cmo` and `dev` appear in both source sets; the table has one row each.
//! `willr`/`wpr` both target `ta.wpr` (PYNE's canonical v6 spelling).
//!
//! E9c1 registers every row here as a registry name bound to the target's
//! handler object. Bare names with no namespaced target (`plot`, `hline`,
//! `fixnan`, `strategy`, `tickerid`, the declarations, …) are deliberately
//! absent — they are tracked for E9c2.

const std = @import("std");

pub const Alias = struct {
    bare: []const u8,
    target: []const u8,
};

pub const table = [_]Alias{
    .{ .bare = "abs", .target = "math.abs" },
    .{ .bare = "accdist", .target = "ta.accdist" },
    .{ .bare = "acceleration_factor", .target = "ta.acceleration_factor" },
    .{ .bare = "acos", .target = "math.acos" },
    .{ .bare = "ad", .target = "ta.accdist" },
    .{ .bare = "advanced_breakout_detector", .target = "ta.advanced_breakout_detector" },
    .{ .bare = "adx", .target = "ta.adx" },
    .{ .bare = "alma", .target = "ta.alma" },
    .{ .bare = "ao", .target = "ta.ao" },
    .{ .bare = "apo", .target = "ta.apo" },
    .{ .bare = "aroon", .target = "ta.aroon" },
    .{ .bare = "asin", .target = "math.asin" },
    .{ .bare = "atan", .target = "math.atan" },
    .{ .bare = "atr", .target = "ta.atr" },
    .{ .bare = "atr_normalized", .target = "ta.atr_normalized" },
    .{ .bare = "atr_stop", .target = "ta.atr_stop" },
    .{ .bare = "avg", .target = "math.avg" },
    .{ .bare = "barssince", .target = "ta.barssince" },
    .{ .bare = "bb", .target = "ta.bb" },
    .{ .bare = "bb_pct", .target = "ta.bb_pct" },
    .{ .bare = "bbw", .target = "ta.bbw" },
    .{ .bare = "beta", .target = "ta.beta" },
    .{ .bare = "bid_ask_imbalance", .target = "ta.bid_ask_imbalance" },
    .{ .bare = "breakeven_level", .target = "ta.breakeven_level" },
    .{ .bare = "breakout_detection", .target = "ta.breakout_detection" },
    .{ .bare = "cci", .target = "ta.cci" },
    .{ .bare = "ceil", .target = "math.ceil" },
    .{ .bare = "change", .target = "ta.change" },
    .{ .bare = "cmf", .target = "ta.cmf" },
    .{ .bare = "cmo", .target = "ta.cmo" },
    .{ .bare = "cog", .target = "ta.cog" },
    .{ .bare = "comovement", .target = "ta.comovement" },
    .{ .bare = "contrarian_signal", .target = "ta.contrarian_signal" },
    .{ .bare = "correlation", .target = "ta.correlation" },
    .{ .bare = "correlation_filter", .target = "ta.correlation_filter" },
    .{ .bare = "cos", .target = "math.cos" },
    .{ .bare = "cross", .target = "ta.cross" },
    .{ .bare = "crossover", .target = "ta.crossover" },
    .{ .bare = "crossunder", .target = "ta.crossunder" },
    .{ .bare = "crowd_sentiment", .target = "ta.crowd_sentiment" },
    .{ .bare = "cum", .target = "ta.cum" },
    .{ .bare = "cumulative_delta", .target = "ta.cumulative_delta" },
    .{ .bare = "dema", .target = "ta.dema" },
    .{ .bare = "dev", .target = "ta.dev" },
    .{ .bare = "divergence_detector", .target = "ta.divergence_detector" },
    .{ .bare = "dmi", .target = "ta.dmi" },
    .{ .bare = "donchian", .target = "ta.donchian" },
    .{ .bare = "double_top_bottom", .target = "ta.double_top_bottom" },
    .{ .bare = "dpo", .target = "ta.dpo" },
    .{ .bare = "drawdown_recovery_level", .target = "ta.drawdown_recovery_level" },
    .{ .bare = "economic_impact_score", .target = "ta.economic_impact_score" },
    .{ .bare = "ema", .target = "ta.ema" },
    .{ .bare = "ema_cross_signal", .target = "ta.ema_cross_signal" },
    .{ .bare = "employment_cycle_indicator", .target = "ta.employment_cycle_indicator" },
    .{ .bare = "emv", .target = "ta.emv" },
    .{ .bare = "engulfing", .target = "ta.engulfing" },
    .{ .bare = "exp", .target = "math.exp" },
    .{ .bare = "expected_value", .target = "ta.expected_value" },
    .{ .bare = "falling", .target = "ta.falling" },
    .{ .bare = "fear_greed_index", .target = "ta.fear_greed_index" },
    .{ .bare = "floor", .target = "math.floor" },
    .{ .bare = "fractal", .target = "ta.fractal" },
    .{ .bare = "gamma_levels", .target = "ta.gamma_levels" },
    .{ .bare = "gap_detector", .target = "ta.gap_detector" },
    .{ .bare = "garman_klass", .target = "ta.garman_klass" },
    .{ .bare = "gdp_growth_proxy", .target = "ta.gdp_growth_proxy" },
    .{ .bare = "hammer", .target = "ta.hammer" },
    .{ .bare = "heikinashi", .target = "ticker.heikinashi" },
    .{ .bare = "highest", .target = "ta.highest" },
    .{ .bare = "highestbars", .target = "ta.highestbars" },
    .{ .bare = "hma", .target = "ta.hma" },
    .{ .bare = "ichimoku", .target = "ta.ichimoku" },
    .{ .bare = "iii", .target = "ta.iii" },
    .{ .bare = "inflation_proxy_indicator", .target = "ta.inflation_proxy_indicator" },
    .{ .bare = "inside_bar_pattern", .target = "ta.inside_bar_pattern" },
    .{ .bare = "intelligent_strategy_synthesizer", .target = "ta.intelligent_strategy_synthesizer" },
    .{ .bare = "kagi", .target = "ticker.kagi" },
    .{ .bare = "kama", .target = "ta.kama" },
    .{ .bare = "kc", .target = "ta.kc" },
    .{ .bare = "kcw", .target = "ta.kcw" },
    .{ .bare = "kelly_criterion", .target = "ta.kelly_criterion" },
    .{ .bare = "klinger", .target = "ta.klinger" },
    .{ .bare = "kst", .target = "ta.kst" },
    .{ .bare = "kurtosis", .target = "ta.kurtosis" },
    .{ .bare = "linebreak", .target = "ticker.linebreak" },
    .{ .bare = "linreg", .target = "ta.linreg" },
    .{ .bare = "liquidity_score", .target = "ta.liquidity_score" },
    .{ .bare = "log10", .target = "math.log10" },
    .{ .bare = "lowest", .target = "ta.lowest" },
    .{ .bare = "lowestbars", .target = "ta.lowestbars" },
    .{ .bare = "macd", .target = "ta.macd" },
    .{ .bare = "macd_signal", .target = "ta.macd_signal" },
    .{ .bare = "market_condition", .target = "ta.market_condition" },
    .{ .bare = "market_structure_pivot", .target = "ta.market_structure_pivot" },
    .{ .bare = "market_timing_index", .target = "ta.market_timing_index" },
    .{ .bare = "max", .target = "math.max" },
    .{ .bare = "max_loss_level", .target = "ta.max_loss_level" },
    .{ .bare = "mean_reversion_entry", .target = "ta.mean_reversion_entry" },
    .{ .bare = "mean_reversion_score", .target = "ta.mean_reversion_score" },
    .{ .bare = "median", .target = "ta.median" },
    .{ .bare = "mfi", .target = "ta.mfi" },
    .{ .bare = "min", .target = "math.min" },
    .{ .bare = "mode", .target = "ta.mode" },
    .{ .bare = "mom", .target = "ta.mom" },
    .{ .bare = "momentum_divergence", .target = "ta.momentum_divergence" },
    .{ .bare = "momentum_filter", .target = "ta.momentum_filter" },
    .{ .bare = "multi_timeframe_signal", .target = "ta.multi_timeframe_signal" },
    .{ .bare = "nvi", .target = "ta.nvi" },
    .{ .bare = "obv", .target = "ta.obv" },
    .{ .bare = "optimal_entry_zone", .target = "ta.optimal_entry_zone" },
    .{ .bare = "order_flow_imbalance", .target = "ta.order_flow_imbalance" },
    .{ .bare = "parkinson", .target = "ta.parkinson" },
    .{ .bare = "percentile_linear_interpolation", .target = "ta.percentile_linear_interpolation" },
    .{ .bare = "percentile_nearest_rank", .target = "ta.percentile_nearest_rank" },
    .{ .bare = "percentrank", .target = "ta.percentrank" },
    .{ .bare = "pivot_point_levels", .target = "ta.pivot_point_levels" },
    .{ .bare = "pivothigh", .target = "ta.pivothigh" },
    .{ .bare = "pivotlow", .target = "ta.pivotlow" },
    .{ .bare = "pointfigure", .target = "ticker.pointfigure" },
    .{ .bare = "position_sizing", .target = "ta.position_sizing" },
    .{ .bare = "position_sizing_score", .target = "ta.position_sizing_score" },
    .{ .bare = "pow", .target = "math.pow" },
    .{ .bare = "probability_of_movement", .target = "ta.probability_of_movement" },
    .{ .bare = "profit_lock_level", .target = "ta.profit_lock_level" },
    .{ .bare = "pullback_bounce_level", .target = "ta.pullback_bounce_level" },
    .{ .bare = "pvi", .target = "ta.pvi" },
    .{ .bare = "pvt", .target = "ta.pvt" },
    .{ .bare = "r_squared", .target = "ta.r_squared" },
    .{ .bare = "random", .target = "math.random" },
    .{ .bare = "rci", .target = "ta.rci" },
    .{ .bare = "regime_adaptive_signal", .target = "ta.regime_adaptive_signal" },
    .{ .bare = "renko", .target = "ticker.renko" },
    .{ .bare = "rising", .target = "ta.rising" },
    .{ .bare = "risk_reward_asymmetry", .target = "ta.risk_reward_asymmetry" },
    .{ .bare = "risk_reward_ratio", .target = "ta.risk_reward_ratio" },
    .{ .bare = "rma", .target = "ta.rma" },
    .{ .bare = "roc", .target = "ta.roc" },
    .{ .bare = "round", .target = "math.round" },
    .{ .bare = "round_to_mintick", .target = "math.round_to_mintick" },
    .{ .bare = "rsi", .target = "ta.rsi" },
    .{ .bare = "rsi_divergence", .target = "ta.rsi_divergence" },
    .{ .bare = "rsi_oversold_overbought", .target = "ta.rsi_oversold_overbought" },
    .{ .bare = "sar", .target = "ta.sar" },
    .{ .bare = "security", .target = "request.security" },
    .{ .bare = "security_lower_tf", .target = "request.security_lower_tf" },
    .{ .bare = "sign", .target = "math.sign" },
    .{ .bare = "signal_confluence", .target = "ta.signal_confluence" },
    .{ .bare = "sin", .target = "math.sin" },
    .{ .bare = "skewness", .target = "ta.skewness" },
    .{ .bare = "sma", .target = "ta.sma" },
    .{ .bare = "sma_weighted", .target = "ta.sma_weighted" },
    .{ .bare = "smart_money_flow", .target = "ta.smart_money_flow" },
    .{ .bare = "spread_analysis", .target = "ta.spread_analysis" },
    .{ .bare = "sqrt", .target = "math.sqrt" },
    .{ .bare = "stdev", .target = "ta.stdev" },
    .{ .bare = "stoch", .target = "ta.stoch" },
    .{ .bare = "stoch_smooth", .target = "ta.stoch_smooth" },
    .{ .bare = "stochrsi", .target = "ta.stochrsi" },
    .{ .bare = "strategy_score", .target = "ta.strategy_score" },
    .{ .bare = "sum", .target = "math.sum" },
    .{ .bare = "supertrend", .target = "ta.supertrend" },
    .{ .bare = "swma", .target = "ta.swma" },
    .{ .bare = "tan", .target = "math.tan" },
    .{ .bare = "tema", .target = "ta.tema" },
    .{ .bare = "tonumber", .target = "str.tonumber" },
    .{ .bare = "tostring", .target = "str.tostring" },
    .{ .bare = "trailing_exit_level", .target = "ta.trailing_exit_level" },
    .{ .bare = "trend_confirmation_score", .target = "ta.trend_confirmation_score" },
    .{ .bare = "trend_strength", .target = "ta.trend_strength" },
    .{ .bare = "tsi", .target = "ta.tsi" },
    .{ .bare = "uo", .target = "ta.uo" },
    .{ .bare = "valuewhen", .target = "ta.valuewhen" },
    .{ .bare = "variance", .target = "ta.variance" },
    .{ .bare = "voi", .target = "ta.voi" },
    .{ .bare = "volatility_regime", .target = "ta.volatility_regime" },
    .{ .bare = "volatility_regime_score", .target = "ta.volatility_regime_score" },
    .{ .bare = "volume_momentum", .target = "ta.volume_momentum" },
    .{ .bare = "volume_profile_high", .target = "ta.volume_profile_high" },
    .{ .bare = "volume_profile_low", .target = "ta.volume_profile_low" },
    .{ .bare = "volume_thrust", .target = "ta.volume_thrust" },
    .{ .bare = "volume_weighted_momentum", .target = "ta.volume_weighted_momentum" },
    .{ .bare = "vpt", .target = "ta.pvt" },
    .{ .bare = "vwap", .target = "ta.vwap" },
    .{ .bare = "vwma", .target = "ta.vwma" },
    .{ .bare = "wad", .target = "ta.wad" },
    .{ .bare = "willr", .target = "ta.wpr" },
    .{ .bare = "wma", .target = "ta.wma" },
    .{ .bare = "wpr", .target = "ta.wpr" },
    .{ .bare = "wvad", .target = "ta.wvad" },
    .{ .bare = "zigzag", .target = "ta.zigzag" },
};

const by_name = std.StaticStringMap([]const u8).initComptime(blk: {
    var pairs: [table.len]struct { []const u8, []const u8 } = undefined;
    for (table, 0..) |row, i| pairs[i] = .{ row.bare, row.target };
    break :blk pairs;
});

/// Target tag for a bare alias, or `null` when the name is not an alias.
pub fn target(name: []const u8) ?[]const u8 {
    return by_name.get(name);
}

test "aliases: table is unique and every target is namespaced" {
    var seen = std.StringHashMap(void).init(std.testing.allocator);
    defer seen.deinit();
    for (table) |row| {
        try std.testing.expect(row.target.len > row.bare.len);
        try std.testing.expect(std.mem.indexOfScalar(u8, row.target, '.') != null);
        try std.testing.expect(!seen.contains(row.bare));
        try seen.put(row.bare, {});
    }
}

test "aliases: spot checks" {
    try std.testing.expectEqualStrings("ta.sma", target("sma").?);
    try std.testing.expectEqualStrings("ta.wpr", target("willr").?);
    try std.testing.expectEqualStrings("ta.accdist", target("ad").?);
    try std.testing.expectEqualStrings("request.security", target("security").?);
    try std.testing.expect(target("strategy") == null);
    try std.testing.expect(target("box") == null);
}
