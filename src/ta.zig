// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `ta.*` incremental kernels (E4a + E4b).
//!
//! # Why per-call-site state
//!
//! Pine's `ta.*` functions are stateful series: `ta.sma(close, 14)` on bar N
//! is not a pure function of bar N, it is the state machine that started when
//! the script first executed that call. PYNE keys that state by AST call site
//! (`TechnicalHelpers._ta_slot_token` / `_ta_key1`); this module keys it by
//! [`eval.CallSite.id`](../eval.zig), which is the same stable AST-node
//! identity the evaluator already uses for history buffers. Two textual calls
//! with the same source and length therefore own two independent states, and
//! the interpreter and the IR share the state because they share the call id.
//!
//! # Source of truth
//!
//! The kernels below are a line-for-line port of PYNE 0.7.6's **incremental**
//! (`_use_incremental_ta()` / bar-mode) paths in
//! `pynescript/ast/evaluator/builtins/technical_submodules/core.py`, plus the
//! resolved handlers in `basic.py`, `moving_averages.py`, `oscillators.py`,
//! `volatility.py`, and `advanced.py`. Those are what `Runtime.run(...,
//! mode="interpret")` executes, and they are the values the E4a/E4b tests pin.
//! MRO matters: PYNE resolves `ta.atr`/`ta.tr`/`ta.median`/`ta.mode`/
//! `ta.percentrank`/`ta.percentile_*`/`ta.linreg`/`ta.cog`/`ta.bb`/`ta.kc`/
//! `ta.kcw` in `basic.py`, `ta.rsi`/`ta.macd`/`ta.stoch`/`ta.valuewhen` in
//! `oscillators.py`, and `ta.bbw` in `volatility.py`; the other modules'
//! same-named methods are shadowed and are not the reference.
//!
//! The arithmetic order matters: WMA reseeds every `period` steps, RMA keeps
//! a separate "started" flag from "seeded", VWMA poisons its running sums with
//! IEEE NaN while SUM treats NaN as `na`, and DEMA/TEMA's nested EMA preserves
//! NaN where the top-level EMA maps it to `na`. Those quirks are deliberate
//! PYNE behaviour and are reproduced here, not "cleaned up".
//!
//! # `na` policy
//!
//! A sample is `na` when the evaluator hands us [`Value.na`]. NaN floats are
//! a second kind of `na`: some kernels treat them as `na` (SMA/EMA/STDEV/SUM)
//! and some preserve them as IEEE poison (VWMA/ALMA/SWMA/DEMA/TEMA), exactly
//! as PYNE's per-function `float(x)` / `_finite_or_none` choices do. A
//! non-numeric string sample is treated as `na`; PYNE sometimes raises instead
//! (`_ema_state_step`), which the engine's diagnostics-not-exceptions policy
//! turns into `na` anyway.
//!
//! # Allocation
//!
//! Every kernel takes the evaluator's **run** allocator. State and window
//! storage outlive the bar and are owned by the run arena; a parameter change
//! abandons the old window (the arena frees it with the run). No global state
//! and no I/O live here.

const std = @import("std");
const Value = @import("value.zig").Value;

pub const Error = std.mem.Allocator.Error;

// ---------------------------------------------------------------------------
// Sample coercion
// ---------------------------------------------------------------------------

/// Python `float(value)`-ish: strict `na`/non-numeric -> null, NaN preserved.
/// Used by kernels whose PYNE code calls `float(x)` inside `try/except` or
/// explicitly checks `x is None` (VWMA, ALMA, SWMA, DEMA/TEMA, KAMA, ROC,
/// cross, highestbars/lowestbars).
pub fn sampleNumber(v: Value) ?f64 {
    return switch (v) {
        .na => null,
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        .string => |s| parseFloatLoose(s),
        else => null,
    };
}

/// Like [`sampleNumber`], but NaN -> null. This is PYNE's `_finite_or_none`
/// / `_wma_parse_sample` / `_series_last` + NaN-check path.
pub fn sampleFinite(v: Value) ?f64 {
    const f = sampleNumber(v) orelse return null;
    if (std.math.isNan(f)) return null;
    return f;
}

/// Python `float(str)` for the numeric-string cases PYNE accepts. Trims
/// surrounding whitespace, accepts the `inf`/`nan` spellings, and returns
/// null for anything else.
fn parseFloatLoose(s: []const u8) ?f64 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(t, "nan")) return std.math.nan(f64);
    if (std.ascii.eqlIgnoreCase(t, "inf") or std.ascii.eqlIgnoreCase(t, "+inf") or
        std.ascii.eqlIgnoreCase(t, "infinity") or std.ascii.eqlIgnoreCase(t, "+infinity"))
    {
        return std.math.inf(f64);
    }
    if (std.ascii.eqlIgnoreCase(t, "-inf") or std.ascii.eqlIgnoreCase(t, "-infinity")) {
        return -std.math.inf(f64);
    }
    return std.fmt.parseFloat(f64, t) catch null;
}

/// PYNE `pine_expect_int` / `pine_period_or_none` period coercion:
///
/// - int / bool: exact;
/// - finite float: within `1e-9` of an integer -> that integer, otherwise
///   floor (reference-length semantics);
/// - numeric string: parsed, then the float rule;
/// - `na`, NaN, infinities, non-numeric strings: null.
///
/// Negative and zero periods are returned as-is; each kernel decides whether
/// they mean `na` (all of them do, except `ta.change(…, 0)` which is `0.0`).
pub fn periodFromValue(v: Value) ?i64 {
    return switch (v) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| periodFromFloat(f),
        .string => |s| if (parseFloatLoose(s)) |f| periodFromFloat(f) else null,
        else => null,
    };
}

fn periodFromFloat(f: f64) ?i64 {
    if (!std.math.isFinite(f)) return null;
    const nearest = @round(f);
    const chosen = if (@abs(f - nearest) <= 1e-9) nearest else @floor(f);
    // Guard the float->int cast (2^63 is the first f64 past i64::MAX).
    if (chosen >= 9.223372036854775808e18) return null;
    if (chosen < -9.223372036854775808e18) return null;
    return @intFromFloat(chosen);
}

// ---------------------------------------------------------------------------
// Fixed-max window (ring)
// ---------------------------------------------------------------------------

/// Chronological ring of `?f64` samples. `null` slots are `na`; NaN is stored
/// as a real value where the owning kernel preserves it. Capacity grows
/// lazily (8, 16, 32, …) up to `max`; once at `max`, appending overwrites the
/// oldest sample in O(1). This mirrors `collections.deque(maxlen=max)` without
/// allocating `max` slots on the first bar of a large-period indicator.
pub const Window = struct {
    buf: []?f64 = &.{},
    head: usize = 0,
    len: usize = 0,
    max: usize = 0,

    pub fn init(max: usize) Window {
        return .{ .max = max };
    }

    pub fn deinit(self: *Window, alloc: std.mem.Allocator) void {
        const max = self.max;
        if (self.buf.len != 0) alloc.free(self.buf);
        self.* = .{ .max = max };
    }

    pub fn clear(self: *Window) void {
        self.head = 0;
        self.len = 0;
    }

    pub fn isFull(self: *const Window) bool {
        return self.len == self.max;
    }

    /// Sample at chronological index `i` (0 = oldest), or null when `i` is
    /// past the live window. Note: a live `na` sample is also null; callers
    /// only use `at` for `i < len`.
    pub fn at(self: *const Window, i: usize) ?f64 {
        if (i >= self.len or self.buf.len == 0) return null;
        return self.buf[(self.head + i) % self.buf.len];
    }

    pub fn oldest(self: *const Window) ?f64 {
        return self.at(0);
    }

    pub fn newest(self: *const Window) ?f64 {
        if (self.len == 0) return null;
        return self.at(self.len - 1);
    }

    pub fn append(self: *Window, alloc: std.mem.Allocator, v: ?f64) Error!void {
        std.debug.assert(self.max > 0);
        if (self.buf.len == 0) try self.grow(alloc, 1);
        if (self.len < self.buf.len) {
            self.buf[(self.head + self.len) % self.buf.len] = v;
            self.len += 1;
            return;
        }
        if (self.buf.len < self.max) {
            try self.grow(alloc, self.len + 1);
            self.buf[(self.head + self.len) % self.buf.len] = v;
            self.len += 1;
            return;
        }
        self.buf[self.head] = v;
        self.head = (self.head + 1) % self.buf.len;
    }

    fn grow(self: *Window, alloc: std.mem.Allocator, want: usize) Error!void {
        const target = @min(self.max, @max(want, @max(@as(usize, 8), self.buf.len * 2)));
        if (target <= self.buf.len) return;
        const fresh = try alloc.alloc(?f64, target);
        var i: usize = 0;
        while (i < self.len) : (i += 1) fresh[i] = self.at(i);
        if (self.buf.len != 0) alloc.free(self.buf);
        self.buf = fresh;
        self.head = 0;
    }
};

// ---------------------------------------------------------------------------
// Per-kernel state
// ---------------------------------------------------------------------------

pub const SmaState = struct {
    period: i64 = 0,
    window: Window = .{},
    sum: f64 = 0,
    count: usize = 0,
};

pub const EmaState = struct {
    period: i64 = 0,
    ema: f64 = 0,
    seeded: bool = false,
    seed_buf: Window = .{},
};

pub const RmaState = struct {
    period: i64 = 0,
    seed_buf: Window = .{},
    rma: f64 = 0,
    seeded: bool = false,
    started: bool = false,
};

pub const WmaState = struct {
    period: i64 = 0,
    window: Window = .{},
    sum: f64 = 0,
    wsum: f64 = 0,
    na_count: usize = 0,
    steps: usize = 0,
    dirty: bool = true,
};

pub const VwmaState = struct {
    period: i64 = 0,
    s_win: Window = .{},
    v_win: Window = .{},
    sum_pv: f64 = 0,
    sum_v: f64 = 0,
    na_count: usize = 0,
};

pub const HmaState = struct {
    period: i64 = 0,
    half: WmaState = .{},
    full: WmaState = .{},
    outer: WmaState = .{},
};

pub const DemaState = struct {
    period: i64 = 0,
    ema1: EmaState = .{},
    ema2: EmaState = .{},
};

pub const TemaState = struct {
    period: i64 = 0,
    ema1: EmaState = .{},
    ema2: EmaState = .{},
    ema3: EmaState = .{},
};

pub const AlmaState = struct {
    length: i64 = 0,
    offset: f64 = 0,
    sigma: f64 = 0,
    window: Window = .{},
    weights: []f64 = &.{},
    wsum: f64 = 0,
};

pub const SwmaState = struct {
    window: Window = .{},
};

pub const KamaState = struct {
    length: i64 = 0,
    fast: i64 = 0,
    slow: i64 = 0,
    prices: Window = .{},
    diffs: Window = .{},
    vol: f64 = 0,
    kama: f64 = 0,
    seeded: bool = false,
    bars: usize = 0,
};

pub const ChangeState = struct {
    length: i64 = 0,
    window: Window = .{},
};

pub const RocState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const CumState = struct {
    total: f64 = 0,
};

pub const CrossState = struct {
    prev_a: ?f64 = null,
    prev_b: ?f64 = null,
};

pub const ExtremeState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const BarsState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const SumState = struct {
    period: i64 = 0,
    window: Window = .{},
    sum: f64 = 0,
    na_count: usize = 0,
};

pub const RangeState = struct {
    period: i64 = 0,
    hi: ExtremeState = .{},
    lo: ExtremeState = .{},
};

pub const StdevState = struct {
    period: i64 = 0,
    window: Window = .{},
    sum: f64 = 0,
    sumsq: f64 = 0,
    count: usize = 0,
};

pub const DevState = struct {
    period: i64 = 0,
    window: Window = .{},
    sum: f64 = 0,
    count: usize = 0,
};

pub const VarianceState = StdevState;

pub const TrState = struct {
    handle_na: bool = false,
    prev_close: ?f64 = null,
    started: bool = false,
};

pub const AtrState = struct {
    period: i64 = 0,
    prev_close: ?f64 = null,
    started: bool = false,
    rma: RmaState = .{},
};

pub const BarsSinceState = struct {
    bars_since: i64 = 0,
    ever_true: bool = false,
};

pub const ValueWhenState = struct {
    occurrence: i64 = 0,
    hits: Window = .{},
};

pub const TrendState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const MedianState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const ModeState = MedianState;

pub const PercentRankState = MedianState;

pub const PercentileState = struct {
    period: i64 = 0,
    percentage: f64 = 0,
    window: Window = .{},
};

pub const LinregState = struct {
    length: i64 = 0,
    offset: i64 = 0,
    window: Window = .{},
    sum_y: f64 = 0,
    sum_xy: f64 = 0,
    na_count: usize = 0,
    steps: usize = 0,
    dirty: bool = true,
};

pub const CogState = struct {
    length: i64 = 0,
    window: Window = .{},
};

pub const RsiState = struct {
    period: i64 = 0,
    prev: ?f64 = null,
    gain_seed: Window = .{},
    loss_seed: Window = .{},
    avg_gain: f64 = 0,
    avg_loss: f64 = 0,
    seeded: bool = false,
};

pub const MacdState = struct {
    fast: i64 = 0,
    slow: i64 = 0,
    signal: i64 = 0,
    ema_fast: EmaState = .{},
    ema_slow: EmaState = .{},
    ema_signal: EmaState = .{},
};

pub const BbState = struct {
    period: i64 = 0,
    window: Window = .{},
    sum: f64 = 0,
    sumsq: f64 = 0,
    count: usize = 0,
};

pub const KcState = struct {
    period: i64 = 0,
    ema: EmaState = .{},
    atr: AtrState = .{},
};

pub const StochState = struct {
    length: i64 = 0,
    highs: Window = .{},
    lows: Window = .{},
};

// ---------------------------------------------------------------------------
// E4c — standard `ta.*` wave state
// ---------------------------------------------------------------------------

pub const ObvState = struct {
    obv: f64 = 0,
    prev: ?f64 = null,
    bars: usize = 0,
};

pub const AccdistState = struct {
    ad: f64 = 0,
};

pub const WprState = struct {
    period: i64 = 0,
    highs: Window = .{},
    lows: Window = .{},
};

pub const CciState = struct {
    period: i64 = 0,
    window: Window = .{},
    sum: f64 = 0,
    count: usize = 0,
    last_mean_dev: ?f64 = null,
};

pub const MfiState = struct {
    period: i64 = 0,
    tps: Window = .{},
    mfs: Window = .{},
};

pub const CmoState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const TsiState = struct {
    long: i64 = 0,
    short: i64 = 0,
    prev: ?f64 = null,
    n_bars: usize = 0,
    ema_mom: EmaState = .{},
    ema_ema_mom: EmaState = .{},
    ema_abs: EmaState = .{},
    ema_ema_abs: EmaState = .{},
    value: ?f64 = null,
};

pub const AoState = struct {
    fast: i64 = 0,
    slow: i64 = 0,
    sma_fast: SmaState = .{},
    sma_slow: SmaState = .{},
};

pub const AroonState = struct {
    period: i64 = 0,
    highs: Window = .{},
    lows: Window = .{},
};

pub const UoState = struct {
    n1: i64 = 0,
    n2: i64 = 0,
    n3: i64 = 0,
    prev: ?f64 = null,
    bp: Window = .{},
    tr: Window = .{},
};

pub const VptState = struct {
    vpt: f64 = 0,
    prev_c: ?f64 = null,
    started: bool = false,
};

pub const CmfState = struct {
    period: i64 = 0,
    mf: Window = .{},
    vol: Window = .{},
    mf_sum: f64 = 0,
    vol_sum: f64 = 0,
};

pub const DpoState = struct {
    length: i64 = 0,
    window: Window = .{},
};

pub const KstState = struct {
    l1: i64 = 0,
    l2: i64 = 0,
    l3: i64 = 0,
    l4: i64 = 0,
    window: Window = .{},
};

pub const SupertrendState = struct {
    factor: f64 = 0,
    period: i64 = 0,
    atr: AtrState = .{},
};

pub const SarState = struct {
    start: f64 = 0,
    increment: f64 = 0,
    maximum: f64 = 0,
    started: bool = false,
    seen: u8 = 0,
    sar: ?f64 = null,
    ep: ?f64 = null,
    trend: i64 = 1,
    af: f64 = 0,
    l1: ?f64 = null,
    l2: ?f64 = null,
    h1: ?f64 = null,
    h2: ?f64 = null,
};

pub const PivotState = struct {
    left: i64 = 0,
    right: i64 = 0,
    window: Window = .{},
    n: usize = 0,
};

pub const DonchianState = struct {
    period: i64 = 0,
    hi: ExtremeState = .{},
    lo: ExtremeState = .{},
};

pub const IchimokuState = struct {
    fast: i64 = 0,
    slow: i64 = 0,
    hi_fast: ExtremeState = .{},
    lo_fast: ExtremeState = .{},
    hi_slow: ExtremeState = .{},
    lo_slow: ExtremeState = .{},
    hi_b: ExtremeState = .{},
    lo_b: ExtremeState = .{},
};

pub const VwapState = struct {
    cum_pv: f64 = 0,
    cum_v: f64 = 0,
    cum_p2v: f64 = 0,
    n: usize = 0,
    day: ?f64 = null,
    last_vwap: ?f64 = null,
    last_bands: ?[3]f64 = null,
};

pub const WadState = struct {
    wad: f64 = 0,
    prev: ?f64 = null,
    started: bool = false,
};

pub const WvadState = struct {
    wad: WadState = .{},
    period: i64 = 0,
    vols: Window = .{},
    vol_sum: f64 = 0,
};

pub const NviState = struct {
    nvi: f64 = 1000,
    prev_c: ?f64 = null,
    prev_v: ?f64 = null,
    started: bool = false,
};

pub const PviState = NviState;

pub const CorrState = struct {
    period: i64 = 0,
    a: Window = .{},
    b: Window = .{},
};

pub const MomentState = struct {
    period: i64 = 0,
    window: Window = .{},
};

// ---------------------------------------------------------------------------
// E9a — PYNE extension `ta.*` state
// ---------------------------------------------------------------------------
//
// The extension handlers are PYNE-specific heuristics, not Pine reference
// indicators. Their bar-mode paths are the `_*_inc_update` helpers in
// `pynescript/ast/evaluator/builtins/technical_submodules/core.py` plus the
// two `volume.py` helpers (`_klinger_inc_update`, `_apo_inc_update`). Each
// struct below is the per-call-site state that helper keeps in PYNE's
// `_ta_inc_state` bucket; `State` tags keep two textual calls independent.

pub const AccelerationFactorState = struct {
    period: i64 = 0,
    window: Window = .{},
};

/// ADX leg shared by `ta.adx` and `ta.dmi`'s third output. Mirrors
/// `_adx_inc_update`: four Wilder RMAs over nan-first DM/TR/DX.
pub const AdxState = struct {
    period: i64 = 0,
    prev_h: ?f64 = null,
    prev_l: ?f64 = null,
    prev_c: ?f64 = null,
    n: i64 = 0,
    rma_tr: RmaState = .{},
    rma_pdm: RmaState = .{},
    rma_mdm: RmaState = .{},
    rma_dx: RmaState = .{},
};

/// `ta.apo`: two SMA-seeded EMAs over one source.
pub const ApoState = struct {
    fast: i64 = 0,
    slow: i64 = 0,
    ema_fast: EmaState = .{},
    ema_slow: EmaState = .{},
};

/// `ta.atr_normalized`: the `ta.atr` leg plus the current close.
pub const AtrNormalizedState = struct {
    period: i64 = 0,
    atr: AtrState = .{},
};

/// `ta.bb_pct`: the `ta.bb` window; %B is derived from its last tuple.
pub const BbPctState = struct {
    period: i64 = 0,
    bb: BbState = .{},
};

pub const ComovementState = struct {
    length: i64 = 0,
    a: Window = .{},
    b: Window = .{},
};

pub const CumulativeDeltaState = struct {
    period: i64 = 0,
    close: Window = .{},
    volume: Window = .{},
    count: i64 = 0,
};

/// `ta.dmi`: 0-first DM + RMA(di_len) for +DI/-DI, with a separate
/// `AdxState` leg (PYNE calls `_adx_inc_update` from its own call-site slot).
pub const DmiState = struct {
    di_len: i64 = 0,
    adx_smooth: i64 = 0,
    prev_h: ?f64 = null,
    prev_l: ?f64 = null,
    prev_c: ?f64 = null,
    rma_tr: RmaState = .{},
    rma_pdm: RmaState = .{},
    rma_mdm: RmaState = .{},
    adx: AdxState = .{},
};

pub const DoubleTopBottomState = struct {
    period: i64 = 0,
    highs: Window = .{},
    lows: Window = .{},
    count: i64 = 0,
};

pub const EmaCrossSignalState = struct {
    prev_fast: ?f64 = null,
    prev_slow: ?f64 = null,
    count: i64 = 0,
};

pub const EmvState = struct {
    length: i64 = 0,
    prev_h: ?f64 = null,
    prev_l: ?f64 = null,
    window: Window = .{},
    started: bool = false,
};

pub const EngulfingState = struct {
    prev_o: ?f64 = null,
    prev_c: ?f64 = null,
    count: i64 = 0,
};

pub const FractalState = struct {
    period: i64 = 0,
    highs: Window = .{},
    lows: Window = .{},
    count: i64 = 0,
};

pub const InsideBarState = struct {
    prev_h: ?f64 = null,
    prev_l: ?f64 = null,
    count: i64 = 0,
};

pub const KlingerState = struct {
    prev: ?f64 = null,
    cum: f64 = 0,
    started: bool = false,
    ema_fast: EmaState = .{},
    ema_slow: EmaState = .{},
};

pub const LiquidityScoreState = struct {
    period: i64 = 0,
    volume: Window = .{},
    volatility: Window = .{},
    spread: Window = .{},
};

pub const MarketConditionState = struct {
    sma_period: i64 = 0,
    stdev_period: i64 = 0,
    window: Window = .{},
    atr: ?f64 = null,
};

// ---------------------------------------------------------------------------
// E9b — remaining PYNE extension `ta.*` state
// ---------------------------------------------------------------------------
//
// Same rule as E9a: one tag per kernel, keyed by AST call site. The kernels
// below are the incremental (`_*_inc_update`) bar-mode paths of PYNE 0.7.6;
// the non-incremental list handlers are pure functions and keep no state.

/// `ta.max(x)` / `ta.min(x)` single-argument running extreme. PYNE keeps the
/// last `_SERIES_MAX` (256) raw samples; `None` and non-numeric are dropped,
/// IEEE NaN is kept (`max([nan, …])` is NaN when the NaN is first).
pub const UnaryExtremeState = struct {
    window: Window = .{},
};

pub const MeanReversionScoreState = struct {
    count_c: i64 = 0,
    count_s: i64 = 0,
};

pub const MomentumFilterState = struct {
    m: Window = .{},
    v: Window = .{},
};

pub const OrderFlowImbalanceState = struct {
    h: Window = .{},
    l: Window = .{},
    c: Window = .{},
    v: Window = .{},
};

pub const RsiDivergenceState = struct {
    window: Window = .{},
    count: i64 = 0,
};

pub const SmaWeightedState = struct {
    period: i64 = 0,
    weight_type: u8 = 0,
    window: Window = .{},
};

pub const StochSmoothState = struct {
    period: i64 = 0,
    smooth_k: i64 = 0,
    smooth_d: i64 = 0,
    h: Window = .{},
    l: Window = .{},
    ema_k: EmaState = .{},
    ema_d: EmaState = .{},
};

pub const StochRsiState = struct {
    rsi_length: i64 = 0,
    stoch_length: i64 = 0,
    prices: Window = .{},
    rsi_ring: Window = .{},
    bars: i64 = 0,
    valid: i64 = 0,
    signal: ?f64 = null,
};

pub const VolumeThrustState = struct {
    closes: Window = .{},
    v: ?f64 = null,
    vs: ?f64 = null,
    n_c: i64 = 0,
    n_v: i64 = 0,
    n_vs: i64 = 0,
};

pub const VolumeMomentumState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const VolumeWeightedMomentumState = struct {
    length: i64 = 0,
    p: Window = .{},
    v: Window = .{},
};

pub const VolatilityRegimeState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const RciState = struct {
    period: i64 = 0,
    window: Window = .{},
};

pub const ZigzagState = struct {
    window: Window = .{},
};

/// One call site's TA state. The active tag is fixed by the builtin that owns
/// the site; parameter changes reset the payload in place (the abandoned
/// window is run-arena memory and is freed with the run).
pub const State = union(enum) {
    sma: SmaState,
    ema: EmaState,
    rma: RmaState,
    wma: WmaState,
    vwma: VwmaState,
    hma: HmaState,
    dema: DemaState,
    tema: TemaState,
    alma: AlmaState,
    swma: SwmaState,
    kama: KamaState,
    change: ChangeState,
    roc: RocState,
    cum: CumState,
    cross: CrossState,
    highest: ExtremeState,
    lowest: ExtremeState,
    highestbars: BarsState,
    lowestbars: BarsState,
    sum: SumState,
    range: RangeState,
    stdev: StdevState,
    dev: DevState,
    variance: VarianceState,
    tr: TrState,
    atr: AtrState,
    barssince: BarsSinceState,
    valuewhen: ValueWhenState,
    rising: TrendState,
    falling: TrendState,
    median: MedianState,
    mode: ModeState,
    percentrank: PercentRankState,
    percentile_linear: PercentileState,
    percentile_nearest: PercentileState,
    linreg: LinregState,
    cog: CogState,
    rsi: RsiState,
    macd: MacdState,
    bb: BbState,
    kc: KcState,
    stoch: StochState,
    obv: ObvState,
    accdist: AccdistState,
    wpr: WprState,
    cci: CciState,
    mfi: MfiState,
    cmo: CmoState,
    tsi: TsiState,
    ao: AoState,
    aroon: AroonState,
    uo: UoState,
    vpt: VptState,
    cmf: CmfState,
    dpo: DpoState,
    kst: KstState,
    supertrend: SupertrendState,
    sar: SarState,
    pivothigh: PivotState,
    pivotlow: PivotState,
    donchian: DonchianState,
    ichimoku: IchimokuState,
    vwap: VwapState,
    wad: WadState,
    wvad: WvadState,
    nvi: NviState,
    pvi: PviState,
    correlation: CorrState,
    beta: CorrState,
    r_squared: CorrState,
    kurtosis: MomentState,
    skewness: MomentState,
    // E9a — PYNE extension `ta.*`
    acceleration_factor: AccelerationFactorState,
    adx: AdxState,
    apo: ApoState,
    atr_normalized: AtrNormalizedState,
    bb_pct: BbPctState,
    comovement: ComovementState,
    cumulative_delta: CumulativeDeltaState,
    dmi: DmiState,
    double_top_bottom: DoubleTopBottomState,
    ema_cross_signal: EmaCrossSignalState,
    emv: EmvState,
    engulfing: EngulfingState,
    fractal: FractalState,
    inside_bar_pattern: InsideBarState,
    klinger: KlingerState,
    liquidity_score: LiquidityScoreState,
    market_condition: MarketConditionState,
    // E9b — remaining PYNE extension `ta.*`
    max_unary: UnaryExtremeState,
    min_unary: UnaryExtremeState,
    mean_reversion_score: MeanReversionScoreState,
    momentum_filter: MomentumFilterState,
    order_flow_imbalance: OrderFlowImbalanceState,
    rsi_divergence: RsiDivergenceState,
    sma_weighted: SmaWeightedState,
    stoch_smooth: StochSmoothState,
    stochrsi: StochRsiState,
    volume_thrust: VolumeThrustState,
    volume_momentum: VolumeMomentumState,
    volume_weighted_momentum: VolumeWeightedMomentumState,
    volatility_regime: VolatilityRegimeState,
    rci: RciState,
    zigzag: ZigzagState,
};

/// Per-run TA state index, keyed by [`eval.CallSite.id`]. Allocated from the
/// evaluator's run arena; `deinit` exists for GPA-backed unit tests.
pub const Store = struct {
    map: std.AutoHashMapUnmanaged(usize, *State) = .empty,

    pub fn getOrCreate(
        self: *Store,
        alloc: std.mem.Allocator,
        site: usize,
        initial: State,
    ) Error!*State {
        if (self.map.get(site)) |s| return s;
        const s = try alloc.create(State);
        s.* = initial;
        try self.map.put(alloc, site, s);
        return s;
    }

    pub fn get(self: *const Store, site: usize) ?*State {
        return self.map.get(site);
    }

    pub fn deinit(self: *Store, alloc: std.mem.Allocator) void {
        self.map.deinit(alloc);
    }
};

fn resetSma(st: *SmaState, period: i64) void {
    st.* = .{ .period = period, .window = Window.init(@intCast(period)) };
}

fn resetEma(st: *EmaState, period: i64) void {
    st.* = .{ .period = period, .seed_buf = Window.init(@intCast(period)) };
}

fn resetRma(st: *RmaState, period: i64) void {
    st.* = .{ .period = period, .seed_buf = Window.init(@intCast(period)) };
}

fn resetWma(st: *WmaState, period: i64) void {
    st.* = .{ .period = period, .window = Window.init(@intCast(period)) };
}

// ---------------------------------------------------------------------------
// Kernels
// ---------------------------------------------------------------------------

/// One SMA sample step (shared by `ta.sma` and `ta.ao`'s two legs).
fn smaStep(
    alloc: std.mem.Allocator,
    st: *SmaState,
    x: ?f64,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) resetSma(st, period);
    if (st.window.isFull()) {
        if (st.window.oldest()) |old| {
            st.sum -= old;
            st.count -= 1;
        }
    }
    try st.window.append(alloc, x);
    if (x) |xf| {
        st.sum += xf;
        st.count += 1;
    }
    if (st.window.len < p or st.count != p) return null;
    return st.sum / @as(f64, @floatFromInt(p));
}

/// `ta.sma(source, length)` — strict window; any `na` in the window -> `na`.
pub fn sma(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .sma = .{} });
    if (std.meta.activeTag(state.*) != .sma) state.* = .{ .sma = .{} };
    const v = try smaStep(alloc, &state.sma, sampleFinite(source), period);
    return if (v) |f| .{ .float = f } else .na;
}

