// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `request.*` — host-provided data requests (E3a + E3b).
//!
//! # Provider seam
//!
//! The engine never performs I/O. Every external datum arrives through a
//! [`RequestProvider`] vtable stored on [`eval.Options.request_provider`].
//! With no provider (the default) every request resolves to Pine's canonical
//! no-data value: `na` (or an empty tuple for an empty lower-TF bucket).
//! No price is ever invented.
//!
//! The provider contract is deliberately narrow:
//!
//! - [`RequestProvider.security_bars`] returns ascending-by-time OHLCV bars
//!   for a `(symbol, timeframe)` pair, or `null` when it has no data.
//! - [`RequestProvider.fundamental`] answers one scalar per fundamental query
//!   (E3b), or `null` when the host has no data.
//! - [`RequestProvider.footprint`] returns one bar's bid/ask rows (E3b), or
//!   `null` when the host has none.
//!
//! A provider must be deterministic within a run. The engine caches provider
//! bars and chart-bar alignments per run (the cache lives in the evaluator's
//! run arena), so a provider is normally asked once per `(symbol, timeframe)`.
//!
//! # What E3a implements
//!
//! - `request.security(symbol, timeframe, expression, gaps, lookahead)`:
//!   same-symbol passthrough at the chart timeframe; foreign (or same-symbol
//!   coarser) provider bars aligned to chart bars with `gaps_on/off` and
//!   `lookahead_on/off`; `expression` as an OHLCV field string
//!   (`open/high/low/close/volume/time` plus `o/h/l/c/vol` aliases and the
//!   derived `hl2/hlc3/ohlc4/hlcc4`).
//! - `request.security_lower_tf(symbol, timeframe, expression)`: one tuple of
//!   provider field values per chart bar, in time order. An empty bucket is an
//!   empty tuple; no provider is `na`.
//! - `request.seed(seed)`: reseeds the run's deterministic SplitMix64 stream
//!   (the stream `math.random` draws from).
//!
//! # What E3b adds
//!
//! - The seven fundamental requests (`request.dividends`, `earnings`, `splits`,
//!   `financial`, `quandl`, `economic`, `currency_rate`): one scalar per call,
//!   answered by the provider's [`FundamentalFn`] hook. PYNE passes the host
//!   hook's value through verbatim and returns `na` when the hook is absent or
//!   returns nothing; the engine narrows the hook's value to `f64` (`null` or
//!   NaN → `na`). Per-symbol event history stays provider-side; the engine
//!   never sees event lists. There is no provider-side caching: the hook is
//!   called once per call site per bar, so hosts must keep it cheap and
//!   deterministic within a run.
//! - `request.footprint(num_ticks, va_percentage?, symbol?)`: bid/ask volume
//!   per price level for the current chart bar, answered by the provider's
//!   [`FootprintFn`] hook. Rows surface to the script as a `Footprint`
//!   value (PYNE `Footprint`) consumed by the `footprint.*` / `volume_row.*`
//!   accessors (E8b): aggregates and the POC/VA indices are derived once at
//!   construction. No provider, or zero rows, is `na`.
//!
//! # Alignment (PYNE `provider_htf_ohlcv` port)
//!
//! Provider bars are grouped into timeframe buckets (fixed-width UTC buckets
//! for intraday/multi-day, UTC calendar day/ISO-week/month for bare
//! `D`/`W`/`M`). For each chart bar:
//!
//! - `completed` is the last provider bucket that closed before the chart
//!   bar's bucket; it is visible only from the first chart bar of the next
//!   bucket (`lookahead_off`).
//! - `forming` is the chart bar's own bucket aggregate; `lookahead_on` copies
//!   that bucket's final aggregate onto every chart bar in the bucket
//!   (historical lookahead).
//! - `gaps_on` keeps the selected value only on bucket-start chart bars.
//!
//! Same-timeframe foreign requests map the provider bar whose bucket equals
//! the chart bar's bucket (the current bar); `gaps`/`lookahead` are no-ops
//! there because every chart bar is its own bucket.
//!
//! # Documented divergences (see `docs/port/PARITY.md`)
//!
//! - No HTF expression re-evaluation. A non-string expression passes through
//!   only for same-symbol + same-timeframe; foreign/complex expressions are
//!   `na`. PYNE re-runs allowlisted `ta.*` and offset expressions on HTF bars.
//! - No same-symbol chart-bar resample. A same-symbol coarser-timeframe
//!   request is served by the provider when one is wired, otherwise `na`;
//!   PYNE resamples chart OHLCV without a provider.
//! - Bar times are epoch **seconds** engine-wide (PYNE's runtime uses ms).
//!   The `time` field returns the bucket's epoch-seconds start; PYNE's
//!   provider path returns its internal calendar bucket id for bare `D/W/M`.
//! - Non-integer `request.seed` values are hashed with deterministic FNV-1a;
//!   PYNE uses Python's per-process randomized `hash()`.
//! - PYNE's legacy no-feed fallbacks invent mock OHLCV (and `open/high/low`
//!   offsets from close). The engine never invents data: no provider means
//!   `na`.
//! - Fundamentals: PYNE returns the host hook's value verbatim (any Python
//!   object); the engine narrows it to `f64`. PYNE prefers a live FX pair for
//!   `request.currency_rate` (`fetch_latest_ticker`) before the fundamental
//!   hook; the engine has no ticker hook in this seam, so the pair is answered
//!   by the same fundamental hook (a host with a live pair returns it there).
//! - `request.footprint`: PYNE returns a `Footprint` object consumed via
//!   `footprint.*` methods. Since E8b the engine does the same: the provider
//!   rows are copied into the run arena and a `Footprint` value (with
//!   derived aggregates and POC/VA row indices) is returned. The POC/VA are
//!   derived from the rows, not feed-stored (see `footprint.zig`).
//!   `num_ticks` is capped at 1000 (PYNE is unbounded) and must be a whole
//!   number; `va_percentage` is clamped to `[0, 100]` (PYNE also clamps).

