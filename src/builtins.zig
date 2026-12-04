// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Production builtin registry — E1 through E8b.
//!
//! Registers exactly the PYNE 0.7.6 names implemented by these slices:
//!
//! - E1a: the `math.*` namespace (25 registry names), `runtime.error`, and
//!   the bare `iff` / `string` casts.
//! - E1b: every `str.*` name (19), every `color.*` name plus bare `color`
//!   (26), every `input.*` name plus bare `input` (14), bare `na` / `nz`,
//!   the three `plot.linestyle_*` names, and `array.from` (the mutable array
//!   constructor the `str.join` golden rows need). `input.enum` landed with
//!   Phase 5a once the evaluator learned `enum` declarations.
//! - E2: the fourteen bare time intrinsics plus `offset`/`max_bars_back`.
//! - E3a: the three core `request.*` names behind [`request.RequestProvider`]
//!   (`security`, `security_lower_tf`, `seed`).
//! - E3b: the seven fundamental `request.*` names (`dividends`, `earnings`,
//!   `splits`, `financial`, `quandl`, `economic`, `currency_rate`) and
//!   `request.footprint`, all behind the same provider seam (null hook →
//!   `na`).
//! - E4a–E4c: the 80 standard `ta.*` names.
//! - E5a: the 47 `strategy.*` names in [`strategy.zig`](strategy.zig) — the
//!   order/effect handlers plus the ledger accessors and constants.
//! - E5b: the 37 `strategy.*` performance aggregates and sizing/avg-price
//!   constants.
//! - E5c: the six `strategy.risk.*` gates and the three
//!   `strategy.commission.*` constants (93 dotted `strategy.*` names; the
//!   E9c2 tail completes the 94th, `strategy.opentrades.capital_held`).
//! - E6a: the 40 mutable-array kernels in [`array.zig`](array.zig); the
//!   registry adapter is [`arrayCall`] and `array.from` builds the same
//!   mutable value.
//! - E6b: the seven drawing-object array constructors (aliases of
//!   `array.new`, exact PYNE 0.7.6 spellings incl. the dotted
//!   `array.new_chart.point`) and the eleven `map.*` names in
//!   [`map.zig`](map.zig); the registry adapters are the shared `arrayCall`
//!   and [`mapCall`].
//! - E6c/E6d: the 74 `matrix.*` names in [`matrix.zig`](matrix.zig) — the
//!   mutable f64 matrix value plus construction, element access, shape,
//!   arithmetic, structural verbs, statistics, predicates, the eigen tail and
//!   the hand-rolled linear-algebra kernels. The adapter is [`matrixCall`].
//! - E7a + E7b: the 133 drawing names in [`drawing.zig`](drawing.zig) —
//!   the five `chart.point.*` factories, the 23 `line.*` names (including
//!   `line.set_xloc` and the `line.fill` linefill alias), the 28 `label.*`
//!   names, the 31 `box.*` names, the 14 `polyline.*` names, the 6
//!   `linefill.*` names and the 26 `table.*` names. Records live in
//!   `EvalOutput.drawings`; no rendering. The adapter is [`drawingCall`].
//! - E8a: the nine `ticker.*` symbol-string builders (PYNE `TickerInfo.__str__`
//!   text; session/adjustment/style metadata is accepted and dropped), the
//!   `alert` builtin plus the three `alert.freq_*` value constants (PYNE
//!   frequency gating, record-only into `EvalOutput.alerts`; no delivery),
//!   and the three `log.*` recorders (PYNE `format_log_message`, record-only
//!   into `EvalOutput.logs`; no I/O). Bare `log` is PYNE's **math-log alias**
//!   (`numeric.py`), not a logger — it shares [`mathLog`]. `alertcondition`
//!   is a separate registry name and remains missing.
//!
//! `input.enum` is registered (Phase 5a): PYNE's handler returns a
//! user-declared enum member, and `evalStmt.EnumDef` now binds the enum as an
//! ordered member map, so the handler returns the selected `defval` exactly
//! like PYNE's `_resolve_override` path with no host override.
//!
//! Bare aliases (`abs` → `math.abs`, `sma` → `ta.sma`, …) are registry names
//! too and have been registered since E9c1: each bare spelling binds the
//! exact handler object its namespaced target is registered under (PYNE
//! registers one handler under both spellings), driven by
//! [`aliases.table`]. Bare names with no namespaced target are the E9c2
//! declarations: every name in [`declarations.names`] (`bool`, `int`,
//! `float`, `indicator`, `study`, `library`, `strategy`, `timestamp`, the
//! plot family, `alertcondition`, …) plus `box`, `fixnan`, `tickerid`
//! (legacy.zig). All of them are implemented and registered. No name is
//! registered here unless it is implemented.
//!
//! # Source of truth
//!
//! PYNE (`pynescript/ast/evaluator/builtins/{numeric,strings,color,input}.py`,
//! `ticker.py`, `alerts.py` and `logging.py`) is authoritative. pyne-rust is
//! only a reference: where it diverges (variadic `math.sum`, `str.match`
//! literal-only, `str.format_time` single-pass, `str.tostring` format subset,
//! raw-record `alert()` without PYNE's frequency gating), this module follows
//! PYNE and the divergence is recorded in `docs/port/PARITY.md`.
//!
//! # Error policy
//!
//! PYNE raises on arity/type/domain errors. The engine records an
//! [`eval.EvalDiagnostic`] once per call site and returns `na`; it never
//! throws a Zig error for a Pine runtime failure. Allocation failure remains
//! [`eval.EvalError`].
//!
//! # Documented divergences (see PARITY.md)
//!
//! - `math.random` is a deterministic SplitMix64 stream seeded per run
//!   (`eval.Options.random_seed`, default [`eval.DEFAULT_RANDOM_SEED`]) rather
//!   than Python's unseeded global RNG. Both surfaces share one stream.
//! - Integer-valued results use `i64`; PYNE returns arbitrary-precision
//!   Python ints. Results outside `i64` become `na` plus a diagnostic.
//! - `math.sum`/`math.avg` accept tuples and, since E6a, mutable arrays;
//!   `math.sum(series, length)` works when the source argument is a
//!   series-backed name.
//! - `str.match` is literal-only: a regex metacharacter is one diagnostic and
//!   `na`, never a silent wrong answer (no regex engine is vendored).
//! - `str.format_time` keeps PYNE's sequential replacement order (including
//!   its replacement-corruption quirk); pyne-rust's single-pass divergence is
//!   not inherited. IANA timezone names fall back to UTC (no tzdata).
//! - Color values stringify as PYNE `Color.__str__` (`#RRGGBBAA` uppercase);
//!   `#rrggbb` literals stay source text. The golden harness canonicalises
//!   both to the TSV's lowercase 6/8-digit form.
//! - `array.from` constructs the E6a mutable array; the 40 `array.*` kernels
//!   live in [`array.zig`](array.zig), the seven object constructors there
//!   alias `array.new`, and the 11 `map.*` kernels live in
//!   [`map.zig`](map.zig). `str(map)`/`string(map)` renders as `map(N)`,
//!   like PYNE's `Map.__repr__`.
//! - E6c matrices store a row-major `f64` grid: `int`/`float`/`bool` cells
//!   widen to `f64`, `na` is NaN, and `matrix.get` returns a float where PYNE
//!   may return the original int. `str(matrix)` renders `matrix(RxC)`, like
//!   PYNE's `Matrix.__repr__`.