/// One EMA sample step matching PYNE `_ema_state_step` / `_ema_inc_update`.
/// `x` is already coerced: `null` is Pine `na`, NaN is preserved only by the
/// DEMA/TEMA callers (top-level `ta.ema` passes `sampleFinite`, so NaN is na).
fn emaStep(
    alloc: std.mem.Allocator,
    st: *EmaState,
    x: ?f64,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    if (st.period != period) resetEma(st, period);
    const p: usize = @intCast(period);
    const alpha = 2.0 / (@as(f64, @floatFromInt(period)) + 1.0);
    if (!st.seeded) {
        if (x == null) {
            // Consecutive-window seed: na breaks the SMA seed buffer.
            st.seed_buf.clear();
            return null;
        }
        try st.seed_buf.append(alloc, x);
        if (st.seed_buf.len < p) return null;
        var total: f64 = 0;
        var i: usize = 0;
        while (i < p) : (i += 1) total += st.seed_buf.at(i).?;
        const seed = total / @as(f64, @floatFromInt(period));
        st.ema = seed;
        st.seeded = true;
        st.seed_buf.clear();
        return seed;
    }
    if (x) |xf| {
        st.ema = alpha * xf + (1.0 - alpha) * st.ema;
    }
    return st.ema;
}

/// `ta.ema(source, length)` — SMA seed, then `alpha*x + (1-alpha)*prev`;
/// an `na` sample after seeding holds the previous value (PYNE).
pub fn ema(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .ema = .{} });
    if (std.meta.activeTag(state.*) != .ema) state.* = .{ .ema = .{} };
    const st = &state.ema;
    if (st.period != period) resetEma(st, period);
    const v = try emaStep(alloc, st, sampleFinite(source), period);
    return if (v) |f| .{ .float = f } else .na;
}

/// One RMA sample step matching PYNE `_rma_inc_update` / `_rma_state_step`.
/// `raw` is already coerced: `null` is Pine `na`, NaN is IEEE poison.
fn rmaStep(
    alloc: std.mem.Allocator,
    st: *RmaState,
    raw: ?f64,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.seed_buf.max != p) resetRma(st, period);

    const x: f64 = raw orelse std.math.nan(f64);
    const alpha = 1.0 / @as(f64, @floatFromInt(period));
    if (!st.started) {
        if (std.math.isNan(x)) return null;
        st.started = true;
    }
    if (!st.seeded) {
        if (!std.math.isNan(x)) try st.seed_buf.append(alloc, x);
        if (st.seed_buf.len < p) return null;
        var total: f64 = 0;
        var i: usize = 0;
        while (i < p) : (i += 1) total += st.seed_buf.at(i).?;
        const seed = total / @as(f64, @floatFromInt(period));
        st.rma = seed;
        st.seeded = true;
        st.seed_buf.clear();
        return seed;
    }
    if (std.math.isNan(x)) return st.rma;
    st.rma = alpha * x + (1.0 - alpha) * st.rma;
    return st.rma;
}

/// `ta.rma(source, length)` — Wilder smoothing. Note PYNE's two flags:
/// `started` (first non-NaN seen) and `seeded` (period finite samples after
/// that); NaNs before the seed are skipped, NaNs after it hold the value.
pub fn rma(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .rma = .{} });
    if (std.meta.activeTag(state.*) != .rma) state.* = .{ .rma = .{} };
    const v = try rmaStep(alloc, &state.rma, sampleNumber(source), period);
    return if (v) |f| .{ .float = f } else .na;
}

fn wmaStep(
    alloc: std.mem.Allocator,
    st: *WmaState,
    x: ?f64,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) resetWma(st, period);

    var old: ?f64 = null;
    var popped = false;
    if (st.window.isFull()) {
        old = st.window.oldest();
        popped = true;
        if (old == null) st.na_count -= 1;
    }
    try st.window.append(alloc, x);
    if (x == null) st.na_count += 1;
    st.steps += 1;
    if (st.window.len < p or st.na_count > 0) {
        st.dirty = true;
        return null;
    }
    const reseed = st.dirty or !popped or old == null or (st.steps % p == 0);
    if (reseed) {
        var total: f64 = 0;
        var wsum: f64 = 0;
        var i: usize = 0;
        while (i < p) : (i += 1) {
            const v = st.window.at(i) orelse {
                st.dirty = true;
                return null;
            };
            total += v;
            wsum += v * @as(f64, @floatFromInt(i + 1));
        }
        st.sum = total;
        st.wsum = wsum;
        st.dirty = false;
    } else {
        const new = x.?;
        const oldf = old.?;
        st.wsum = st.wsum - st.sum + new * @as(f64, @floatFromInt(p));
        st.sum = st.sum - oldf + new;
    }
    const denom = @as(f64, @floatFromInt(p)) * (@as(f64, @floatFromInt(p)) + 1.0) / 2.0;
    return st.wsum / denom;
}

/// `ta.wma(source, length)` — oldest weight 1 … newest weight `length`.
pub fn wma(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .wma = .{} });
    if (std.meta.activeTag(state.*) != .wma) state.* = .{ .wma = .{} };
    const v = try wmaStep(alloc, &state.wma, sampleFinite(source), period);
    return if (v) |f| .{ .float = f } else .na;
}

fn vwmaStep(
    alloc: std.mem.Allocator,
    st: *VwmaState,
    x: ?f64,
    v: ?f64,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.s_win.max != p) {
        st.* = .{
            .period = period,
            .s_win = Window.init(p),
            .v_win = Window.init(p),
        };
    }
    if (st.s_win.isFull()) {
        const old_s = st.s_win.oldest();
        const old_v = st.v_win.oldest();
        if (old_s == null or old_v == null) {
            st.na_count -= 1;
        } else {
            // PYNE preserves IEEE NaN here: the sums stay poisoned forever.
            st.sum_pv -= old_s.? * old_v.?;
            st.sum_v -= old_v.?;
        }
    }
    try st.s_win.append(alloc, x);
    try st.v_win.append(alloc, v);
    if (x == null or v == null) {
        st.na_count += 1;
    } else {
        st.sum_pv += x.? * v.?;
        st.sum_v += v.?;
    }
    if (st.s_win.len < p) return null;
    if (st.na_count > 0) return null;
    if (st.sum_v == 0.0) return null;
    return st.sum_pv / st.sum_v;
}

/// `ta.vwma(source, length)` / `ta.vwma(source, volume, length)`. `volume`
/// is the current-bar volume sample (host volume when the caller omitted it).
pub fn vwma(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    volume: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .vwma = .{} });
    if (std.meta.activeTag(state.*) != .vwma) state.* = .{ .vwma = .{} };
    const v = try vwmaStep(alloc, &state.vwma, sampleNumber(source), sampleNumber(volume), period);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.hma(source, length)` — WMA(2*WMA(n/2) - WMA(n), sqrt(n)).
pub fn hma(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .hma = .{} });
    if (std.meta.activeTag(state.*) != .hma) state.* = .{ .hma = .{} };
    const st = &state.hma;
    if (st.period != period) st.* = .{ .period = period };

    const half_p: i64 = @max(1, @divTrunc(period, 2));
    const sqrt_p: i64 = @max(1, @as(i64, @intFromFloat(@sqrt(@as(f64, @floatFromInt(period))))));
    const wh = try wmaStep(alloc, &st.half, sampleFinite(source), half_p);
    const wf = try wmaStep(alloc, &st.full, sampleFinite(source), period);
    if (wh == null or wf == null) {
        _ = try wmaStep(alloc, &st.outer, null, sqrt_p);
        return .na;
    }
    const diff: Value = .{ .float = 2.0 * wh.? - wf.? };
    const v = try wmaStep(alloc, &st.outer, sampleFinite(diff), sqrt_p);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.dema(source, length)` — 2*EMA(src) - EMA(EMA(src)). The nested EMA
/// preserves NaN (PYNE `_ema_state_step`), unlike top-level `ta.ema`.
pub fn dema(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .dema = .{} });
    if (std.meta.activeTag(state.*) != .dema) state.* = .{ .dema = .{} };
    const st = &state.dema;
    if (st.period != period) st.* = .{ .period = period };
    const e1 = try emaStep(alloc, &st.ema1, sampleNumber(source), period);
    const e2 = try emaStep(alloc, &st.ema2, e1, period);
    if (e1 == null or e2 == null) return .na;
    return .{ .float = 2.0 * e1.? - e2.? };
}

/// `ta.tema(source, length)` — 3*e1 - 3*e2 + e3, nested EMA seed.
pub fn tema(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .tema = .{} });
    if (std.meta.activeTag(state.*) != .tema) state.* = .{ .tema = .{} };
    const st = &state.tema;
    if (st.period != period) st.* = .{ .period = period };
    const e1 = try emaStep(alloc, &st.ema1, sampleNumber(source), period);
    const e2 = try emaStep(alloc, &st.ema2, e1, period);
    const e3 = try emaStep(alloc, &st.ema3, e2, period);
    if (e1 == null or e2 == null or e3 == null) return .na;
    return .{ .float = 3.0 * e1.? - 3.0 * e2.? + e3.? };
}

fn resetAlma(
    alloc: std.mem.Allocator,
    st: *AlmaState,
    length: i64,
    offset: f64,
    sigma: f64,
) Error!void {
    const p: usize = @intCast(length);
    const weights = try alloc.alloc(f64, p);
    const m = offset * (@as(f64, @floatFromInt(length)) - 1.0);
    const s = if (sigma != 0.0) @as(f64, @floatFromInt(length)) / sigma else 0.0;
    if (s == 0.0) {
        for (weights) |*w| w.* = 1.0;
    } else {
        for (weights, 0..) |*w, i| {
            const fi: f64 = @floatFromInt(i);
            const d = fi - m;
            w.* = @exp(-(d * d) / (2.0 * s * s));
        }
    }
    var wsum: f64 = 0;
    for (weights) |w| wsum += w;
    st.* = .{
        .length = length,
        .offset = offset,
        .sigma = sigma,
        .window = Window.init(p),
        .weights = weights,
        .wsum = wsum,
    };
}

/// `ta.alma(source, length, offset=0.85, sigma=6)` — Gaussian-weighted MA.
pub fn alma(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    length: i64,
    offset: f64,
    sigma: f64,
) Error!Value {
    if (length <= 0) return .na;
    const p: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .alma = .{} });
    if (std.meta.activeTag(state.*) != .alma) state.* = .{ .alma = .{} };
    const st = &state.alma;
    if (st.length != length or st.offset != offset or st.sigma != sigma or st.window.max != p) {
        try resetAlma(alloc, st, length, offset, sigma);
    }
    const x = sampleNumber(source);
    try st.window.append(alloc, x);
    if (st.window.len < p) return .na;
    if (st.wsum == 0.0) return .na;
    var total: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        const v = st.window.at(i) orelse return .na;
        total += v * st.weights[i];
    }
    return .{ .float = total / st.wsum };
}

/// `ta.swma(source)` — fixed 4-period symmetric weights 1/6, 2/6, 2/6, 1/6.
pub fn swma(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .swma = .{} });
    if (std.meta.activeTag(state.*) != .swma) state.* = .{ .swma = .{} };
    const st = &state.swma;
    if (st.window.max != 4) st.window = Window.init(4);
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len < 4) return .na;
    const w0 = st.window.at(0) orelse return .na;
    const w1 = st.window.at(1) orelse return .na;
    const w2 = st.window.at(2) orelse return .na;
    const w3 = st.window.at(3) orelse return .na;
    return .{ .float = (w0 + 2.0 * w1 + 2.0 * w2 + w3) / 6.0 };
}

fn resetKama(st: *KamaState, length: i64, fast: i64, slow: i64) void {
    st.* = .{
        .length = length,
        .fast = fast,
        .slow = slow,
        .prices = Window.init(@intCast(length + 1)),
        .diffs = Window.init(@intCast(length)),
    };
}

/// `ta.kama(source, length, fast=2, slow=30)` — Kaufman adaptive MA.
pub fn kama(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    length: i64,
    fast: i64,
    slow: i64,
) Error!Value {
    if (length < 1) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .kama = .{} });
    if (std.meta.activeTag(state.*) != .kama) state.* = .{ .kama = .{} };
    const st = &state.kama;
    if (st.length != length or st.fast != fast or st.slow != slow) resetKama(st, length, fast, slow);

    const raw = sampleNumber(source) orelse return .na;
    const x = raw;
    const prev: ?f64 = if (st.prices.len != 0) st.prices.newest() else null;
    try st.prices.append(alloc, x);
    st.bars += 1;

    if (prev) |p| {
        const d = @abs(x - p);
        if (st.diffs.isFull()) {
            st.vol -= st.diffs.oldest().?;
        }
        try st.diffs.append(alloc, d);
        st.vol += d;
    }

    if (!st.seeded) {
        if (st.bars < @as(usize, @intCast(length))) return .na;
        // Seed at bar index length-1; first emitted value is the next bar.
        st.kama = x;
        st.seeded = true;
        return .na;
    }

    const oldest = st.prices.oldest().?;
    const price_change = @abs(x - oldest);
    const volatility = st.vol;
    var sc: f64 = 0;
    if (volatility != 0.0) {
        const efficiency = price_change / volatility;
        const fastest = 2.0 / (@as(f64, @floatFromInt(fast)) + 1.0);
        const slowest = 2.0 / (@as(f64, @floatFromInt(slow)) + 1.0);
        const smoothing = efficiency * (fastest - slowest) + slowest;
        sc = smoothing * smoothing;
    } else {
        const base = 2.0 / (@as(f64, @floatFromInt(slow)) + 1.0);
        sc = base * base;
    }
    st.kama = st.kama + sc * (x - st.kama);
    return .{ .float = st.kama };
}

fn changeStep(
    alloc: std.mem.Allocator,
    st: *ChangeState,
    source: Value,
    length: i64,
) Error!?f64 {
    if (length < 0) return null;
    if (length == 0) {
        // `change over 0 bars` is 0.0 when the source is defined (NaN counts).
        if (sampleNumber(source) == null) return null;
        return 0.0;
    }
    const n: usize = @intCast(length);
    if (st.length != length or st.window.max != n + 1) {
        st.* = .{ .length = length, .window = Window.init(n + 1) };
    }
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len <= n) return null;
    const a = st.window.newest() orelse return null;
    const b = st.window.oldest() orelse return null;
    return a - b;
}

/// `ta.change(source, length=1)` — `source - source[length]`.
pub fn change(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    length: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .change = .{} });
    if (std.meta.activeTag(state.*) != .change) state.* = .{ .change = .{} };
    const v = try changeStep(alloc, &state.change, source, length);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.mom(source, length)` — identical lag math to `ta.change`.
pub fn mom(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    length: i64,
) Error!Value {
    return change(alloc, store, site, source, length);
}

/// `ta.roc(source, length)` — `100 * (source - source[length]) / source[length]`.
pub fn roc(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .roc = .{} });
    if (std.meta.activeTag(state.*) != .roc) state.* = .{ .roc = .{} };
    const st = &state.roc;
    if (st.period != period or st.window.max != p + 1) {
        st.* = .{ .period = period, .window = Window.init(p + 1) };
    }
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len <= p) return .na;
    const baseline = st.window.oldest() orelse return .na;
    const current = st.window.newest() orelse return .na;
    if (baseline == 0.0) return .na;
    return .{ .float = 100.0 * (current - baseline) / baseline };
}

/// `ta.cum(source)` — running sum; `na` and NaN contribute 0.
pub fn cum(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .cum = .{} });
    if (std.meta.activeTag(state.*) != .cum) state.* = .{ .cum = .{} };
    const st = &state.cum;
    var add: f64 = 0;
    if (sampleNumber(source)) |x| {
        if (!std.math.isNan(x)) add = x;
    }
    st.total += add;
    return .{ .float = st.total };
}

pub const CrossMode = enum { over, under, either };

/// `ta.crossover` / `ta.crossunder` / `ta.cross` — stateful previous pair.
pub fn cross(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source1: Value,
    source2: Value,
    cross_mode: CrossMode,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .cross = .{} });
    if (std.meta.activeTag(state.*) != .cross) state.* = .{ .cross = .{} };
    const st = &state.cross;
    const a = sampleNumber(source1);
    const b = sampleNumber(source2);
    var result = false;
    if (st.prev_a != null and st.prev_b != null and a != null and b != null) {
        const pa = st.prev_a.?;
        const pb = st.prev_b.?;
        const over = pa <= pb and a.? > b.?;
        const under_hit = pa >= pb and a.? < b.?;
        result = switch (cross_mode) {
            .over => over,
            .under => under_hit,
            .either => over or under_hit,
        };
    }
    st.prev_a = a;
    st.prev_b = b;
    return .{ .bool = result };
}

fn extremeStep(
    alloc: std.mem.Allocator,
    st: *ExtremeState,
    source: Value,
    period: i64,
    want_max: bool,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    try st.window.append(alloc, sampleFinite(source));
    if (st.window.len < p) return null;
    var best: ?f64 = null;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        const v = st.window.at(i) orelse continue;
        if (best == null or (if (want_max) v > best.? else v < best.?)) best = v;
    }
    return best;
}

/// `ta.highest(source, length)` — maximum over the window, `na` samples skipped.
pub fn highest(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .highest = .{} });
    if (std.meta.activeTag(state.*) != .highest) state.* = .{ .highest = .{} };
    const v = try extremeStep(alloc, &state.highest, source, period, true);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.lowest(source, length)` — minimum over the window, `na` samples skipped.
pub fn lowest(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .lowest = .{} });
    if (std.meta.activeTag(state.*) != .lowest) state.* = .{ .lowest = .{} };
    const v = try extremeStep(alloc, &state.lowest, source, period, false);
    return if (v) |f| .{ .float = f } else .na;
}

fn barsStep(
    alloc: std.mem.Allocator,
    st: *BarsState,
    source: Value,
    period: i64,
    want_max: bool,
) Error!?i64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    // NaN is preserved: PYNE's `float(v)` accepts it and the comparisons
    // below then fail, so a leading NaN can win the first slot.
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len < p) return null;
    var best_i: ?usize = null;
    var best_v: ?f64 = null;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        const v = st.window.at(i) orelse continue;
        if (best_v == null or (if (want_max) v >= best_v.? else v <= best_v.?)) {
            best_v = v;
            best_i = i;
        }
    }
    const idx = best_i orelse return null;
    const offset = -(@as(i64, @intCast(p - 1)) - @as(i64, @intCast(idx)));
    return offset;
}

/// `ta.highestbars(source, length)` — bars-back offset of the highest sample
/// (0 = current, negative = past). Ties prefer the newest extreme.
pub fn highestbars(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .highestbars = .{} });
    if (std.meta.activeTag(state.*) != .highestbars) state.* = .{ .highestbars = .{} };
    const v = try barsStep(alloc, &state.highestbars, source, period, true);
    return if (v) |off| .{ .int = off } else .na;
}

/// `ta.lowestbars(source, length)` — bars-back offset of the lowest sample.
pub fn lowestbars(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .lowestbars = .{} });
    if (std.meta.activeTag(state.*) != .lowestbars) state.* = .{ .lowestbars = .{} };
    const v = try barsStep(alloc, &state.lowestbars, source, period, false);
    return if (v) |off| .{ .int = off } else .na;
}

fn sumStep(
    alloc: std.mem.Allocator,
    st: *SumState,
    source: Value,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    const x = sampleNumber(source);
    var is_na = x == null;
    var xf: f64 = 0;
    if (!is_na) {
        xf = x.?;
        if (std.math.isNan(xf)) {
            is_na = true;
            xf = 0;
        }
    }
    if (st.window.isFull()) {
        if (st.window.oldest() == null) {
            st.na_count -= 1;
        } else {
            st.sum -= st.window.oldest().?;
        }
    }
    try st.window.append(alloc, if (is_na) null else xf);
    if (is_na) {
        st.na_count += 1;
    } else {
        st.sum += xf;
    }
    if (st.window.len < p or st.na_count > 0) return null;
    return st.sum;
}

/// `ta.sum(source, length)` — rolling sum; strict window (any `na` -> `na`).
pub fn sum(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .sum = .{} });
    if (std.meta.activeTag(state.*) != .sum) state.* = .{ .sum = .{} };
    const v = try sumStep(alloc, &state.sum, source, period);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.range(source, length)` — `highest - lowest` over the same window.
pub fn range(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source_hi: Value,
    source_lo: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .range = .{} });
    if (std.meta.activeTag(state.*) != .range) state.* = .{ .range = .{} };
    const st = &state.range;
    // Both legs advance every bar, warm-up included.
    const hi = try extremeStep(alloc, &st.hi, source_hi, period, true);
    const lo = try extremeStep(alloc, &st.lo, source_lo, period, false);
    if (hi == null or lo == null) return .na;
    return .{ .float = hi.? - lo.? };
}

fn stdevStep(
    alloc: std.mem.Allocator,
    st: *StdevState,
    source: Value,
    period: i64,
) Error!?f64 {
    if (period <= 1) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    const x = sampleFinite(source);
    if (st.window.isFull()) {
        if (st.window.oldest()) |old| {
            st.sum -= old;
            st.sumsq -= old * old;
            st.count -= 1;
        }
    }
    try st.window.append(alloc, x);
    if (x) |xf| {
        st.sum += xf;
        st.sumsq += xf * xf;
        st.count += 1;
    }
    const n = st.count;
    if (st.window.len < p or n != p) return null;
    const s = st.sum;
    const ss = st.sumsq;
    const nf = @as(f64, @floatFromInt(n));
    var v = (ss - (s * s) / nf) / nf;
    if (v < 0.0) v = 0.0; // PYNE max(var, 0.0)
    return v;
}

/// `ta.stdev(source, length)` — population standard deviation (ddof=0).
pub fn stdev(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .stdev = .{} });
    if (std.meta.activeTag(state.*) != .stdev) state.* = .{ .stdev = .{} };
    const v = try stdevStep(alloc, &state.stdev, source, period);
    return if (v) |f| .{ .float = @sqrt(f) } else .na;
}

fn devStep(
    alloc: std.mem.Allocator,
    st: *DevState,
    source: Value,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    const x = sampleFinite(source);
    if (st.window.isFull()) {
        if (st.window.oldest()) |old| {
            st.sum -= old;
            st.count -= 1;
        }
    }
    try st.window.append(alloc, x);
    if (x) |xf| {
        st.sum += xf;
        st.count += 1;
    }
    const n = st.count;
    if (st.window.len < p or n != p) return null;
    const nf = @as(f64, @floatFromInt(n));
    const mean = st.sum / nf;
    var acc: f64 = 0;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        const v = st.window.at(i) orelse return null;
        acc += @abs(v - mean);
    }
    return acc / nf;
}

/// `ta.dev(source, length)` — mean absolute deviation from the SMA.
pub fn dev(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .dev = .{} });
    if (std.meta.activeTag(state.*) != .dev) state.* = .{ .dev = .{} };
    const v = try devStep(alloc, &state.dev, source, period);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.variance(source, length)` — population variance (ddof=0).
pub fn variance(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .variance = .{} });
    if (std.meta.activeTag(state.*) != .variance) state.* = .{ .variance = .{} };
    const v = try stdevStep(alloc, &state.variance, source, period);
    return if (v) |f| .{ .float = f } else .na;
}

// ---------------------------------------------------------------------------
// E4b — volatility, oscillators, window statistics, stateful predicates
// ---------------------------------------------------------------------------

/// Python `max(a, b, c)` over three floats: left-to-right, keeping the current
/// maximum unless the next candidate is strictly greater. This is *not*
/// `@max` for NaN: a leading NaN wins, a later NaN never replaces a finite
/// maximum. PYNE's TR/ATR code uses the builtin exactly this way.
fn pythonMax3(a: f64, b: f64, c: f64) f64 {
    var m = a;
    if (b > m) m = b;
    if (c > m) m = c;
    return m;
}

/// PYNE `_barssince_inc_update` truthiness:
/// `condition is True or (condition is not None and condition is not False)`.
/// Only explicit `na` and `false` are false; `0`, `0.0`, `""` and NaN are true.
fn barssinceCondition(v: Value) bool {
    return switch (v) {
        .na => false,
        .bool => |b| b,
        else => true,
    };
}

/// Python `int(x)` with PYNE's `except (TypeError, ValueError): 0` guard.
/// Used by `ta.linreg`'s optional `offset` (`int(args[2])`).
pub fn intLoose(v: Value) i64 {
    return switch (v) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk 0;
            if (f >= 9.223372036854775808e18 or f < -9.223372036854775808e18) break :blk 0;
            break :blk @intFromFloat(f);
        },
        .string => |s| blk: {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (t.len == 0) break :blk 0;
            break :blk std.fmt.parseInt(i64, t, 10) catch 0;
        },
        else => 0,
    };
}

/// Python negative-index access for percentile interpolation. Returns null
/// when the index falls outside `[-n, n-1]` (PYNE would raise IndexError; the
/// engine's diagnostics-not-exceptions policy maps that to `na` at the edge).
fn pyIndex(i: i64, n: usize) ?usize {
    if (n == 0) return null;
    const ni: i64 = @intCast(n);
    var idx = i;
    if (idx < 0) idx += ni;
    if (idx < 0 or idx >= ni) return null;
    return @intCast(idx);
}

fn lessThanF64(_: void, a: f64, b: f64) bool {
    return a < b;
}

/// Copy the non-null samples of `window` (chronological order) into a fresh
/// buffer. Caller owns the arena memory; `count` receives the valid count.
fn collectValid(
    alloc: std.mem.Allocator,
    window: *const Window,
) Error![]f64 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        if (window.at(i) != null) n += 1;
    }
    const buf = try alloc.alloc(f64, n);
    var k: usize = 0;
    i = 0;
    while (i < window.len) : (i += 1) {
        if (window.at(i)) |v| {
            buf[k] = v;
            k += 1;
        }
    }
    return buf;
}

fn medianOfValid(alloc: std.mem.Allocator, window: *const Window) Error!?f64 {
    const buf = try collectValid(alloc, window);
    const n = buf.len;
    if (n == 0) return null;
    std.mem.sort(f64, buf, {}, lessThanF64);
    if (n % 2 == 1) return buf[n / 2];
    return (buf[n / 2 - 1] + buf[n / 2]) / 2.0;
}

/// Python `statistics.mode`: most frequent value; ties resolve to the first
/// value encountered in the window (Counter.most_common insertion order).
fn modeOfValid(alloc: std.mem.Allocator, window: *const Window) Error!?f64 {
    const buf = try collectValid(alloc, window);
    if (buf.len == 0) return null;
    var best: f64 = buf[0];
    var best_count: usize = 0;
    for (buf) |v| {
        var count: usize = 0;
        for (buf) |w| {
            if (w == v) count += 1;
        }
        if (count > best_count) {
            best_count = count;
            best = v;
        }
    }
    return best;
}

/// `ta.tr(handle_na)` / `ta.tr(high, low, close)` — one true-range sample.
/// `handle_na` seeds bar 0 with `high - low`; the default leaves bar 0 `na`.
pub fn tr(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    handle_na: bool,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .tr = .{} });
    if (std.meta.activeTag(state.*) != .tr) state.* = .{ .tr = .{} };
    const st = &state.tr;
    if (st.handle_na != handle_na) st.* = .{ .handle_na = handle_na };

    const h = sampleNumber(high);
    const l = sampleNumber(low);
    const c = sampleNumber(close);
    const prev_c = st.prev_close;
    st.prev_close = c;
    if (!st.started) {
        st.started = true;
        if (handle_na and h != null and l != null) return .{ .float = h.? - l.? };
        return .na;
    }
    if (h == null or l == null or prev_c == null) return .na;
    return .{ .float = pythonMax3(h.? - l.?, @abs(h.? - prev_c.?), @abs(l.? - prev_c.?)) };
}

fn atrStep(
    alloc: std.mem.Allocator,
    st: *AtrState,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    if (st.period != period) st.* = .{ .period = period };
    const h = sampleNumber(high);
    const l = sampleNumber(low);
    const c = sampleNumber(close);
    if (!st.started) {
        st.started = true;
        st.prev_close = c;
        if (h == null or l == null) return null;
        return rmaStep(alloc, &st.rma, h.? - l.?, period);
    }
    const prev_c = st.prev_close;
    st.prev_close = c;
    if (prev_c == null or h == null or l == null or c == null) return null;
    const true_range = pythonMax3(h.? - l.?, @abs(h.? - prev_c.?), @abs(l.? - prev_c.?));
    return rmaStep(alloc, &st.rma, true_range, period);
}