const std = @import("std");
const eval = @import("eval.zig");
const footprint_mod = @import("footprint.zig");
const time_intrinsics = @import("time_intrinsics.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Bar = eval.Bar;
pub const CallSite = eval.CallSite;
pub const Context = eval.Context;
pub const EvalError = eval.EvalError;

/// Bars for `symbol` at `timeframe`, ascending by `time`, or `null` when the
/// provider has no data. The returned slice must stay valid for the rest of
/// the run (allocate from `alloc`, the run arena, or return static memory).
pub const SecurityBarsFn = *const fn (
    ptr: *anyopaque,
    alloc: std.mem.Allocator,
    symbol: []const u8,
    timeframe: []const u8,
) EvalError!?[]const Bar;

/// `request.dividends|earnings|splits|financial|quandl|economic|currency_rate`
/// share one host hook. PYNE passes the hook's value straight through to the
/// script and returns `na` when the hook is absent or declines; the engine
/// narrows the hook's answer to `f64` (`null` — or a `NaN` — is `na`). Event
/// histories (dividend/earnings/split calendars) stay provider-side: the
/// provider answers one scalar per call (e.g. the latest amount), exactly as
/// a host `fetch_fundamental(kind, symbol, **params)` answers
/// `request.dividends(symbol)` with the amount to plot.
pub const FundamentalKind = enum {
    dividends,
    earnings,
    splits,
    financial,
    quandl,
    economic,
    currency_rate,
};

/// Named parameters for one fundamental query. Strings are borrowed for the
/// duration of the call (they point into the run arena); copy before
/// retaining. Absent parameters are `null`, never empty.
pub const FundamentalParams = struct {
    /// `request.dividends|earnings|splits`: optional ISO currency code.
    currency: ?[]const u8 = null,
    /// `request.financial`: e.g. `"REVENUE"`.
    financial_id: ?[]const u8 = null,
    /// `request.financial`: e.g. `"FY"`, `"FQ"`.
    period: ?[]const u8 = null,
    /// `request.quandl`: column inside the dataset, e.g. `"Value"`.
    column: ?[]const u8 = null,
    /// `request.economic`: e.g. `"UNRATE"`.
    indicator_code: ?[]const u8 = null,
    /// `request.currency_rate`: the two legs of the `"FROM/TO"` pair. The
    /// pair is also passed as `symbol`; the engine sets all three.
    from_currency: ?[]const u8 = null,
    to_currency: ?[]const u8 = null,
};

/// `kind`/`symbol`/`params` answer one bar's fundamental query. `null` means
/// no data (`na`); an error only for allocation failure. Deterministic within
/// a run; called once per call site per bar.
pub const FundamentalFn = *const fn (
    ptr: *anyopaque,
    kind: FundamentalKind,
    symbol: []const u8,
    params: FundamentalParams,
) EvalError!?f64;

/// One bid/ask price level of a footprint (PYNE `VolumeRow`, minus the
/// imbalance flags). `up_price`/`down_price` bound the level;
/// `buy_volume` is aggressive ask-side volume, `sell_volume` bid-side.
/// Rows must be ascending by price.
pub const FootprintRow = struct {
    up_price: f64,
    down_price: f64,
    buy_volume: f64,
    sell_volume: f64,
};

/// Everything the provider needs to produce one bar's footprint.
pub const FootprintRequest = struct {
    /// Resolved symbol (upper-cased; the chart symbol when the caller omits
    /// it).
    symbol: []const u8,
    /// Zero-based ordinal of the chart bar currently evaluating.
    bar_ordinal: usize,
    /// Open time of the chart bar, epoch seconds.
    bar_time: i64,
    /// The current chart bar (a host deriving rows from OHLCV reads this
    /// instead of keeping its own chart copy).
    bar: Bar,
    /// Price levels requested by the script (`num_ticks`, 1..1000).
    num_ticks: i64,
    /// Value-area percentage requested by the script (`va_percentage`,
    /// clamped to `[0, 100]`). The engine derives the value area from it
    /// when the `Footprint` record is built (see `footprint.zig`); the
    /// provider itself attaches no semantics to it.
    va_percentage: f64,
};

/// Returns this bar's rows, or `null`/an empty slice for `na`. Rows are
/// borrowed from `alloc` (the run arena) or static memory.
pub const FootprintFn = *const fn (
    ptr: *anyopaque,
    alloc: std.mem.Allocator,
    request: FootprintRequest,
) EvalError!?[]const FootprintRow;

/// Host data source for `request.*`. `ptr` is the provider's own state; the
/// engine never dereferences it except through the function pointers.
///
/// `eval.Options.request_provider == null` is the no-op provider: every
/// request resolves to `na` / an empty tuple. The `fundamental` and
/// `footprint` hooks are optional; a `null` hook is a no-data answer, never
/// an error.
pub const RequestProvider = struct {
    ptr: *anyopaque,
    security_bars: SecurityBarsFn,
    /// E3b fundamentals hook (dividends..currency_rate). `null` → `na`.
    fundamental: ?FundamentalFn = null,
    /// E3b footprint hook. `null` → `na`.
    footprint: ?FootprintFn = null,
};

/// Per-run provider cache. Owned by the evaluator run arena; no explicit
/// deinit is needed (the arena frees it). Keys are `symbol \x00 timeframe`
/// duplicated into the run arena.
pub const Cache = struct {
    bars: std.StringHashMapUnmanaged(?[]const Bar) = .empty,
    security: std.StringHashMapUnmanaged(?*const SecurityAlignment) = .empty,
    same_tf: std.StringHashMapUnmanaged(?*const SameTfAlignment) = .empty,
    lower_tf: std.StringHashMapUnmanaged(?*const LowerTfAlignment) = .empty,
};

// ---------------------------------------------------------------------------
// Timeframes and calendar buckets
// ---------------------------------------------------------------------------

pub const TimeframeKind = enum { fixed, day, week, month };

/// Parsed request timeframe. `seconds` is PYNE `timeframe_in_seconds`.
pub const Timeframe = struct {
    seconds: i64,
    kind: TimeframeKind,
};

const SECONDS_PER_MINUTE: i64 = 60;
const SECONDS_PER_HOUR: i64 = 3_600;
const SECONDS_PER_DAY: i64 = 86_400;
const SECONDS_PER_WEEK: i64 = 604_800;
const SECONDS_PER_MONTH: i64 = 2_592_000;

/// PYNE `timeframe_in_seconds`, including its shortcuts and the `NM`/`MO`
/// ordering. Returns `null` for an unparseable frame (PYNE raises; the engine
/// treats it as unusable and yields `na`).
pub fn timeframeSeconds(raw: []const u8) ?i64 {
    var buf: [32]u8 = undefined;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > buf.len) return null;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
    const tf = buf[0..trimmed.len];

    if (std.mem.eql(u8, tf, "1H") or std.mem.eql(u8, tf, "H")) return SECONDS_PER_HOUR;
    if (std.mem.eql(u8, tf, "D")) return SECONDS_PER_DAY;
    if (std.mem.eql(u8, tf, "W")) return SECONDS_PER_WEEK;
    if (std.mem.eql(u8, tf, "MO") or
        std.mem.eql(u8, tf, "M") or
        std.mem.eql(u8, tf, "1M") or
        std.mem.eql(u8, tf, "MONTH") or
        std.mem.eql(u8, tf, "MONTHS")) return SECONDS_PER_MONTH;

    // NM (3M, 6M, 12M) is N months. Minutes are numeric-only ("1", "5").
    if (tf.len > 1 and tf[tf.len - 1] == 'M') {
        if (parseUnsigned(tf[0 .. tf.len - 1])) |n| {
            return std.math.mul(i64, n, SECONDS_PER_MONTH) catch null;
        }
    }
    if (parseUnsigned(tf)) |n| return std.math.mul(i64, n, SECONDS_PER_MINUTE) catch null;

    // PYNE suffix order: S, M, H, D, W, MO.
    const suffixes = [_]struct { suffix: []const u8, multiplier: i64 }{
        .{ .suffix = "S", .multiplier = 1 },
        .{ .suffix = "M", .multiplier = SECONDS_PER_MONTH },
        .{ .suffix = "H", .multiplier = SECONDS_PER_HOUR },
        .{ .suffix = "D", .multiplier = SECONDS_PER_DAY },
        .{ .suffix = "W", .multiplier = SECONDS_PER_WEEK },
        .{ .suffix = "MO", .multiplier = SECONDS_PER_MONTH },
    };
    for (suffixes) |entry| {
        if (tf.len <= entry.suffix.len) continue;
        if (!std.mem.endsWith(u8, tf, entry.suffix)) continue;
        if (parseUnsigned(tf[0 .. tf.len - entry.suffix.len])) |n| {
            return std.math.mul(i64, n, entry.multiplier) catch null;
        }
    }
    return null;
}