const std = @import("std");
const aliases = @import("aliases.zig");
const ast = @import("ast.zig");
const ast_dump = @import("ast_dump.zig");
const array_mod = @import("array.zig");
const constants = @import("constants.zig");
const declarations = @import("declarations.zig");
const drawing_mod = @import("drawing.zig");
const eval = @import("eval.zig");
const footprint_mod = @import("footprint.zig");
const legacy = @import("legacy.zig");
const map_mod = @import("map.zig");
const matrix_mod = @import("matrix.zig");
const request = @import("request.zig");
const strategy_mod = @import("strategy.zig");
const stringify = @import("stringify.zig");
const ta = @import("ta.zig");
const time_intrinsics = @import("time_intrinsics.zig");
const timeframe_mod = @import("timeframe.zig");
const unicode_case = @import("unicode_case.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const CallSite = eval.CallSite;
pub const Context = eval.Context;
pub const Builtin = eval.Builtin;
pub const BuiltinFn = eval.BuiltinFn;
pub const BuiltinRegistry = eval.BuiltinRegistry;
pub const EvalError = eval.EvalError;

/// Exact registry spellings implemented by E1a–E9c2. The golden test and the
/// manifest use this list as the single in-code inventory; no name is listed
/// here that `registerAll` does not actually register.
pub const registered_names = [_][]const u8{
    // E1a — math.* (25)
    "math.abs",
    "math.acos",
    "math.asin",
    "math.atan",
    "math.avg",
    "math.ceil",
    "math.cos",
    "math.exp",
    "math.floor",
    "math.isfinite",
    "math.log",
    "math.log10",
    "math.max",
    "math.min",
    "math.pow",
    "math.random",
    "math.round",
    "math.round_to_mintick",
    "math.sign",
    "math.sin",
    "math.sqrt",
    "math.sum",
    "math.tan",
    "math.todegrees",
    "math.toradians",
    // E1a — runtime / bare casts
    "runtime.error",
    "iff",
    "string",
    // E1b — str.* (19)
    "str.contains",
    "str.endswith",
    "str.format",
    "str.format_time",
    "str.join",
    "str.length",
    "str.lower",
    "str.match",
    "str.pos",
    "str.repeat",
    "str.replace",
    "str.replace_all",
    "str.split",
    "str.startswith",
    "str.substring",
    "str.tonumber",
    "str.tostring",
    "str.trim",
    "str.upper",
    // E1b — color (25 dotted + bare alias)
    "color",
    "color.aqua",
    "color.b",
    "color.black",
    "color.blue",
    "color.from_gradient",
    "color.fuchsia",
    "color.g",
    "color.gray",
    "color.green",
    "color.grey",
    "color.lime",
    "color.maroon",
    "color.navy",
    "color.new",
    "color.olive",
    "color.orange",
    "color.purple",
    "color.r",
    "color.red",
    "color.rgb",
    "color.silver",
    "color.t",
    "color.teal",
    "color.white",
    "color.yellow",
    // E1b — input (13 dotted + bare alias). `input.enum` is the last name
    // (Phase 5a): the evaluator now binds enum declarations, so the handler
    // can return the selected member.
    "input",
    "input.bool",
    "input.color",
    "input.enum",
    "input.float",
    "input.int",
    "input.price",
    "input.session",
    "input.source",
    "input.string",
    "input.symbol",
    "input.text_area",
    "input.time",
    "input.timeframe",
    // E1b — bare na/nz
    "na",
    "nz",
    // E1b — plot linestyle constants
    "plot.linestyle_dashed",
    "plot.linestyle_dotted",
    "plot.linestyle_solid",
    // E9c2 — plot style constants (PYNE dispatch-map strings)
    "plot.style_area",
    "plot.style_areabr",
    "plot.style_circles",
    "plot.style_columns",
    "plot.style_cross",
    "plot.style_histogram",
    "plot.style_line",
    "plot.style_linebr",
    "plot.style_stepline",
    "plot.style_stepline_diamond",
    "plot.style_steplinebr",
    // E1b — mutable array constructor required by str.join golden rows
    "array.from",
    // E6a + E9c2 — array core (44 names; array.from above now builds the
    // mutable array type)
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
    "array.join",
    "array.indexof",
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
    // E6b — array object constructors: aliases of `array.new`, exact PYNE
    // 0.7.6 spellings incl. the dotted `array.new_chart.point` (7)
    "array.new_line",
    "array.new_label",
    "array.new_box",
    "array.new_polyline",
    "array.new_linefill",
    "array.new_table",
    "array.new_chart.point",
    // E9c2 — typed + camelCase constructors: all aliases of `array.new` (16)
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
    // E6b — map.* core (11)
    "map.new",
    "map.put",
    "map.get",
    "map.remove",
    "map.clear",
    "map.copy",
    "map.contains",
    "map.keys",
    "map.values",
    "map.size",
    "map.put_all",
    // E6c — matrix core (40 names)
    "matrix.new",
    "matrix.row",
    "matrix.col",
    "matrix.get",
    "matrix.set",
    "matrix.rows",
    "matrix.columns",
    "matrix.elements_count",
    "matrix.copy",
    "matrix.fill",
    "matrix.sum",
    "matrix.avg",
    "matrix.min",
    "matrix.max",
    "matrix.diff",
    "matrix.mult",
    "matrix.transpose",
    "matrix.is_square",
    "matrix.is_zero",
    "matrix.is_identity",
    "matrix.add_row",
    "matrix.add_col",
    "matrix.remove_row",
    "matrix.remove_col",
    "matrix.swap_rows",
    "matrix.swap_columns",
    "matrix.reshape",
    "matrix.concat",
    "matrix.submatrix",
    "matrix.reverse",
    "matrix.sort",
    "matrix.median",
    "matrix.mode",
    "matrix.trace",
    "matrix.det",
    "matrix.inv",
    "matrix.pinv",
    "matrix.rank",
    "matrix.kron",
    "matrix.pow",
    // E6d: the 34 matrix statistics/predicate/linalg-tail names.
    "matrix.avg_all",
    "matrix.avg_col",
    "matrix.avg_row",
    "matrix.copy_col",
    "matrix.copy_row",
    "matrix.eigenvalues",
    "matrix.eigenvectors",
    "matrix.fill_col",
    "matrix.fill_diagonal",
    "matrix.fill_row",
    "matrix.is_antidiagonal",
    "matrix.is_antisymmetric",
    "matrix.is_binary",
    "matrix.is_diagonal",
    "matrix.is_stochastic",
    "matrix.is_symmetric",
    "matrix.is_triangular",
    "matrix.max_all",
    "matrix.max_col",
    "matrix.max_row",
    "matrix.min_all",
    "matrix.min_col",
    "matrix.min_row",
    "matrix.mode_all",
    "matrix.mode_col",
    "matrix.mode_row",
    "matrix.reverse_cols",
    "matrix.reverse_rows",
    "matrix.sort_indices",
    "matrix.stdev",
    "matrix.sum_all",
    "matrix.sum_col",
    "matrix.sum_row",
    "matrix.variance",
    // E2 — bare time intrinsics + scalar tail (16)
    "timenow",
    "time_close",
    "time_tradingday",
    "year",
    "month",
    "weekofyear",
    "dayofyear",
    "dayofmonth",
    "dayofweek",
    "hour",
    "minute",
    "second",
    "last_bar_index",
    "last_bar_time",
    "offset",
    "max_bars_back",
    // E9c2 — timeframe.* (15): chart-period values + conversions/change
    "timeframe.change",
    "timeframe.from_seconds",
    "timeframe.in_seconds",
    "timeframe.isdaily",
    "timeframe.isdwm",
    "timeframe.ishours",
    "timeframe.isinseconds",
    "timeframe.isintraday",
    "timeframe.isminutes",
    "timeframe.ismonthly",
    "timeframe.isseconds",
    "timeframe.isweekly",
    "timeframe.main_period",
    "timeframe.multiplier",
    "timeframe.period",
    // E9c2 — syminfo.* chart-symbol accessors (2)
    "syminfo.prefix",
    "syminfo.ticker",
    // E3a — request.* core seam (3 of 11)
    "request.security",
    "request.security_lower_tf",
    "request.seed",
    // E3b — request.* fundamentals + footprint (8 of 11)
    "request.dividends",
    "request.earnings",
    "request.splits",
    "request.financial",
    "request.quandl",
    "request.economic",
    "request.currency_rate",
    "request.footprint",
    // E4a — ta.* first wave (27)
    "ta.sma",
    "ta.ema",
    "ta.rma",
    "ta.wma",
    "ta.vwma",
    "ta.hma",
    "ta.dema",
    "ta.tema",
    "ta.alma",
    "ta.swma",
    "ta.kama",
    "ta.change",
    "ta.mom",
    "ta.roc",
    "ta.cum",
    "ta.cross",
    "ta.crossover",
    "ta.crossunder",
    "ta.highest",
    "ta.lowest",
    "ta.highestbars",
    "ta.lowestbars",
    "ta.sum",
    "ta.range",
    "ta.stdev",
    "ta.dev",
    "ta.variance",
    // E4b — ta.* second wave (20)
    "ta.atr",
    "ta.tr",
    "ta.barssince",
    "ta.valuewhen",
    "ta.rising",
    "ta.falling",
    "ta.median",
    "ta.mode",
    "ta.percentrank",
    "ta.percentile_linear_interpolation",
    "ta.percentile_nearest_rank",
    "ta.linreg",
    "ta.cog",
    "ta.rsi",
    "ta.macd",
    "ta.bb",
    "ta.bbw",
    "ta.kc",
    "ta.kcw",
    "ta.stoch",
    // E4c — ta.* final standard wave (33)
    "ta.obv",
    "ta.accdist",
    "ta.ad",
    "ta.wpr",
    "ta.cci",
    "ta.mfi",
    "ta.cmo",
    "ta.tsi",
    "ta.ao",
    "ta.aroon",
    "ta.uo",
    "ta.vpt",
    "ta.cmf",
    "ta.dpo",
    "ta.kst",
    "ta.supertrend",
    "ta.sar",
    "ta.pivothigh",
    "ta.pivotlow",
    "ta.donchian",
    "ta.ichimoku",
    "ta.vwap",
    "ta.wad",
    "ta.wvad",
    "ta.nvi",
    "ta.pvi",
    "ta.pvt",
    "ta.iii",
    "ta.correlation",
    "ta.beta",
    "ta.r_squared",
    "ta.kurtosis",
    "ta.skewness",
    // E9a — PYNE extension `ta.*`, first half (40)
    "ta.acceleration_factor",
    "ta.advanced_breakout_detector",
    "ta.adx",
    "ta.apo",
    "ta.atr_normalized",
    "ta.atr_stop",
    "ta.bb_pct",
    "ta.bid_ask_imbalance",
    "ta.breakeven_level",
    "ta.breakout_detection",
    "ta.comovement",
    "ta.contrarian_signal",
    "ta.correlation_filter",
    "ta.crowd_sentiment",
    "ta.cumulative_delta",
    "ta.divergence_detector",
    "ta.dmi",
    "ta.double_top_bottom",
    "ta.drawdown_recovery_level",
    "ta.economic_impact_score",
    "ta.ema_cross_signal",
    "ta.employment_cycle_indicator",
    "ta.emv",
    "ta.engulfing",
    "ta.expected_value",
    "ta.fear_greed_index",
    "ta.fractal",
    "ta.gamma_levels",
    "ta.gap_detector",
    "ta.garman_klass",
    "ta.gdp_growth_proxy",
    "ta.hammer",
    "ta.inflation_proxy_indicator",
    "ta.inside_bar_pattern",
    "ta.intelligent_strategy_synthesizer",
    "ta.kelly_criterion",
    "ta.klinger",
    "ta.liquidity_score",
    "ta.macd_signal",
    "ta.market_condition",
    // E9b — remaining PYNE extension `ta.*` (45)
    "ta.market_structure_pivot",
    "ta.market_timing_index",
    "ta.max",
    "ta.max_loss_level",
    "ta.mean_reversion_entry",
    "ta.mean_reversion_score",
    "ta.min",
    "ta.momentum_divergence",
    "ta.momentum_filter",
    "ta.multi_timeframe_signal",
    "ta.optimal_entry_zone",
    "ta.order_flow_imbalance",
    "ta.parkinson",
    "ta.pivot_point_levels",
    "ta.position_sizing",
    "ta.position_sizing_score",
    "ta.probability_of_movement",
    "ta.profit_lock_level",
    "ta.pullback_bounce_level",
    "ta.rci",
    "ta.regime_adaptive_signal",
    "ta.risk_reward_asymmetry",
    "ta.risk_reward_ratio",
    "ta.rsi_divergence",
    "ta.rsi_oversold_overbought",
    "ta.signal_confluence",
    "ta.sma_weighted",
    "ta.smart_money_flow",
    "ta.spread_analysis",
    "ta.stoch_smooth",
    "ta.stochrsi",
    "ta.strategy_score",
    "ta.trailing_exit_level",
    "ta.trend_confirmation_score",
    "ta.trend_strength",
    "ta.voi",
    "ta.volatility_regime",
    "ta.volatility_regime_score",
    "ta.volume_momentum",
    "ta.volume_profile_high",
    "ta.volume_profile_low",
    "ta.volume_thrust",
    "ta.volume_weighted_momentum",
    "ta.willr",
    "ta.zigzag",
    // E5a — strategy ledger + order engine (47)
    "strategy.entry",
    "strategy.exit",
    "strategy.close",
    "strategy.close_all",
    "strategy.order",
    "strategy.cancel",
    "strategy.cancel_all",
    "strategy.long",
    "strategy.short",
    "strategy.position_size",
    "strategy.position_avg_price",
    "strategy.position_entry_name",
    "strategy.opentrades",
    "strategy.opentrades.capital_held",
    "strategy.opentrades.commission",
    "strategy.opentrades.entry_bar_index",
    "strategy.opentrades.entry_comment",
    "strategy.opentrades.entry_id",
    "strategy.opentrades.entry_price",
    "strategy.opentrades.entry_time",
    "strategy.opentrades.max_drawdown",
    "strategy.opentrades.max_runup",
    "strategy.opentrades.profit",
    "strategy.opentrades.size",
    "strategy.closedtrades",
    "strategy.closedtrades.commission",
    "strategy.closedtrades.entry_bar_index",
    "strategy.closedtrades.entry_comment",
    "strategy.closedtrades.entry_id",
    "strategy.closedtrades.entry_price",
    "strategy.closedtrades.entry_time",
    "strategy.closedtrades.exit_bar_index",
    "strategy.closedtrades.exit_comment",
    "strategy.closedtrades.exit_id",
    "strategy.closedtrades.exit_price",
    "strategy.closedtrades.exit_time",
    "strategy.closedtrades.first_index",
    "strategy.closedtrades.max_drawdown",
    "strategy.closedtrades.max_runup",
    "strategy.closedtrades.profit",
    "strategy.closedtrades.size",
    "strategy.eventrades",
    "strategy.direction.all",
    "strategy.direction.long",
    "strategy.direction.short",
    "strategy.oca.cancel",
    "strategy.oca.none",
    "strategy.oca.reduce",
    // E5b — strategy performance aggregates + sizing/avg-price constants (37)
    "strategy.avg_losing_trade",
    "strategy.avg_losing_trade_percent",
    "strategy.avg_trade",
    "strategy.avg_trade_percent",
    "strategy.avg_winning_trade",
    "strategy.avg_winning_trade_percent",
    "strategy.grossloss",
    "strategy.grossloss_percent",
    "strategy.grossprofit",
    "strategy.grossprofit_percent",
    "strategy.netprofit",
    "strategy.netprofit_percent",
    "strategy.openprofit",
    "strategy.openprofit_percent",
    "strategy.max_drawdown",
    "strategy.max_drawdown_percent",
    "strategy.max_runup",
    "strategy.max_runup_percent",
    "strategy.losstrades",
    "strategy.wintrades",
    "strategy.equity",
    "strategy.cash",
    "strategy.initial_capital",
    "strategy.account_currency",
    "strategy.margin_liquidation_price",
    "strategy.leverage",
    "strategy.max_contracts_held_all",
    "strategy.max_contracts_held_long",
    "strategy.max_contracts_held_short",
    "strategy.default_entry_qty",
    "strategy.convert_to_account",
    "strategy.convert_to_symbol",
    "strategy.avg_price_futures",
    "strategy.avg_price_inverse",
    "strategy.avg_price_stock",
    "strategy.fixed",
    "strategy.percent_of_equity",
    // E5c — strategy risk gates + commission constants (9)
    "strategy.risk.allow_entry_in",
    "strategy.risk.max_cons_loss_days",
    "strategy.risk.max_drawdown",
    "strategy.risk.max_intraday_filled_orders",
    "strategy.risk.max_intraday_loss",
    "strategy.risk.max_position_size",
    "strategy.commission.cash_per_contract",
    "strategy.commission.cash_per_order",
    "strategy.commission.percent",
    // E7a — chart.point.* (5), line.* (23), label.* (28)
    // E7b — box.* (31), polyline.* (14), linefill.* (6), table.* (26); see
    // `drawing.registered_names` for the shared inventory.
    "chart.point.new",
    "chart.point.now",
    "chart.point.from_index",
    "chart.point.from_time",
    "chart.point.copy",
    "line.new",
    "line.delete",
    "line.copy",
    "line.all",
    "line.get_x1",
    "line.get_x2",
    "line.get_y1",
    "line.get_y2",
    "line.get_price",
    "line.set_x1",
    "line.set_x2",
    "line.set_y1",
    "line.set_y2",
    "line.set_xy1",
    "line.set_xy2",
    "line.set_first_point",
    "line.set_second_point",
    "line.set_color",
    "line.set_style",
    "line.set_width",
    "line.set_extend",
    "line.set_xloc",
    "line.fill",
    "label.new",
    "label.delete",
    "label.copy",
    "label.all",
    "label.get_x",
    "label.get_y",
    "label.get_text",
    "label.set_x",
    "label.set_y",
    "label.set_xy",
    "label.set_text",
    "label.set_color",
    "label.set_textcolor",
    "label.set_style",
    "label.set_size",
    "label.set_tooltip",
    "label.set_point",
    "label.set_text_font_family",
    "label.set_text_halign",
    "label.set_text_valign",
    "label.set_text_size",
    "label.set_text_formatting",
    "label.set_border_color",
    "label.set_border_width",
    "label.set_border_style",
    "label.set_xloc",
    "label.set_yloc",
    "label.set_textalign",
    // E7b — box.* (31), polyline.* (14), linefill.* (6), table.* (26)
    "box.new",
    "box.delete",
    "box.copy",
    "box.all",
    "box.get_left",
    "box.get_right",
    "box.get_top",
    "box.get_bottom",
    "box.set_left",
    "box.set_right",
    "box.set_top",
    "box.set_bottom",
    "box.set_lefttop",
    "box.set_rightbottom",
    "box.set_top_left_point",
    "box.set_bottom_right_point",
    "box.set_xloc",
    "box.set_closed",
    "box.set_bgcolor",
    "box.set_border_color",
    "box.set_border_width",
    "box.set_border_style",
    "box.set_extend",
    "box.set_text",
    "box.set_text_color",
    "box.set_text_font_family",
    "box.set_text_halign",
    "box.set_text_valign",
    "box.set_text_size",
    "box.set_text_formatting",
    "box.set_text_wrap",
    "polyline.new",
    "polyline.delete",
    "polyline.copy",
    "polyline.all",
    "polyline.get_points",
    "polyline.set_points",
    "polyline.set_closed",
    "polyline.set_curved",
    "polyline.set_fill_color",
    "polyline.set_force_overlay",
    "polyline.set_line_color",
    "polyline.set_line_style",
    "polyline.set_line_width",
    "polyline.set_xloc",
    "linefill.new",
    "linefill.delete",
    "linefill.all",
    "linefill.set_color",
    "linefill.get_line1",
    "linefill.get_line2",
    "table.new",
    "table.delete",
    "table.all",
    "table.cell",
    "table.cell_get_text",
    "table.cell_set_text",
    "table.cell_set_text_color",
    "table.cell_set_bgcolor",
    "table.cell_set_border_color",
    "table.cell_set_border_width",
    "table.cell_set_width",
    "table.cell_set_height",
    "table.cell_set_text_halign",
    "table.cell_set_text_valign",
    "table.cell_set_text_size",
    "table.cell_set_text_font_family",
    "table.cell_set_text_formatting",
    "table.cell_set_tooltip",
    "table.clear",
    "table.merge_cells",
    "table.set_position",
    "table.set_bgcolor",
    "table.set_border_color",
    "table.set_border_width",
    "table.set_frame_color",
    "table.set_frame_width",
    // E8a — ticker.* symbol builders (9)
    "ticker.heikinashi",
    "ticker.inherit",
    "ticker.kagi",
    "ticker.linebreak",
    "ticker.modify",
    "ticker.new",
    "ticker.pointfigure",
    "ticker.renko",
    "ticker.standard",
    // E8a — alert + frequency constants (4; record-only, no delivery)
    "alert",
    "alert.freq_all",
    "alert.freq_once_per_bar",
    "alert.freq_once_per_bar_close",
    // E8a — log.* recorders (3) + bare `log` (PYNE's math-log alias; 1)
    "log",
    "log.error",
    "log.info",
    "log.warning",
    // E8b — footprint.* (9) and volume_row.* (8); see
    // `footprint.registered_names` for the shared inventory.
    "footprint.rows",
    "footprint.get_row_by_price",
    "footprint.buy_volume",
    "footprint.sell_volume",
    "footprint.delta",
    "footprint.total_volume",
    "footprint.poc",
    "footprint.vah",
    "footprint.val",
    "volume_row.up_price",
    "volume_row.down_price",
    "volume_row.buy_volume",
    "volume_row.sell_volume",
    "volume_row.delta",
    "volume_row.total_volume",
    "volume_row.has_buy_imbalance",
    "volume_row.has_sell_imbalance",
    // E9c1 — bare aliases (190): bare spelling registered to the same
    // handler object as the namespaced target (see src/aliases.zig);
    // generated from the alias table, verified at comptime.
    "abs",
    "accdist",
    "acceleration_factor",
    "acos",
    "ad",
    "advanced_breakout_detector",
    "adx",
    "alma",
    "ao",
    "apo",
    "aroon",
    "asin",
    "atan",
    "atr",
    "atr_normalized",
    "atr_stop",
    "avg",
    "barssince",
    "bb",
    "bb_pct",
    "bbw",
    "beta",
    "bid_ask_imbalance",
    "breakeven_level",
    "breakout_detection",
    "cci",
    "ceil",
    "change",
    "cmf",
    "cmo",
    "cog",
    "comovement",
    "contrarian_signal",
    "correlation",
    "correlation_filter",
    "cos",
    "cross",
    "crossover",
    "crossunder",
    "crowd_sentiment",
    "cum",
    "cumulative_delta",
    "dema",
    "dev",
    "divergence_detector",
    "dmi",
    "donchian",
    "double_top_bottom",
    "dpo",
    "drawdown_recovery_level",
    "economic_impact_score",
    "ema",
    "ema_cross_signal",
    "employment_cycle_indicator",
    "emv",
    "engulfing",
    "exp",
    "expected_value",
    "falling",
    "fear_greed_index",
    "floor",
    "fractal",
    "gamma_levels",
    "gap_detector",
    "garman_klass",
    "gdp_growth_proxy",
    "hammer",
    "heikinashi",
    "highest",
    "highestbars",
    "hma",
    "ichimoku",
    "iii",
    "inflation_proxy_indicator",
    "inside_bar_pattern",
    "intelligent_strategy_synthesizer",
    "kagi",
    "kama",
    "kc",
    "kcw",
    "kelly_criterion",
    "klinger",
    "kst",
    "kurtosis",
    "linebreak",
    "linreg",
    "liquidity_score",
    "log10",
    "lowest",
    "lowestbars",
    "macd",
    "macd_signal",
    "market_condition",
    "market_structure_pivot",
    "market_timing_index",
    "max",
    "max_loss_level",
    "mean_reversion_entry",
    "mean_reversion_score",
    "median",
    "mfi",
    "min",
    "mode",
    "mom",
    "momentum_divergence",
    "momentum_filter",
    "multi_timeframe_signal",
    "nvi",
    "obv",
    "optimal_entry_zone",
    "order_flow_imbalance",
    "parkinson",
    "percentile_linear_interpolation",
    "percentile_nearest_rank",
    "percentrank",
    "pivot_point_levels",
    "pivothigh",
    "pivotlow",
    "pointfigure",
    "position_sizing",
    "position_sizing_score",
    "pow",
    "probability_of_movement",
    "profit_lock_level",
    "pullback_bounce_level",
    "pvi",
    "pvt",
    "r_squared",
    "random",
    "rci",
    "regime_adaptive_signal",
    "renko",
    "rising",
    "risk_reward_asymmetry",
    "risk_reward_ratio",
    "rma",
    "roc",
    "round",
    "round_to_mintick",
    "rsi",
    "rsi_divergence",
    "rsi_oversold_overbought",
    "sar",
    "security",
    "security_lower_tf",
    "sign",
    "signal_confluence",
    "sin",
    "skewness",
    "sma",
    "sma_weighted",
    "smart_money_flow",
    "spread_analysis",
    "sqrt",
    "stdev",
    "stoch",
    "stoch_smooth",
    "stochrsi",
    "strategy_score",
    "sum",
    "supertrend",
    "swma",
    "tan",
    "tema",
    "tonumber",
    "tostring",
    "trailing_exit_level",
    "trend_confirmation_score",
    "trend_strength",
    "tsi",
    "uo",
    "valuewhen",
    "variance",
    "voi",
    "volatility_regime",
    "volatility_regime_score",
    "volume_momentum",
    "volume_profile_high",
    "volume_profile_low",
    "volume_thrust",
    "volume_weighted_momentum",
    "vpt",
    "vwap",
    "vwma",
    "wad",
    "willr",
    "wma",
    "wpr",
    "wvad",
    "zigzag",
    // E9c2 — bare declarations (all 23 landed): casts / identity casts /
    // time (first batch: bool float int label line table time), the
    // plot-family declarations and `alertcondition` (second batch), and
    // `indicator`, `study`, `library`, `strategy`, `timestamp`,
    // `plotarrow`, `plotbar`, `plotcandle` (third batch), plus `box`,
    // `fixnan`, `tickerid` (legacy.zig). Registered via
    // `declarationsCall` and `legacyCall` below.
    "alertcondition",
    "barcolor",
    "bgcolor",
    "bool",
    "box",
    "fill",
    "fixnan",
    "float",
    "hline",
    "indicator",
    "int",
    "label",
    "library",
    "line",
    "plot",
    "plotarrow",
    "plotbar",
    "plotcandle",
    "plotchar",
    "plotshape",
    "strategy",
    "study",
    "table",
    "tickerid",
    "time",
    "timestamp",
};

// E9c2: every bare name in `declarations.names` (all 23 have landed).
// The legacy half is the whole of `legacy.names`. Compile-time checked
// against `registered_names` so the two cannot drift.
const e9c2_declarations = [_][]const u8{
    // First batch: casts / identity casts / time.
    "bool",           "float",     "int",     "label",     "line",    "table",      "time",
    // Second batch: the plot-family declarations and `alertcondition`.
    "alertcondition", "barcolor",  "bgcolor", "fill",      "hline",   "plot",       "plotchar",
    "plotshape",
    // Third batch: declarations / strategy / timestamp and the tuple plots.
         "indicator", "library", "plotarrow", "plotbar", "plotcandle", "strategy",
    "study",          "timestamp",
};

comptime {
    @setEvalBranchQuota(1_000_000);
    for (declarations.names) |name| {
        var found = false;
        for (e9c2_declarations) |landed| {
            if (std.mem.eql(u8, landed, name)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError("declarations.names entry not registered in e9c2_declarations: " ++ name);
    }
}

comptime {
    @setEvalBranchQuota(1_000_000);
    const e9c2_all = e9c2_declarations ++ legacy.names;
    for (e9c2_all) |name| {
        var found = false;
        for (registered_names) |registered| {
            if (std.mem.eql(u8, registered, name)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError("E9c2 bare name missing from registered_names: " ++ name);
    }
}

// E9c1: every alias target must be in `registered_names` — otherwise
// `registerAll` would register a bare name with no implemented namespaced
// handler. Compile-time check, so a stale alias row fails the build.
comptime {
    @setEvalBranchQuota(1_000_000);
    for (aliases.table) |row| {
        var found = false;
        for (registered_names) |name| {
            if (std.mem.eql(u8, name, row.target)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError("bare alias target missing from registered_names: " ++ row.target);
    }
}

/// Register every landed-wave name (E1a through E9c1). `name` strings are
/// static; `alloc` owns only the registry index. Call `registry.deinit(alloc)`
/// when done.
pub fn registerAll(registry: *BuiltinRegistry, alloc: std.mem.Allocator) EvalError!void {
    const entries = [_]Builtin{
        // E1a — math.*
        .{ .name = "math.abs", .func = mathAbs },
        .{ .name = "math.acos", .func = mathAcos },
        .{ .name = "math.asin", .func = mathAsin },
        .{ .name = "math.atan", .func = mathAtan },
        .{ .name = "math.avg", .func = mathAvg },
        .{ .name = "math.ceil", .func = mathCeil },
        .{ .name = "math.cos", .func = mathCos },
        .{ .name = "math.exp", .func = mathExp },
        .{ .name = "math.floor", .func = mathFloor },
        .{ .name = "math.isfinite", .func = mathIsfinite },
        .{ .name = "math.log", .func = mathLog },
        .{ .name = "math.log10", .func = mathLog10 },
        .{ .name = "math.max", .func = mathMax },
        .{ .name = "math.min", .func = mathMin },
        .{ .name = "math.pow", .func = mathPow },
        .{ .name = "math.random", .func = mathRandom },
        .{ .name = "math.round", .func = mathRound },
        .{ .name = "math.round_to_mintick", .func = mathRoundToMintick },
        .{ .name = "math.sign", .func = mathSign },
        .{ .name = "math.sin", .func = mathSin },
        .{ .name = "math.sqrt", .func = mathSqrt },
        .{ .name = "math.sum", .func = mathSum },
        .{ .name = "math.tan", .func = mathTan },
        .{ .name = "math.todegrees", .func = mathTodegrees },
        .{ .name = "math.toradians", .func = mathToradians },
        // E1a — runtime / bare casts
        .{ .name = "runtime.error", .func = runtimeError },
        .{ .name = "iff", .func = iff },
        .{ .name = "string", .func = stringCast },
        // E1b — str.*
        .{ .name = "str.contains", .func = strContains },
        .{ .name = "str.endswith", .func = strEndswith },
        .{ .name = "str.format", .func = strFormat },
        .{ .name = "str.format_time", .func = strFormatTime },
        .{ .name = "str.join", .func = strJoin },
        .{ .name = "str.length", .func = strLength },
        .{ .name = "str.lower", .func = strLower },
        .{ .name = "str.match", .func = strMatch },
        .{ .name = "str.pos", .func = strPos },
        .{ .name = "str.repeat", .func = strRepeat },
        .{ .name = "str.replace", .func = strReplace },
        .{ .name = "str.replace_all", .func = strReplaceAll },
        .{ .name = "str.split", .func = strSplit },
        .{ .name = "str.startswith", .func = strStartswith },
        .{ .name = "str.substring", .func = strSubstring },
        .{ .name = "str.tonumber", .func = strTonumber },
        .{ .name = "str.tostring", .func = strTostring },
        .{ .name = "str.trim", .func = strTrim },
        .{ .name = "str.upper", .func = strUpper },
        // E1b — color constants and functions
        .{ .name = "color", .func = colorNew },
        .{ .name = "color.aqua", .func = colorConstant("#00BCD4FF") },
        .{ .name = "color.b", .func = colorB },
        .{ .name = "color.black", .func = colorConstant("#000000FF") },
        .{ .name = "color.blue", .func = colorConstant("#2962FFFF") },
        .{ .name = "color.from_gradient", .func = colorFromGradient },
        .{ .name = "color.fuchsia", .func = colorConstant("#E040FBFF") },
        .{ .name = "color.g", .func = colorG },
        .{ .name = "color.gray", .func = colorConstant("#787B86FF") },
        .{ .name = "color.green", .func = colorConstant("#22AB94FF") },
        .{ .name = "color.grey", .func = colorConstant("#787B86FF") },
        .{ .name = "color.lime", .func = colorConstant("#00E676FF") },
        .{ .name = "color.maroon", .func = colorConstant("#880E4FFF") },
        .{ .name = "color.navy", .func = colorConstant("#311B92FF") },
        .{ .name = "color.new", .func = colorNew },
        .{ .name = "color.olive", .func = colorConstant("#808000FF") },
        .{ .name = "color.orange", .func = colorConstant("#FF6D00FF") },
        .{ .name = "color.purple", .func = colorConstant("#7B1FA2FF") },
        .{ .name = "color.r", .func = colorR },
        .{ .name = "color.red", .func = colorConstant("#F23645FF") },
        .{ .name = "color.rgb", .func = colorRgb },
        .{ .name = "color.silver", .func = colorConstant("#B2B5BEFF") },
        .{ .name = "color.t", .func = colorT },
        .{ .name = "color.teal", .func = colorConstant("#089981FF") },
        .{ .name = "color.white", .func = colorConstant("#FFFFFFFF") },
        .{ .name = "color.yellow", .func = colorConstant("#FDD835FF") },
        // E1b — input
        .{ .name = "input", .func = inputBare },
        .{ .name = "input.bool", .func = inputBool },
        .{ .name = "input.color", .func = inputColor },
        .{ .name = "input.enum", .func = inputEnum },
        .{ .name = "input.float", .func = inputFloat },
        .{ .name = "input.int", .func = inputInt },
        .{ .name = "input.price", .func = inputPrice },
        .{ .name = "input.session", .func = inputSession },
        .{ .name = "input.source", .func = inputSource },
        .{ .name = "input.string", .func = inputString },
        .{ .name = "input.symbol", .func = inputSymbol },
        .{ .name = "input.text_area", .func = inputTextArea },
        .{ .name = "input.time", .func = inputTime },
        .{ .name = "input.timeframe", .func = inputTimeframe },
        // E1b — bare na/nz
        .{ .name = "na", .func = naFn },
        .{ .name = "nz", .func = nzFn },
        // E1b — plot linestyle constants
        .{ .name = "plot.linestyle_dashed", .func = plotLinestyleDashed },
        .{ .name = "plot.linestyle_dotted", .func = plotLinestyleDotted },
        .{ .name = "plot.linestyle_solid", .func = plotLinestyleSolid },
        .{ .name = "plot.style_area", .func = plotStyleArea },
        .{ .name = "plot.style_areabr", .func = plotStyleAreabr },
        .{ .name = "plot.style_circles", .func = plotStyleCircles },
        .{ .name = "plot.style_columns", .func = plotStyleColumns },
        .{ .name = "plot.style_cross", .func = plotStyleCross },
        .{ .name = "plot.style_histogram", .func = plotStyleHistogram },
        .{ .name = "plot.style_line", .func = plotStyleLine },
        .{ .name = "plot.style_linebr", .func = plotStyleLinebr },
        .{ .name = "plot.style_stepline", .func = plotStyleStepline },
        .{ .name = "plot.style_stepline_diamond", .func = plotStyleSteplineDiamond },
        .{ .name = "plot.style_steplinebr", .func = plotStyleSteplinebr },
        // E1b — mutable array constructor
        .{ .name = "array.from", .func = arrayFrom },
        // E2 — bare time intrinsics + scalar tail
        .{ .name = "timenow", .func = timeTimenow },
        .{ .name = "time_close", .func = timeClose },
        .{ .name = "time_tradingday", .func = timeTradingday },
        .{ .name = "year", .func = timeYear },
        .{ .name = "month", .func = timeMonth },
        .{ .name = "weekofyear", .func = timeWeekofyear },
        .{ .name = "dayofyear", .func = timeDayofyear },
        .{ .name = "dayofmonth", .func = timeDayofmonth },
        .{ .name = "dayofweek", .func = timeDayofweek },
        .{ .name = "hour", .func = timeHour },
        .{ .name = "minute", .func = timeMinute },
        .{ .name = "second", .func = timeSecond },
        .{ .name = "last_bar_index", .func = timeLastBarIndex },
        .{ .name = "last_bar_time", .func = timeLastBarTime },
        .{ .name = "offset", .func = timeOffset },
        .{ .name = "max_bars_back", .func = maxBarsBack },
        // E9c2 — syminfo.* chart-symbol accessors
        .{ .name = "syminfo.prefix", .func = syminfoPrefix },
        .{ .name = "syminfo.ticker", .func = syminfoTicker },
        // E3a — request.* core seam
        .{ .name = "request.security", .func = request.security },
        .{ .name = "request.security_lower_tf", .func = request.securityLowerTf },
        .{ .name = "request.seed", .func = request.seed },
        // E3b — request.* fundamentals + footprint
        .{ .name = "request.dividends", .func = request.dividends },
        .{ .name = "request.earnings", .func = request.earnings },
        .{ .name = "request.splits", .func = request.splits },
        .{ .name = "request.financial", .func = request.financial },
        .{ .name = "request.quandl", .func = request.quandl },
        .{ .name = "request.economic", .func = request.economic },
        .{ .name = "request.currency_rate", .func = request.currencyRate },
        .{ .name = "request.footprint", .func = request.footprint },
        // E4a — ta.* first wave
        .{ .name = "ta.sma", .func = taSma },
        .{ .name = "ta.ema", .func = taEma },
        .{ .name = "ta.rma", .func = taRma },
        .{ .name = "ta.wma", .func = taWma },
        .{ .name = "ta.vwma", .func = taVwma },
        .{ .name = "ta.hma", .func = taHma },
        .{ .name = "ta.dema", .func = taDema },
        .{ .name = "ta.tema", .func = taTema },
        .{ .name = "ta.alma", .func = taAlma },
        .{ .name = "ta.swma", .func = taSwma },
        .{ .name = "ta.kama", .func = taKama },
        .{ .name = "ta.change", .func = taChange },
        .{ .name = "ta.mom", .func = taMom },
        .{ .name = "ta.roc", .func = taRoc },
        .{ .name = "ta.cum", .func = taCum },
        .{ .name = "ta.cross", .func = taCross },
        .{ .name = "ta.crossover", .func = taCrossover },
        .{ .name = "ta.crossunder", .func = taCrossunder },
        .{ .name = "ta.highest", .func = taHighest },
        .{ .name = "ta.lowest", .func = taLowest },
        .{ .name = "ta.highestbars", .func = taHighestbars },
        .{ .name = "ta.lowestbars", .func = taLowestbars },
        .{ .name = "ta.sum", .func = taSum },
        .{ .name = "ta.range", .func = taRange },
        .{ .name = "ta.stdev", .func = taStdev },
        .{ .name = "ta.dev", .func = taDev },
        .{ .name = "ta.variance", .func = taVariance },
        // E4b — ta.* second wave
        .{ .name = "ta.atr", .func = taAtr },
        .{ .name = "ta.tr", .func = taTr },
        .{ .name = "ta.barssince", .func = taBarssince },
        .{ .name = "ta.valuewhen", .func = taValuewhen },
        .{ .name = "ta.rising", .func = taRising },
        .{ .name = "ta.falling", .func = taFalling },
        .{ .name = "ta.median", .func = taMedian },
        .{ .name = "ta.mode", .func = taMode },
        .{ .name = "ta.percentrank", .func = taPercentrank },
        .{ .name = "ta.percentile_linear_interpolation", .func = taPercentileLinear },
        .{ .name = "ta.percentile_nearest_rank", .func = taPercentileNearest },
        .{ .name = "ta.linreg", .func = taLinreg },
        .{ .name = "ta.cog", .func = taCog },
        .{ .name = "ta.rsi", .func = taRsi },
        .{ .name = "ta.macd", .func = taMacd },
        .{ .name = "ta.bb", .func = taBb },
        .{ .name = "ta.bbw", .func = taBbw },
        .{ .name = "ta.kc", .func = taKc },
        .{ .name = "ta.kcw", .func = taKcw },
        .{ .name = "ta.stoch", .func = taStoch },
        // E4c — ta.* final standard wave
        .{ .name = "ta.obv", .func = taObv },
        .{ .name = "ta.accdist", .func = taAccdist },
        .{ .name = "ta.ad", .func = taAccdist },
        .{ .name = "ta.wpr", .func = taWpr },
        .{ .name = "ta.cci", .func = taCci },
        .{ .name = "ta.mfi", .func = taMfi },
        .{ .name = "ta.cmo", .func = taCmo },
        .{ .name = "ta.tsi", .func = taTsi },
        .{ .name = "ta.ao", .func = taAo },
        .{ .name = "ta.aroon", .func = taAroon },
        .{ .name = "ta.uo", .func = taUo },
        .{ .name = "ta.vpt", .func = taVpt },
        .{ .name = "ta.cmf", .func = taCmf },
        .{ .name = "ta.dpo", .func = taDpo },
        .{ .name = "ta.kst", .func = taKst },
        .{ .name = "ta.supertrend", .func = taSupertrend },
        .{ .name = "ta.sar", .func = taSar },
        .{ .name = "ta.pivothigh", .func = taPivothigh },
        .{ .name = "ta.pivotlow", .func = taPivotlow },
        .{ .name = "ta.donchian", .func = taDonchian },
        .{ .name = "ta.ichimoku", .func = taIchimoku },
        .{ .name = "ta.vwap", .func = taVwap },
        .{ .name = "ta.wad", .func = taWad },
        .{ .name = "ta.wvad", .func = taWvad },
        .{ .name = "ta.nvi", .func = taNvi },
        .{ .name = "ta.pvi", .func = taPvi },
        .{ .name = "ta.pvt", .func = taVpt },
        .{ .name = "ta.iii", .func = taIii },
        .{ .name = "ta.correlation", .func = taCorrelation },
        .{ .name = "ta.beta", .func = taBeta },
        .{ .name = "ta.r_squared", .func = taRSquared },
        .{ .name = "ta.kurtosis", .func = taKurtosis },
        .{ .name = "ta.skewness", .func = taSkewness },
        // E9a — PYNE extension `ta.*`, first half
        .{ .name = "ta.acceleration_factor", .func = taAccelerationFactor },
        .{ .name = "ta.advanced_breakout_detector", .func = taAdvancedBreakoutDetector },
        .{ .name = "ta.adx", .func = taAdx },
        .{ .name = "ta.apo", .func = taApo },
        .{ .name = "ta.atr_normalized", .func = taAtrNormalized },
        .{ .name = "ta.atr_stop", .func = taAtrStop },
        .{ .name = "ta.bb_pct", .func = taBbPct },
        .{ .name = "ta.bid_ask_imbalance", .func = taBidAskImbalance },
        .{ .name = "ta.breakeven_level", .func = taBreakevenLevel },
        .{ .name = "ta.breakout_detection", .func = taBreakoutDetection },
        .{ .name = "ta.comovement", .func = taComovement },
        .{ .name = "ta.contrarian_signal", .func = taContrarianSignal },
        .{ .name = "ta.correlation_filter", .func = taCorrelationFilter },
        .{ .name = "ta.crowd_sentiment", .func = taCrowdSentiment },
        .{ .name = "ta.cumulative_delta", .func = taCumulativeDelta },
        .{ .name = "ta.divergence_detector", .func = taDivergenceDetector },
        .{ .name = "ta.dmi", .func = taDmi },
        .{ .name = "ta.double_top_bottom", .func = taDoubleTopBottom },
        .{ .name = "ta.drawdown_recovery_level", .func = taDrawdownRecoveryLevel },
        .{ .name = "ta.economic_impact_score", .func = taEconomicImpactScore },
        .{ .name = "ta.ema_cross_signal", .func = taEmaCrossSignal },
        .{ .name = "ta.employment_cycle_indicator", .func = taEmploymentCycleIndicator },
        .{ .name = "ta.emv", .func = taEmv },
        .{ .name = "ta.engulfing", .func = taEngulfing },
        .{ .name = "ta.expected_value", .func = taExpectedValue },
        .{ .name = "ta.fear_greed_index", .func = taFearGreedIndex },
        .{ .name = "ta.fractal", .func = taFractal },
        .{ .name = "ta.gamma_levels", .func = taGammaLevels },
        .{ .name = "ta.gap_detector", .func = taGapDetector },
        .{ .name = "ta.garman_klass", .func = taGarmanKlass },
        .{ .name = "ta.gdp_growth_proxy", .func = taGdpGrowthProxy },
        .{ .name = "ta.hammer", .func = taHammer },
        .{ .name = "ta.inflation_proxy_indicator", .func = taInflationProxyIndicator },
        .{ .name = "ta.inside_bar_pattern", .func = taInsideBarPattern },
        .{ .name = "ta.intelligent_strategy_synthesizer", .func = taIntelligentStrategySynthesizer },
        .{ .name = "ta.kelly_criterion", .func = taKellyCriterion },
        .{ .name = "ta.klinger", .func = taKlinger },
        .{ .name = "ta.liquidity_score", .func = taLiquidityScore },
        .{ .name = "ta.macd_signal", .func = taMacdSignal },
        .{ .name = "ta.market_condition", .func = taMarketCondition },
        // E9b — remaining PYNE extension `ta.*`
        .{ .name = "ta.market_structure_pivot", .func = taMarketStructurePivot },
        .{ .name = "ta.market_timing_index", .func = taMarketTimingIndex },
        .{ .name = "ta.max", .func = taMax },
        .{ .name = "ta.max_loss_level", .func = taMaxLossLevel },
        .{ .name = "ta.mean_reversion_entry", .func = taMeanReversionEntry },
        .{ .name = "ta.mean_reversion_score", .func = taMeanReversionScore },
        .{ .name = "ta.min", .func = taMin },
        .{ .name = "ta.momentum_divergence", .func = taMomentumDivergence },
        .{ .name = "ta.momentum_filter", .func = taMomentumFilter },
        .{ .name = "ta.multi_timeframe_signal", .func = taMultiTimeframeSignal },
        .{ .name = "ta.optimal_entry_zone", .func = taOptimalEntryZone },
        .{ .name = "ta.order_flow_imbalance", .func = taOrderFlowImbalance },
        .{ .name = "ta.parkinson", .func = taParkinson },
        .{ .name = "ta.pivot_point_levels", .func = taPivotPointLevels },
        .{ .name = "ta.position_sizing", .func = taPositionSizing },
        .{ .name = "ta.position_sizing_score", .func = taPositionSizingScore },
        .{ .name = "ta.probability_of_movement", .func = taProbabilityOfMovement },
        .{ .name = "ta.profit_lock_level", .func = taProfitLockLevel },
        .{ .name = "ta.pullback_bounce_level", .func = taPullbackBounceLevel },
        .{ .name = "ta.rci", .func = taRci },
        .{ .name = "ta.regime_adaptive_signal", .func = taRegimeAdaptiveSignal },
        .{ .name = "ta.risk_reward_asymmetry", .func = taRiskRewardAsymmetry },
        .{ .name = "ta.risk_reward_ratio", .func = taRiskRewardRatio },
        .{ .name = "ta.rsi_divergence", .func = taRsiDivergence },
        .{ .name = "ta.rsi_oversold_overbought", .func = taRsiOversoldOverbought },
        .{ .name = "ta.signal_confluence", .func = taSignalConfluence },
        .{ .name = "ta.sma_weighted", .func = taSmaWeighted },
        .{ .name = "ta.smart_money_flow", .func = taSmartMoneyFlow },
        .{ .name = "ta.spread_analysis", .func = taSpreadAnalysis },
        .{ .name = "ta.stoch_smooth", .func = taStochSmooth },
        .{ .name = "ta.stochrsi", .func = taStochRsi },
        .{ .name = "ta.strategy_score", .func = taStrategyScore },
        .{ .name = "ta.trailing_exit_level", .func = taTrailingExitLevel },
        .{ .name = "ta.trend_confirmation_score", .func = taTrendConfirmationScore },
        .{ .name = "ta.trend_strength", .func = taTrendStrength },
        .{ .name = "ta.voi", .func = taVoi },
        .{ .name = "ta.volatility_regime", .func = taVolatilityRegime },
        .{ .name = "ta.volatility_regime_score", .func = taVolatilityRegimeScore },
        .{ .name = "ta.volume_momentum", .func = taVolumeMomentum },
        .{ .name = "ta.volume_profile_high", .func = taVolumeProfileHigh },
        .{ .name = "ta.volume_profile_low", .func = taVolumeProfileLow },
        .{ .name = "ta.volume_thrust", .func = taVolumeThrust },
        .{ .name = "ta.volume_weighted_momentum", .func = taVolumeWeightedMomentum },
        .{ .name = "ta.willr", .func = taWpr },
        .{ .name = "ta.zigzag", .func = taZigzag },
        // E5a — strategy ledger + order engine
        .{ .name = "strategy.entry", .func = strategyCall },
        .{ .name = "strategy.exit", .func = strategyCall },
        .{ .name = "strategy.close", .func = strategyCall },
        .{ .name = "strategy.close_all", .func = strategyCall },
        .{ .name = "strategy.order", .func = strategyCall },
        .{ .name = "strategy.cancel", .func = strategyCall },
        .{ .name = "strategy.cancel_all", .func = strategyCall },
        .{ .name = "strategy.long", .func = strategyCall },
        .{ .name = "strategy.short", .func = strategyCall },
        .{ .name = "strategy.position_size", .func = strategyCall },
        .{ .name = "strategy.position_avg_price", .func = strategyCall },
        .{ .name = "strategy.position_entry_name", .func = strategyCall },
        .{ .name = "strategy.opentrades", .func = strategyCall },
        .{ .name = "strategy.opentrades.capital_held", .func = strategyCall },
        .{ .name = "strategy.opentrades.commission", .func = strategyCall },
        .{ .name = "strategy.opentrades.entry_bar_index", .func = strategyCall },
        .{ .name = "strategy.opentrades.entry_comment", .func = strategyCall },
        .{ .name = "strategy.opentrades.entry_id", .func = strategyCall },
        .{ .name = "strategy.opentrades.entry_price", .func = strategyCall },
        .{ .name = "strategy.opentrades.entry_time", .func = strategyCall },
        .{ .name = "strategy.opentrades.max_drawdown", .func = strategyCall },
        .{ .name = "strategy.opentrades.max_runup", .func = strategyCall },
        .{ .name = "strategy.opentrades.profit", .func = strategyCall },
        .{ .name = "strategy.opentrades.size", .func = strategyCall },
        .{ .name = "strategy.closedtrades", .func = strategyCall },
        .{ .name = "strategy.closedtrades.commission", .func = strategyCall },
        .{ .name = "strategy.closedtrades.entry_bar_index", .func = strategyCall },
        .{ .name = "strategy.closedtrades.entry_comment", .func = strategyCall },
        .{ .name = "strategy.closedtrades.entry_id", .func = strategyCall },
        .{ .name = "strategy.closedtrades.entry_price", .func = strategyCall },
        .{ .name = "strategy.closedtrades.entry_time", .func = strategyCall },
        .{ .name = "strategy.closedtrades.exit_bar_index", .func = strategyCall },
        .{ .name = "strategy.closedtrades.exit_comment", .func = strategyCall },
        .{ .name = "strategy.closedtrades.exit_id", .func = strategyCall },
        .{ .name = "strategy.closedtrades.exit_price", .func = strategyCall },
        .{ .name = "strategy.closedtrades.exit_time", .func = strategyCall },
        .{ .name = "strategy.closedtrades.first_index", .func = strategyCall },
        .{ .name = "strategy.closedtrades.max_drawdown", .func = strategyCall },
        .{ .name = "strategy.closedtrades.max_runup", .func = strategyCall },
        .{ .name = "strategy.closedtrades.profit", .func = strategyCall },
        .{ .name = "strategy.closedtrades.size", .func = strategyCall },
        .{ .name = "strategy.eventrades", .func = strategyCall },
        .{ .name = "strategy.direction.all", .func = strategyCall },
        .{ .name = "strategy.direction.long", .func = strategyCall },
        .{ .name = "strategy.direction.short", .func = strategyCall },
        .{ .name = "strategy.oca.cancel", .func = strategyCall },
        .{ .name = "strategy.oca.none", .func = strategyCall },
        .{ .name = "strategy.oca.reduce", .func = strategyCall },
        // E5b — strategy performance aggregates + sizing/avg-price constants
        .{ .name = "strategy.avg_losing_trade", .func = strategyCall },
        .{ .name = "strategy.avg_losing_trade_percent", .func = strategyCall },
        .{ .name = "strategy.avg_trade", .func = strategyCall },
        .{ .name = "strategy.avg_trade_percent", .func = strategyCall },
        .{ .name = "strategy.avg_winning_trade", .func = strategyCall },
        .{ .name = "strategy.avg_winning_trade_percent", .func = strategyCall },
        .{ .name = "strategy.grossloss", .func = strategyCall },
        .{ .name = "strategy.grossloss_percent", .func = strategyCall },
        .{ .name = "strategy.grossprofit", .func = strategyCall },
        .{ .name = "strategy.grossprofit_percent", .func = strategyCall },
        .{ .name = "strategy.netprofit", .func = strategyCall },
        .{ .name = "strategy.netprofit_percent", .func = strategyCall },
        .{ .name = "strategy.openprofit", .func = strategyCall },
        .{ .name = "strategy.openprofit_percent", .func = strategyCall },
        .{ .name = "strategy.max_drawdown", .func = strategyCall },
        .{ .name = "strategy.max_drawdown_percent", .func = strategyCall },
        .{ .name = "strategy.max_runup", .func = strategyCall },
        .{ .name = "strategy.max_runup_percent", .func = strategyCall },
        .{ .name = "strategy.losstrades", .func = strategyCall },
        .{ .name = "strategy.wintrades", .func = strategyCall },
        .{ .name = "strategy.equity", .func = strategyCall },
        .{ .name = "strategy.cash", .func = strategyCall },
        .{ .name = "strategy.initial_capital", .func = strategyCall },
        .{ .name = "strategy.account_currency", .func = strategyCall },
        .{ .name = "strategy.margin_liquidation_price", .func = strategyCall },
        .{ .name = "strategy.leverage", .func = strategyCall },
        .{ .name = "strategy.max_contracts_held_all", .func = strategyCall },
        .{ .name = "strategy.max_contracts_held_long", .func = strategyCall },
        .{ .name = "strategy.max_contracts_held_short", .func = strategyCall },
        .{ .name = "strategy.default_entry_qty", .func = strategyCall },
        .{ .name = "strategy.convert_to_account", .func = strategyCall },
        .{ .name = "strategy.convert_to_symbol", .func = strategyCall },
        .{ .name = "strategy.avg_price_futures", .func = strategyCall },
        .{ .name = "strategy.avg_price_inverse", .func = strategyCall },
        .{ .name = "strategy.avg_price_stock", .func = strategyCall },
        .{ .name = "strategy.fixed", .func = strategyCall },
        .{ .name = "strategy.percent_of_equity", .func = strategyCall },
        // E5c — strategy risk gates + commission constants
        .{ .name = "strategy.risk.allow_entry_in", .func = strategyCall },
        .{ .name = "strategy.risk.max_cons_loss_days", .func = strategyCall },
        .{ .name = "strategy.risk.max_drawdown", .func = strategyCall },
        .{ .name = "strategy.risk.max_intraday_filled_orders", .func = strategyCall },
        .{ .name = "strategy.risk.max_intraday_loss", .func = strategyCall },
        .{ .name = "strategy.risk.max_position_size", .func = strategyCall },
        .{ .name = "strategy.commission.cash_per_contract", .func = strategyCall },
        .{ .name = "strategy.commission.cash_per_order", .func = strategyCall },
        .{ .name = "strategy.commission.percent", .func = strategyCall },
        // E8a — ticker.* symbol builders
        .{ .name = "ticker.heikinashi", .func = tickerHeikinashi },
        .{ .name = "ticker.inherit", .func = tickerInherit },
        .{ .name = "ticker.kagi", .func = tickerKagi },
        .{ .name = "ticker.linebreak", .func = tickerLinebreak },
        .{ .name = "ticker.modify", .func = tickerModify },
        .{ .name = "ticker.new", .func = tickerNew },
        .{ .name = "ticker.pointfigure", .func = tickerPointfigure },
        .{ .name = "ticker.renko", .func = tickerRenko },
        .{ .name = "ticker.standard", .func = tickerStandard },
        // E8a — alert + frequency constants (record-only)
        .{ .name = "alert", .func = alertCall },
        .{ .name = "alert.freq_all", .func = alertFreqAll },
        .{ .name = "alert.freq_once_per_bar", .func = alertFreqOncePerBar },
        .{ .name = "alert.freq_once_per_bar_close", .func = alertFreqOncePerBarClose },
        // E8a — log.* recorders + bare `log` (PYNE math-log alias)
        .{ .name = "log", .func = mathLog },
        .{ .name = "log.error", .func = logError },
        .{ .name = "log.info", .func = logInfo },
        .{ .name = "log.warning", .func = logWarning },
    };
    for (entries) |entry| try registry.register(alloc, entry);
    // E6a: one adapter for the 40 `array.*` core names. The inventory lives
    // in `array.registered_names`, so registration and the manifest cannot
    // drift from the module.
    for (array_mod.registered_names) |name| {
        try registry.register(alloc, .{ .name = name, .func = arrayCall });
    }
    // E6b: the seven drawing-object array constructors (aliases of
    // `array.new`, exact PYNE spellings) — same adapter as the kernels.
    for (array_mod.object_constructor_names) |name| {
        try registry.register(alloc, .{ .name = name, .func = arrayCall });
    }
    // E9c2: the sixteen typed/camelCase constructors (aliases of `array.new`).
    for (array_mod.typed_constructor_names) |name| {
        try registry.register(alloc, .{ .name = name, .func = arrayCall });
    }
    // E9c2: the fifteen `timeframe.*` names (`timeframe.call` switches on the
    // call-site name). The inventory lives in `timeframe.names`.
    for (timeframe_mod.names) |name| {
        try registry.register(alloc, .{ .name = name, .func = timeframeCall });
    }
    // E6b: the 11 `map.*` names. The inventory lives in
    // `map.registered_names`, so registration and the manifest cannot
    // drift from the module.
    for (map_mod.registered_names) |name| {
        try registry.register(alloc, .{ .name = name, .func = mapCall });
    }
    // E6c/E6d: the 74 `matrix.*` names. The inventory lives in
    // `matrix.registered_names`, so registration and the manifest cannot
    // drift from the module.
    for (matrix_mod.registered_names) |name| {
        try registry.register(alloc, .{ .name = name, .func = matrixCall });
    }
    // E7a + E7b: the 133 drawing names. The inventory lives in
    // `drawing.registered_names`, so registration and the manifest cannot
    // drift from the module.
    for (drawing_mod.registered_names) |name| {
        try registry.register(alloc, .{ .name = name, .func = drawingCall });
    }
    // E8b: the 17 footprint/volume_row names. The inventory lives in
    // `footprint.registered_names`, so registration and the manifest cannot
    // drift from the module.
    for (footprint_mod.registered_names) |name| {
        try registry.register(alloc, .{ .name = name, .func = footprintCall });
    }
    // E9c1: bare aliases. Every target is registered above (comptime-checked
    // against `registered_names`), so the bare spelling re-exports the same
    // handler object — PYNE maps both spellings to one handler, and per-call
    // state keys off `CallSite.id`, not off the name. Series state therefore
    // stays per call site, exactly like PYNE.
    for (aliases.table) |row| {
        const target = registry.entries.get(row.target) orelse
            unreachable; // comptime-checked above; registerAll covers registered_names
        try registry.register(alloc, .{ .name = row.bare, .func = target.func });
    }
    // E9c2: the landed bare names with no namespaced target.
    // `declarationsCall` / `legacyCall` switch on the call-site name.
    // `e9c2_declarations` is exactly `declarations.names`;
    // `legacy.names` is exactly `box`, `fixnan`, `tickerid`.
    for (e9c2_declarations) |name| {
        try registry.register(alloc, .{ .name = name, .func = declarationsCall });
    }
    for (legacy.names) |name| {
        try registry.register(alloc, .{ .name = name, .func = legacyCall });
    }
}

/// Registry adapter for the E6a array kernels (`array.call` switches on the
/// call-site name).
fn arrayCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return array_mod.call(ctx, call);
}

/// Registry adapter for the E9c2 `timeframe.*` names (`timeframe.call`
/// switches on the call-site name).
fn timeframeCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeframe_mod.call(ctx, call);
}

/// Registry adapter for the E6b map kernels (`map.call` switches on the
/// call-site name).
fn mapCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return map_mod.call(ctx, call);
}

/// Registry adapter for the E6c matrix kernels (`matrix.call` switches on the
/// call-site name).
fn matrixCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return matrix_mod.call(ctx, call);
}

/// Registry adapter for the E7a/E7b drawing kernels (`drawing.call` switches on
/// the call-site name).
fn drawingCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return drawing_mod.call(ctx, call);
}

/// Registry adapter for the E8b footprint kernels (`footprint.call` switches
/// on the call-site name).
fn footprintCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return footprint_mod.call(ctx, call);
}

/// Registry adapter for the E9c2 bare declarations (`declarations.call`
/// switches on the call-site name).
fn declarationsCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return declarations.call(ctx, call);
}

/// Registry adapter for the E9c2 legacy trio (`legacy.call` switches on the
/// call-site name).
fn legacyCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return legacy.call(ctx, call);
}

/// Registry adapter for the strategy broker (`strategy.call` switches on the
/// call-site name).
fn strategyCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    return strategy_mod.call(ctx, call);
}

// ---------------------------------------------------------------------------
// Shared coercions (PYNE numeric.py)
// ---------------------------------------------------------------------------

/// PYNE `_as_num`: `None`/NaN → `null`; bool → 1/0; numeric string → float.
/// Non-numeric values (`color`, `tuple`) fail the conversion → `null`.
fn asNum(v: Value) ?f64 {
    return switch (v) {
        .na => null,
        .int => |i| @floatFromInt(i),
        .float => |f| if (std.math.isNan(f)) null else f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        .string => |s| blk: {
            const f = parsePythonFloat(s) orelse break :blk null;
            if (std.math.isNan(f)) break :blk null;
            break :blk f;
        },
        else => null,
    };
}

/// Like [`asNum`] but keeps NaN (PYNE `float(value)` without the NaN guard,
/// used by `math.avg` and `math.sum`'s array path).
fn asNumLoose(v: Value) ?f64 {
    return switch (v) {
        .na => null,
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        .string => |s| parsePythonFloat(s),
        else => null,
    };
}

/// Python `float(str)` subset used by `_as_num`: ASCII whitespace is trimmed;
/// underscores are legal only between digits; `inf`/`infinity`/`nan` and
/// exponents are accepted. A non-numeric string is `null`, never a panic.
fn parsePythonFloat(raw: []const u8) ?f64 {
    const s = std.mem.trim(u8, raw, " \t\n\r\x0b\x0c");
    if (s.len == 0) return null;
    if (std.mem.indexOfScalar(u8, s, '_') != null) {
        for (s, 0..) |c, i| {
            if (c != '_') continue;
            if (i == 0 or i + 1 >= s.len) return null;
            if (!std.ascii.isDigit(s[i - 1]) or !std.ascii.isDigit(s[i + 1])) return null;
        }
    }
    return std.fmt.parseFloat(f64, s) catch null;
}

/// Arity check over written positional arguments. PYNE's handlers receive the
/// positional list; named arguments are not accepted by these builtins.
fn expectArity(ctx: *Context, call: *const CallSite, min: usize, max: usize) EvalError!bool {
    const n = call.positional.len;
    if (n >= min and n <= max) return true;
    if (min == max) {
        try ctx.addCallDiagnostic(call, "{s} takes exactly {d} argument(s), got {d}", .{ call.name, min, n });
    } else {
        try ctx.addCallDiagnostic(call, "{s} takes {d}-{d} arguments, got {d}", .{ call.name, min, max, n });
    }
    return false;
}

fn fail(ctx: *Context, call: *const CallSite, comptime fmt: []const u8, args: anytype) EvalError!Value {
    try ctx.addCallDiagnostic(call, fmt, args);
    return .na;
}

// ---------------------------------------------------------------------------
// math.* — unary
// ---------------------------------------------------------------------------

fn mathAbs(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return .{ .float = @abs(n) };
}

fn mathSqrt(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    if (n < 0.0) return .na;
    return .{ .float = @sqrt(n) };
}

fn mathFloor(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return intResult(ctx, call, @floor(n));
}

fn mathCeil(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return intResult(ctx, call, @ceil(n));
}

fn mathSign(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    if (n > 0.0) return .{ .int = 1 };
    if (n < 0.0) return .{ .int = -1 };
    return .{ .int = 0 };
}

/// Transcendentals are evaluated at f128 and rounded once to f64. Zig's
/// f64 compiler-rt `exp`/trig can drift one ulp from the system libm CPython
/// uses; the f128 evaluation is accurate enough that the single f64 rounding
/// reproduces PYNE's checked-in values. The two-argument `math.log` keeps the
/// f64 ratio below because that is literally CPython's formula.
fn expF64(x: f64) f64 {
    return @floatCast(@exp(@as(f128, x)));
}

fn logF64(x: f64) f64 {
    return @floatCast(@log(@as(f128, x)));
}

fn log10F64(x: f64) f64 {
    return @floatCast(@log10(@as(f128, x)));
}

fn sinF64(x: f64) f64 {
    return @floatCast(@sin(@as(f128, x)));
}

fn cosF64(x: f64) f64 {
    return @floatCast(@cos(@as(f128, x)));
}

fn tanF64(x: f64) f64 {
    return @floatCast(@tan(@as(f128, x)));
}

fn asinF64(x: f64) f64 {
    return @floatCast(std.math.asin(@as(f128, x)));
}

fn acosF64(x: f64) f64 {
    return @floatCast(std.math.acos(@as(f128, x)));
}

fn atanF64(x: f64) f64 {
    return @floatCast(std.math.atan(@as(f128, x)));
}

fn mathSin(ctx: *Context, call: *const CallSite) EvalError!Value {
    return finiteUnary(ctx, call, mathSinImpl);
}

fn mathCos(ctx: *Context, call: *const CallSite) EvalError!Value {
    return finiteUnary(ctx, call, mathCosImpl);
}