/// `ta.atr(length)` / `ta.atr(high, low, close, length)` — Wilder RMA of TR.
/// Bar 0 seeds the RMA with `high - low` even without `handle_na`.
pub fn atr(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .atr = .{} });
    if (std.meta.activeTag(state.*) != .atr) state.* = .{ .atr = .{} };
    const v = try atrStep(alloc, &state.atr, high, low, close, period);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.barssince(condition)` — bars since the last true condition, `na` until
/// the condition has been true at least once.
pub fn barssince(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    condition: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .barssince = .{} });
    if (std.meta.activeTag(state.*) != .barssince) state.* = .{ .barssince = .{} };
    const st = &state.barssince;
    if (barssinceCondition(condition)) {
        st.ever_true = true;
        st.bars_since = 0;
        return .{ .int = 0 };
    }
    st.bars_since += 1;
    if (!st.ever_true) return .na;
    return .{ .int = st.bars_since };
}

/// `ta.valuewhen(condition, source, occurrence=0)` — ring of the last
/// `occurrence + 1` source samples seen on true bars.
pub fn valuewhen(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    condition: Value,
    source: Value,
    occurrence: i64,
) Error!Value {
    if (occurrence < 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .valuewhen = .{} });
    if (std.meta.activeTag(state.*) != .valuewhen) state.* = .{ .valuewhen = .{} };
    const st = &state.valuewhen;
    const want: usize = @intCast(occurrence + 1);
    if (st.occurrence != occurrence or st.hits.max != want) {
        st.* = .{ .occurrence = occurrence, .hits = Window.init(want) };
    }
    if (condition.pythonTruthy()) try st.hits.append(alloc, sampleNumber(source));
    if (st.hits.len <= @as(usize, @intCast(occurrence))) return .na;
    const idx = st.hits.len - 1 - @as(usize, @intCast(occurrence));
    const v = st.hits.at(idx) orelse return .na;
    return .{ .float = v };
}

fn trendStep(
    alloc: std.mem.Allocator,
    st: *TrendState,
    source: Value,
    period: i64,
    want_rising: bool,
) Error!bool {
    if (period < 1) return false;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p + 1) {
        st.* = .{ .period = period, .window = Window.init(p + 1) };
    }
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len < p + 1) return false;
    var i: usize = 1;
    while (i <= p) : (i += 1) {
        const a = st.window.at(st.window.len - i) orelse return false;
        const b = st.window.at(st.window.len - i - 1) orelse return false;
        // NaN comparisons are false, exactly like PYNE's `float(a) <= float(b)`
        // guard: a NaN pair does not disqualify the trend.
        if (want_rising) {
            if (a <= b) return false;
        } else {
            if (a >= b) return false;
        }
    }
    return true;
}

/// `ta.rising(source, length)` — `period` strictly increasing steps.
pub fn rising(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .rising = .{} });
    if (std.meta.activeTag(state.*) != .rising) state.* = .{ .rising = .{} };
    return .{ .bool = try trendStep(alloc, &state.rising, source, period, true) };
}

/// `ta.falling(source, length)` — `period` strictly decreasing steps.
pub fn falling(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .falling = .{} });
    if (std.meta.activeTag(state.*) != .falling) state.* = .{ .falling = .{} };
    return .{ .bool = try trendStep(alloc, &state.falling, source, period, false) };
}

fn windowStatStep(
    alloc: std.mem.Allocator,
    st: *MedianState,
    source: Value,
    period: i64,
    comptime kind: enum { median, mode, percentrank },
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    const x = sampleNumber(source);
    if (kind == .percentrank) {
        // The current sample is ranked against the previous `period` bars;
        // it joins the window only after the comparison.
        if (st.window.len < p) {
            try st.window.append(alloc, x);
            return null;
        }
        if (x == null) {
            try st.window.append(alloc, x);
            return null;
        }
        var any_null = false;
        var i: usize = 0;
        while (i < st.window.len) : (i += 1) {
            if (st.window.at(i) == null) {
                any_null = true;
                break;
            }
        }
        if (any_null) {
            try st.window.append(alloc, x);
            return null;
        }
        var count: usize = 0;
        i = 0;
        while (i < st.window.len) : (i += 1) {
            if (st.window.at(i).? <= x.?) count += 1;
        }
        try st.window.append(alloc, x);
        return (@as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(period))) * 100.0;
    }
    try st.window.append(alloc, x);
    if (st.window.len < p) return null;
    return switch (kind) {
        .median => try medianOfValid(alloc, &st.window),
        .mode => try modeOfValid(alloc, &st.window),
        .percentrank => unreachable,
    };
}

/// `ta.median(source, length)` — rolling median; `na` samples are skipped.
pub fn median(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .median = .{} });
    if (std.meta.activeTag(state.*) != .median) state.* = .{ .median = .{} };
    const v = try windowStatStep(alloc, &state.median, source, period, .median);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.mode(source, length)` — most frequent value; ties pick the oldest.
pub fn mode(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .mode = .{} });
    if (std.meta.activeTag(state.*) != .mode) state.* = .{ .mode = .{} };
    const v = try windowStatStep(alloc, &state.mode, source, period, .mode);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.percentrank(source, length)` — percent of the previous `length` bars
/// at or below the current sample (current bar excluded).
pub fn percentrank(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .percentrank = .{} });
    if (std.meta.activeTag(state.*) != .percentrank) state.* = .{ .percentrank = .{} };
    const v = try windowStatStep(alloc, &state.percentrank, source, period, .percentrank);
    return if (v) |f| .{ .float = f } else .na;
}

fn percentileStep(
    alloc: std.mem.Allocator,
    st: *PercentileState,
    source: Value,
    period: i64,
    percentage: f64,
    nearest_rank: bool,
) Error!?f64 {
    if (period <= 0) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.percentage != percentage or st.window.max != p) {
        st.* = .{ .period = period, .percentage = percentage, .window = Window.init(p) };
    }
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len < p) return null;
    if (!std.math.isFinite(percentage)) return null;
    const buf = try collectValid(alloc, &st.window);
    if (buf.len == 0) return null;
    std.mem.sort(f64, buf, {}, lessThanF64);
    const n = buf.len;
    if (!nearest_rank) {
        if (n == 1) return buf[0];
        const rank = (percentage / 100.0) * @as(f64, @floatFromInt(n - 1));
        if (rank >= 9.223372036854775808e18 or rank < -9.223372036854775808e18) return null;
        const raw_lo: i64 = @intFromFloat(rank);
        const raw_hi: i64 = @min(raw_lo + 1, @as(i64, @intCast(n)) - 1);
        const lo = pyIndex(raw_lo, n) orelse return null;
        const hi = pyIndex(raw_hi, n) orelse return null;
        const frac = rank - @as(f64, @floatFromInt(raw_lo));
        return buf[lo] * (1.0 - frac) + buf[hi] * frac;
    }
    // Nearest rank: ceil(p/100 * n), clamped to [1, n]; PYNE adds 0.999999
    // before truncating instead of using ceil.
    const scaled = (percentage / 100.0) * @as(f64, @floatFromInt(n)) + 0.999999;
    var rank: i64 = 0;
    if (scaled >= @as(f64, @floatFromInt(n))) {
        rank = @intCast(n);
    } else if (scaled <= 1.0) {
        rank = 1;
    } else {
        rank = @intFromFloat(scaled);
    }
    if (rank < 1) rank = 1;
    if (rank > @as(i64, @intCast(n))) rank = @intCast(n);
    return buf[@intCast(rank - 1)];
}

/// `ta.percentile_linear_interpolation(source, length, percentage)`.
pub fn percentileLinear(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
    percentage: f64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .percentile_linear = .{} });
    if (std.meta.activeTag(state.*) != .percentile_linear) state.* = .{ .percentile_linear = .{} };
    const v = try percentileStep(alloc, &state.percentile_linear, source, period, percentage, false);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.percentile_nearest_rank(source, length, percentage)`.
pub fn percentileNearest(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
    percentage: f64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .percentile_nearest = .{} });
    if (std.meta.activeTag(state.*) != .percentile_nearest) state.* = .{ .percentile_nearest = .{} };
    const v = try percentileStep(alloc, &state.percentile_nearest, source, period, percentage, true);
    return if (v) |f| .{ .float = f } else .na;
}

/// Skip-`na` OLS endpoint matching PYNE `_linreg_from_valid`.
fn linregFromValid(alloc: std.mem.Allocator, window: *const Window, offset: i64) Error!f64 {
    const buf = try collectValid(alloc, window);
    const n = buf.len;
    if (n < 2) return std.math.nan(f64);
    const nf = @as(f64, @floatFromInt(n));
    var sx: f64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) sx += @as(f64, @floatFromInt(i));
    const mean_x = sx / nf;
    var sy: f64 = 0;
    for (buf) |v| sy += v;
    const mean_y = sy / nf;
    var numerator: f64 = 0;
    var denominator: f64 = 0;
    i = 0;
    while (i < n) : (i += 1) {
        const xi = @as(f64, @floatFromInt(i));
        numerator += (xi - mean_x) * (buf[i] - mean_y);
        denominator += (xi - mean_x) * (xi - mean_x);
    }
    if (denominator == 0.0) return mean_y;
    const slope = numerator / denominator;
    return mean_y + slope * ((nf - 1.0 - @as(f64, @floatFromInt(offset))) - mean_x);
}

/// `_linreg_endpoint` from running sums (all-finite window).
fn linregEndpoint(sum_y: f64, sum_xy: f64, length: i64, offset: i64) f64 {
    const n = @as(f64, @floatFromInt(length));
    const mean_x = (n - 1.0) / 2.0;
    const mean_y = sum_y / n;
    const denom = n * (n * n - 1.0) / 12.0;
    if (denom == 0.0) return mean_y;
    const slope = (sum_xy - mean_x * sum_y) / denom;
    return mean_y + slope * ((n - 1.0 - @as(f64, @floatFromInt(offset))) - mean_x);
}

/// `ta.linreg(source, length, offset=0)` — OLS endpoint; skip-`na` when the
/// window contains `na`, otherwise running sums with a periodic reseed.
pub fn linreg(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    length: i64,
    offset: i64,
) Error!Value {
    if (length < 2) return .na;
    const p: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .linreg = .{} });
    if (std.meta.activeTag(state.*) != .linreg) state.* = .{ .linreg = .{} };
    const st = &state.linreg;
    if (st.length != length or st.offset != offset or st.window.max != p) {
        st.* = .{ .length = length, .offset = offset, .window = Window.init(p) };
    }

    const y = sampleFinite(source);
    var old: ?f64 = null;
    var popped = false;
    if (st.window.isFull()) {
        old = st.window.oldest();
        popped = true;
        if (old == null) st.na_count -= 1;
    }
    try st.window.append(alloc, y);
    if (y == null) st.na_count += 1;
    st.steps += 1;
    if (st.window.len < p) {
        st.dirty = true;
        return .na;
    }
    if (st.na_count > 0) {
        st.dirty = true;
        return .{ .float = try linregFromValid(alloc, &st.window, offset) };
    }
    const n = @as(f64, @floatFromInt(length));
    const reseed = st.dirty or !popped or old == null or (st.steps % p == 0);
    if (reseed) {
        var sy: f64 = 0;
        var sxy: f64 = 0;
        var k: usize = 0;
        while (k < p) : (k += 1) {
            const fv = st.window.at(k).?;
            sy += fv;
            sxy += @as(f64, @floatFromInt(k)) * fv;
        }
        st.sum_y = sy;
        st.sum_xy = sxy;
        st.dirty = false;
    } else {
        const y0 = old.?;
        const yn = y.?;
        st.sum_xy = st.sum_xy - st.sum_y + y0 + yn * (n - 1.0);
        st.sum_y = st.sum_y - y0 + yn;
    }
    return .{ .float = linregEndpoint(st.sum_y, st.sum_xy, length, offset) };
}

/// `ta.cog(source, length)` — center of gravity; newest sample weight 1.
pub fn cog(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    length: i64,
) Error!Value {
    if (length < 1) return .na;
    const p: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .cog = .{} });
    if (std.meta.activeTag(state.*) != .cog) state.* = .{ .cog = .{} };
    const st = &state.cog;
    if (st.length != length or st.window.max != p) {
        st.* = .{ .length = length, .window = Window.init(p) };
    }
    try st.window.append(alloc, sampleFinite(source));
    if (st.window.len < p) return .na;
    var num_sum: f64 = 0;
    var den_sum: f64 = 0;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        const v = st.window.at(i) orelse continue;
        den_sum += v;
        const newest_i = st.window.len - 1 - i;
        num_sum += @as(f64, @floatFromInt(newest_i + 1)) * v;
    }
    if (den_sum == 0.0) return .na;
    return .{ .float = -num_sum / den_sum };
}

/// `ta.rsi(source, length)` — RMA of gains/losses; `na`/NaN samples count as
/// a zero gain and zero loss after the first sample (PYNE `_rsi_inc_update`).
pub fn rsi(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .rsi = .{} });
    if (std.meta.activeTag(state.*) != .rsi) state.* = .{ .rsi = .{} };
    const st = &state.rsi;
    if (st.period != period or st.gain_seed.max != p) {
        st.* = .{ .period = period, .gain_seed = Window.init(p), .loss_seed = Window.init(p) };
    }

    const x = sampleNumber(source);
    const prev = st.prev;
    st.prev = x;
    if (prev == null) return .na;
    var gain: f64 = 0;
    var loss: f64 = 0;
    if (x) |xf| {
        const delta = xf - prev.?;
        // NaN comparisons are false: a NaN change contributes 0/0, matching
        // Python's `change > 0` / `change < 0` guards.
        if (delta > 0) gain = delta;
        if (delta < 0) loss = -delta;
    }
    const alpha = 1.0 / @as(f64, @floatFromInt(period));
    if (!st.seeded) {
        try st.gain_seed.append(alloc, gain);
        try st.loss_seed.append(alloc, loss);
        if (st.gain_seed.len < p) return .na;
        var gtotal: f64 = 0;
        var ltotal: f64 = 0;
        var i: usize = 0;
        while (i < p) : (i += 1) {
            gtotal += st.gain_seed.at(i).?;
            ltotal += st.loss_seed.at(i).?;
        }
        st.avg_gain = gtotal / @as(f64, @floatFromInt(period));
        st.avg_loss = ltotal / @as(f64, @floatFromInt(period));
        st.seeded = true;
        st.gain_seed.clear();
        st.loss_seed.clear();
    } else {
        st.avg_gain = alpha * gain + (1.0 - alpha) * st.avg_gain;
        st.avg_loss = alpha * loss + (1.0 - alpha) * st.avg_loss;
    }
    if (st.avg_loss == 0.0) return .{ .float = 100.0 };
    const rs = st.avg_gain / st.avg_loss;
    return .{ .float = 100.0 - (100.0 / (1.0 + rs)) };
}

/// Nested EMA step matching PYNE `_ema_state_step` (MACD legs): unlike the
/// top-level `ta.ema`, an `na` before the seed does **not** clear the seed
/// buffer, so non-consecutive finite samples still seed the EMA.
fn nestedEmaStep(
    alloc: std.mem.Allocator,
    st: *EmaState,
    x: ?f64,
    period: i64,
) Error!?f64 {
    if (period <= 0) return null;
    if (st.period != period) resetEma(st, period);
    const p: usize = @intCast(period);
    const alpha = 2.0 / (@as(f64, @floatFromInt(period)) + 1.0);
    if (!st.seeded) {
        if (x == null) return null;
        try st.seed_buf.append(alloc, x);
        if (st.seed_buf.len < p) return null;
        var total: f64 = 0;
        var i: usize = 0;
        while (i < p) : (i += 1) total += st.seed_buf.at(i).?;
        const seed = total / @as(f64, @floatFromInt(period));
        st.ema = seed;
        st.seeded = true;
        st.seed_buf.clear();
        return seed;
    }
    if (x) |xf| {
        st.ema = alpha * xf + (1.0 - alpha) * st.ema;
    }
    return st.ema;
}

/// `ta.macd(source, fast=12, slow=26, signal=9)` — `[macd, signal, hist]`.
pub fn macd(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    fast: i64,
    slow: i64,
    signal: i64,
) Error![3]Value {
    if (fast <= 0 or slow <= 0 or signal <= 0) return .{ .na, .na, .na };
    const state = try store.getOrCreate(alloc, site, .{ .macd = .{} });
    if (std.meta.activeTag(state.*) != .macd) state.* = .{ .macd = .{} };
    const st = &state.macd;
    if (st.fast != fast or st.slow != slow or st.signal != signal) {
        st.* = .{ .fast = fast, .slow = slow, .signal = signal };
    }
    const x = sampleNumber(source);
    const ef = try nestedEmaStep(alloc, &st.ema_fast, x, fast);
    const es = try nestedEmaStep(alloc, &st.ema_slow, x, slow);
    const macd_val: ?f64 = if (ef != null and es != null) ef.? - es.? else null;
    const sig_val = try nestedEmaStep(alloc, &st.ema_signal, macd_val, signal);
    const hist: ?f64 = if (macd_val != null and sig_val != null) macd_val.? - sig_val.? else null;
    return .{
        if (macd_val) |v| .{ .float = v } else .na,
        if (sig_val) |v| .{ .float = v } else .na,
        if (hist) |v| .{ .float = v } else .na,
    };
}

/// One Bollinger sample step: `[middle, upper, lower]` with a strict window
/// and population stdev. `null` members mean `na`. Shared by `ta.bb` and
/// `ta.bb_pct` (PYNE `_bb_inc_update`).
fn bbStep(
    alloc: std.mem.Allocator,
    st: *BbState,
    source: Value,
    period: i64,
    multiplier: f64,
) Error![3]?f64 {
    if (period <= 1) return .{ null, null, null };
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    const x = sampleFinite(source);
    if (st.window.isFull()) {
        if (st.window.oldest()) |old| {
            st.sum -= old;
            st.sumsq -= old * old;
            st.count -= 1;
        }
    }
    try st.window.append(alloc, x);
    if (x) |xf| {
        st.sum += xf;
        st.sumsq += xf * xf;
        st.count += 1;
    }
    const n = st.count;
    if (st.window.len < p or n != p) return .{ null, null, null };
    const s = st.sum;
    const ss = st.sumsq;
    const nf = @as(f64, @floatFromInt(n));
    var variance_value = (ss - (s * s) / nf) / nf;
    if (variance_value < 0.0) variance_value = 0.0;
    const mid = s / @as(f64, @floatFromInt(period));
    const deviation = @sqrt(variance_value);
    return .{ mid, mid + deviation * multiplier, mid - deviation * multiplier };
}

/// `ta.bb(source, length, mult)` — `[middle, upper, lower]` (SMA, ddof=0).
pub fn bb(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
    multiplier: f64,
) Error![3]Value {
    if (period <= 1) return .{ .na, .na, .na };
    const state = try store.getOrCreate(alloc, site, .{ .bb = .{} });
    if (std.meta.activeTag(state.*) != .bb) state.* = .{ .bb = .{} };
    const out = try bbStep(alloc, &state.bb, source, period, multiplier);
    return .{
        if (out[0]) |v| .{ .float = v } else .na,
        if (out[1]) |v| .{ .float = v } else .na,
        if (out[2]) |v| .{ .float = v } else .na,
    };
}

/// `ta.kc(source, length, mult)` / `ta.kc(high, low, close, length, mult)` —
/// `[middle, upper, lower]`: EMA(close) ± mult * ATR(length).
pub fn kc(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
    multiplier: f64,
) Error![3]Value {
    if (period < 1) return .{ .na, .na, .na };
    const state = try store.getOrCreate(alloc, site, .{ .kc = .{} });
    if (std.meta.activeTag(state.*) != .kc) state.* = .{ .kc = .{} };
    const st = &state.kc;
    if (st.period != period) st.* = .{ .period = period };
    const middle = try emaStep(alloc, &st.ema, sampleFinite(close), period);
    const atr_val = try atrStep(alloc, &st.atr, high, low, close, period);
    if (middle == null or std.math.isNan(middle.?)) return .{ .na, .na, .na };
    const mid = middle.?;
    if (atr_val) |a| {
        if (std.math.isNan(a)) {
            const width = std.math.nan(f64) * multiplier;
            return .{ .{ .float = mid }, .{ .float = mid + width }, .{ .float = mid - width } };
        }
        const width = a * multiplier;
        return .{ .{ .float = mid }, .{ .float = mid + width }, .{ .float = mid - width } };
    }
    return .{ .{ .float = mid }, .{ .float = mid }, .{ .float = mid } };
}

/// `ta.stoch(source, high, low, length)` — Stochastic %K (PYNE's registered
/// v6 signature returns a scalar, not a tuple).
pub fn stoch(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    high: Value,
    low: Value,
    length: i64,
) Error!Value {
    if (length <= 0) return .na;
    const p: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .stoch = .{} });
    if (std.meta.activeTag(state.*) != .stoch) state.* = .{ .stoch = .{} };
    const st = &state.stoch;
    if (st.length != length or st.highs.max != p) {
        st.* = .{ .length = length, .highs = Window.init(p), .lows = Window.init(p) };
    }
    const c = sampleFinite(source);
    try st.highs.append(alloc, sampleFinite(high));
    try st.lows.append(alloc, sampleFinite(low));
    if (st.highs.len < p) return .na;
    var hh: f64 = 0;
    var ll: f64 = 0;
    var first = true;
    var i: usize = 0;
    while (i < st.highs.len) : (i += 1) {
        const h = st.highs.at(i) orelse return .na;
        const l = st.lows.at(i) orelse return .na;
        if (first) {
            hh = h;
            ll = l;
            first = false;
        } else {
            if (h > hh) hh = h;
            if (l < ll) ll = l;
        }
    }
    if (c == null) return .na;
    if (hh == ll) return .{ .float = 50.0 };
    return .{ .float = 100.0 * (c.? - ll) / (hh - ll) };
}

// ---------------------------------------------------------------------------
// E4c — standard `ta.*` kernels
// ---------------------------------------------------------------------------

/// PYNE's `isinstance(x, (int, float))` sample gate (bool is an int subclass;
/// numeric strings are *not* accepted). NaN is preserved.
pub fn sampleStrictNumber(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        else => null,
    };
}

/// PYNE `_is_period_like`: int or whole float, never bool / string. Used by the
/// argument-shape dispatchers (`ta.aroon(14)`, `ta.supertrend(2.0, 3)`).
pub fn isPeriodLike(v: Value) bool {
    return switch (v) {
        .int => true,
        .float => |f| std.math.isFinite(f) and f == @floor(f),
        else => false,
    };
}

/// `ta.obv` — cumulative volume, first two bars are `0.0`; from bar three the
/// sign of `close - prev_close` adds/subtracts the current volume.
pub fn obv(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    volume: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .obv = .{} });
    if (std.meta.activeTag(state.*) != .obv) state.* = .{ .obv = .{} };
    const st = &state.obv;

    const cf = sampleFinite(close);
    const vf = sampleFinite(volume);
    st.bars += 1;
    if (st.bars < 3) {
        st.prev = cf;
        st.obv = 0.0;
        return .{ .float = 0.0 };
    }
    if (cf != null and st.prev != null and vf != null) {
        if (cf.? > st.prev.?) {
            st.obv += vf.?;
        } else if (cf.? < st.prev.?) {
            st.obv -= vf.?;
        }
    }
    if (cf) |x| st.prev = x;
    return .{ .float = st.obv };
}

/// `ta.accdist` / `ta.ad` — cumulative Chaikin A/D line.
pub fn accdist(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    volume: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .accdist = .{} });
    if (std.meta.activeTag(state.*) != .accdist) state.* = .{ .accdist = .{} };
    const st = &state.accdist;

    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const c = sampleFinite(close);
    const v = sampleFinite(volume);
    if (h == null or l == null or c == null) return .{ .float = st.ad };
    const vv: f64 = v orelse 0.0;
    const rng = h.? - l.?;
    const clv: f64 = if (rng == 0.0) 0.0 else ((c.? - l.?) - (h.? - c.?)) / rng;
    st.ad += clv * vv;
    return .{ .float = st.ad };
}

/// `ta.wpr` — Williams %R over the host (or explicit) H/L/C window.
pub fn wpr(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .wpr = .{} });
    if (std.meta.activeTag(state.*) != .wpr) state.* = .{ .wpr = .{} };
    const st = &state.wpr;
    if (st.period != period or st.highs.max != p) {
        st.* = .{ .period = period, .highs = Window.init(p), .lows = Window.init(p) };
    }
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const c = sampleNumber(close);
    try st.highs.append(alloc, h);
    try st.lows.append(alloc, l);
    if (st.highs.len < p) return .na;
    var hh: ?f64 = null;
    var ll: ?f64 = null;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        const hi = st.highs.at(i) orelse return .na;
        const lo = st.lows.at(i) orelse return .na;
        if (hh == null or hi > hh.?) hh = hi;
        if (ll == null or lo < ll.?) ll = lo;
    }
    if (hh == null or ll == null) return .na;
    if (hh.? == ll.?) return .{ .float = 0.0 };
    const cf = c orelse return .na;
    return .{ .float = -100.0 * (hh.? - cf) / (hh.? - ll.?) };
}

/// `ta.cci` — commodity channel index with mean absolute deviation.
pub fn cci(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .cci = .{} });
    if (std.meta.activeTag(state.*) != .cci) state.* = .{ .cci = .{} };
    const st = &state.cci;
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const c = sampleFinite(close);
    const tp: ?f64 = if (h == null or l == null or c == null) null else (h.? + l.? + c.?) / 3.0;

    if (st.window.isFull()) {
        if (st.window.oldest()) |old| {
            st.sum -= old;
            st.count -= 1;
        }
    }
    try st.window.append(alloc, tp);
    if (tp) |x| {
        st.sum += x;
        st.count += 1;
    }
    if (st.window.len < p or st.count != p) return .na;
    const sma_val = st.sum / @as(f64, @floatFromInt(st.count));
    var acc: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        if (st.window.at(i)) |v| acc += @abs(v - sma_val);
    }
    const mean_dev = acc / @as(f64, @floatFromInt(p));
    if (mean_dev != 0.0) st.last_mean_dev = mean_dev;
    const last_mean_dev = st.last_mean_dev orelse return .{ .float = 0.0 };
    if (last_mean_dev == 0.0) return .{ .float = 0.0 };
    const last_tp = st.window.newest() orelse 0.0;
    return .{ .float = (last_tp - sma_val) / (0.015 * last_mean_dev) };
}

/// `ta.mfi` — money flow index over typical price × volume.
pub fn mfi(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    volume: Value,
    period: i64,
) Error!Value {
    if (period < 1) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .mfi = .{} });
    if (std.meta.activeTag(state.*) != .mfi) state.* = .{ .mfi = .{} };
    const st = &state.mfi;
    if (st.period != period or st.tps.max != p + 1) {
        st.* = .{ .period = period, .tps = Window.init(p + 1), .mfs = Window.init(p + 1) };
    }
    const h = sampleStrictNumber(high);
    const l = sampleStrictNumber(low);
    const c = sampleStrictNumber(close);
    const v = sampleStrictNumber(volume);
    if (h == null or l == null or c == null) {
        try st.tps.append(alloc, null);
        try st.mfs.append(alloc, null);
        return .na;
    }
    const vol: f64 = v orelse 0.0;
    const tp = (h.? + l.? + c.?) / 3.0;
    try st.tps.append(alloc, tp);
    try st.mfs.append(alloc, tp * vol);
    if (st.tps.len < p) return .na;

    const pairs = @min(p, st.tps.len - 1);
    var pos: f64 = 0;
    var neg: f64 = 0;
    var k = st.tps.len - pairs;
    while (k < st.tps.len) : (k += 1) {
        const tp_cur = st.tps.at(k) orelse return .na;
        const tp_prev = st.tps.at(k - 1) orelse return .na;
        const mf = st.mfs.at(k) orelse return .na;
        if (tp_cur > tp_prev) {
            pos += mf;
        } else if (tp_cur < tp_prev) {
            neg += mf;
        }
    }
    if (neg == 0.0) return .{ .float = if (pos == 0.0) 50.0 else 100.0 };
    const ratio = pos / neg;
    return .{ .float = 100.0 - (100.0 / (1.0 + ratio)) };
}

/// `ta.cmo` — Chande momentum oscillator over `length + 1` samples.
pub fn cmo(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .cmo = .{} });
    if (std.meta.activeTag(state.*) != .cmo) state.* = .{ .cmo = .{} };
    const st = &state.cmo;
    if (st.period != period or st.window.max != p + 1) {
        st.* = .{ .period = period, .window = Window.init(p + 1) };
    }
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len < p + 1) return .na;
    var up: f64 = 0;
    var down: f64 = 0;
    var prev_v: ?f64 = null;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        const v = st.window.at(i);
        if (prev_v != null and v != null) {
            const diff = v.? - prev_v.?;
            if (diff > 0) {
                up += diff;
            } else {
                down += -diff;
            }
        }
        prev_v = v;
    }
    const denom = up + down;
    if (denom == 0.0) return .{ .float = 0.0 };
    return .{ .float = 100.0 * (up - down) / denom };
}

/// `ta.tsi` — double-EMA of momentum / |momentum|; raw ratio in [-1, 1].
pub fn tsi(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    short_period: i64,
    long_period: i64,
) Error!Value {
    if (long_period <= 0 or short_period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .tsi = .{} });
    if (std.meta.activeTag(state.*) != .tsi) state.* = .{ .tsi = .{} };
    const st = &state.tsi;
    if (st.long != long_period or st.short != short_period) {
        st.* = .{ .long = long_period, .short = short_period };
    }
    const x = sampleNumber(source);
    st.n_bars += 1;
    const prev = st.prev;
    st.prev = x;
    const warm: usize = @intCast(long_period + short_period);
    if (prev == null or x == null) {
        if (st.n_bars < warm) {
            st.value = null;
            return .na;
        }
        return if (st.value) |v| .{ .float = v } else .na;
    }
    const mom_val = x.? - prev.?;
    const abs_mom = @abs(mom_val);
    const e1 = try nestedEmaStep(alloc, &st.ema_mom, mom_val, long_period);
    const e2 = try nestedEmaStep(alloc, &st.ema_ema_mom, e1, short_period);
    const a1 = try nestedEmaStep(alloc, &st.ema_abs, abs_mom, long_period);
    const a2 = try nestedEmaStep(alloc, &st.ema_ema_abs, a1, short_period);
    if (st.n_bars < warm) {
        st.value = null;
        return .na;
    }
    if (a2 == null or a2.? == 0.0) {
        if (a2 != null and a2.? == 0.0) {
            st.value = 0.0;
            return .{ .float = 0.0 };
        }
        st.value = null;
        return .na;
    }
    if (e2 == null) {
        st.value = null;
        return .na;
    }
    st.value = e2.? / a2.?;
    return .{ .float = st.value.? };
}

/// `ta.ao` — SMA(hl2, fast) - SMA(hl2, slow).
pub fn ao(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    fast: i64,
    slow: i64,
) Error!Value {
    if (fast <= 0 or slow <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .ao = .{} });
    if (std.meta.activeTag(state.*) != .ao) state.* = .{ .ao = .{} };
    const st = &state.ao;
    if (st.fast != fast or st.slow != slow) st.* = .{ .fast = fast, .slow = slow };

    const h = sampleNumber(high);
    const l = sampleNumber(low);
    const hl2: ?f64 = if (h != null and l != null) (h.? + l.?) * 0.5 else null;
    const fast_v = try smaStep(alloc, &st.sma_fast, hl2, fast);
    const slow_v = try smaStep(alloc, &st.sma_slow, hl2, slow);
    if (fast_v == null or slow_v == null) return .na;
    return .{ .float = fast_v.? - slow_v.? };
}