fn parseUnsigned(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var value: i64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        value = std.math.mul(i64, value, 10) catch return null;
        value = std.math.add(i64, value, c - '0') catch return null;
    }
    return value;
}

/// Parse a request timeframe for bucket alignment. Bare `D`/`W`/`M` (and
/// `1D`/`1W`/`1M`) use UTC calendar buckets; everything else is a fixed-width
/// bucket. Fixed buckets at or above one month are refused, matching PYNE's
/// `_request_tf_bucket_ms` (calendar months are not fixed-width).
pub fn parseTimeframe(raw: []const u8) ?Timeframe {
    var buf: [32]u8 = undefined;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > buf.len) return null;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
    const tf = buf[0..trimmed.len];

    if (std.mem.eql(u8, tf, "D") or std.mem.eql(u8, tf, "1D")) {
        return .{ .seconds = SECONDS_PER_DAY, .kind = .day };
    }
    if (std.mem.eql(u8, tf, "W") or std.mem.eql(u8, tf, "1W")) {
        return .{ .seconds = SECONDS_PER_WEEK, .kind = .week };
    }
    if (std.mem.eql(u8, tf, "M") or
        std.mem.eql(u8, tf, "1M") or
        std.mem.eql(u8, tf, "MO") or
        std.mem.eql(u8, tf, "MONTH") or
        std.mem.eql(u8, tf, "MONTHS"))
    {
        return .{ .seconds = SECONDS_PER_MONTH, .kind = .month };
    }
    const seconds = timeframeSeconds(tf) orelse return null;
    if (seconds >= SECONDS_PER_MONTH) return null;
    return .{ .seconds = seconds, .kind = .fixed };
}

/// True when two timeframe strings denote the same duration. Empty strings
/// match anything (PYNE's "empty request TF means chart TF" rule).
pub fn timeframesEquivalent(a: []const u8, b: []const u8) bool {
    const ta = std.mem.trim(u8, a, " \t\r\n");
    const tb = std.mem.trim(u8, b, " \t\r\n");
    if (ta.len == 0 or tb.len == 0) return true;
    if (std.ascii.eqlIgnoreCase(ta, tb)) return true;
    const sa = timeframeSeconds(ta) orelse return false;
    const sb = timeframeSeconds(tb) orelse return false;
    return sa == sb;
}

const BucketRef = struct {
    id: i64,
    start: i64,
};

/// Bucket id/start for an epoch-seconds timestamp, or `null` for a
/// non-positive timestamp (PYNE's provider alignment skips those).
fn bucketOf(t: i64, tf: Timeframe) ?BucketRef {
    if (t <= 0) return null;
    switch (tf.kind) {
        .fixed => {
            const id = @divFloor(t, tf.seconds);
            return .{ .id = id, .start = id * tf.seconds };
        },
        .day => {
            const days = @divFloor(t, SECONDS_PER_DAY);
            return .{ .id = days, .start = days * SECONDS_PER_DAY };
        },
        .week => {
            // Monday-based 7-day buckets. 1970-01-01 was a Thursday, so the
            // Monday of that week is day -3.
            const days = @divFloor(t, SECONDS_PER_DAY);
            const id = @divFloor(days + 3, 7);
            return .{ .id = id, .start = (id * 7 - 3) * SECONDS_PER_DAY };
        },
        .month => {
            const days = @divFloor(t, SECONDS_PER_DAY);
            const civil = time_intrinsics.civilFromDays(days);
            const id = civil.year * 12 + (@as(i64, civil.month) - 1);
            const start_day = time_intrinsics.daysFromCivil(civil.year, civil.month, 1);
            return .{ .id = id, .start = start_day * SECONDS_PER_DAY };
        },
    }
}

/// Median positive delta of chart bar times, in seconds. `null` when there
/// are fewer than two usable bars. Bar times are epoch seconds engine-wide,
/// so PYNE's milliseconds heuristic is deliberately not applied.
pub fn inferChartSeconds(chart: []const Bar) ?i64 {
    if (chart.len < 2) return null;
    const start = if (chart.len > 64) chart.len - 64 else 0;
    var deltas: [63]i64 = undefined;
    var count: usize = 0;
    var previous: ?i64 = null;
    for (chart[start..]) |bar| {
        if (previous) |prev| {
            const delta = bar.time - prev;
            if (delta > 0) {
                deltas[count] = delta;
                count += 1;
            }
        }
        previous = bar.time;
    }
    if (count == 0) return null;
    std.mem.sort(i64, deltas[0..count], {}, std.sort.asc(i64));
    return deltas[count / 2];
}

/// True when `requested` is coarser than the chart by PYNE's 1.25 margin.
pub fn isHigherTimeframe(requested: i64, chart: i64) bool {
    if (chart <= 0) return true;
    return @as(f64, @floatFromInt(requested)) > @as(f64, @floatFromInt(chart)) * 1.25;
}

// ---------------------------------------------------------------------------
// Alignment
// ---------------------------------------------------------------------------

/// One aggregated provider bucket. `start` is the bucket's epoch-seconds
/// start (used by the `time` field); `id` is the internal bucket identity.
pub const Bucket = struct {
    open: f64,
    high: f64,
    low: f64,
    close: f64,
    volume: f64,
    id: i64,
    start: i64,
};

/// `request.security` provider alignment: per chart bar, the last completed
/// bucket and the chart bar's forming bucket.
pub const SecurityAlignment = struct {
    completed: []?Bucket,
    forming: []?Bucket,
};

/// Same-timeframe foreign alignment: per chart bar, the provider bar whose
/// bucket equals the chart bar's bucket.
pub const SameTfAlignment = struct {
    bars: []?Bucket,
};

/// `request.security_lower_tf` alignment: per chart bar, provider bar indices
/// inside the chart bar's interval, in time order.
pub const LowerTfAlignment = struct {
    indices: [][]const u32,
};

pub const Field = enum { open, high, low, close, volume, time, hl2, hlc3, ohlc4, hlcc4 };

/// PYNE `_OHLCV_FIELD_ALIASES`.
pub fn parseField(raw: []const u8) ?Field {
    var buf: [16]u8 = undefined;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > buf.len) return null;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const s = buf[0..trimmed.len];
    if (std.mem.eql(u8, s, "open") or std.mem.eql(u8, s, "o")) return .open;
    if (std.mem.eql(u8, s, "high") or std.mem.eql(u8, s, "h")) return .high;
    if (std.mem.eql(u8, s, "low") or std.mem.eql(u8, s, "l")) return .low;
    if (std.mem.eql(u8, s, "close") or std.mem.eql(u8, s, "c")) return .close;
    if (std.mem.eql(u8, s, "volume") or std.mem.eql(u8, s, "vol")) return .volume;
    if (std.mem.eql(u8, s, "time")) return .time;
    if (std.mem.eql(u8, s, "hl2")) return .hl2;
    if (std.mem.eql(u8, s, "hlc3")) return .hlc3;
    if (std.mem.eql(u8, s, "ohlc4")) return .ohlc4;
    if (std.mem.eql(u8, s, "hlcc4")) return .hlcc4;
    return null;
}