fn mathTan(ctx: *Context, call: *const CallSite) EvalError!Value {
    return finiteUnary(ctx, call, mathTanImpl);
}

fn mathSinImpl(x: f64) f64 {
    return sinF64(x);
}

fn mathCosImpl(x: f64) f64 {
    return cosF64(x);
}

fn mathTanImpl(x: f64) f64 {
    return tanF64(x);
}

/// PYNE `_math_unary` for total functions whose Python implementation rejects
/// infinities (`math.sin(inf)` raises ValueError). NaN already became `null`
/// in [`asNum`].
fn finiteUnary(ctx: *Context, call: *const CallSite, comptime f: fn (f64) f64) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    if (!std.math.isFinite(n)) return .na;
    return .{ .float = f(n) };
}

fn mathAtan(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return .{ .float = atanF64(n) };
}

fn mathAsin(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    if (n < -1.0 or n > 1.0) return .na;
    return .{ .float = asinF64(n) };
}

fn mathAcos(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    if (n < -1.0 or n > 1.0) return .na;
    return .{ .float = acosF64(n) };
}

fn mathTodegrees(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return .{ .float = n * (180.0 / std.math.pi) };
}

fn mathToradians(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return .{ .float = n * (std.math.pi / 180.0) };
}

fn mathExp(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    // Python: exp(+inf) = inf, exp(-inf) = 0.0; finite overflow raises
    // OverflowError, which PYNE maps to na.
    if (std.math.isPositiveInf(n)) return .{ .float = std.math.inf(f64) };
    if (std.math.isNegativeInf(n)) return .{ .float = 0.0 };
    const r = expF64(n);
    if (!std.math.isFinite(r)) return .na;
    return .{ .float = r };
}

fn mathLog(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 2)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    if (n <= 0.0) return .na;
    if (call.positional.len == 1) return .{ .float = logF64(n) };
    const base = asNum(call.positional[1]) orelse return .na;
    if (base <= 0.0 or base == 1.0) return .na;
    // CPython special-cases base 2 and 10 to log2/log10; match that exactly.
    if (base == 2.0) return .{ .float = @log2(n) };
    if (base == 10.0) return .{ .float = log10F64(n) };
    return .{ .float = @log(n) / @log(base) };
}

fn mathLog10(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    if (n <= 0.0) return .na;
    return .{ .float = log10F64(n) };
}

fn mathIsfinite(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return .{ .bool = std.math.isFinite(n) };
}

fn mathRoundToMintick(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;
    return .{ .float = try roundDecimal(ctx.barAlloc(), n, 8) };
}

// ---------------------------------------------------------------------------
// math.* — variadic / binary
// ---------------------------------------------------------------------------

fn mathMax(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    // PYNE: `math.max()` and any `na` argument yield `na`.
    if (call.positional.len == 0) return .na;
    var best: f64 = 0;
    for (call.positional, 0..) |arg, i| {
        const n = asNum(arg) orelse return .na;
        if (i == 0 or n > best) best = n;
    }
    return .{ .float = best };
}

fn mathMin(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    if (call.positional.len == 0) return .na;
    var best: f64 = 0;
    for (call.positional, 0..) |arg, i| {
        const n = asNum(arg) orelse return .na;
        if (i == 0 or n < best) best = n;
    }
    return .{ .float = best };
}

fn mathAvg(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = call.positional;
    if (args.len == 0) return fail(ctx, call, "math.avg takes a non-empty array or multiple values", .{});

    // Single tuple argument: PYNE's array form (E1a tuples stand in for
    // arrays). `None` entries are skipped; an empty array is an error.
    if (args.len == 1) {
        switch (args[0]) {
            .tuple => |items| {
                var nums = std.ArrayListUnmanaged(f64).empty;
                defer nums.deinit(ctx.barAlloc());
                for (items) |item| {
                    if (item.isStrictNa()) continue;
                    const n = asNumLoose(item) orelse return fail(ctx, call, "math.avg array contains a non-numeric value", .{});
                    try nums.append(ctx.barAlloc(), n);
                }
                if (nums.items.len == 0) return fail(ctx, call, "math.avg takes a non-empty array", .{});
                return .{ .float = mean(nums.items) };
            },
            .array => |arr| {
                var nums = std.ArrayListUnmanaged(f64).empty;
                defer nums.deinit(ctx.barAlloc());
                for (arr.itemsSlice()) |item| {
                    if (item.isStrictNa()) continue;
                    const n = asNumLoose(item) orelse return fail(ctx, call, "math.avg array contains a non-numeric value", .{});
                    try nums.append(ctx.barAlloc(), n);
                }
                if (nums.items.len == 0) return fail(ctx, call, "math.avg takes a non-empty array", .{});
                return .{ .float = mean(nums.items) };
            },
            else => {},
        }
    }

    // Multiple scalar/series values: PYNE returns `na` if any argument is
    // `None`; NaN propagates because Python's `float(nan)` succeeds.
    var nums = std.ArrayListUnmanaged(f64).empty;
    defer nums.deinit(ctx.barAlloc());
    for (args) |arg| {
        if (arg.isStrictNa()) return .na;
        const n = asNumLoose(arg) orelse return .na;
        try nums.append(ctx.barAlloc(), n);
    }
    if (nums.items.len == 0) return .na;
    return .{ .float = mean(nums.items) };
}

/// `statistics.mean` equivalent for the scalar values E1a can carry. f128
/// accumulation keeps the sum exact enough that the f64 result is the
/// correctly-rounded mean for ordinary inputs (Python computes it exactly with
/// rationals; see PARITY.md).
fn mean(nums: []const f64) f64 {
    var sum: f128 = 0;
    for (nums) |n| sum += @as(f128, n);
    return @floatCast(sum / @as(f128, @floatFromInt(nums.len)));
}

fn mathPow(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const base = asNum(call.positional[0]) orelse return .na;
    const exponent = asNum(call.positional[1]) orelse return .na;
    const r = std.math.pow(f64, base, exponent);
    if (std.math.isNan(r)) {
        // PYNE: math.pow raises ValueError on a domain error.
        return fail(ctx, call, "math.pow domain error", .{});
    }
    if (std.math.isInf(r) and std.math.isFinite(base) and std.math.isFinite(exponent)) {
        // PYNE: math.pow raises OverflowError when finite inputs overflow.
        return fail(ctx, call, "math.pow overflow", .{});
    }
    return .{ .float = r };
}

// ---------------------------------------------------------------------------
// math.round — Python banker's rounding with decimal precision
// ---------------------------------------------------------------------------

fn mathRound(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 2)) return .na;
    const n = asNum(call.positional[0]) orelse return .na;

    if (call.positional.len == 1) {
        // Python round(float) -> int, ties to even. PYNE returns an
        // arbitrary-precision int; E1a is i64 (out-of-range -> na + diag).
        const rounded = try roundDecimal(ctx.barAlloc(), n, 0);
        return intResult(ctx, call, rounded);
    }

    // Python: `round(n, int(d) if d is not None else 0)`. A missing/na
    // precision means 0, not na.
    const d_value = call.positional[1];
    var digits: i64 = 0;
    if (!d_value.isStrictNa()) {
        const d_num = asNum(d_value) orelse 0;
        if (std.math.isNan(d_num)) return .na;
        if (std.math.isInf(d_num)) return fail(ctx, call, "math.round precision is not finite", .{});
        const truncated = @trunc(d_num);
        if (truncated >= 9.0e18 or truncated <= -9.0e18) return fail(ctx, call, "math.round precision is out of range", .{});
        digits = @intFromFloat(truncated);
    }
    return .{ .float = try roundDecimal(ctx.barAlloc(), n, digits) };
}

/// Convert a finite rounded value to a Pine int. `i64` is the E1a integer
/// width; out-of-range results (including infinities) become `na` with one
/// diagnostic, never a panic.
fn intResult(ctx: *Context, call: *const CallSite, value: f64) EvalError!Value {
    if (!std.math.isFinite(value)) {
        return fail(ctx, call, "{s} result is not finite", .{call.name});
    }
    const two63: f64 = 9223372036854775808.0;
    if (value >= two63 or value < -two63) {
        return fail(ctx, call, "{s} result does not fit in i64", .{call.name});
    }
    return .{ .int = @intFromFloat(value) };
}

const F64Parts = struct {
    negative: bool,
    mantissa: u64,
    exp2: i32,
};

fn f64Parts(x: f64) F64Parts {
    const bits: u64 = @bitCast(x);
    const negative = (bits >> 63) != 0;
    const exp_bits: u16 = @intCast((bits >> 52) & 0x7ff);
    const frac = bits & 0x000f_ffff_ffff_ffff;
    if (exp_bits == 0) {
        return .{ .negative = negative, .mantissa = frac, .exp2 = -1074 };
    }
    return .{
        .negative = negative,
        .mantissa = frac | (@as(u64, 1) << 52),
        .exp2 = @as(i32, exp_bits) - 1023 - 52,
    };
}

/// CPython-compatible `round(x, digits)` for finite `x`.
///
/// A double is exactly `mantissa * 2^exp2`. When `exp2 < 0` the exact decimal
/// form is `mantissa * 5^(-exp2) / 10^(-exp2)`; when `exp2 >= 0` it is the
/// integer `mantissa << exp2`. That gives the exact decimal numerator and its
/// fractional-digit count `k`. Rounding to `digits` places is then one integer
/// division by `10^(k - digits)` with ties-to-even, and parsing the resulting
/// exact decimal string back to f64 reproduces Python's correctly-rounded
/// result (including the classic `round(2.675, 2) == 2.67`).
fn roundDecimal(alloc: std.mem.Allocator, x: f64, digits: i64) EvalError!f64 {
    if (x == 0.0) return x; // preserves -0.0
    if (std.math.isNan(x)) return std.math.nan(f64);
    if (std.math.isInf(x)) return x;
    // A double's exact decimal expansion has at most 1074 fractional digits.
    if (digits >= 1075) return x;
    // The largest finite double is < 10^309; rounding to a coarser place than
    // 10^-400 always yields zero (sign preserved).
    if (digits < -400) return if (x < 0.0) -0.0 else 0.0;

    const big = std.math.big.int;
    const parts = f64Parts(x);
    var n = try big.Managed.initSet(alloc, parts.mantissa);
    defer n.deinit();
    var k: u32 = 0;
    if (parts.exp2 >= 0) {
        try n.shiftLeft(&n, @intCast(parts.exp2));
    } else {
        k = @intCast(-parts.exp2);
        var five = try big.Managed.initSet(alloc, 5);
        defer five.deinit();
        var pow5 = try big.Managed.init(alloc);
        defer pow5.deinit();
        try pow5.pow(&five, k);
        try n.mul(&n, &pow5);
    }

    const k_i: i64 = @intCast(k);
    if (digits >= k_i) return x; // already exact at this precision

    const shift: u32 = @intCast(k_i - digits);
    var ten = try big.Managed.initSet(alloc, 10);
    defer ten.deinit();
    var divisor = try big.Managed.init(alloc);
    defer divisor.deinit();
    try divisor.pow(&ten, shift);

    var q = try big.Managed.init(alloc);
    defer q.deinit();
    var r = try big.Managed.init(alloc);
    defer r.deinit();
    try q.divFloor(&r, &n, &divisor);

    var twice_r = try big.Managed.init(alloc);
    defer twice_r.deinit();
    try twice_r.shiftLeft(&r, 1);
    switch (twice_r.order(divisor)) {
        .gt => try q.addScalar(&q, 1),
        .eq => if (q.isOdd()) try q.addScalar(&q, 1),
        .lt => {},
    }

    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(alloc);
    if (parts.negative) try buf.append(alloc, '-');
    const digits_str = q.toString(alloc, 10, .lower) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBase => unreachable,
    };
    defer alloc.free(digits_str);
    if (digits >= 0) {
        const dd: usize = @intCast(digits);
        if (digits_str.len <= dd) {
            try buf.appendSlice(alloc, "0.");
            try buf.appendNTimes(alloc, '0', dd - digits_str.len);
            try buf.appendSlice(alloc, digits_str);
        } else {
            const split = digits_str.len - dd;
            try buf.appendSlice(alloc, digits_str[0..split]);
            try buf.append(alloc, '.');
            try buf.appendSlice(alloc, digits_str[split..]);
        }
    } else {
        try buf.appendSlice(alloc, digits_str);
        try buf.appendNTimes(alloc, '0', @intCast(-digits));
    }
    return std.fmt.parseFloat(f64, buf.items) catch x;
}

// ---------------------------------------------------------------------------
// math.random — deterministic per-run SplitMix64 (documented divergence)
// ---------------------------------------------------------------------------

fn mathRandom(ctx: *Context, call: *const CallSite) EvalError!Value {
    // PYNE: 0 args -> random(); 1 arg -> uniform(0, hi); >=2 -> uniform(lo, hi)
    // using the first two and ignoring extras. na arguments propagate without
    // consuming the stream.
    const args = call.positional;
    if (args.len == 0) return .{ .float = ctx.nextRandomOpen01() };
    if (args.len == 1) {
        const hi = asNum(args[0]) orelse return .na;
        const u = ctx.nextRandomOpen01();
        return .{ .float = hi * u };
    }
    const lo = asNum(args[0]) orelse return .na;
    const hi = asNum(args[1]) orelse return .na;
    const u = ctx.nextRandomOpen01();
    return .{ .float = lo + (hi - lo) * u };
}

// ---------------------------------------------------------------------------
// math.sum — PYNE array / (series, length) forms
// ---------------------------------------------------------------------------

fn mathSum(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = call.positional;
    if (args.len == 1) {
        switch (args[0]) {
            .tuple => |items| return sumArray(ctx, call, items),
            .array => |arr| return sumArray(ctx, call, arr.itemsSlice()),
            else => return fail(ctx, call, "math.sum takes an array or (series, length)", .{}),
        }
    }
    if (args.len == 2) {
        const length = sumLength(args[1]) orelse
            return fail(ctx, call, "math.sum length must be a positive integer", .{});
        switch (args[0]) {
            .tuple => |items| return sumWindow(ctx, call, items, length),
            .array => |arr| return sumWindow(ctx, call, arr.itemsSlice(), length),
            else => {
                if (call.positional_series.len > 0) {
                    if (call.positional_series[0]) |series| return sumSeries(ctx, call, series, length);
                }
                // PYNE wraps a scalar as a one-element list: length 1 returns
                // the scalar as float; a longer window is short -> na.
                if (length != 1) return .na;
                const n = asNum(args[0]) orelse return .na;
                return .{ .float = n };
            },
        }
    }
    return fail(ctx, call, "math.sum takes an array or (series, length)", .{});
}

/// PYNE length coercion for `math.sum(source, length)`: int (or bool, Python's
/// int subclass) or an integral float, strictly positive. Strings are not
/// coerced here (PYNE checks `isinstance`).
fn sumLength(v: Value) ?usize {
    return switch (v) {
        .int => |i| if (i > 0) @as(usize, @intCast(i)) else null,
        .bool => |b| if (b) @as(usize, 1) else null,
        .float => |f| {
            if (!std.math.isFinite(f)) return null;
            const truncated = @trunc(f);
            if (truncated != f or truncated <= 0.0) return null;
            const limit: f64 = @floatFromInt(std.math.maxInt(usize));
            if (truncated > limit) return null;
            return @intFromFloat(truncated);
        },
        else => null,
    };
}

/// `math.sum(array)`: PYNE skips `None` elements and returns Python's `sum`
/// start value (`int 0`) for an empty sequence.
fn sumArray(ctx: *Context, call: *const CallSite, items: []const Value) EvalError!Value {
    var total: f64 = 0;
    var any = false;
    for (items) |item| {
        if (item.isStrictNa()) continue;
        const n = asNumLoose(item) orelse
            return fail(ctx, call, "math.sum array contains a non-numeric value", .{});
        total += n;
        any = true;
    }
    return if (any) .{ .float = total } else .{ .int = 0 };
}

/// `math.sum(array, length)`: last `length` elements; any `na`/NaN in the
/// window yields `na` (PYNE's full-window rule).
fn sumWindow(ctx: *Context, call: *const CallSite, items: []const Value, length: usize) EvalError!Value {
    _ = ctx;
    _ = call;
    if (items.len < length) return .na;
    var total: f64 = 0;
    var i: usize = items.len - length;
    while (i < items.len) : (i += 1) {
        const n = asNum(items[i]) orelse return .na;
        total += n;
    }
    return .{ .float = total };
}

fn sumSeries(ctx: *Context, call: *const CallSite, series: *eval.Series, length: usize) EvalError!Value {
    _ = ctx;
    _ = call;
    if (series.len < length) return .na;
    var total: f64 = 0;
    var i: usize = 0;
    while (i < length) : (i += 1) {
        // Series.get(0) is the newest sample; PYNE sums oldest -> newest.
        const sample = series.get(length - 1 - i) orelse return .na;
        const n = asNum(sample) orelse return .na;
        total += n;
    }
    return .{ .float = total };
}

// ---------------------------------------------------------------------------
// runtime.error
// ---------------------------------------------------------------------------

fn runtimeError(ctx: *Context, call: *const CallSite) EvalError!Value {
    const message = try formatLogMessage(ctx.runAlloc(), call.positional);
    try ctx.addCallDiagnostic(call, "{s}", .{message});
    return .na;
}

/// PYNE `format_log_message`: one argument is stringified; multiple arguments
/// try `str.format` (`{0}`), then printf (`%s`), then space-join.
fn formatLogMessage(alloc: std.mem.Allocator, parts: []const Value) EvalError![]const u8 {
    if (parts.len == 0) return "";
    if (parts.len == 1) return displayValue(alloc, parts[0]);
    const fmt = if (parts[0].isStrictNa()) "" else try displayValue(alloc, parts[0]);
    const args = parts[1..];
    if (std.mem.indexOfScalar(u8, fmt, '{') != null) {
        if (try formatBraces(alloc, fmt, args)) |out| return out;
    }
    if (std.mem.indexOfScalar(u8, fmt, '%') != null) {
        if (try formatPercent(alloc, fmt, args)) |out| return out;
    }
    var buf = std.ArrayListUnmanaged(u8).empty;
    for (parts, 0..) |part, i| {
        if (i != 0) try buf.append(alloc, ' ');
        try appendDisplay(&buf, alloc, part);
    }
    return buf.toOwnedSlice(alloc);
}

/// Minimal `str.format` subset: `{{`/`}}` escapes and `{N}` / `{}` /
/// `{N:spec}` placeholders (the spec is ignored; PYNE's `str.format` supports
/// the full grammar). Returns `null` when an index is out of range so the
/// caller can fall through, matching Python's caught `IndexError`.
fn formatBraces(alloc: std.mem.Allocator, fmt: []const u8, args: []const Value) EvalError!?[]const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    errdefer buf.deinit(alloc);
    var next_auto: usize = 0;
    var i: usize = 0;
    while (i < fmt.len) {
        const c = fmt[i];
        if (c == '{') {
            if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                try buf.append(alloc, '{');
                i += 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, fmt, i + 1, '}') orelse {
                buf.deinit(alloc);
                return null;
            };
            const inner = fmt[i + 1 .. close];
            const colon = std.mem.indexOfScalar(u8, inner, ':');
            const index_str = if (colon) |cpos| inner[0..cpos] else inner;
            const comma = std.mem.indexOfScalar(u8, index_str, ',');
            const plain = if (comma) |cpos| index_str[0..cpos] else index_str;
            var index: usize = undefined;
            if (plain.len == 0) {
                index = next_auto;
                next_auto += 1;
            } else {
                index = std.fmt.parseInt(usize, plain, 10) catch {
                    buf.deinit(alloc);
                    return null;
                };
            }
            if (index >= args.len) {
                buf.deinit(alloc);
                return null;
            }
            try appendDisplay(&buf, alloc, args[index]);
            i = close + 1;
            continue;
        }
        if (c == '}') {
            if (i + 1 < fmt.len and fmt[i + 1] == '}') {
                try buf.append(alloc, '}');
                i += 2;
                continue;
            }
            buf.deinit(alloc);
            return null;
        }
        try buf.append(alloc, c);
        i += 1;
    }
    return try buf.toOwnedSlice(alloc);
}

/// Minimal printf subset (`%%`, `%s`, `%d`, `%i`, `%f`); unsupported
/// conversions return `null` so the caller falls back to space-join.
fn formatPercent(alloc: std.mem.Allocator, fmt: []const u8, args: []const Value) EvalError!?[]const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    errdefer buf.deinit(alloc);
    var arg_index: usize = 0;
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%') {
            try buf.append(alloc, fmt[i]);
            i += 1;
            continue;
        }
        if (i + 1 >= fmt.len) {
            buf.deinit(alloc);
            return null;
        }
        const spec = fmt[i + 1];
        if (spec == '%') {
            try buf.append(alloc, '%');
            i += 2;
            continue;
        }
        if (arg_index >= args.len) {
            buf.deinit(alloc);
            return null;
        }
        const arg = args[arg_index];
        arg_index += 1;
        switch (spec) {
            's' => try appendDisplay(&buf, alloc, arg),
            'd', 'i' => {
                const n = asNumLoose(arg) orelse {
                    buf.deinit(alloc);
                    return null;
                };
                if (!std.math.isFinite(n)) {
                    buf.deinit(alloc);
                    return null;
                }
                try buf.print(alloc, "{d}", .{@as(i64, @intFromFloat(@trunc(n)))});
            },
            'f' => {
                const n = asNumLoose(arg) orelse {
                    buf.deinit(alloc);
                    return null;
                };
                try buf.print(alloc, "{d:.6}", .{n});
            },
            else => {
                buf.deinit(alloc);
                return null;
            },
        }
        i += 2;
    }
    if (arg_index != args.len) {
        buf.deinit(alloc);
        return null;
    }
    return try buf.toOwnedSlice(alloc);
}

/// Python `str(value)` for log/runtime messages: `None` -> `"na"`, bool ->
/// `"True"`/`"False"`, float -> Python repr, containers -> Python repr-ish.
fn displayValue(alloc: std.mem.Allocator, v: Value) EvalError![]const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    try appendDisplay(&buf, alloc, v);
    return buf.toOwnedSlice(alloc);
}

fn appendDisplay(buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: Value) EvalError!void {
    switch (v) {
        .na => try buf.appendSlice(alloc, "na"),
        .int => |i| try buf.print(alloc, "{d}", .{i}),
        .float => |f| ast_dump.pyReprFloat(buf, alloc, f) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        },
        .bool => |b| try buf.appendSlice(alloc, if (b) "True" else "False"),
        .string => |s| try buf.appendSlice(alloc, s),
        .color => |s| try buf.appendSlice(alloc, s),
        .tuple => |items| try appendListRepr(buf, alloc, items),
        .array => |arr| try appendListRepr(buf, alloc, arr.itemsSlice()),
        .map => |m| try buf.print(alloc, "map({d})", .{m.len()}),
        .matrix => |m| try buf.print(alloc, "matrix({d}x{d})", .{ m.rows, m.cols }),
        .line, .label, .linefill, .chart_point, .box, .polyline, .table, .footprint, .volume_row => try buf.appendSlice(alloc, v.drawingText().?),
        // PYNE binds an enum as a plain dict; `str(Enum)` is the dict repr.
        .enum_value => |e| try stringify.appendEnumRepr(buf, alloc, e),
        .type_object => |t| try buf.print(alloc, "<type {s}>", .{t.name}),
        .udt_instance => |o| try stringify.appendUdtInstanceStr(buf, alloc, o),
    }
}

// ---------------------------------------------------------------------------
// E8a — alert / alert.freq_* (PYNE builtins/alerts.py)
// ---------------------------------------------------------------------------

/// PYNE `_call_builtin` list-style kwargs fallback: a handler without a
/// `_KWARG_ORDER` table sees the positional values followed by the keyword
/// values in written order (`_merge_kwargs_into_args` step 4). `alert` and
/// `log.*` are list-style handlers, so this reproduces the exact argument list
/// PYNE's handler receives (including its append quirk for named arguments).
fn mergedCallParts(ctx: *Context, call: *const CallSite) EvalError![]const Value {
    if (call.named.len == 0) return call.positional;
    const parts = try ctx.barAlloc().alloc(Value, call.positional.len + call.named.len);
    @memcpy(parts[0..call.positional.len], call.positional);
    for (call.named, 0..) |arg, i| parts[call.positional.len + i] = arg.value;
    return parts;
}

/// `alert.freq_all` — PYNE registers the canonical token `"all"` as a value.
fn alertFreqAll(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    _ = call;
    return .{ .string = "all" };
}

/// `alert.freq_once_per_bar` — canonical token `"once_per_bar"`.
fn alertFreqOncePerBar(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    _ = call;
    return .{ .string = "once_per_bar" };
}

/// `alert.freq_once_per_bar_close` — canonical token `"once_per_bar_close"`.
fn alertFreqOncePerBarClose(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    _ = call;
    return .{ .string = "once_per_bar_close" };
}

const AlertFreqAlias = struct { raw: []const u8, canonical: []const u8 };

/// PYNE `_FREQ_ALIASES`; lookup happens after `strip().lower()` and literal
/// space → underscore replacement.
const alert_freq_aliases = [_]AlertFreqAlias{
    .{ .raw = "once_per_bar", .canonical = "once_per_bar" },
    .{ .raw = "freq_once_per_bar", .canonical = "once_per_bar" },
    .{ .raw = "alert.freq_once_per_bar", .canonical = "once_per_bar" },
    .{ .raw = "once_per_bar_close", .canonical = "once_per_bar_close" },
    .{ .raw = "freq_once_per_bar_close", .canonical = "once_per_bar_close" },
    .{ .raw = "alert.freq_once_per_bar_close", .canonical = "once_per_bar_close" },
    .{ .raw = "all", .canonical = "all" },
    .{ .raw = "freq_all", .canonical = "all" },
    .{ .raw = "alert.freq_all", .canonical = "all" },
};

/// PYNE `normalize_alert_freq`: `None`/empty → `once_per_bar`; aliases map to
/// the canonical token; any other non-empty token is kept verbatim.
fn normalizeAlertFreq(alloc: std.mem.Allocator, raw: []const u8) EvalError![]const u8 {
    const token = try alloc.dupe(u8, pyTrim(raw));
    for (token) |*c| {
        c.* = std.ascii.toLower(c.*);
        if (c.* == ' ') c.* = '_';
    }
    for (alert_freq_aliases) |alias| {
        if (std.mem.eql(u8, token, alias.raw)) return alias.canonical;
    }
    if (token.len == 0) return "once_per_bar";
    return token;
}

/// PYNE `_should_fire_alert` for `source="alert"` (no title). `freq_all`
/// always fires; the other frequencies dedupe by `(message, freq)` per bar.
/// The engine has no `barstate`, so every bar is treated as confirmed (PYNE's
/// no-barstate default) and `once_per_bar_close` dedupes like `once_per_bar`.
fn shouldFireAlert(ctx: *Context, message: []const u8, freq: []const u8) EvalError!bool {
    return ctx.shouldFireAlert(.alert, "", message, freq);
}

/// Pine `alert(message, freq?)` — record-only, no delivery.
///
/// PYNE `_builtin_alert`: zero arguments is a soft no-op; the message is
/// stringified (`None` → `""`); the frequency defaults to `once_per_bar`;
/// extra positional arguments are ignored. The firing is gated exactly like
/// PYNE before it becomes an [`eval.AlertRecord`].
fn alertCall(ctx: *Context, call: *const CallSite) EvalError!Value {
    const parts = try mergedCallParts(ctx, call);
    if (parts.len == 0) return .na;
    const message = if (parts[0].isStrictNa())
        ""
    else
        try pythonStr(ctx.runAlloc(), parts[0], "None");
    const freq = if (parts.len > 1 and !parts[1].isStrictNa())
        try normalizeAlertFreq(ctx.runAlloc(), try pythonStr(ctx.runAlloc(), parts[1], "None"))
    else
        "once_per_bar";
    if (!try shouldFireAlert(ctx, message, freq)) return .na;
    try ctx.addAlert(.{
        .kind = .alert,
        .bar_index = ctx.bar_index,
        .message = message,
        .freq = freq,
    });
    return .na;
}

// ---------------------------------------------------------------------------
// E8a — log.* (PYNE builtins/logging.py)
// ---------------------------------------------------------------------------

fn logInfo(ctx: *Context, call: *const CallSite) EvalError!Value {
    return logCall(ctx, call, .info);
}

fn logWarning(ctx: *Context, call: *const CallSite) EvalError!Value {
    return logCall(ctx, call, .warning);
}

fn logError(ctx: *Context, call: *const CallSite) EvalError!Value {
    return logCall(ctx, call, .@"error");
}

/// Record one `log.<level>(message, …)` call. The message uses PYNE
/// `format_log_message` (`{0}` format, printf `%s`, or space-join); the
/// engine never writes to a console or file.
fn logCall(ctx: *Context, call: *const CallSite, level: eval.LogLevel) EvalError!Value {
    const parts = try mergedCallParts(ctx, call);
    const message = try formatLogMessage(ctx.runAlloc(), parts);
    try ctx.addLog(.{
        .level = level,
        .bar_index = ctx.bar_index,
        .message = message,
    });
    return .na;
}

// ---------------------------------------------------------------------------
// E8a — ticker.* symbol builders (PYNE builtins/ticker.py)
// ---------------------------------------------------------------------------
//
// PYNE returns a `TickerInfo` whose `__str__` is the symbol id. The engine has
// no metadata carrier: session/adjustment/style/source/reversal fields are
// accepted (and bound exactly like the Python signature) but only the
// `str(TickerInfo)` text is observable. Every builder therefore returns a
// `.string`, and `na` stringifies as Python's `None` inside f-strings.

const ticker_max_params = 6;

/// PYNE `_PNF_SOURCES` (lower-case spellings).
const ticker_pnf_sources = [_][]const u8{
    "hl", "close", "open", "high", "low", "hlc3", "ohlc4", "hlcc4", "oc2", "h", "l", "o", "c",
};

const TickerArgs = struct {
    values: [ticker_max_params]?Value = @splat(null),
    kwargs: [ticker_max_params]eval.NamedArg = undefined,
    kw_len: usize = 0,

    fn get(self: *const TickerArgs, index: usize) Value {
        return self.values[index] orelse .na;
    }

    fn has(self: *const TickerArgs, index: usize) bool {
        return self.values[index] != null;
    }

    fn kw(self: *const TickerArgs, name: []const u8) ?Value {
        for (self.kwargs[0..self.kw_len]) |arg| {
            if (std.mem.eql(u8, arg.name, name)) return arg.value;
        }
        return null;
    }
};

/// Bind a Pine call to the Python parameter list of a `ticker.py` function.
/// Named arguments that match a declared parameter bind there; the rest go to
/// `**kwargs` when the Python signature has one, otherwise they are a
/// TypeError (one diagnostic + `na`). `*extra` positional arguments are
/// absorbed when the signature has one, otherwise extra positionals are a
/// TypeError.
fn bindTickerArgs(
    ctx: *Context,
    call: *const CallSite,
    comptime names: []const []const u8,
    comptime varargs: bool,
    comptime has_kwargs: bool,
) EvalError!?TickerArgs {
    var bound = TickerArgs{};
    if (!varargs and call.positional.len > names.len) {
        try ctx.addCallDiagnostic(call, "{s}() takes at most {d} positional argument(s), got {d}", .{ call.name, names.len, call.positional.len });
        return null;
    }
    for (call.positional, 0..) |value, i| {
        if (i >= names.len) break;
        bound.values[i] = value;
    }
    for (call.named) |arg| {
        var matched = false;
        inline for (names, 0..) |param_name, i| {
            if (std.mem.eql(u8, arg.name, param_name)) {
                if (bound.values[i] != null) {
                    try ctx.addCallDiagnostic(call, "{s}() got multiple values for argument `{s}`", .{ call.name, param_name });
                    return null;
                }
                bound.values[i] = arg.value;
                matched = true;
            }
        }
        if (matched) continue;
        if (!has_kwargs) {
            try ctx.addCallDiagnostic(call, "{s}() got an unexpected keyword argument `{s}`", .{ call.name, arg.name });
            return null;
        }
        if (bound.kw_len >= ticker_max_params) {
            try ctx.addCallDiagnostic(call, "{s}() got too many keyword arguments", .{call.name});
            return null;
        }
        bound.kwargs[bound.kw_len] = arg;
        bound.kw_len += 1;
    }
    return bound;
}

fn requireTickerArg(ctx: *Context, call: *const CallSite, bound: *const TickerArgs, index: usize, name: []const u8) EvalError!bool {
    if (bound.has(index)) return true;
    try ctx.addCallDiagnostic(call, "{s}() missing required argument `{s}`", .{ call.name, name });
    return false;
}

/// Python `str(value)` with `None` → `"None"` (ticker f-strings).
fn tickerText(ctx: *Context, value: Value) EvalError![]const u8 {
    return pythonStr(ctx.runAlloc(), value, "None");
}

/// Python `float(value)` for the pointfigure numeric slots, or `null` when the
/// conversion raises (`None`, colors, tuples, non-numeric strings).
fn tickerFloatOrNull(value: Value) ?f64 {
    return switch (value) {
        .na => null,
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        .string => |s| parsePythonFloat(s),
        else => null,
    };
}

/// PYNE `_as_float_default`: conversion failure falls back to `default`.
fn tickerFloatDefault(value: Value, default: f64) f64 {
    return tickerFloatOrNull(value) orelse default;
}

/// PYNE `_looks_like_number` (`float(v)` succeeds).
fn tickerLooksLikeNumber(s: []const u8) bool {
    return parsePythonFloat(s) != null;
}

/// PYNE `arg1.lower() in _PNF_SOURCES` (ASCII case folding is sufficient: the
/// set is ASCII).
fn tickerPnfSource(s: []const u8) bool {
    for (ticker_pnf_sources) |source| {
        if (std.ascii.eqlIgnoreCase(s, source)) return true;
    }
    return false;
}

/// PYNE `_as_int_or_none`: `None`/non-numeric → `null`; finite numbers are
/// truncated toward zero. The result stays `f64` so an out-of-`i64` magnitude
/// still prints its Python-int digits.
fn tickerIntOrNull(value: Value) ?f64 {
    const n = tickerFloatOrNull(value) orelse return null;
    if (!std.math.isFinite(n)) return null;
    return @trunc(n);
}

fn appendTickerInt(buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, n: f64) EvalError!void {
    const min_f = @as(f64, @floatFromInt(std.math.minInt(i64)));
    const max_exclusive = 9223372036854775808.0; // 2^63
    if (n >= min_f and n < max_exclusive) {
        try buf.print(alloc, "{d}", .{@as(i64, @intFromFloat(n))});
        return;
    }
    try buf.print(alloc, "{d:.0}", .{n});
}

fn tickerNew(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{ "prefix", "ticker", "session", "adjustment" }, true, true)) orelse return .na;
    const prefix = bound.get(0);
    const tick = bound.get(1);
    const p = if (prefix.isStrictNa()) "" else pyTrim(try tickerText(ctx, prefix));
    const t = if (tick.isStrictNa()) "" else pyTrim(try tickerText(ctx, tick));
    var symbol: []const u8 = "";
    if (p.len != 0 and t.len != 0) {
        symbol = try std.fmt.allocPrint(ctx.runAlloc(), "{s}:{s}", .{ p, t });
    } else if (t.len != 0) {
        symbol = t;
    } else if (p.len != 0) {
        symbol = p;
    } else if (bound.kw("symbol")) |sym| {
        if (!sym.isStrictNa()) symbol = try tickerText(ctx, sym);
    }
    return .{ .string = symbol };
}

fn tickerModify(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{ "ticker", "symbol", "session", "adjust" }, true, true)) orelse return .na;
    if (!try requireTickerArg(ctx, call, &bound, 0, "ticker")) return .na;
    const base = bound.get(0);
    // PYNE accepts a TickerInfo or a plain string; any other value raises an
    // AttributeError, which the engine reports as one diagnostic + na.
    if (base != .string) {
        try ctx.addCallDiagnostic(call, "ticker.modify() expects a ticker or symbol string", .{});
        return .na;
    }
    const replacement = if (bound.has(1) and !bound.get(1).isStrictNa())
        try tickerText(ctx, bound.get(1))
    else
        base.string;
    return .{ .string = replacement };
}

fn tickerInherit(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{ "ticker_str", "symbol" }, true, false)) orelse return .na;
    if (bound.has(1) and !bound.get(1).isStrictNa()) {
        return .{ .string = try tickerText(ctx, bound.get(1)) };
    }
    if (!bound.get(0).isStrictNa()) {
        return .{ .string = try tickerText(ctx, bound.get(0)) };
    }
    return .{ .string = "" };
}