/// First index of the window maximum (Python `max(range(n), key=…)` ties pick
/// the oldest sample). Returns null when any sample is `na`.
fn maxIndexFirst(window: *const Window) ?usize {
    if (window.len == 0) return null;
    var best: ?f64 = null;
    var best_i: usize = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        const v = window.at(i) orelse return null;
        if (best == null or v > best.?) {
            best = v;
            best_i = i;
        }
    }
    return best_i;
}

fn minIndexFirst(window: *const Window) ?usize {
    if (window.len == 0) return null;
    var best: ?f64 = null;
    var best_i: usize = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        const v = window.at(i) orelse return null;
        if (best == null or v < best.?) {
            best = v;
            best_i = i;
        }
    }
    return best_i;
}

/// `ta.aroon` — `[aroonDown, aroonUp]` over `length + 1` bars.
pub fn aroon(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    period: i64,
) Error![2]Value {
    if (period <= 0) return .{ .na, .na };
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .aroon = .{} });
    if (std.meta.activeTag(state.*) != .aroon) state.* = .{ .aroon = .{} };
    const st = &state.aroon;
    const window_n = p + 1;
    if (st.period != period or st.highs.max != window_n) {
        st.* = .{ .period = period, .highs = Window.init(window_n), .lows = Window.init(window_n) };
    }
    try st.highs.append(alloc, sampleNumber(high));
    try st.lows.append(alloc, sampleNumber(low));
    if (st.highs.len < window_n or st.lows.len < window_n) return .{ .na, .na };
    const hh_i = maxIndexFirst(&st.highs) orelse return .{ .na, .na };
    const ll_i = minIndexFirst(&st.lows) orelse return .{ .na, .na };
    const bars_since_hh: i64 = @intCast((window_n - 1) - hh_i);
    const bars_since_ll: i64 = @intCast((window_n - 1) - ll_i);
    const pf: f64 = @floatFromInt(period);
    const aroon_up = 100.0 * (pf - @as(f64, @floatFromInt(bars_since_hh))) / pf;
    const aroon_down = 100.0 * (pf - @as(f64, @floatFromInt(bars_since_ll))) / pf;
    return .{ .{ .float = aroon_down }, .{ .float = aroon_up } };
}

/// `ta.uo` — Ultimate Oscillator over three buying-pressure/true-range windows.
pub fn uo(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    n1: i64,
    n2: i64,
    n3: i64,
) Error!Value {
    if (n1 <= 0 or n2 <= 0 or n3 <= 0) return .na;
    const need: usize = @intCast(@max(n1, @max(n2, n3)));
    const state = try store.getOrCreate(alloc, site, .{ .uo = .{} });
    if (std.meta.activeTag(state.*) != .uo) state.* = .{ .uo = .{} };
    const st = &state.uo;
    if (st.n1 != n1 or st.n2 != n2 or st.n3 != n3 or st.bp.max != need) {
        st.* = .{ .n1 = n1, .n2 = n2, .n3 = n3, .bp = Window.init(need), .tr = Window.init(need) };
    }
    const h = sampleNumber(high);
    const l = sampleNumber(low);
    const c = sampleNumber(close);
    const prev = st.prev;
    st.prev = c;

    var bp: ?f64 = null;
    var tr_val: ?f64 = null;
    if (prev != null and h != null and l != null and c != null) {
        const prevf = prev.?;
        const hf = h.?;
        const lf = l.?;
        const cf = c.?;
        if (!std.math.isNan(prevf) and !std.math.isNan(hf) and !std.math.isNan(lf) and !std.math.isNan(cf)) {
            const low_ref = if (lf < prevf) lf else prevf;
            const high_ref = if (hf > prevf) hf else prevf;
            bp = cf - low_ref;
            tr_val = high_ref - low_ref;
        }
    }
    try st.bp.append(alloc, bp);
    try st.tr.append(alloc, tr_val);
    if (st.bp.len < need) return .na;

    const avg = struct {
        fn call(bp_win: *const Window, tr_win: *const Window, length: usize) ?f64 {
            const start = bp_win.len - length;
            var bp_sum: f64 = 0;
            var tr_sum: f64 = 0;
            var i: usize = start;
            while (i < bp_win.len) : (i += 1) {
                const b = bp_win.at(i) orelse return null;
                const t = tr_win.at(i) orelse return null;
                bp_sum += b;
                tr_sum += t;
            }
            if (tr_sum == 0.0) return null;
            return bp_sum / tr_sum;
        }
    }.call;
    const a1 = avg(&st.bp, &st.tr, @intCast(n1)) orelse return .na;
    const a2 = avg(&st.bp, &st.tr, @intCast(n2)) orelse return .na;
    const a3 = avg(&st.bp, &st.tr, @intCast(n3)) orelse return .na;
    return .{ .float = 100.0 * (4.0 * a1 + 2.0 * a2 + a3) / 7.0 };
}

/// `ta.vpt` / `ta.pvt` — cumulative volume price trend.
pub fn vpt(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    volume: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .vpt = .{} });
    if (std.meta.activeTag(state.*) != .vpt) state.* = .{ .vpt = .{} };
    const st = &state.vpt;
    const cf = sampleFinite(close);
    const vf = sampleFinite(volume);
    const vv: f64 = vf orelse 0.0;
    if (!st.started) {
        st.started = true;
        st.prev_c = cf;
        st.vpt = 0.0;
        return .{ .float = 0.0 };
    }
    if (cf != null and st.prev_c != null and st.prev_c.? != 0.0) {
        st.vpt += vv * ((cf.? - st.prev_c.?) / st.prev_c.?);
    }
    if (cf) |x| st.prev_c = x;
    return .{ .float = st.vpt };
}

/// `ta.cmf` — Chaikin money flow over a rolling money-flow/volume window.
pub fn cmf(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    high: Value,
    low: Value,
    volume: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .cmf = .{} });
    if (std.meta.activeTag(state.*) != .cmf) state.* = .{ .cmf = .{} };
    const st = &state.cmf;
    if (st.period != period or st.mf.max != p) {
        st.* = .{ .period = period, .mf = Window.init(p), .vol = Window.init(p) };
    }
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const c = sampleFinite(close);
    const v = sampleFinite(volume);
    const vv: f64 = v orelse 0.0;
    const clv: f64 = if (h == null or l == null or c == null)
        0.0
    else blk: {
        const rng = h.? - l.?;
        break :blk if (rng == 0.0) 0.0 else ((c.? - l.?) - (h.? - c.?)) / rng;
    };
    const mf = clv * vv;
    if (st.mf.isFull()) {
        st.mf_sum -= st.mf.oldest().?;
        st.vol_sum -= st.vol.oldest().?;
    }
    try st.mf.append(alloc, mf);
    try st.vol.append(alloc, vv);
    st.mf_sum += mf;
    st.vol_sum += vv;
    if (st.vol_sum > 0.0) return .{ .float = st.mf_sum / st.vol_sum };
    return .{ .float = 0.0 };
}

/// `ta.dpo` — displaced price `close[length/2+1] - SMA(close, length)`.
pub fn dpo(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    length: i64,
) Error!Value {
    if (length < 1) return .na;
    const p: usize = @intCast(length);
    const disp: usize = @intCast(@divTrunc(length, 2) + 1);
    const keep: usize = @max(p, disp);
    const state = try store.getOrCreate(alloc, site, .{ .dpo = .{} });
    if (std.meta.activeTag(state.*) != .dpo) state.* = .{ .dpo = .{} };
    const st = &state.dpo;
    if (st.length != length or st.window.max != keep) {
        st.* = .{ .length = length, .window = Window.init(keep) };
    }
    const x = sampleNumber(close);
    try st.window.append(alloc, x);
    if (st.window.len < p) return .na;
    const start = st.window.len - p;
    var total: f64 = 0;
    var i: usize = start;
    while (i < st.window.len) : (i += 1) {
        total += st.window.at(i) orelse return .na;
    }
    if (x == null) return .na;
    const sma_val = total / @as(f64, @floatFromInt(length));
    if (st.window.len < disp) return .na;
    const displaced = st.window.at(st.window.len - disp) orelse return .na;
    return .{ .float = displaced - sma_val };
}

/// `ta.kst` — Know Sure Thing: weighted ROC(1..4)/10.
pub fn kst(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    l1: i64,
    l2: i64,
    l3: i64,
    l4: i64,
) Error!Value {
    const lengths = [4]i64{ l1, l2, l3, l4 };
    var min_len = lengths[0];
    var max_len = lengths[0];
    for (lengths) |l| {
        if (l < min_len) min_len = l;
        if (l > max_len) max_len = l;
    }
    if (min_len < 1) return .na;
    const keep: usize = @intCast(max_len);
    const state = try store.getOrCreate(alloc, site, .{ .kst = .{} });
    if (std.meta.activeTag(state.*) != .kst) state.* = .{ .kst = .{} };
    const st = &state.kst;
    if (st.l1 != l1 or st.l2 != l2 or st.l3 != l3 or st.l4 != l4 or st.window.max != keep) {
        st.* = .{ .l1 = l1, .l2 = l2, .l3 = l3, .l4 = l4, .window = Window.init(keep) };
    }
    const x = sampleNumber(close);
    try st.window.append(alloc, x);
    if (st.window.len < keep or x == null) return .na;
    var rocs: [4]f64 = undefined;
    for (lengths, 0..) |length, k| {
        const base = st.window.at(st.window.len - @as(usize, @intCast(length))) orelse return .na;
        if (base == 0.0) {
            rocs[k] = 0.0;
        } else {
            rocs[k] = (x.? - base) / base * 100.0;
        }
    }
    return .{ .float = (rocs[0] * 1.0 + rocs[1] * 2.0 + rocs[2] * 3.0 + rocs[3] * 4.0) / 10.0 };
}

/// `ta.supertrend` — simplified band + direction tuple `[supertrend, dir]`.
pub fn supertrend(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    factor: f64,
    period: i64,
) Error![2]Value {
    if (period < 1) return .{ .na, .na };
    const state = try store.getOrCreate(alloc, site, .{ .supertrend = .{} });
    if (std.meta.activeTag(state.*) != .supertrend) state.* = .{ .supertrend = .{} };
    const st = &state.supertrend;
    if (st.factor != factor or st.period != period) st.* = .{ .factor = factor, .period = period };
    const atr_val = try atrStep(alloc, &st.atr, high, low, close, period);

    const h = sampleNumber(high);
    const l = sampleNumber(low);
    const c = sampleNumber(close);
    const current_high: f64 = h orelse 0.0;
    const current_low: f64 = l orelse 0.0;
    const current_close: f64 = c orelse current_high;
    const mid = (current_high + current_low) / 2.0;
    const atr_f: f64 = if (atr_val) |a| (if (std.math.isNan(a)) 0.0 else a) else 0.0;
    const direction: i64 = if (current_close >= mid) -1 else 1;
    const value = if (direction < 0) mid - factor * atr_f else mid + factor * atr_f;
    return .{ .{ .float = value }, .{ .int = direction } };
}

/// `ta.sar` — Parabolic SAR (PYNE's two-bar seed + Wilder step).
pub fn sar(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    start: f64,
    increment: f64,
    maximum: f64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .sar = .{} });
    if (std.meta.activeTag(state.*) != .sar) state.* = .{ .sar = .{} };
    const st = &state.sar;
    if (st.start != start or st.increment != increment or st.maximum != maximum) {
        st.* = .{ .start = start, .increment = increment, .maximum = maximum, .af = start };
    }
    const h = sampleNumber(high);
    const l = sampleNumber(low);

    if (!st.started) {
        if (h == null or l == null) return .na;
        st.sar = l.?;
        st.ep = h.?;
        st.started = true;
        st.trend = 1;
        st.af = start;
        st.seen = 1;
        st.l1 = l.?;
        st.l2 = l.?;
        st.h1 = h.?;
        st.h2 = h.?;
        return .na;
    }
    if (st.seen < 2) {
        const emit_h: f64 = h orelse 0.0;
        const emit_l: f64 = l orelse 0.0;
        st.seen = 2;
        st.l2 = st.l1;
        st.l1 = emit_l;
        st.h2 = st.h1;
        st.h1 = emit_h;
        return if (st.sar) |v| .{ .float = v } else .na;
    }
    const previous = st.sar orelse return .na;
    const ep = st.ep;
    if (h == null or l == null or ep == null) return .{ .float = previous };

    const hi_f = h.?;
    const lo_f = l.?;
    var ep_f = ep.?;
    const prev_f = previous;
    var trend = st.trend;
    var af = st.af;
    const clamp_l1 = st.l1 orelse lo_f;
    const clamp_l2 = st.l2 orelse lo_f;
    const clamp_h1 = st.h1 orelse hi_f;
    const clamp_h2 = st.h2 orelse hi_f;

    var sar_v = prev_f + af * (ep_f - prev_f);
    if (trend == 1) {
        if (hi_f > ep_f) {
            ep_f = hi_f;
            af = @min(af + increment, maximum);
        }
        if (lo_f < sar_v) {
            trend = -1;
            sar_v = ep_f;
            ep_f = lo_f;
            af = start;
        } else {
            sar_v = @min(sar_v, @min(clamp_l1, clamp_l2));
        }
    } else {
        if (lo_f < ep_f) {
            ep_f = lo_f;
            af = @min(af + increment, maximum);
        }
        if (hi_f > sar_v) {
            trend = 1;
            sar_v = ep_f;
            ep_f = hi_f;
            af = start;
        } else {
            sar_v = @max(sar_v, @max(clamp_h1, clamp_h2));
        }
    }
    st.l2 = st.l1;
    st.l1 = lo_f;
    st.h2 = st.h1;
    st.h1 = hi_f;
    st.sar = sar_v;
    st.ep = ep_f;
    st.trend = trend;
    st.af = af;
    return .{ .float = sar_v };
}

/// PYNE `_pivot_confirm_window`: left ties confirm, the right side must be a
/// strict extreme; `na` neighbours are skipped.
fn pivotConfirm(window: *const Window, left_bars: i64, right_bars: i64, is_high: bool) ?f64 {
    const need: usize = @intCast(left_bars + right_bars + 1);
    if (window.len < need) return null;
    const center_i = window.len - 1 - @as(usize, @intCast(right_bars));
    const val = window.at(center_i) orelse return null;
    const lo = center_i - @as(usize, @intCast(left_bars));
    const hi = center_i + @as(usize, @intCast(right_bars));
    var j = lo;
    while (j <= hi) : (j += 1) {
        if (j == center_i) continue;
        const other = window.at(j) orelse continue;
        const left_side = j < center_i;
        if (is_high) {
            if (if (left_side) other > val else other >= val) return null;
        } else {
            if (if (left_side) other < val else other <= val) return null;
        }
    }
    return val;
}

fn pivot(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    left_bars: i64,
    right_bars: i64,
    is_high: bool,
) Error!Value {
    if (left_bars < 0 or right_bars < 0) return .na;
    const need: usize = @intCast(@max(left_bars + right_bars + 1, 1));
    const state = try store.getOrCreate(alloc, site, if (is_high) .{ .pivothigh = .{} } else .{ .pivotlow = .{} });
    const st = if (is_high) blk: {
        if (std.meta.activeTag(state.*) != .pivothigh) state.* = .{ .pivothigh = .{} };
        break :blk &state.pivothigh;
    } else blk: {
        if (std.meta.activeTag(state.*) != .pivotlow) state.* = .{ .pivotlow = .{} };
        break :blk &state.pivotlow;
    };
    if (st.left != left_bars or st.right != right_bars or st.window.max != need) {
        st.* = .{ .left = left_bars, .right = right_bars, .window = Window.init(need) };
    }
    try st.window.append(alloc, sampleFinite(source));
    st.n += 1;
    if (st.n <= @as(usize, @intCast(left_bars + right_bars))) return .na;
    const v = pivotConfirm(&st.window, left_bars, right_bars, is_high) orelse return .na;
    return .{ .float = v };
}

/// `ta.pivothigh` — left/right confirmed pivot high.
pub fn pivothigh(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    left_bars: i64,
    right_bars: i64,
) Error!Value {
    return pivot(alloc, store, site, source, left_bars, right_bars, true);
}

/// `ta.pivotlow` — left/right confirmed pivot low.
pub fn pivotlow(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    left_bars: i64,
    right_bars: i64,
) Error!Value {
    return pivot(alloc, store, site, source, left_bars, right_bars, false);
}

/// `ta.donchian` — `[highest(high), lowest(low), midpoint]`.
pub fn donchian(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    period: i64,
) Error![3]Value {
    if (period < 1) return .{ .na, .na, .na };
    const state = try store.getOrCreate(alloc, site, .{ .donchian = .{} });
    if (std.meta.activeTag(state.*) != .donchian) state.* = .{ .donchian = .{} };
    const st = &state.donchian;
    if (st.period != period) st.* = .{ .period = period };
    const hi = try extremeStep(alloc, &st.hi, high, period, true);
    const lo = try extremeStep(alloc, &st.lo, low, period, false);
    if (hi == null or lo == null) return .{ .na, .na, .na };
    return .{
        .{ .float = hi.? },
        .{ .float = lo.? },
        .{ .float = (hi.? + lo.?) / 2.0 },
    };
}

/// `ta.ichimoku` — `[tenkan, kijun, senkou_a, senkou_b]`; Senkou B is 52 bars.
pub fn ichimoku(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    fast: i64,
    slow: i64,
) Error![4]Value {
    if (fast < 1 or slow < 1) return .{ .na, .na, .na, .na };
    const senkou_b_period: i64 = 52;
    const state = try store.getOrCreate(alloc, site, .{ .ichimoku = .{} });
    if (std.meta.activeTag(state.*) != .ichimoku) state.* = .{ .ichimoku = .{} };
    const st = &state.ichimoku;
    if (st.fast != fast or st.slow != slow) st.* = .{ .fast = fast, .slow = slow };
    const hi_fast = try extremeStep(alloc, &st.hi_fast, high, fast, true);
    const lo_fast = try extremeStep(alloc, &st.lo_fast, low, fast, false);
    const hi_slow = try extremeStep(alloc, &st.hi_slow, high, slow, true);
    const lo_slow = try extremeStep(alloc, &st.lo_slow, low, slow, false);
    const hi_b = try extremeStep(alloc, &st.hi_b, high, senkou_b_period, true);
    const lo_b = try extremeStep(alloc, &st.lo_b, low, senkou_b_period, false);

    const mid = struct {
        fn call(a: ?f64, b: ?f64) ?f64 {
            if (a == null or b == null) return null;
            return (a.? + b.?) / 2.0;
        }
    }.call;
    const tenkan = mid(hi_fast, lo_fast);
    const kijun = mid(hi_slow, lo_slow);
    const senkou_a = mid(tenkan, kijun);
    const senkou_b = mid(hi_b, lo_b);
    if (tenkan == null and kijun == null and senkou_a == null and senkou_b == null) {
        return .{ .na, .na, .na, .na };
    }
    return .{
        if (tenkan) |v| .{ .float = v } else .na,
        if (kijun) |v| .{ .float = v } else .na,
        if (senkou_a) |v| .{ .float = v } else .na,
        if (senkou_b) |v| .{ .float = v } else .na,
    };
}

/// PYNE's vwap anchor truthiness: `na`/zero false; a NaN float never resets.
fn vwapAnchorTruthy(v: Value) bool {
    return switch (v) {
        .na => false,
        .bool => |b| b,
        .int => |i| i != 0,
        .float => |f| f != 0.0 and !std.math.isNan(f),
        .string => |s| s.len != 0,
        .tuple => |items| items.len != 0,
        else => true,
    };
}

/// `ta.vwap` — cumulative VWAP with daily (bar-time) reset when no explicit
/// anchor is given, optional anchor reset, and optional 3-tuple stdev bands.
pub fn vwap(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    volume: Value,
    anchor: ?Value,
    stdev_mult: ?Value,
    bar_time: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .vwap = .{} });
    if (std.meta.activeTag(state.*) != .vwap) state.* = .{ .vwap = .{} };
    const st = &state.vwap;

    const has_anchor = anchor != null and anchor.? != .na;
    if (!has_anchor) {
        const day = @floor(@as(f64, @floatFromInt(bar_time)) / 86_400.0);
        if (st.day != null and day != st.day.?) {
            st.cum_pv = 0.0;
            st.cum_v = 0.0;
            st.cum_p2v = 0.0;
            st.n = 0;
            st.last_vwap = null;
            st.last_bands = null;
        }
        st.day = day;
    } else if (vwapAnchorTruthy(anchor.?)) {
        st.cum_pv = 0.0;
        st.cum_v = 0.0;
        st.cum_p2v = 0.0;
        st.n = 0;
        st.last_vwap = null;
        st.last_bands = null;
    }

    const price = sampleNumber(source) orelse {
        if (stdev_mult != null) {
            if (st.last_bands) |bands| {
                return .{ .tuple = try valueTuple3(alloc, bands[0], bands[1], bands[2]) };
            }
            return .{ .tuple = try valueTuple3(alloc, std.math.nan(f64), std.math.nan(f64), std.math.nan(f64)) };
        }
        return if (st.last_vwap) |v| .{ .float = v } else .na;
    };
    const v = sampleNumber(volume) orelse 0.0;
    st.cum_pv += price * v;
    st.cum_v += v;
    st.cum_p2v += price * price * v;
    st.n += 1;
    const vwap_val = if (st.cum_v != 0.0) st.cum_pv / st.cum_v else price;
    if (stdev_mult == null) {
        st.last_vwap = vwap_val;
        return .{ .float = vwap_val };
    }
    const m = sampleNumber(stdev_mult.?) orelse 0.0;
    var sd: f64 = 0.0;
    if (st.cum_v != 0.0) {
        var variance_value = st.cum_p2v / st.cum_v - vwap_val * vwap_val;
        if (variance_value < 0.0) variance_value = 0.0;
        sd = @sqrt(variance_value);
    }
    const bands = [3]f64{ vwap_val, vwap_val + sd * m, vwap_val - sd * m };
    st.last_vwap = vwap_val;
    st.last_bands = bands;
    return .{ .tuple = try valueTuple3(alloc, bands[0], bands[1], bands[2]) };
}

fn valueTuple3(alloc: std.mem.Allocator, a: f64, b: f64, c: f64) Error![]Value {
    const items = try alloc.alloc(Value, 3);
    items[0] = .{ .float = a };
    items[1] = .{ .float = b };
    items[2] = .{ .float = c };
    return items;
}

fn wadStep(
    alloc: std.mem.Allocator,
    st: *WadState,
    high: Value,
    low: Value,
    close: Value,
    volume: Value,
) Error!f64 {
    _ = alloc;
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const c = sampleFinite(close);
    const v = sampleFinite(volume);
    const vv: f64 = v orelse 0.0;
    if (!st.started) {
        st.started = true;
        st.prev = c;
        st.wad = 0.0;
        return 0.0;
    }
    const prev = st.prev;
    if (c != null and prev != null) {
        const hi = h orelse c.?;
        const lo = l orelse c.?;
        if (c.? > prev.?) {
            st.wad += vv * (c.? - lo);
        } else if (c.? < prev.?) {
            st.wad -= vv * (hi - c.?);
        }
    }
    if (c) |x| st.prev = x;
    return st.wad;
}

/// `ta.wad` — Williams accumulation/distribution.
pub fn wad(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    volume: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .wad = .{} });
    if (std.meta.activeTag(state.*) != .wad) state.* = .{ .wad = .{} };
    return .{ .float = try wadStep(alloc, &state.wad, high, low, close, volume) };
}

/// `ta.wvad` — WAD divided by the rolling volume sum (0 when the sum is 0).
pub fn wvad(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    volume: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .wvad = .{} });
    if (std.meta.activeTag(state.*) != .wvad) state.* = .{ .wvad = .{} };
    const st = &state.wvad;
    const wad_val = try wadStep(alloc, &st.wad, high, low, close, volume);
    if (period <= 0) return .{ .float = 0.0 };
    const p: usize = @intCast(period);
    if (st.period != period or st.vols.max != p) {
        st.period = period;
        st.vols = Window.init(p);
        st.vol_sum = 0;
    }
    const v = sampleFinite(volume);
    const vv: f64 = v orelse 0.0;
    if (st.vols.isFull()) st.vol_sum -= st.vols.oldest().?;
    try st.vols.append(alloc, vv);
    st.vol_sum += vv;
    if (st.vol_sum > 0.0) return .{ .float = wad_val / st.vol_sum };
    return .{ .float = 0.0 };
}

/// `ta.nvi` / `ta.pvi` — 1000-seeded volume index; `increase` selects PVI.
pub fn nviPvi(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    volume: Value,
    increase: bool,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, if (increase) .{ .pvi = .{} } else .{ .nvi = .{} });
    const st = if (increase) blk: {
        if (std.meta.activeTag(state.*) != .pvi) state.* = .{ .pvi = .{} };
        break :blk &state.pvi;
    } else blk: {
        if (std.meta.activeTag(state.*) != .nvi) state.* = .{ .nvi = .{} };
        break :blk &state.nvi;
    };
    const cf = sampleFinite(close);
    const vf = sampleFinite(volume);
    const vv: f64 = vf orelse 0.0;
    if (!st.started) {
        st.started = true;
        st.prev_c = cf;
        st.prev_v = vv;
        st.nvi = 1000.0;
        return .{ .float = 1000.0 };
    }
    const prev_c = st.prev_c;
    const prev_v = st.prev_v;
    if (cf != null and prev_c != null) {
        const close_change = if (prev_c.? != 0.0) (cf.? - prev_c.?) / prev_c.? else 0.0;
        const pv: f64 = prev_v orelse 0.0;
        const hit = if (increase) vv > pv else vv < pv;
        if (hit) st.nvi = st.nvi * (1.0 + close_change);
    }
    if (cf) |x| st.prev_c = x;
    st.prev_v = vv;
    return .{ .float = st.nvi };
}

/// `ta.iii` — intraday intensity index for the current bar (PYNE is per-bar,
/// not cumulative).
pub fn iii(high: Value, low: Value, close: Value) Value {
    const h = sampleNumber(high) orelse return .na;
    const l = sampleNumber(low) orelse return .na;
    const c = sampleNumber(close) orelse return .na;
    const tr_val = h - l;
    if (tr_val == 0.0) return .{ .float = 0.0 };
    return .{ .float = (2.0 * c - h - l) / tr_val };
}

/// Shared Pearson / beta / r-squared window state: append one pair per bar.
fn pairWindowStep(
    alloc: std.mem.Allocator,
    st: *CorrState,
    a: Value,
    b: Value,
    length: i64,
    strict: bool,
) Error!void {
    const p: usize = @intCast(length);
    if (st.period != length or st.a.max != p) {
        st.* = .{ .period = length, .a = Window.init(p), .b = Window.init(p) };
    }
    const av = if (strict) sampleStrictNumber(a) else sampleNumber(a);
    const bv = if (strict) sampleStrictNumber(b) else sampleNumber(b);
    try st.a.append(alloc, av);
    try st.b.append(alloc, bv);
}

/// `ta.correlation` — Pearson correlation over the last `length` pairs.
pub fn correlation(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source1: Value,
    source2: Value,
    length: i64,
) Error!Value {
    if (length < 2) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .correlation = .{} });
    if (std.meta.activeTag(state.*) != .correlation) state.* = .{ .correlation = .{} };
    const st = &state.correlation;
    try pairWindowStep(alloc, st, source1, source2, length, false);
    if (st.a.len < @as(usize, @intCast(length))) return .na;
    var n: usize = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    var i: usize = 0;
    while (i < st.a.len) : (i += 1) {
        const x = st.a.at(i) orelse continue;
        const y = st.b.at(i) orelse continue;
        n += 1;
        sx += x;
        sy += y;
    }
    if (n < 2) return .na;
    const nf = @as(f64, @floatFromInt(n));
    const mx = sx / nf;
    const my = sy / nf;
    var num: f64 = 0;
    var dx: f64 = 0;
    var dy: f64 = 0;
    i = 0;
    while (i < st.a.len) : (i += 1) {
        const xo = st.a.at(i);
        const yo = st.b.at(i);
        if (xo == null or yo == null) continue;
        const x = xo.?;
        const y = yo.?;
        num += (x - mx) * (y - my);
        dx += (x - mx) * (x - mx);
        dy += (y - my) * (y - my);
    }
    const denx = @sqrt(dx);
    const deny = @sqrt(dy);
    if (denx == 0.0 or deny == 0.0) return .na;
    return .{ .float = num / (denx * deny) };
}

/// `ta.beta` — cov(s1, s2) / var(s2) over the last `length` calendar samples.
pub fn beta(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source1: Value,
    source2: Value,
    length: i64,
) Error!Value {
    if (length < 1) return .na;
    const p: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .beta = .{} });
    if (std.meta.activeTag(state.*) != .beta) state.* = .{ .beta = .{} };
    const st = &state.beta;
    try pairWindowStep(alloc, st, source1, source2, length, true);
    if (st.a.len < p) return .na;
    var s1: f64 = 0;
    var s2: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        s1 += (st.a.at(i) orelse return .na);
        s2 += (st.b.at(i) orelse return .na);
    }
    const nf = @as(f64, @floatFromInt(length));
    const mean1 = s1 / nf;
    const mean2 = s2 / nf;
    var cov: f64 = 0;
    var var2: f64 = 0;
    i = 0;
    while (i < p) : (i += 1) {
        const x = st.a.at(i).?;
        const y = st.b.at(i).?;
        cov += (x - mean1) * (y - mean2);
        var2 += (y - mean2) * (y - mean2);
    }
    cov /= nf;
    var2 /= nf;
    if (var2 == 0.0) return .{ .float = 0.0 };
    return .{ .float = cov / var2 };
}