fn bucketField(bucket: Bucket, field: Field) f64 {
    return switch (field) {
        .open => bucket.open,
        .high => bucket.high,
        .low => bucket.low,
        .close => bucket.close,
        .volume => bucket.volume,
        .time => @floatFromInt(bucket.start),
        .hl2 => (bucket.high + bucket.low) * 0.5,
        .hlc3 => (bucket.high + bucket.low + bucket.close) / 3.0,
        .ohlc4 => (bucket.open + bucket.high + bucket.low + bucket.close) * 0.25,
        .hlcc4 => (bucket.high + bucket.low + bucket.close + bucket.close) * 0.25,
    };
}

fn barField(bar: Bar, field: Field) f64 {
    return switch (field) {
        .open => bar.open,
        .high => bar.high,
        .low => bar.low,
        .close => bar.close,
        .volume => bar.volume,
        .time => @floatFromInt(bar.time),
        .hl2 => (bar.high + bar.low) * 0.5,
        .hlc3 => (bar.high + bar.low + bar.close) / 3.0,
        .ohlc4 => (bar.open + bar.high + bar.low + bar.close) * 0.25,
        .hlcc4 => (bar.high + bar.low + bar.close + bar.close) * 0.25,
    };
}

const BucketSort = struct {
    fn lessThan(_: void, a: Bucket, b: Bucket) bool {
        return a.id < b.id;
    }
};

fn bucketFromBar(bar: Bar, ref: BucketRef) Bucket {
    return .{
        .open = bar.open,
        .high = bar.high,
        .low = bar.low,
        .close = bar.close,
        .volume = bar.volume,
        .id = ref.id,
        .start = ref.start,
    };
}

/// Port of PYNE `_align_provider_htf_to_chart`: group provider bars into
/// timeframe buckets (last bar in a bucket wins) and map them onto chart bars.
pub fn alignProviderSecurity(
    alloc: std.mem.Allocator,
    chart: []const Bar,
    provider_bars: []const Bar,
    tf: Timeframe,
) EvalError!SecurityAlignment {
    var by_id = std.AutoHashMapUnmanaged(i64, usize).empty;
    var unique = std.ArrayListUnmanaged(Bucket).empty;
    for (provider_bars) |bar| {
        const ref = bucketOf(bar.time, tf) orelse continue;
        const agg = bucketFromBar(bar, ref);
        if (by_id.get(ref.id)) |index| {
            unique.items[index] = agg;
        } else {
            try by_id.put(alloc, ref.id, unique.items.len);
            try unique.append(alloc, agg);
        }
    }

    const sorted = try alloc.alloc(Bucket, unique.items.len);
    @memcpy(sorted, unique.items);
    std.mem.sort(Bucket, sorted, {}, BucketSort.lessThan);

    const completed = try alloc.alloc(?Bucket, chart.len);
    const forming = try alloc.alloc(?Bucket, chart.len);
    @memset(completed, null);
    @memset(forming, null);

    var u: isize = -1;
    for (chart, 0..) |bar, i| {
        const ref = bucketOf(bar.time, tf) orelse continue;
        while (u + 1 < @as(isize, @intCast(sorted.len)) and
            sorted[@intCast(u + 1)].id <= ref.id)
        {
            u += 1;
        }
        if (u < 0) continue;
        const index: usize = @intCast(u);
        if (sorted[index].id == ref.id) {
            forming[i] = sorted[index];
            if (index > 0) completed[i] = sorted[index - 1];
        } else {
            completed[i] = sorted[index];
        }
    }
    return .{ .completed = completed, .forming = forming };
}

/// Same-timeframe foreign alignment: the provider bucket whose id equals the
/// chart bar's bucket. `gaps`/`lookahead` are no-ops here because every chart
/// bar is its own bucket.
pub fn alignSameTimeframe(
    alloc: std.mem.Allocator,
    chart: []const Bar,
    provider_bars: []const Bar,
    tf: Timeframe,
) EvalError!SameTfAlignment {
    var by_id = std.AutoHashMapUnmanaged(i64, Bucket).empty;
    for (provider_bars) |bar| {
        const ref = bucketOf(bar.time, tf) orelse continue;
        try by_id.put(alloc, ref.id, bucketFromBar(bar, ref));
    }
    const out = try alloc.alloc(?Bucket, chart.len);
    for (chart, 0..) |bar, i| {
        const ref = bucketOf(bar.time, tf) orelse {
            out[i] = null;
            continue;
        };
        out[i] = by_id.get(ref.id);
    }
    return .{ .bars = out };
}

/// Lower-timeframe alignment: provider bar indices inside each chart bar's
/// interval `[chart[i].time, chart[i + 1].time)`. The last chart bar uses the
/// inferred chart duration (median delta); when no duration is inferable it
/// gets an empty bucket.
pub fn alignLowerTimeframe(
    alloc: std.mem.Allocator,
    chart: []const Bar,
    provider_bars: []const Bar,
) EvalError!LowerTfAlignment {
    const out = try alloc.alloc([]const u32, chart.len);
    const chart_seconds = inferChartSeconds(chart) orelse 0;
    var cursor: usize = 0;
    for (chart, 0..) |bar, i| {
        const start = bar.time;
        const end = if (i + 1 < chart.len) chart[i + 1].time else start + chart_seconds;
        while (cursor < provider_bars.len and provider_bars[cursor].time < start) cursor += 1;
        const first = cursor;
        while (cursor < provider_bars.len and provider_bars[cursor].time < end) cursor += 1;
        const count = cursor - first;
        const indices = try alloc.alloc(u32, count);
        for (0..count) |j| indices[j] = @intCast(first + j);
        out[i] = indices;
    }
    return .{ .indices = out };
}

fn isBucketStart(alignment: *const SecurityAlignment, index: usize, lookahead_on: bool) bool {
    const series = if (lookahead_on) alignment.forming else alignment.completed;
    if (index >= series.len) return false;
    const last = series[index] orelse return false;
    if (index == 0) return true;
    const previous = series[index - 1] orelse return true;
    return previous.id != last.id;
}

/// PYNE `_select_htf_agg` + `_htf_agg_field` for one chart bar. Returns `null`
/// for `na` (including a NaN field).
pub fn selectSecurity(
    alignment: *const SecurityAlignment,
    index: usize,
    gaps_on: bool,
    lookahead_on: bool,
    field: Field,
) ?f64 {
    if (index >= alignment.completed.len) return null;
    var selected = alignment.completed[index];
    if (lookahead_on) {
        if (alignment.forming[index]) |forming| selected = forming;
    }
    if (gaps_on and !isBucketStart(alignment, index, lookahead_on)) selected = null;
    const bucket = selected orelse return null;
    const value = bucketField(bucket, field);
    if (std.math.isNan(value)) return null;
    return value;
}

// ---------------------------------------------------------------------------
// Provider cache
// ---------------------------------------------------------------------------

fn cacheKey(alloc: std.mem.Allocator, symbol: []const u8, timeframe: []const u8) EvalError![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ symbol, timeframe });
}

fn fetchBars(ctx: *Context, symbol: []const u8, timeframe: []const u8) EvalError!?[]const Bar {
    const provider = ctx.options.request_provider orelse return null;
    const alloc = ctx.runAlloc();
    const key = try cacheKey(alloc, symbol, timeframe);
    if (ctx.request_cache.bars.get(key)) |cached| return cached;
    const bars = try provider.security_bars(provider.ptr, alloc, symbol, timeframe);
    try ctx.request_cache.bars.put(alloc, key, bars);
    return bars;
}