fn tickerStandard(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{"ticker_str"}, true, true)) orelse return .na;
    var value = bound.get(0);
    if (bound.kw("ticker")) |kw| {
        value = kw;
    } else if (bound.kw("symbol")) |kw| {
        value = kw;
    }
    if (value.isStrictNa()) return .{ .string = "" };
    return .{ .string = try tickerText(ctx, value) };
}

fn tickerHeikinashi(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{"ticker_str"}, false, false)) orelse return .na;
    if (!try requireTickerArg(ctx, call, &bound, 0, "ticker_str")) return .na;
    const symbol = try tickerText(ctx, bound.get(0));
    return .{ .string = try std.fmt.allocPrint(ctx.runAlloc(), "HA({s})", .{symbol}) };
}

fn tickerKagi(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{ "ticker_str", "short", "style" }, false, false)) orelse return .na;
    if (!try requireTickerArg(ctx, call, &bound, 0, "ticker_str")) return .na;
    const symbol = try tickerText(ctx, bound.get(0));
    const short = if (bound.has(1)) try tickerText(ctx, bound.get(1)) else "3.0";
    return .{ .string = try std.fmt.allocPrint(ctx.runAlloc(), "KAGI({s},{s})", .{ symbol, short }) };
}

fn tickerLinebreak(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{ "ticker_str", "reversal" }, false, false)) orelse return .na;
    if (!try requireTickerArg(ctx, call, &bound, 0, "ticker_str")) return .na;
    const symbol = try tickerText(ctx, bound.get(0));
    const reversal = if (bound.has(1)) try tickerText(ctx, bound.get(1)) else "3";
    return .{ .string = try std.fmt.allocPrint(ctx.runAlloc(), "LB({s},{s})", .{ symbol, reversal }) };
}

fn tickerRenko(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{ "ticker_str", "boxsize", "style" }, false, false)) orelse return .na;
    if (!try requireTickerArg(ctx, call, &bound, 0, "ticker_str")) return .na;
    const symbol = try tickerText(ctx, bound.get(0));
    const boxsize = if (bound.has(1)) try tickerText(ctx, bound.get(1)) else "1.0";
    return .{ .string = try std.fmt.allocPrint(ctx.runAlloc(), "RENKO({s},{s})", .{ symbol, boxsize }) };
}

fn tickerPointfigure(ctx: *Context, call: *const CallSite) EvalError!Value {
    const bound = (try bindTickerArgs(ctx, call, &.{ "ticker_str", "source_or_boxsize", "style", "param", "reversal" }, true, true)) orelse return .na;
    if (!try requireTickerArg(ctx, call, &bound, 0, "ticker_str")) return .na;

    const alloc = ctx.runAlloc();
    const symbol = try tickerText(ctx, bound.get(0));
    const style_arg = bound.get(2);
    var style_s: ?[]const u8 = null;
    if (!style_arg.isStrictNa()) style_s = try tickerText(ctx, style_arg);
    const reversal: ?f64 = tickerIntOrNull(bound.get(4));
    var source: ?[]const u8 = null;
    var boxsize: f64 = 1.0;

    // Named kwargs (PYNE signature: `source`/`boxsize` are the **kwargs slots;
    // `style`/`param`/`reversal` bind to declared parameters above).
    if (bound.kw("source")) |value| {
        if (!value.isStrictNa()) source = try tickerText(ctx, value);
    }
    if (bound.kw("boxsize")) |value| {
        if (!value.isStrictNa()) boxsize = tickerFloatDefault(value, 1.0);
    }

    const arg1 = bound.get(1);
    const is_source = arg1 == .string and (tickerPnfSource(arg1.string) or !tickerLooksLikeNumber(arg1.string));
    if (is_source) {
        // Full form: (symbol, source, style, param, reversal).
        source = try tickerText(ctx, arg1);
        if (!style_arg.isStrictNa()) style_s = try tickerText(ctx, style_arg);
        if (bound.has(3) and !bound.get(3).isStrictNa()) boxsize = tickerFloatDefault(bound.get(3), 1.0);
    } else {
        // Legacy: (symbol, boxsize[, style]) with `param` overriding boxsize.
        boxsize = tickerFloatDefault(arg1, 1.0);
        if (!style_arg.isStrictNa()) style_s = try tickerText(ctx, style_arg);
        if (bound.has(3) and !bound.get(3).isStrictNa()) boxsize = tickerFloatDefault(bound.get(3), boxsize);
    }

    var parts = std.ArrayListUnmanaged(u8).empty;
    try parts.appendSlice(alloc, "PF(");
    try parts.appendSlice(alloc, symbol);
    try parts.append(alloc, ',');
    try appendPythonStr(&parts, alloc, .{ .float = boxsize }, "None");
    if (source) |s| {
        if (s.len != 0) {
            try parts.append(alloc, ',');
            try parts.appendSlice(alloc, s);
        }
    }
    if (style_s) |s| {
        if (s.len != 0) {
            try parts.append(alloc, ',');
            try parts.appendSlice(alloc, s);
        }
    }
    if (reversal) |rev| {
        try parts.append(alloc, ',');
        try appendTickerInt(&parts, alloc, rev);
    }
    try parts.append(alloc, ')');
    return .{ .string = try parts.toOwnedSlice(alloc) };
}

// ---------------------------------------------------------------------------
// iff / string (bare casts)
// ---------------------------------------------------------------------------

fn iff(ctx: *Context, call: *const CallSite) EvalError!Value {
    // PYNE: len(args) < 3 is an error; extras are ignored.
    if (call.positional.len < 3) {
        return fail(ctx, call, "iff() takes condition, then, else", .{});
    }
    const cond = call.positional[0];
    if (cond.isStrictNa()) return .na;
    return if (cond.pythonTruthy()) call.positional[1] else call.positional[2];
}

fn stringCast(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    return .{ .string = try stringValue(ctx.runAlloc(), call.positional[0]) };
}

/// Pine v6 `string(x)` (PYNE `_builtin_string`): bools are lowercase, `na` is
/// `"na"`, floats use Python's `str` (same as `repr` in Python 3).
fn stringValue(alloc: std.mem.Allocator, v: Value) EvalError![]const u8 {
    return switch (v) {
        .na => "na",
        .int => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .float => |f| blk: {
            var buf = std.ArrayListUnmanaged(u8).empty;
            ast_dump.pyReprFloat(&buf, alloc, f) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            break :blk try buf.toOwnedSlice(alloc);
        },
        .bool => |b| if (b) "true" else "false",
        .string => |s| s,
        .color => |s| s,
        .tuple => |items| try listRepr(alloc, items),
        .array => |arr| try listRepr(alloc, arr.itemsSlice()),
        .map => |m| try std.fmt.allocPrint(alloc, "map({d})", .{m.len()}),
        .matrix => |m| try std.fmt.allocPrint(alloc, "matrix({d}x{d})", .{ m.rows, m.cols }),
        .line, .label, .linefill, .chart_point, .box, .polyline, .table, .footprint, .volume_row => v.drawingText().?,
        .enum_value => |e| blk: {
            var buf = std.ArrayListUnmanaged(u8).empty;
            try stringify.appendEnumRepr(&buf, alloc, e);
            break :blk try buf.toOwnedSlice(alloc);
        },
        .type_object => |t| try std.fmt.allocPrint(alloc, "<type {s}>", .{t.name}),
        .udt_instance => |o| blk: {
            var buf = std.ArrayListUnmanaged(u8).empty;
            try stringify.appendUdtInstanceStr(&buf, alloc, o);
            break :blk try buf.toOwnedSlice(alloc);
        },
    };
}

// ---------------------------------------------------------------------------
// E1b shared helpers (PYNE strings.py / color.py / input.py)
// ---------------------------------------------------------------------------

/// Python `str(value)` / `repr` helpers shared with `array.zig` through
/// [`stringify.zig`](stringify.zig). `none_text` is how PYNE renders `None`
/// in the caller's context (`"None"` for `input.string`, `"NaN"` for
/// `str.tostring`).
const pythonStr = stringify.pythonStr;
const appendPythonStr = stringify.appendPythonStr;
const appendListRepr = stringify.appendListRepr;
const listRepr = stringify.listRepr;
const appendReprString = stringify.appendReprString;

/// PYNE `_coerce_str_arg`: `None` → `""`, non-strings → `str(value)`.
fn pythonStrOrEmpty(alloc: std.mem.Allocator, v: Value) EvalError![]const u8 {
    if (v.isStrictNa()) return "";
    return pythonStr(alloc, v, "None");
}

/// Python `str.isspace()` for the Unicode 16 White_Space set plus the four
/// ASCII information separators U+001C..U+001F (which `str.split()` also
/// treats as whitespace).
fn isPyWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x1C...0x1F, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Python `str.strip()` (Unicode whitespace on both ends).
fn pyTrim(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const len: usize = std.unicode.utf8ByteSequenceLength(s[start]) catch 1;
        if (start + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[start .. start + len]) catch break;
        if (!isPyWhitespace(cp)) break;
        start += len;
    }
    var end: usize = s.len;
    while (end > start) {
        var begin = end - 1;
        while (begin > start and (s[begin] & 0xC0) == 0x80) begin -= 1;
        const len: usize = std.unicode.utf8ByteSequenceLength(s[begin]) catch break;
        if (begin + len != end) break;
        const cp = std.unicode.utf8Decode(s[begin..end]) catch break;
        if (!isPyWhitespace(cp)) break;
        end = begin;
    }
    return s[start..end];
}

fn cpCount(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Byte offset of codepoint index `cp_idx` (or `s.len` past the end).
fn cpByteIndex(s: []const u8, cp_idx: usize) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (n += 1) {
        if (n == cp_idx) return i;
        const len: usize = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(len, s.len - i);
    }
    return s.len;
}

fn cpSlice(s: []const u8, start: usize, end: usize) []const u8 {
    return s[cpByteIndex(s, start)..cpByteIndex(s, end)];
}

/// Python `s[start:end]` with `None` bounds and negative/clamped indices.
fn pySlice(s: []const u8, start_opt: ?i64, end_opt: ?i64) []const u8 {
    const len_i: i64 = @intCast(cpCount(s));
    var start = start_opt orelse 0;
    var end = end_opt orelse len_i;
    if (start < 0) start += len_i;
    if (end < 0) end += len_i;
    if (start < 0) start = 0;
    if (end < 0) end = 0;
    if (start > len_i) start = len_i;
    if (end > len_i) end = len_i;
    if (end < start) end = start;
    return cpSlice(s, @intCast(start), @intCast(end));
}

/// PYNE `pine_expect_int`: int/bool pass, numeric strings and floats coerce
/// (near-integer → banker's round, otherwise floor), `na`/NaN/inf are errors.
fn expectIntArg(ctx: *Context, call: *const CallSite, v: Value) EvalError!?i64 {
    switch (v) {
        .int => |i| return i,
        .bool => |b| return if (b) 1 else 0,
        .na => {
            try ctx.addCallDiagnostic(call, "{s} expects an integer, got na", .{call.name});
            return null;
        },
        .float => |f| return try floatToPeriodInt(ctx, call, f),
        .string => |s| {
            const f = parsePythonFloat(s) orelse {
                try ctx.addCallDiagnostic(call, "{s} expects an integer, got a non-numeric string", .{call.name});
                return null;
            };
            return try floatToPeriodInt(ctx, call, f);
        },
        else => {
            try ctx.addCallDiagnostic(call, "{s} expects an integer, got {s}", .{ call.name, v.typeName() });
            return null;
        },
    }
}

fn floatToPeriodInt(ctx: *Context, call: *const CallSite, f: f64) EvalError!?i64 {
    if (std.math.isNan(f)) {
        try ctx.addCallDiagnostic(call, "{s} expects an integer, got na", .{call.name});
        return null;
    }
    if (std.math.isInf(f)) {
        try ctx.addCallDiagnostic(call, "{s} expects an integer, got infinity", .{call.name});
        return null;
    }
    const two63: f64 = 9223372036854775808.0;
    if (f >= two63 or f <= -two63) {
        try ctx.addCallDiagnostic(call, "{s} integer is out of i64 range", .{call.name});
        return null;
    }
    const rounded = try roundDecimal(ctx.barAlloc(), f, 0);
    if (@abs(f - rounded) <= 1e-9) return @intFromFloat(rounded);
    return @intFromFloat(@floor(f));
}

/// Python `int(x)` for timestamps / color components: truncation toward zero.
fn pyIntTrunc(v: Value) ?i64 {
    const two63: f64 = 9223372036854775808.0;
    return switch (v) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk null;
            const t = @trunc(f);
            if (t >= two63 or t <= -two63) break :blk null;
            break :blk @intFromFloat(t);
        },
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
            if (trimmed.len == 0) break :blk null;
            break :blk std.fmt.parseInt(i64, trimmed, 10) catch null;
        },
        else => null,
    };
}

/// Python `round(x)` → int (banker's rounding).
fn pyRoundToInt(ctx: *Context, f: f64) EvalError!?i64 {
    if (!std.math.isFinite(f)) return null;
    const two63: f64 = 9223372036854775808.0;
    if (f >= two63 or f <= -two63) return null;
    const r = try roundDecimal(ctx.barAlloc(), f, 0);
    return @intFromFloat(r);
}

// ---------------------------------------------------------------------------
// Python number formatting (strings.py `_format_pine_number`, `format`)
// ---------------------------------------------------------------------------

/// Fixed-point formatting of the correctly-rounded decimal value. Zig's own
/// `{d:.N}` rounds the shortest repr (`2.675` → `2.68`), so round through the
/// exact-binary [`roundDecimal`] first, then format.
fn formatFixed(alloc: std.mem.Allocator, value: f64, decimals: usize) EvalError![]const u8 {
    const rounded = try roundDecimal(alloc, value, @intCast(decimals));
    return std.fmt.allocPrint(alloc, "{d:.[1]}", .{ rounded, decimals });
}

/// Python `format(value, ".Ne")` / `".NE"`: fixed mantissa precision with a
/// signed, at-least-two-digit exponent (`1.234568e+06`).
fn formatSci(alloc: std.mem.Allocator, value: f64, precision: usize, upper: bool) EvalError![]const u8 {
    const sci = try std.fmt.allocPrint(alloc, "{e:.[1]}", .{ value, precision });
    defer alloc.free(sci);
    const e_idx = std.mem.indexOfScalar(u8, sci, 'e') orelse return alloc.dupe(u8, sci);
    const exp10 = std.fmt.parseInt(i32, sci[e_idx + 1 ..], 10) catch 0;
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, sci[0..e_idx]);
    try out.append(alloc, if (upper) 'E' else 'e');
    try out.append(alloc, if (exp10 < 0) '-' else '+');
    const abs_exp: u32 = @intCast(if (exp10 < 0) -exp10 else exp10);
    var exp_buf: [8]u8 = undefined;
    const exp_str = std.fmt.bufPrint(&exp_buf, "{d}", .{abs_exp}) catch unreachable;
    if (exp_str.len < 2) try out.append(alloc, '0');
    try out.appendSlice(alloc, exp_str);
    return out.toOwnedSlice(alloc);
}

/// Python `format(value, "g")` with the default precision 6.
fn formatG(alloc: std.mem.Allocator, value: f64, precision_in: usize) EvalError![]const u8 {
    if (std.math.isNan(value)) return alloc.dupe(u8, "nan");
    if (std.math.isPositiveInf(value)) return alloc.dupe(u8, "inf");
    if (std.math.isNegativeInf(value)) return alloc.dupe(u8, "-inf");
    const negative = std.math.signbit(value);
    const abs = @abs(value);
    if (abs == 0.0) return alloc.dupe(u8, "0");
    const precision = if (precision_in == 0) 1 else precision_in;

    const sci = try std.fmt.allocPrint(alloc, "{e:.[1]}", .{ abs, precision - 1 });
    defer alloc.free(sci);
    const e_idx = std.mem.indexOfScalar(u8, sci, 'e') orelse return alloc.dupe(u8, sci);
    const mant = sci[0..e_idx];
    const exp10 = std.fmt.parseInt(i32, sci[e_idx + 1 ..], 10) catch 0;

    var digits = std.ArrayListUnmanaged(u8).empty;
    defer digits.deinit(alloc);
    for (mant) |c| {
        if (c != '.') try digits.append(alloc, c);
    }
    while (digits.items.len > 0 and digits.items[digits.items.len - 1] == '0') {
        _ = digits.pop();
    }
    if (digits.items.len == 0) try digits.append(alloc, '0');

    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    if (negative) try out.append(alloc, '-');
    if (exp10 >= -4 and exp10 < @as(i32, @intCast(precision))) {
        const d = digits.items;
        if (exp10 >= 0) {
            const int_len: usize = @intCast(exp10 + 1);
            if (d.len <= int_len) {
                try out.appendSlice(alloc, d);
                try out.appendNTimes(alloc, '0', int_len - d.len);
            } else {
                try out.appendSlice(alloc, d[0..int_len]);
                try out.append(alloc, '.');
                try out.appendSlice(alloc, d[int_len..]);
            }
        } else {
            try out.appendSlice(alloc, "0.");
            try out.appendNTimes(alloc, '0', @intCast(-exp10 - 1));
            try out.appendSlice(alloc, d);
        }
    } else {
        try out.append(alloc, digits.items[0]);
        if (digits.items.len > 1) {
            try out.append(alloc, '.');
            try out.appendSlice(alloc, digits.items[1..]);
        }
        try out.append(alloc, 'e');
        try out.append(alloc, if (exp10 < 0) '-' else '+');
        const abs_exp: u32 = @intCast(if (exp10 < 0) -exp10 else exp10);
        var exp_buf: [8]u8 = undefined;
        const exp_str = std.fmt.bufPrint(&exp_buf, "{d}", .{abs_exp}) catch unreachable;
        if (exp_str.len < 2) try out.append(alloc, '0');
        try out.appendSlice(alloc, exp_str);
    }
    return out.toOwnedSlice(alloc);
}

/// PYNE `_format_volume`: K/M/B/T suffix, three decimals, no suffix below 1K.
fn formatVolume(alloc: std.mem.Allocator, value: f64) EvalError![]const u8 {
    if (std.math.isNan(value) or std.math.isInf(value)) {
        return pythonStr(alloc, .{ .float = value }, "None");
    }
    const negative = value < 0;
    const magnitude = @abs(value);
    const scales = [_]struct { suffix: []const u8, scale: f64 }{
        .{ .suffix = "T", .scale = 1e12 },
        .{ .suffix = "B", .scale = 1e9 },
        .{ .suffix = "M", .scale = 1e6 },
        .{ .suffix = "K", .scale = 1e3 },
    };
    for (scales) |entry| {
        if (magnitude >= entry.scale) {
            const scaled = magnitude / entry.scale;
            const text = try formatFixed(alloc, scaled, 3);
            defer alloc.free(text);
            var end = text.len;
            while (end > 0 and text[end - 1] == '0') end -= 1;
            if (end > 0 and text[end - 1] == '.') end -= 1;
            return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{
                if (negative) "-" else "", text[0..end], entry.suffix,
            });
        }
    }
    const text = try formatFixed(alloc, magnitude, 0);
    defer alloc.free(text);
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ if (negative) "-" else "", text });
}

/// PYNE `_format_pine_number`. Returns `null` when `fmt` is not a Pine number
/// pattern so the caller can fall through to Python `format` / `str`.
fn formatPineNumber(alloc: std.mem.Allocator, value: f64, fmt_in: []const u8) EvalError!?[]const u8 {
    if (std.math.isNan(value)) return try alloc.dupe(u8, "NaN");
    if (std.math.isPositiveInf(value)) return try alloc.dupe(u8, "Infinity");
    if (std.math.isNegativeInf(value)) return try alloc.dupe(u8, "-Infinity");

    const fmt = std.mem.trim(u8, fmt_in, " \t\n\r\x0b\x0c");
    if (fmt.len == 0) return null;
    var pattern: []const u8 = fmt;
    if (std.ascii.eqlIgnoreCase(fmt, "volume")) return try formatVolume(alloc, value);
    if (std.ascii.eqlIgnoreCase(fmt, "percent")) {
        pattern = "0.00%";
    } else if (std.ascii.eqlIgnoreCase(fmt, "mintick") or std.ascii.eqlIgnoreCase(fmt, "price")) {
        pattern = "#.##########";
    } else if (std.ascii.eqlIgnoreCase(fmt, "inherit")) {
        return null;
    }

    var suffix: []const u8 = "";
    if (pattern.len > 0 and pattern[pattern.len - 1] == '%') {
        suffix = "%";
        pattern = pattern[0 .. pattern.len - 1];
    }
    if (pattern.len == 0) return null;
    for (pattern) |c| {
        if (c != '#' and c != '0' and c != '.' and c != ',') return null;
    }
    if (std.mem.count(u8, pattern, ".") > 1) return null;
    const grouping = std.mem.indexOfScalar(u8, pattern, ',') != null;
    var cleaned = std.ArrayListUnmanaged(u8).empty;
    defer cleaned.deinit(alloc);
    for (pattern) |c| {
        if (c != ',') try cleaned.append(alloc, c);
    }
    const no_commas = cleaned.items;
    const dot = std.mem.indexOfScalar(u8, no_commas, '.');
    const int_pattern = if (dot) |d| no_commas[0..d] else no_commas;
    var dec_pattern: []const u8 = if (dot) |d| no_commas[d + 1 ..] else "";
    if (int_pattern.len == 0 and dec_pattern.len == 0) return null;
    if (dec_pattern.len == 0 and dot != null) dec_pattern = "";

    const decimals = dec_pattern.len;
    const text = try formatFixed(alloc, value, decimals);
    defer alloc.free(text);
    var body = text;
    var owned_body: ?[]u8 = null;
    defer if (owned_body) |b| alloc.free(b);

    const negative = body.len > 0 and body[0] == '-';
    if (negative) body = body[1..];

    if (decimals > 0) {
        if (std.mem.indexOfScalar(u8, body, '.')) |d| {
            const int_text = body[0..d];
            var frac_text = body[d + 1 ..];
            var trim_from = dec_pattern.len;
            while (trim_from > 0 and dec_pattern[trim_from - 1] == '#' and
                frac_text.len > 0 and frac_text[frac_text.len - 1] == '0')
            {
                frac_text = frac_text[0 .. frac_text.len - 1];
                trim_from -= 1;
            }
            if (frac_text.len == 0) {
                body = int_text;
            } else {
                const joined = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ int_text, frac_text });
                owned_body = joined;
                body = joined;
            }
        }
    }

    // ``-0.00`` is ``0.00`` in Pine; keep the sign only for non-zero values.
    var keep_negative = negative;
    if (negative) {
        const numeric = std.fmt.parseFloat(f64, body) catch 0.0;
        if (numeric == 0.0) keep_negative = false;
    }

    var grouped: []const u8 = body;
    var owned_grouped: ?[]u8 = null;
    defer if (owned_grouped) |g| alloc.free(g);
    if (grouping) {
        const d = std.mem.indexOfScalar(u8, body, '.');
        const int_text = if (d) |pos| body[0..pos] else body;
        const frac = if (d) |pos| body[pos..] else "";
        const g = try groupThousands(alloc, int_text);
        owned_grouped = g;
        if (frac.len == 0) {
            grouped = g;
        } else {
            const joined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ g, frac });
            // ``owned_grouped`` still owns the integer part; the joined string
            // is the final body and is freed below.
            alloc.free(g);
            owned_grouped = joined;
            grouped = joined;
        }
    }

    return try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{
        if (keep_negative) "-" else "", grouped, suffix,
    });
}

/// `f"{int(int_text):,}"` without parsing (PYNE ints are arbitrary precision).
fn groupThousands(alloc: std.mem.Allocator, int_text_in: []const u8) EvalError![]u8 {
    var int_text = int_text_in;
    var i: usize = 0;
    while (i + 1 < int_text.len and int_text[i] == '0') i += 1;
    int_text = int_text[i..];
    if (int_text.len == 0) int_text = "0";
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    const n = int_text.len;
    for (int_text, 0..) |c, idx| {
        if (idx > 0 and (n - idx) % 3 == 0) try out.append(alloc, ',');
        try out.append(alloc, c);
    }
    return out.toOwnedSlice(alloc);
}

/// Python `format(value, spec)` subset used when a `str.tostring` format is
/// not a Pine number pattern. Supports `""`, `d`/`x`/`X`/`o`/`b` for ints and
/// `.Nf` / `.Ne` / `.Ng` / `f` / `e` / `g` / `%` for floats. Returns `null`
/// when the spec is outside the subset; the caller falls back to `str(value)`.
fn pythonFormatValue(alloc: std.mem.Allocator, v: Value, spec_in: []const u8) EvalError!?[]const u8 {
    const spec = std.mem.trim(u8, spec_in, " \t\n\r\x0b\x0c");
    if (spec.len == 0) return try pythonStr(alloc, v, "NaN");
    switch (v) {
        .int, .bool => {
            const i: i64 = if (v == .int) v.int else if (v.bool) 1 else 0;
            if (std.mem.eql(u8, spec, "d")) return try std.fmt.allocPrint(alloc, "{d}", .{i});
            if (std.mem.eql(u8, spec, "x")) return try std.fmt.allocPrint(alloc, "{x}", .{i});
            if (std.mem.eql(u8, spec, "X")) return try std.fmt.allocPrint(alloc, "{X}", .{i});
            if (std.mem.eql(u8, spec, "o")) return try std.fmt.allocPrint(alloc, "{o}", .{i});
            if (std.mem.eql(u8, spec, "b")) return try std.fmt.allocPrint(alloc, "{b}", .{i});
            return null;
        },
        .float => |f| {
            var kind: u8 = 0;
            var precision: usize = 6;
            var percent = false;
            var s = spec;
            if (s.len > 0 and s[s.len - 1] == '%') {
                percent = true;
                s = s[0 .. s.len - 1];
            }
            if (s.len > 0 and s[0] == '.') {
                var j: usize = 1;
                var p: usize = 0;
                while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {
                    p = p * 10 + (s[j] - '0');
                }
                precision = p;
                s = s[j..];
            }
            if (s.len == 0 and percent) {
                kind = 'f';
            } else if (s.len == 1) {
                kind = s[0];
            } else {
                return null;
            }
            var x = f;
            if (percent) x *= 100.0;
            const body: []const u8 = switch (kind) {
                'f', 'F' => try formatFixed(alloc, x, precision),
                'e' => try formatSci(alloc, x, precision, false),
                'E' => try formatSci(alloc, x, precision, true),
                'g', 'G' => try formatG(alloc, x, precision),
                else => return null,
            };
            if (!percent) return body;
            defer alloc.free(body);
            return try std.fmt.allocPrint(alloc, "{s}%", .{body});
        },
        else => return null,
    }
}

// ---------------------------------------------------------------------------
// str.*
// ---------------------------------------------------------------------------

fn strLength(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const v = call.positional[0];
    if (v.isStrictNa()) return .na;
    const s = try pythonStrOrEmpty(ctx.runAlloc(), v);
    return .{ .int = @intCast(cpCount(s)) };
}

fn strUpper(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const v = call.positional[0];
    if (v.isStrictNa()) return .na;
    const s = try pythonStrOrEmpty(ctx.runAlloc(), v);
    return .{ .string = try unicode_case.upper(ctx.runAlloc(), s) };
}

fn strLower(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const v = call.positional[0];
    if (v.isStrictNa()) return .na;
    const s = try pythonStrOrEmpty(ctx.runAlloc(), v);
    return .{ .string = try unicode_case.lower(ctx.runAlloc(), s) };
}

fn strPredicate(ctx: *Context, call: *const CallSite, comptime op: enum { contains, starts, ends }) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const a = call.positional[0];
    const b = call.positional[1];
    if (a.isStrictNa() or b.isStrictNa()) return .na;
    const hay = try pythonStrOrEmpty(ctx.runAlloc(), a);
    const needle = try pythonStrOrEmpty(ctx.runAlloc(), b);
    return .{ .bool = switch (op) {
        .contains => std.mem.indexOf(u8, hay, needle) != null,
        .starts => std.mem.startsWith(u8, hay, needle),
        .ends => std.mem.endsWith(u8, hay, needle),
    } };
}

fn strContains(ctx: *Context, call: *const CallSite) EvalError!Value {
    return strPredicate(ctx, call, .contains);
}

fn strStartswith(ctx: *Context, call: *const CallSite) EvalError!Value {
    return strPredicate(ctx, call, .starts);
}

fn strEndswith(ctx: *Context, call: *const CallSite) EvalError!Value {
    return strPredicate(ctx, call, .ends);
}

fn strSubstring(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 3)) return .na;
    const raw = call.positional[0];
    if (raw.isStrictNa()) return .na;
    const s = try pythonStrOrEmpty(ctx.runAlloc(), raw);
    if (call.positional[1].isStrictNa()) return .na;
    const start = try expectIntArg(ctx, call, call.positional[1]) orelse return .na;
    var end: ?i64 = null;
    if (call.positional.len == 3) {
        if (call.positional[2].isStrictNa()) return .na;
        end = try expectIntArg(ctx, call, call.positional[2]) orelse return .na;
    }
    return .{ .string = pySlice(s, start, end) };
}

fn strRepeat(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const raw = call.positional[0];
    const count_v = call.positional[1];
    if (raw.isStrictNa() or count_v.isStrictNa()) return .na;
    const s = try pythonStrOrEmpty(ctx.runAlloc(), raw);
    const n = try expectIntArg(ctx, call, count_v) orelse return .na;
    if (n <= 0 or s.len == 0) return .{ .string = "" };
    const count: usize = @intCast(n);
    const total = std.math.mul(usize, s.len, count) catch
        return fail(ctx, call, "str.repeat result is too large", .{});
    const buf = try ctx.runAlloc().alloc(u8, total);
    var off: usize = 0;
    while (off < total) : (off += s.len) @memcpy(buf[off .. off + s.len], s);
    return .{ .string = buf };
}

/// PYNE `_replace_nth`: negative occurrence → unchanged; empty target inserts
/// at the occurrence-th code-point boundary; missing occurrence → unchanged.
fn replaceNth(alloc: std.mem.Allocator, source: []const u8, target: []const u8, replacement: []const u8, occurrence: i64) EvalError![]const u8 {
    if (occurrence < 0) return alloc.dupe(u8, source);
    if (target.len == 0) {
        const n = cpCount(source);
        if (occurrence > @as(i64, @intCast(n))) return alloc.dupe(u8, source);
        const idx = cpByteIndex(source, @intCast(occurrence));
        return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ source[0..idx], replacement, source[idx..] });
    }
    var count: i64 = 0;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, source, start, target)) |idx| {
        if (count == occurrence) {
            return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ source[0..idx], replacement, source[idx + target.len ..] });
        }
        count += 1;
        start = idx + target.len;
    }
    return alloc.dupe(u8, source);
}

/// Python `str.replace(old, new)` including the empty-target boundary rule.
fn pyReplaceAll(alloc: std.mem.Allocator, source: []const u8, old: []const u8, new: []const u8) EvalError![]const u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    if (old.len == 0) {
        try out.appendSlice(alloc, new);
        var i: usize = 0;
        while (i < source.len) {
            const len: usize = std.unicode.utf8ByteSequenceLength(source[i]) catch 1;
            const take = @min(len, source.len - i);
            try out.appendSlice(alloc, source[i .. i + take]);
            try out.appendSlice(alloc, new);
            i += take;
        }
        return out.toOwnedSlice(alloc);
    }
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, source, start, old)) |idx| {
        try out.appendSlice(alloc, source[start..idx]);
        try out.appendSlice(alloc, new);
        start = idx + old.len;
    }
    try out.appendSlice(alloc, source[start..]);
    return out.toOwnedSlice(alloc);
}

fn strReplace(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 4)) return .na;
    const args = call.positional;
    if (args[0].isStrictNa() and args[1].isStrictNa() and args[2].isStrictNa()) return .na;
    const alloc = ctx.runAlloc();
    const source = try pythonStrOrEmpty(alloc, args[0]);
    const target = try pythonStrOrEmpty(alloc, args[1]);
    const replacement = try pythonStrOrEmpty(alloc, args[2]);
    var occurrence: i64 = 0;
    if (args.len == 4 and !args[3].isStrictNa()) {
        occurrence = try expectIntArg(ctx, call, args[3]) orelse return .na;
    }
    return .{ .string = try replaceNth(alloc, source, target, replacement, occurrence) };
}

fn strReplaceAll(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const args = call.positional;
    if (args[0].isStrictNa() and args[1].isStrictNa() and args[2].isStrictNa()) return .na;
    const alloc = ctx.runAlloc();
    const source = try pythonStrOrEmpty(alloc, args[0]);
    const target = try pythonStrOrEmpty(alloc, args[1]);
    const replacement = try pythonStrOrEmpty(alloc, args[2]);
    return .{ .string = try pyReplaceAll(alloc, source, target, replacement) };
}

fn appendSplitValue(ctx: *Context, out: *std.ArrayListUnmanaged(Value), s: []const u8) EvalError!void {
    try out.append(ctx.barAlloc(), .{ .string = try ctx.runAlloc().dupe(u8, s) });
}

fn strSplit(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 2)) return .na;
    const raw = call.positional[0];
    const source = if (raw.isStrictNa()) "" else try pythonStrOrEmpty(ctx.runAlloc(), raw);
    var items = std.ArrayListUnmanaged(Value).empty;
    if (call.positional.len == 1 or call.positional[1].isStrictNa()) {
        var i: usize = 0;
        var start: ?usize = null;
        while (i < source.len) {
            const len: usize = std.unicode.utf8ByteSequenceLength(source[i]) catch 1;
            const take = @min(len, source.len - i);
            const cp = std.unicode.utf8Decode(source[i .. i + take]) catch 0xFFFF;
            if (isPyWhitespace(cp)) {
                if (start) |st| {
                    try appendSplitValue(ctx, &items, source[st..i]);
                    start = null;
                }
            } else if (start == null) {
                start = i;
            }
            i += take;
        }
        if (start) |st| try appendSplitValue(ctx, &items, source[st..]);
    } else {
        const sep = try pythonStrOrEmpty(ctx.runAlloc(), call.positional[1]);
        if (sep.len == 0) {
            var i: usize = 0;
            while (i < source.len) {
                const len: usize = std.unicode.utf8ByteSequenceLength(source[i]) catch 1;
                const take = @min(len, source.len - i);
                try appendSplitValue(ctx, &items, source[i .. i + take]);
                i += take;
            }
        } else {
            var start: usize = 0;
            while (std.mem.indexOfPos(u8, source, start, sep)) |idx| {
                try appendSplitValue(ctx, &items, source[start..idx]);
                start = idx + sep.len;
            }
            try appendSplitValue(ctx, &items, source[start..]);
        }
    }
    const tuple = try ctx.barAlloc().alloc(Value, items.items.len);
    @memcpy(tuple, items.items);
    return .{ .tuple = tuple };
}

fn strTrim(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const v = call.positional[0];
    if (v.isStrictNa()) return .na;
    const s = try pythonStrOrEmpty(ctx.runAlloc(), v);
    return .{ .string = pyTrim(s) };
}

fn strTonumber(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const v = call.positional[0];
    switch (v) {
        .na => return .na,
        .bool => |b| return .{ .float = if (b) 1.0 else 0.0 },
        .int => |i| return .{ .float = @floatFromInt(i) },
        .float => |f| return if (std.math.isNan(f)) .na else .{ .float = f },
        else => {},
    }
    const s = try pythonStrOrEmpty(ctx.runAlloc(), v);
    const trimmed = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
    if (trimmed.len == 0) return .na;
    const f = parsePythonFloat(trimmed) orelse return .na;
    return .{ .float = f };
}

fn strPos(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const a = call.positional[0];
    const b = call.positional[1];
    if (a.isStrictNa() or b.isStrictNa()) return .na;
    const hay = try pythonStrOrEmpty(ctx.runAlloc(), a);
    const needle = try pythonStrOrEmpty(ctx.runAlloc(), b);
    const idx = std.mem.indexOf(u8, hay, needle) orelse return .{ .int = -1 };
    return .{ .int = @intCast(cpCount(hay[0..idx])) };
}

fn hasRegexMeta(s: []const u8) bool {
    for (s) |c| {
        switch (c) {
            '.', '^', '$', '*', '+', '?', '{', '}', '[', ']', '\\', '|', '(', ')' => return true,
            else => {},
        }
    }
    return false;
}

fn strMatch(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const a = call.positional[0];
    const b = call.positional[1];
    if (a.isStrictNa() or b.isStrictNa()) return .na;
    const source = try pythonStrOrEmpty(ctx.runAlloc(), a);
    const pattern = try pythonStrOrEmpty(ctx.runAlloc(), b);
    if (hasRegexMeta(pattern)) {
        // Documented divergence: no regex engine is vendored. A regex pattern
        // is a diagnostic, never a silent literal match.
        return fail(ctx, call, "str.match is literal-only; regex metacharacters are unsupported", .{});
    }
    if (std.mem.indexOf(u8, source, pattern) == null) return .na;
    return .{ .string = pattern };
}