/// `ta.r_squared` — squared Pearson correlation, clipped to [0, 1].
pub fn rSquared(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source1: Value,
    source2: Value,
    length: i64,
) Error!Value {
    if (length < 1) return .na;
    const p: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .r_squared = .{} });
    if (std.meta.activeTag(state.*) != .r_squared) state.* = .{ .r_squared = .{} };
    const st = &state.r_squared;
    try pairWindowStep(alloc, st, source1, source2, length, true);
    if (st.a.len < p) return .na;
    var s1: f64 = 0;
    var s2: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        s1 += (st.a.at(i) orelse return .na);
        s2 += (st.b.at(i) orelse return .na);
    }
    const nf = @as(f64, @floatFromInt(length));
    const mean1 = s1 / nf;
    const mean2 = s2 / nf;
    var cov: f64 = 0;
    var var1: f64 = 0;
    var var2: f64 = 0;
    i = 0;
    while (i < p) : (i += 1) {
        const x = st.a.at(i).?;
        const y = st.b.at(i).?;
        cov += (x - mean1) * (y - mean2);
        var1 += (x - mean1) * (x - mean1);
        var2 += (y - mean2) * (y - mean2);
    }
    cov /= nf;
    var1 /= nf;
    var2 /= nf;
    if (var1 == 0.0 or var2 == 0.0) return .{ .float = 0.0 };
    const corr = cov / @sqrt(var1 * var2);
    const r2 = corr * corr;
    var clipped = r2;
    if (clipped < 0.0) clipped = 0.0;
    if (clipped > 1.0) clipped = 1.0;
    return .{ .float = clipped };
}

/// Shared population-moment window: `[window] -> ?f64` via `kind`.
fn momentStep(
    alloc: std.mem.Allocator,
    st: *MomentState,
    source: Value,
    period: i64,
    comptime kind: enum { kurtosis, skewness },
) Error!?f64 {
    if (period < 1) return null;
    const p: usize = @intCast(period);
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    try st.window.append(alloc, sampleStrictNumber(source));
    if (st.window.len < p) return null;
    var vals: usize = 0;
    var mean: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        const v = st.window.at(i) orelse return null;
        mean += v;
        vals += 1;
    }
    if (vals < p) return null;
    const nf = @as(f64, @floatFromInt(p));
    mean /= nf;
    var variance_value: f64 = 0;
    i = 0;
    while (i < p) : (i += 1) {
        const v = st.window.at(i).?;
        variance_value += (v - mean) * (v - mean);
    }
    variance_value /= nf;
    const std_dev = @sqrt(variance_value);
    if (std_dev == 0.0) return 0.0;
    if (kind == .kurtosis) {
        var fourth: f64 = 0;
        i = 0;
        while (i < p) : (i += 1) {
            const v = st.window.at(i).?;
            const d = v - mean;
            fourth += std.math.pow(f64, d, 4.0);
        }
        fourth /= nf;
        return fourth / std.math.pow(f64, std_dev, 4.0) - 3.0;
    }
    var third: f64 = 0;
    i = 0;
    while (i < p) : (i += 1) {
        const v = st.window.at(i).?;
        const d = v - mean;
        third += std.math.pow(f64, d, 3.0);
    }
    return third / (nf * std.math.pow(f64, std_dev, 3.0));
}

/// `ta.kurtosis` — population excess kurtosis.
pub fn kurtosis(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .kurtosis = .{} });
    if (std.meta.activeTag(state.*) != .kurtosis) state.* = .{ .kurtosis = .{} };
    const v = try momentStep(alloc, &state.kurtosis, source, period, .kurtosis);
    return if (v) |f| .{ .float = f } else .na;
}

/// `ta.skewness` — population third standardized moment.
pub fn skewness(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .skewness = .{} });
    if (std.meta.activeTag(state.*) != .skewness) state.* = .{ .skewness = .{} };
    const v = try momentStep(alloc, &state.skewness, source, period, .skewness);
    return if (v) |f| .{ .float = f } else .na;
}

// ---------------------------------------------------------------------------
// E9a — PYNE extension `ta.*` kernels
// ---------------------------------------------------------------------------
//
// Source of truth: PYNE 0.7.6 `technical_submodules/advanced.py`,
// `basic.py`, `common.py`, `moving_averages.py`, `oscillators.py`,
// `patterns.py`, `strategies.py`, `volatility.py`, `volume.py`, and the
// `_*_inc_update` helpers in `core.py`/`volume.py`. The extension family is
// PYNE-specific: several functions are documented heuristics with hardcoded
// constants (`fear_greed_index`, `market_condition`, the economic proxies,
// the synthesizer). They are ported literally, including those constants;
// they are not TradingView reference indicators.
//
// Dict returns become tuples in Python dict-insertion order (the same rule
// E4c used for `ta.donchian` / `ta.ichimoku`), because Pine has no dict
// literal and tuple destructuring is the observable surface.

fn numValue(f: ?f64) Value {
    return if (f) |v| .{ .float = v } else .na;
}

fn boolValue(b: bool) Value {
    return .{ .bool = b };
}

fn intValue(i: i64) Value {
    return .{ .int = i };
}

fn strValue(s: []const u8) Value {
    return .{ .string = s };
}

/// PYNE `isinstance(x, (int, float))`: bool is an int subclass, strings are
/// not numeric, and NaN is still a float.
fn pyNum(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        else => null,
    };
}

fn listItems(v: Value) ?[]const Value {
    return switch (v) {
        .array => |a| a.itemsSlice(),
        .tuple => |t| t,
        else => null,
    };
}

fn clampF(value: f64, lo: f64, hi: f64) f64 {
    var v = value;
    if (v < lo) v = lo;
    if (v > hi) v = hi;
    return v;
}

fn numericLast(items: []const Value) ?f64 {
    if (items.len == 0) return null;
    return pyNum(items[items.len - 1]);
}

fn numericFirst(items: []const Value) ?f64 {
    if (items.len == 0) return null;
    return pyNum(items[0]);
}

fn windowNumericCount(window: *const Window) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        if (window.at(i) != null) n += 1;
    }
    return n;
}

fn windowNumericSum(window: *const Window) f64 {
    var total: f64 = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        if (window.at(i)) |v| total += v;
    }
    return total;
}

fn windowNumericMax(window: *const Window) ?f64 {
    var found = false;
    var best: f64 = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        if (window.at(i)) |v| {
            if (!found or v > best) {
                best = v;
                found = true;
            }
        }
    }
    return if (found) best else null;
}

fn windowNumericMin(window: *const Window) ?f64 {
    var found = false;
    var best: f64 = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        if (window.at(i)) |v| {
            if (!found or v < best) {
                best = v;
                found = true;
            }
        }
    }
    return if (found) best else null;
}

/// `ta.acceleration_factor(momentum, period)` — PYNE `_acceleration_factor_inc_update`.
pub fn accelerationFactor(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    momentum: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 0.0 };
    const width: usize = @intCast(period + 1);
    const state = try store.getOrCreate(alloc, site, .{ .acceleration_factor = .{} });
    if (std.meta.activeTag(state.*) != .acceleration_factor) state.* = .{ .acceleration_factor = .{} };
    const st = &state.acceleration_factor;
    if (st.period != period or st.window.max != width) {
        st.* = .{ .period = period, .window = Window.init(width) };
    }
    try st.window.append(alloc, pyNum(momentum));
    if (st.window.len < width) return .{ .float = 0.0 };
    var count: usize = 0;
    var total: f64 = 0;
    var last: f64 = 0;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        if (st.window.at(i)) |v| {
            count += 1;
            last = v;
            total += v;
        }
    }
    if (count < 2) return .{ .float = 0.0 };
    const old_mom = (total - last) / @as(f64, @floatFromInt(count - 1));
    if (@abs(old_mom) < 1e-10) return .{ .float = 0.0 };
    return .{ .float = clampF((last - old_mom) / old_mom, -2.0, 2.0) };
}

/// One `_adx_inc_update` bar. `high`/`low`/`close` are the current samples.
fn adxStep(
    alloc: std.mem.Allocator,
    st: *AdxState,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
) Error!f64 {
    if (period <= 0) return 0.0;
    if (st.period != period) st.* = .{ .period = period };
    const h = sampleNumber(high);
    const l = sampleNumber(low);
    const c = sampleNumber(close);
    const prev_h = st.prev_h;
    const prev_l = st.prev_l;
    const prev_c = st.prev_c;
    st.prev_h = h;
    st.prev_l = l;
    st.prev_c = c;
    st.n += 1;

    var true_range: ?f64 = null;
    var plus_dm: f64 = std.math.nan(f64);
    var minus_dm: f64 = std.math.nan(f64);
    if (prev_h != null and prev_l != null and prev_c != null) {
        const hf = h orelse std.math.nan(f64);
        const lf = l orelse std.math.nan(f64);
        const ph = prev_h.?;
        const pl = prev_l.?;
        const pc = prev_c.?;
        true_range = pythonMax3(hf - lf, @abs(hf - pc), @abs(lf - pc));
        const high_diff = hf - ph;
        const low_diff = pl - lf;
        plus_dm = if (high_diff > low_diff and high_diff > 0.0) high_diff else 0.0;
        minus_dm = if (low_diff > high_diff and low_diff > 0.0) low_diff else 0.0;
    }

    const plus_in: ?f64 = if (std.math.isNan(plus_dm)) null else plus_dm;
    const minus_in: ?f64 = if (std.math.isNan(minus_dm)) null else minus_dm;
    const atr_v = try rmaStep(alloc, &st.rma_tr, true_range, period);
    const pd = try rmaStep(alloc, &st.rma_pdm, plus_in, period);
    const md = try rmaStep(alloc, &st.rma_mdm, minus_in, period);

    if (st.n < period) return 0.0;
    if (!st.rma_tr.seeded) return 0.0;

    var dx_in: ?f64 = null;
    if (atr_v == null or std.math.isNan(atr_v.?) or
        pd == null or std.math.isNan(pd.?) or
        md == null or std.math.isNan(md.?))
    {
        dx_in = null;
    } else if (atr_v.? == 0.0) {
        dx_in = 0.0;
    } else {
        const plus_di = 100.0 * pd.? / atr_v.?;
        const minus_di = 100.0 * md.? / atr_v.?;
        const denom = plus_di + minus_di;
        dx_in = if (denom == 0.0) 0.0 else 100.0 * @abs(plus_di - minus_di) / denom;
    }
    const adx_v = try rmaStep(alloc, &st.rma_dx, dx_in, period);
    if (adx_v == null or std.math.isNan(adx_v.?)) return 0.0;
    return adx_v.?;
}

/// `ta.adx(length)` — standalone ADX leg (PYNE `_adx_inc_update`).
pub fn adx(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 0.0 };
    const state = try store.getOrCreate(alloc, site, .{ .adx = .{} });
    if (std.meta.activeTag(state.*) != .adx) state.* = .{ .adx = .{} };
    return .{ .float = try adxStep(alloc, &state.adx, high, low, close, period) };
}

/// `ta.apo(source, fast, slow)` — `EMA(fast) - EMA(slow)`.
pub fn apo(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    fast: i64,
    slow: i64,
) Error!Value {
    if (fast <= 0 or slow <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .apo = .{} });
    if (std.meta.activeTag(state.*) != .apo) state.* = .{ .apo = .{} };
    const st = &state.apo;
    if (st.fast != fast or st.slow != slow) st.* = .{ .fast = fast, .slow = slow };
    const x = sampleFinite(source);
    const ef = try emaStep(alloc, &st.ema_fast, x, fast);
    const es = try emaStep(alloc, &st.ema_slow, x, slow);
    if (ef == null or es == null) return .na;
    return .{ .float = ef.? - es.? };
}

/// `ta.atr_normalized(high, low, close, period)` — `100 * ATR / close`.
pub fn atrNormalized(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .atr_normalized = .{} });
    if (std.meta.activeTag(state.*) != .atr_normalized) state.* = .{ .atr_normalized = .{} };
    const st = &state.atr_normalized;
    if (st.period != period) st.* = .{ .period = period };
    const atr_val = try atrStep(alloc, &st.atr, high, low, close, period);
    const c = sampleFinite(close);
    if (c == null or c.? == 0.0) return .na;
    if (atr_val == null or std.math.isNan(atr_val.?)) return .na;
    return .{ .float = (atr_val.? / c.?) * 100.0 };
}

/// `ta.atr_stop(atr_value, multiplier)` — `[long, short]` around the chart
/// close. `multiplier` is the last sample (default 2.0).
pub fn atrStop(atr_value: Value, multiplier: Value, close: Value) [2]Value {
    const a = pyNum(atr_value);
    if (a == null or a.? <= 0.0) return .{ .na, .na };
    const c = pyNum(close);
    if (c == null) return .{ .na, .na };
    const m = pyNum(multiplier) orelse 2.0;
    return .{
        .{ .float = c.? - a.? * m },
        .{ .float = c.? + a.? * m },
    };
}

/// `ta.bb_pct(length, std_dev)` — `%B` clamped to `[0, 100]`, chart close.
pub fn bbPct(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
    multiplier: f64,
) Error!Value {
    if (period < 1) return .na;
    if (period == 1) {
        const x = sampleFinite(source) orelse return .na;
        _ = x;
        return .{ .float = 50.0 };
    }
    const state = try store.getOrCreate(alloc, site, .{ .bb_pct = .{} });
    if (std.meta.activeTag(state.*) != .bb_pct) state.* = .{ .bb_pct = .{} };
    const st = &state.bb_pct;
    if (st.period != period) st.* = .{ .period = period };
    const out = try bbStep(alloc, &st.bb, source, period, multiplier);
    if (out[0] == null or out[1] == null or out[2] == null) return .na;
    const upper = out[1].?;
    const lower = out[2].?;
    if (upper == lower) return .{ .float = 50.0 };
    const x = sampleFinite(source) orelse return .na;
    const pct = ((x - lower) / (upper - lower)) * 100.0;
    return .{ .float = clampF(pct, 0.0, 100.0) };
}

/// `ta.comovement(series1, series2, length)` — percent of same-direction
/// changes in the last `length` samples.
pub fn comovement(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source1: Value,
    source2: Value,
    length: i64,
) Error!Value {
    if (length < 1) return .na;
    const n: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .comovement = .{} });
    if (std.meta.activeTag(state.*) != .comovement) state.* = .{ .comovement = .{} };
    const st = &state.comovement;
    if (st.length != length or st.a.max != n) {
        st.* = .{ .length = length, .a = Window.init(n), .b = Window.init(n) };
    }
    try st.a.append(alloc, pyNum(source1));
    try st.b.append(alloc, pyNum(source2));
    if (st.a.len < n) return .na;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (st.a.at(i) == null or st.b.at(i) == null) return .na;
    }
    if (n <= 1) return .{ .float = 0.0 };
    var same: usize = 0;
    i = 1;
    while (i < n) : (i += 1) {
        const da = st.a.at(i).? - st.a.at(i - 1).?;
        const db = st.b.at(i).? - st.b.at(i - 1).?;
        if (da * db > 0.0) same += 1;
    }
    return .{ .float = (@as(f64, @floatFromInt(same)) / @as(f64, @floatFromInt(n - 1))) * 100.0 };
}

/// `ta.cumulative_delta(close, volume, period)` — last-N signed volume.
pub fn cumulativeDelta(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    volume: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 0.0 };
    const n: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .cumulative_delta = .{} });
    if (std.meta.activeTag(state.*) != .cumulative_delta) state.* = .{ .cumulative_delta = .{} };
    const st = &state.cumulative_delta;
    if (st.period != period or st.close.max != n + 1 or st.volume.max != n) {
        st.* = .{
            .period = period,
            .close = Window.init(n + 1),
            .volume = Window.init(n),
        };
    }
    try st.close.append(alloc, pyNum(close));
    try st.volume.append(alloc, pyNum(volume) orelse 0.0);
    st.count += 1;
    if (st.count < period) return .{ .float = 0.0 };
    const offset = st.close.len - st.volume.len;
    var delta: f64 = 0;
    var j: usize = 0;
    while (j < st.volume.len) : (j += 1) {
        const idx = offset + j;
        const c_raw = st.close.at(idx);
        const c = c_raw orelse 0.0;
        const prev_raw = if (idx == 0) null else st.close.at(idx - 1);
        const c_prev = prev_raw orelse c;
        const v = st.volume.at(j) orelse 0.0;
        if (c > c_prev) {
            delta += v;
        } else if (c < c_prev) {
            delta -= v;
        }
    }
    return .{ .float = delta };
}

/// `ta.dmi(diLength, adxSmoothing)` — `[+DI, -DI, ADX]`.
pub fn dmi(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    di_len: i64,
    adx_smooth: i64,
) Error![3]Value {
    if (di_len < 1 or adx_smooth < 1) return .{ .na, .na, .na };
    const state = try store.getOrCreate(alloc, site, .{ .dmi = .{} });
    if (std.meta.activeTag(state.*) != .dmi) state.* = .{ .dmi = .{} };
    const st = &state.dmi;
    if (st.di_len != di_len or st.adx_smooth != adx_smooth) {
        const keep_adx = st.adx;
        st.* = .{ .di_len = di_len, .adx_smooth = adx_smooth };
        if (keep_adx.period == adx_smooth) st.adx = keep_adx;
    }
    const h = sampleNumber(high);
    const l = sampleNumber(low);
    const c = sampleNumber(close);
    const prev_h = st.prev_h;
    const prev_l = st.prev_l;
    const prev_c = st.prev_c;
    st.prev_h = h;
    st.prev_l = l;
    st.prev_c = c;

    var true_range: ?f64 = null;
    var plus_dm: f64 = 0.0;
    var minus_dm: f64 = 0.0;
    if (prev_h != null and prev_l != null and prev_c != null) {
        const hf = h orelse 0.0;
        const lf = l orelse 0.0;
        const ph = prev_h.?;
        const pl = prev_l.?;
        const pc = prev_c.?;
        true_range = pythonMax3(hf - lf, @abs(hf - pc), @abs(lf - pc));
        const high_diff = hf - ph;
        const low_diff = pl - lf;
        plus_dm = if (high_diff > low_diff and high_diff > 0.0) high_diff else 0.0;
        minus_dm = if (low_diff > high_diff and low_diff > 0.0) low_diff else 0.0;
    }

    const atr_v = try rmaStep(alloc, &st.rma_tr, true_range, di_len);
    const pd = try rmaStep(alloc, &st.rma_pdm, plus_dm, di_len);
    const md = try rmaStep(alloc, &st.rma_mdm, minus_dm, di_len);

    var plus_di: f64 = std.math.nan(f64);
    var minus_di: f64 = std.math.nan(f64);
    if (atr_v == null or std.math.isNan(atr_v.?) or
        pd == null or std.math.isNan(pd.?) or
        md == null or std.math.isNan(md.?))
    {
        if (atr_v != null and !std.math.isNan(atr_v.?) and atr_v.? != 0.0) {
            const pd_f = if (pd == null or std.math.isNan(pd.?)) 0.0 else pd.?;
            const md_f = if (md == null or std.math.isNan(md.?)) 0.0 else md.?;
            plus_di = 100.0 * pd_f / atr_v.?;
            minus_di = 100.0 * md_f / atr_v.?;
        } else if (atr_v != null and !std.math.isNan(atr_v.?) and atr_v.? == 0.0) {
            plus_di = 0.0;
            minus_di = 0.0;
        }
    } else if (atr_v.? == 0.0) {
        plus_di = 0.0;
        minus_di = 0.0;
    } else {
        plus_di = 100.0 * pd.? / atr_v.?;
        minus_di = 100.0 * md.? / atr_v.?;
    }

    const adx_v = try adxStep(alloc, &st.adx, high, low, close, adx_smooth);
    return .{
        if (std.math.isNan(plus_di)) .na else .{ .float = plus_di },
        if (std.math.isNan(minus_di)) .na else .{ .float = minus_di },
        .{ .float = adx_v },
    };
}

/// `ta.double_top_bottom(high, low, period)` — PYNE heuristic.
pub fn doubleTopBottom(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    period: i64,
) Error![3]Value {
    const off = [3]Value{ strValue("none"), .{ .float = 0.0 }, .{ .float = 0.0 } };
    if (period < 1) return off;
    const n: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .double_top_bottom = .{} });
    if (std.meta.activeTag(state.*) != .double_top_bottom) state.* = .{ .double_top_bottom = .{} };
    const st = &state.double_top_bottom;
    if (st.period != period or st.highs.max != n) {
        st.* = .{ .period = period, .highs = Window.init(n), .lows = Window.init(n) };
    }
    try st.highs.append(alloc, pyNum(high));
    try st.lows.append(alloc, pyNum(low));
    st.count += 1;
    if (st.count < period) return off;

    var hvals: usize = 0;
    var i: usize = 0;
    while (i < st.highs.len) : (i += 1) {
        if (st.highs.at(i) != null) hvals += 1;
    }
    if (hvals < 3) return off;
    const highs = try alloc.alloc(f64, hvals);
    var k: usize = 0;
    i = 0;
    while (i < st.highs.len) : (i += 1) {
        if (st.highs.at(i)) |v| {
            highs[k] = v;
            k += 1;
        }
    }
    var peaks: [64]f64 = undefined;
    var peak_count: usize = 0;
    peaks[0] = highs[0];
    peak_count = 1;
    i = 1;
    while (i + 1 < highs.len) : (i += 1) {
        if (highs[i] > highs[i - 1] and highs[i] > highs[i + 1]) {
            if (peak_count < peaks.len) {
                peaks[peak_count] = highs[i];
                peak_count += 1;
            }
        }
    }
    if (peak_count < 2) return off;
    const peak_diff = @abs(peaks[peak_count - 1] - peaks[peak_count - 2]);
    const avg_peak = (peaks[peak_count - 1] + peaks[peak_count - 2]) / 2.0;
    const strength = if (avg_peak > 0.0) 1.0 - @min(1.0, peak_diff / avg_peak) else 0.0;
    const low_val = windowNumericMin(&st.lows) orelse 0.0;
    return .{
        strValue("double_top"),
        .{ .float = strength },
        .{ .float = low_val - (avg_peak * 0.1) },
    };
}

/// `ta.ema_cross_signal(fast, slow, threshold)` — PYNE heuristic.
pub fn emaCrossSignal(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    fast_ema: Value,
    slow_ema: Value,
    threshold: Value,
) Error![3]Value {
    const off = [3]Value{ strValue("neutral"), .{ .float = 0.0 }, .{ .int = 0 } };
    const state = try store.getOrCreate(alloc, site, .{ .ema_cross_signal = .{} });
    if (std.meta.activeTag(state.*) != .ema_cross_signal) state.* = .{ .ema_cross_signal = .{} };
    const st = &state.ema_cross_signal;
    const curr_fast = pyNum(fast_ema) orelse 0.0;
    const curr_slow = pyNum(slow_ema) orelse 0.0;
    const th = pyNum(threshold) orelse 0.0;
    st.count += 1;
    const prev_fast = st.prev_fast;
    const prev_slow = st.prev_slow;
    if (st.count < 2 or prev_fast == null or prev_slow == null) {
        st.prev_fast = curr_fast;
        st.prev_slow = curr_slow;
        return off;
    }
    const diff = curr_fast - curr_slow;
    const prev_diff = prev_fast.? - prev_slow.?;
    const crossover = prev_diff <= 0.0 and diff > 0.0;
    const crossunder = prev_diff >= 0.0 and diff < 0.0;
    const strength = @abs(diff);
    const trend_direction: i64 = if (diff > 0.0) 1 else -1;
    const signal = if (crossover and strength > th)
        "buy"
    else if (crossunder and strength > th)
        "sell"
    else
        "neutral";
    st.prev_fast = curr_fast;
    st.prev_slow = curr_slow;
    return .{ strValue(signal), .{ .float = strength }, intValue(trend_direction) };
}

/// `ta.emv(length)` — ease of movement over the last `length` valid samples.
pub fn emv(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    volume: Value,
    length: i64,
) Error!Value {
    if (length < 1) return .na;
    const n: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .emv = .{} });
    if (std.meta.activeTag(state.*) != .emv) state.* = .{ .emv = .{} };
    const st = &state.emv;
    if (st.length != length or st.window.max != n) {
        const keep_prev_h = st.prev_h;
        const keep_prev_l = st.prev_l;
        const keep_started = st.started;
        st.* = .{ .length = length, .window = Window.init(n) };
        st.prev_h = keep_prev_h;
        st.prev_l = keep_prev_l;
        st.started = keep_started;
    }
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const vol = sampleFinite(volume);
    if (!st.started) {
        st.started = true;
        st.prev_h = h;
        st.prev_l = l;
        return .na;
    }
    var sample: ?f64 = null;
    if (h != null and l != null and st.prev_h != null and st.prev_l != null and vol != null and vol.? != 0.0) {
        const distance = ((h.? + l.?) / 2.0) - ((st.prev_h.? + st.prev_l.?) / 2.0);
        const box_height = h.? - l.?;
        if (box_height != 0.0) sample = distance / vol.?;
    }
    if (h) |v| st.prev_h = v;
    if (l) |v| st.prev_l = v;
    if (sample) |v| try st.window.append(alloc, v);
    if (st.window.len < n) return .na;
    return .{ .float = windowNumericSum(&st.window) / @as(f64, @floatFromInt(n)) };
}

/// `ta.engulfing(open, high, low, close)` — PYNE heuristic.
pub fn engulfing(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    open: Value,
    high: Value,
    low: Value,
    close: Value,
) Error![3]Value {
    _ = high;
    _ = low;
    const off = [3]Value{ .{ .bool = false }, .{ .bool = false }, .{ .float = 0.0 } };
    const state = try store.getOrCreate(alloc, site, .{ .engulfing = .{} });
    if (std.meta.activeTag(state.*) != .engulfing) state.* = .{ .engulfing = .{} };
    const st = &state.engulfing;
    const o = sampleFinite(open);
    const c = sampleFinite(close);
    st.count += 1;
    const prev_o = st.prev_o;
    const prev_c = st.prev_c;
    if (st.count < 2 or prev_o == null or prev_c == null or o == null or c == null) {
        st.prev_o = o;
        st.prev_c = c;
        return off;
    }
    const is_bullish = o.? < prev_c.? and c.? > prev_o.? and c.? > o.?;
    const is_bearish = o.? > prev_c.? and c.? < prev_o.? and c.? < o.?;
    var amount: f64 = 0.0;
    if (is_bullish) {
        amount = clampF((c.? - prev_o.?) / @abs(prev_o.? - prev_c.? + 0.0001), 0.0, 1.0);
    } else if (is_bearish) {
        amount = clampF((prev_o.? - c.?) / @abs(prev_c.? - prev_o.? + 0.0001), 0.0, 1.0);
    }
    st.prev_o = o;
    st.prev_c = c;
    return .{ .{ .bool = is_bullish }, .{ .bool = is_bearish }, .{ .float = amount } };
}

/// `ta.fractal(period)` — current-bar fractal flags against the last
/// `period + 1` samples (PYNE live-bar slice).
pub fn fractal(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    period: i64,
) Error![2]Value {
    const off = [2]Value{ .{ .bool = false }, .{ .bool = false } };
    if (period < 1) return off;
    const n: usize = @intCast(period);
    const cmp_len = n + 1;
    const need: i64 = 2 * period + 1;
    const state = try store.getOrCreate(alloc, site, .{ .fractal = .{} });
    if (std.meta.activeTag(state.*) != .fractal) state.* = .{ .fractal = .{} };
    const st = &state.fractal;
    if (st.period != period or st.highs.max != cmp_len) {
        st.* = .{ .period = period, .highs = Window.init(cmp_len), .lows = Window.init(cmp_len) };
    }
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    try st.highs.append(alloc, h);
    try st.lows.append(alloc, l);
    st.count += 1;
    if (st.count < need) return off;
    const hmax = windowNumericMax(&st.highs);
    const lmin = windowNumericMin(&st.lows);
    const is_high = h != null and hmax != null and h.? == hmax.?;
    const is_low = l != null and lmin != null and l.? == lmin.?;
    return .{ .{ .bool = is_high }, .{ .bool = is_low } };
}

/// `ta.inside_bar_pattern(high, low)` — current range inside the previous.
pub fn insideBarPattern(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .inside_bar_pattern = .{} });
    if (std.meta.activeTag(state.*) != .inside_bar_pattern) state.* = .{ .inside_bar_pattern = .{} };
    const st = &state.inside_bar_pattern;
    const curr_h = pyNum(high) orelse 0.0;
    const curr_l = pyNum(low) orelse 0.0;
    st.count += 1;
    const prev_h = st.prev_h;
    const prev_l = st.prev_l;
    if (st.count < 2 or prev_h == null or prev_l == null) {
        st.prev_h = curr_h;
        st.prev_l = curr_l;
        return .{ .bool = false };
    }
    const inside = curr_h < prev_h.? and curr_l > prev_l.?;
    st.prev_h = curr_h;
    st.prev_l = curr_l;
    return .{ .bool = inside };
}

/// `ta.klinger(high, low, close, volume, fast, slow)` — signed-volume
/// cumulant followed by two EMAs.
pub fn klinger(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    volume: Value,
    fast: i64,
    slow: i64,
) Error!Value {
    if (fast <= 0 or slow <= 0) return .na;
    const state = try store.getOrCreate(alloc, site, .{ .klinger = .{} });
    if (std.meta.activeTag(state.*) != .klinger) state.* = .{ .klinger = .{} };
    const st = &state.klinger;
    const c = sampleFinite(close);
    const v = sampleFinite(volume);
    const vv = v orelse 0.0;
    if (!st.started) {
        st.started = true;
        st.prev = c;
        st.cum = 0.0;
    } else {
        const prev = st.prev;
        var trv: f64 = 0.0;
        if (c != null and prev != null) {
            if (c.? > prev.?) {
                trv = vv;
            } else if (c.? < prev.?) {
                trv = -vv;
            }
        }
        st.cum += trv;
        if (c) |x| st.prev = x;
    }
    const cum_val = st.cum;
    const fast_v = try emaStep(alloc, &st.ema_fast, cum_val, fast);
    const slow_v = try emaStep(alloc, &st.ema_slow, cum_val, slow);
    if (fast_v == null or slow_v == null) return .na;
    return .{ .float = fast_v.? - slow_v.? };
}