fn getSecurityAlignment(
    ctx: *Context,
    symbol: []const u8,
    timeframe: []const u8,
    tf: Timeframe,
) EvalError!?*const SecurityAlignment {
    const alloc = ctx.runAlloc();
    const key = try cacheKey(alloc, symbol, timeframe);
    if (ctx.request_cache.security.get(key)) |cached| return cached;
    const provider_bars = try fetchBars(ctx, symbol, timeframe) orelse {
        try ctx.request_cache.security.put(alloc, key, null);
        return null;
    };
    const alignment = try alloc.create(SecurityAlignment);
    alignment.* = try alignProviderSecurity(alloc, ctx.all_bars, provider_bars, tf);
    try ctx.request_cache.security.put(alloc, key, alignment);
    return alignment;
}

fn getSameTfAlignment(
    ctx: *Context,
    symbol: []const u8,
    timeframe: []const u8,
    tf: Timeframe,
) EvalError!?*const SameTfAlignment {
    const alloc = ctx.runAlloc();
    const key = try cacheKey(alloc, symbol, timeframe);
    if (ctx.request_cache.same_tf.get(key)) |cached| return cached;
    const provider_bars = try fetchBars(ctx, symbol, timeframe) orelse {
        try ctx.request_cache.same_tf.put(alloc, key, null);
        return null;
    };
    const alignment = try alloc.create(SameTfAlignment);
    alignment.* = try alignSameTimeframe(alloc, ctx.all_bars, provider_bars, tf);
    try ctx.request_cache.same_tf.put(alloc, key, alignment);
    return alignment;
}

fn getLowerTfAlignment(
    ctx: *Context,
    symbol: []const u8,
    timeframe: []const u8,
) EvalError!?*const LowerTfAlignment {
    const alloc = ctx.runAlloc();
    const key = try cacheKey(alloc, symbol, timeframe);
    if (ctx.request_cache.lower_tf.get(key)) |cached| return cached;
    const provider_bars = try fetchBars(ctx, symbol, timeframe) orelse {
        try ctx.request_cache.lower_tf.put(alloc, key, null);
        return null;
    };
    const alignment = try alloc.create(LowerTfAlignment);
    alignment.* = try alignLowerTimeframe(alloc, ctx.all_bars, provider_bars);
    try ctx.request_cache.lower_tf.put(alloc, key, alignment);
    return alignment;
}

/// Upper bound for `request.footprint(num_ticks, …)`. PYNE is unbounded;
/// the engine refuses absurd ladders with a diagnostic instead of allocating
/// without limit.
pub const MAX_FOOTPRINT_ROWS: i64 = 1000;

// ---------------------------------------------------------------------------
// Argument coercion
// ---------------------------------------------------------------------------

fn hasArg(call: *const CallSite, index: usize, name: []const u8) bool {
    for (call.named) |named| {
        if (std.mem.eql(u8, named.name, name)) return true;
    }
    return index < call.positional.len;
}

fn upperDup(ctx: *Context, text: []const u8) EvalError![]const u8 {
    const out = try ctx.barAlloc().alloc(u8, text.len);
    for (text, 0..) |c, i| out[i] = std.ascii.toUpper(c);
    return out;
}