fn strJoin(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const sequence = call.positional[0];
    if (sequence.isStrictNa()) return .na;
    const items = switch (sequence) {
        .tuple => |t| t,
        .array => |a| a.itemsSlice(),
        else => return fail(ctx, call, "str.join first argument must be an array", .{}),
    };
    const alloc = ctx.runAlloc();
    const sep = if (call.positional[1].isStrictNa())
        ""
    else
        try pythonStrOrEmpty(alloc, call.positional[1]);
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    for (items, 0..) |item, i| {
        if (i != 0) try out.appendSlice(alloc, sep);
        if (item.isStrictNa()) continue;
        const text = try pythonStr(alloc, item, "None");
        defer alloc.free(text);
        try out.appendSlice(alloc, text);
    }
    return .{ .string = try out.toOwnedSlice(alloc) };
}

fn strTostring(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = call.positional;
    if (args.len == 0) return fail(ctx, call, "str.tostring takes one or two arguments", .{});
    const v = args[0];
    if (v.isStrictNa()) return .{ .string = "NaN" };
    const alloc = ctx.runAlloc();
    if (args.len >= 2 and !args[1].isStrictNa()) {
        const fmt = try pythonStrOrEmpty(alloc, args[1]);
        switch (v) {
            .int, .float => {
                const f: f64 = if (v == .int) @floatFromInt(v.int) else v.float;
                if (try formatPineNumber(alloc, f, fmt)) |s| return .{ .string = s };
                if (try pythonFormatValue(alloc, v, fmt)) |s| return .{ .string = s };
            },
            else => {
                if (try pythonFormatValue(alloc, v, fmt)) |s| return .{ .string = s };
            },
        }
    }
    return .{ .string = try pythonStr(alloc, v, "NaN") };
}

fn strFormat(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = call.positional;
    if (args.len == 0) return fail(ctx, call, "str.format takes a format string and args", .{});
    if (args[0].isStrictNa()) return .{ .string = "NaN" };
    if (args[0] != .string) {
        return fail(ctx, call, "str.format takes a format string and args", .{});
    }
    return .{ .string = try formatMessage(ctx.runAlloc(), args[0].string, args[1..]) };
}

fn formatMessage(alloc: std.mem.Allocator, fmt: []const u8, args: []const Value) EvalError![]const u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '{') {
            try out.append(alloc, fmt[i]);
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < fmt.len and fmt[j] != '}' and fmt[j] != '{') j += 1;
        if (j < fmt.len and fmt[j] == '}' and j > i + 1) {
            try appendFormatReplacement(&out, alloc, fmt[i + 1 .. j], args);
            i = j + 1;
            continue;
        }
        try out.append(alloc, '{');
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn appendFormatReplacement(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, body: []const u8, args: []const Value) EvalError!void {
    var parts = std.mem.splitScalar(u8, body, ',');
    const first = std.mem.trim(u8, parts.next() orelse "", " \t\n\r\x0b\x0c");
    const index = std.fmt.parseInt(usize, first, 10) catch {
        try out.append(alloc, '{');
        try out.appendSlice(alloc, body);
        try out.append(alloc, '}');
        return;
    };
    if (index >= args.len) return;
    const arg = args[index];
    if (arg.isStrictNa()) {
        try out.appendSlice(alloc, "NaN");
        return;
    }
    const kind_raw = std.mem.trim(u8, parts.next() orelse "", " \t\n\r\x0b\x0c");
    const pattern = std.mem.trim(u8, parts.next() orelse "", " \t\n\r\x0b\x0c");
    if (kind_raw.len == 0 or std.ascii.eqlIgnoreCase(kind_raw, "string")) {
        const text = try pythonStr(alloc, arg, "NaN");
        defer alloc.free(text);
        try out.appendSlice(alloc, text);
        return;
    }
    if (std.ascii.eqlIgnoreCase(kind_raw, "number")) {
        const num = asNumLoose(arg) orelse {
            const text = try pythonStr(alloc, arg, "NaN");
            defer alloc.free(text);
            try out.appendSlice(alloc, text);
            return;
        };
        if (pattern.len > 0) {
            if (std.mem.indexOfScalar(u8, pattern, '.')) |dot| {
                const decimals = pattern.len - dot - 1;
                const text = try formatFixed(alloc, num, decimals);
                defer alloc.free(text);
                try out.appendSlice(alloc, text);
                return;
            }
            if (std.math.isFinite(num)) {
                const two63: f64 = 9223372036854775808.0;
                if (num < two63 and num > -two63) {
                    const text = try std.fmt.allocPrint(alloc, "{d}", .{@as(i64, @intFromFloat(@trunc(num)))});
                    defer alloc.free(text);
                    try out.appendSlice(alloc, text);
                    return;
                }
            }
        }
        const text = try formatG(alloc, num, 6);
        defer alloc.free(text);
        try out.appendSlice(alloc, text);
        return;
    }
    if (std.ascii.eqlIgnoreCase(kind_raw, "integer")) {
        const num = asNumLoose(arg);
        if (num) |f| {
            if (std.math.isFinite(f)) {
                const text = try std.fmt.allocPrint(alloc, "{d}", .{@as(i64, @intFromFloat(@trunc(f)))});
                defer alloc.free(text);
                try out.appendSlice(alloc, text);
                return;
            }
        }
    }
    const text = try pythonStr(alloc, arg, "NaN");
    defer alloc.free(text);
    try out.appendSlice(alloc, text);
}

// ---------------------------------------------------------------------------
// str.format_time
// ---------------------------------------------------------------------------

const Civil = struct { year: i64, month: u8, day: u8 };

fn civilFromDays(days_in: i64) Civil {
    const z = days_in + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const month_i = mp + (if (mp < 10) @as(i64, 3) else -9);
    if (month_i <= 2) year += 1;
    return .{ .year = year, .month = @intCast(month_i), .day = day };
}

const month_full = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};
const month_abbr = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

fn tzOffsetSeconds(tz_in: ?[]const u8) i64 {
    const tz = tz_in orelse return 0;
    const z = std.mem.trim(u8, tz, " \t\n\r\x0b\x0c");
    if (z.len == 0) return 0;
    if (std.mem.eql(u8, z, "syminfo.timezone") or std.mem.eql(u8, z, "UTC") or
        std.mem.eql(u8, z, "utc") or std.mem.eql(u8, z, "Etc/UTC") or std.mem.eql(u8, z, "GMT"))
    {
        return 0;
    }
    const has_gmt = containsIgnoreCase(z, "GMT");
    const has_utc = std.ascii.startsWithIgnoreCase(z, "UTC+") or std.ascii.startsWithIgnoreCase(z, "UTC-");
    if (!has_gmt and !has_utc) return 0;
    // PYNE strips GMT/UTC and runs int() on what remains: "+2" / "-5" / "2".
    // A prefix other than GMT/UTC (e.g. "Etc/GMT+5") makes that int() fail and
    // falls back to UTC, so only a GMT/UTC-only prefix is accepted.
    for (z, 0..) |c, i| {
        if (c == '+' or c == '-') {
            if (!prefixIsTzTokens(z[0..i])) return 0;
            return (std.fmt.parseInt(i64, z[i..], 10) catch 0) * 3600;
        }
    }
    return 0;
}

fn prefixIsTzTokens(prefix: []const u8) bool {
    var i: usize = 0;
    while (i < prefix.len) {
        if (i + 3 <= prefix.len and std.ascii.eqlIgnoreCase(prefix[i .. i + 3], "GMT")) {
            i += 3;
        } else if (i + 3 <= prefix.len and std.ascii.eqlIgnoreCase(prefix[i .. i + 3], "UTC")) {
            i += 3;
        } else if (prefix[i] == ' ' or prefix[i] == '\t') {
            i += 1;
        } else {
            return false;
        }
    }
    return true;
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

fn strFormatTime(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 3)) return .na;
    const raw = call.positional[0];
    if (raw.isStrictNa()) return .{ .string = "NaN" };
    var timestamp: i64 = switch (raw) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| blk: {
            if (std.math.isNan(f)) return .{ .string = "NaN" };
            if (!std.math.isFinite(f)) return fail(ctx, call, "str.format_time timestamp is not finite", .{});
            break :blk pyIntTrunc(.{ .float = f }) orelse
                return fail(ctx, call, "str.format_time timestamp is out of range", .{});
        },
        else => return .{ .string = "NaN" },
    };
    if (timestamp > 0 and timestamp < 10_000_000_000) timestamp *= 1000;

    var format_str: []const u8 = "yyyy-MM-dd'T'HH:mm:ssZ";
    if (call.positional.len >= 2 and !call.positional[1].isStrictNa()) {
        if (call.positional[1] != .string) {
            return fail(ctx, call, "str.format_time expects a format string", .{});
        }
        format_str = call.positional[1].string;
    }
    var tz_str: ?[]const u8 = null;
    if (call.positional.len >= 3 and !call.positional[2].isStrictNa()) {
        switch (call.positional[2]) {
            .string => |s| tz_str = s,
            .tuple => |items| {
                if (items.len > 0 and items[items.len - 1] == .string) tz_str = items[items.len - 1].string;
            },
            else => {},
        }
    }

    const alloc = ctx.runAlloc();
    const offset = tzOffsetSeconds(tz_str);
    const total_seconds = @divFloor(timestamp, 1000) + offset;
    const days = @divFloor(total_seconds, 86400);
    const sod = total_seconds - days * 86400;
    const civil = civilFromDays(days);
    // CPython's datetime range is year 1..9999; outside it PYNE raises.
    if (civil.year < 1 or civil.year > 9999) {
        return fail(ctx, call, "str.format_time timestamp is outside the supported range", .{});
    }
    const hour: u8 = @intCast(@divFloor(sod, 3600));
    const minute: u8 = @intCast(@divFloor(@mod(sod, 3600), 60));
    const second: u8 = @intCast(@mod(sod, 60));

    var formatted: []const u8 = try alloc.dupe(u8, format_str);
    const replacements = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "yyyy", .value = try std.fmt.allocPrint(alloc, "{d}", .{civil.year}) },
        .{ .key = "MMMM", .value = month_full[civil.month - 1] },
        .{ .key = "MMM", .value = month_abbr[civil.month - 1] },
        .{ .key = "zzz", .value = if (offset == 0) "UTC" else try formatTzName(alloc, offset) },
        .{ .key = "yy", .value = try formatYear2(alloc, civil.year) },
        .{ .key = "MM", .value = try std.fmt.allocPrint(alloc, "{d:0>2}", .{civil.month}) },
        .{ .key = "dd", .value = try std.fmt.allocPrint(alloc, "{d:0>2}", .{civil.day}) },
        .{ .key = "HH", .value = try std.fmt.allocPrint(alloc, "{d:0>2}", .{hour}) },
        .{ .key = "hh", .value = try std.fmt.allocPrint(alloc, "{d:0>2}", .{hour12(hour)}) },
        .{ .key = "mm", .value = try std.fmt.allocPrint(alloc, "{d:0>2}", .{minute}) },
        .{ .key = "ss", .value = try std.fmt.allocPrint(alloc, "{d:0>2}", .{second}) },
        .{ .key = "M", .value = try std.fmt.allocPrint(alloc, "{d}", .{civil.month}) },
        .{ .key = "d", .value = try std.fmt.allocPrint(alloc, "{d}", .{civil.day}) },
        .{ .key = "H", .value = try std.fmt.allocPrint(alloc, "{d}", .{hour}) },
        .{ .key = "h", .value = try std.fmt.allocPrint(alloc, "{d}", .{hour12(hour)}) },
        .{ .key = "m", .value = try std.fmt.allocPrint(alloc, "{d}", .{minute}) },
        .{ .key = "s", .value = try std.fmt.allocPrint(alloc, "{d}", .{second}) },
        .{ .key = "a", .value = if (hour < 12) "AM" else "PM" },
        .{ .key = "z", .value = try formatTzOffset(alloc, offset) },
    };
    for (replacements) |replacement| {
        const next = try pyReplaceAll(alloc, formatted, replacement.key, replacement.value);
        alloc.free(@constCast(formatted));
        formatted = next;
    }
    const stripped = try pyReplaceAll(alloc, formatted, "'", "");
    alloc.free(@constCast(formatted));
    return .{ .string = stripped };
}

fn hour12(hour: u8) u8 {
    return @intCast(@mod(@as(i32, hour) - 1 + 12, 12) + 1);
}

fn formatYear2(alloc: std.mem.Allocator, year: i64) EvalError![]const u8 {
    const full = try std.fmt.allocPrint(alloc, "{d}", .{year});
    defer alloc.free(full);
    if (full.len <= 2) return alloc.dupe(u8, full);
    return alloc.dupe(u8, full[full.len - 2 ..]);
}

fn formatTzName(alloc: std.mem.Allocator, offset: i64) EvalError![]const u8 {
    const sign: u8 = if (offset < 0) '-' else '+';
    const abs_off: u64 = @intCast(if (offset < 0) -offset else offset);
    return std.fmt.allocPrint(alloc, "UTC{c}{d:0>2}:{d:0>2}", .{ sign, abs_off / 3600, (abs_off % 3600) / 60 });
}

fn formatTzOffset(alloc: std.mem.Allocator, offset: i64) EvalError![]const u8 {
    const sign: u8 = if (offset < 0) '-' else '+';
    const abs_off: u64 = @intCast(if (offset < 0) -offset else offset);
    return std.fmt.allocPrint(alloc, "{c}{d:0>2}{d:0>2}", .{ sign, abs_off / 3600, (abs_off % 3600) / 60 });
}

// ---------------------------------------------------------------------------
// color.*
// ---------------------------------------------------------------------------

const Rgba = struct { r: u8, g: u8, b: u8, a: u8 };

fn clamp255(x: i64) u8 {
    if (x < 0) return 0;
    if (x > 255) return 255;
    return @intCast(x);
}

fn rgbaFromInt(x: i64) Rgba {
    const u: u64 = @bitCast(x);
    return .{
        .r = @intCast((u >> 24) & 0xFF),
        .g = @intCast((u >> 16) & 0xFF),
        .b = @intCast((u >> 8) & 0xFF),
        .a = @intCast(u & 0xFF),
    };
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn parseHexByte(s: []const u8) ?u8 {
    if (s.len != 2) return null;
    const hi = hexVal(s[0]) orelse return null;
    const lo = hexVal(s[1]) orelse return null;
    return (hi << 4) | lo;
}

fn parseColorString(raw_in: []const u8) ?Rgba {
    const raw = std.mem.trim(u8, raw_in, " \t\n\r\x0b\x0c");
    if (raw.len == 0) return null;

    // rgb(r,g,b) / rgba(r,g,b,a)
    if (raw.len >= 4) {
        const is_rgb = std.ascii.startsWithIgnoreCase(raw, "rgb(");
        const is_rgba = std.ascii.startsWithIgnoreCase(raw, "rgba(");
        if ((is_rgb or is_rgba) and raw[raw.len - 1] == ')') {
            const inner = raw[if (is_rgba) 5 else 4 .. raw.len - 1];
            var parts: [4]f64 = undefined;
            var count: usize = 0;
            var it = std.mem.splitScalar(u8, inner, ',');
            while (it.next()) |part| {
                if (count == 4) return null;
                const f = parsePythonFloat(part) orelse return null;
                parts[count] = f;
                count += 1;
            }
            if (count != 3 and count != 4) return null;
            const r = pyRoundF64(parts[0]);
            const g = pyRoundF64(parts[1]);
            const b = pyRoundF64(parts[2]);
            var a: i64 = 255;
            if (count == 4) {
                const alpha_raw = parts[3];
                a = if (alpha_raw >= 0.0 and alpha_raw <= 1.0)
                    pyRoundF64(alpha_raw * 255.0)
                else
                    pyRoundF64(alpha_raw);
            }
            return .{ .r = clamp255(r), .g = clamp255(g), .b = clamp255(b), .a = clamp255(a) };
        }
    }

    // Named color ("red" / "color.red", case-insensitive).
    var name_key = raw;
    if (name_key.len >= 6 and std.ascii.startsWithIgnoreCase(name_key, "color.")) name_key = name_key[6..];
    for (constants.named_colors) |entry| {
        if (std.ascii.eqlIgnoreCase(name_key, entry.name)) {
            return parseHexString(entry.hex);
        }
    }

    // Hex (optional leading '#').
    var hex = raw;
    while (hex.len > 0 and hex[0] == '#') hex = hex[1..];
    return parseHexString(hex);
}

fn parseHexString(s: []const u8) ?Rgba {
    if (s.len == 6) {
        return .{
            .r = parseHexByte(s[0..2]) orelse return null,
            .g = parseHexByte(s[2..4]) orelse return null,
            .b = parseHexByte(s[4..6]) orelse return null,
            .a = 255,
        };
    }
    if (s.len == 8) {
        return .{
            .r = parseHexByte(s[0..2]) orelse return null,
            .g = parseHexByte(s[2..4]) orelse return null,
            .b = parseHexByte(s[4..6]) orelse return null,
            .a = parseHexByte(s[6..8]) orelse return null,
        };
    }
    return null;
}

/// Python `round(x)` for the small rgb()/rgba() component range.
fn pyRoundF64(x: f64) i64 {
    if (!std.math.isFinite(x)) return 0;
    const floor = @floor(x);
    const frac = x - floor;
    var r = floor;
    if (frac > 0.5 or (frac == 0.5 and @mod(floor, 2.0) != 0.0)) r += 1;
    return @intFromFloat(r);
}

fn asColor(v: Value) Rgba {
    return switch (v) {
        .color => |s| parseColorString(s) orelse .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .string => |s| parseColorString(s) orelse .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .na => .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .bool => .{ .r = 0, .g = 0, .b = 0, .a = 255 },
        .int => |i| rgbaFromInt(i),
        else => .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    };
}

fn colorHex(alloc: std.mem.Allocator, c: Rgba) EvalError![]const u8 {
    const digits = "0123456789ABCDEF";
    var buf: [9]u8 = undefined;
    buf[0] = '#';
    buf[1] = digits[c.r >> 4];
    buf[2] = digits[c.r & 0xF];
    buf[3] = digits[c.g >> 4];
    buf[4] = digits[c.g & 0xF];
    buf[5] = digits[c.b >> 4];
    buf[6] = digits[c.b & 0xF];
    buf[7] = digits[c.a >> 4];
    buf[8] = digits[c.a & 0xF];
    return alloc.dupe(u8, &buf);
}

fn param(call: *const CallSite, index: usize, name: []const u8) ?Value {
    if (index < call.positional.len) return call.positional[index];
    for (call.named) |n| {
        if (std.mem.eql(u8, n.name, name)) return n.value;
    }
    return null;
}

fn colorNew(ctx: *Context, call: *const CallSite) EvalError!Value {
    var color = param(call, 0, "color") orelse Value.na;
    const transp = param(call, 1, "transp");
    if (color == .tuple) {
        const items = color.tuple;
        if (items.len == 0) return .na;
        color = items[0];
    }
    if (color.isStrictNa()) return .na;
    var c: Rgba = undefined;
    switch (color) {
        .color, .string => |s| c = parseColorString(s) orelse
            return fail(ctx, call, "invalid hex color", .{}),
        .int => |i| c = rgbaFromInt(i),
        .bool => |b| c = rgbaFromInt(if (b) 1 else 0),
        .float => |f| {
            // PYNE's `int(color)` catches TypeError/ValueError (NaN, finite
            // out-of-range) and returns `None`; infinity raises OverflowError
            // and is therefore a diagnostic under the engine policy.
            if (std.math.isNan(f)) return .na;
            if (std.math.isInf(f)) return fail(ctx, call, "invalid color value", .{});
            const i = pyIntTrunc(.{ .float = f }) orelse return .na;
            c = rgbaFromInt(i);
        },
        else => return .na,
    }
    if (transp) |tv| {
        var t = tv;
        if (t == .tuple) {
            const items = t.tuple;
            if (items.len == 0) return .{ .color = try colorHex(ctx.runAlloc(), c) };
            t = items[items.len - 1];
        }
        if (!t.isStrictNa()) {
            if (pyIntTrunc(t)) |t_int| {
                const clamped: f64 = @floatFromInt(std.math.clamp(t_int, 0, 100));
                const a_f = 255.0 * (1.0 - clamped / 100.0);
                c.a = clamp255(@intFromFloat(@trunc(a_f)));
            }
        }
    }
    return .{ .color = try colorHex(ctx.runAlloc(), c) };
}

fn colorR(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    return .{ .int = asColor(call.positional[0]).r };
}

fn colorG(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    return .{ .int = asColor(call.positional[0]).g };
}

fn colorB(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    return .{ .int = asColor(call.positional[0]).b };
}

fn colorT(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const c = asColor(call.positional[0]);
    const t = @as(i64, @intFromFloat(@trunc((1.0 - @as(f64, @floatFromInt(c.a)) / 255.0) * 100.0)));
    return .{ .int = std.math.clamp(t, 0, 100) };
}

fn colorRgb(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 5)) return .na;
    const r = pyIntTrunc(call.positional[0]) orelse
        return fail(ctx, call, "color.rgb expects numeric components", .{});
    const g = pyIntTrunc(call.positional[1]) orelse
        return fail(ctx, call, "color.rgb expects numeric components", .{});
    const b = pyIntTrunc(call.positional[2]) orelse
        return fail(ctx, call, "color.rgb expects numeric components", .{});
    var alpha: i64 = 255;
    if (call.positional.len >= 5 and !call.positional[4].isStrictNa()) {
        alpha = pyIntTrunc(call.positional[4]) orelse
            return fail(ctx, call, "color.rgb alpha must be numeric", .{});
    } else if (call.positional.len >= 4 and !call.positional[3].isStrictNa()) {
        const t = asNumLoose(call.positional[3]) orelse
            return fail(ctx, call, "color.rgb transparency must be numeric", .{});
        const clamped = clampPy01(t / 100.0) * 100.0;
        const a_f = 255.0 * (1.0 - clamped / 100.0);
        alpha = try pyRoundToInt(ctx, a_f) orelse
            return fail(ctx, call, "color.rgb transparency is out of range", .{});
    }
    return .{ .color = try colorHex(ctx.runAlloc(), .{
        .r = clamp255(r),
        .g = clamp255(g),
        .b = clamp255(b),
        .a = clamp255(alpha),
    }) };
}

/// Python `max(0.0, min(1.0, x))` including NaN's comparison behavior.
fn clampPy01(x: f64) f64 {
    const m = if (x < 1.0) x else 1.0;
    return if (m > 0.0) m else 0.0;
}

fn colorFromGradient(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    const c1 = asColor(call.positional[3]);
    const c2 = asColor(call.positional[4]);
    if (call.positional[0].isStrictNa() or call.positional[1].isStrictNa() or call.positional[2].isStrictNa()) {
        return .{ .color = try colorHex(ctx.runAlloc(), c1) };
    }
    const value = asNumLoose(call.positional[0]) orelse return .{ .color = try colorHex(ctx.runAlloc(), c1) };
    const min = asNumLoose(call.positional[1]) orelse return .{ .color = try colorHex(ctx.runAlloc(), c1) };
    const max = asNumLoose(call.positional[2]) orelse return .{ .color = try colorHex(ctx.runAlloc(), c1) };
    var ratio: f64 = if (max == min) 0.0 else (value - min) / (max - min);
    ratio = clampPy01(ratio);
    const r = truncToI64(@as(f64, @floatFromInt(c1.r)) + (@as(f64, @floatFromInt(c2.r)) - @as(f64, @floatFromInt(c1.r))) * ratio);
    const g = truncToI64(@as(f64, @floatFromInt(c1.g)) + (@as(f64, @floatFromInt(c2.g)) - @as(f64, @floatFromInt(c1.g))) * ratio);
    const b = truncToI64(@as(f64, @floatFromInt(c1.b)) + (@as(f64, @floatFromInt(c2.b)) - @as(f64, @floatFromInt(c1.b))) * ratio);
    const a = truncToI64(@as(f64, @floatFromInt(c1.a)) + (@as(f64, @floatFromInt(c2.a)) - @as(f64, @floatFromInt(c1.a))) * ratio);
    return .{ .color = try colorHex(ctx.runAlloc(), .{
        .r = clamp255(r),
        .g = clamp255(g),
        .b = clamp255(b),
        .a = clamp255(a),
    }) };
}

fn truncToI64(x: f64) i64 {
    if (std.math.isNan(x)) return 0;
    const t = @trunc(x);
    const two63: f64 = 9223372036854775808.0;
    if (t >= two63) return std.math.maxInt(i64);
    if (t <= -two63) return std.math.minInt(i64);
    return @intFromFloat(t);
}

fn colorConstant(comptime hex: []const u8) BuiltinFn {
    return struct {
        fn call(ctx: *Context, site: *const CallSite) EvalError!Value {
            _ = ctx;
            _ = site;
            return .{ .color = hex };
        }
    }.call;
}

// ---------------------------------------------------------------------------
// input.*
// ---------------------------------------------------------------------------

fn inputBare(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    return param(call, 0, "defval") orelse .na;
}

fn inputBool(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    const defval = param(call, 0, "defval") orelse Value{ .bool = false };
    return .{ .bool = defval.pythonTruthy() };
}

fn inputIntLike(ctx: *Context, call: *const CallSite, default: Value, what: []const u8) EvalError!Value {
    const defval = param(call, 0, "defval") orelse default;
    if (defval == .float) {
        const f = defval.float;
        if (std.math.isNan(f)) return fail(ctx, call, "{s} default is na", .{what});
        if (!std.math.isFinite(f)) return fail(ctx, call, "{s} default is not finite", .{what});
        if (f == @trunc(f)) {
            const i = pyIntTrunc(defval) orelse
                return fail(ctx, call, "{s} default is out of range", .{what});
            return .{ .int = i };
        }
    }
    return defval;
}

fn inputInt(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputIntLike(ctx, call, .{ .int = 0 }, "input.int");
}

fn inputTime(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputIntLike(ctx, call, .{ .int = 0 }, "input.time");
}

fn inputFloatLike(ctx: *Context, call: *const CallSite, default: Value, what: []const u8) EvalError!Value {
    const defval = param(call, 0, "defval") orelse default;
    return switch (defval) {
        .int => |i| .{ .float = @floatFromInt(i) },
        .float => |f| .{ .float = f },
        .bool => |b| .{ .float = if (b) 1.0 else 0.0 },
        .string => |s| {
            const f = parsePythonFloat(s) orelse
                return fail(ctx, call, "{s} default is not numeric", .{what});
            return .{ .float = f };
        },
        else => fail(ctx, call, "{s} default is not numeric", .{what}),
    };
}

fn inputFloat(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputFloatLike(ctx, call, .{ .float = 0.0 }, "input.float");
}

fn inputPrice(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputFloatLike(ctx, call, .{ .float = 0.0 }, "input.price");
}

fn inputStringLike(ctx: *Context, call: *const CallSite, default: []const u8) EvalError!Value {
    const defval = param(call, 0, "defval") orelse Value{ .string = default };
    return .{ .string = try pythonStr(ctx.runAlloc(), defval, "None") };
}

fn inputString(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputStringLike(ctx, call, "");
}

fn inputSymbol(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputStringLike(ctx, call, "");
}

fn inputSession(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputStringLike(ctx, call, "");
}

fn inputTimeframe(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputStringLike(ctx, call, "");
}

fn inputTextArea(ctx: *Context, call: *const CallSite) EvalError!Value {
    return inputStringLike(ctx, call, "");
}

fn inputColor(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    return param(call, 0, "defval") orelse Value{ .string = "#000000" };
}

/// PYNE `_handle_input_enum`: return the selected enum member (`defval`).
/// `options` is UI metadata inferred from the defval's enum type; the engine
/// records no input declarations (same as every other `input.*` handler), so
/// there is no metadata consumer here. The member value itself is a plain
/// `Value` produced by the enum declaration / `Enum.member` lookup, so an
/// explicit-valued member returns its value and a symbolic member returns
/// `"Enum.member"`. Overrides are a host feature this engine does not model,
/// matching the other `input.*` handlers.
fn inputEnum(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    return param(call, 0, "defval") orelse Value{ .string = "" };
}

fn sourceSample(ctx: *Context, name: []const u8) ?Value {
    const bar = ctx.bar;
    if (std.mem.eql(u8, name, "open")) return .{ .float = bar.open };
    if (std.mem.eql(u8, name, "high")) return .{ .float = bar.high };
    if (std.mem.eql(u8, name, "low")) return .{ .float = bar.low };
    if (std.mem.eql(u8, name, "close")) return .{ .float = bar.close };
    if (std.mem.eql(u8, name, "volume")) return .{ .float = bar.volume };
    if (std.mem.eql(u8, name, "hl2")) return .{ .float = (bar.high + bar.low) / 2.0 };
    if (std.mem.eql(u8, name, "hlc3")) return .{ .float = (bar.high + bar.low + bar.close) / 3.0 };
    if (std.mem.eql(u8, name, "ohlc4")) return .{ .float = (bar.open + bar.high + bar.low + bar.close) / 4.0 };
    if (std.mem.eql(u8, name, "tr")) {
        const base = bar.high - bar.low;
        const prev = ctx.host_series.close.?.get(1);
        if (prev) |p| {
            const pc = switch (p) {
                .float => |f| f,
                .int => |i| @as(f64, @floatFromInt(i)),
                else => return .{ .float = base },
            };
            return .{ .float = @max(base, @max(@abs(bar.high - pc), @abs(bar.low - pc))) };
        }
        return .{ .float = base };
    }
    return null;
}

fn inputSource(ctx: *Context, call: *const CallSite) EvalError!Value {
    const defval = param(call, 0, "defval") orelse Value{ .string = "close" };
    if (defval == .string) {
        if (sourceSample(ctx, defval.string)) |sample| return sample;
    }
    return defval;
}

// ---------------------------------------------------------------------------
// bare na / nz, plot constants, array.from
// ---------------------------------------------------------------------------

fn naFn(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len == 0) return .na;
    if (call.positional.len == 1) return .{ .bool = call.positional[0].isNa() };
    return fail(ctx, call, "na() takes 0 or 1 arguments", .{});
}

fn nzFn(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len == 0) return fail(ctx, call, "nz() takes value and default arguments", .{});
    const value = call.positional[0];
    const default: Value = if (call.positional.len > 1) call.positional[1] else .{ .int = 0 };
    return if (value.isNa()) default else value;
}

fn stringConstant(comptime text: []const u8) BuiltinFn {
    return struct {
        fn call(ctx: *Context, site: *const CallSite) EvalError!Value {
            _ = ctx;
            _ = site;
            return .{ .string = text };
        }
    }.call;
}

const plotLinestyleDashed = stringConstant("linestyle_dashed");
const plotLinestyleDotted = stringConstant("linestyle_dotted");
const plotLinestyleSolid = stringConstant("linestyle_solid");

// E9c2 — `plot.style_*` dispatch-map constants. PYNE registers these as plain
// strings in `PlottingFunctionsMixin._plotting_builtin_map` (tag 0), so both
// the bare value form (`plot.style_area`) and the call form return the same
// string.
const plotStyleArea = stringConstant("style_area");
const plotStyleAreabr = stringConstant("style_areabr");
const plotStyleCircles = stringConstant("style_circles");
const plotStyleColumns = stringConstant("style_columns");
const plotStyleCross = stringConstant("style_cross");
const plotStyleHistogram = stringConstant("style_histogram");
const plotStyleLine = stringConstant("style_line");
const plotStyleLinebr = stringConstant("style_linebr");
const plotStyleStepline = stringConstant("style_stepline");
const plotStyleSteplinebr = stringConstant("style_steplinebr");
const plotStyleSteplineDiamond = stringConstant("style_stepline_diamond");

// E9c2 — `syminfo.prefix` / `syminfo.ticker`. PYNE's handlers read the host
// chart tickerid for the zero-argument property form and parse an explicit
// tickerid for the one-argument form. The engine's host chart symbol lives in
// `eval.Options.chart_symbol`; `split_symbol` is a byte-for-byte port of
// `pynescript/ast/evaluator/builtins/ticker.py:split_symbol` (split on the
// first colon only, `None`/empty → `("", "")`).
const SymbolParts = struct { prefix: []const u8, ticker: []const u8 };

fn splitSymbol(text: []const u8) SymbolParts {
    const symbol = pyTrim(text);
    if (symbol.len == 0) return .{ .prefix = "", .ticker = "" };
    if (std.mem.indexOfScalar(u8, symbol, ':')) |colon| {
        return .{ .prefix = symbol[0..colon], .ticker = symbol[colon + 1 ..] };
    }
    return .{ .prefix = "", .ticker = symbol };
}

/// Explicit tickerid argument for `syminfo.prefix`/`syminfo.ticker`, matching
/// PYNE's `args[0] if args else kwargs.get("tickerid", kwargs.get("symbol"))`.
fn syminfoSymbolArg(call: *const CallSite) ?Value {
    if (call.positional.len > 0) return call.positional[0];
    if (call.hasArg(0, "tickerid")) return call.namedArg("tickerid");
    if (call.hasArg(0, "symbol")) return call.namedArg("symbol");
    return null;
}

fn syminfoParts(ctx: *Context, call: *const CallSite) EvalError!SymbolParts {
    if (syminfoSymbolArg(call)) |symbol| {
        if (symbol.isStrictNa()) return .{ .prefix = "", .ticker = "" };
        return splitSymbol(try pythonStr(ctx.runAlloc(), symbol, "None"));
    }
    return splitSymbol(ctx.options.chart_symbol);
}

fn syminfoPrefix(ctx: *Context, call: *const CallSite) EvalError!Value {
    return .{ .string = (try syminfoParts(ctx, call)).prefix };
}

fn syminfoTicker(ctx: *Context, call: *const CallSite) EvalError!Value {
    return .{ .string = (try syminfoParts(ctx, call)).ticker };
}

fn arrayFrom(ctx: *Context, call: *const CallSite) EvalError!Value {
    return array_mod.fromValues(ctx, call.positional);
}

// ---------------------------------------------------------------------------
// E2 — bare time intrinsics + scalar tail
// ---------------------------------------------------------------------------
//
// The fourteen bare names are seeded per bar by `eval.Context` from
// `time_intrinsics.values`; the zero-argument call form returns that sample.
// Calendar names also accept `(time[, timezone])`, where `time` is epoch
// seconds (values >= 1e11 are treated as milliseconds, PYNE's
// `_timestamp_to_ms` rule) and `timezone` uses the same fixed-offset helper as
// `str.format_time` (IANA names fall back to UTC; no tzdata).
//
// `time_close` implements the bare form only. PYNE's timeframe/session
// argument form is a separate bucket calculation and is deliberately not
// registered as a partial imitation: an argument call is one diagnostic and
// `na`, and `docs/port/PARITY.md` records the gap.

fn timeSeedValue(ctx: *Context, index: usize) Value {
    const s = ctx.time_series[index] orelse return .{ .int = 0 };
    if (s.len == 0) return .{ .int = 0 };
    return s.current();
}

fn timeNoArg(ctx: *Context, call: *const CallSite, index: usize) EvalError!Value {
    if (call.positional.len != 0 or call.named.len != 0) {
        return fail(ctx, call, "{s} takes no arguments", .{call.name});
    }
    return timeSeedValue(ctx, index);
}

/// Convert a Pine timestamp argument to epoch seconds. `na` (and NaN) is
/// Pine `na` with no diagnostic; a non-numeric or out-of-`datetime` value is
/// one diagnostic and `null`.
fn timeArgSeconds(ctx: *Context, call: *const CallSite, raw: Value) EvalError!?i64 {
    if (raw.isStrictNa()) return null;
    const f: f64 = switch (raw) {
        .int => |i| @floatFromInt(i),
        .float => |x| x,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        .string => |s| parsePythonFloat(s) orelse {
            try ctx.addCallDiagnostic(call, "{s} timestamp must be numeric", .{call.name});
            return null;
        },
        else => {
            try ctx.addCallDiagnostic(call, "{s} timestamp must be numeric", .{call.name});
            return null;
        },
    };
    if (std.math.isNan(f)) return null;
    if (!std.math.isFinite(f)) {
        try ctx.addCallDiagnostic(call, "{s} timestamp is not finite", .{call.name});
        return null;
    }
    // PYNE `_timestamp_to_ms`: |ts| < 1e11 is seconds, larger is milliseconds.
    const secs_f = if (@abs(f) < 1.0e11) f else f / 1000.0;
    const truncated = @trunc(secs_f);
    // CPython datetime range: 0001-01-01 .. 9999-12-31T23:59:59 UTC.
    if (truncated < -62_135_596_800.0 or truncated > 253_402_300_799.0) {
        try ctx.addCallDiagnostic(call, "{s} timestamp is outside the supported range", .{call.name});
        return null;
    }
    return @as(i64, @intFromFloat(truncated));
}

const TimeField = enum {
    year,
    month,
    weekofyear,
    dayofyear,
    dayofmonth,
    dayofweek,
    hour,
    minute,
    second,
};