/// `ta.liquidity_score(volume, volatility, spread, period)`.
pub fn liquidityScore(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    volume: Value,
    volatility: Value,
    spread: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 50.0 };
    const n: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .liquidity_score = .{} });
    if (std.meta.activeTag(state.*) != .liquidity_score) state.* = .{ .liquidity_score = .{} };
    const st = &state.liquidity_score;
    if (st.period != period or st.volume.max != n) {
        st.* = .{
            .period = period,
            .volume = Window.init(n),
            .volatility = Window.init(n),
            .spread = Window.init(n),
        };
    }
    try st.volume.append(alloc, pyNum(volume));
    try st.volatility.append(alloc, pyNum(volatility));
    try st.spread.append(alloc, pyNum(spread));
    if (st.volume.len < n or st.volatility.len < n or st.spread.len < n) {
        return .{ .float = 50.0 };
    }
    const nf = @as(f64, @floatFromInt(n));
    const vol_avg = windowNumericSum(&st.volume) / nf;
    const vol_score = @min(100.0, vol_avg / 100.0);
    const vola_avg = windowNumericSum(&st.volatility) / nf;
    const volatility_score = @max(0.0, 100.0 - vola_avg * 50.0);
    const spread_avg = windowNumericSum(&st.spread) / nf;
    const spread_score = @max(0.0, 100.0 - spread_avg * 100.0);
    const liquidity = vol_score * 0.4 + volatility_score * 0.3 + spread_score * 0.3;
    return .{ .float = clampF(liquidity, 0.0, 100.0) };
}

/// `ta.market_condition(close, atr, sma_period, stdev_period)`.
pub fn marketCondition(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    atr_value: Value,
    sma_period: i64,
    stdev_period: i64,
) Error!Value {
    const ranging = strValue("ranging");
    if (sma_period <= 0 or stdev_period <= 0) return ranging;
    const sma_n: usize = @intCast(sma_period);
    const stdev_n: usize = @intCast(stdev_period);
    const win = @max(sma_n, stdev_n);
    const state = try store.getOrCreate(alloc, site, .{ .market_condition = .{} });
    if (std.meta.activeTag(state.*) != .market_condition) state.* = .{ .market_condition = .{} };
    const st = &state.market_condition;
    if (st.sma_period != sma_period or st.stdev_period != stdev_period or st.window.max != win) {
        st.* = .{
            .sma_period = sma_period,
            .stdev_period = stdev_period,
            .window = Window.init(win),
        };
    }
    try st.window.append(alloc, pyNum(close));
    st.atr = pyNum(atr_value);
    if (st.window.len < win) return ranging;
    const current_close = pyNum(close) orelse 0.0;
    const current_atr = st.atr orelse 1.0;

    var sma_val: ?f64 = null;
    if (st.window.len >= sma_n) {
        var total: f64 = 0;
        var ok = true;
        var i: usize = st.window.len - sma_n;
        while (i < st.window.len) : (i += 1) {
            const v = st.window.at(i) orelse {
                ok = false;
                break;
            };
            total += v;
        }
        if (ok) sma_val = total / @as(f64, @floatFromInt(sma_n));
    }
    const current_sma = sma_val orelse current_close;

    var stdev_val: ?f64 = null;
    if (stdev_n >= 2 and st.window.len >= stdev_n) {
        var total: f64 = 0;
        var ok = true;
        var i: usize = st.window.len - stdev_n;
        while (i < st.window.len) : (i += 1) {
            const v = st.window.at(i) orelse {
                ok = false;
                break;
            };
            total += v;
        }
        if (ok) {
            const mean = total / @as(f64, @floatFromInt(stdev_n));
            var variance_value: f64 = 0;
            i = st.window.len - stdev_n;
            while (i < st.window.len) : (i += 1) {
                const v = st.window.at(i).?;
                variance_value += (v - mean) * (v - mean);
            }
            variance_value /= @as(f64, @floatFromInt(stdev_n));
            stdev_val = @sqrt(variance_value);
        }
    }

    if (stdev_val) |sd| {
        if (sd > current_atr * 1.5) return strValue("volatile");
    }
    if (current_close > current_sma and current_atr > 0.5) return strValue("trending_up");
    if (current_close < current_sma and current_atr > 0.5) return strValue("trending_down");
    return ranging;
}

// ---------------------------------------------------------------------------
// E9a — pure extension heuristics
// ---------------------------------------------------------------------------

/// `ta.advanced_breakout_detector(price, volume, level, lookback, vol_mult)`.
pub fn advancedBreakoutDetector(
    price: Value,
    volume: Value,
    level: f64,
    lookback: i64,
    vol_mult: f64,
) [3]Value {
    const off = [3]Value{ .{ .bool = false }, strValue("none"), .{ .float = 0.5 } };
    const price_items = listItems(price) orelse return off;
    const volume_items = listItems(volume) orelse return off;
    if (price_items.len < 2 or volume_items.len == 0 or lookback <= 0) return off;
    const current_price = numericLast(price_items) orelse 100.0;
    const prev_price = pyNum(price_items[price_items.len - 2]) orelse 100.0;
    const current_vol = numericLast(volume_items) orelse 1000.0;
    const start = if (@as(usize, @intCast(lookback)) >= volume_items.len)
        0
    else
        volume_items.len - @as(usize, @intCast(lookback));
    var vol_sum: f64 = 0;
    var vol_count: usize = 0;
    var i: usize = start;
    while (i < volume_items.len) : (i += 1) {
        if (pyNum(volume_items[i])) |v| {
            vol_sum += v;
            vol_count += 1;
        }
    }
    const avg_vol = if (vol_count == 0) 1000.0 else vol_sum / @as(f64, @floatFromInt(vol_count));
    const gap_breakout = current_price > level and prev_price <= level;
    const close_breakout = current_price > level and @abs(current_price - level) < 0.5;
    const volume_break = current_vol > avg_vol * (1.0 + vol_mult);
    const detected = gap_breakout or close_breakout or volume_break;
    const breakout_type = if (gap_breakout)
        "gap"
    else if (close_breakout and volume_break)
        "volume_break"
    else if (close_breakout)
        "close_above"
    else
        "none";
    const ratio = if (avg_vol == 0.0) 1.0 else current_vol / avg_vol;
    const pullback = @max(0.1, 0.8 - (ratio - 1.0) * 0.3);
    return .{ .{ .bool = detected }, strValue(breakout_type), .{ .float = pullback } };
}

/// `ta.bid_ask_imbalance(bid_size, ask_size, bid_price, ask_price)`.
pub fn bidAskImbalance(
    bid_size: f64,
    ask_size: f64,
    bid_price: f64,
    ask_price: f64,
) [2]Value {
    const total = bid_size + ask_size;
    if (total == 0.0) return .{ .{ .float = 0.0 }, .{ .float = 0.0 } };
    const imbalance = (bid_size - ask_size) / total;
    const spread = if (bid_price > 0.0) ask_price - bid_price else 0.0;
    return .{ .{ .float = imbalance }, .{ .float = spread } };
}

/// `ta.breakeven_level(entry, quantity, commission, slippage, direction)`.
pub fn breakevenLevel(
    entry: f64,
    qty: f64,
    commission: f64,
    slippage: f64,
    direction: i64,
) [3]Value {
    const cost = commission + slippage * qty;
    const impact = if (qty > 0.0) cost / qty else 0.0;
    const breakeven = if (direction >= 0) entry + impact else entry - impact;
    const move_req = if (entry > 0.0) @abs(breakeven - entry) / entry * 100.0 else 0.0;
    return .{
        .{ .float = breakeven },
        .{ .float = cost },
        .{ .float = move_req },
    };
}

/// `ta.breakout_detection(close, resistance, support)`.
pub fn breakoutDetection(close_val: f64, resistance: f64, support: f64) [3]Value {
    if (close_val > resistance) {
        const strength = if (resistance > 0.0) (close_val - resistance) / resistance * 100.0 else 0.0;
        return .{ .{ .bool = true }, strValue("resistance"), .{ .float = strength } };
    }
    if (close_val < support) {
        const strength = if (support > 0.0) (support - close_val) / support * 100.0 else 0.0;
        return .{ .{ .bool = true }, strValue("support"), .{ .float = strength } };
    }
    return .{ .{ .bool = false }, strValue("none"), .{ .float = 0.0 } };
}

/// `ta.contrarian_signal(sentiment, volatility, time_since_extreme)`.
pub fn contrarianSignal(sentiment: f64, volatility: f64, time_extreme: f64) [3]Value {
    if ((sentiment > 80.0 or sentiment < 20.0) and volatility > 2.0 and time_extreme < 5.0) {
        return .{ strValue("strong_contrarian"), .{ .float = 0.9 }, .{ .float = 0.8 } };
    }
    if (sentiment > 65.0 or sentiment < 35.0) {
        return .{ strValue("mild_contrarian"), .{ .float = 0.6 }, .{ .float = 0.6 } };
    }
    if (sentiment > 45.0 and sentiment < 55.0) {
        return .{ strValue("follow_crowd"), .{ .float = 0.3 }, .{ .float = 0.4 } };
    }
    return .{ strValue("neutral"), .{ .float = 0.5 }, .{ .float = 0.5 } };
}

/// `ta.correlation_filter(signal1, signal2, signal3, num_signals, threshold)`.
pub fn correlationFilter(
    sig1: Value,
    sig2: Value,
    sig3: Value,
    threshold: f64,
) [3]Value {
    const off = [3]Value{ .{ .bool = false }, .{ .float = 0.0 }, .{ .int = 0 } };
    const a = listItems(sig1);
    const b = listItems(sig2);
    const c = listItems(sig3);
    var last_vals: [3]f64 = undefined;
    var count: usize = 0;
    if (a) |items| {
        if (items.len > 0) {
            if (numericLast(items)) |v| {
                last_vals[count] = v;
                count += 1;
            }
        }
    }
    if (b) |items| {
        if (items.len > 0) {
            if (numericLast(items)) |v| {
                last_vals[count] = v;
                count += 1;
            }
        }
    }
    if (c) |items| {
        if (items.len > 0) {
            if (numericLast(items)) |v| {
                last_vals[count] = v;
                count += 1;
            }
        }
    }
    var valid_lists: usize = 0;
    if (a != null and a.?.len > 0) valid_lists += 1;
    if (b != null and b.?.len > 0) valid_lists += 1;
    if (c != null and c.?.len > 0) valid_lists += 1;
    if (valid_lists < 2 or count == 0) return off;
    var agreement: usize = 0;
    var divergence: usize = 0;
    var i: usize = 0;
    while (i + 1 < count) : (i += 1) {
        var j: usize = i + 1;
        while (j < count) : (j += 1) {
            if (last_vals[i] * last_vals[j] > 0.0) {
                agreement += 1;
            } else {
                divergence += 1;
            }
        }
    }
    const total_pairs = @as(f64, @floatFromInt(count * (count - 1))) / 2.0;
    const signal_agreement = if (total_pairs > 0.0)
        @as(f64, @floatFromInt(agreement)) / total_pairs * 100.0
    else
        0.0;
    return .{
        .{ .bool = signal_agreement / 100.0 >= threshold },
        .{ .float = signal_agreement },
        intValue(@intCast(divergence)),
    };
}

/// `ta.crowd_sentiment(price_agreement, volume_agreement, time_agreement)`.
pub fn crowdSentiment(price_agr: Value, vol_agr: Value, time_agr: Value) Value {
    const p = pyNum(price_agr) orelse 0.5;
    const v = pyNum(vol_agr) orelse 0.5;
    const t = pyNum(time_agr) orelse 0.5;
    return .{ .float = clampF(((p + v + t) / 3.0) * 100.0, 0.0, 100.0) };
}

/// `ta.divergence_detector(price, indicator, lookback)`.
pub fn divergenceDetector(price: Value, indicator: Value, lookback: i64) [3]Value {
    const off = [3]Value{ .{ .bool = false }, .{ .bool = false }, .{ .float = 0.0 } };
    if (lookback <= 0) return off;
    var one_price: [1]Value = .{price};
    var one_ind: [1]Value = .{indicator};
    const p_items = listItems(price) orelse one_price[0..];
    const i_items = listItems(indicator) orelse one_ind[0..];
    const n: usize = @intCast(lookback);
    if (p_items.len < n or i_items.len < n) return off;
    const p_start = p_items.len - n;
    const i_start = i_items.len - n;
    var p_vals: [64]f64 = undefined;
    var i_vals: [64]f64 = undefined;
    var p_count: usize = 0;
    var i_count: usize = 0;
    var k: usize = 0;
    while (k < n and p_count < p_vals.len) : (k += 1) {
        if (pyNum(p_items[p_start + k])) |v| {
            p_vals[p_count] = v;
            p_count += 1;
        }
    }
    k = 0;
    while (k < n and i_count < i_vals.len) : (k += 1) {
        if (pyNum(i_items[i_start + k])) |v| {
            i_vals[i_count] = v;
            i_count += 1;
        }
    }
    if (p_count < 2 or i_count < 2) return off;
    const p_first = p_vals[0];
    const p_last = p_vals[p_count - 1];
    const i_first = i_vals[0];
    const i_last = i_vals[i_count - 1];
    const bullish = p_last < p_first and i_last > i_first;
    const bearish = p_last > p_first and i_last < i_first;
    const strength = @min(1.0, @abs(i_last - i_first) / 100.0);
    return .{ .{ .bool = bullish }, .{ .bool = bearish }, .{ .float = strength } };
}

/// `ta.drawdown_recovery_level(peak, current, recovery_factor, period)`.
pub fn drawdownRecoveryLevel(peak: f64, current: f64, factor: f64, period: i64) [7]Value {
    const drawdown = if (peak > 0.0) (peak - current) / peak else 0.0;
    const recovery_needed = if (drawdown < 1.0) drawdown / (1.0 - drawdown) else 0.0;
    const estimate = @as(f64, @floatFromInt(period)) * factor;
    return .{
        .{ .float = peak },
        .{ .float = recovery_needed * 100.0 },
        .{ .float = estimate },
        .{ .float = 80.0 },
        .{ .float = drawdown * 100.0 },
        .{ .float = estimate },
        .{ .float = 0.8 },
    };
}

/// `ta.economic_impact_score(price_change, volatility, volume_change)`.
pub fn economicImpactScore(price_change: f64, volatility: f64, volume_change: f64) Value {
    const pc_score = @min(100.0, @abs(price_change) * 20.0);
    const vol_score = @min(100.0, volatility * 30.0);
    const vc_score = @min(100.0, volume_change * 25.0);
    const impact = (pc_score + vol_score + vc_score) / 3.0;
    return .{ .float = clampF(impact, 0.0, 100.0) };
}

/// `ta.employment_cycle_indicator(cyclical, defensive, unemployment)`.
pub fn employmentCycleIndicator(cyclical: Value, defensive: Value, unemployment: Value) Value {
    const cyc = listItems(cyclical) orelse return strValue("mid_cycle");
    const def = listItems(defensive) orelse return strValue("mid_cycle");
    const unemp_items = listItems(unemployment) orelse return strValue("mid_cycle");
    if (cyc.len == 0 or def.len == 0 or unemp_items.len == 0) return strValue("mid_cycle");
    var cyc_perf: f64 = 0.0;
    if (numericFirst(cyc)) |first| {
        if (numericLast(cyc)) |last| {
            if (first != 0.0) cyc_perf = (last - first) / first;
        }
    }
    var def_perf: f64 = 0.0;
    if (numericFirst(def)) |first| {
        if (numericLast(def)) |last| {
            if (first != 0.0) def_perf = (last - first) / first;
        }
    }
    const unemp = numericLast(unemp_items) orelse 0.05;
    if (cyc_perf > def_perf and unemp < 0.04) return strValue("early_cycle");
    if (cyc_perf > def_perf and unemp < 0.06) return strValue("mid_cycle");
    if (cyc_perf < def_perf and unemp > 0.05) return strValue("late_cycle");
    return strValue("recession");
}

/// `ta.expected_value(returns, probabilities)`.
pub fn expectedValue(returns: Value, probabilities: Value) Value {
    var one_r: [1]Value = .{returns};
    var one_p: [1]Value = .{probabilities};
    const r_items = listItems(returns) orelse one_r[0..];
    const p_items = listItems(probabilities) orelse one_p[0..];
    if (r_items.len != p_items.len) return .na;
    var total_prob: f64 = 0;
    var i: usize = 0;
    while (i < p_items.len) : (i += 1) {
        if (pyNum(p_items[i])) |p| total_prob += p;
    }
    if (total_prob == 0.0) return .{ .float = 0.0 };
    var ev: f64 = 0;
    i = 0;
    while (i < r_items.len) : (i += 1) {
        const r = pyNum(r_items[i]) orelse 0.0;
        const p = pyNum(p_items[i]) orelse 0.0;
        ev += r * p;
    }
    return .{ .float = ev / total_prob };
}

/// `ta.fear_greed_index(rsi, vix_proxy, put_call_ratio, breadth)`.
pub fn fearGreedIndex(rsi_value: Value, vix: Value, put_call: Value, breadth: Value) Value {
    const rsi_val = pyNum(rsi_value) orelse 50.0;
    const vix_val = pyNum(vix) orelse 2.0;
    const pc_val = pyNum(put_call) orelse 1.0;
    const b_val = pyNum(breadth) orelse 0.5;
    const rsi_fear = (rsi_val - 50.0) * 1.0;
    const vix_fear = (vix_val - 2.0) * 10.0;
    const pc_fear = (1.0 - pc_val) * 50.0;
    const b_fear = (b_val - 0.5) * 100.0;
    const fear_index = (rsi_fear + vix_fear + pc_fear + b_fear) / 4.0;
    return .{ .float = clampF(fear_index, -100.0, 100.0) };
}

/// `ta.gamma_levels(volatility, current_price, period)`.
pub fn gammaLevels(volatility: f64, current_price: f64, period: i64) [2]Value {
    if (period < 0) return .{ .na, .na };
    const vol_adjusted = volatility * @sqrt(@as(f64, @floatFromInt(period)));
    const distance = current_price * vol_adjusted;
    return .{ .{ .float = current_price + distance }, .{ .float = current_price - distance } };
}

/// `ta.gap_detector(high, low, prev_close)`.
pub fn gapDetector(high: Value, low: Value, prev_close: Value) [3]Value {
    const off = [3]Value{ .{ .float = 0.0 }, .{ .int = 0 }, .{ .float = 0.0 } };
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const pc = sampleFinite(prev_close);
    if (h == null or l == null or pc == null) return off;
    const upside = @max(0.0, l.? - pc.?);
    const downside = @max(0.0, pc.? - h.?);
    if (upside > downside) {
        return .{
            .{ .float = upside },
            .{ .int = 1 },
            .{ .float = if (pc.? != 0.0) upside / pc.? * 100.0 else 0.0 },
        };
    }
    if (downside > 0.0) {
        return .{
            .{ .float = downside },
            .{ .int = -1 },
            .{ .float = if (pc.? != 0.0) downside / pc.? * 100.0 else 0.0 },
        };
    }
    return off;
}

/// `ta.garman_klass(high, low, close, open)` — single-bar estimator.
pub fn garmanKlass(high: Value, low: Value, close: Value, open: Value) Value {
    var one_h: [1]Value = .{high};
    var one_l: [1]Value = .{low};
    var one_c: [1]Value = .{close};
    var one_o: [1]Value = .{open};
    const hs = listItems(high) orelse one_h[0..];
    const ls = listItems(low) orelse one_l[0..];
    const cs = listItems(close) orelse one_c[0..];
    const os = listItems(open) orelse one_o[0..];
    if (hs.len == 0 or ls.len == 0 or cs.len == 0 or os.len == 0) return .na;
    const h = numericLast(hs) orelse return .na;
    const l = numericLast(ls) orelse return .na;
    const c = numericLast(cs) orelse return .na;
    const o = numericLast(os) orelse return .na;
    if (h <= l or h <= 0.0 or c <= 0.0 or o <= 0.0) return .na;
    const hl = @log(h / l);
    const co = @log(c / o);
    const term1 = 0.5 * hl * hl;
    const term2 = (2.0 * @log(2.0) - 1.0) * co * co;
    const inside = term1 - term2;
    if (inside < 0.0) return .na;
    return .{ .float = @sqrt(inside) };
}

/// `ta.gdp_growth_proxy(breadth, volume, momentum)`.
pub fn gdpGrowthProxy(breadth: Value, volume: Value, momentum: Value) Value {
    const b = listItems(breadth) orelse return .{ .float = 0.0 };
    const v = listItems(volume) orelse return .{ .float = 0.0 };
    const m = listItems(momentum) orelse return .{ .float = 0.0 };
    if (b.len == 0 or v.len == 0 or m.len == 0) return .{ .float = 0.0 };
    const b_score = (numericLast(b) orelse 0.5) * 2.0 - 1.0;
    var v_change: f64 = 0.0;
    if (numericFirst(v)) |first| {
        if (numericLast(v)) |last| {
            if (first != 0.0) v_change = (last - first) / first * 100.0;
        }
    }
    const m_score = (numericLast(m) orelse 0.0) / 100.0;
    const gdp_est = b_score * 1.5 + (v_change / 100.0) + m_score;
    return .{ .float = clampF(gdp_est, -2.0, 4.0) };
}

/// `ta.hammer(open, high, low, close)` — single-bar shape heuristic.
pub fn hammer(open: Value, high: Value, low: Value, close: Value) [3]Value {
    const off = [3]Value{ .{ .bool = false }, .{ .bool = false }, .{ .float = 0.0 } };
    const o = sampleFinite(open);
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const c = sampleFinite(close);
    if (o == null or h == null or l == null or c == null) return off;
    const body = @abs(c.? - o.?);
    const total_range = h.? - l.?;
    const lower_wick = @min(o.?, c.?) - l.?;
    const upper_wick = h.? - @max(o.?, c.?);
    const is_doji = body < total_range * 0.1;
    const is_hammer = body > 0.0 and lower_wick > body * 2.0 and upper_wick < body;
    var strength: f64 = 0.0;
    if (is_doji) {
        strength = 1.0 - (body / (total_range + 0.0001));
    } else if (is_hammer) {
        strength = @min(1.0, lower_wick / (total_range + 0.0001));
    }
    return .{ .{ .bool = is_hammer }, .{ .bool = is_doji }, .{ .float = strength } };
}

/// `ta.inflation_proxy_indicator(usd_index, commodity_prices, bond_yields)`.
pub fn inflationProxyIndicator(usd_idx: Value, commodities: Value, yields: Value) Value {
    const u = listItems(usd_idx) orelse return .{ .float = 0.0 };
    const c = listItems(commodities) orelse return .{ .float = 0.0 };
    const y = listItems(yields) orelse return .{ .float = 0.0 };
    if (u.len == 0 or c.len == 0 or y.len == 0) return .{ .float = 0.0 };
    var usd_change: f64 = 0.0;
    if (numericFirst(u)) |first| {
        if (numericLast(u)) |last| {
            if (first != 0.0) usd_change = -((last - first) / first * 100.0);
        }
    }
    var comm_change: f64 = 0.0;
    if (numericFirst(c)) |first| {
        if (numericLast(c)) |last| {
            if (first != 0.0) comm_change = (last - first) / first * 100.0;
        }
    }
    var yields_change: f64 = 0.0;
    if (numericFirst(y)) |first| {
        if (numericLast(y)) |last| yields_change = last - first;
    }
    const pressure = usd_change * 0.3 + comm_change * 0.4 + yields_change * 0.3;
    return .{ .float = clampF(pressure * 10.0, -100.0, 100.0) };
}

/// `ta.intelligent_strategy_synthesizer(trend, momentum, volatility, volume,
/// market_condition, risk_profile)`.
pub fn intelligentStrategySynthesizer(
    trend: Value,
    momentum: Value,
    volatility: Value,
    volume: Value,
    market_condition: Value,
    risk_profile: Value,
) [9]Value {
    const t_items = listItems(trend) orelse &.{};
    const m_items = listItems(momentum) orelse &.{};
    const v_items = listItems(volatility) orelse &.{};
    const vol_items = listItems(volume) orelse &.{};
    var t_sum: f64 = 0;
    var t_count: usize = 0;
    var m_sum: f64 = 0;
    var m_count: usize = 0;
    var v_sum: f64 = 0;
    var v_count: usize = 0;
    var vol_sum: f64 = 0;
    var vol_count: usize = 0;
    for (t_items) |item| {
        if (pyNum(item)) |x| {
            t_sum += x;
            t_count += 1;
        }
    }
    for (m_items) |item| {
        if (pyNum(item)) |x| {
            m_sum += x;
            m_count += 1;
        }
    }
    for (v_items) |item| {
        if (pyNum(item)) |x| {
            v_sum += x;
            v_count += 1;
        }
    }
    for (vol_items) |item| {
        if (pyNum(item)) |x| {
            vol_sum += x;
            vol_count += 1;
        }
    }
    const trend_avg = if (t_count > 0) t_sum / @as(f64, @floatFromInt(t_count)) else 0.0;
    const momentum_avg = if (m_count > 0) m_sum / @as(f64, @floatFromInt(m_count)) else 0.0;
    const volatility_avg = if (v_count > 0) v_sum / @as(f64, @floatFromInt(v_count)) else 0.5;
    const volume_avg = if (vol_count > 0) vol_sum / @as(f64, @floatFromInt(vol_count)) else 0.0;
    const volatility_normalized = clampF(volatility_avg, 0.0, 1.0);
    const composite = trend_avg * 0.4 + momentum_avg * 0.35 + volume_avg * 0.25;
    const composite_signal = clampF(composite, -1.0, 1.0);
    var agreement: usize = 0;
    if (@abs(trend_avg) > 0.3) agreement += 1;
    if (@abs(momentum_avg) > 0.3) agreement += 1;
    if (@abs(volume_avg) > 0.3) agreement += 1;
    const base_confidence = @as(f64, @floatFromInt(agreement)) / 3.0;
    const confidence_level = clampF(base_confidence - volatility_normalized * 0.3, 0.1, 0.99);
    const market = switch (market_condition) {
        .string => |s| s,
        else => "ranging",
    };
    const risk = switch (risk_profile) {
        .string => |s| s,
        else => "balanced",
    };
    const recommendation = if (composite_signal > 0.6)
        (if (std.mem.eql(u8, risk, "aggressive")) "aggressive_long" else "conservative_long")
    else if (composite_signal > 0.2)
        "conservative_long"
    else if (composite_signal < -0.6)
        (if (std.mem.eql(u8, risk, "aggressive")) "aggressive_short" else "conservative_short")
    else if (composite_signal < -0.2)
        "conservative_short"
    else
        "hold";
    const risk_mult: f64 = if (std.mem.eql(u8, risk, "conservative"))
        0.5
    else if (std.mem.eql(u8, risk, "aggressive"))
        1.5
    else
        1.0;
    const risk_level = clampF(volatility_normalized * 50.0 * risk_mult, 0.0, 100.0);
    const abs_signal = @abs(composite_signal);
    const expected_return = abs_signal * 3.0;
    const holding_period = if (volatility_normalized > 0.7)
        "scalp"
    else if (volatility_normalized > 0.5)
        "day_trade"
    else if (abs_signal > 0.5)
        "swing"
    else
        "position";
    const stop_loss_priority: f64 = if (std.mem.eql(u8, recommendation, "aggressive_short") or
        std.mem.eql(u8, recommendation, "conservative_short"))
        -0.7
    else if (std.mem.eql(u8, recommendation, "aggressive_long") or
        std.mem.eql(u8, recommendation, "conservative_long"))
        -0.2
    else
        -0.15;
    const take_profit_priority: f64 = if (std.mem.eql(u8, recommendation, "aggressive_long") or
        std.mem.eql(u8, recommendation, "aggressive_short"))
        1.5
    else if (std.mem.eql(u8, recommendation, "conservative_long") or
        std.mem.eql(u8, recommendation, "conservative_short"))
        1.0
    else
        0.5;
    var regime_alignment: f64 = 50.0;
    if (std.mem.eql(u8, market, "trending_up")) {
        regime_alignment = if (composite_signal > 0.0)
            90.0
        else if (composite_signal > -0.3)
            60.0
        else
            30.0;
    } else if (std.mem.eql(u8, market, "trending_down")) {
        regime_alignment = if (composite_signal < 0.0)
            90.0
        else if (composite_signal < 0.3)
            60.0
        else
            30.0;
    } else if (std.mem.eql(u8, market, "ranging")) {
        regime_alignment = 50.0 + (1.0 - abs_signal) * 30.0;
    } else if (std.mem.eql(u8, market, "volatile")) {
        regime_alignment = 30.0 + abs_signal * 40.0;
    } else {
        regime_alignment = 40.0;
    }
    return .{
        .{ .float = composite_signal },
        .{ .float = confidence_level },
        strValue(recommendation),
        .{ .float = risk_level },
        .{ .float = expected_return },
        strValue(holding_period),
        .{ .float = stop_loss_priority },
        .{ .float = take_profit_priority },
        .{ .float = clampF(regime_alignment, 0.0, 100.0) },
    };
}

/// `ta.kelly_criterion(win_rate, avg_win, avg_loss)`.
pub fn kellyCriterion(win_rate: Value, avg_win: Value, avg_loss: Value) Value {
    const wr = clampF(pyNum(win_rate) orelse 0.5, 0.0, 1.0);
    const aw = pyNum(avg_win) orelse 1.0;
    const al = pyNum(avg_loss) orelse 1.0;
    if (@abs(aw) < 1e-10) return .{ .float = 0.0 };
    const kelly = (wr * aw - (1.0 - wr) * al) / aw;
    return .{ .float = @max(0.0, kelly) };
}

/// `ta.macd_signal(macd_line, signal_line)` — simple difference.
pub fn macdSignal(macd_line: Value, signal_line: Value) Value {
    if (macd_line.isStrictNa() or signal_line.isStrictNa()) return .na;
    const m = pyNum(macd_line) orelse return .na;
    const s = pyNum(signal_line) orelse return .na;
    return .{ .float = m - s };
}