fn scalarText(ctx: *Context, value: Value) EvalError!?[]const u8 {
    return switch (value) {
        .string => |s| s,
        .color => |c| c,
        .int => |i| try std.fmt.allocPrint(ctx.barAlloc(), "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(ctx.barAlloc(), "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        .tuple => |items| if (items.len != 0) try scalarText(ctx, items[items.len - 1]) else null,
        // PYNE `_resolve_symbol` unwraps a list to its last element, then
        // `str(...)`. Arrays are Python lists in PYNE, so mirror the tuple arm.
        .array => |arr| if (arr.len() != 0) try scalarText(ctx, arr.itemsSlice()[arr.len() - 1]) else null,
        // A map is not symbol-like; `_resolve_symbol` would `str()` the dict,
        // which is never a valid symbol anyway — treat it as absent. An enum
        // is a Python dict in PYNE, so it takes the same path. A matrix
        // renders as `matrix(RxC)` and is likewise never a valid symbol.
        // Drawing handles and chart points are not symbol-like either.
        .map, .matrix, .enum_value, .line, .label, .linefill, .box, .polyline, .table, .chart_point, .footprint, .volume_row => null,
        .type_object, .udt_instance => null,
        .na => null,
    };
}

/// Symbol-like argument: uppercase (PYNE `_resolve_symbol`), `na`/omitted →
/// `default`, a tuple uses its last element (PYNE's list handling).
fn symbolArg(ctx: *Context, value: Value, default: []const u8) EvalError![]const u8 {
    const text = (try scalarText(ctx, value)) orelse return default;
    return upperDup(ctx, text);
}

/// String-like parameter (currency, column, period, …): no case folding.
fn textArg(ctx: *Context, value: Value, default: []const u8) EvalError![]const u8 {
    return (try scalarText(ctx, value)) orelse default;
}

/// PYNE's `bool(gaps_arg)` / `bool(lookahead_arg)`: Python truthiness, so
/// `na` is false, non-empty strings are true, and NaN is true (unlike Pine's
/// numeric comparison rules).
fn truthyArg(value: Value) bool {
    return value.pythonTruthy();
}

fn floatValue(value: f64) Value {
    if (std.math.isNan(value)) return .na;
    return .{ .float = value };
}

fn currentFloat(series: ?*eval.Series) f64 {
    const s = series orelse return std.math.nan(f64);
    if (s.len == 0) return std.math.nan(f64);
    return switch (s.current()) {
        .float => |f| f,
        .int => |i| @floatFromInt(i),
        .bool => |b| if (b) 1.0 else 0.0,
        else => std.math.nan(f64),
    };
}

const placeholders = [_][]const u8{ "", "CHART", "SYMBOL", "TICKER", "NONE", "NA", "UNKNOWN" };

/// PYNE `_is_chart_symbol`: empty/placeholder symbols and host-chart aliases
/// (including `EXCHANGE:TICKER` tails) refer to the chart.
pub fn isChartSymbol(symbol: []const u8, chart_symbol: []const u8) bool {
    const s = std.mem.trim(u8, symbol, " \t\r\n");
    for (placeholders) |placeholder| {
        if (std.ascii.eqlIgnoreCase(s, placeholder)) return true;
    }
    const chart = std.mem.trim(u8, chart_symbol, " \t\r\n");
    if (chart.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(s, chart)) return true;
    const s_tail = if (std.mem.lastIndexOfScalar(u8, s, ':')) |index| s[index + 1 ..] else s;
    const chart_tail = if (std.mem.lastIndexOfScalar(u8, chart, ':')) |index| chart[index + 1 ..] else chart;
    if (std.ascii.eqlIgnoreCase(s_tail, chart_tail)) return true;
    if (std.mem.endsWith(u8, s, chart) or std.mem.endsWith(u8, chart, s)) return true;
    return false;
}

fn chartSeconds(ctx: *Context) ?i64 {
    if (ctx.options.chart_timeframe.len != 0) {
        return timeframeSeconds(ctx.options.chart_timeframe);
    }
    return inferChartSeconds(ctx.all_bars);
}

fn chartEquivalent(ctx: *Context, timeframe: []const u8) bool {
    const tf = std.mem.trim(u8, timeframe, " \t\r\n");
    if (tf.len == 0) return true;
    const requested = timeframeSeconds(tf) orelse return false;
    const chart = chartSeconds(ctx) orelse return true; // unknown chart TF: PYNE's empty-match rule
    return requested == chart;
}

fn chartFieldValue(ctx: *Context, field: Field) Value {
    return switch (field) {
        .open => floatValue(currentFloat(ctx.host_series.open)),
        .high => floatValue(currentFloat(ctx.host_series.high)),
        .low => floatValue(currentFloat(ctx.host_series.low)),
        .close => floatValue(currentFloat(ctx.host_series.close)),
        .volume => floatValue(currentFloat(ctx.host_series.volume)),
        .time => floatValue(@floatFromInt(ctx.bar.time)),
        .hl2 => floatValue((currentFloat(ctx.host_series.high) + currentFloat(ctx.host_series.low)) * 0.5),
        .hlc3 => floatValue((currentFloat(ctx.host_series.high) +
            currentFloat(ctx.host_series.low) +
            currentFloat(ctx.host_series.close)) / 3.0),
        .ohlc4 => floatValue((currentFloat(ctx.host_series.open) +
            currentFloat(ctx.host_series.high) +
            currentFloat(ctx.host_series.low) +
            currentFloat(ctx.host_series.close)) * 0.25),
        .hlcc4 => floatValue((currentFloat(ctx.host_series.high) +
            currentFloat(ctx.host_series.low) +
            currentFloat(ctx.host_series.close) +
            currentFloat(ctx.host_series.close)) * 0.25),
    };
}

/// Optional string parameter: `na` (an omitted argument) is `null`;
/// anything else is coerced with [`scalarText`]. PYNE passes `None` through to
/// the host hook, so an explicit `na` means "parameter absent".
fn optionalText(ctx: *Context, value: Value) EvalError!?[]const u8 {
    if (value == .na) return null;
    return scalarText(ctx, value);
}

/// Provider answer → script value. `null` and NaN are `na`; anything else is a
/// float. The engine never invents a number when the host has none.
fn fundamentalValue(
    ctx: *Context,
    kind: FundamentalKind,
    symbol: []const u8,
    params: FundamentalParams,
) EvalError!Value {
    const provider = ctx.options.request_provider orelse return .na;
    const hook = provider.fundamental orelse return .na;
    const reported = try hook(provider.ptr, kind, symbol, params);
    const value = reported orelse return .na;
    if (std.math.isNan(value)) return .na;
    return .{ .float = value };
}

// ---------------------------------------------------------------------------
// Builtin handlers
// ---------------------------------------------------------------------------

/// `request.security(symbol, timeframe, expression, gaps, lookahead)`.
pub fn security(ctx: *Context, call: *const CallSite) EvalError!Value {
    const symbol = try symbolArg(ctx, call.arg(0, "symbol"), "AAPL");
    const timeframe = try textArg(ctx, call.arg(1, "timeframe"), "D");
    const expression: Value = if (hasArg(call, 2, "expression"))
        call.arg(2, "expression")
    else
        .{ .string = "close" };
    const gaps_on = truthyArg(call.arg(3, "gaps"));
    const lookahead_on = truthyArg(call.arg(4, "lookahead"));

    const same_symbol = isChartSymbol(symbol, ctx.options.chart_symbol);

    switch (expression) {
        .string => |raw| {
            const field = parseField(raw) orelse {
                try ctx.addCallDiagnostic(
                    call,
                    "request.security expression `{s}` is not an OHLCV field",
                    .{raw},
                );
                return .na;
            };
            if (same_symbol and chartEquivalent(ctx, timeframe)) {
                return chartFieldValue(ctx, field);
            }
            return try providerSecurity(ctx, symbol, timeframe, field, gaps_on, lookahead_on);
        },
        else => {
            // A pre-evaluated expression is a chart-timeframe value. It may
            // pass through only for the same symbol at the chart timeframe;
            // there is no HTF re-evaluation in E3.
            if (same_symbol and chartEquivalent(ctx, timeframe)) return expression;
            return .na;
        },
    }
}

fn providerSecurity(
    ctx: *Context,
    symbol: []const u8,
    timeframe: []const u8,
    field: Field,
    gaps_on: bool,
    lookahead_on: bool,
) EvalError!Value {
    const tf = parseTimeframe(timeframe) orelse return .na;
    const chart_secs = chartSeconds(ctx);
    if (chart_secs) |chart| {
        if (tf.seconds == chart) {
            const alignment = try getSameTfAlignment(ctx, symbol, timeframe, tf) orelse return .na;
            const index = ctx.bar_ordinal;
            if (index >= alignment.bars.len) return .na;
            const bucket = alignment.bars[index] orelse return .na;
            return floatValue(bucketField(bucket, field));
        }
        if (!isHigherTimeframe(tf.seconds, chart)) {
            // Finer than the chart: use request.security_lower_tf.
            return .na;
        }
    }
    const alignment = try getSecurityAlignment(ctx, symbol, timeframe, tf) orelse return .na;
    const selected = selectSecurity(alignment, ctx.bar_ordinal, gaps_on, lookahead_on, field) orelse return .na;
    return .{ .float = selected };
}

/// `request.security_lower_tf(symbol, timeframe, expression)`.
pub fn securityLowerTf(ctx: *Context, call: *const CallSite) EvalError!Value {
    const symbol = try symbolArg(ctx, call.arg(0, "symbol"), "AAPL");
    const timeframe = try textArg(ctx, call.arg(1, "timeframe"), "5m");
    const expression = call.arg(2, "expression");
    const field = switch (expression) {
        .string => |raw| parseField(raw) orelse .close,
        else => .close, // PYNE falls back to closes for non-string expressions
    };

    const provider_bars = try fetchBars(ctx, symbol, timeframe) orelse return .na;
    const alignment = try getLowerTfAlignment(ctx, symbol, timeframe) orelse return .na;
    const index = ctx.bar_ordinal;
    if (index >= alignment.indices.len) return .na;

    const indices = alignment.indices[index];
    const out = try ctx.runAlloc().alloc(Value, indices.len);
    for (indices, 0..) |provider_index, i| {
        const bar = provider_bars[provider_index];
        out[i] = floatValue(barField(bar, field));
    }
    return .{ .tuple = out };
}

/// `request.dividends(symbol?, currency?)` — latest dividend amount the host
/// reports for `symbol`, or `na`.
pub fn dividends(ctx: *Context, call: *const CallSite) EvalError!Value {
    const symbol = try symbolArg(ctx, call.arg(0, "symbol"), "AAPL");
    const currency = try optionalText(ctx, call.arg(1, "currency"));
    return fundamentalValue(ctx, .dividends, symbol, .{ .currency = currency });
}

/// `request.earnings(symbol?, currency?)` — earnings per share the host
/// reports for `symbol`, or `na`.
pub fn earnings(ctx: *Context, call: *const CallSite) EvalError!Value {
    const symbol = try symbolArg(ctx, call.arg(0, "symbol"), "AAPL");
    const currency = try optionalText(ctx, call.arg(1, "currency"));
    return fundamentalValue(ctx, .earnings, symbol, .{ .currency = currency });
}

/// `request.splits(symbol?, currency?)` — split ratio the host reports for
/// `symbol`, or `na`.
pub fn splits(ctx: *Context, call: *const CallSite) EvalError!Value {
    const symbol = try symbolArg(ctx, call.arg(0, "symbol"), "AAPL");
    const currency = try optionalText(ctx, call.arg(1, "currency"));
    return fundamentalValue(ctx, .splits, symbol, .{ .currency = currency });
}

/// `request.financial(symbol?, financial_id?, period?)` — SEC-style financial
/// metric (PYNE default `financial_id="REVENUE"`, `period="FY"`).
pub fn financial(ctx: *Context, call: *const CallSite) EvalError!Value {
    const symbol = try symbolArg(ctx, call.arg(0, "symbol"), "AAPL");
    const financial_id = try textArg(ctx, call.arg(1, "financial_id"), "REVENUE");
    const period = try textArg(ctx, call.arg(2, "period"), "FY");
    return fundamentalValue(ctx, .financial, symbol, .{
        .financial_id = financial_id,
        .period = period,
    });
}

/// `request.quandl(quandl_code?, column?)` — dataset value (PYNE defaults
/// `EIA/PET_RWTC_D` / `Value`). The code is upper-cased like PYNE's
/// `_resolve_symbol`.
pub fn quandl(ctx: *Context, call: *const CallSite) EvalError!Value {
    const code = try symbolArg(ctx, call.arg(0, "quandl_code"), "EIA/PET_RWTC_D");
    const column = try textArg(ctx, call.arg(1, "column"), "Value");
    return fundamentalValue(ctx, .quandl, code, .{ .column = column });
}

/// `request.economic(country?, indicator_code?)` — macro indicator (PYNE
/// defaults `US` / `UNRATE`).
pub fn economic(ctx: *Context, call: *const CallSite) EvalError!Value {
    const country = try symbolArg(ctx, call.arg(0, "country"), "US");
    const indicator_code = try textArg(ctx, call.arg(1, "indicator_code"), "UNRATE");
    return fundamentalValue(ctx, .economic, country, .{ .indicator_code = indicator_code });
}

/// `request.currency_rate(from_currency?, to_currency?)` — FX rate for the
/// pair (PYNE defaults `USD/EUR`). The `FROM/TO` pair (both upper-cased) is
/// passed as the symbol; `from_currency`/`to_currency` are repeated in the
/// params. PYNE prefers a live FX pair ticker before the fundamental hook;
/// this engine has no ticker hook in the seam (documented divergence).
pub fn currencyRate(ctx: *Context, call: *const CallSite) EvalError!Value {
    const from = try symbolArg(ctx, call.arg(0, "from_currency"), "USD");
    const to = try symbolArg(ctx, call.arg(1, "to_currency"), "EUR");
    const pair = try std.fmt.allocPrint(ctx.barAlloc(), "{s}/{s}", .{ from, to });
    return fundamentalValue(ctx, .currency_rate, pair, .{
        .from_currency = from,
        .to_currency = to,
    });
}

/// Numeric `num_ticks` argument: `null` with one diagnostic when invalid.
/// Absent means PYNE's default of 100.
fn footprintNumTicks(ctx: *Context, call: *const CallSite) EvalError!?i64 {
    if (!hasArg(call, 0, "num_ticks")) return 100;
    const value: f64 = switch (call.arg(0, "num_ticks")) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1 else 0,
        else => {
            try ctx.addCallDiagnostic(call, "request.footprint: `num_ticks` must be a whole number", .{});
            return null;
        },
    };
    if (!std.math.isFinite(value) or @trunc(value) != value or
        value < 1 or value > @as(f64, @floatFromInt(MAX_FOOTPRINT_ROWS)))
    {
        try ctx.addCallDiagnostic(
            call,
            "request.footprint: `num_ticks` must be a whole number in 1..{d}",
            .{MAX_FOOTPRINT_ROWS},
        );
        return null;
    }
    return @intFromFloat(value);
}