fn timeCalendar(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    field: TimeField,
) EvalError!Value {
    if (call.positional.len == 0) {
        if (call.named.len != 0) {
            return fail(ctx, call, "{s} takes positional (time[, timezone]) arguments", .{call.name});
        }
        return timeSeedValue(ctx, index);
    }
    if (call.positional.len > 2) {
        return fail(ctx, call, "{s} takes at most two arguments (time, timezone)", .{call.name});
    }
    const tz: ?[]const u8 = if (call.positional.len >= 2) switch (call.positional[1]) {
        .string => |s| s,
        else => null,
    } else null;
    const secs = (try timeArgSeconds(ctx, call, call.positional[0])) orelse return .na;
    const p = time_intrinsics.barTimeParts(secs + tzOffsetSeconds(tz));
    const value: i64 = switch (field) {
        .year => p.year,
        .month => p.month,
        .weekofyear => p.weekofyear,
        .dayofyear => p.dayofyear,
        .dayofmonth => p.dayofmonth,
        .dayofweek => p.dayofweek,
        .hour => p.hour,
        .minute => p.minute,
        .second => p.second,
    };
    return .{ .int = value };
}

fn timeTimenow(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeNoArg(ctx, call, time_intrinsics.idx.timenow);
}

fn timeClose(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len == 0 and call.named.len == 0) {
        return timeSeedValue(ctx, time_intrinsics.idx.time_close);
    }
    return fail(
        ctx,
        call,
        "time_close(timeframe, …) is not implemented in E2; only the bare form is supported",
        .{},
    );
}

fn timeTradingday(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len == 0) {
        if (call.named.len != 0) {
            return fail(ctx, call, "time_tradingday takes a positional timestamp", .{});
        }
        return timeSeedValue(ctx, time_intrinsics.idx.time_tradingday);
    }
    if (call.positional.len > 1) {
        return fail(ctx, call, "time_tradingday() takes at most one argument", .{});
    }
    const secs = (try timeArgSeconds(ctx, call, call.positional[0])) orelse return .na;
    return .{ .int = time_intrinsics.barTimeParts(secs).tradingday };
}

fn timeYear(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.year, .year);
}

fn timeMonth(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.month, .month);
}

fn timeWeekofyear(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.weekofyear, .weekofyear);
}

fn timeDayofyear(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.dayofyear, .dayofyear);
}

fn timeDayofmonth(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.dayofmonth, .dayofmonth);
}

fn timeDayofweek(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.dayofweek, .dayofweek);
}

fn timeHour(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.hour, .hour);
}

fn timeMinute(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.minute, .minute);
}

fn timeSecond(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeCalendar(ctx, call, time_intrinsics.idx.second, .second);
}

fn timeLastBarIndex(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeNoArg(ctx, call, time_intrinsics.idx.last_bar_index);
}

fn timeLastBarTime(ctx: *Context, call: *const CallSite) EvalError!Value {
    return timeNoArg(ctx, call, time_intrinsics.idx.last_bar_time);
}

fn findNamed(call: *const CallSite, name: []const u8) ?eval.NamedArg {
    for (call.named) |n| {
        if (std.mem.eql(u8, n.name, name)) return n;
    }
    return null;
}

/// PYNE `int(float(length))`, clamped to `>= 0`. Unparseable/`na` values are
/// the default 0; values beyond `usize` saturate (they can only be past the
/// end of any history buffer).
fn offsetLength(raw: Value) usize {
    const f = asNumLoose(raw) orelse return 0;
    if (!std.math.isFinite(f)) return 0;
    const truncated = @trunc(f);
    if (truncated <= 0.0) return 0;
    const max: f64 = @floatFromInt(std.math.maxInt(usize));
    if (truncated >= max) return std.math.maxInt(usize);
    return @intFromFloat(truncated);
}

/// `offset(source[, length])` — PYNE's community series shift. A series-backed
/// source reads `length` bars back (`source[length]`); a scalar returns itself
/// only at length 0 and `na` otherwise. `length` accepts the `length` or
/// `offset` keyword, matching PYNE's `kw.get("length", kw.get("offset", 0))`.
fn timeOffset(ctx: *Context, call: *const CallSite) EvalError!Value {
    const has_positional_source = call.positional.len > 0;
    const named_source = findNamed(call, "source");
    if (!has_positional_source and named_source == null) {
        return fail(ctx, call, "offset takes source and optional length", .{});
    }
    const source_value = if (has_positional_source) call.positional[0] else named_source.?.value;
    var source_series: ?*eval.Series = null;
    if (has_positional_source) {
        if (call.positional_series.len > 0) source_series = call.positional_series[0];
    } else {
        source_series = named_source.?.series;
    }

    const length_raw: Value = if (call.positional.len > 1)
        call.positional[1]
    else if (findNamed(call, "length")) |n|
        n.value
    else if (findNamed(call, "offset")) |n|
        n.value
    else
        .{ .int = 0 };
    const length = offsetLength(length_raw);

    if (source_series) |s| {
        if (length < s.len) return s.get(length) orelse .na;
        return .na;
    }
    if (length == 0) return source_value;
    return .na;
}

/// `max_bars_back(var, num)` — a declaration with no runtime effect in this
/// engine (history is evaluator-managed). PYNE records the declaration and
/// returns `None`; the engine returns `na` with the same 1–2 arity.
fn maxBarsBack(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 2)) return .na;
    return .na;
}

// ---------------------------------------------------------------------------
// ta.* — E4a first wave
// ---------------------------------------------------------------------------

const ta_source_names = [_][]const u8{ "source", "src", "series" };
const ta_length_names = [_][]const u8{ "length", "len", "period" };
const ta_volume_names = [_][]const u8{ "volume", "vol" };
const ta_source1_names = [_][]const u8{ "source1", "series1" };
const ta_source2_names = [_][]const u8{ "source2", "series2" };

/// First named argument matching any alias, else the positional at `index`.
/// `index` may be `usize` max to mean "named only".
fn taArgOrNamed(call: *const CallSite, index: usize, names: []const []const u8) ?Value {
    for (call.named) |n| {
        for (names) |name| {
            if (std.mem.eql(u8, n.name, name)) return n.value;
        }
    }
    if (index < call.positional.len) return call.positional[index];
    return null;
}

/// True when the argument selected by [`taArgOrNamed`] was written as a
/// series-backed name. PYNE hands such an argument to a handler as a
/// `PineSeries` object, not as a Python `list`; handlers that test
/// `isinstance(x, list)` therefore take a different branch.
fn taArgIsSeries(call: *const CallSite, index: usize, names: []const []const u8) bool {
    for (call.named) |n| {
        for (names) |name| {
            if (std.mem.eql(u8, n.name, name)) return n.series != null;
        }
    }
    return call.bareSeriesArg(index);
}

fn taRequireSource(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    names: []const []const u8,
    label: []const u8,
) EvalError!?Value {
    if (taArgOrNamed(call, index, names)) |v| return v;
    try ctx.addCallDiagnostic(call, "{s} requires a source series", .{label});
    return null;
}

/// The written length argument (named or positional), or null when omitted.
fn taLengthRaw(call: *const CallSite, index: usize) ?Value {
    return taArgOrNamed(call, index, &ta_length_names);
}

/// Required length for the kernels that use `pine_expect_int` (hard error on
/// `na`/non-numeric in PYNE): one diagnostic + `na`, never a silent window.
fn taLengthHard(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    label: []const u8,
) EvalError!?i64 {
    const raw = taLengthRaw(call, index) orelse {
        try ctx.addCallDiagnostic(call, "{s} requires source and length", .{label});
        return null;
    };
    const period = ta.periodFromValue(raw) orelse {
        try ctx.addCallDiagnostic(call, "{s} length must be an integer", .{label});
        return null;
    };
    return period;
}

/// Required length for `_expect_series` kernels (PYNE `na` -> period 0 -> na).
fn taLengthSoft(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    label: []const u8,
) EvalError!?i64 {
    const raw = taLengthRaw(call, index) orelse {
        try ctx.addCallDiagnostic(call, "{s} requires source and length", .{label});
        return null;
    };
    return ta.periodFromValue(raw);
}

fn taFloatArg(call: *const CallSite, index: usize, name: []const u8, default: f64) f64 {
    const v = taArgOrNamed(call, index, &[_][]const u8{name}) orelse return default;
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        else => default,
    };
}

fn taHostCurrent(ctx: *Context, comptime field: []const u8) Value {
    const s = @field(ctx.host_series, field) orelse return .na;
    return s.current();
}

fn taSma(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.sma")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.sma")) orelse return .na;
    return ta.sma(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taEma(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.ema")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.ema")) orelse return .na;
    return ta.ema(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taRma(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.rma")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.rma")) orelse return .na;
    return ta.rma(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taWma(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.wma")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.wma")) orelse return .na;
    return ta.wma(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taVwma(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    var period_raw: ?Value = named_length;
    var period_only = false;
    if (period_raw == null) {
        if (pos.len >= 3) {
            period_raw = pos[2];
        } else if (pos.len == 2) {
            period_raw = pos[1];
        } else if (pos.len == 1 and ta.periodFromValue(pos[0]) != null) {
            period_raw = pos[0];
            period_only = true;
        }
    }
    const raw = period_raw orelse
        return fail(ctx, call, "ta.vwma requires source and length", .{});
    const period = ta.periodFromValue(raw) orelse
        return fail(ctx, call, "ta.vwma length must be an integer", .{});

    var source: Value = undefined;
    var volume: Value = undefined;
    if (period_only) {
        source = taHostCurrent(ctx, "close");
        volume = taHostCurrent(ctx, "volume");
    } else {
        source = taArgOrNamed(call, 0, &ta_source_names) orelse taHostCurrent(ctx, "close");
        if (taArgOrNamed(call, std.math.maxInt(usize), &ta_volume_names)) |v| {
            volume = v;
        } else if (pos.len >= 3) {
            volume = pos[1];
        } else if (pos.len == 2 and named_length == null) {
            // (source, length): volume comes from the chart.
            volume = taHostCurrent(ctx, "volume");
        } else if (pos.len == 2) {
            // (source, volume, length=…)
            volume = pos[1];
        } else {
            volume = taHostCurrent(ctx, "volume");
        }
    }
    return ta.vwma(ctx.runAlloc(), &ctx.ta_store, call.id, source, volume, period);
}

fn taHma(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.hma")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.hma")) orelse return .na;
    return ta.hma(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taDema(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.dema")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.dema")) orelse return .na;
    return ta.dema(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taTema(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.tema")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.tema")) orelse return .na;
    return ta.tema(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taAlma(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.alma")) orelse return .na;
    const length = (try taLengthHard(ctx, call, 1, "ta.alma")) orelse return .na;
    const offset = taFloatArg(call, 2, "offset", 0.85);
    const sigma = taFloatArg(call, 3, "sigma", 6.0);
    return ta.alma(ctx.runAlloc(), &ctx.ta_store, call.id, source, length, offset, sigma);
}

fn taSwma(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len > 1) {
        return fail(ctx, call, "ta.swma expects one source argument", .{});
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.swma")) orelse return .na;
    return ta.swma(ctx.runAlloc(), &ctx.ta_store, call.id, source);
}

fn taKama(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    if (pos.len == 0 and named_length == null) {
        return fail(ctx, call, "ta.kama requires source and length", .{});
    }
    // PYNE's 1-arg form (source only) soft-returns na in bar mode.
    if (pos.len == 1 and named_length == null) {
        return .na;
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.kama")) orelse return .na;
    const length = (try taLengthHard(ctx, call, 1, "ta.kama")) orelse return .na;
    const fast = blk: {
        if (taArgOrNamed(call, std.math.maxInt(usize), &[_][]const u8{ "fast", "fastLength", "fastlen" })) |v| {
            break :blk ta.periodFromValue(v) orelse
                return fail(ctx, call, "ta.kama fast_period must be an integer", .{});
        }
        if (pos.len >= 3) {
            break :blk ta.periodFromValue(pos[2]) orelse
                return fail(ctx, call, "ta.kama fast_period must be an integer", .{});
        }
        break :blk @as(i64, 2);
    };
    const slow = blk: {
        if (taArgOrNamed(call, std.math.maxInt(usize), &[_][]const u8{ "slow", "slowLength", "slowlen" })) |v| {
            break :blk ta.periodFromValue(v) orelse
                return fail(ctx, call, "ta.kama slow_period must be an integer", .{});
        }
        if (pos.len >= 4) {
            break :blk ta.periodFromValue(pos[3]) orelse
                return fail(ctx, call, "ta.kama slow_period must be an integer", .{});
        }
        break :blk @as(i64, 30);
    };
    return ta.kama(ctx.runAlloc(), &ctx.ta_store, call.id, source, length, fast, slow);
}

fn taChange(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.change")) orelse return .na;
    var length: i64 = 1;
    if (taLengthRaw(call, 1)) |raw| {
        length = ta.periodFromValue(raw) orelse
            return fail(ctx, call, "ta.change length must be an integer", .{});
    }
    return ta.change(ctx.runAlloc(), &ctx.ta_store, call.id, source, length);
}

fn taMom(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.mom")) orelse return .na;
    const length = (try taLengthHard(ctx, call, 1, "ta.mom")) orelse return .na;
    return ta.mom(ctx.runAlloc(), &ctx.ta_store, call.id, source, length);
}

fn taRoc(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.roc")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.roc")) orelse return .na;
    return ta.roc(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taCum(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len > 1) {
        return fail(ctx, call, "ta.cum expects a series", .{});
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.cum")) orelse return .na;
    return ta.cum(ctx.runAlloc(), &ctx.ta_store, call.id, source);
}

fn taCrossImpl(ctx: *Context, call: *const CallSite, mode: ta.CrossMode) EvalError!Value {
    const a = (try taRequireSource(ctx, call, 0, &ta_source1_names, "ta.cross")) orelse return .na;
    const b = (try taRequireSource(ctx, call, 1, &ta_source2_names, "ta.cross")) orelse return .na;
    return ta.cross(ctx.runAlloc(), &ctx.ta_store, call.id, a, b, mode);
}

fn taCross(ctx: *Context, call: *const CallSite) EvalError!Value {
    return taCrossImpl(ctx, call, .either);
}

fn taCrossover(ctx: *Context, call: *const CallSite) EvalError!Value {
    return taCrossImpl(ctx, call, .over);
}

fn taCrossunder(ctx: *Context, call: *const CallSite) EvalError!Value {
    return taCrossImpl(ctx, call, .under);
}

/// Shared `highest` / `lowest` argument plan:
/// `(source, length)`, `(length)` -> host high/low, or named source/length.
fn taExtremeArgs(
    ctx: *Context,
    call: *const CallSite,
    host_default: []const u8,
    label: []const u8,
) EvalError!?struct { source: Value, period: i64 } {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    if (pos.len == 1 and named_source == null and ta.periodFromValue(pos[0]) != null) {
        const period = ta.periodFromValue(pos[0]).?;
        const source = if (std.mem.eql(u8, host_default, "high"))
            taHostCurrent(ctx, "high")
        else
            taHostCurrent(ctx, "low");
        return .{ .source = source, .period = period };
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, label)) orelse return null;
    const period = (try taLengthSoft(ctx, call, 1, label)) orelse return null;
    return .{ .source = source, .period = period };
}

fn taHighest(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taExtremeArgs(ctx, call, "high", "ta.highest")) orelse return .na;
    return ta.highest(ctx.runAlloc(), &ctx.ta_store, call.id, args.source, args.period);
}

fn taLowest(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taExtremeArgs(ctx, call, "low", "ta.lowest")) orelse return .na;
    return ta.lowest(ctx.runAlloc(), &ctx.ta_store, call.id, args.source, args.period);
}

fn taBarsArgs(
    ctx: *Context,
    call: *const CallSite,
    host_default: []const u8,
    label: []const u8,
) EvalError!?struct { source: Value, period: i64 } {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    if (pos.len == 1 and named_source == null and ta.periodFromValue(pos[0]) != null) {
        const period = ta.periodFromValue(pos[0]) orelse {
            try ctx.addCallDiagnostic(call, "{s} length must be an integer", .{label});
            return null;
        };
        const source = if (std.mem.eql(u8, host_default, "high"))
            taHostCurrent(ctx, "high")
        else
            taHostCurrent(ctx, "low");
        return .{ .source = source, .period = period };
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, label)) orelse return null;
    const period = (try taLengthHard(ctx, call, 1, label)) orelse return null;
    return .{ .source = source, .period = period };
}

fn taHighestbars(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taBarsArgs(ctx, call, "high", "ta.highestbars")) orelse return .na;
    return ta.highestbars(ctx.runAlloc(), &ctx.ta_store, call.id, args.source, args.period);
}

fn taLowestbars(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taBarsArgs(ctx, call, "low", "ta.lowestbars")) orelse return .na;
    return ta.lowestbars(ctx.runAlloc(), &ctx.ta_store, call.id, args.source, args.period);
}

fn taSum(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.sum")) orelse return .na;
    const period = (try taLengthHard(ctx, call, 1, "ta.sum")) orelse return .na;
    if (period <= 0) return fail(ctx, call, "ta.sum length must be a positive integer", .{});
    return ta.sum(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taRange(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    if (pos.len == 1 and named_source == null and ta.periodFromValue(pos[0]) != null) {
        const period = ta.periodFromValue(pos[0]) orelse {
            try ctx.addCallDiagnostic(call, "ta.range length must be an integer", .{});
            return .na;
        };
        return ta.range(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            period,
        );
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.range")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.range")) orelse return .na;
    return ta.range(ctx.runAlloc(), &ctx.ta_store, call.id, source, source, period);
}

fn taStdev(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.stdev")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.stdev")) orelse return .na;
    return ta.stdev(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taDev(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.dev")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.dev")) orelse return .na;
    return ta.dev(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taVariance(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.variance")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.variance")) orelse return .na;
    return ta.variance(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

// ---------------------------------------------------------------------------
// ta.* — E4b second wave
// ---------------------------------------------------------------------------

const ta_condition_names = [_][]const u8{ "condition", "cond" };
const ta_occurrence_names = [_][]const u8{ "occurrence", "occur" };
const ta_handle_na_names = [_][]const u8{ "handle_na", "handleNA" };
const ta_mult_names = [_][]const u8{ "mult", "multiplier" };
const ta_percentage_names = [_][]const u8{ "percentage", "percent", "pct" };
const ta_fast_names = [_][]const u8{ "fastlen", "fastLength", "fast" };
const ta_slow_names = [_][]const u8{ "slowlen", "slowLength", "slow" };
const ta_signal_names = [_][]const u8{ "siglen", "signalLength", "signal" };
const ta_offset_names = [_][]const u8{"offset"};
const ta_high_names = [_][]const u8{"high"};
const ta_low_names = [_][]const u8{"low"};
const ta_close_names = [_][]const u8{"close"};

fn taTuple3(ctx: *Context, a: Value, b: Value, c: Value) EvalError!Value {
    const items = try ctx.runAlloc().alloc(Value, 3);
    items[0] = a;
    items[1] = b;
    items[2] = c;
    return .{ .tuple = items };
}

/// Required numeric argument (PYNE `isinstance(x, (int, float))`, bool is an
/// int subclass). Strings are rejected here even though some ta kernels accept
/// them elsewhere; the reference handlers are strict.
fn taRequireFloat(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    names: []const []const u8,
    label: []const u8,
) EvalError!?f64 {
    const v = taArgOrNamed(call, index, names) orelse {
        try ctx.addCallDiagnostic(call, "{s} requires a numeric argument", .{label});
        return null;
    };
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        else => {
            try ctx.addCallDiagnostic(call, "{s} requires a numeric argument", .{label});
            return null;
        },
    };
}

fn taOptionalInt(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    names: []const []const u8,
    label: []const u8,
    default: i64,
) EvalError!?i64 {
    const raw = taArgOrNamed(call, index, names) orelse return default;
    return ta.periodFromValue(raw) orelse {
        try ctx.addCallDiagnostic(call, "{s} length must be an integer", .{label});
        return null;
    };
}

fn taRequiredInt(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    names: []const []const u8,
    label: []const u8,
) EvalError!?i64 {
    const raw = taArgOrNamed(call, index, names) orelse {
        try ctx.addCallDiagnostic(call, "{s} requires a length", .{label});
        return null;
    };
    return ta.periodFromValue(raw) orelse {
        try ctx.addCallDiagnostic(call, "{s} length must be an integer", .{label});
        return null;
    };
}

fn taTr(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len == 3) {
        const high = taArgOrNamed(call, 0, &ta_high_names) orelse
            return fail(ctx, call, "ta.tr expects high, low, and close", .{});
        const low = taArgOrNamed(call, 1, &ta_low_names) orelse
            return fail(ctx, call, "ta.tr expects high, low, and close", .{});
        const close = taArgOrNamed(call, 2, &ta_close_names) orelse
            return fail(ctx, call, "ta.tr expects high, low, and close", .{});
        return ta.tr(ctx.runAlloc(), &ctx.ta_store, call.id, high, low, close, false);
    }
    if (pos.len > 1) {
        return fail(ctx, call, "ta.tr expects 0-1 handle_na args or high, low, close", .{});
    }
    const raw = taArgOrNamed(call, 0, &ta_handle_na_names);
    const handle_na = if (raw) |v| v.pythonTruthy() else false;
    return ta.tr(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        taHostCurrent(ctx, "close"),
        handle_na,
    );
}

fn taAtr(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len >= 4) {
        const high = taArgOrNamed(call, 0, &ta_high_names) orelse
            return fail(ctx, call, "ta.atr expects length, or high, low, close, and length", .{});
        const low = taArgOrNamed(call, 1, &ta_low_names) orelse
            return fail(ctx, call, "ta.atr expects length, or high, low, close, and length", .{});
        const close = taArgOrNamed(call, 2, &ta_close_names) orelse
            return fail(ctx, call, "ta.atr expects length, or high, low, close, and length", .{});
        const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.atr")) orelse return .na;
        return ta.atr(ctx.runAlloc(), &ctx.ta_store, call.id, high, low, close, period);
    }
    if (pos.len > 1) {
        return fail(ctx, call, "ta.atr expects length, or high, low, close, and length", .{});
    }
    const period = (try taRequiredInt(ctx, call, 0, &ta_length_names, "ta.atr")) orelse return .na;
    return ta.atr(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        taHostCurrent(ctx, "close"),
        period,
    );
}

fn taBarssince(ctx: *Context, call: *const CallSite) EvalError!Value {
    const condition = taArgOrNamed(call, 0, &ta_condition_names) orelse
        return fail(ctx, call, "ta.barssince takes exactly one argument", .{});
    return ta.barssince(ctx.runAlloc(), &ctx.ta_store, call.id, condition);
}

fn taValuewhen(ctx: *Context, call: *const CallSite) EvalError!Value {
    const condition = taArgOrNamed(call, 0, &ta_condition_names) orelse
        return fail(ctx, call, "ta.valuewhen expects condition, source, and optional occurrence", .{});
    const source = taArgOrNamed(call, 1, &ta_source_names) orelse
        return fail(ctx, call, "ta.valuewhen expects condition, source, and optional occurrence", .{});
    var occurrence: i64 = 0;
    if (taArgOrNamed(call, 2, &ta_occurrence_names)) |raw| {
        occurrence = ta.periodFromValue(raw) orelse
            return fail(ctx, call, "ta.valuewhen occurrence must be an integer", .{});
    }
    return ta.valuewhen(ctx.runAlloc(), &ctx.ta_store, call.id, condition, source, occurrence);
}

fn taRising(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.rising")) orelse return .na;
    const period = (try taLengthHard(ctx, call, 1, "ta.rising")) orelse return .na;
    return ta.rising(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taFalling(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.falling")) orelse return .na;
    const period = (try taLengthHard(ctx, call, 1, "ta.falling")) orelse return .na;
    return ta.falling(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taMedian(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.median")) orelse return .na;
    const period = (try taLengthHard(ctx, call, 1, "ta.median")) orelse return .na;
    return ta.median(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taMode(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.mode")) orelse return .na;
    const period = (try taLengthHard(ctx, call, 1, "ta.mode")) orelse return .na;
    return ta.mode(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taPercentrank(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.percentrank")) orelse return .na;
    const period = (try taLengthHard(ctx, call, 1, "ta.percentrank")) orelse return .na;
    return ta.percentrank(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taPercentileLinear(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.percentile_linear_interpolation")) orelse return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.percentile_linear_interpolation")) orelse return .na;
    const percentage = (try taRequireFloat(ctx, call, 2, &ta_percentage_names, "ta.percentile_linear_interpolation")) orelse return .na;
    return ta.percentileLinear(ctx.runAlloc(), &ctx.ta_store, call.id, source, period, percentage);
}

fn taPercentileNearest(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.percentile_nearest_rank")) orelse return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.percentile_nearest_rank")) orelse return .na;
    const percentage = (try taRequireFloat(ctx, call, 2, &ta_percentage_names, "ta.percentile_nearest_rank")) orelse return .na;
    return ta.percentileNearest(ctx.runAlloc(), &ctx.ta_store, call.id, source, period, percentage);
}

fn taLinreg(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.linreg")) orelse return .na;
    const length = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.linreg")) orelse return .na;
    const offset = if (taArgOrNamed(call, 2, &ta_offset_names)) |v| ta.intLoose(v) else 0;
    return ta.linreg(ctx.runAlloc(), &ctx.ta_store, call.id, source, length, offset);
}

fn taCog(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.cog")) orelse return .na;
    const length = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.cog")) orelse return .na;
    if (length < 1) return fail(ctx, call, "ta.cog length must be positive", .{});
    return ta.cog(ctx.runAlloc(), &ctx.ta_store, call.id, source, length);
}

fn taRsi(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.rsi")) orelse return .na;
    const period = (try taLengthSoft(ctx, call, 1, "ta.rsi")) orelse return .na;
    return ta.rsi(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taMacd(ctx: *Context, call: *const CallSite) EvalError!Value {
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.macd")) orelse return .na;
    const fast = (try taOptionalInt(ctx, call, 1, &ta_fast_names, "ta.macd fast", 12)) orelse return .na;
    const slow = (try taOptionalInt(ctx, call, 2, &ta_slow_names, "ta.macd slow", 26)) orelse return .na;
    const signal = (try taOptionalInt(ctx, call, 3, &ta_signal_names, "ta.macd signal", 9)) orelse return .na;
    const out = try ta.macd(ctx.runAlloc(), &ctx.ta_store, call.id, source, fast, slow, signal);
    return taTuple3(ctx, out[0], out[1], out[2]);
}

const TaBbArgs = struct {
    source: Value,
    period: i64,
    multiplier: f64,
};

fn taBbArgs(ctx: *Context, call: *const CallSite) EvalError!?TaBbArgs {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    const named_mult = taArgOrNamed(call, std.math.maxInt(usize), &ta_mult_names);

    var source: Value = undefined;
    var length_raw: Value = undefined;
    var mult_raw: Value = undefined;

    const period_only = named_source == null and
        ((pos.len == 2 and ta.periodFromValue(pos[0]) != null) or
            (pos.len == 1 and named_mult != null and ta.periodFromValue(pos[0]) != null) or
            (pos.len == 0 and named_length != null and named_mult != null));

    if (period_only) {
        source = taHostCurrent(ctx, "close");
        if (pos.len >= 1) {
            length_raw = pos[0];
            mult_raw = if (pos.len >= 2) pos[1] else named_mult.?;
        } else {
            length_raw = named_length.?;
            mult_raw = named_mult.?;
        }
    } else {
        source = taArgOrNamed(call, 0, &ta_source_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.bb expects series, length, and multiplier", .{});
            return null;
        };
        length_raw = taArgOrNamed(call, 1, &ta_length_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.bb expects series, length, and multiplier", .{});
            return null;
        };
        mult_raw = taArgOrNamed(call, 2, &ta_mult_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.bb expects series, length, and multiplier", .{});
            return null;
        };
    }

    const period = ta.periodFromValue(length_raw) orelse {
        try ctx.addCallDiagnostic(call, "ta.bb length must be an integer", .{});
        return null;
    };
    const multiplier: f64 = switch (mult_raw) {
        .int => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        else => {
            try ctx.addCallDiagnostic(call, "ta.bb expects numeric multiplier", .{});
            return null;
        },
    };
    return .{ .source = source, .period = period, .multiplier = multiplier };
}

fn taBb(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taBbArgs(ctx, call)) orelse return .na;
    const out = try ta.bb(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        args.source,
        args.period,
        args.multiplier,
    );
    return taTuple3(ctx, out[0], out[1], out[2]);
}

fn taBbw(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taBbArgs(ctx, call)) orelse return .na;
    const out = try ta.bb(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        args.source,
        args.period,
        args.multiplier,
    );
    if (out[0].isNa() or out[1].isNa() or out[2].isNa()) return .na;
    const middle = out[0].float;
    if (middle == 0.0) return .na;
    return .{ .float = (out[1].float - out[2].float) / middle };
}

const TaKcArgs = struct {
    high: Value,
    low: Value,
    close: Value,
    period: i64,
    multiplier: f64,
};

fn taKcArgs(ctx: *Context, call: *const CallSite) EvalError!?TaKcArgs {
    const pos = call.positional;
    const named_mult = taArgOrNamed(call, std.math.maxInt(usize), &ta_mult_names);

    var high: Value = undefined;
    var low: Value = undefined;
    var close: Value = undefined;
    var length_raw: Value = undefined;
    var mult_raw: ?Value = null;

    if (pos.len >= 4) {
        high = taArgOrNamed(call, 0, &ta_high_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.kc takes (series, length, mult) or (high, low, close, length)", .{});
            return null;
        };
        low = taArgOrNamed(call, 1, &ta_low_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.kc takes (series, length, mult) or (high, low, close, length)", .{});
            return null;
        };
        close = taArgOrNamed(call, 2, &ta_close_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.kc takes (series, length, mult) or (high, low, close, length)", .{});
            return null;
        };
        length_raw = taArgOrNamed(call, 3, &ta_length_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.kc length must be integer", .{});
            return null;
        };
        if (taArgOrNamed(call, 4, &ta_mult_names)) |v| mult_raw = v;
    } else {
        close = taArgOrNamed(call, 0, &ta_source_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.kc takes (series, length, mult) or (high, low, close, length)", .{});
            return null;
        };
        length_raw = taArgOrNamed(call, 1, &ta_length_names) orelse {
            try ctx.addCallDiagnostic(call, "ta.kc length must be integer", .{});
            return null;
        };
        mult_raw = taArgOrNamed(call, 2, &ta_mult_names);
        if (mult_raw == null and named_mult == null and pos.len < 3) {
            try ctx.addCallDiagnostic(call, "ta.kc takes (series, length, mult) or (high, low, close, length)", .{});
            return null;
        }
        const h = taHostCurrent(ctx, "high");
        const l = taHostCurrent(ctx, "low");
        high = if (h.isNa()) close else h;
        low = if (l.isNa()) close else l;
    }

    const period = ta.periodFromValue(length_raw) orelse {
        try ctx.addCallDiagnostic(call, "ta.kc length must be integer", .{});
        return null;
    };
    if (period < 1) {
        try ctx.addCallDiagnostic(call, "ta.kc length must be positive", .{});
        return null;
    }
    const multiplier: f64 = if (mult_raw) |v| switch (v) {
        .int => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        else => 1.0,
    } else if (named_mult) |v| switch (v) {
        .int => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        else => 1.0,
    } else 1.0;
    return .{
        .high = high,
        .low = low,
        .close = close,
        .period = period,
        .multiplier = multiplier,
    };
}

fn taKc(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taKcArgs(ctx, call)) orelse return .na;
    const out = try ta.kc(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        args.high,
        args.low,
        args.close,
        args.period,
        args.multiplier,
    );
    return taTuple3(ctx, out[0], out[1], out[2]);
}

fn taKcw(ctx: *Context, call: *const CallSite) EvalError!Value {
    const args = (try taKcArgs(ctx, call)) orelse return .na;
    const out = try ta.kc(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        args.high,
        args.low,
        args.close,
        args.period,
        args.multiplier,
    );
    if (out[1].isNa() or out[2].isNa()) return .na;
    return .{ .float = out[1].float - out[2].float };
}

fn taStoch(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    const named_high = taArgOrNamed(call, std.math.maxInt(usize), &ta_high_names);
    const named_low = taArgOrNamed(call, std.math.maxInt(usize), &ta_low_names);
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);

    var source: Value = undefined;
    var high: Value = undefined;
    var low: Value = undefined;
    var length_raw: Value = undefined;

    if (pos.len == 5) {
        // PYNE's legacy 5-arg path consumes newest-first history lists and is
        // not part of the registered Pine v6 signature; the scalar evaluator
        // does not materialize those lists. Fail loudly instead of guessing.
        return fail(ctx, call, "ta.stoch legacy 5-arg form is not supported", .{});
    }
    if (pos.len == 4 or (named_source != null and named_high != null and named_low != null and named_length != null)) {
        source = taArgOrNamed(call, 0, &ta_source_names) orelse
            return fail(ctx, call, "ta.stoch expects source, high, low, length", .{});
        high = taArgOrNamed(call, 1, &ta_high_names) orelse
            return fail(ctx, call, "ta.stoch expects source, high, low, length", .{});
        low = taArgOrNamed(call, 2, &ta_low_names) orelse
            return fail(ctx, call, "ta.stoch expects source, high, low, length", .{});
        length_raw = taArgOrNamed(call, 3, &ta_length_names) orelse
            return fail(ctx, call, "ta.stoch length must be an integer", .{});
    } else if (pos.len == 1 and ta.periodFromValue(pos[0]) != null) {
        source = taHostCurrent(ctx, "close");
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
        length_raw = pos[0];
    } else if (pos.len == 2 and ta.periodFromValue(pos[0]) != null and ta.periodFromValue(pos[1]) != null) {
        source = taHostCurrent(ctx, "close");
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
        length_raw = pos[0];
    } else if (pos.len == 0 and named_length != null and named_source == null) {
        source = taHostCurrent(ctx, "close");
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
        length_raw = named_length.?;
    } else {
        return fail(ctx, call, "ta.stoch expects source, high, low, length", .{});
    }

    const length = ta.periodFromValue(length_raw) orelse
        return fail(ctx, call, "ta.stoch length must be an integer", .{});
    return ta.stoch(ctx.runAlloc(), &ctx.ta_store, call.id, source, high, low, length);
}

// ---------------------------------------------------------------------------
// ta.* — E4c final standard wave
// ---------------------------------------------------------------------------

const ta_left_names = [_][]const u8{ "leftbars", "leftBars", "left" };
const ta_right_names = [_][]const u8{ "rightbars", "rightBars", "right" };
const ta_factor_names = [_][]const u8{ "factor", "mult", "multiplier" };
const ta_start_names = [_][]const u8{"start"};
const ta_increment_names = [_][]const u8{ "increment", "inc" };
const ta_maximum_names = [_][]const u8{ "maximum", "max" };
const ta_short_names = [_][]const u8{ "short", "shortlen", "shortLength" };
const ta_long_names = [_][]const u8{ "long", "longlen", "longLength" };
const ta_anchor_names = [_][]const u8{"anchor"};
const ta_stdev_names = [_][]const u8{ "stdev", "stdev_mult", "stdevMult" };
const ta_len1_names = [_][]const u8{ "length1", "len1" };
const ta_len2_names = [_][]const u8{ "length2", "len2" };
const ta_len3_names = [_][]const u8{ "length3", "len3" };
const ta_len4_names = [_][]const u8{ "length4", "len4" };

/// PYNE `isinstance(x, (int, float))` without bool (the numeric-shape gate used
/// by `ta.sar` / `ta.supertrend` dispatch).
fn taNumberNoBool(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn taTuple(ctx: *Context, items: []const Value) EvalError!Value {
    const out = try ctx.runAlloc().alloc(Value, items.len);
    @memcpy(out, items);
    return .{ .tuple = out };
}

fn taNaTuple(ctx: *Context, count: usize) EvalError!Value {
    const out = try ctx.runAlloc().alloc(Value, count);
    for (out) |*v| v.* = .na;
    return .{ .tuple = out };
}

fn taStrictRequired(
    ctx: *Context,
    call: *const CallSite,
    index: usize,
    names: []const []const u8,
    label: []const u8,
) EvalError!?f64 {
    const raw = taArgOrNamed(call, index, names) orelse {
        try ctx.addCallDiagnostic(call, "{s} requires a numeric argument", .{label});
        return null;
    };
    return taNumberNoBool(raw) orelse {
        try ctx.addCallDiagnostic(call, "{s} requires a numeric argument", .{label});
        return null;
    };
}

fn taObv(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_close = taArgOrNamed(call, std.math.maxInt(usize), &ta_close_names);
    const named_volume = taArgOrNamed(call, std.math.maxInt(usize), &ta_volume_names);
    var close: Value = undefined;
    var volume: Value = undefined;
    if (pos.len == 0 and named_close == null and named_volume == null) {
        close = taHostCurrent(ctx, "close");
        volume = taHostCurrent(ctx, "volume");
    } else if (pos.len == 2) {
        close = pos[0];
        volume = pos[1];
    } else if (named_close != null and named_volume != null) {
        close = named_close.?;
        volume = named_volume.?;
    } else {
        return fail(ctx, call, "ta.obv expects close and volume series (or no args)", .{});
    }
    return ta.obv(ctx.runAlloc(), &ctx.ta_store, call.id, close, volume);
}

fn taAccdist(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_high = taArgOrNamed(call, std.math.maxInt(usize), &ta_high_names);
    const named_low = taArgOrNamed(call, std.math.maxInt(usize), &ta_low_names);
    const named_close = taArgOrNamed(call, std.math.maxInt(usize), &ta_close_names);
    const named_volume = taArgOrNamed(call, std.math.maxInt(usize), &ta_volume_names);
    var high: Value = undefined;
    var low: Value = undefined;
    var close: Value = undefined;
    var volume: Value = undefined;
    if (pos.len == 0 and named_high == null) {
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
        close = taHostCurrent(ctx, "close");
        volume = taHostCurrent(ctx, "volume");
    } else if (pos.len >= 4) {
        high = pos[0];
        low = pos[1];
        close = pos[2];
        volume = pos[3];
    } else if (named_high != null and named_low != null and named_close != null and named_volume != null) {
        high = named_high.?;
        low = named_low.?;
        close = named_close.?;
        volume = named_volume.?;
    } else {
        return fail(ctx, call, "ta.accdist() requires 0 or 4 arguments: high, low, close, volume", .{});
    }
    return ta.accdist(ctx.runAlloc(), &ctx.ta_store, call.id, high, low, close, volume);
}

fn taWpr(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    if (pos.len == 1 and ta.isPeriodLike(pos[0])) {
        const period = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "ta.wpr length must be int", .{});
        return ta.wpr(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            period,
        );
    }
    if (pos.len == 4) {
        const period = ta.periodFromValue(pos[3]) orelse
            return fail(ctx, call, "ta.wpr length must be int", .{});
        return ta.wpr(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], pos[2], period);
    }
    if (pos.len == 0 and named_length != null) {
        const period = ta.periodFromValue(named_length.?) orelse
            return fail(ctx, call, "ta.wpr length must be int", .{});
        return ta.wpr(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            period,
        );
    }
    return fail(ctx, call, "ta.wpr expects length (or high, low, close, length)", .{});
}

fn taCci(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    if (pos.len == 1 and ta.isPeriodLike(pos[0])) {
        const period = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "ta.cci length must be int", .{});
        return ta.cci(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            period,
        );
    }
    if (pos.len == 2 or (pos.len == 0 and named_source != null and named_length != null)) {
        const source = if (pos.len == 2) pos[0] else named_source.?;
        const raw = if (pos.len == 2) pos[1] else named_length.?;
        const period = ta.periodFromValue(raw) orelse 0;
        return ta.cci(ctx.runAlloc(), &ctx.ta_store, call.id, source, source, source, period);
    }
    if (pos.len == 4) {
        const period = ta.periodFromValue(pos[3]) orelse
            return fail(ctx, call, "ta.cci length must be int", .{});
        return ta.cci(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], pos[2], period);
    }
    return fail(ctx, call, "ta.cci expects source, length (or high, low, close, length)", .{});
}

fn taMfi(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    if (pos.len == 1 and ta.isPeriodLike(pos[0])) {
        const period = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "ta.mfi length must be int", .{});
        return ta.mfi(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            taHostCurrent(ctx, "volume"),
            period,
        );
    }
    if (pos.len == 2) {
        const period = ta.periodFromValue(pos[1]) orelse
            return fail(ctx, call, "ta.mfi length must be int", .{});
        return ta.mfi(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            pos[0],
            pos[0],
            pos[0],
            taHostCurrent(ctx, "volume"),
            period,
        );
    }
    if (pos.len >= 5) {
        const period = ta.periodFromValue(pos[4]) orelse
            return fail(ctx, call, "ta.mfi length must be int", .{});
        return ta.mfi(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], pos[2], pos[3], period);
    }
    if (pos.len == 0 and named_source != null and named_length != null) {
        const period = ta.periodFromValue(named_length.?) orelse
            return fail(ctx, call, "ta.mfi length must be int", .{});
        return ta.mfi(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            named_source.?,
            named_source.?,
            named_source.?,
            taHostCurrent(ctx, "volume"),
            period,
        );
    }
    return fail(ctx, call, "ta.mfi expects source, length (or high, low, close, volume, length)", .{});
}