// ---------------------------------------------------------------------------
// E9b — remaining PYNE extension `ta.*` kernels
// ---------------------------------------------------------------------------
//
// Source of truth: PYNE 0.7.6 `technical_submodules/{basic,common,advanced,
// oscillators,strategies,economics,volume}.py` and the incremental helpers in
// `core.py`. The extension family is PYNE-specific; the pure handlers below
// reproduce the documented heuristics literally, including hardcoded
// constants and default values. Dict returns are tuples in Python
// dict-insertion order (E4c/E9a rule), and a branch with a different literal
// key order (market_structure_pivot's fallback) keeps that order too.

const series_max: usize = 256;

fn ensureWindow(w: *Window, max: usize) void {
    if (w.max != max) w.* = Window.init(max);
}

/// PYNE `_series_last` for the argument shapes the evaluator can hand us:
/// a list/array last sample, or a bare scalar. `na` and non-numeric -> null.
fn lastNumber(v: Value) ?f64 {
    if (listItems(v)) |items| return numericLast(items);
    return pyNum(v);
}

/// Python `max(a, b)` / `min(a, b)` including the leading-NaN rule.
fn pyMax2(a: f64, b: f64) f64 {
    if (std.math.isNan(a)) return a;
    return if (b > a) b else a;
}

fn pyMin2(a: f64, b: f64) f64 {
    if (std.math.isNan(a)) return a;
    return if (b < a) b else a;
}

/// Python `max(window)` / `min(window)` over the kept samples. A leading NaN
/// wins because every comparison against it is false; later NaNs are ignored.
fn unaryExtreme(window: *const Window, comptime want_max: bool) Value {
    var found = false;
    var first: f64 = 0;
    var best: f64 = 0;
    var i: usize = 0;
    while (i < window.len) : (i += 1) {
        const raw = window.at(i) orelse continue;
        if (!found) {
            found = true;
            first = raw;
            best = raw;
            continue;
        }
        if (want_max) {
            if (raw > best) best = raw;
        } else if (raw < best) {
            best = raw;
        }
    }
    if (!found) return .na;
    if (std.math.isNan(first)) return .{ .float = first };
    return .{ .float = best };
}

/// `ta.max(x)` / `ta.min(x)` — PYNE's single-argument running extreme over
/// the last `_SERIES_MAX` (256) raw samples.
pub fn unaryMax(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    comptime want_max: bool,
) Error!Value {
    const state = try store.getOrCreate(
        alloc,
        site,
        if (want_max) .{ .max_unary = .{} } else .{ .min_unary = .{} },
    );
    const tag: std.meta.Tag(State) = if (want_max) .max_unary else .min_unary;
    if (std.meta.activeTag(state.*) != tag) {
        state.* = if (want_max) .{ .max_unary = .{} } else .{ .min_unary = .{} };
    }
    const st = if (want_max) &state.max_unary else &state.min_unary;
    ensureWindow(&st.window, series_max);
    try st.window.append(alloc, sampleNumber(source));
    return unaryExtreme(&st.window, want_max);
}

/// `ta.mean_reversion_score(close, sma, stdev, period)` — period is a warmup
/// gate, not a rolling window; last samples only after warmup.
pub fn meanReversionScore(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    sma_value: Value,
    stdev_value: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 50.0 };
    const state = try store.getOrCreate(alloc, site, .{ .mean_reversion_score = .{} });
    if (std.meta.activeTag(state.*) != .mean_reversion_score) {
        state.* = .{ .mean_reversion_score = .{} };
    }
    const st = &state.mean_reversion_score;
    st.count_c += 1;
    st.count_s += 1;
    if (st.count_c < period or st.count_s < period) return .{ .float = 50.0 };
    const c = lastNumber(close) orelse 100.0;
    const s = lastNumber(sma_value) orelse 100.0;
    const sd = lastNumber(stdev_value) orelse 1.0;
    if (sd == 0.0) return .{ .float = 50.0 };
    const distance = @abs(c - s) / sd;
    const score = @min(100.0, distance * 20.0);
    return .{ .float = clampF(score, 0.0, 100.0) };
}

/// `ta.momentum_filter(momentum, volume, period)` — volume-weighted mean of
/// the last `period` paired numeric samples; `vol_sum` includes numeric
/// volumes even when momentum is non-numeric.
pub fn momentumFilter(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    momentum: Value,
    volume: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 0.0 };
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .momentum_filter = .{} });
    if (std.meta.activeTag(state.*) != .momentum_filter) state.* = .{ .momentum_filter = .{} };
    const st = &state.momentum_filter;
    if (st.m.max != p or st.v.max != p) {
        st.* = .{ .m = Window.init(p), .v = Window.init(p) };
    }
    try st.m.append(alloc, sampleNumber(momentum));
    try st.v.append(alloc, sampleNumber(volume));
    if (st.m.len < p or st.v.len < p) return .{ .float = 0.0 };
    var vol_sum: f64 = 0;
    var i: usize = 0;
    while (i < st.v.len) : (i += 1) {
        if (st.v.at(i)) |v| vol_sum += v;
    }
    var numerator: f64 = 0;
    var pairs: usize = 0;
    i = 0;
    while (i < st.m.len) : (i += 1) {
        const m = st.m.at(i) orelse continue;
        const v = st.v.at(i) orelse continue;
        numerator += m * v;
        pairs += 1;
    }
    if (pairs == 0 or vol_sum == 0.0) return .{ .float = 0.0 };
    return .{ .float = numerator / vol_sum };
}

/// `ta.order_flow_imbalance(high, low, close, volume, period)`.
pub fn orderFlowImbalance(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    volume: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 0.0 };
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .order_flow_imbalance = .{} });
    if (std.meta.activeTag(state.*) != .order_flow_imbalance) {
        state.* = .{ .order_flow_imbalance = .{} };
    }
    const st = &state.order_flow_imbalance;
    if (st.h.max != p) {
        st.* = .{ .h = Window.init(p), .l = Window.init(p), .c = Window.init(p), .v = Window.init(p) };
    }
    try st.h.append(alloc, sampleNumber(high));
    try st.l.append(alloc, sampleNumber(low));
    try st.c.append(alloc, sampleNumber(close));
    try st.v.append(alloc, sampleNumber(volume));
    if (st.h.len < p or st.l.len < p) return .{ .float = 0.0 };
    var buy: f64 = 0;
    var sell: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        const h = st.h.at(i) orelse 0.0;
        const l = st.l.at(i) orelse 0.0;
        const c = st.c.at(i) orelse 0.0;
        const v = st.v.at(i) orelse 0.0;
        if (h > l) {
            const midpoint = (h + l) / 2.0;
            if (c > midpoint) buy += v else sell += v;
        }
    }
    const total = buy + sell;
    if (total == 0.0) return .{ .float = 0.0 };
    return .{ .float = (buy - sell) / total };
}

/// `ta.rsi_divergence(rsi_series, period)` — last `period+1` finite samples
/// scaled to [-1, 1]; 0 during warmup / with fewer than two finite values.
pub fn rsiDivergence(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 0.0 };
    const width: usize = @intCast(period + 1);
    const state = try store.getOrCreate(alloc, site, .{ .rsi_divergence = .{} });
    if (std.meta.activeTag(state.*) != .rsi_divergence) state.* = .{ .rsi_divergence = .{} };
    const st = &state.rsi_divergence;
    if (st.window.max != width) {
        st.* = .{ .window = Window.init(width), .count = 0 };
    }
    const x = sampleFinite(source);
    try st.window.append(alloc, x);
    st.count += 1;
    if (st.count <= period) return .{ .float = 0.0 };
    var count: usize = 0;
    var lo: f64 = 0;
    var hi: f64 = 0;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        if (st.window.at(i)) |v| {
            if (count == 0) {
                lo = v;
                hi = v;
            } else {
                if (v < lo) lo = v;
                if (v > hi) hi = v;
            }
            count += 1;
        }
    }
    const cur = x orelse return .{ .float = 0.0 };
    if (count < 2) return .{ .float = 0.0 };
    const span = hi - lo;
    if (span > 0.0) return .{ .float = (cur - lo) / span * 2.0 - 1.0 };
    return .{ .float = 0.0 };
}

/// `ta.sma_weighted(series, period, weight_type)` — linear / quadratic /
/// sqrt weights over the last `period` numeric samples; any `na` slot -> na.
pub fn smaWeighted(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    period: i64,
    weight_type: u8,
) Error!Value {
    if (period <= 0) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .sma_weighted = .{} });
    if (std.meta.activeTag(state.*) != .sma_weighted) state.* = .{ .sma_weighted = .{} };
    const st = &state.sma_weighted;
    if (st.period != period or st.weight_type != weight_type or st.window.max != p) {
        st.* = .{ .period = period, .weight_type = weight_type, .window = Window.init(p) };
    }
    try st.window.append(alloc, sampleNumber(source));
    if (st.window.len < p) return .na;
    var total: f64 = 0;
    var wsum: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        const v = st.window.at(i) orelse return .na;
        const fi: f64 = @floatFromInt(i + 1);
        const weight = switch (weight_type) {
            1 => fi * fi,
            2 => @sqrt(fi),
            else => fi,
        };
        total += v * weight;
        wsum += weight;
    }
    if (wsum <= 0.0) return .na;
    return .{ .float = total / wsum };
}

/// `ta.stoch_smooth(high, low, close, period, smooth_k, smooth_d)` — raw
/// stochastic over the last `period` bars, then EMA(smooth_k), EMA(smooth_d).
pub fn stochSmooth(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    high: Value,
    low: Value,
    close: Value,
    period: i64,
    smooth_k: i64,
    smooth_d: i64,
) Error!Value {
    if (period < 1 or smooth_k < 1 or smooth_d < 1) return .na;
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .stoch_smooth = .{} });
    if (std.meta.activeTag(state.*) != .stoch_smooth) state.* = .{ .stoch_smooth = .{} };
    const st = &state.stoch_smooth;
    if (st.period != period or st.smooth_k != smooth_k or st.smooth_d != smooth_d or st.h.max != p) {
        st.* = .{
            .period = period,
            .smooth_k = smooth_k,
            .smooth_d = smooth_d,
            .h = Window.init(p),
            .l = Window.init(p),
        };
    }
    const h = sampleFinite(high);
    const l = sampleFinite(low);
    const c = sampleFinite(close);
    try st.h.append(alloc, h);
    try st.l.append(alloc, l);
    var raw_stoch: ?f64 = null;
    if (c != null) {
        var poisoned = false;
        var i: usize = 0;
        while (i < st.h.len) : (i += 1) {
            if (st.h.at(i) == null or st.l.at(i) == null) {
                poisoned = true;
                break;
            }
        }
        if (!poisoned) {
            const hh = windowNumericMax(&st.h).?;
            const ll = windowNumericMin(&st.l).?;
            if (hh == ll) {
                raw_stoch = 50.0;
            } else {
                raw_stoch = 100.0 * (c.? - ll) / (hh - ll);
            }
        }
    }
    const k = try nestedEmaStep(alloc, &st.ema_k, raw_stoch, smooth_k);
    const d = try nestedEmaStep(alloc, &st.ema_d, k, smooth_d);
    return if (d) |v| .{ .float = v } else .na;
}

/// `ta.stochrsi(rsi_length, stoch_length)` — simple (non-Wilder) RSI ring,
/// then StochRSI over the last `stoch_length` RSI values; the signal is
/// `0.33 * stochrsi + 0.67 * previous signal` per call site.
pub fn stochRsi(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    rsi_length: i64,
    stoch_length: i64,
) Error![2]Value {
    const off = [2]Value{ .na, .na };
    if (rsi_length < 1 or stoch_length < 1) return off;
    const rp: usize = @intCast(rsi_length);
    const sp: usize = @intCast(stoch_length);
    const state = try store.getOrCreate(alloc, site, .{ .stochrsi = .{} });
    if (std.meta.activeTag(state.*) != .stochrsi) state.* = .{ .stochrsi = .{} };
    const st = &state.stochrsi;
    if (st.rsi_length != rsi_length or st.stoch_length != stoch_length or st.prices.max != rp or st.rsi_ring.max != sp) {
        st.* = .{
            .rsi_length = rsi_length,
            .stoch_length = stoch_length,
            .prices = Window.init(rp),
            .rsi_ring = Window.init(sp),
        };
    }
    const raw = lastNumber(close) orelse {
        return .{ .na, if (st.signal) |s| .{ .float = s } else .na };
    };
    try st.prices.append(alloc, raw);
    st.bars += 1;
    if (st.bars <= rsi_length) return off;
    if (st.prices.len < rp) return off;
    var gains: f64 = 0;
    var losses: f64 = 0;
    var i: usize = 1;
    while (i < st.prices.len) : (i += 1) {
        const prev = st.prices.at(i - 1).?;
        const cur = st.prices.at(i).?;
        const d = cur - prev;
        if (d > 0.0) {
            gains += d;
        } else {
            losses -= d;
        }
    }
    const avg_gain = gains / @as(f64, @floatFromInt(rsi_length));
    const avg_loss = losses / @as(f64, @floatFromInt(rsi_length));
    const rs = if (avg_loss != 0.0) avg_gain / avg_loss else 100.0;
    const rsi_val = 100.0 - (100.0 / (1.0 + rs));
    try st.rsi_ring.append(alloc, rsi_val);
    st.valid += 1;
    if (st.valid < stoch_length or st.rsi_ring.len < sp) return off;
    const rsi_high = windowNumericMax(&st.rsi_ring).?;
    const rsi_low = windowNumericMin(&st.rsi_ring).?;
    const rsi_range = rsi_high - rsi_low;
    const stochrsi_val: f64 = if (rsi_range == 0.0) 0.0 else (rsi_val - rsi_low) / rsi_range * 100.0;
    const prev_sig = st.signal orelse stochrsi_val;
    const signal = stochrsi_val * 0.33 + prev_sig * 0.67;
    st.signal = signal;
    return .{ .{ .float = stochrsi_val }, .{ .float = signal } };
}

/// `ta.volume_thrust(close, volume, volume_sma, sensitivity)`.
pub fn volumeThrust(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    close: Value,
    volume: Value,
    vol_sma: Value,
    sensitivity: f64,
) Error!Value {
    const state = try store.getOrCreate(alloc, site, .{ .volume_thrust = .{} });
    if (std.meta.activeTag(state.*) != .volume_thrust) state.* = .{ .volume_thrust = .{} };
    const st = &state.volume_thrust;
    ensureWindow(&st.closes, 2);
    if (!(close.isStrictNa() and st.n_c == 0)) {
        try st.closes.append(alloc, sampleNumber(close));
        st.n_c += 1;
    }
    if (!(volume.isStrictNa() and st.n_v == 0)) {
        st.v = sampleNumber(volume);
        st.n_v += 1;
    }
    if (!(vol_sma.isStrictNa() and st.n_vs == 0)) {
        st.vs = sampleNumber(vol_sma);
        st.n_vs += 1;
    }
    if (st.n_c < 1 or st.n_v < 1 or st.n_vs < 1) return .{ .bool = false };
    const c_val = st.closes.newest() orelse 100.0;
    const c_prev = if (st.closes.len > 1) (st.closes.at(st.closes.len - 2) orelse 100.0) else 100.0;
    const v_val = st.v orelse 1000.0;
    const vs_val = st.vs orelse 1000.0;
    const volume_spike = v_val > vs_val * (1.0 + sensitivity);
    const price_move = if (c_prev != 0.0) @abs(c_val - c_prev) / c_prev > 0.01 else false;
    return .{ .bool = volume_spike and price_move };
}

/// `ta.volume_momentum(volume, period)` — ROC of the period-SMA of numeric
/// volume (last N vs the previous N, shifted by one).
pub fn volumeMomentum(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    volume: Value,
    period: i64,
) Error!Value {
    if (period <= 0) return .{ .float = 0.0 };
    const p: usize = @intCast(period);
    const width = p + 1;
    const state = try store.getOrCreate(alloc, site, .{ .volume_momentum = .{} });
    if (std.meta.activeTag(state.*) != .volume_momentum) state.* = .{ .volume_momentum = .{} };
    const st = &state.volume_momentum;
    if (st.period != period or st.window.max != width) {
        st.* = .{ .period = period, .window = Window.init(width) };
    }
    if (sampleNumber(volume)) |v| try st.window.append(alloc, v);
    if (st.window.len < width) return .{ .float = 0.0 };
    var old_sum: f64 = 0;
    var new_sum: f64 = 0;
    var i: usize = 0;
    while (i < p) : (i += 1) {
        old_sum += st.window.at(i) orelse 0.0;
        new_sum += st.window.at(i + 1) orelse 0.0;
    }
    const old_vol = old_sum / @as(f64, @floatFromInt(period));
    const new_vol = new_sum / @as(f64, @floatFromInt(period));
    if (old_vol == 0.0) return .{ .float = 0.0 };
    const momentum = ((new_vol - old_vol) / old_vol) * 100.0;
    return .{ .float = clampF(momentum, -100.0, 100.0) };
}

/// `ta.volume_weighted_momentum(series, volume, length)`.
pub fn volumeWeightedMomentum(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    volume: Value,
    length: i64,
) Error!Value {
    if (length < 1) return .na;
    const n: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .volume_weighted_momentum = .{} });
    if (std.meta.activeTag(state.*) != .volume_weighted_momentum) {
        state.* = .{ .volume_weighted_momentum = .{} };
    }
    const st = &state.volume_weighted_momentum;
    if (st.length != length or st.p.max != n + 1 or st.v.max != n) {
        st.* = .{ .length = length, .p = Window.init(n + 1), .v = Window.init(n) };
    }
    try st.p.append(alloc, sampleNumber(source));
    try st.v.append(alloc, sampleNumber(volume));
    if (st.v.len < n) return .na;
    var momentum_sum: f64 = 0;
    var volume_sum: f64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const p_end = st.p.len - 1 - i;
        if (p_end == 0) break;
        const pv = st.p.at(p_end) orelse return .na;
        const pp = st.p.at(p_end - 1) orelse return .na;
        const vol = st.v.at(st.v.len - 1 - i) orelse 0.0;
        momentum_sum += (pv - pp) * vol;
        volume_sum += vol;
    }
    if (volume_sum > 0.0) return .{ .float = momentum_sum / volume_sum };
    return .{ .float = 0.0 };
}

/// `ta.volatility_regime(atr_series, period)` — low / medium / high / extreme.
pub fn volatilityRegime(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    atr_value: Value,
    period: i64,
) Error!Value {
    if (period < 1) return strValue("medium");
    const p: usize = @intCast(period);
    const state = try store.getOrCreate(alloc, site, .{ .volatility_regime = .{} });
    if (std.meta.activeTag(state.*) != .volatility_regime) state.* = .{ .volatility_regime = .{} };
    const st = &state.volatility_regime;
    if (st.period != period or st.window.max != p) {
        st.* = .{ .period = period, .window = Window.init(p) };
    }
    try st.window.append(alloc, sampleNumber(atr_value));
    if (st.window.len < p) return strValue("medium");
    var total_sum: f64 = 0;
    var count: usize = 0;
    var last: f64 = 0;
    var i: usize = 0;
    while (i < st.window.len) : (i += 1) {
        if (st.window.at(i)) |v| {
            total_sum += v;
            count += 1;
            last = v;
        }
    }
    if (count == 0) return strValue("medium");
    const avg = total_sum / @as(f64, @floatFromInt(count));
    if (last < avg * 0.5) return strValue("low");
    if (last > avg * 2.0) return strValue("extreme");
    if (last > avg * 1.3) return strValue("high");
    return strValue("medium");
}

/// Spearman rank correlation of time vs value ranks (PYNE `_rci_spearman`):
/// rank of index `a` is `#{b: vb < va} + #{b: vb == va and b < a}`.
fn rciSpearman(window: *const Window) ?f64 {
    const n = window.len;
    if (n < 2) return null;
    var vals: [series_max]f64 = undefined;
    var i: usize = 0;
    while (i < n) : (i += 1) vals[i] = window.at(i) orelse return null;
    var d2: f64 = 0;
    i = 0;
    while (i < n) : (i += 1) {
        var rank: usize = 0;
        var j: usize = 0;
        while (j < n) : (j += 1) {
            if (vals[j] < vals[i] or (vals[j] == vals[i] and j < i)) rank += 1;
        }
        const d: f64 = @as(f64, @floatFromInt(i)) - @as(f64, @floatFromInt(rank));
        d2 += d * d;
    }
    const nf: f64 = @floatFromInt(n);
    const denom = nf * (nf * nf - 1.0);
    if (denom == 0.0) return null;
    return 1.0 - (6.0 * d2) / denom;
}

/// `ta.rci(series, length)` — rank correlation index over the last `length`
/// samples; any `na`/NaN in the window -> na.
pub fn rci(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    length: i64,
) Error!Value {
    if (length < 2) return .na;
    const p: usize = @intCast(length);
    const state = try store.getOrCreate(alloc, site, .{ .rci = .{} });
    if (std.meta.activeTag(state.*) != .rci) state.* = .{ .rci = .{} };
    const st = &state.rci;
    if (st.period != length or st.window.max != p) {
        st.* = .{ .period = length, .window = Window.init(p) };
    }
    try st.window.append(alloc, sampleFinite(source));
    if (st.window.len < p) return .na;
    return if (rciSpearman(&st.window)) |v| .{ .float = v } else .na;
}

/// `ta.zigzag(source, percent_threshold)` — last two numeric samples.
pub fn zigzag(
    alloc: std.mem.Allocator,
    store: *Store,
    site: usize,
    source: Value,
    threshold: Value,
) Error![3]Value {
    const off = [3]Value{ .{ .float = std.math.nan(f64) }, .{ .float = std.math.nan(f64) }, .{ .int = 0 } };
    const state = try store.getOrCreate(alloc, site, .{ .zigzag = .{} });
    if (std.meta.activeTag(state.*) != .zigzag) state.* = .{ .zigzag = .{} };
    const st = &state.zigzag;
    ensureWindow(&st.window, 2);
    if (sampleNumber(source)) |x| try st.window.append(alloc, x);
    if (st.window.len < 2) return off;
    const th = pyNum(threshold) orelse 5.0;
    const a = st.window.at(0).?;
    const b = st.window.at(1).?;
    const recent_high = pyMax2(a, b);
    const recent_low = pyMin2(a, b);
    const percent_change = if (recent_low != 0.0) (recent_high - recent_low) / recent_low * 100.0 else 0.0;
    const direction: i64 = if (recent_high == b) 1 else -1;
    const dir: i64 = if (percent_change > th) 1 else direction;
    return .{ .{ .float = recent_high }, .{ .float = recent_low }, .{ .int = dir } };
}

/// `ta.market_structure_pivot(high, low, close, period, mode)`.
/// The fallback branch returns `(pivot_price, strength, structure)`; the
/// normal branch returns `(pivot_price, structure, strength)` — PYNE's literal
/// dict insertion order differs between the two branches.
pub fn marketStructurePivot(
    high: Value,
    low: Value,
    close: Value,
    period: i64,
    mode_value: i64,
) [3]Value {
    const fallback = [3]Value{
        .{ .float = 100.0 },
        .{ .float = 50.0 },
        strValue("neutral"),
    };
    const hs = listItems(high) orelse return fallback;
    const ls = listItems(low) orelse return fallback;
    const cs = listItems(close) orelse return fallback;
    if (hs.len == 0 or ls.len == 0 or cs.len == 0 or period <= 0) return fallback;
    const p: usize = @intCast(period);
    if (hs.len < p or ls.len < p or cs.len < p) return fallback;
    var h_vals: usize = 0;
    var l_vals: usize = 0;
    var pivot_high: f64 = 0;
    var pivot_low: f64 = 0;
    var i: usize = hs.len - p;
    while (i < hs.len) : (i += 1) {
        if (pyNum(hs[i])) |v| {
            if (h_vals == 0 or v > pivot_high) pivot_high = v;
            h_vals += 1;
        }
    }
    i = ls.len - p;
    while (i < ls.len) : (i += 1) {
        if (pyNum(ls[i])) |v| {
            if (l_vals == 0 or v < pivot_low) pivot_low = v;
            l_vals += 1;
        }
    }
    if (h_vals == 0 or l_vals == 0) return fallback;
    const pivot_price = (pivot_high + pivot_low) / 2.0;
    const pivot_range = pivot_high - pivot_low;
    var structure: []const u8 = undefined;
    var strength: f64 = undefined;
    if (mode_value == 0) {
        structure = "fractal";
        strength = @min(100.0, pivot_range * 2.0);
    } else if (mode_value == 1) {
        structure = "swing";
        strength = @min(100.0, pivot_range * 1.5);
    } else {
        structure = "block";
        strength = @min(100.0, pivot_range * 0.5);
    }
    return .{ .{ .float = pivot_price }, strValue(structure), .{ .float = strength } };
}

/// `ta.market_timing_index(trend, momentum, volatility, sentiment)`.
pub fn marketTimingIndex(trend: f64, momentum: f64, volatility: f64, sentiment: f64) [6]Value {
    const score = trend * 0.3 + momentum * 0.3 + volatility * 0.2 + sentiment * 0.2;
    const recommendation = if (score > 80.0)
        "strong_buy"
    else if (score > 60.0)
        "buy"
    else if (score < 20.0)
        "strong_sell"
    else if (score < 40.0)
        "sell"
    else
        "hold";
    return .{
        .{ .float = score },
        strValue(recommendation),
        strValue(if (@abs(trend) > 50.0) "trending" else "ranging"),
        .{ .float = score },
        strValue(if (score > 80.0) "optimal_long" else "neutral"),
        .{ .float = 0.85 },
    };
}

/// `ta.mean_reversion_entry(price, sma, stdev, period, threshold)`.
pub fn meanReversionEntry(
    price: Value,
    sma_value: Value,
    stdev_value: Value,
    threshold: f64,
) [8]Value {
    const p = lastNumber(price) orelse 0.0;
    const s = lastNumber(sma_value) orelse 0.0;
    const sd = lastNumber(stdev_value) orelse 1.0;
    const z_score = if (sd != 0.0) (p - s) / sd else 0.0;
    return .{
        .{ .float = 100.0 },
        .{ .float = 95.0 },
        .{ .float = 105.0 },
        .{ .float = 0.7 },
        .{ .float = 0.75 },
        .{ .float = 105.0 },
        .{ .float = z_score },
        .{ .bool = @abs(z_score) > threshold },
    };
}

/// `ta.momentum_divergence(price, momentum_fast, momentum_slow)`.
pub fn momentumDivergence(price: Value, mom_fast: Value, mom_slow: Value) [3]Value {
    const fallback = [3]Value{ strValue("none"), .{ .float = 0.0 }, .{ .int = 0 } };
    const ps = listItems(price) orelse return fallback;
    const fs = listItems(mom_fast) orelse return fallback;
    const ss = listItems(mom_slow) orelse return fallback;
    if (ps.len < 2 or fs.len < 2 or ss.len < 2) return fallback;
    var pv: [2]f64 = undefined;
    var fv: [2]f64 = undefined;
    var sv: [2]f64 = undefined;
    var pc: usize = 0;
    var fc: usize = 0;
    var sc: usize = 0;
    var i: usize = ps.len - 2;
    while (i < ps.len) : (i += 1) {
        if (pyNum(ps[i])) |v| {
            pv[pc] = v;
            pc += 1;
        }
    }
    i = fs.len - 2;
    while (i < fs.len) : (i += 1) {
        if (pyNum(fs[i])) |v| {
            fv[fc] = v;
            fc += 1;
        }
    }
    i = ss.len - 2;
    while (i < ss.len) : (i += 1) {
        if (pyNum(ss[i])) |v| {
            sv[sc] = v;
            sc += 1;
        }
    }
    if (pc < 2 or fc < 2 or sc < 2) return fallback;
    const price_lower = pv[1] < pv[0];
    const mf_higher = fv[1] > fv[0];
    const ms_higher = sv[1] > sv[0];
    const bullish = price_lower and mf_higher and ms_higher;
    const bearish = !price_lower and !mf_higher and !ms_higher;
    const div_type: []const u8 = if (bullish) "bullish" else if (bearish) "bearish" else "none";
    const strength = @min(1.0, @abs(fv[1] - fv[0]) / 100.0);
    return .{ strValue(div_type), .{ .float = strength }, .{ .int = 1 } };
}

/// `ta.multi_timeframe_signal(short, mid, long, w_short, w_mid, w_long)`.
pub fn multiTimeframeSignal(
    sig_short: f64,
    sig_mid: f64,
    sig_long: f64,
    w_short: f64,
    w_mid: f64,
    w_long: f64,
) [3]Value {
    const combined = sig_short * w_short + sig_mid * w_mid + sig_long * w_long;
    const combined_signal = clampF(combined, -1.0, 1.0);
    var agreement: i64 = 0;
    if (sig_short > 0.0 and sig_mid > 0.0 and sig_long > 0.0) {
        agreement = 3;
    } else if (sig_short > 0.0 and sig_mid > 0.0) {
        agreement = 2;
    } else if (sig_mid > 0.0 and sig_long > 0.0) {
        agreement = 2;
    } else if (sig_short > 0.0 and sig_long > 0.0) {
        agreement = 2;
    } else if (sig_short < 0.0 and sig_mid < 0.0 and sig_long < 0.0) {
        agreement = 3;
    } else if (sig_short < 0.0 and sig_mid < 0.0) {
        agreement = 2;
    } else if (sig_mid < 0.0 and sig_long < 0.0) {
        agreement = 2;
    } else if (sig_short < 0.0 and sig_long < 0.0) {
        agreement = 2;
    }
    const alignment = @as(f64, @floatFromInt(agreement)) / 3.0 * 100.0;
    return .{ .{ .float = combined_signal }, .{ .int = agreement }, .{ .float = alignment } };
}