/// Numeric `va_percentage` argument: absent or explicit `na` means PYNE's
/// default of 70; out-of-range values clamp to `[0, 100]` (PYNE clamps too).
fn footprintVaPercentage(ctx: *Context, call: *const CallSite) EvalError!?f64 {
    if (!hasArg(call, 1, "va_percentage")) return 70.0;
    const value: f64 = switch (call.arg(1, "va_percentage")) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        .na => return 70.0,
        else => {
            try ctx.addCallDiagnostic(call, "request.footprint: `va_percentage` must be a number", .{});
            return null;
        },
    };
    if (std.math.isNan(value)) {
        try ctx.addCallDiagnostic(call, "request.footprint: `va_percentage` must be a number", .{});
        return null;
    }
    if (std.math.isInf(value)) return if (value > 0) 100.0 else 0.0;
    return std.math.clamp(value, 0.0, 100.0);
}

/// `request.footprint(num_ticks?, va_percentage?, symbol?)` — this bar's
/// bid/ask volume per price level from the provider. The script receives a
/// `Footprint` value (PYNE `Footprint`) whose rows the `footprint.*` and
/// `volume_row.*` builtins consume. No provider, or an empty row set,
/// yields `na`. The aggregates and the POC/VA indices are derived at
/// construction (see `footprint.zig`); the engine attaches no other
/// semantics to `num_ticks` / `va_percentage` than what the provider seam
/// carries.
pub fn footprint(ctx: *Context, call: *const CallSite) EvalError!Value {
    const num_ticks = try footprintNumTicks(ctx, call) orelse return .na;
    const va_percentage = try footprintVaPercentage(ctx, call) orelse return .na;
    const chart_default: []const u8 = if (std.mem.trim(u8, ctx.options.chart_symbol, " \t\r\n").len == 0)
        "ES" // PYNE's literal default for the (unused) symbol argument
    else
        ctx.options.chart_symbol;
    const symbol = try symbolArg(ctx, call.arg(2, "symbol"), chart_default);

    const provider = ctx.options.request_provider orelse return .na;
    const hook = provider.footprint orelse return .na;
    const rows = try hook(provider.ptr, ctx.runAlloc(), .{
        .symbol = symbol,
        .bar_ordinal = ctx.bar_ordinal,
        .bar_time = ctx.bar.time,
        .bar = ctx.bar,
        .num_ticks = num_ticks,
        .va_percentage = va_percentage,
    }) orelse return .na;
    if (rows.len == 0) return .na;

    // Normalize the provider rows into the arena-owned VolumeRow slice
    // `footprint.build` stores; the `Footprint` derives aggregates and the
    // POC/VA indices here, once, so the accessors never recompute them.
    const alloc = ctx.runAlloc();
    const vol_rows = try alloc.alloc(value_mod.VolumeRow, rows.len);
    for (rows, 0..) |row, i| {
        vol_rows[i] = .{
            .up_price = row.up_price,
            .down_price = row.down_price,
            .buy_volume = row.buy_volume,
            .sell_volume = row.sell_volume,
        };
    }
    return .{ .footprint = try footprint_mod.build(alloc, num_ticks, va_percentage, vol_rows) };
}

/// `request.seed(seed_value)` — reseed the deterministic per-run PRNG.
/// PYNE defaults an omitted seed to `0`.
pub fn seed(ctx: *Context, call: *const CallSite) EvalError!Value {
    const raw: Value = if (hasArg(call, 0, "seed")) call.arg(0, "seed") else .{ .int = 0 };
    ctx.random_state = @bitCast(seedInt(raw));
    return .na;
}

fn fnv1a(text: []const u8) u64 {
    var hash: u64 = 0xCBF2_9CE4_8422_2325;
    for (text) |byte| {
        hash ^= byte;
        hash *%= 0x0000_0100_0000_01B3;
    }
    return hash;
}