fn taCmo(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    var source: Value = undefined;
    var raw: Value = undefined;
    if (pos.len == 2) {
        source = pos[0];
        raw = pos[1];
    } else if (pos.len == 0 and named_source != null and named_length != null) {
        source = named_source.?;
        raw = named_length.?;
    } else {
        return fail(ctx, call, "ta.cmo expects series and period", .{});
    }
    const period = ta.periodFromValue(raw) orelse 0;
    return ta.cmo(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taTsi(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    const named_short = taArgOrNamed(call, std.math.maxInt(usize), &ta_short_names);
    const named_long = taArgOrNamed(call, std.math.maxInt(usize), &ta_long_names);
    if (pos.len == 2 and ta.isPeriodLike(pos[0]) and ta.isPeriodLike(pos[1])) {
        const short = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "ta.tsi expects series and two lengths", .{});
        const long = ta.periodFromValue(pos[1]) orelse
            return fail(ctx, call, "ta.tsi expects series and two lengths", .{});
        return ta.tsi(ctx.runAlloc(), &ctx.ta_store, call.id, taHostCurrent(ctx, "close"), short, long);
    }
    if (pos.len == 3) {
        const short = ta.periodFromValue(pos[1]) orelse
            return fail(ctx, call, "ta.tsi expects series and two lengths", .{});
        const long = ta.periodFromValue(pos[2]) orelse
            return fail(ctx, call, "ta.tsi expects series and two lengths", .{});
        return ta.tsi(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], short, long);
    }
    if (pos.len == 0 and named_short != null and named_long != null) {
        const short = ta.periodFromValue(named_short.?) orelse
            return fail(ctx, call, "ta.tsi expects series and two lengths", .{});
        const long = ta.periodFromValue(named_long.?) orelse
            return fail(ctx, call, "ta.tsi expects series and two lengths", .{});
        const source = if (named_source) |s| s else taHostCurrent(ctx, "close");
        return ta.tsi(ctx.runAlloc(), &ctx.ta_store, call.id, source, short, long);
    }
    return fail(ctx, call, "ta.tsi expects series and two lengths", .{});
}

fn taAo(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    var fast: i64 = 5;
    var slow: i64 = 34;
    if (pos.len >= 1 and ta.isPeriodLike(pos[0])) {
        fast = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "ta.ao fast must be int", .{});
    } else if (taArgOrNamed(call, std.math.maxInt(usize), &ta_fast_names)) |raw| {
        if (ta.isPeriodLike(raw)) {
            fast = ta.periodFromValue(raw) orelse
                return fail(ctx, call, "ta.ao fast must be int", .{});
        }
    }
    if (pos.len >= 2 and ta.isPeriodLike(pos[1])) {
        slow = ta.periodFromValue(pos[1]) orelse
            return fail(ctx, call, "ta.ao slow must be int", .{});
    } else if (taArgOrNamed(call, std.math.maxInt(usize), &ta_slow_names)) |raw| {
        if (ta.isPeriodLike(raw)) {
            slow = ta.periodFromValue(raw) orelse
                return fail(ctx, call, "ta.ao slow must be int", .{});
        }
    }
    if (fast <= 0 or slow <= 0) return .na;
    return ta.ao(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        fast,
        slow,
    );
}

fn taAroon(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    var length: i64 = 14;
    if (pos.len >= 1 and ta.isPeriodLike(pos[0])) {
        length = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "ta.aroon length must be int", .{});
    } else if (taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names)) |raw| {
        if (ta.isPeriodLike(raw)) {
            length = ta.periodFromValue(raw) orelse
                return fail(ctx, call, "ta.aroon length must be int", .{});
        }
    }
    if (length <= 0) return .na;
    const out = try ta.aroon(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        length,
    );
    return taTuple(ctx, &out);
}

fn taUo(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 3) {
        return fail(ctx, call, "ta.uo() requires 3 arguments: length1, length2, length3", .{});
    }
    const n1 = ta.periodFromValue(pos[0]) orelse
        return fail(ctx, call, "length1 must be integer", .{});
    const n2 = ta.periodFromValue(pos[1]) orelse
        return fail(ctx, call, "length2 must be integer", .{});
    const n3 = ta.periodFromValue(pos[2]) orelse
        return fail(ctx, call, "length3 must be integer", .{});
    return ta.uo(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        taHostCurrent(ctx, "close"),
        n1,
        n2,
        n3,
    );
}

fn taVpt(ctx: *Context, call: *const CallSite) EvalError!Value {
    return ta.vpt(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "close"),
        taHostCurrent(ctx, "volume"),
    );
}

fn taCmf(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    if (pos.len == 1 and ta.isPeriodLike(pos[0])) {
        const period = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "ta.cmf period must be integer", .{});
        return ta.cmf(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "close"),
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "volume"),
            period,
        );
    }
    if (pos.len >= 5) {
        const period = ta.periodFromValue(pos[4]) orelse
            return fail(ctx, call, "ta.cmf period must be integer", .{});
        return ta.cmf(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], pos[2], pos[3], period);
    }
    if (pos.len == 0 and named_length != null) {
        const period = ta.periodFromValue(named_length.?) orelse
            return fail(ctx, call, "ta.cmf period must be integer", .{});
        return ta.cmf(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "close"),
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "volume"),
            period,
        );
    }
    return fail(ctx, call, "ta.cmf() requires 1 argument (period) or 5: close, high, low, volume, period", .{});
}

fn taDpo(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const raw = if (pos.len >= 1)
        pos[0]
    else if (taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names)) |v|
        v
    else
        return fail(ctx, call, "ta.dpo() requires 1 argument: length", .{});
    const length = ta.periodFromValue(raw) orelse
        return fail(ctx, call, "length must be integer", .{});
    if (length < 1) return fail(ctx, call, "DPO length must be >= 1", .{});
    return ta.dpo(ctx.runAlloc(), &ctx.ta_store, call.id, taHostCurrent(ctx, "close"), length);
}

fn taKst(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 4) {
        return fail(ctx, call, "ta.kst() requires 4 arguments: length1, length2, length3, length4", .{});
    }
    const l1 = ta.periodFromValue(pos[0]) orelse
        return fail(ctx, call, "length1 must be integer", .{});
    const l2 = ta.periodFromValue(pos[1]) orelse
        return fail(ctx, call, "length2 must be integer", .{});
    const l3 = ta.periodFromValue(pos[2]) orelse
        return fail(ctx, call, "length3 must be integer", .{});
    const l4 = ta.periodFromValue(pos[3]) orelse
        return fail(ctx, call, "length4 must be integer", .{});
    return ta.kst(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "close"),
        l1,
        l2,
        l3,
        l4,
    );
}

fn taSupertrend(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    var high: Value = undefined;
    var low: Value = undefined;
    var close: Value = undefined;
    var factor: f64 = 3.0;
    var period: i64 = 0;
    if (pos.len == 2 and taNumberNoBool(pos[0]) != null and taNumberNoBool(pos[1]) != null) {
        factor = taNumberNoBool(pos[0]).?;
        period = ta.periodFromValue(pos[1]) orelse
            return fail(ctx, call, "ta.supertrend atrPeriod must be int", .{});
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
        close = taHostCurrent(ctx, "close");
    } else if (pos.len >= 3) {
        high = pos[0];
        low = pos[1];
        period = ta.periodFromValue(pos[2]) orelse
            return fail(ctx, call, "ta.supertrend length must be int", .{});
        if (pos.len > 3) {
            if (taNumberNoBool(pos[3])) |f| factor = f;
        }
        close = taHostCurrent(ctx, "close");
        if (close.isNa()) close = high;
    } else {
        return fail(ctx, call, "ta.supertrend takes factor, atrPeriod (or high, low, length, multiplier)", .{});
    }
    if (period < 1) {
        try ctx.addCallDiagnostic(call, "ta.supertrend length must be positive", .{});
        return taNaTuple(ctx, 2);
    }
    const out = try ta.supertrend(ctx.runAlloc(), &ctx.ta_store, call.id, high, low, close, factor, period);
    return taTuple(ctx, &out);
}

fn taSar(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    var high: Value = undefined;
    var low: Value = undefined;
    var start: f64 = 0;
    var increment: f64 = 0;
    var maximum: f64 = 0;
    if (pos.len == 3 and taNumberNoBool(pos[0]) != null and
        taNumberNoBool(pos[1]) != null and taNumberNoBool(pos[2]) != null)
    {
        start = taNumberNoBool(pos[0]).?;
        increment = taNumberNoBool(pos[1]).?;
        maximum = taNumberNoBool(pos[2]).?;
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
    } else if (pos.len == 5) {
        high = pos[0];
        low = pos[1];
        start = taNumberNoBool(pos[2]) orelse
            return fail(ctx, call, "ta.sar expects start, increment, max (or high, low, start, increment, max)", .{});
        increment = taNumberNoBool(pos[3]) orelse
            return fail(ctx, call, "ta.sar expects start, increment, max (or high, low, start, increment, max)", .{});
        maximum = taNumberNoBool(pos[4]) orelse
            return fail(ctx, call, "ta.sar expects start, increment, max (or high, low, start, increment, max)", .{});
    } else {
        return fail(ctx, call, "ta.sar expects start, increment, max (or high, low, start, increment, max)", .{});
    }
    return ta.sar(ctx.runAlloc(), &ctx.ta_store, call.id, high, low, start, increment, maximum);
}

fn taPivotImpl(ctx: *Context, call: *const CallSite, is_high: bool) EvalError!Value {
    const pos = call.positional;
    var source: Value = undefined;
    var left_raw: Value = undefined;
    var right_raw: Value = undefined;
    if (pos.len == 2 and ta.isPeriodLike(pos[0]) and ta.isPeriodLike(pos[1])) {
        source = if (is_high) taHostCurrent(ctx, "high") else taHostCurrent(ctx, "low");
        left_raw = pos[0];
        right_raw = pos[1];
    } else if (pos.len >= 3) {
        source = pos[0];
        left_raw = pos[1];
        right_raw = pos[2];
    } else {
        return fail(ctx, call, "ta.pivothigh() requires 2 or 3 arguments: [source,] leftbars, rightbars", .{});
    }
    const left = ta.periodFromValue(left_raw) orelse
        return fail(ctx, call, "leftbars must be integer", .{});
    const right = ta.periodFromValue(right_raw) orelse
        return fail(ctx, call, "rightbars must be integer", .{});
    if (is_high) {
        return ta.pivothigh(ctx.runAlloc(), &ctx.ta_store, call.id, source, left, right);
    }
    return ta.pivotlow(ctx.runAlloc(), &ctx.ta_store, call.id, source, left, right);
}

fn taPivothigh(ctx: *Context, call: *const CallSite) EvalError!Value {
    return taPivotImpl(ctx, call, true);
}

fn taPivotlow(ctx: *Context, call: *const CallSite) EvalError!Value {
    return taPivotImpl(ctx, call, false);
}

fn taDonchian(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const raw = if (pos.len >= 1)
        pos[0]
    else if (taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names)) |v|
        v
    else
        return fail(ctx, call, "ta.donchian() requires 1 argument: length", .{});
    const length = ta.periodFromValue(raw) orelse
        return fail(ctx, call, "length must be integer", .{});
    if (length < 1) {
        try ctx.addCallDiagnostic(call, "Donchian length must be >= 1", .{});
        return taNaTuple(ctx, 3);
    }
    const out = try ta.donchian(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        length,
    );
    return taTuple(ctx, &out);
}

fn taIchimoku(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 2) {
        return fail(ctx, call, "ta.ichimoku() requires 2 arguments: fast_period, slow_period", .{});
    }
    const fast = ta.periodFromValue(pos[0]) orelse
        return fail(ctx, call, "fast_period must be integer", .{});
    const slow = ta.periodFromValue(pos[1]) orelse
        return fail(ctx, call, "slow_period must be integer", .{});
    if (fast < 1 or slow < 1) {
        try ctx.addCallDiagnostic(call, "Ichimoku periods must be >= 1", .{});
        return taNaTuple(ctx, 4);
    }
    const out = try ta.ichimoku(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        fast,
        slow,
    );
    return taTuple(ctx, &out);
}

fn taVwap(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    const named_source = taArgOrNamed(call, std.math.maxInt(usize), &ta_source_names);
    const named_anchor = taArgOrNamed(call, std.math.maxInt(usize), &ta_anchor_names);
    const named_stdev = taArgOrNamed(call, std.math.maxInt(usize), &ta_stdev_names);

    var source: Value = undefined;
    if (pos.len >= 1) {
        source = pos[0];
    } else if (named_source) |s| {
        source = s;
    } else {
        const h = ta.sampleNumber(taHostCurrent(ctx, "high"));
        const l = ta.sampleNumber(taHostCurrent(ctx, "low"));
        const c = ta.sampleNumber(taHostCurrent(ctx, "close"));
        source = if (h != null and l != null and c != null)
            .{ .float = (h.? + l.? + c.?) / 3.0 }
        else
            taHostCurrent(ctx, "close");
    }
    const volume = taHostCurrent(ctx, "volume");
    const anchor_raw: ?Value = if (pos.len >= 2) pos[1] else named_anchor;
    const anchor: ?Value = if (anchor_raw) |a| (if (a == .na) null else a) else null;
    const stdev_raw: ?Value = if (pos.len >= 3) pos[2] else named_stdev;
    const stdev_mult: ?Value = if (stdev_raw) |s| (if (s == .na) null else s) else null;
    return ta.vwap(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        source,
        volume,
        anchor,
        stdev_mult,
        ctx.bar.time,
    );
}

fn taWad(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len == 0) {
        return ta.wad(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            taHostCurrent(ctx, "volume"),
        );
    }
    if (pos.len >= 4) {
        return ta.wad(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], pos[2], pos[3]);
    }
    return fail(ctx, call, "ta.wad() requires 0 or 4 arguments: high, low, close, volume", .{});
}

fn taWvad(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    var high: Value = undefined;
    var low: Value = undefined;
    var close: Value = undefined;
    var volume: Value = undefined;
    var period: i64 = 20;
    if (pos.len == 0) {
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
        close = taHostCurrent(ctx, "close");
        volume = taHostCurrent(ctx, "volume");
    } else if (pos.len == 1 and ta.isPeriodLike(pos[0])) {
        period = ta.periodFromValue(pos[0]) orelse
            return fail(ctx, call, "period must be integer", .{});
        high = taHostCurrent(ctx, "high");
        low = taHostCurrent(ctx, "low");
        close = taHostCurrent(ctx, "close");
        volume = taHostCurrent(ctx, "volume");
    } else if (pos.len >= 4) {
        high = pos[0];
        low = pos[1];
        close = pos[2];
        volume = pos[3];
        if (pos.len > 4) {
            period = ta.periodFromValue(pos[4]) orelse
                return fail(ctx, call, "period must be integer", .{});
        }
    } else {
        return fail(ctx, call, "ta.wvad() requires 0, 1, or 4+ arguments: [high, low, close, volume,] period", .{});
    }
    return ta.wvad(ctx.runAlloc(), &ctx.ta_store, call.id, high, low, close, volume, period);
}

fn taNviPvi(ctx: *Context, call: *const CallSite, increase: bool) EvalError!Value {
    const pos = call.positional;
    var close: Value = undefined;
    var volume: Value = undefined;
    if (pos.len == 0) {
        close = taHostCurrent(ctx, "close");
        volume = taHostCurrent(ctx, "volume");
    } else if (pos.len >= 2) {
        close = pos[0];
        volume = pos[1];
    } else {
        return fail(ctx, call, "ta.nvi() requires 0 or 2+ arguments: close, volume", .{});
    }
    return ta.nviPvi(ctx.runAlloc(), &ctx.ta_store, call.id, close, volume, increase);
}

fn taNvi(ctx: *Context, call: *const CallSite) EvalError!Value {
    return taNviPvi(ctx, call, false);
}

fn taPvi(ctx: *Context, call: *const CallSite) EvalError!Value {
    return taNviPvi(ctx, call, true);
}

fn taIii(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len == 0) {
        return ta.iii(
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
        );
    }
    if (pos.len >= 3) {
        const h = taNumberNoBool(pos[0]) orelse
            return fail(ctx, call, "high must be numeric", .{});
        const l = taNumberNoBool(pos[1]) orelse
            return fail(ctx, call, "low must be numeric", .{});
        const c = taNumberNoBool(pos[2]) orelse
            return fail(ctx, call, "close must be numeric", .{});
        return ta.iii(.{ .float = h }, .{ .float = l }, .{ .float = c });
    }
    return fail(ctx, call, "ta.iii() requires 0 or 3 arguments: high, low, close", .{});
}

fn taCorrelation(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 3) {
        return fail(ctx, call, "ta.correlation requires source1, source2, length", .{});
    }
    const length = ta.periodFromValue(pos[2]) orelse
        return fail(ctx, call, "length", .{});
    return ta.correlation(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], length);
}

fn taBeta(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 3) {
        return fail(ctx, call, "ta.beta() requires 3 arguments: series1, series2, length", .{});
    }
    const length = ta.periodFromValue(pos[2]) orelse
        return fail(ctx, call, "length must be integer", .{});
    return ta.beta(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], length);
}

fn taRSquared(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 3) {
        return fail(ctx, call, "ta.r_squared() requires 3 arguments: series1, series2, length", .{});
    }
    const length = ta.periodFromValue(pos[2]) orelse
        return fail(ctx, call, "length must be integer", .{});
    return ta.rSquared(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], length);
}

fn taKurtosis(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 2) {
        return fail(ctx, call, "ta.kurtosis() requires 2 arguments: series, period", .{});
    }
    const period = ta.periodFromValue(pos[1]) orelse
        return fail(ctx, call, "period must be integer", .{});
    return ta.kurtosis(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], period);
}

fn taSkewness(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len < 2) {
        return fail(ctx, call, "ta.skewness() requires 2 arguments: series, period", .{});
    }
    const period = ta.periodFromValue(pos[1]) orelse
        return fail(ctx, call, "period must be integer", .{});
    return ta.skewness(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], period);
}

// ---------------------------------------------------------------------------
// E9a — PYNE extension `ta.*`, first half
// ---------------------------------------------------------------------------

fn taNumOr(v: Value, default: f64) f64 {
    return taNumberNoBool(v) orelse default;
}

fn taAccelerationFactor(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.acceleration_factor")) orelse return .na;
    return ta.accelerationFactor(ctx.runAlloc(), &ctx.ta_store, call.id, call.positional[0], period);
}

fn taAdvancedBreakoutDetector(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    const lookback = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.advanced_breakout_detector")) orelse return .na;
    const out = ta.advancedBreakoutDetector(
        call.positional[0],
        call.positional[1],
        taNumOr(call.positional[2], 100.0),
        lookback,
        taNumOr(call.positional[4], 0.5),
    );
    return taTuple(ctx, &out);
}

fn taAdx(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len == 1) {
        const period = (try taRequiredInt(ctx, call, 0, &ta_length_names, "ta.adx")) orelse return .na;
        return ta.adx(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            period,
        );
    }
    if (pos.len == 2) {
        const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.adx")) orelse return .na;
        return ta.adx(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            period,
        );
    }
    if (pos.len == 4) {
        const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.adx")) orelse return .na;
        return ta.adx(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], pos[2], period);
    }
    return fail(ctx, call, "ta.adx expects length, (diLength, adxSmoothing), or high/low/close/length", .{});
}

fn taApo(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const fast = (try taRequiredInt(ctx, call, 1, &ta_fast_names, "ta.apo fast")) orelse return .na;
    const slow = (try taRequiredInt(ctx, call, 2, &ta_slow_names, "ta.apo slow")) orelse return .na;
    return ta.apo(ctx.runAlloc(), &ctx.ta_store, call.id, call.positional[0], fast, slow);
}

fn taAtrNormalized(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.atr_normalized")) orelse return .na;
    return ta.atrNormalized(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
        period,
    );
}

fn taAtrStop(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const out = ta.atrStop(call.positional[0], call.positional[1], taHostCurrent(ctx, "close"));
    return taTuple(ctx, &out);
}

fn taBbPct(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const period = (try taRequiredInt(ctx, call, 0, &ta_length_names, "ta.bb_pct")) orelse return .na;
    const mult = taNumOr(call.positional[1], 2.0);
    return ta.bbPct(ctx.runAlloc(), &ctx.ta_store, call.id, taHostCurrent(ctx, "close"), period, mult);
}

fn taBidAskImbalance(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const out = ta.bidAskImbalance(
        taNumOr(call.positional[0], 0.0),
        taNumOr(call.positional[1], 0.0),
        taNumOr(call.positional[2], 0.0),
        taNumOr(call.positional[3], 0.0),
    );
    return taTuple(ctx, &out);
}

fn taBreakevenLevel(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    const entry = (try taStrictRequired(ctx, call, 0, &ta_source_names, "ta.breakeven_level entry")) orelse return .na;
    const qty = (try taStrictRequired(ctx, call, 1, &ta_length_names, "ta.breakeven_level quantity")) orelse return .na;
    const comm = (try taStrictRequired(ctx, call, 2, &ta_mult_names, "ta.breakeven_level commission")) orelse return .na;
    const slip = (try taStrictRequired(ctx, call, 3, &ta_offset_names, "ta.breakeven_level slippage")) orelse return .na;
    const direction = (try taRequiredInt(ctx, call, 4, &ta_length_names, "ta.breakeven_level direction")) orelse return .na;
    const out = ta.breakevenLevel(entry, qty, comm, slip, direction);
    return taTuple(ctx, &out);
}

fn taBreakoutDetection(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    // PYNE's non-incremental handler tests `isinstance(arg, (int, float))`.
    // A bare series name is a `PineSeries` object there, so it takes the 0.0
    // fallback; a subscripted/scalar expression stays numeric. Reproduce that
    // split so `ta.breakout_detection(close, …)` matches PYNE exactly.
    const close_val = if (call.bareSeriesArg(0)) 0.0 else taNumOr(call.positional[0], 0.0);
    const resistance = if (call.bareSeriesArg(1)) 0.0 else taNumOr(call.positional[1], 0.0);
    const support = if (call.bareSeriesArg(2)) 0.0 else taNumOr(call.positional[2], 0.0);
    const out = ta.breakoutDetection(
        close_val,
        resistance,
        support,
    );
    return taTuple(ctx, &out);
}

fn taComovement(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const length = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.comovement")) orelse return .na;
    return ta.comovement(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        length,
    );
}

fn taContrarianSignal(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const out = ta.contrarianSignal(
        taNumOr(call.positional[0], 50.0),
        taNumOr(call.positional[1], 1.0),
        taNumOr(call.positional[2], 10.0),
    );
    return taTuple(ctx, &out);
}

fn taCorrelationFilter(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    _ = try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.correlation_filter num_signals");
    const out = ta.correlationFilter(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        taNumOr(call.positional[4], 0.7),
    );
    return taTuple(ctx, &out);
}

fn taCrowdSentiment(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return ta.crowdSentiment(call.positional[0], call.positional[1], call.positional[2]);
}

fn taCumulativeDelta(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const period = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.cumulative_delta")) orelse return .na;
    return ta.cumulativeDelta(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        period,
    );
}

fn taDivergenceDetector(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const lookback = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.divergence_detector")) orelse return .na;
    const out = ta.divergenceDetector(call.positional[0], call.positional[1], lookback);
    return taTuple(ctx, &out);
}

fn taDmi(ctx: *Context, call: *const CallSite) EvalError!Value {
    const pos = call.positional;
    if (pos.len == 2) {
        const di_len = (try taRequiredInt(ctx, call, 0, &ta_length_names, "ta.dmi diLength")) orelse return .na;
        const adx_smooth = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.dmi adxSmoothing")) orelse return .na;
        const out = try ta.dmi(
            ctx.runAlloc(),
            &ctx.ta_store,
            call.id,
            taHostCurrent(ctx, "high"),
            taHostCurrent(ctx, "low"),
            taHostCurrent(ctx, "close"),
            di_len,
            adx_smooth,
        );
        return taTuple(ctx, &out);
    }
    if (pos.len == 4) {
        const len = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.dmi length")) orelse return .na;
        if (pos[0].isStrictNa() or pos[1].isStrictNa() or pos[2].isStrictNa()) return taNaTuple(ctx, 3);
        const out = try ta.dmi(ctx.runAlloc(), &ctx.ta_store, call.id, pos[0], pos[1], pos[2], len, len);
        return taTuple(ctx, &out);
    }
    return fail(ctx, call, "ta.dmi takes (diLength, adxSmoothing) or (high, low, close, length)", .{});
}

fn taDoubleTopBottom(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const period = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.double_top_bottom")) orelse return .na;
    const out = try ta.doubleTopBottom(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        period,
    );
    return taTuple(ctx, &out);
}

fn taDrawdownRecoveryLevel(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const peak = (try taStrictRequired(ctx, call, 0, &ta_source_names, "ta.drawdown_recovery_level peak")) orelse return .na;
    const current = (try taStrictRequired(ctx, call, 1, &ta_source_names, "ta.drawdown_recovery_level current")) orelse return .na;
    const factor = (try taStrictRequired(ctx, call, 2, &ta_mult_names, "ta.drawdown_recovery_level factor")) orelse return .na;
    const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.drawdown_recovery_level period")) orelse return .na;
    const out = ta.drawdownRecoveryLevel(peak, current, factor, period);
    return taTuple(ctx, &out);
}

fn taEconomicImpactScore(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return ta.economicImpactScore(
        taNumOr(call.positional[0], 0.0),
        taNumOr(call.positional[1], 0.0),
        taNumOr(call.positional[2], 0.0),
    );
}

fn taEmaCrossSignal(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const out = try ta.emaCrossSignal(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
    );
    return taTuple(ctx, &out);
}

fn taEmploymentCycleIndicator(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return ta.employmentCycleIndicator(call.positional[0], call.positional[1], call.positional[2]);
}

fn taEmv(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const length = (try taRequiredInt(ctx, call, 0, &ta_length_names, "ta.emv")) orelse return .na;
    return ta.emv(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        taHostCurrent(ctx, "volume"),
        length,
    );
}

fn taEngulfing(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const out = try ta.engulfing(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
        call.positional[3],
    );
    return taTuple(ctx, &out);
}

fn taExpectedValue(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    return ta.expectedValue(call.positional[0], call.positional[1]);
}

fn taFearGreedIndex(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    return ta.fearGreedIndex(call.positional[0], call.positional[1], call.positional[2], call.positional[3]);
}

fn taFractal(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 1, 1)) return .na;
    const period = (try taRequiredInt(ctx, call, 0, &ta_length_names, "ta.fractal")) orelse return .na;
    const out = try ta.fractal(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "high"),
        taHostCurrent(ctx, "low"),
        period,
    );
    return taTuple(ctx, &out);
}

fn taGammaLevels(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const period = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.gamma_levels")) orelse return .na;
    const out = ta.gammaLevels(taNumOr(call.positional[0], 0.02), taNumOr(call.positional[1], 100.0), period);
    return taTuple(ctx, &out);
}

fn taGapDetector(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const out = ta.gapDetector(call.positional[0], call.positional[1], call.positional[2]);
    return taTuple(ctx, &out);
}

fn taGarmanKlass(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    return ta.garmanKlass(call.positional[0], call.positional[1], call.positional[2], call.positional[3]);
}

fn taGdpGrowthProxy(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return ta.gdpGrowthProxy(call.positional[0], call.positional[1], call.positional[2]);
}

fn taHammer(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const out = ta.hammer(call.positional[0], call.positional[1], call.positional[2], call.positional[3]);
    return taTuple(ctx, &out);
}

fn taInflationProxyIndicator(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return ta.inflationProxyIndicator(call.positional[0], call.positional[1], call.positional[2]);
}

fn taInsideBarPattern(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    return ta.insideBarPattern(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
    );
}

fn taIntelligentStrategySynthesizer(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 6, 6)) return .na;
    const out = ta.intelligentStrategySynthesizer(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        call.positional[3],
        call.positional[4],
        call.positional[5],
    );
    return taTuple(ctx, &out);
}

fn taKellyCriterion(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return ta.kellyCriterion(call.positional[0], call.positional[1], call.positional[2]);
}

fn taKlinger(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 6, 6)) return .na;
    const fast = (try taRequiredInt(ctx, call, 4, &ta_fast_names, "ta.klinger fast")) orelse return .na;
    const slow = (try taRequiredInt(ctx, call, 5, &ta_slow_names, "ta.klinger slow")) orelse return .na;
    return ta.klinger(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[2],
        call.positional[3],
        fast,
        slow,
    );
}

fn taLiquidityScore(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.liquidity_score")) orelse return .na;
    return ta.liquidityScore(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
        period,
    );
}

fn taMacdSignal(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    return ta.macdSignal(call.positional[0], call.positional[1]);
}

fn taMarketCondition(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const sma_period = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.market_condition sma_period")) orelse return .na;
    const stdev_period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.market_condition stdev_period")) orelse return .na;
    return ta.marketCondition(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        sma_period,
        stdev_period,
    );
}

// ---------------------------------------------------------------------------
// E9b — remaining PYNE extension `ta.*`
// ---------------------------------------------------------------------------

fn taMax(ctx: *Context, call: *const CallSite) EvalError!Value {
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    if (call.positional.len <= 1 and named_length == null) {
        const source = taArgOrNamed(call, 0, &ta_source_names) orelse
            return fail(ctx, call, "ta.max requires a source series", .{});
        return ta.unaryMax(ctx.runAlloc(), &ctx.ta_store, call.id, source, true);
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.max")) orelse return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.max")) orelse return .na;
    return ta.highest(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taMin(ctx: *Context, call: *const CallSite) EvalError!Value {
    const named_length = taArgOrNamed(call, std.math.maxInt(usize), &ta_length_names);
    if (call.positional.len <= 1 and named_length == null) {
        const source = taArgOrNamed(call, 0, &ta_source_names) orelse
            return fail(ctx, call, "ta.min requires a source series", .{});
        return ta.unaryMax(ctx.runAlloc(), &ctx.ta_store, call.id, source, false);
    }
    const source = (try taRequireSource(ctx, call, 0, &ta_source_names, "ta.min")) orelse return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.min")) orelse return .na;
    return ta.lowest(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taParkinson(ctx: *Context, call: *const CallSite) EvalError!Value {
    const high = taArgOrNamed(call, 0, &ta_high_names) orelse
        return fail(ctx, call, "ta.parkinson() requires 2 arguments: high, low", .{});
    const low = taArgOrNamed(call, 1, &ta_low_names) orelse
        return fail(ctx, call, "ta.parkinson() requires 2 arguments: high, low", .{});
    // PYNE's handler only treats a Python `list` as a series; a `PineSeries`
    // (the shape a bare series-backed name has) is wrapped in a one-element
    // list whose last sample is not numeric, so the result is `na`.
    if (taArgIsSeries(call, 0, &ta_high_names) or taArgIsSeries(call, 1, &ta_low_names)) return .na;
    return ta.parkinson(high, low);
}

fn taRci(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const source = call.positional[0];
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.rci")) orelse return .na;
    if (period < 2) return fail(ctx, call, "ta.rci length must be at least 2", .{});
    return ta.rci(ctx.runAlloc(), &ctx.ta_store, call.id, source, period);
}

fn taSmaWeighted(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 3)) return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.sma_weighted")) orelse return .na;
    const weight_type: u8 = if (call.positional.len > 2)
        switch (call.positional[2]) {
            .string => |s| if (std.mem.eql(u8, s, "quadratic")) 1 else if (std.mem.eql(u8, s, "sqrt")) 2 else 0,
            else => 0,
        }
    else
        0;
    return ta.smaWeighted(ctx.runAlloc(), &ctx.ta_store, call.id, call.positional[0], period, weight_type);
}

fn taStochSmooth(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 6, 6)) return .na;
    const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.stoch_smooth period")) orelse return .na;
    const smooth_k = (try taRequiredInt(ctx, call, 4, &ta_length_names, "ta.stoch_smooth smooth_k")) orelse return .na;
    const smooth_d = (try taRequiredInt(ctx, call, 5, &ta_length_names, "ta.stoch_smooth smooth_d")) orelse return .na;
    return ta.stochSmooth(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
        period,
        smooth_k,
        smooth_d,
    );
}