/// `ta.optimal_entry_zone(high, low, close, period)` — returns 3 values on the
/// empty-close fallback and 7 values normally (PYNE's two literal dicts).
pub fn optimalEntryZone(high: Value, low: Value, close: Value, out: *[7]Value) usize {
    _ = high;
    _ = low;
    const fallback = [3]Value{ .{ .float = 0.0 }, .{ .float = 0.0 }, .{ .float = 0.0 } };
    const cs = listItems(close) orelse {
        @memcpy(out[0..3], &fallback);
        return 3;
    };
    if (cs.len == 0) {
        @memcpy(out[0..3], &fallback);
        return 3;
    }
    const c = numericLast(cs) orelse 0.0;
    out.* = .{
        .{ .float = c * 0.99 },
        .{ .float = c * 1.01 },
        .{ .float = c },
        .{ .float = c * 0.99 },
        .{ .float = c * 1.01 },
        .{ .float = c },
        .{ .float = 85.0 },
    };
    return 7;
}

/// `ta.position_sizing(account, risk_pct, entry, stop)`.
pub fn positionSizing(account: f64, risk_pct: f64, entry: f64, stop: f64) f64 {
    const risk_amount = account * (risk_pct / 100.0);
    const stop_distance = entry - stop;
    if (@abs(stop_distance) < 1e-10) return 0.0;
    return @max(0.0, risk_amount / @abs(stop_distance));
}

/// `ta.position_sizing_score(account_risk, volatility, conviction, correlation)`.
pub fn positionSizingScore(risk: f64, volatility: f64, conviction: f64, corr: f64) [4]Value {
    var score = (risk / (volatility + 0.1)) * conviction * (1.0 - corr);
    score = clampF(score, 0.0, 1.0);
    score *= 0.1;
    return .{
        .{ .float = score * 100.0 },
        .{ .float = score },
        .{ .float = score * 0.5 },
        .{ .float = 1.0 - corr },
    };
}

/// `ta.probability_of_movement(current, target, atr, period)`.
pub fn probabilityOfMovement(current: f64, target: f64, atr_value: f64, period: i64) f64 {
    if (@abs(current) < 1e-10 or @abs(atr_value) < 1e-10) return 0.5;
    const distance = @abs(target - current);
    const expected_move = atr_value * @sqrt(@as(f64, @floatFromInt(period)));
    if (expected_move == 0.0) return 0.5;
    const probability = @min(1.0, distance / expected_move) * 0.8 + 0.1;
    return clampF(probability, 0.0, 1.0);
}

/// `ta.pullback_bounce_level(high, low, close, trend_direction, lookback)`.
pub fn pullbackBounceLevel(
    high: Value,
    low: Value,
    close: Value,
    trend_dir: i64,
    lookback: i64,
) [3]Value {
    const fallback = [3]Value{ .{ .float = 100.0 }, .{ .float = 0.5 }, .{ .float = 50.0 } };
    const hs = listItems(high) orelse return fallback;
    const ls = listItems(low) orelse return fallback;
    const cs = listItems(close) orelse return fallback;
    if (hs.len == 0 or ls.len == 0 or cs.len == 0 or lookback <= 0) return fallback;
    const n: usize = @intCast(lookback);
    var h_vals: usize = 0;
    var l_vals: usize = 0;
    var swing_high: f64 = 0;
    var swing_low: f64 = 0;
    var i: usize = if (n >= hs.len) 0 else hs.len - n;
    while (i < hs.len) : (i += 1) {
        if (pyNum(hs[i])) |v| {
            if (h_vals == 0 or v > swing_high) swing_high = v;
            h_vals += 1;
        }
    }
    i = if (n >= ls.len) 0 else ls.len - n;
    while (i < ls.len) : (i += 1) {
        if (pyNum(ls[i])) |v| {
            if (l_vals == 0 or v < swing_low) swing_low = v;
            l_vals += 1;
        }
    }
    if (h_vals == 0 or l_vals == 0) return fallback;
    const swing_range = swing_high - swing_low;
    const fib_level = if (trend_dir > 0)
        swing_low + swing_range * 0.382
    else
        swing_high - swing_range * 0.382;
    const bounce = if (swing_high != 0.0) @min(0.95, 0.5 + (swing_range / swing_high) * 1.0) else 0.5;
    const support = if (swing_high != 0.0) @min(100.0, (swing_range / swing_high) * 100.0) else 0.0;
    return .{ .{ .float = fib_level }, .{ .float = bounce }, .{ .float = support } };
}

/// `ta.regime_adaptive_signal(strength, volatility_regime, trend_regime, period)`.
pub fn regimeAdaptiveSignal(
    strength_in: f64,
    vol_regime: []const u8,
    trend_regime: []const u8,
) [7]Value {
    var strength = strength_in;
    var regime_fit: f64 = 1.0;
    if (std.mem.eql(u8, vol_regime, "high")) {
        strength *= 0.8;
        regime_fit *= 0.8;
    }
    if (std.mem.eql(u8, trend_regime, "ranging")) {
        strength *= 0.5;
        regime_fit *= 0.5;
    }
    return .{
        strValue(if (strength > 0.5) "buy" else "sell"),
        .{ .float = strength },
        .{ .float = strength * 100.0 },
        .{ .float = strength },
        .{ .float = regime_fit },
        strValue(if (std.mem.eql(u8, trend_regime, "trending")) "trend_following" else "mean_reversion"),
        .{ .float = strength },
    };
}

/// `ta.risk_reward_asymmetry(entry, stop, target, win_rate)`.
pub fn riskRewardAsymmetry(entry: f64, stop: f64, target: f64, win_rate: f64) [6]Value {
    const risk = @abs(entry - stop);
    const reward = @abs(target - entry);
    const rr_ratio = if (risk > 0.0) reward / risk else 0.0;
    const ev = win_rate * reward - (1.0 - win_rate) * risk;
    const kelly = if (rr_ratio > 0.0) win_rate - ((1.0 - win_rate) / rr_ratio) else 0.0;
    return .{
        .{ .float = rr_ratio },
        .{ .float = ev },
        .{ .float = kelly * 100.0 },
        .{ .bool = ev > 0.0 },
        .{ .float = rr_ratio },
        .{ .float = kelly * 100.0 },
    };
}

/// `ta.spread_analysis(bid, ask, period)`.
pub fn spreadAnalysis(bid: Value, ask: Value, period: i64) [3]Value {
    const fallback = [3]Value{ .{ .float = 0.0 }, .{ .float = 0.0 }, strValue("stable") };
    const bs = listItems(bid) orelse return fallback;
    const as = listItems(ask) orelse return fallback;
    if (period <= 0) return fallback;
    const p: usize = @intCast(period);
    if (bs.len < p or as.len < p) return fallback;
    var spreads: [series_max]f64 = undefined;
    var count: usize = 0;
    var i: usize = bs.len - p;
    while (i < bs.len) : (i += 1) {
        const b = pyNum(bs[i]) orelse 0.0;
        const a = pyNum(as[i]) orelse 0.0;
        if (a > b and b > 0.0) {
            spreads[count] = a - b;
            count += 1;
        }
    }
    if (count == 0) return fallback;
    var total: f64 = 0;
    i = 0;
    while (i < count) : (i += 1) total += spreads[i];
    const avg_spread = total / @as(f64, @floatFromInt(count));
    const last_ask = pyNum(as[as.len - 1]);
    const last_bid = pyNum(bs[bs.len - 1]);
    const mid_price = if (last_ask != null and last_bid != null)
        (last_ask.? + last_bid.?) / 2.0
    else
        100.0;
    const spread_percent = if (mid_price > 0.0) avg_spread / mid_price * 100.0 else 0.0;
    var trend: []const u8 = "stable";
    if (count >= 2) {
        if (spreads[count - 1] > spreads[0] * 1.1) {
            trend = "increasing";
        } else if (spreads[count - 1] < spreads[0] * 0.9) {
            trend = "decreasing";
        }
    }
    return .{ .{ .float = avg_spread }, .{ .float = spread_percent }, strValue(trend) };
}

/// `ta.strategy_score(rsi, macd, ema_cross, trend)`.
pub fn strategyScore(rsi_value: f64, macd_value: f64, ema_cross: bool, trend: f64) f64 {
    const rsi_normalized = (rsi_value - 50.0) / 50.0 * 25.0;
    const macd_normalized = clampF(macd_value * 50.0, -25.0, 25.0);
    const ema_bonus: f64 = if (ema_cross) 25.0 else -25.0;
    const trend_normalized = (trend - 50.0) / 50.0 * 25.0;
    return clampF(rsi_normalized + macd_normalized + ema_bonus + trend_normalized, -100.0, 100.0);
}

/// `ta.trailing_exit_level(entry, current, atr, multiplier, step)`.
pub fn trailingExitLevel(entry: f64, current: f64, atr_value: f64, mult: f64) [3]Value {
    const trail_stop = if (current > entry)
        @max(entry * 1.001, current - atr_value * mult)
    else
        current + atr_value * mult;
    const protected_profit = if (current > entry) @max(0.0, current - entry) else 0.0;
    const risk_reward_current = if (atr_value > 0.0) @abs(current - entry) / atr_value else 0.0;
    return .{
        .{ .float = trail_stop },
        .{ .float = protected_profit },
        .{ .float = risk_reward_current },
    };
}

/// `ta.trend_strength(unused, adx, rsi)` — the first argument is unused by
/// PYNE after its arity check.
pub fn trendStrength(adx_val: f64, rsi_val: f64) f64 {
    const adx_normalized = clampF(adx_val, 0.0, 100.0);
    const rsi_extremeness = @abs(rsi_val - 50.0) / 50.0;
    return clampF(adx_normalized * 0.6 + rsi_extremeness * 40.0, 0.0, 100.0);
}

/// `ta.voi(buy_volume, sell_volume)`.
pub fn voi(buy_vol: f64, sell_vol: f64) f64 {
    const total = buy_vol + sell_vol;
    if (total == 0.0) return 0.0;
    return (buy_vol - sell_vol) / total;
}

/// `ta.volatility_regime_score(atr, volatility, vix, threshold)`.
pub fn volatilityRegimeScore(
    atr_value: Value,
    volatility: Value,
    vix: Value,
    threshold: f64,
) [3]Value {
    const fallback = [3]Value{ strValue("normal"), .{ .float = 50.0 }, strValue("stable") };
    const atrs = listItems(atr_value) orelse return fallback;
    const vols = listItems(volatility) orelse return fallback;
    const vixes = listItems(vix) orelse return fallback;
    if (atrs.len == 0 or vols.len == 0 or vixes.len == 0) return fallback;
    const atr_val = numericLast(atrs) orelse 2.0;
    const vol_val = numericLast(vols) orelse 0.02;
    const vix_val = numericLast(vixes) orelse 15.0;
    const atr_score = @min(100.0, atr_val * 20.0);
    const vol_score = @min(100.0, vol_val * 100.0);
    const vix_score = @min(100.0, vix_val * 2.0);
    const volatility_score = atr_score * 0.4 + vol_score * 0.3 + vix_score * 0.3;
    const regime: []const u8 = if (volatility_score < threshold * 0.5)
        "low"
    else if (volatility_score < threshold)
        "normal"
    else if (volatility_score < threshold * 1.5)
        "high"
    else
        "extreme";
    var momentum: []const u8 = "stable";
    if (atrs.len > 1) {
        if (pyNum(atrs[atrs.len - 2])) |prev_atr| {
            if (atr_val > prev_atr * 1.05) {
                momentum = "accelerating";
            } else if (atr_val < prev_atr * 0.95) {
                momentum = "decelerating";
            }
        }
    }
    return .{ strValue(regime), .{ .float = volatility_score }, strValue(momentum) };
}

/// `ta.volume_profile_high(price, volume)` — price at the highest volume
/// (strict `>`, so the first maximum wins).
pub fn volumeProfileHigh(price: Value, volume: Value) f64 {
    const ps = listItems(price) orelse return 0.0;
    const vs = listItems(volume) orelse return 0.0;
    if (ps.len == 0 or vs.len == 0 or ps.len != vs.len) return 0.0;
    var max_vol: f64 = 0;
    var max_price: f64 = 0;
    var i: usize = 0;
    while (i < ps.len) : (i += 1) {
        if (pyNum(vs[i])) |v| {
            if (v > max_vol) {
                max_vol = v;
                max_price = pyNum(ps[i]) orelse 0.0;
            }
        }
    }
    return max_price;
}

/// `ta.volume_profile_low(close, volume, period, levels)`.
pub fn volumeProfileLow(close: Value, volume: Value, period: i64, levels: i64) f64 {
    const cs = listItems(close) orelse return 100.0;
    const vs = listItems(volume) orelse return 100.0;
    if (vs.len < cs.len) return numericLast(cs) orelse 100.0;
    if (period <= 0 or levels <= 0) return numericLast(cs) orelse 100.0;
    const p: usize = @intCast(period);
    if (cs.len < p) return numericLast(cs) orelse 100.0;
    const lv: usize = @intCast(levels);
    var prices: [series_max]f64 = undefined;
    var volumes: [series_max]f64 = undefined;
    var count: usize = 0;
    var i: usize = cs.len - p;
    while (i < cs.len) : (i += 1) {
        if (pyNum(cs[i])) |price| {
            if (pyNum(vs[i])) |vol| {
                prices[count] = price;
                volumes[count] = vol;
                count += 1;
            }
        }
    }
    if (count == 0) return numericLast(cs) orelse 100.0;
    var min_price = prices[0];
    var max_price = prices[0];
    i = 1;
    while (i < count) : (i += 1) {
        if (prices[i] < min_price) min_price = prices[i];
        if (prices[i] > max_price) max_price = prices[i];
    }
    if (min_price == max_price) return min_price;
    const bucket_size = (max_price - min_price) / @as(f64, @floatFromInt(levels));
    var buckets: [series_max]f64 = undefined;
    i = 0;
    while (i < lv) : (i += 1) buckets[i] = 0.0;
    i = 0;
    while (i < count) : (i += 1) {
        const raw_idx: f64 = (prices[i] - min_price) / bucket_size;
        var bucket_idx: usize = @intFromFloat(raw_idx);
        if (bucket_idx >= lv) bucket_idx = lv - 1;
        buckets[bucket_idx] += volumes[i];
    }
    var min_idx: usize = 0;
    i = 1;
    while (i < lv) : (i += 1) {
        if (buckets[i] < buckets[min_idx]) min_idx = i;
    }
    return min_price + @as(f64, @floatFromInt(min_idx)) * bucket_size;
}

/// `ta.rsi_oversold_overbought(rsi_series, oversold, overbought)`.
pub fn rsiOversoldOverbought(rsi_value: Value, oversold: i64, overbought: i64) [3]Value {
    const off = [3]Value{ .{ .bool = false }, .{ .bool = false }, .na };
    const v = lastNumber(rsi_value) orelse return off;
    const ov: f64 = @floatFromInt(oversold);
    const ob: f64 = @floatFromInt(overbought);
    return .{
        .{ .bool = v < ov },
        .{ .bool = v > ob },
        .{ .float = v },
    };
}

/// `ta.signal_confluence(signals)` — PYNE only accepts a Python dict; Pine
/// values are never dicts, so the neutral result is the observable behaviour.
pub fn signalConfluence() [3]Value {
    return .{ .{ .int = 0 }, .{ .float = 0.0 }, strValue("neutral") };
}

/// `ta.smart_money_flow(price_change, volume, time_since_high, time_since_low)`.
pub fn smartMoneyFlow(price_change: Value, volume: Value, time_high: Value, time_low: Value) f64 {
    const p = lastNumber(price_change) orelse 0.0;
    const v = lastNumber(volume) orelse 1000.0;
    const th = lastNumber(time_high) orelse 10.0;
    const tl = lastNumber(time_low) orelse 10.0;
    const vol_factor = @min(1.0, v / 5000.0);
    var flow: f64 = 0.0;
    if (p > 0.0 and th < tl) {
        flow = vol_factor * 0.8;
    } else if (p < 0.0 and tl < th) {
        flow = -vol_factor * 0.8;
    }
    return clampF(flow, -1.0, 1.0);
}

/// `ta.trend_confirmation_score(momentum, trend_alignment, strength, rsi,
/// rsi_alignment, support_distance)` — the sixth argument is unused.
pub fn trendConfirmationScore(
    momentum: Value,
    trend_alignment: Value,
    strength: Value,
    rsi_value: Value,
    rsi_alignment: Value,
) f64 {
    const m = lastNumber(momentum) orelse 0.0;
    const t = lastNumber(trend_alignment) orelse 0.0;
    const s = lastNumber(strength) orelse 1.0;
    const r = lastNumber(rsi_value) orelse 50.0;
    const a = lastNumber(rsi_alignment) orelse 0.0;
    const momentum_score = @min(100.0, @abs(m) * 20.0);
    const trend_score = @max(0.0, (t + 1.0) / 2.0 * 100.0);
    const strength_score = @min(100.0, s * 50.0);
    const rsi_score = if (@abs(r - 50.0) > 10.0) @min(100.0, @abs(r - 50.0) * 2.0) else 40.0;
    const alignment_bonus: f64 = if (@abs(a) > 0.5) 20.0 else 0.0;
    const total = momentum_score * 0.25 + trend_score * 0.3 + strength_score * 0.25 +
        rsi_score * 0.15 + alignment_bonus;
    return clampF(total, 0.0, 100.0);
}

/// `ta.max_loss_level(entry, account, max_loss_pct)`.
pub fn maxLossLevel(entry: Value, account: Value, max_loss_pct: Value) f64 {
    const e = lastNumber(entry) orelse 100.0;
    const a = lastNumber(account) orelse 10000.0;
    const p = lastNumber(max_loss_pct) orelse 1.0;
    const max_loss_amount = a * (p / 100.0);
    if (e > 0.0) {
        const shares = a / e;
        const stop_price = if (shares > 0.0) e - max_loss_amount / shares else 0.0;
        return @max(0.0, stop_price);
    }
    return 0.0;
}

/// `ta.profit_lock_level(entry, current, trail_pct, direction)`.
pub fn profitLockLevel(entry: Value, current: Value, trail_pct: Value, direction: Value) f64 {
    const e = lastNumber(entry) orelse 100.0;
    const c = lastNumber(current) orelse 100.0;
    const t = clampF(lastNumber(trail_pct) orelse 0.05, 0.0, 1.0);
    const d = lastNumber(direction) orelse 1.0;
    if (d > 0.0) return @max(e * 0.9, c - c * t);
    return @min(e * 1.1, c + c * t);
}

/// `ta.parkinson(high, low)` — sqrt(log(H/L)^2 / (4 ln 2)).
pub fn parkinson(high: Value, low: Value) Value {
    const h = lastNumber(high) orelse return .na;
    const l = lastNumber(low) orelse return .na;
    if (h <= l) return .na;
    const ratio = h / l;
    if (ratio <= 0.0) return .na;
    const logged = @log(ratio);
    return .{ .float = @sqrt(logged * logged / (4.0 * @log(2.0))) };
}

/// `_pivot_levels_for_type` (reference Pine array order: P, R1, S1, R2, S2,
/// R3, S3). DeMark returns 3 levels and Camarilla 9; everything else 7.
pub fn pivotLevelsForType(ptype: []const u8, high: f64, low: f64, close: f64, out: *[9]f64) usize {
    const pivot_val = (high + low + close) / 3.0;
    const diff = high - low;
    const kind = std.mem.trim(u8, ptype, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(kind, "fibonacci") or std.ascii.eqlIgnoreCase(kind, "fib")) {
        out.* = .{
            pivot_val,
            pivot_val + 0.382 * diff,
            pivot_val - 0.382 * diff,
            pivot_val + 0.618 * diff,
            pivot_val - 0.618 * diff,
            pivot_val + diff,
            pivot_val - diff,
            undefined,
            undefined,
        };
        return 7;
    }
    if (std.ascii.eqlIgnoreCase(kind, "woodie") or std.ascii.eqlIgnoreCase(kind, "woodies")) {
        const wp = (high + low + 2.0 * close) / 4.0;
        out.* = .{
            wp,
            2.0 * wp - low,
            2.0 * wp - high,
            wp + diff,
            wp - diff,
            high + 2.0 * (wp - low),
            low - 2.0 * (high - wp),
            undefined,
            undefined,
        };
        return 7;
    }
    if (std.ascii.eqlIgnoreCase(kind, "classic")) {
        out.* = .{
            pivot_val,
            2.0 * pivot_val - low,
            2.0 * pivot_val - high,
            pivot_val + diff,
            pivot_val - diff,
            high + 2.0 * (pivot_val - low),
            low - 2.0 * (high - pivot_val),
            undefined,
            undefined,
        };
        return 7;
    }
    if (std.ascii.eqlIgnoreCase(kind, "dm")) {
        const x = high + low + 2.0 * close;
        out.* = .{
            x / 4.0,
            x / 2.0 - low,
            x / 2.0 - high,
            undefined,
            undefined,
            undefined,
            undefined,
            undefined,
            undefined,
        };
        return 3;
    }
    if (std.ascii.eqlIgnoreCase(kind, "camarilla")) {
        out.* = .{
            pivot_val,
            close + diff * 1.1 / 12.0,
            close - diff * 1.1 / 12.0,
            close + diff * 1.1 / 6.0,
            close - diff * 1.1 / 6.0,
            close + diff * 1.1 / 4.0,
            close - diff * 1.1 / 4.0,
            close + diff * 1.1 / 2.0,
            close - diff * 1.1 / 2.0,
        };
        return 9;
    }
    out.* = .{
        pivot_val,
        2.0 * pivot_val - low,
        2.0 * pivot_val - high,
        pivot_val + diff,
        pivot_val - diff,
        high + 2.0 * (pivot_val - low),
        low - 2.0 * (high - pivot_val),
        undefined,
        undefined,
    };
    return 7;
}

/// Legacy `ta.pivot_point_levels(high, low, close, is_traditional)` dict
/// order: pivot, r1, s1, r2, s2, r3, s3.
pub fn pivotPointLevelsLegacy(high: f64, low: f64, close: f64, traditional: bool) [7]Value {
    const pivot_val = (high + low + close) / 3.0;
    const diff = high - low;
    if (traditional) {
        return .{
            .{ .float = pivot_val },
            .{ .float = 2.0 * pivot_val - low },
            .{ .float = 2.0 * pivot_val - high },
            .{ .float = pivot_val + diff },
            .{ .float = pivot_val - diff },
            .{ .float = high + 2.0 * (pivot_val - low) },
            .{ .float = low - 2.0 * (high - pivot_val) },
        };
    }
    return .{
        .{ .float = pivot_val },
        .{ .float = pivot_val + 0.382 * diff },
        .{ .float = pivot_val - 0.382 * diff },
        .{ .float = pivot_val + 0.618 * diff },
        .{ .float = pivot_val - 0.618 * diff },
        .{ .float = pivot_val + diff },
        .{ .float = pivot_val - diff },
    };
}

/// `ta.risk_reward_ratio(entry, stop, target)`.
pub fn riskRewardRatio(entry: Value, stop: Value, target: Value) Value {
    const e = pyNum(entry) orelse 0.0;
    const s = pyNum(stop) orelse 0.0;
    const t = pyNum(target) orelse 0.0;
    const risk = e - s;
    if (@abs(risk) < 1e-10) return .na;
    const reward = t - e;
    return .{ .float = reward / risk };
}

// ---------------------------------------------------------------------------
// Tests (kernel-level; the multi-bar dual-surface suite is tests/ta_test.zig)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "ta: period coercion follows pine_expect_int" {
    try testing.expectEqual(@as(?i64, 14), periodFromValue(.{ .int = 14 }));
    try testing.expectEqual(@as(?i64, 14), periodFromValue(.{ .float = 14.0 }));
    try testing.expectEqual(@as(?i64, 14), periodFromValue(.{ .float = 14.0000000001 }));
    try testing.expectEqual(@as(?i64, 14), periodFromValue(.{ .float = 14.9 }));
    try testing.expectEqual(@as(?i64, 1), periodFromValue(.{ .bool = true }));
    try testing.expectEqual(@as(?i64, 0), periodFromValue(.{ .bool = false }));
    try testing.expectEqual(@as(?i64, 21), periodFromValue(.{ .string = "21" }));
    try testing.expectEqual(@as(?i64, null), periodFromValue(.na));
    try testing.expectEqual(@as(?i64, null), periodFromValue(.{ .string = "abc" }));
    try testing.expectEqual(@as(?i64, null), periodFromValue(.{ .float = std.math.nan(f64) }));
}

test "ta: window grows lazily and overwrites oldest at max" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var w = Window.init(5);
    var i: usize = 0;
    while (i < 8) : (i += 1) try w.append(a, @floatFromInt(i));
    try testing.expectEqual(@as(usize, 5), w.len);
    try testing.expectEqual(@as(?f64, 3.0), w.oldest());
    try testing.expectEqual(@as(?f64, 7.0), w.newest());
    try testing.expectEqual(@as(?f64, 5.0), w.at(2));
}

test "ta: sma warm-up, strict window and na reset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store = Store{};
    defer store.deinit(a);

    const src = [_]Value{ .{ .int = 1 }, .{ .int = 2 }, .na, .{ .int = 4 }, .{ .int = 5 } };
    try testing.expectEqual(Value.na, try sma(a, &store, 1, src[0], 2));
    const v1 = try sma(a, &store, 1, src[1], 2);
    try testing.expectApproxEqAbs(@as(f64, 1.5), v1.float, 1e-12);
    try testing.expectEqual(Value.na, try sma(a, &store, 1, src[2], 2));
    try testing.expectEqual(Value.na, try sma(a, &store, 1, src[3], 2));
    const v4 = try sma(a, &store, 1, src[4], 2);
    try testing.expectApproxEqAbs(@as(f64, 4.5), v4.float, 1e-12);

    // A second site with the same source/period is independent.
    const other = try sma(a, &store, 2, .{ .int = 10 }, 2);
    try testing.expectEqual(Value.na, other);
}

test "ta: change length zero and negative" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store = Store{};
    defer store.deinit(a);

    const zero = try change(a, &store, 1, .{ .float = 3.5 }, 0);
    try testing.expectApproxEqAbs(@as(f64, 0.0), zero.float, 1e-12);
    try testing.expectEqual(Value.na, try change(a, &store, 2, .{ .float = 3.5 }, -1));
}

test "ta: cross is false on the first bar and detects both directions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store = Store{};
    defer store.deinit(a);

    // Site 1: (1,2) -> (1,2) -> (3,2) crosses over, then (1,2) crosses under.
    try testing.expectEqual(Value{ .bool = false }, try cross(a, &store, 1, .{ .int = 1 }, .{ .int = 2 }, .over));
    try testing.expectEqual(Value{ .bool = false }, try cross(a, &store, 1, .{ .int = 1 }, .{ .int = 2 }, .over));
    try testing.expectEqual(Value{ .bool = true }, try cross(a, &store, 1, .{ .int = 3 }, .{ .int = 2 }, .over));
    try testing.expectEqual(Value{ .bool = false }, try cross(a, &store, 1, .{ .int = 1 }, .{ .int = 2 }, .over));
    // Site 3: under needs its own previous pair (state is per site).
    try testing.expectEqual(Value{ .bool = false }, try cross(a, &store, 3, .{ .int = 3 }, .{ .int = 2 }, .under));
    try testing.expectEqual(Value{ .bool = true }, try cross(a, &store, 3, .{ .int = 1 }, .{ .int = 2 }, .under));
    // Site 2: either direction fires on the first cross.
    try testing.expectEqual(Value{ .bool = false }, try cross(a, &store, 2, .{ .int = 1 }, .{ .int = 2 }, .either));
    try testing.expectEqual(Value{ .bool = true }, try cross(a, &store, 2, .{ .int = 3 }, .{ .int = 2 }, .either));
}

test "ta: E9b parkinson scalar and list forms" {
    const scalar = parkinson(.{ .float = 110 }, .{ .float = 90 });
    try testing.expectApproxEqAbs(@as(f64, 0.12051503455317561), scalar.float, 1e-15);
    try testing.expectEqual(Value.na, parkinson(.{ .float = 90 }, .{ .float = 90 }));

    const highs = [_]Value{ .{ .float = 100 }, .{ .float = 110 } };
    const lows = [_]Value{ .{ .float = 80 }, .{ .float = 90 } };
    const listed = parkinson(.{ .tuple = &highs }, .{ .tuple = &lows });
    try testing.expectApproxEqAbs(@as(f64, 0.12051503455317561), listed.float, 1e-15);

    // PYNE only reads the literal last sample; a non-numeric last -> na.
    const bad = [_]Value{ .{ .float = 110 }, .na };
    try testing.expectEqual(Value.na, parkinson(.{ .tuple = &bad }, .{ .tuple = &lows }));
}

test "ta: E9b pivot legacy order and Fibonacci branch" {
    const traditional = pivotPointLevelsLegacy(110, 90, 100, true);
    const want_t = [_]f64{ 100, 110, 90, 120, 80, 130, 70 };
    for (want_t, traditional, 0..) |want, got, i| {
        try testing.expectApproxEqAbs(want, got.float, 1e-12);
        _ = i;
    }

    const fib = pivotPointLevelsLegacy(110, 90, 100, false);
    const want_f = [_]f64{ 100, 107.64, 92.36, 112.36, 87.64, 120, 80 };
    for (want_f, fib) |want, got| {
        try testing.expectApproxEqAbs(want, got.float, 1e-12);
    }

    var levels: [9]f64 = undefined;
    try testing.expectEqual(@as(usize, 7), pivotLevelsForType("Fibonacci", 110, 90, 100, &levels));
    try testing.expectApproxEqAbs(@as(f64, 107.64), levels[1], 1e-12);
    try testing.expectEqual(@as(usize, 3), pivotLevelsForType("dm", 110, 90, 100, &levels));
    try testing.expectEqual(@as(usize, 9), pivotLevelsForType("Camarilla", 110, 90, 100, &levels));
}

test "ta: E9b signal_confluence is neutral for non-dict Pine values" {
    const out = signalConfluence();
    try testing.expectEqual(@as(i64, 0), out[0].int);
    try testing.expectEqual(@as(f64, 0.0), out[1].float);
    try testing.expectEqualStrings("neutral", out[2].string);
}