fn hashSeed(text: []const u8) i64 {
    return @intCast(fnv1a(text) & 0xFFFF_FFFF);
}

/// PYNE `int(seed_value)` with a deterministic hash fallback. Python's
/// `hash(str)` is randomized per process; FNV-1a keeps runs reproducible.
fn seedInt(value: Value) i64 {
    return switch (value) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) break :blk hashSeed("float");
            const truncated = @trunc(f);
            const min: f64 = @floatFromInt(std.math.minInt(i64));
            const max: f64 = @floatFromInt(std.math.maxInt(i64));
            if (truncated < min or truncated > max) break :blk hashSeed("float");
            break :blk @intFromFloat(truncated);
        },
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch hashSeed(s),
        .na => hashSeed("None"),
        .color => |c| hashSeed(c),
        .tuple => hashSeed("tuple"),
        // Python `int(list)` raises; PYNE falls back to `hash(str(list))`.
        // The deterministic FNV tag matches the tuple arm's approximation.
        .array => hashSeed("list"),
        // Python `int(map)` raises; same FNV fallback for the Map type.
        .map => hashSeed("map"),
        // PYNE binds an enum as a plain dict, so `int(enum)` raises and the
        // deterministic fallback hashes the type tag `dict`.
        .enum_value => hashSeed("dict"),
        // Python `int(matrix)` raises; same FNV fallback for the Matrix type.
        .matrix => hashSeed("matrix"),
        // Python `int(drawing)` / `int(chart.point)` raise; same FNV fallback.
        .line => hashSeed("line"),
        .box => hashSeed("box"),
        .polyline => hashSeed("polyline"),
        .table => hashSeed("table"),
        .label => hashSeed("label"),
        .linefill => hashSeed("linefill"),
        .chart_point => hashSeed("chart.point"),
        .footprint => hashSeed("footprint"),
        .volume_row => hashSeed("volume_row"),
        // Python `int(type)` / `int(instance)` raise; same FNV fallback.
        .type_object => hashSeed("type"),
        .udt_instance => hashSeed("object"),
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "request: PYNE timeframe parser shortcuts and suffixes" {
    try testing.expectEqual(@as(?i64, 3_600), timeframeSeconds("1H"));
    try testing.expectEqual(@as(?i64, 3_600), timeframeSeconds("H"));
    try testing.expectEqual(@as(?i64, 900), timeframeSeconds("15"));
    try testing.expectEqual(@as(?i64, 86_400), timeframeSeconds("D"));
    try testing.expectEqual(@as(?i64, 604_800), timeframeSeconds("W"));
    try testing.expectEqual(@as(?i64, 2_592_000), timeframeSeconds("M"));
    try testing.expectEqual(@as(?i64, 2_592_000), timeframeSeconds("MO"));
    try testing.expectEqual(@as(?i64, 2_592_000), timeframeSeconds("MONTH"));
    try testing.expectEqual(@as(?i64, 7_776_000), timeframeSeconds("3M"));
    try testing.expectEqual(@as(?i64, 259_200), timeframeSeconds("3D"));
    try testing.expectEqual(@as(?i64, 1), timeframeSeconds("1S"));
    try testing.expectEqual(@as(?i64, null), timeframeSeconds("nope"));
    try testing.expect(timeframesEquivalent("D", "1D"));
    try testing.expect(timeframesEquivalent("60", "1H"));
    try testing.expect(timeframesEquivalent("", "5"));
    try testing.expect(!timeframesEquivalent("5", "15"));
}

test "request: bucket ids are UTC calendar based for D/W/M" {
    // 2023-11-14 22:13:20 UTC (a Tuesday).
    const t: i64 = 1_700_000_000;
    const day = bucketOf(t, parseTimeframe("D").?).?;
    try testing.expectEqual(@as(i64, 1_699_920_000), day.start);
    const week = bucketOf(t, parseTimeframe("W").?).?;
    // Monday 2023-11-13 00:00 UTC.
    try testing.expectEqual(@as(i64, 1_699_833_600), week.start);
    const month = bucketOf(t, parseTimeframe("M").?).?;
    try testing.expectEqual(@as(i64, 1_698_796_800), month.start); // 2023-11-01
}

test "request: provider alignment gaps/lookahead on a two-bucket chart" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Base is a multiple of 300 s and 900 s, so the chart bars and provider
    // bars share the same fixed-width bucket boundaries.
    const base: i64 = 1_700_000_100;
    const chart = [_]Bar{
        .{ .time = base },
        .{ .time = base + 60 },
        .{ .time = base + 120 },
        .{ .time = base + 180 },
        .{ .time = base + 240 },
        .{ .time = base + 300 },
        .{ .time = base + 360 },
        .{ .time = base + 420 },
        .{ .time = base + 480 },
        .{ .time = base + 540 },
    };
    const provider = [_]Bar{
        .{ .time = base, .open = 10, .high = 20, .low = 5, .close = 15, .volume = 100 },
        .{ .time = base + 300, .open = 30, .high = 40, .low = 25, .close = 35, .volume = 200 },
    };
    const tf = parseTimeframe("5").?;
    const alignment = try alignProviderSecurity(alloc, &chart, &provider, tf);

    // lookahead_off: the first bucket only completes at chart bar 5.
    try testing.expectEqual(@as(?f64, null), selectSecurity(&alignment, 0, false, false, .close));
    try testing.expectEqual(@as(?f64, 15), selectSecurity(&alignment, 5, false, false, .close));
    try testing.expectEqual(@as(?f64, 15), selectSecurity(&alignment, 9, false, false, .close));

    // lookahead_on: each bucket's final value is visible from its first bar.
    try testing.expectEqual(@as(?f64, 15), selectSecurity(&alignment, 0, false, true, .close));
    try testing.expectEqual(@as(?f64, 35), selectSecurity(&alignment, 5, false, true, .close));

    // gaps_on composes with both.
    try testing.expectEqual(@as(?f64, null), selectSecurity(&alignment, 0, true, false, .close));
    try testing.expectEqual(@as(?f64, 15), selectSecurity(&alignment, 5, true, false, .close));
    try testing.expectEqual(@as(?f64, null), selectSecurity(&alignment, 6, true, false, .close));
    try testing.expectEqual(@as(?f64, 15), selectSecurity(&alignment, 0, true, true, .close));
    try testing.expectEqual(@as(?f64, null), selectSecurity(&alignment, 1, true, true, .close));
    try testing.expectEqual(@as(?f64, 35), selectSecurity(&alignment, 5, true, true, .close));
}

test "request: seed is deterministic and changes the math.random stream" {
    var run_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer run_arena.deinit();
    var bar_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer bar_arena.deinit();
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    var ctx = Context{
        .run_arena = &run_arena,
        .bar_arena = &bar_arena,
        .registry = &registry,
    };

    const call = CallSite{ .id = 1, .name = "request.seed" };
    var seed_call = call;
    const arg = [_]Value{.{ .int = 42 }};
    seed_call.positional = &arg;
    _ = try seed(&ctx, &seed_call);
    const first = ctx.nextRandomOpen01();
    _ = try seed(&ctx, &seed_call);
    const second = ctx.nextRandomOpen01();
    try testing.expectEqual(first, second);

    const other_arg = [_]Value{.{ .int = 43 }};
    var other_call = call;
    other_call.positional = &other_arg;
    _ = try seed(&ctx, &other_call);
    try testing.expect(ctx.nextRandomOpen01() != first);
}