fn taStochRsi(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const rsi_length = (try taRequiredInt(ctx, call, 0, &ta_length_names, "ta.stochrsi rsi_length")) orelse return .na;
    const stoch_length = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.stochrsi stoch_length")) orelse return .na;
    const out = try ta.stochRsi(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        taHostCurrent(ctx, "close"),
        rsi_length,
        stoch_length,
    );
    return taTuple(ctx, &out);
}

fn taZigzag(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const out = try ta.zigzag(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
    );
    return taTuple(ctx, &out);
}

fn taVolatilityRegime(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.volatility_regime")) orelse return .na;
    return ta.volatilityRegime(ctx.runAlloc(), &ctx.ta_store, call.id, call.positional[0], period);
}

fn taMomentumFilter(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const period = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.momentum_filter")) orelse return .na;
    return ta.momentumFilter(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        period,
    );
}

fn taMeanReversionScore(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.mean_reversion_score")) orelse return .na;
    return ta.meanReversionScore(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
        period,
    );
}

fn taOrderFlowImbalance(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    const period = (try taRequiredInt(ctx, call, 4, &ta_length_names, "ta.order_flow_imbalance")) orelse return .na;
    return ta.orderFlowImbalance(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
        call.positional[3],
        period,
    );
}

fn taVolumeThrust(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    return ta.volumeThrust(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        call.positional[2],
        taNumOr(call.positional[3], 0.3),
    );
}

fn taVolumeMomentum(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.volume_momentum")) orelse return .na;
    return ta.volumeMomentum(ctx.runAlloc(), &ctx.ta_store, call.id, call.positional[0], period);
}

fn taVolumeWeightedMomentum(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const length = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.volume_weighted_momentum")) orelse return .na;
    return ta.volumeWeightedMomentum(
        ctx.runAlloc(),
        &ctx.ta_store,
        call.id,
        call.positional[0],
        call.positional[1],
        length,
    );
}

fn taRsiDivergence(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    const period = (try taRequiredInt(ctx, call, 1, &ta_length_names, "ta.rsi_divergence")) orelse return .na;
    return ta.rsiDivergence(ctx.runAlloc(), &ctx.ta_store, call.id, call.positional[0], period);
}

const ta_oversold_names = [_][]const u8{ "oversold", "oversold_level" };
const ta_overbought_names = [_][]const u8{ "overbought", "overbought_level" };

fn taRsiOversoldOverbought(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const oversold = (try taRequiredInt(ctx, call, 1, &ta_oversold_names, "ta.rsi_oversold_overbought oversold")) orelse return .na;
    const overbought = (try taRequiredInt(ctx, call, 2, &ta_overbought_names, "ta.rsi_oversold_overbought overbought")) orelse return .na;
    const out = ta.rsiOversoldOverbought(call.positional[0], oversold, overbought);
    return taTuple(ctx, &out);
}

fn taMarketStructurePivot(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.market_structure_pivot period")) orelse return .na;
    const mode = (try taRequiredInt(ctx, call, 4, &ta_length_names, "ta.market_structure_pivot mode")) orelse return .na;
    const out = ta.marketStructurePivot(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        period,
        mode,
    );
    return taTuple(ctx, &out);
}

fn taMarketTimingIndex(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const trend = (try taRequireFloat(ctx, call, 0, &ta_source_names, "ta.market_timing_index trend")) orelse return .na;
    const momentum = (try taRequireFloat(ctx, call, 1, &ta_source_names, "ta.market_timing_index momentum")) orelse return .na;
    const volatility = (try taRequireFloat(ctx, call, 2, &ta_source_names, "ta.market_timing_index volatility")) orelse return .na;
    const sentiment = (try taRequireFloat(ctx, call, 3, &ta_source_names, "ta.market_timing_index sentiment")) orelse return .na;
    const out = ta.marketTimingIndex(trend, momentum, volatility, sentiment);
    return taTuple(ctx, &out);
}

fn taMeanReversionEntry(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    _ = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.mean_reversion_entry period")) orelse return .na;
    const out = ta.meanReversionEntry(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        taNumOr(call.positional[4], 0.0),
    );
    return taTuple(ctx, &out);
}

fn taMomentumDivergence(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const out = ta.momentumDivergence(call.positional[0], call.positional[1], call.positional[2]);
    return taTuple(ctx, &out);
}

fn taMultiTimeframeSignal(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 6, 6)) return .na;
    const out = ta.multiTimeframeSignal(
        taNumOr(call.positional[0], 0.0),
        taNumOr(call.positional[1], 0.0),
        taNumOr(call.positional[2], 0.0),
        taNumOr(call.positional[3], 0.33),
        taNumOr(call.positional[4], 0.33),
        taNumOr(call.positional[5], 0.34),
    );
    return taTuple(ctx, &out);
}

fn taOptimalEntryZone(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    _ = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.optimal_entry_zone period")) orelse return .na;
    var out: [7]Value = undefined;
    const n = ta.optimalEntryZone(call.positional[0], call.positional[1], call.positional[2], &out);
    return taTuple(ctx, out[0..n]);
}

fn taPositionSizing(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    return .{ .float = ta.positionSizing(
        taNumOr(call.positional[0], 10000.0),
        taNumOr(call.positional[1], 0.01),
        taNumOr(call.positional[2], 100.0),
        taNumOr(call.positional[3], 95.0),
    ) };
}

fn taPositionSizingScore(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const risk = (try taRequireFloat(ctx, call, 0, &ta_source_names, "ta.position_sizing_score risk")) orelse return .na;
    const volatility = (try taRequireFloat(ctx, call, 1, &ta_source_names, "ta.position_sizing_score volatility")) orelse return .na;
    const conviction = (try taRequireFloat(ctx, call, 2, &ta_source_names, "ta.position_sizing_score conviction")) orelse return .na;
    const corr = (try taRequireFloat(ctx, call, 3, &ta_source_names, "ta.position_sizing_score correlation")) orelse return .na;
    const out = ta.positionSizingScore(risk, volatility, conviction, corr);
    return taTuple(ctx, &out);
}

fn taProbabilityOfMovement(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const period = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.probability_of_movement period")) orelse return .na;
    return .{ .float = ta.probabilityOfMovement(
        taNumOr(call.positional[0], 100.0),
        taNumOr(call.positional[1], 100.0),
        taNumOr(call.positional[2], 1.0),
        period,
    ) };
}

fn taPullbackBounceLevel(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    const trend_dir = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.pullback_bounce_level trend_direction")) orelse return .na;
    const lookback = (try taRequiredInt(ctx, call, 4, &ta_length_names, "ta.pullback_bounce_level lookback")) orelse return .na;
    const out = ta.pullbackBounceLevel(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        trend_dir,
        lookback,
    );
    return taTuple(ctx, &out);
}

fn taRegimeAdaptiveSignal(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const strength = (try taRequireFloat(ctx, call, 0, &ta_source_names, "ta.regime_adaptive_signal strength")) orelse return .na;
    const vol_regime = switch (call.positional[1]) {
        .string => |s| s,
        else => return fail(ctx, call, "ta.regime_adaptive_signal volatility_regime must be a string", .{}),
    };
    const trend_regime = switch (call.positional[2]) {
        .string => |s| s,
        else => return fail(ctx, call, "ta.regime_adaptive_signal trend_regime must be a string", .{}),
    };
    _ = (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.regime_adaptive_signal period")) orelse return .na;
    const out = ta.regimeAdaptiveSignal(strength, vol_regime, trend_regime);
    return taTuple(ctx, &out);
}

fn taRiskRewardAsymmetry(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const entry = (try taRequireFloat(ctx, call, 0, &ta_source_names, "ta.risk_reward_asymmetry entry")) orelse return .na;
    const stop = (try taRequireFloat(ctx, call, 1, &ta_source_names, "ta.risk_reward_asymmetry stop")) orelse return .na;
    const target = (try taRequireFloat(ctx, call, 2, &ta_source_names, "ta.risk_reward_asymmetry target")) orelse return .na;
    const win_rate = (try taRequireFloat(ctx, call, 3, &ta_source_names, "ta.risk_reward_asymmetry win_rate")) orelse return .na;
    const out = ta.riskRewardAsymmetry(entry, stop, target, win_rate);
    return taTuple(ctx, &out);
}

fn taRiskRewardRatio(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return ta.riskRewardRatio(call.positional[0], call.positional[1], call.positional[2]);
}

fn taSignalConfluence(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len < 1) {
        return fail(ctx, call, "ta.signal_confluence() requires 1 argument", .{});
    }
    const out = ta.signalConfluence();
    return taTuple(ctx, &out);
}

fn taSpreadAnalysis(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    const period = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.spread_analysis period")) orelse return .na;
    const out = ta.spreadAnalysis(call.positional[0], call.positional[1], period);
    return taTuple(ctx, &out);
}

fn taStrategyScore(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const ema_cross = switch (call.positional[2]) {
        .bool => |b| b,
        else => false,
    };
    return .{ .float = ta.strategyScore(
        taNumOr(call.positional[0], 50.0),
        taNumOr(call.positional[1], 0.0),
        ema_cross,
        taNumOr(call.positional[3], 50.0),
    ) };
}

fn taTrailingExitLevel(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 5, 5)) return .na;
    const entry = (try taRequireFloat(ctx, call, 0, &ta_source_names, "ta.trailing_exit_level entry")) orelse return .na;
    const current = (try taRequireFloat(ctx, call, 1, &ta_source_names, "ta.trailing_exit_level current")) orelse return .na;
    const atr_value = (try taRequireFloat(ctx, call, 2, &ta_source_names, "ta.trailing_exit_level atr")) orelse return .na;
    const mult = (try taRequireFloat(ctx, call, 3, &ta_source_names, "ta.trailing_exit_level multiplier")) orelse return .na;
    _ = (try taRequireFloat(ctx, call, 4, &ta_source_names, "ta.trailing_exit_level step")) orelse return .na;
    const out = ta.trailingExitLevel(entry, current, atr_value, mult);
    return taTuple(ctx, &out);
}

fn taTrendConfirmationScore(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 6, 6)) return .na;
    return .{ .float = ta.trendConfirmationScore(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        call.positional[3],
        call.positional[4],
    ) };
}

fn taTrendStrength(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return .{ .float = ta.trendStrength(
        taNumOr(call.positional[1], 20.0),
        taNumOr(call.positional[2], 50.0),
    ) };
}

fn taVoi(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    return .{ .float = ta.voi(
        taNumOr(call.positional[0], 0.0),
        taNumOr(call.positional[1], 0.0),
    ) };
}

fn taVolatilityRegimeScore(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    const out = ta.volatilityRegimeScore(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        taNumOr(call.positional[3], 50.0),
    );
    return taTuple(ctx, &out);
}

fn taVolumeProfileHigh(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 2, 2)) return .na;
    return .{ .float = ta.volumeProfileHigh(call.positional[0], call.positional[1]) };
}

fn taVolumeProfileLow(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 4)) return .na;
    const period = (try taRequiredInt(ctx, call, 2, &ta_length_names, "ta.volume_profile_low period")) orelse return .na;
    const levels = if (call.positional.len > 3)
        (try taRequiredInt(ctx, call, 3, &ta_length_names, "ta.volume_profile_low levels")) orelse return .na
    else
        10;
    return .{ .float = ta.volumeProfileLow(call.positional[0], call.positional[1], period, levels) };
}

fn taMaxLossLevel(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 3, 3)) return .na;
    return .{ .float = ta.maxLossLevel(call.positional[0], call.positional[1], call.positional[2]) };
}

fn taProfitLockLevel(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    return .{ .float = ta.profitLockLevel(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        call.positional[3],
    ) };
}

fn taSmartMoneyFlow(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call, 4, 4)) return .na;
    return .{ .float = ta.smartMoneyFlow(
        call.positional[0],
        call.positional[1],
        call.positional[2],
        call.positional[3],
    ) };
}

fn taPivotPointLevels(ctx: *Context, call: *const CallSite) EvalError!Value {
    if (call.positional.len == 0) {
        return fail(ctx, call, "ta.pivot_point_levels() requires type+anchor or high, low, close", .{});
    }
    if (std.meta.activeTag(call.positional[0]) == .string) {
        const ptype = call.positional[0].string;
        const high = ta.sampleNumber(taHostCurrent(ctx, "high")) orelse return array_mod.empty(ctx);
        const low = ta.sampleNumber(taHostCurrent(ctx, "low")) orelse return array_mod.empty(ctx);
        const close = ta.sampleNumber(taHostCurrent(ctx, "close")) orelse return array_mod.empty(ctx);
        var levels: [9]f64 = undefined;
        const n = ta.pivotLevelsForType(ptype, high, low, close, &levels);
        const vals = try ctx.runAlloc().alloc(Value, n);
        for (vals, 0..) |*v, i| v.* = .{ .float = levels[i] };
        return array_mod.fromValues(ctx, vals);
    }
    if (call.positional.len < 3) {
        return fail(ctx, call, "ta.pivot_point_levels() requires type+anchor or high, low, close", .{});
    }
    const high = ta.sampleNumber(call.positional[0]) orelse return .na;
    const low = ta.sampleNumber(call.positional[1]) orelse return .na;
    const close = ta.sampleNumber(call.positional[2]) orelse return .na;
    const traditional = if (call.positional.len > 3) call.positional[3].pythonTruthy() else true;
    const out = ta.pivotPointLevelsLegacy(high, low, close, traditional);
    return taTuple(ctx, &out);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const parser = @import("parser.zig");

const OneRun = struct {
    parsed: parser.ParseResult,
    result: eval.Result,
};

fn runOne(alloc: std.mem.Allocator, source: []const u8) !OneRun {
    var parsed = try parser.parse(alloc, source);
    errdefer parsed.deinit();
    if (parsed.diagnostics.len != 0) {
        std.debug.print("parse diagnostics for {s}:\n", .{source});
        for (parsed.diagnostics) |diag| {
            std.debug.print("  {s}\n", .{diag.message});
        }
    }
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    var registry = BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try registerAll(&registry, alloc);
    const bars = [_]eval.Bar{.{ .open = 1, .high = 2, .low = 0, .close = 1, .volume = 1, .time = 0, .bar_index = 0 }};
    const result = try eval.evalBarsWithOptions(alloc, parsed.script, &bars, &registry, .{});
    return .{ .parsed = parsed, .result = result };
}

test "builtins: registerAll registers exactly the landed-wave inventory" {
    var registry = BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registerAll(&registry, testing.allocator);
    try testing.expectEqual(registered_names.len, registry.entries.count());
    for (registered_names) |name| {
        try testing.expect(registry.get(name) != null);
    }
    // Names outside the landed waves must stay unregistered.
    for ([_][]const u8{
        "math.pi",
    }) |name| {
        try testing.expect(registry.get(name) == null);
    }
}

test "builtins: math.abs matches PYNE coercions" {
    const cases = [_]struct { src: []const u8, want: Value }{
        .{ .src = "math.abs(-5)", .want = .{ .float = 5.0 } },
        .{ .src = "math.abs(-3.5)", .want = .{ .float = 3.5 } },
        .{ .src = "math.abs(na)", .want = .na },
        .{ .src = "math.abs(true)", .want = .{ .float = 1.0 } },
        .{ .src = "math.abs('123')", .want = .{ .float = 123.0 } },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(Value.eql(case.want, run.result.output.values[0]));
    }
}

test "builtins: math.max/min/avg follow PYNE na rules" {
    const cases = [_]struct { src: []const u8, want: Value }{
        .{ .src = "math.max(1, 2, 3)", .want = .{ .float = 3.0 } },
        .{ .src = "math.max(1, na)", .want = .na },
        .{ .src = "math.max()", .want = .na },
        .{ .src = "math.min(3, 1, 2)", .want = .{ .float = 1.0 } },
        .{ .src = "math.min()", .want = .na },
        .{ .src = "math.avg(1, 2, 3, 4)", .want = .{ .float = 2.5 } },
        .{ .src = "math.avg(1, na, 3)", .want = .na },
        .{ .src = "math.avg(2.5)", .want = .{ .float = 2.5 } },
        .{ .src = "math.avg([1, 2, 3])", .want = .{ .float = 2.0 } },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(Value.eql(case.want, run.result.output.values[0]));
    }
}

test "builtins: math.round uses Python banker's rounding" {
    const cases = [_]struct { src: []const u8, want: Value }{
        .{ .src = "math.round(1.4)", .want = .{ .int = 1 } },
        .{ .src = "math.round(1.5)", .want = .{ .int = 2 } },
        .{ .src = "math.round(2.5)", .want = .{ .int = 2 } },
        .{ .src = "math.round(3.5)", .want = .{ .int = 4 } },
        .{ .src = "math.round(-1.5)", .want = .{ .int = -2 } },
        .{ .src = "math.round(10.5)", .want = .{ .int = 10 } },
        .{ .src = "math.round(7)", .want = .{ .int = 7 } },
        .{ .src = "math.round(2.675, 2)", .want = .{ .float = 2.67 } },
        .{ .src = "math.round(1.5, 1)", .want = .{ .float = 1.5 } },
        .{ .src = "math.round(1.005, 2)", .want = .{ .float = 1.0 } },
        .{ .src = "math.round(2.5, 0)", .want = .{ .float = 2.0 } },
        .{ .src = "math.round(2.5, na)", .want = .{ .float = 2.0 } },
        .{ .src = "math.round(0.125, 2)", .want = .{ .float = 0.12 } },
        .{ .src = "math.round(0.375, 2)", .want = .{ .float = 0.38 } },
        .{ .src = "math.round(1234.5, -1)", .want = .{ .float = 1230.0 } },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(Value.eql(case.want, run.result.output.values[0]));
    }
}

test "builtins: math domain/overflow paths are na, not panics" {
    const cases = [_]struct { src: []const u8, want: Value, diagnostic: bool }{
        .{ .src = "math.sqrt(-1)", .want = .na, .diagnostic = false },
        .{ .src = "math.log(0)", .want = .na, .diagnostic = false },
        .{ .src = "math.log(2, 1)", .want = .na, .diagnostic = false },
        .{ .src = "math.exp(1000)", .want = .na, .diagnostic = false },
        .{ .src = "math.asin(2)", .want = .na, .diagnostic = false },
        .{ .src = "math.acos(-2)", .want = .na, .diagnostic = false },
        .{ .src = "math.pow(-1, 0.5)", .want = .na, .diagnostic = true },
        .{ .src = "math.pow(2, 1024)", .want = .na, .diagnostic = true },
        .{ .src = "math.floor(1e400)", .want = .na, .diagnostic = true },
        .{ .src = "math.round(1e400)", .want = .na, .diagnostic = true },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(Value.eql(case.want, run.result.output.values[0]));
        try testing.expectEqual(@as(usize, if (case.diagnostic) 1 else 0), run.result.output.diagnostics.len);
    }
}

test "builtins: math.sum supports PYNE series and array forms" {
    var parsed = try @import("parser.zig").parse(testing.allocator, "math.sum(close, 2)");
    defer parsed.deinit();
    var registry = BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registerAll(&registry, testing.allocator);
    const bars = [_]eval.Bar{
        .{ .close = 1, .time = 0, .bar_index = 0 },
        .{ .close = 2, .time = 1, .bar_index = 1 },
        .{ .close = 3, .time = 2, .bar_index = 2 },
    };
    var result = try eval.evalBarsWithOptions(testing.allocator, parsed.script, &bars, &registry, .{});
    defer result.deinit();
    try testing.expectEqual(@as(usize, 3), result.output.values.len);
    try testing.expect(result.output.values[0].isStrictNa());
    try testing.expect(Value.eql(.{ .float = 3.0 }, result.output.values[1]));
    try testing.expect(Value.eql(.{ .float = 5.0 }, result.output.values[2]));
    try testing.expectEqual(@as(usize, 0), result.output.diagnostics.len);

    const cases = [_]struct { src: []const u8, want: Value }{
        .{ .src = "math.sum([1, 2, 3])", .want = .{ .float = 6.0 } },
        .{ .src = "math.sum([1, 2, 3], 2)", .want = .{ .float = 5.0 } },
        .{ .src = "math.sum(5, 1)", .want = .{ .float = 5.0 } },
        .{ .src = "math.sum(5, 2)", .want = .na },
        .{ .src = "math.sum(1, 2, 3)", .want = .na },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(Value.eql(case.want, run.result.output.values[0]));
    }
}

test "builtins: math.random is deterministic and range-correct" {
    var registry = BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registerAll(&registry, testing.allocator);

    // Pin the exact first SplitMix64 draw for seed 42 so an algorithm change
    // cannot slip through as "still deterministic".
    var state: u64 = 42;
    state +%= 0x9E37_79B9_7F4A_7C15;
    var z = state;
    z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
    z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
    z ^= z >> 31;
    const first_draw = @as(f64, @floatFromInt(z >> 11)) * (1.0 / 9007199254740992.0);

    const cases = [_]struct { src: []const u8, want: ?f64 }{
        .{ .src = "math.random()", .want = first_draw },
        .{ .src = "math.random(10)", .want = 10.0 * first_draw },
        .{ .src = "math.random(5, 6)", .want = 5.0 + (6.0 - 5.0) * first_draw },
        .{ .src = "math.random(na, 1)", .want = null },
        .{ .src = "math.random(0, 1, 99)", .want = first_draw }, // extras ignored (PYNE)
    };
    for (cases) |case| {
        var parsed = try parser.parse(testing.allocator, case.src);
        defer parsed.deinit();
        const bars = [_]eval.Bar{.{ .time = 0, .bar_index = 0 }};
        var first = try eval.evalBarsWithOptions(testing.allocator, parsed.script, &bars, &registry, .{ .random_seed = 42 });
        defer first.deinit();
        var second = try eval.evalBarsWithOptions(testing.allocator, parsed.script, &bars, &registry, .{ .random_seed = 42 });
        defer second.deinit();
        try testing.expect(Value.eql(first.output.values[0], second.output.values[0]));
        if (case.want) |want| {
            try testing.expect(first.output.values[0] == .float);
            try testing.expectEqual(want, first.output.values[0].float);
        } else {
            try testing.expect(first.output.values[0].isStrictNa());
        }
    }
}

test "builtins: iff and string match PYNE's bare casts" {
    const iff_cases = [_]struct { src: []const u8, want: Value }{
        .{ .src = "iff(true, 1, 2)", .want = .{ .int = 1 } },
        .{ .src = "iff(false, 1, 2)", .want = .{ .int = 2 } },
        .{ .src = "iff(na, 1, 2)", .want = .na },
        .{ .src = "iff(0, 1, 2)", .want = .{ .int = 2 } },
        .{ .src = "iff(true, 1, 2, 3)", .want = .{ .int = 1 } },
    };
    for (iff_cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(Value.eql(case.want, run.result.output.values[0]));
    }

    const string_cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "string(42)", .want = "42" },
        .{ .src = "string(1.5)", .want = "1.5" },
        .{ .src = "string(2.0)", .want = "2.0" },
        .{ .src = "string(1e16)", .want = "1e+16" },
        .{ .src = "string(true)", .want = "true" },
        .{ .src = "string(false)", .want = "false" },
        .{ .src = "string(na)", .want = "na" },
        .{ .src = "string(#ff0000)", .want = "#ff0000" },
        .{ .src = "string('abc')", .want = "abc" },
    };
    for (string_cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(run.result.output.values[0] == .string);
        try testing.expectEqualStrings(case.want, run.result.output.values[0].string);
    }
}

test "builtins: runtime.error records one diagnostic and returns na" {
    var run = try runOne(testing.allocator, "runtime.error('boom {0}', 1)");
    defer run.result.deinit();
    defer run.parsed.deinit();
    try testing.expect(run.result.output.values[0].isStrictNa());
    try testing.expectEqual(@as(usize, 1), run.result.output.diagnostics.len);
    try testing.expectEqualStrings("boom 1", run.result.output.diagnostics[0].message);
}

test "builtins: PYNE-unsupported rows are pinned by unit tests" {
    // The TSV marks these `unsupported_by_pyne` (PYNE raises); the engine's
    // policy is one diagnostic plus na, so they are pinned here, not golden.
    const cases = [_][]const u8{
        "math.avg()",
        "math.sum(1, 2, 3)",
        "math.sum(1, 2.5, 3)",
        "math.pow(-1, 0.5)",
    };
    for (cases) |src| {
        var run = try runOne(testing.allocator, src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(run.result.output.values[0].isStrictNa());
        try testing.expectEqual(@as(usize, 1), run.result.output.diagnostics.len);
    }
}

test "builtins: constants are values, not registry entries" {
    const cases = [_]struct { src: []const u8, want: f64 }{
        .{ .src = "math.pi", .want = std.math.pi },
        .{ .src = "math.e", .want = std.math.e },
        .{ .src = "math.phi", .want = 1.618033988749895 },
        .{ .src = "math.rphi", .want = 0.6180339887498948 },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(run.result.output.values[0] == .float);
        try testing.expectEqual(case.want, run.result.output.values[0].float);
    }
}

test "builtins: color constants and named values resolve" {
    // PYNE context constants win for these ten: the attribute form is a
    // six-digit string, while the call form returns the dispatch-map Color.
    const context_cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "color.red", .want = "#F23645" },
        .{ .src = "color.green", .want = "#22AB94" },
        .{ .src = "color.gray", .want = "#787B86" },
    };
    for (context_cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        const got = run.result.output.values[0];
        try testing.expect(got == .string);
        try testing.expectEqualStrings(case.want, got.string);
    }
    var call_form = try runOne(testing.allocator, "color.red()");
    defer call_form.result.deinit();
    defer call_form.parsed.deinit();
    try testing.expect(call_form.result.output.values[0] == .color);
    try testing.expectEqualStrings("#F23645FF", call_form.result.output.values[0].color);

    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "color.aqua", .want = "#00BCD4FF" },
        .{ .src = "color.grey", .want = "#787B86FF" },
        .{ .src = "color.new(color.red)", .want = "#F23645FF" },
        .{ .src = "color.new('#112233')", .want = "#112233FF" },
        .{ .src = "color.new('#112233', 50)", .want = "#1122337F" },
        .{ .src = "color.rgb(1, 2, 3)", .want = "#010203FF" },
        .{ .src = "color.rgb(1, 2, 3, 50)", .want = "#01020380" },
        .{ .src = "color.new(color.red, 25)", .want = "#F23645BF" },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        const got = run.result.output.values[0];
        try testing.expect(got == .color);
        try testing.expectEqualStrings(case.want, got.color);
    }
    // color.new() / color.new(na) are Pine `na`.
    for ([_][]const u8{ "color.new()", "color.new(na)", "color.new(na, 10)", "color.new(1e400 - 1e400)" }) |src| {
        var run = try runOne(testing.allocator, src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expect(run.result.output.values[0].isStrictNa());
    }
    // Channel accessors accept literals, named colors, and constructed colors.
    const int_cases = [_]struct { src: []const u8, want: i64 }{
        .{ .src = "color.r('#112233')", .want = 0x11 },
        .{ .src = "color.g('#112233')", .want = 0x22 },
        .{ .src = "color.b('#112233')", .want = 0x33 },
        .{ .src = "color.t(color.rgb(1, 2, 3, 50))", .want = 49 },
        .{ .src = "color.r(color.green)", .want = 0x22 },
    };
    for (int_cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(run.result.output.values[0] == .int);
        try testing.expectEqual(case.want, run.result.output.values[0].int);
    }
}

test "builtins: str.split covers PYNE whitespace/separator/char forms" {
    const cases = [_]struct { src: []const u8, want: []const []const u8 }{
        .{ .src = "str.split('a b  c')", .want = &.{ "a", "b", "c" } },
        .{ .src = "str.split('a,b', ',')", .want = &.{ "a", "b" } },
        .{ .src = "str.split('a,,b', ',')", .want = &.{ "a", "", "b" } },
        .{ .src = "str.split('', ',')", .want = &.{""} },
        .{ .src = "str.split('abc', '')", .want = &.{ "a", "b", "c" } },
        .{ .src = "str.split(na, ',')", .want = &.{""} },
        .{ .src = "str.split('  ') ", .want = &.{} },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        const got = run.result.output.values[0];
        try testing.expect(got == .tuple);
        try testing.expectEqual(case.want.len, got.tuple.len);
        for (case.want, got.tuple) |want, item| {
            try testing.expect(item == .string);
            try testing.expectEqualStrings(want, item.string);
        }
    }
}

test "builtins: str.match is literal-only with a diagnostic on regex syntax" {
    var hit = try runOne(testing.allocator, "str.match('hello world', 'world')");
    defer hit.result.deinit();
    defer hit.parsed.deinit();
    try testing.expectEqualStrings("world", hit.result.output.values[0].string);

    var miss = try runOne(testing.allocator, "str.match('hello', 'z')");
    defer miss.result.deinit();
    defer miss.parsed.deinit();
    try testing.expect(miss.result.output.values[0].isStrictNa());

    var regex = try runOne(testing.allocator, "str.match('hello world', 'w.rld')");
    defer regex.result.deinit();
    defer regex.parsed.deinit();
    try testing.expect(regex.result.output.values[0].isStrictNa());
    try testing.expectEqual(@as(usize, 1), regex.result.output.diagnostics.len);
}

test "builtins: str.format number/integer placeholders and escapes" {
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "str.format('{0,number,#.##}', 2.675)", .want = "2.67" },
        .{ .src = "str.format('{0,number}', 1234.5)", .want = "1234.5" },
        .{ .src = "str.format('{0,integer}', 2.9)", .want = "2" },
        .{ .src = "str.format('{0,number,#####}', 12.9)", .want = "12" },
        .{ .src = "str.format('{}', 'x')", .want = "{}" },
        .{ .src = "str.format('{x}', 'y')", .want = "{x}" },
        .{ .src = "str.format('{2}', 'a', 'b')", .want = "" },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(run.result.output.values[0] == .string);
        try testing.expectEqualStrings(case.want, run.result.output.values[0].string);
    }
}

test "builtins: str.tostring keeps PYNE color text and format patterns" {
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "str.tostring(#ff0000)", .want = "#ff0000" },
        .{ .src = "str.tostring(color.red)", .want = "#F23645" },
        .{ .src = "str.tostring(1234.5, '#,###.##')", .want = "1,234.5" },
        .{ .src = "str.tostring(2.5, '0.00')", .want = "2.50" },
        .{ .src = "str.tostring(2.675, '#.##')", .want = "2.67" },
        .{ .src = "str.tostring(0.125, '#.##%')", .want = "0.12%" },
        .{ .src = "str.tostring(999.5)", .want = "999.5" },
        .{ .src = "str.tostring(1234.5, 'volume')", .want = "1.234K" },
        .{ .src = "str.tostring(1234567.891, '.2e')", .want = "1.23e+06" },
        .{ .src = "str.tostring(0.125, '%')", .want = "12.500000%" },
        .{ .src = "str.tostring(1e16)", .want = "1e+16" },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(run.result.output.values[0] == .string);
        try testing.expectEqualStrings(case.want, run.result.output.values[0].string);
    }
}

test "builtins: str.format_time honours UTC and fixed offsets" {
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "str.format_time(0)", .want = "1970-01-01T00:00:00Z" },
        .{ .src = "str.format_time(0, 'yyyy-MM-dd', 'UTC+2')", .want = "1970-01-01" },
        .{ .src = "str.format_time(0, 'HH:mm', 'UTC+2')", .want = "02:00" },
        // PYNE rejects a non-GMT/UTC prefix after stripping and falls back to UTC.
        .{ .src = "str.format_time(0, 'zzz', 'Etc/GMT+5')", .want = "UTC" },
        .{ .src = "str.format_time(1700000000, 'HH:mm')", .want = "22:13" },
        .{ .src = "str.format_time(0, 'yy')", .want = "70" },
        // PYNE applies replacements sequentially; month names are corrupted
        // by the later single-letter tokens. Reproduced deliberately.
        .{ .src = "str.format_time(0, 'MMMM')", .want = "JAMnuAMry" },
        .{ .src = "str.format_time(0, 'MMM')", .want = "JAMn" },
        .{ .src = "str.format_time(na)", .want = "NaN" },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(run.result.output.values[0] == .string);
        try testing.expectEqualStrings(case.want, run.result.output.values[0].string);
    }
}

test "builtins: syminfo.prefix/ticker and the timeframe adapter" {
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "syminfo.prefix + '|' + syminfo.ticker", .want = "|AAPL" },
        .{ .src = "syminfo.prefix() + '|' + syminfo.ticker()", .want = "|AAPL" },
        .{ .src = "syminfo.prefix('NASDAQ:AAPL')", .want = "NASDAQ" },
        .{ .src = "syminfo.ticker('NASDAQ:AAPL')", .want = "AAPL" },
        .{ .src = "syminfo.prefix('AAPL')", .want = "" },
        .{ .src = "syminfo.ticker('AAPL')", .want = "AAPL" },
        .{ .src = "syminfo.prefix('NYSE:BRK:B')", .want = "NYSE" },
        .{ .src = "syminfo.ticker('NYSE:BRK:B')", .want = "BRK:B" },
        .{ .src = "syminfo.prefix(tickerid='NASDAQ:AAPL')", .want = "NASDAQ" },
        .{ .src = "syminfo.ticker(symbol='NASDAQ:AAPL')", .want = "AAPL" },
        .{ .src = "timeframe.period", .want = "D" },
        .{ .src = "timeframe.from_seconds(3600)", .want = "1H" },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(run.result.output.values[0] == .string);
        try testing.expectEqualStrings(case.want, run.result.output.values[0].string);
    }
}

test "builtins: input.* defaults, named args, and source sampling" {
    const cases = [_]struct { src: []const u8, want: Value }{
        .{ .src = "input(5)", .want = .{ .int = 5 } },
        .{ .src = "input()", .want = .na },
        .{ .src = "input.int(defval=3)", .want = .{ .int = 3 } },
        .{ .src = "input.int(4, title='x')", .want = .{ .int = 4 } },
        .{ .src = "input.float(2)", .want = .{ .float = 2.0 } },
        .{ .src = "input.price(2)", .want = .{ .float = 2.0 } },
        .{ .src = "input.time(2.0)", .want = .{ .int = 2 } },
        .{ .src = "input.string(na)", .want = .{ .string = "None" } },
        .{ .src = "input.symbol('X')", .want = .{ .string = "X" } },
        .{ .src = "input.session('0900-1600')", .want = .{ .string = "0900-1600" } },
        .{ .src = "input.timeframe('60')", .want = .{ .string = "60" } },
        .{ .src = "input.text_area('ab')", .want = .{ .string = "ab" } },
        .{ .src = "input.enum()", .want = .{ .string = "" } },
        .{ .src = "input.enum('A', 'Choice')", .want = .{ .string = "A" } },
        .{ .src = "input.enum(2)", .want = .{ .int = 2 } },
        .{ .src = "input.color(color.red)", .want = .{ .string = "#F23645" } },
        .{ .src = "input.source('close')", .want = .{ .float = 1.0 } },
        .{ .src = "input.source('hl2')", .want = .{ .float = 1.0 } },
        .{ .src = "input.source('ohlc4')", .want = .{ .float = 1.0 } },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(Value.eql(case.want, run.result.output.values[0]));
    }
}

test "builtins: plot linestyles and array.from" {
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "plot.linestyle_solid()", .want = "linestyle_solid" },
        .{ .src = "plot.linestyle_dashed()", .want = "linestyle_dashed" },
        .{ .src = "plot.linestyle_dotted()", .want = "linestyle_dotted" },
        .{ .src = "str.join(array.from('a', 'b'), '-')", .want = "a-b" },
        .{ .src = "str.join(array.from(), ',')", .want = "" },
    };
    for (cases) |case| {
        var run = try runOne(testing.allocator, case.src);
        defer run.result.deinit();
        defer run.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
        try testing.expect(run.result.output.values[0] == .string);
        try testing.expectEqualStrings(case.want, run.result.output.values[0].string);
    }
    var run = try runOne(testing.allocator, "array.from(1, 'a', true)");
    defer run.result.deinit();
    defer run.parsed.deinit();
    try testing.expect(run.result.output.values[0] == .array);
    try testing.expectEqual(@as(usize, 3), run.result.output.values[0].array.len());

    const tuple_text = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "str.tostring(array.from('a', 'b'))", .want = "['a', 'b']" },
        .{ .src = "str.tostring(array.from(1, 'a', true))", .want = "[1, 'a', True]" },
        .{ .src = "str.tostring(array.from(na))", .want = "[None]" },
        .{ .src = "string(array.from(1, 'a'))", .want = "[1, 'a']" },
        .{ .src = "str.join(array.from('a', na, 'b'), ',')", .want = "a,,b" },
    };
    for (tuple_text) |case| {
        var r = try runOne(testing.allocator, case.src);
        defer r.result.deinit();
        defer r.parsed.deinit();
        try testing.expectEqual(@as(usize, 0), r.result.output.diagnostics.len);
        try testing.expect(r.result.output.values[0] == .string);
        try testing.expectEqualStrings(case.want, r.result.output.values[0].string);
    }
}
