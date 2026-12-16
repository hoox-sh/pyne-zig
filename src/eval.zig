// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Bar-by-bar evaluator substrate (E0).
//!
//! This is the evaluation skeleton that every Phase 4 builtin wave plugs
//! into. It deliberately contains **no Pine builtin semantics**: the global
//! dispatch table starts empty, and a builtin is a `Builtin` record (name +
//! function pointer) registered by the embedding test/host. E1 fills the
//! table namespace by namespace.
//!
//! # What E0 provides
//!
//! - [`Bar`] input and a deterministic bar loop.
//! - [`EvalOutput`]: plots, fills, drawing placeholders, strategy events,
//!   alerts, logs, diagnostics, per-bar last values and bar times — records
//!   only, never rendering or I/O.
//! - The core expression/statement walk over the slice-2 AST: literals,
//!   names, binary/unary/boolean/compare operators with PYNE `na` rules,
//!   ternaries, subscripts (series history), assignments, `var`/`varip`,
//!   `if`/`while`/`for`/`switch`/`once`, tuples, `enum` declarations and
//!   (Phase 5b) `type` declarations and `for…in` destructuring.
//! - [`dispatch`]: the **single** call seam shared by the interpreter and
//!   the IR (`src/ir.zig`). A [`CallSite`] is built once per call execution
//!   and handed to the registered [`Builtin`].
//! - [`TraceSink`]: an optional hook the IR installs to record every call as
//!   a `CallDyn` instruction before it reaches [`dispatch`]. The interpreter
//!   leaves it null. This is how E1 onward exercises one builtin on both
//!   surfaces without duplicating semantics.
//! - [`ExportRecord`]: the ordered `export` declarations observed by a run
//!   (`export type` / `export enum` / `export x = …`), deduped by
//!   `(name, kind)` like pyne-rust's `record_export`.
//!
//! # Allocator discipline
//!
//! Two arenas per run:
//!
//! - **run arena** — survives the whole run: series buffers, bindings,
//!   output records, diagnostics. [`Result`] owns it; `EvalOutput` slices
//!   alias it and are valid until `Result.deinit`.
//! - **bar arena** — reset at the start of every bar. Temporary strings
//!   (dotted callee names, argument arrays, tuples) live here. Anything that
//!   must survive the bar is cloned into the run arena by the evaluator
//!   (`Value.clone`, `Series.append`, output builders).
//!
//! No allocator lives in a global. No I/O or network happens here. Runtime
//! failures become [`EvalDiagnostic`] records and `na`, never exceptions or
//! panics; only allocation failure returns an error.

const std = @import("std");
const ast = @import("ast.zig");
const constants = @import("constants.zig");
const value_mod = @import("value.zig");
const series_mod = @import("series.zig");
const time_intrinsics = @import("time_intrinsics.zig");
const request_mod = @import("request.zig");
const ta_mod = @import("ta.zig");
const strategy_mod = @import("strategy.zig");

pub const Value = value_mod.Value;
pub const Series = series_mod.Series;

/// Allocation failure is the only error this module returns. Pine runtime
/// errors are diagnostics (see [`EvalDiagnostic`]), not Zig errors.
pub const EvalError = std.mem.Allocator.Error || error{BudgetExhausted};

/// Iteration cap for `while` / `for` so a malformed script cannot hang the
/// host. PYNE has its own loop guard; this is the E0 safety net.
pub const MAX_LOOP_ITERATIONS: usize = 100_000;

// ---------------------------------------------------------------------------
// Bars and output records
// ---------------------------------------------------------------------------

/// One OHLCV bar plus its timestamp and absolute index.
pub const Bar = struct {
    open: f64 = 0.0,
    high: f64 = 0.0,
    low: f64 = 0.0,
    close: f64 = 0.0,
    volume: f64 = 0.0,
    /// Epoch seconds (PYNE/Pine `time`).
    time: i64 = 0,
    /// Absolute bar index injected as Pine `bar_index`.
    bar_index: i64 = 0,
};

/// Per-column plot-family metadata, mirroring the PYNE `Plot` capture fields
/// the host response packer needs (`_capture_plot` in `runtime/evaluator.py`).
/// `kind` is the family name (`plot`, `hline`, `bgcolor`, …); `color` is the
/// raw `color=` argument (`na` when absent); `linewidth` is PYNE's
/// `_as_int(v, 1)` coercion; `style` is the wire style (`""` = absent, so a
/// plain `plot` column emits no `style` key, exactly like PYNE).
pub const PlotMeta = struct {
    kind: []const u8 = "plot",
    color: Value = .na,
    linewidth: i64 = 1,
    style: []const u8 = "",
};

/// One plot call-site column: `values.len == output.bar_count`, `na` on bars
/// where the call site did not run. `site` is the stable AST call-site id.
pub const PlotRecord = struct {
    site: usize,
    name: []const u8,
    values: []const Value,
    /// Backend phase 3a-2: plot-family metadata for the host packer. The
    /// record-only E-phase columns keep the `plot` defaults.
    kind: []const u8 = "plot",
    color: Value = .na,
    linewidth: i64 = 1,
    style: []const u8 = "",
};

/// `fill(plot1, plot2, …)` record. No rendering.
pub const FillRecord = struct {
    plot1: []const u8 = "",
    plot2: []const u8 = "",
    color: Value = .na,
    title: []const u8 = "fill",
    bar_index: i64 = 0,
};

/// Drawing object kinds. E7a implements `line`, `label` and the `line.fill`
/// linefill alias; E7b fills the remaining kinds. The type lives in
/// [`value.zig`](value.zig) beside the handle payloads and is re-exported
/// here for the evaluator's output records.
pub const DrawingKind = value_mod.DrawingKind;

/// One drawing record. E0 only defines the envelope; E7a fills the
/// line/label/linefill payloads. `EvalOutput.drawings` stores stable
/// pointers so handles stay valid while the run appends records.
pub const DrawingRecord = value_mod.DrawingRecord;

/// Strategy event kinds. E5 owns their semantics; E0 owns the record shape.
pub const StrategyEventKind = enum { entry, exit, close, cancel, order, risk };

/// Record-only strategy event.
pub const StrategyEventRecord = struct {
    kind: StrategyEventKind,
    bar_index: i64 = 0,
    direction: []const u8 = "",
    id: []const u8 = "",
    qty: Value = .na,
    price: Value = .na,
};

pub const AlertKind = enum { alertcondition, alert };

/// Record-only alert. The engine never sends; the host delivers.
/// `title` is the `alertcondition` title (default `"Alert"`); `alert()` has
/// no title and leaves it empty (PYNE `AlertEvent.title`).
pub const AlertRecord = struct {
    kind: AlertKind = .alertcondition,
    bar_index: i64 = 0,
    title: []const u8 = "",
    message: []const u8 = "",
    freq: []const u8 = "",
};

pub const LogLevel = enum { info, warning, @"error" };

/// Record-only `log.*` entry. The engine never writes logs.
pub const LogRecord = struct {
    level: LogLevel,
    bar_index: i64 = 0,
    message: []const u8 = "",
};

/// The kind of an `export` declaration (pyne-rust `ExportKind`).
pub const ExportKind = enum { function, type, variable };

/// One observed `export` declaration, in declaration order and deduped by
/// `(name, kind)`. `export type` / `export enum` record `.type`;
/// `export x = …` records `.variable`.
pub const ExportRecord = struct {
    name: []const u8,
    kind: ExportKind,
};

/// E8a: PYNE `_alert_fire_bars` key — one entry per distinct
/// `(source/kind, title, message, freq)` that has fired, carrying the last bar
/// it fired on. `alert()` uses this for `once_per_bar` /
/// `once_per_bar_close` gating; `alertcondition` uses it with its title.
/// The engine has no `barstate`, so every bar is treated as confirmed (PYNE's
/// no-barstate default). Owned by the run arena.
pub const AlertFireKey = struct {
    kind: AlertKind,
    title: []const u8 = "",
    message: []const u8,
    freq: []const u8,
    last_bar: i64,
};

/// Runtime diagnostic (unknown name, unsupported E0 construct, integer
/// overflow, …). Owned by the run arena.
pub const EvalDiagnostic = struct {
    message: []const u8,
    span: ast.Span = .{},
};

/// Everything one full bar-loop run produces. All slices alias the run arena
/// owned by [`Result`]; they are valid until `Result.deinit`.
pub const EvalOutput = struct {
    /// Last statement value per bar (PYNE `visit(Script)` result).
    values: []const Value,
    /// One timestamp per bar, in input order.
    bar_times: []const i64,
    /// Number of bars executed (`bar_times.len`).
    bar_count: usize,
    plots: []const PlotRecord,
    fills: []const FillRecord,
    /// One pointer per drawing record in creation order; handles alias these
    /// records and mutation is visible here until `Result.deinit`.
    drawings: []const *DrawingRecord,
    strategy_events: []const StrategyEventRecord,
    alerts: []const AlertRecord,
    logs: []const LogRecord,
    diagnostics: []const EvalDiagnostic,
    /// Ordered `export` declarations observed by the run, deduped by
    /// `(name, kind)`. Empty for a script with no exports.
    exports: []const ExportRecord = &.{},
    /// E5a: final strategy ledger for this run. Allocated in the run arena;
    /// null only for a headless context that never touched the seam. One
    /// strategy per script (PYNE `_strategy_state`).
    strategy: ?*const strategy_mod.State = null,
};

/// Owns the run arena behind an [`EvalOutput`]. Call `deinit` when done.
pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    output: EvalOutput,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
    }
};

// ---------------------------------------------------------------------------
// Builtin dispatch seam
// ---------------------------------------------------------------------------

/// One keyword argument, in written order.
pub const NamedArg = struct {
    name: []const u8,
    value: Value,
    /// Series backing the argument, when it is a series-backed name. Same
    /// rule as [`CallSite.positional_series`]; `offset(source=…)` uses it.
    series: ?*Series = null,
};

/// A fully evaluated call, handed to a builtin. The same value is built by
/// the interpreter and by the IR's `CallDyn`, so a handler cannot tell which
/// surface invoked it.
pub const CallSite = struct {
    /// Stable AST call-node identity (`@intFromPtr(node)`), used to key
    /// per-call-site series.
    id: usize,
    /// Dotted callee name as written (`dummy`, `ta.sma`, `str.tostring`).
    name: []const u8,
    /// Positional arguments in written order (keyword args removed).
    positional: []const Value = &.{},
    /// Series backing each positional argument, aligned with `positional`.
    /// Present when the written argument is a series-backed name (host OHLCV,
    /// a subscripted local, …); `null` for scalar expressions. E1a's
    /// `math.sum(series, length)` uses this; the interpreter and IR populate
    /// it identically because both go through `evalCall`.
    positional_series: []const ?*Series = &.{},
    /// True when the written positional argument is a **bare** series-backed
    /// name (e.g. `close`, not `close[0]`). PYNE hands non-incremental
    /// handlers a `PineSeries` object for that shape, so handlers that
    /// require a scalar see a non-numeric value and take their fallback.
    /// `ta.breakout_detection` uses this to reproduce PYNE's `isinstance`
    /// branch; subscripted names stay scalar on both sides.
    positional_bare_series: []const bool = &.{},
    /// Keyword arguments in written order.
    named: []const NamedArg = &.{},
    span: ast.Span = .{},

    /// Read a parameter by name first, then positional slot. Returns `na`
    /// when absent — the Pine "omitted argument" convention.
    pub fn arg(self: *const CallSite, index: usize, name: []const u8) Value {
        if (name.len != 0) {
            for (self.named) |n| {
                if (std.mem.eql(u8, n.name, name)) return n.value;
            }
        }
        if (index < self.positional.len) return self.positional[index];
        return .na;
    }

    /// Positional argument only (`na` when absent).
    pub fn positionalArg(self: *const CallSite, index: usize) Value {
        if (index < self.positional.len) return self.positional[index];
        return .na;
    }

    /// True when positional argument `index` was written as a bare
    /// series-backed name (PYNE passes a `PineSeries` object for that shape).
    pub fn bareSeriesArg(self: *const CallSite, index: usize) bool {
        return index < self.positional_bare_series.len and self.positional_bare_series[index];
    }

    /// Keyword argument only (`na` when absent).
    pub fn namedArg(self: *const CallSite, name: []const u8) Value {
        for (self.named) |n| {
            if (std.mem.eql(u8, n.name, name)) return n.value;
        }
        return .na;
    }

    /// True when a parameter was actually written, by name or position. This
    /// distinguishes an omitted argument from an explicit `na` value.
    pub fn hasArg(self: *const CallSite, index: usize, name: []const u8) bool {
        if (name.len != 0) {
            for (self.named) |n| {
                if (std.mem.eql(u8, n.name, name)) return true;
            }
        }
        return index < self.positional.len;
    }
};

/// Builtin implementation. Receives the live context (for series state,
/// output records and diagnostics) and the evaluated call. Must not do I/O.
pub const BuiltinFn = *const fn (ctx: *Context, call: *const CallSite) EvalError!Value;

/// Registry entry: the Pine-visible name plus its handler.
pub const Builtin = struct {
    name: []const u8,
    func: BuiltinFn,
};

/// Global builtin table. E0 ships it **empty**; E1 registers namespaces.
/// Registration order is irrelevant; lookup is by exact Pine name.
pub const BuiltinRegistry = struct {
    entries: std.StringHashMapUnmanaged(Builtin) = .empty,

    /// Empty registry. No allocator is stored; `register`/`deinit` take one.
    pub fn init() BuiltinRegistry {
        return .{};
    }

    /// Register (or replace) a builtin. `name` must outlive the registry
    /// (static string or source/run-arena slice).
    pub fn register(self: *BuiltinRegistry, alloc: std.mem.Allocator, builtin: Builtin) EvalError!void {
        try self.entries.put(alloc, builtin.name, builtin);
    }

    /// Look up a builtin by exact Pine name. The returned record is a copy;
    /// the handler pointer and name are borrowed from the registry.
    pub fn get(self: *const BuiltinRegistry, name: []const u8) ?Builtin {
        return self.entries.get(name);
    }

    /// Free the index with the allocator used for `register` (a no-op under
    /// an arena). Builtin records themselves are not owned here.
    pub fn deinit(self: *BuiltinRegistry, alloc: std.mem.Allocator) void {
        self.entries.deinit(alloc);
    }
};

/// Metadata recorded by the IR trace sink before dispatch.
pub const CallSiteInfo = struct {
    /// Stable AST call-site identity.
    site: usize,
    name: []const u8,
    argc: usize,
    span: ast.Span,
};

/// The IR installs this sink; the interpreter leaves `Options.trace` null.
/// The sink runs **before** [`dispatch`], so every recorded `CallDyn` is a
/// call that actually executed.
pub const TraceSink = struct {
    ptr: *anyopaque,
    record: *const fn (ptr: *anyopaque, info: CallSiteInfo) EvalError!void,
};

/// The one dispatch function both surfaces use. Unknown names become a
/// diagnostic and `na` (PYNE raises; the engine records instead).
pub fn dispatch(ctx: *Context, call: *const CallSite) EvalError!Value {
    // Cooperative fuel check (per dispatch — the hot path both surfaces
    // share; see Options.fuel).
    if (ctx.fuel <= 0) return error.BudgetExhausted;
    ctx.fuel -= 1;
    const builtin = ctx.registry.get(call.name) orelse {
        try ctx.diagOnce(call.id, call.span, "unknown function `{s}`", .{call.name});
        return .na;
    };
    return builtin.func(ctx, call);
}

// ---------------------------------------------------------------------------
// Evaluator context
// ---------------------------------------------------------------------------

/// Fixed default seed for the per-run `math.random` stream. `"SEEDSEEDSEEDSEED"`
/// spelled fancifully; override with [`Options.random_seed`].
pub const DEFAULT_RANDOM_SEED: u64 = 0x5EED_5EED_5EED_5EED;

/// Options for one run.
pub const Options = struct {
    /// Realtime forming bar. `varip` re-runs its initializer and the
    /// start-of-bar carry is skipped, matching PYNE's tick semantics.
    is_realtime: bool = false,
    /// Host state reachable from builtins via [`Context.userData`].
    user_data: ?*anyopaque = null,
    /// IR trace hook; null on the interpreter surface.
    trace: ?TraceSink = null,
    /// History depth for evaluator-created series (PYNE default 1000).
    default_history_length: usize = series_mod.DEFAULT_HISTORY_LENGTH,
    /// Cooperative fuel budget (owner decision 2026-12-04, BACKEND-PLAN §7
    /// decision 6): the combined number of bar iterations + builtin
    /// dispatches this run may consume. `null` = unlimited (the engine's
    /// own tests); the HTTP layer always sets a budget derived from
    /// `timeout_seconds`. Exhaustion is `error.BudgetExhausted`; no
    /// watchdog, no process kill — checks happen only at the cooperative
    /// points (per bar, per dispatch).
    fuel: ?i64 = null,
    /// Seed for the deterministic per-run `math.random` SplitMix64 stream.
    /// PYNE delegates to Python's unseeded global RNG; this is the documented
    /// divergence that keeps both surfaces and repeat runs identical.
    random_seed: u64 = DEFAULT_RANDOM_SEED,
    /// Host wall clock for `timenow`, in epoch seconds. `null` captures
    /// [`time_intrinsics.nowSeconds`] once at run start (PYNE hosts may seed
    /// `context['timenow']`; this is the same seam). Tests pin it.
    timenow: ?i64 = null,
    /// E3a: host data provider for `request.*`. `null` is the no-op provider:
    /// every request resolves to `na`/an empty tuple. The provider must be
    /// deterministic within a run; the evaluator caches its answers.
    request_provider: ?request_mod.RequestProvider = null,
    /// E3: host chart symbol for same-symbol `request.security` passthrough.
    /// Compared case-insensitively, including `EXCHANGE:TICKER` tails.
    chart_symbol: []const u8 = "AAPL",
    /// E3: host chart timeframe (`"1"`, `"5"`, `"D"`, …). Empty means infer
    /// from the input bar spacing (median positive delta).
    chart_timeframe: []const u8 = "",
    /// E5a: strategy settings normally read from `strategy(...)`. The
    /// declaration builtin is E5c, so a host/tests pin the same values here.
    /// Defaults are PYNE `StrategyState` defaults.
    strategy: strategy_mod.Config = .{},
};

/// A variable binding. `series` is present when the name is used with
/// `name[n]` (or is a host OHLCV name); `written_bar` makes same-bar writes
/// overwrite the current sample instead of appending.
pub const Binding = struct {
    value: Value = .na,
    series: ?*Series = null,
    written_bar: i64 = -1,
    /// Declaration-site key when this binding is a `var`/`varip`.
    persist_site: ?usize = null,
};

/// Host OHLCV/time history, always tracked so `close[1]` / `time[n]` work
/// without a pre-scan.
pub const HostSeries = struct {
    open: ?*Series = null,
    high: ?*Series = null,
    low: ?*Series = null,
    close: ?*Series = null,
    volume: ?*Series = null,
    time: ?*Series = null,
    bar_index: ?*Series = null,
};

const PlotBuilder = struct {
    site: usize,
    name: []const u8,
    values: std.ArrayListUnmanaged(Value) = .empty,
    kind: []const u8 = "plot",
    color: Value = .na,
    linewidth: i64 = 1,
    style: []const u8 = "",
};

const Flow = enum { normal, break_, continue_ };

const StmtResult = struct {
    value: Value = .na,
    flow: Flow = .normal,
};

/// The evaluator. Holds the mutable run state; the AST walk methods live on
/// this type. Builtins receive `*Context` and may read/update series, output
/// builders and diagnostics, but must not call the AST walker.
pub const Context = struct {
    /// Pointer to the arena owned by the caller / [`Result`].
    run_arena: *std.heap.ArenaAllocator,
    /// Pointer to the per-bar scratch arena (reset every bar).
    bar_arena: *std.heap.ArenaAllocator,
    registry: *const BuiltinRegistry,
    options: Options = .{},

    /// Cooperative fuel remaining (bar iterations + dispatches); inert at
    /// maxInt when no budget was set. Checked in the bar loop and in
    /// [`dispatch`] — the two cooperative points both surfaces share.
    fuel: i64 = std.math.maxInt(i64),

    bar: Bar = .{},
    bar_index: i64 = 0,
    /// Zero-based ordinal of the bar currently executing (independent of the
    /// input's `bar_index`); plot columns are indexed by this.
    bar_ordinal: usize = 0,

    vars: std.StringHashMapUnmanaged(Binding) = .empty,
    series_store: series_mod.SeriesStore = .{},
    /// E4a: per-call-site incremental `ta.*` state (see `src/ta.zig`). Keyed
    /// by [`CallSite.id`], so two textual calls never share a window.
    ta_store: ta_mod.Store = .{},
    /// E9c: per-call-site `fixnan` carry-forward (PYNE has no zero seed).
    fixnan_state: std.AutoHashMapUnmanaged(usize, Value) = .empty,
    persist: series_mod.Persist = .{},
    history_names: std.StringHashMapUnmanaged(void) = .empty,
    once_sites: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// `break`/`continue` raised inside an expression-shaped control-flow
    /// body (`if`, `switch`, `once`) and waiting for the enclosing statement
    /// list to consume it. Cleared by [`evalStmtList`].
    pending_flow: Flow = .normal,
    /// Enum declaration sites already evaluated (PYNE `_pine_defs_locked`:
    /// declarations run on the first bar and are reused on later bars).
    enum_sites: std.AutoHashMapUnmanaged(usize, void) = .empty,
    diag_sites: std.AutoHashMapUnmanaged(usize, void) = .empty,
    call_written_bar: std.AutoHashMapUnmanaged(usize, i64) = .empty,
    host_series: HostSeries = .{},
    /// E2 bare time intrinsics, in [`time_intrinsics.names`] order. Seeded as
    /// per-bar series in `run()`; a null or empty series means a headless or
    /// zero-bar run, and the bare name reads `Int(0)`.
    time_series: [time_intrinsics.names.len]?*Series = @splat(null),
    /// Final bar's injected `bar_index` (`last_bar_index`, run-constant).
    last_bar_index: i64 = 0,
    /// Final bar's open time (`last_bar_time`, run-constant, epoch seconds).
    last_bar_time: i64 = 0,
    /// `timenow` for this run: `options.timenow` or the host wall clock
    /// captured once at run start (epoch seconds).
    run_now: i64 = 0,
    /// SplitMix64 state for `math.random`; seeded from `options.random_seed`
    /// and reset by `request.seed` (E3).
    random_state: u64 = DEFAULT_RANDOM_SEED,
    /// E3: provider bar/alignment cache. Owned by the run arena.
    request_cache: request_mod.Cache = .{},
    /// E3: the full input bar slice, so `request.*` can align chart-relative
    /// intervals. Set once by `run`; empty in headless dispatch tests.
    all_bars: []const Bar = &.{},
    /// E5a: one strategy broker per run (PYNE `_strategy_state`). Allocated
    /// from the run arena by [`ensureStrategy`] / `evalBarsWithOptions`.
    strategy_state: ?*strategy_mod.State = null,

    values: std.ArrayListUnmanaged(Value) = .empty,
    bar_times: std.ArrayListUnmanaged(i64) = .empty,
    plot_builders: std.ArrayListUnmanaged(PlotBuilder) = .empty,
    fills: std.ArrayListUnmanaged(FillRecord) = .empty,
    drawings: std.ArrayListUnmanaged(*DrawingRecord) = .empty,
    strategy_events: std.ArrayListUnmanaged(StrategyEventRecord) = .empty,
    alerts: std.ArrayListUnmanaged(AlertRecord) = .empty,
    logs: std.ArrayListUnmanaged(LogRecord) = .empty,
    /// Phase 5b: ordered `export` declarations, deduped by `(name, kind)`.
    exports: std.ArrayListUnmanaged(ExportRecord) = .empty,
    /// E8a: `alert()` once-per-bar gating state (PYNE `_alert_fire_bars`).
    alert_fire_keys: std.ArrayListUnmanaged(AlertFireKey) = .empty,
    diagnostics: std.ArrayListUnmanaged(EvalDiagnostic) = .empty,

    /// Allocator for state that must outlive the bar.
    pub fn runAlloc(self: *Context) std.mem.Allocator {
        return self.run_arena.allocator();
    }

    /// Allocator for per-bar scratch (reset at the next bar boundary).
    pub fn barAlloc(self: *Context) std.mem.Allocator {
        return self.bar_arena.allocator();
    }

    /// The run's strategy broker, allocated on first use (headless dispatch)
    /// or eagerly by `evalBarsWithOptions`. One per run.
    pub fn ensureStrategy(self: *Context) EvalError!*strategy_mod.State {
        if (self.strategy_state) |state| return state;
        const state = try self.runAlloc().create(strategy_mod.State);
        state.* = strategy_mod.State.init(self.runAlloc(), self.options.strategy);
        self.strategy_state = state;
        return state;
    }

    /// Host state passed in [`Options.user_data`], or null.
    pub fn userData(self: *Context, comptime T: type) ?*T {
        const ptr = self.options.user_data orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    /// Record a diagnostic owned by the run arena.
    pub fn addDiagnosticFmt(self: *Context, span: ast.Span, comptime fmt: []const u8, args: anytype) EvalError!void {
        const message = try std.fmt.allocPrint(self.runAlloc(), fmt, args);
        try self.diagnostics.append(self.runAlloc(), .{ .message = message, .span = span });
    }

    /// Record one diagnostic per builtin call site. Builtins use this instead
    /// of raising: PYNE aborts on the first runtime error, the engine reports
    /// it once and returns `na`.
    pub fn addCallDiagnostic(self: *Context, call: *const CallSite, comptime fmt: []const u8, args: anytype) EvalError!void {
        try self.diagOnce(call.id, call.span, fmt, args);
    }

    /// Record an `export` declaration once per `(name, kind)`, preserving
    /// declaration order (pyne-rust `record_export`). The declaration runs
    /// again on every bar, so dedupe is required.
    pub fn recordExport(self: *Context, name: []const u8, kind: ExportKind) EvalError!void {
        for (self.exports.items) |entry| {
            if (entry.kind == kind and std.mem.eql(u8, entry.name, name)) return;
        }
        try self.exports.append(self.runAlloc(), .{
            .name = try self.runAlloc().dupe(u8, name),
            .kind = kind,
        });
    }

    /// Uniform double in `[0, 1)` from the run's SplitMix64 stream. The same
    /// construction as Python's `random.random()` (53 bits scaled by 2^-53);
    /// the interpreter and IR share one `Context`, so they draw identically.
    pub fn nextRandomOpen01(self: *Context) f64 {
        self.random_state +%= 0x9E37_79B9_7F4A_7C15;
        var z = self.random_state;
        z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
        z ^= z >> 31;
        return @as(f64, @floatFromInt(z >> 11)) * (1.0 / 9007199254740992.0);
    }

    fn diagOnce(self: *Context, site: usize, span: ast.Span, comptime fmt: []const u8, args: anytype) EvalError!void {
        if (self.diag_sites.contains(site)) return;
        try self.diag_sites.put(self.runAlloc(), site, {});
        try self.addDiagnosticFmt(span, fmt, args);
    }

    /// Append/overwrite this bar's value for a plot call site. Columns are
    /// padded with `na` for bars where the site did not execute. Returns the
    /// plot column index (stable per call site across bars).
    pub fn addPlotValue(self: *Context, site: usize, name: []const u8, value: Value) EvalError!usize {
        return self.addPlotValueMeta(site, name, value, .{});
    }

    /// `addPlotValue` with explicit plot-family metadata (backend phase 3a-2).
    /// The meta is captured once, on the column's first bar.
    pub fn addPlotValueMeta(
        self: *Context,
        site: usize,
        name: []const u8,
        value: Value,
        meta: PlotMeta,
    ) EvalError!usize {
        const bar_idx = self.bar_ordinal;
        for (self.plot_builders.items, 0..) |*builder, index| {
            if (builder.site != site) continue;
            while (builder.values.items.len < bar_idx) try builder.values.append(self.runAlloc(), .na);
            const owned = try value.clone(self.runAlloc());
            if (builder.values.items.len == bar_idx) {
                try builder.values.append(self.runAlloc(), owned);
            } else {
                builder.values.items[bar_idx] = owned;
            }
            return index;
        }
        var builder = PlotBuilder{
            .site = site,
            .name = try self.runAlloc().dupe(u8, name),
            .kind = meta.kind,
            .color = try meta.color.clone(self.runAlloc()),
            .linewidth = meta.linewidth,
            .style = try self.runAlloc().dupe(u8, meta.style),
        };
        var i: usize = 0;
        while (i < bar_idx) : (i += 1) try builder.values.append(self.runAlloc(), .na);
        try builder.values.append(self.runAlloc(), try value.clone(self.runAlloc()));
        try self.plot_builders.append(self.runAlloc(), builder);
        return self.plot_builders.items.len - 1;
    }

    /// Record a `fill(...)`. Strings and values are copied into the run arena.
    pub fn addFill(self: *Context, rec: FillRecord) EvalError!void {
        var r = rec;
        r.plot1 = try self.runAlloc().dupe(u8, rec.plot1);
        r.plot2 = try self.runAlloc().dupe(u8, rec.plot2);
        r.title = try self.runAlloc().dupe(u8, rec.title);
        r.color = try rec.color.clone(self.runAlloc());
        try self.fills.append(self.runAlloc(), r);
    }

    /// Record a drawing placeholder. Strings and values are copied into the
    /// run arena. Kept for the E0 record-only probe; E7a handlers use
    /// [`addDrawingRecord`] so they receive the stable pointer back.
    pub fn addDrawing(self: *Context, rec: DrawingRecord) EvalError!void {
        _ = try self.addDrawingRecord(rec);
    }

    /// Allocate `rec` in the run arena, assign its creation id and bar
    /// bookkeeping, copy every string/tuple payload into the run arena, and
    /// append the stable pointer to the output list. Returns the pointer the
    /// caller wraps in a `Value.line` / `Value.label` / `Value.linefill`.
    pub fn addDrawingRecord(self: *Context, rec: DrawingRecord) EvalError!*DrawingRecord {
        const alloc = self.runAlloc();
        const ptr = try alloc.create(DrawingRecord);
        ptr.* = rec;
        ptr.id = self.drawings.items.len;
        ptr.bar_index = self.bar_index;
        ptr.updated_bar = self.bar_index;
        try self.ownDrawing(ptr);
        try self.drawings.append(alloc, ptr);
        return ptr;
    }

    /// Deep-own a drawing record's `Value` payloads (strings/colors and
    /// tuples) in the run arena. Scalars and arena handles pass through.
    fn ownDrawing(self: *Context, rec: *DrawingRecord) EvalError!void {
        rec.line.x1 = try self.ownValue(rec.line.x1);
        rec.line.y1 = try self.ownValue(rec.line.y1);
        rec.line.x2 = try self.ownValue(rec.line.x2);
        rec.line.y2 = try self.ownValue(rec.line.y2);
        rec.line.xloc = try self.ownValue(rec.line.xloc);
        rec.line.color = try self.ownValue(rec.line.color);
        rec.line.width = try self.ownValue(rec.line.width);
        rec.line.style = try self.ownValue(rec.line.style);
        rec.line.extend = try self.ownValue(rec.line.extend);

        rec.label.x = try self.ownValue(rec.label.x);
        rec.label.y = try self.ownValue(rec.label.y);
        rec.label.text = try self.ownValue(rec.label.text);
        rec.label.xloc = try self.ownValue(rec.label.xloc);
        rec.label.yloc = try self.ownValue(rec.label.yloc);
        rec.label.color = try self.ownValue(rec.label.color);
        rec.label.textcolor = try self.ownValue(rec.label.textcolor);
        rec.label.text_font_family = try self.ownValue(rec.label.text_font_family);
        rec.label.text_halign = try self.ownValue(rec.label.text_halign);
        rec.label.text_valign = try self.ownValue(rec.label.text_valign);
        rec.label.text_size = try self.ownValue(rec.label.text_size);
        rec.label.text_formatting = try self.ownValue(rec.label.text_formatting);
        rec.label.size = try self.ownValue(rec.label.size);
        rec.label.tooltip = try self.ownValue(rec.label.tooltip);
        rec.label.style = try self.ownValue(rec.label.style);
        rec.label.border_color = try self.ownValue(rec.label.border_color);
        rec.label.border_width = try self.ownValue(rec.label.border_width);
        rec.label.border_style = try self.ownValue(rec.label.border_style);

        rec.linefill.color = try self.ownValue(rec.linefill.color);

        rec.box.left = try self.ownValue(rec.box.left);
        rec.box.top = try self.ownValue(rec.box.top);
        rec.box.right = try self.ownValue(rec.box.right);
        rec.box.bottom = try self.ownValue(rec.box.bottom);
        rec.box.xloc = try self.ownValue(rec.box.xloc);
        rec.box.closed = try self.ownValue(rec.box.closed);
        rec.box.bgcolor = try self.ownValue(rec.box.bgcolor);
        rec.box.border_color = try self.ownValue(rec.box.border_color);
        rec.box.border_width = try self.ownValue(rec.box.border_width);
        rec.box.border_style = try self.ownValue(rec.box.border_style);
        rec.box.extend = try self.ownValue(rec.box.extend);
        rec.box.text = try self.ownValue(rec.box.text);
        rec.box.text_color = try self.ownValue(rec.box.text_color);
        rec.box.text_font_family = try self.ownValue(rec.box.text_font_family);
        rec.box.text_halign = try self.ownValue(rec.box.text_halign);
        rec.box.text_valign = try self.ownValue(rec.box.text_valign);
        rec.box.text_size = try self.ownValue(rec.box.text_size);
        rec.box.text_formatting = try self.ownValue(rec.box.text_formatting);
        rec.box.text_wrap = try self.ownValue(rec.box.text_wrap);

        rec.polyline.xloc = try self.ownValue(rec.polyline.xloc);
        rec.polyline.color = try self.ownValue(rec.polyline.color);
        rec.polyline.width = try self.ownValue(rec.polyline.width);
        rec.polyline.style = try self.ownValue(rec.polyline.style);
        rec.polyline.closed = try self.ownValue(rec.polyline.closed);
        rec.polyline.curved = try self.ownValue(rec.polyline.curved);
        if (rec.polyline.fill_color) |fill| rec.polyline.fill_color = try self.ownValue(fill);
        if (rec.polyline.points.items.len > 0) {
            const points = try self.runAlloc().alloc(value_mod.Value, rec.polyline.points.items.len);
            for (rec.polyline.points.items, 0..) |point, i| points[i] = try self.ownValue(point);
            rec.polyline.points = std.ArrayListUnmanaged(Value).fromOwnedSlice(points);
        }

        rec.table.position = try self.ownValue(rec.table.position);
        rec.table.rows = try self.ownValue(rec.table.rows);
        rec.table.columns = try self.ownValue(rec.table.columns);
        rec.table.frame_color = try self.ownValue(rec.table.frame_color);
        rec.table.frame_width = try self.ownValue(rec.table.frame_width);
        rec.table.border_color = try self.ownValue(rec.table.border_color);
        rec.table.border_width = try self.ownValue(rec.table.border_width);
        rec.table.bgcolor = try self.ownValue(rec.table.bgcolor);
        for (rec.table.cells.items) |*cell| {
            cell.text = try self.ownValue(cell.text);
            cell.text_color = try self.ownValue(cell.text_color);
            cell.bgcolor = try self.ownValue(cell.bgcolor);
            cell.border_color = try self.ownValue(cell.border_color);
            cell.border_width = try self.ownValue(cell.border_width);
            cell.width = try self.ownValue(cell.width);
            cell.height = try self.ownValue(cell.height);
            cell.text_halign = try self.ownValue(cell.text_halign);
            cell.text_valign = try self.ownValue(cell.text_valign);
            cell.text_size = try self.ownValue(cell.text_size);
            cell.text_font_family = try self.ownValue(cell.text_font_family);
            cell.text_formatting = try self.ownValue(cell.text_formatting);
            cell.tooltip = try self.ownValue(cell.tooltip);
        }
    }

    /// Deep-own a value in the run arena: strings/colors are duplicated,
    /// tuples are rebuilt element-wise, every other variant (including the
    /// drawing/array/map/matrix handles) passes through. Used by drawing
    /// setters so a per-bar string never outlives its arena.
    pub fn ownValue(self: *Context, v: Value) EvalError!Value {
        const alloc = self.runAlloc();
        return switch (v) {
            .string => |s| .{ .string = try alloc.dupe(u8, s) },
            .color => |s| .{ .color = try alloc.dupe(u8, s) },
            .tuple => |items| blk: {
                const copy = try alloc.alloc(Value, items.len);
                for (items, 0..) |item, i| copy[i] = try self.ownValue(item);
                break :blk .{ .tuple = copy };
            },
            else => v,
        };
    }

    /// Record a strategy event. Strings and values are copied.
    pub fn addStrategyEvent(self: *Context, rec: StrategyEventRecord) EvalError!void {
        var r = rec;
        r.direction = try self.runAlloc().dupe(u8, rec.direction);
        r.id = try self.runAlloc().dupe(u8, rec.id);
        r.qty = try rec.qty.clone(self.runAlloc());
        r.price = try rec.price.clone(self.runAlloc());
        try self.strategy_events.append(self.runAlloc(), r);
    }

    /// Record an alert. The engine never delivers it.
    pub fn addAlert(self: *Context, rec: AlertRecord) EvalError!void {
        var r = rec;
        r.title = try self.runAlloc().dupe(u8, rec.title);
        r.message = try self.runAlloc().dupe(u8, rec.message);
        r.freq = try self.runAlloc().dupe(u8, rec.freq);
        try self.alerts.append(self.runAlloc(), r);
    }

    /// PYNE `_should_fire_alert`: `all` always fires; the other frequencies
    /// dedupe by `(kind, title, message, freq)` on the current bar. The
    /// engine has no `barstate`, so `once_per_bar_close` dedupes exactly like
    /// `once_per_bar` (PYNE's no-barstate default treats every bar as
    /// confirmed). Shared by `alert()` (`title = ""`) and `alertcondition()`.
    pub fn shouldFireAlert(self: *Context, kind: AlertKind, title: []const u8, message: []const u8, freq: []const u8) EvalError!bool {
        if (std.mem.eql(u8, freq, "all")) return true;
        const bar = self.bar_index;
        for (self.alert_fire_keys.items) |*key| {
            if (key.kind != kind) continue;
            if (!std.mem.eql(u8, key.title, title)) continue;
            if (!std.mem.eql(u8, key.message, message)) continue;
            if (!std.mem.eql(u8, key.freq, freq)) continue;
            if (key.last_bar == bar) return false;
            key.last_bar = bar;
            return true;
        }
        try self.alert_fire_keys.append(self.runAlloc(), .{
            .kind = kind,
            .title = try self.runAlloc().dupe(u8, title),
            .message = try self.runAlloc().dupe(u8, message),
            .freq = try self.runAlloc().dupe(u8, freq),
            .last_bar = bar,
        });
        return true;
    }

    /// Record a log line. The engine never writes it.
    pub fn addLog(self: *Context, rec: LogRecord) EvalError!void {
        var r = rec;
        r.message = try self.runAlloc().dupe(u8, rec.message);
        try self.logs.append(self.runAlloc(), r);
    }

    // -- bar loop ----------------------------------------------------------

    fn initHostSeries(self: *Context) EvalError!void {
        self.host_series.open = try self.newSeries();
        self.host_series.high = try self.newSeries();
        self.host_series.low = try self.newSeries();
        self.host_series.close = try self.newSeries();
        self.host_series.volume = try self.newSeries();
        self.host_series.time = try self.newSeries();
        self.host_series.bar_index = try self.newSeries();
    }

    fn newSeries(self: *Context) EvalError!*Series {
        const s = try self.runAlloc().create(Series);
        s.* = Series.init(self.options.default_history_length);
        return s;
    }

    fn run(self: *Context, script: *const ast.Script, bars: []const Bar) EvalError!void {
        try self.collectHistoryNames(script);
        self.all_bars = bars;
        // E2: one run clock and one final-bar snapshot, then the fourteen
        // bare time series (append-only order from `time_intrinsics.names`).
        self.run_now = self.options.timenow orelse time_intrinsics.nowSeconds();
        if (bars.len != 0) {
            const last = bars[bars.len - 1];
            self.last_bar_index = last.bar_index;
            self.last_bar_time = last.time;
        }
        for (time_intrinsics.names, 0..) |_, i| {
            self.time_series[i] = try self.newSeries();
        }
        // E5a: one strategy broker for the run. A script with no strategy
        // calls leaves it empty; the hooks below are no-ops then.
        const strategy = try self.ensureStrategy();
        for (bars, 0..) |bar, i| {
            // Cooperative fuel check (per bar iteration; see Options.fuel).
            if (self.fuel <= 0) return error.BudgetExhausted;
            self.fuel -= 1;
            // PYNE `time_close`: next bar open; the last bar open plus one day.
            const bar_close = if (i + 1 < bars.len) bars[i + 1].time else bar.time + 86_400;
            try self.beginBar(bar, bar_close);
            // Bar-start broker: MAE/MFE envelope, then pending fills at the
            // open, then the envelope again for legs opened by those fills.
            try strategy.onBarStart(self);
            const result = try self.evalStmtList(script.body);
            if (result.flow != .normal) {
                try self.addDiagnosticFmt(script.span, "break/continue outside of a loop", .{});
            }
            try strategy.onBarEnd(self);
            const owned = try result.value.clone(self.runAlloc());
            try self.values.append(self.runAlloc(), owned);
            try self.bar_times.append(self.runAlloc(), bar.time);
        }
    }

    fn beginBar(self: *Context, bar: Bar, bar_close: i64) EvalError!void {
        _ = self.bar_arena.reset(.retain_capacity);
        self.pending_flow = .normal;
        self.bar = bar;
        self.bar_index = bar.bar_index;
        self.bar_ordinal = self.values.items.len;
        try self.updateHostSeries(bar, bar_close);
        try self.persist.beginBar(self.runAlloc(), bar.bar_index, self.options.is_realtime);
        // Sync bindings with the persisted value. On a historical bar the
        // carry above already pushed this bar's sample, so same-bar writes
        // must overwrite it; on a realtime tick there is no carry, so a
        // `varip` initializer appends.
        var it = self.persist.map.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (self.vars.getPtr(entry.name)) |binding| {
                binding.value = entry.value;
                binding.series = entry.series;
                if (!self.options.is_realtime) binding.written_bar = bar.bar_index;
            }
        }
    }

    fn updateHostSeries(self: *Context, bar: Bar, bar_close: i64) EvalError!void {
        const alloc = self.runAlloc();
        try self.host_series.open.?.append(alloc, .{ .float = bar.open });
        try self.host_series.high.?.append(alloc, .{ .float = bar.high });
        try self.host_series.low.?.append(alloc, .{ .float = bar.low });
        try self.host_series.close.?.append(alloc, .{ .float = bar.close });
        try self.host_series.volume.?.append(alloc, .{ .float = bar.volume });
        try self.host_series.time.?.append(alloc, .{ .int = bar.time });
        try self.host_series.bar_index.?.append(alloc, .{ .int = bar.bar_index });

        // E2: seed every bare time intrinsic as a per-bar series so both
        // `year` and `year[1]` read the same values. `time_intrinsics.values`
        // returns them in `names` order.
        const time_values = time_intrinsics.values(
            bar.time,
            bar_close,
            self.last_bar_index,
            self.last_bar_time,
            self.run_now,
        );
        for (time_intrinsics.names, 0..) |_, i| {
            try self.time_series[i].?.append(alloc, .{ .int = time_values[i] });
        }

        try self.setHostBinding("open", .{ .float = bar.open }, self.host_series.open.?);
        try self.setHostBinding("high", .{ .float = bar.high }, self.host_series.high.?);
        try self.setHostBinding("low", .{ .float = bar.low }, self.host_series.low.?);
        try self.setHostBinding("close", .{ .float = bar.close }, self.host_series.close.?);
        try self.setHostBinding("volume", .{ .float = bar.volume }, self.host_series.volume.?);
        try self.setHostBinding("time", .{ .int = bar.time }, self.host_series.time.?);
        try self.setHostBinding("bar_index", .{ .int = bar.bar_index }, self.host_series.bar_index.?);
    }

    fn setHostBinding(self: *Context, name: []const u8, value: Value, s: *Series) EvalError!void {
        const binding = try self.getOrPutBinding(name);
        binding.value = value;
        binding.series = s;
        binding.written_bar = self.bar_index;
    }

    fn finish(self: *Context) EvalError!EvalOutput {
        const bar_count = self.bar_times.items.len;
        for (self.plot_builders.items) |*builder| {
            while (builder.values.items.len < bar_count) try builder.values.append(self.runAlloc(), .na);
        }
        const plot_records = try self.runAlloc().alloc(PlotRecord, self.plot_builders.items.len);
        for (self.plot_builders.items, 0..) |builder, i| {
            plot_records[i] = .{
                .site = builder.site,
                .name = builder.name,
                .values = builder.values.items,
                .kind = builder.kind,
                .color = builder.color,
                .linewidth = builder.linewidth,
                .style = builder.style,
            };
        }
        return .{
            .values = self.values.items,
            .bar_times = self.bar_times.items,
            .bar_count = bar_count,
            .plots = plot_records,
            .fills = self.fills.items,
            .drawings = self.drawings.items,
            .strategy_events = self.strategy_events.items,
            .alerts = self.alerts.items,
            .logs = self.logs.items,
            .diagnostics = self.diagnostics.items,
            .exports = self.exports.items,
            .strategy = self.strategy_state,
        };
    }

    // -- bindings ----------------------------------------------------------

    fn getOrPutBinding(self: *Context, name: []const u8) EvalError!*Binding {
        const gop = try self.vars.getOrPut(self.runAlloc(), name);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    /// Plain assignment / `:=`: store the current value, and keep the
    /// history series (when the name is subscripted) in sync.
    fn bindPlain(self: *Context, name: []const u8, value: Value) EvalError!Value {
        const owned = try value.clone(self.runAlloc());
        const binding = try self.getOrPutBinding(name);
        binding.value = owned;
        if (binding.series) |s| {
            if (binding.written_bar == self.bar_index) {
                try s.setCurrent(self.runAlloc(), owned);
            } else {
                try s.append(self.runAlloc(), owned);
            }
            binding.written_bar = self.bar_index;
        } else if (self.history_names.contains(name)) {
            const s = try self.newSeries();
            binding.series = s;
            try s.append(self.runAlloc(), owned);
            binding.written_bar = self.bar_index;
        }
        if (binding.persist_site) |site| {
            if (self.persist.get(site)) |entry| {
                entry.value = try owned.clone(self.runAlloc());
                entry.series = binding.series;
                entry.last_written_bar = self.bar_index;
            }
        }
        return owned;
    }

    /// `var`/`varip` initializer: persist the value and (when subscripted)
    /// append/overwrite the declaration's history series.
    fn bindVar(
        self: *Context,
        name: []const u8,
        value: Value,
        site: usize,
        mode: series_mod.PersistMode,
    ) EvalError!void {
        const owned = try value.clone(self.runAlloc());
        const binding = try self.getOrPutBinding(name);
        binding.value = owned;
        binding.persist_site = site;
        if (binding.series) |s| {
            if (binding.written_bar == self.bar_index) {
                try s.setCurrent(self.runAlloc(), owned);
            } else {
                try s.append(self.runAlloc(), owned);
            }
        } else if (self.history_names.contains(name)) {
            const s = try self.newSeries();
            binding.series = s;
            try s.append(self.runAlloc(), owned);
        }
        binding.written_bar = self.bar_index;
        try self.persist.put(self.runAlloc(), site, .{
            .name = name,
            .value = owned,
            .series = binding.series,
            .mode = mode,
            .last_written_bar = self.bar_index,
        });
    }

    // -- statements --------------------------------------------------------

    fn evalStmtList(self: *Context, body: []const ast.Stmt) EvalError!StmtResult {
        var last: Value = .na;
        for (body) |*stmt| {
            var result = try self.evalStmt(stmt);
            // `if`/`switch`/`once` are expression nodes, so a `break` or
            // `continue` in their body is recorded on the context instead of
            // the returned value. The enclosing statement list is where that
            // flow becomes a statement result again.
            if (result.flow == .normal and self.pending_flow != .normal) {
                result.flow = self.pending_flow;
                self.pending_flow = .normal;
            }
            last = result.value;
            if (result.flow != .normal) return .{ .value = last, .flow = result.flow };
        }
        return .{ .value = last };
    }

    fn evalStmt(self: *Context, stmt: *const ast.Stmt) EvalError!StmtResult {
        switch (stmt.*) {
            .Expr => |e| return .{ .value = try self.evalExpr(e.value) },
            .Assign => |a| return .{ .value = try self.evalAssign(a, @intFromPtr(stmt)) },
            .ReAssign => |r| return .{ .value = try self.evalReAssign(r) },
            .AugAssign => |a| return .{ .value = try self.evalAugAssign(a) },
            .Break => return .{ .flow = .break_ },
            .Continue => return .{ .flow = .continue_ },
            .FunctionDef => |f| {
                try self.diagOnce(@intFromPtr(stmt), f.span, "user-defined functions are not implemented in E0", .{});
                return .{};
            },
            .TypeDef => |t| {
                return .{ .value = try self.evalTypeDef(stmt, t) };
            },
            .EnumDef => |e| {
                return .{ .value = try self.evalEnumDef(stmt, e) };
            },
            .Import => |i| {
                try self.diagOnce(@intFromPtr(stmt), i.span, "imports are not implemented in E0", .{});
                return .{};
            },
        }
    }

    /// PYNE `visit_EnumDef`: bind the enum name to an ordered member map.
    /// A member without an explicit value is the symbolic string
    /// `"Name.member"`; otherwise the member expression is evaluated at
    /// declaration time. PYNE hosts lock definitions after the first bar
    /// (`_pine_defs_locked`), so a repeated declaration reuses the first
    /// bar's binding instead of re-evaluating.
    fn evalEnumDef(self: *Context, stmt: *const ast.Stmt, node: ast.EnumDef) EvalError!Value {
        const site = @intFromPtr(stmt);
        if (node.@"export" == 1) try self.recordExport(node.name, .type);
        if (self.enum_sites.contains(site)) {
            return if (self.vars.get(node.name)) |binding| binding.value else .na;
        }

        const MemberSpec = struct { name: []const u8, value: ?*ast.Expr };
        var members: std.ArrayListUnmanaged(value_mod.EnumMember) = .empty;
        for (node.body) |*member_stmt| {
            const spec: MemberSpec = switch (member_stmt.*) {
                .Assign => |a| blk: {
                    const n = switch (a.target.*) {
                        .Name => |n| n,
                        else => {
                            try self.diagOnce(site, a.span, "enum member must be a simple name", .{});
                            continue;
                        },
                    };
                    break :blk .{ .name = n.id, .value = a.value };
                },
                .Expr => |e| blk: {
                    const n = switch (e.value.*) {
                        .Name => |n| n,
                        else => {
                            try self.diagOnce(site, e.span, "enum body allows only member declarations", .{});
                            continue;
                        },
                    };
                    break :blk .{ .name = n.id, .value = null };
                },
                else => {
                    try self.diagOnce(site, member_stmt.span(), "enum body allows only member declarations", .{});
                    continue;
                },
            };

            const member_value: Value = if (spec.value) |expr|
                try self.ownValue(try self.evalExpr(expr))
            else
                .{ .string = try std.fmt.allocPrint(self.runAlloc(), "{s}.{s}", .{ node.name, spec.name }) };

            // Python dict assignment: a duplicate member name updates the
            // first slot and keeps its declaration position.
            var updated = false;
            for (members.items) |*existing| {
                if (std.mem.eql(u8, existing.name, spec.name)) {
                    existing.value = member_value;
                    updated = true;
                    break;
                }
            }
            if (!updated) {
                try members.append(self.runAlloc(), .{
                    .name = try self.runAlloc().dupe(u8, spec.name),
                    .value = member_value,
                });
            }
        }

        const object = try self.runAlloc().create(value_mod.EnumObject);
        object.* = .{
            .name = try self.runAlloc().dupe(u8, node.name),
            .members = try members.toOwnedSlice(self.runAlloc()),
        };
        const value = Value{ .enum_value = object };
        _ = try self.bindPlain(node.name, value);
        try self.enum_sites.put(self.runAlloc(), site, {});
        return value;
    }

    /// Phase 5b — PYNE `visit_TypeDef` / pyne-rust `Stmt::TypeDef`.
    ///
    /// A type body is field declarations only (`float x`, `float y = 1.5`).
    /// The declaration binds a [`value_mod.TypeObject`] under the type name
    /// and returns it, so the last statement of a script can be the type
    /// itself (`str(T)` → `<type T>`). Field defaults are validated here
    /// (literal or builtin variable) but evaluated at construction time.
    ///
    /// The engine's diagnostics-not-exceptions rule applies: an invalid body
    /// records one diagnostic at the declaration site and skips the invalid
    /// field; the valid fields still bind. pyne-rust aborts the run instead.
    fn evalTypeDef(self: *Context, stmt: *const ast.Stmt, node: ast.TypeDef) EvalError!Value {
        const site = @intFromPtr(stmt);
        if (node.@"export" == 1) try self.recordExport(node.name, .type);

        var fields: std.ArrayListUnmanaged(value_mod.TypeField) = .empty;
        for (node.body) |*body_stmt| {
            switch (body_stmt.*) {
                .Assign => |a| {
                    const field_name = switch (a.target.*) {
                        .Name => |n| n.id,
                        else => {
                            try self.diagOnce(site, a.span, "type field must be a simple name", .{});
                            continue;
                        },
                    };
                    if (a.value) |default| {
                        if (!isSimpleFieldDefault(default)) {
                            try self.diagOnce(site, a.span, "field `{s}` default must be a literal value or a built-in variable", .{field_name});
                            continue;
                        }
                    }
                    try fields.append(self.runAlloc(), .{
                        .name = try self.runAlloc().dupe(u8, field_name),
                        .default = a.value,
                    });
                },
                else => {
                    try self.diagOnce(site, body_stmt.span(), "only field declarations are allowed in a type body", .{});
                },
            }
        }

        const object = try self.runAlloc().create(value_mod.TypeObject);
        object.* = .{
            .name = try self.runAlloc().dupe(u8, node.name),
            .fields = try fields.toOwnedSlice(self.runAlloc()),
        };
        const value = Value{ .type_object = object };
        _ = try self.bindPlain(node.name, value);
        return value;
    }

    fn evalAssign(self: *Context, node: ast.Assign, site: usize) EvalError!Value {
        if (node.mode) |mode| {
            switch (mode) {
                .Var, .VarIp => {
                    const persist_mode: series_mod.PersistMode =
                        if (mode == .VarIp) .varip else .var_decl;
                    const target = switch (node.target.*) {
                        .Name => |n| n,
                        else => {
                            try self.diagOnce(site, node.span, "var/varip target must be a name in E0", .{});
                            return .na;
                        },
                    };
                    if (self.persist.needsInit(site, persist_mode, self.options.is_realtime)) {
                        const value = if (node.value) |rhs| try self.evalExpr(rhs) else Value.na;
                        try self.bindVar(target.id, value, site, persist_mode);
                    }
                    self.persist.markWritten(site, self.bar_index);
                    return .na;
                },
            }
        }

        const value = if (node.value) |rhs| try self.evalExpr(rhs) else Value.na;
        switch (node.target.*) {
            .Name => |n| {
                if (node.@"export" == 1) try self.recordExport(n.id, .variable);
                return try self.bindPlain(n.id, value);
            },
            .Tuple => |t| {
                const items: []const Value = switch (value) {
                    .tuple => |items| items,
                    .array => |arr| arr.itemsSlice(),
                    else => {
                        try self.diagOnce(site, node.span, "tuple assignment requires a tuple or array value", .{});
                        return value;
                    },
                };
                for (t.elts, 0..) |*elt, i| {
                    const name = switch (elt.*) {
                        .Name => |n| n.id,
                        else => {
                            try self.diagOnce(site, node.span, "tuple assignment target must be a name", .{});
                            continue;
                        },
                    };
                    const item = if (i < items.len) items[i] else Value.na;
                    _ = try self.bindPlain(name, item);
                }
                return value;
            },
            .Attribute => |a| return try self.assignAttribute(&a, value, site),
            else => {
                try self.diagOnce(site, node.span, "unsupported assignment target in E0", .{});
                return .na;
            },
        }
    }

    fn evalReAssign(self: *Context, node: ast.ReAssign) EvalError!Value {
        const value = try self.evalExpr(node.value);
        switch (node.target.*) {
            .Name => |n| return try self.bindPlain(n.id, value),
            .Attribute => |a| return try self.assignAttribute(&a, value, @intFromPtr(node.target)),
            else => {
                try self.diagOnce(@intFromPtr(node.target), node.span, "unsupported reassignment target in E0", .{});
                return .na;
            },
        }
    }

    fn evalAugAssign(self: *Context, node: ast.AugAssign) EvalError!Value {
        if (node.target.* == .Attribute) {
            const attr = node.target.Attribute;
            const receiver = try self.evalExpr(attr.value);
            const current = switch (receiver) {
                .udt_instance => |object| object.field(attr.attr) orelse {
                    try self.diagOnce(@intFromPtr(node.target), node.span, "no field `{s}` on type `{s}`", .{ attr.attr, object.type_name });
                    return .na;
                },
                else => {
                    try self.diagOnce(@intFromPtr(node.target), node.span, "cannot assign member on {s} (only UDT instances support field assignment)", .{receiver.typeName()});
                    return .na;
                },
            };
            const rhs = try self.evalExpr(node.value);
            const result = value_mod.binaryOpAlloc(self.runAlloc(), node.op, current, rhs) catch |err| switch (err) {
                error.Overflow => {
                    try self.addDiagnosticFmt(node.span, "integer overflow in `{s}`", .{binOpName(node.op)});
                    return .na;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            return try self.assignAttribute(&attr, result, @intFromPtr(node.target));
        }

        const target = switch (node.target.*) {
            .Name => |n| n,
            else => {
                try self.diagOnce(@intFromPtr(node.target), node.span, "unsupported augmented-assignment target in E0", .{});
                return .na;
            },
        };
        const current = if (self.vars.get(target.id)) |binding| binding.value else Value.na;
        const rhs = try self.evalExpr(node.value);
        const result = value_mod.binaryOpAlloc(self.runAlloc(), node.op, current, rhs) catch |err| switch (err) {
            error.Overflow => {
                try self.addDiagnosticFmt(node.span, "integer overflow in `{s}`", .{binOpName(node.op)});
                return .na;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        return try self.bindPlain(target.id, result);
    }

    /// Store into a UDT instance field (no autovivification). The receiver is
    /// evaluated here; the right-hand value has already been evaluated by the
    /// caller. Returns the written value, like the name paths.
    fn assignAttribute(self: *Context, attr: *const ast.Attribute, value: Value, site: usize) EvalError!Value {
        const receiver = try self.evalExpr(attr.value);
        switch (receiver) {
            .udt_instance => |object| {
                if (object.setField(attr.attr, try value.clone(self.runAlloc()))) return value;
                try self.diagOnce(site, attr.span, "no field `{s}` on type `{s}`", .{ attr.attr, object.type_name });
                return .na;
            },
            else => {
                try self.diagOnce(site, attr.span, "cannot assign member on {s} (only UDT instances support field assignment)", .{receiver.typeName()});
                return .na;
            },
        }
    }

    // -- expressions -------------------------------------------------------

    fn evalExpr(self: *Context, expr: *const ast.Expr) EvalError!Value {
        return switch (expr.*) {
            .Constant => |c| switch (c.value) {
                .Int => |i| .{ .int = i },
                .Float => |f| .{ .float = f },
                .Bool => |b| .{ .bool = b },
                .Str => |s| if (c.kind != null and std.mem.eql(u8, c.kind.?, "#"))
                    .{ .color = s }
                else
                    .{ .string = s },
            },
            .Name => |n| try self.evalName(expr, n),
            .Attribute => |a| try self.evalAttribute(expr, a),
            .BinOp => |b| blk: {
                const lhs = try self.evalExpr(b.left);
                const rhs = try self.evalExpr(b.right);
                break :blk value_mod.binaryOpAlloc(self.runAlloc(), b.op, lhs, rhs) catch |err| switch (err) {
                    error.Overflow => {
                        try self.addDiagnosticFmt(b.span, "integer overflow in `{s}`", .{binOpName(b.op)});
                        break :blk Value.na;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                };
            },
            .UnaryOp => |u| value_mod.unaryOp(u.op, try self.evalExpr(u.operand)),
            .BoolOp => |b| blk: {
                // PYNE evaluates every operand (v5 continuity); the result is
                // still boolean and `na` is false.
                var result = b.op == .And;
                for (b.values) |*v| {
                    const truth = (try self.evalExpr(v)).truthy();
                    if (b.op == .And) {
                        if (!truth) result = false;
                    } else {
                        if (truth) result = true;
                    }
                }
                break :blk .{ .bool = result };
            },
            .Conditional => |c| blk: {
                if ((try self.evalExpr(c.@"test")).truthy()) {
                    break :blk try self.evalExpr(c.body);
                }
                break :blk try self.evalExpr(c.@"orelse");
            },
            .Compare => |c| blk: {
                var left = try self.evalExpr(c.left);
                var i: usize = 0;
                while (i < c.ops.len) : (i += 1) {
                    const right = try self.evalExpr(&c.comparators[i]);
                    const matched = value_mod.compare(c.ops[i], left, right) orelse false;
                    if (!matched) break :blk .{ .bool = false };
                    left = right;
                }
                break :blk .{ .bool = true };
            },
            .Call => |c| try self.evalCall(expr, &c),
            .Subscript => |s| try self.evalSubscript(expr, &s),
            // Pine has one collection literal: `[a, b]` is an **array**
            // (PYNE `LiteralEvaluator.visit_Tuple` returns a Python list;
            // pyne-rust maps `Expr::Tuple` to `Value::Array`). `.tuple` is
            // reserved for multi-value builtin returns, which are not
            // addressable literals.
            .Tuple => |t| blk: {
                const items = try self.barAlloc().alloc(Value, t.elts.len);
                for (t.elts, 0..) |*elt, i| items[i] = try self.evalExpr(elt);
                break :blk .{ .array = try value_mod.Array.fromSlice(self.runAlloc(), items) };
            },
            .If => |i| blk: {
                const result = if ((try self.evalExpr(i.@"test")).truthy())
                    try self.evalStmtList(i.body)
                else
                    try self.evalStmtList(i.@"orelse");
                if (result.flow != .normal) self.pending_flow = result.flow;
                break :blk result.value;
            },
            .While => |w| try self.evalWhile(w),
            .ForTo => |f| try self.evalForTo(f),
            .ForIn => |f| try self.evalForIn(f),
            .Switch => |s| try self.evalSwitch(s),
            .Once => |o| try self.evalOnce(expr, o),
            .Qualify => |q| self.evalExpr(q.value),
            .Specialize => |s| self.evalExpr(s.value),
        };
    }

    fn evalName(self: *Context, expr: *const ast.Expr, node: ast.Name) EvalError!Value {
        if (self.vars.get(node.id)) |binding| return binding.value;
        // E2: the fourteen bare time intrinsics are seeded series, not vars.
        if (time_intrinsics.indexOf(node.id)) |i| return self.timeNameValue(i);
        // `na` is a language literal, not a registry builtin.
        if (std.mem.eql(u8, node.id, "na")) return .na;
        try self.diagOnce(@intFromPtr(expr), node.span, "undefined name `{s}`", .{node.id});
        return .na;
    }

    /// Current sample of a seeded time series. A null or empty series means a
    /// headless or zero-bar run: the bare name is `Int(0)` (PYNE's host
    /// placeholder), never `na` and never a diagnostic.
    fn timeNameValue(self: *Context, index: usize) Value {
        const s = self.time_series[index] orelse return .{ .int = 0 };
        if (s.len == 0) return .{ .int = 0 };
        return s.current();
    }

    /// Series backing a bare name: a local/host binding first (Pine shadowing),
    /// then one of the seeded time intrinsics.
    fn seriesForName(self: *Context, name: []const u8) ?*Series {
        if (self.vars.get(name)) |binding| return binding.series;
        if (time_intrinsics.indexOf(name)) |i| return self.time_series[i];
        return null;
    }

    fn evalAttribute(self: *Context, expr: *const ast.Expr, node: ast.Attribute) EvalError!Value {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        try self.appendQualified(&buf, expr);
        const qualified = buf.items;
        if (self.vars.get(qualified)) |binding| return binding.value;
        // PYNE keeps constants in the evaluator context; `math.pi` resolves as
        // a qualified value before the base (`math`) is evaluated.
        if (constants.lookup(qualified)) |value| return value;
        // PYNE `visit_Attribute`: a registered zero-argument builtin resolves
        // as a value (`strategy.position_size`, `strategy.long`, …).
        if (self.registry.get(qualified)) |builtin| {
            const call = CallSite{
                .id = @intFromPtr(expr),
                .name = qualified,
                .span = node.span,
            };
            return builtin.func(self, &call);
        }
        // PYNE `visit_Attribute`: `Enum.member` is a dict lookup on the base
        // value, and a UDT instance resolves a field. Only a bound name is
        // resolved here so an unknown attribute path keeps the single E0
        // diagnostic below (no spurious "undefined name" from evaluating the
        // base).
        if (node.value.* == .Name) {
            if (self.vars.get(node.value.Name.id)) |binding| {
                switch (binding.value) {
                    .enum_value => |enum_object| {
                        if (enum_object.lookup(node.attr)) |member| return member;
                        try self.diagOnce(@intFromPtr(expr), node.span, "enum member `{s}` not found in enum `{s}`", .{ node.attr, enum_object.name });
                        return .na;
                    },
                    .type_object => |td| {
                        // `Type.new` resolves to the type itself; calling it
                        // constructs. Any other member is an error.
                        if (std.mem.eql(u8, node.attr, "new")) return binding.value;
                        try self.diagOnce(@intFromPtr(expr), node.span, "unknown member `{s}` on type `{s}` (only `.new` is supported)", .{ node.attr, td.name });
                        return .na;
                    },
                    .udt_instance => |object| {
                        if (object.field(node.attr)) |field_value| return field_value;
                        try self.diagOnce(@intFromPtr(expr), node.span, "no field or method `{s}` on type `{s}`", .{ node.attr, object.type_name });
                        return .na;
                    },
                    else => {},
                }
            }
        }
        // A UDT instance produced by a call (`P.new(1).x`) has no bound name
        // to inspect, so evaluate the call and resolve the field on it.
        if (node.value.* == .Call) {
            const base = try self.evalExpr(node.value);
            if (base == .udt_instance) {
                const object = base.udt_instance;
                if (object.field(node.attr)) |field_value| return field_value;
                try self.diagOnce(@intFromPtr(expr), node.span, "no field or method `{s}` on type `{s}`", .{ node.attr, object.type_name });
                return .na;
            }
        }
        try self.diagOnce(@intFromPtr(expr), node.span, "attribute `{s}` is not a value in E0", .{qualified});
        return .na;
    }

    fn evalCall(self: *Context, expr: *const ast.Expr, node: *const ast.Call) EvalError!Value {
        // Phase 5b: `Point(...)` and `Point.new(...)` construct a UDT
        // instance. This check runs before name resolution because the type
        // is a runtime binding, not a registry entry.
        if (try self.typeCallee(node.func)) |type_object| {
            return try self.constructUdt(expr, node, type_object);
        }

        const name = (try self.calleeName(node.func)) orelse {
            try self.diagOnce(@intFromPtr(expr), node.span, "unsupported call target in E0", .{});
            return .na;
        };

        var positional: std.ArrayListUnmanaged(Value) = .empty;
        var positional_series: std.ArrayListUnmanaged(?*Series) = .empty;
        var positional_bare_series: std.ArrayListUnmanaged(bool) = .empty;
        var named: std.ArrayListUnmanaged(NamedArg) = .empty;
        for (node.args) |arg| {
            const value = try self.evalExpr(arg.value);
            if (arg.name) |arg_name| {
                // E2: keyword arguments carry their series too, so
                // `offset(source=close)` sees the same window as
                // `offset(close)`. Same rule as `positional_series`.
                try named.append(self.barAlloc(), .{
                    .name = arg_name,
                    .value = value,
                    .series = self.argSeries(arg.value),
                });
            } else {
                try positional.append(self.barAlloc(), value);
                try positional_series.append(self.barAlloc(), self.argSeries(arg.value));
                try positional_bare_series.append(self.barAlloc(), self.isBareSeriesName(arg.value));
            }
        }

        const call = CallSite{
            .id = @intFromPtr(expr),
            .name = name,
            .positional = positional.items,
            .positional_series = positional_series.items,
            .positional_bare_series = positional_bare_series.items,
            .named = named.items,
            .span = node.span,
        };

        if (self.options.trace) |sink| {
            try sink.record(sink.ptr, .{
                .site = call.id,
                .name = call.name,
                .argc = node.args.len,
                .span = call.span,
            });
        }
        return dispatch(self, &call);
    }

    /// Resolve a call target that names a user type: `Point` (the binding
    /// holds a type object) or `Point.new` (the `.new` member of one).
    /// Returns null for every other shape, leaving builtin dispatch untouched.
    fn typeCallee(self: *Context, func: *const ast.Expr) EvalError!?*const value_mod.TypeObject {
        switch (func.*) {
            .Name => |n| {
                if (self.vars.get(n.id)) |binding| {
                    if (binding.value == .type_object) return binding.value.type_object;
                }
                return null;
            },
            .Attribute => |a| {
                if (!std.mem.eql(u8, a.attr, "new")) return null;
                if (a.value.* != .Name) return null;
                if (self.vars.get(a.value.Name.id)) |binding| {
                    if (binding.value == .type_object) return binding.value.type_object;
                }
                return null;
            },
            else => return null,
        }
    }

    /// Construct a UDT instance in field-declaration order. Positional
    /// arguments fill fields left to right; keyword arguments bind by name;
    /// a missing field takes its declaration default, or `na` when it has
    /// none. Argument expressions evaluate left to right, once.
    ///
    /// Runtime failures follow the engine's diagnostics-not-exceptions rule
    /// (pyne-rust aborts): too many positional arguments, duplicate/unknown
    /// keywords and bad receivers record a diagnostic and return `na`.
    fn constructUdt(
        self: *Context,
        expr: *const ast.Expr,
        node: *const ast.Call,
        type_object: *const value_mod.TypeObject,
    ) EvalError!Value {
        var positional: std.ArrayListUnmanaged(Value) = .empty;
        var named: std.ArrayListUnmanaged(NamedArg) = .empty;
        for (node.args) |arg| {
            const value = try self.evalExpr(arg.value);
            if (arg.name) |arg_name| {
                try named.append(self.barAlloc(), .{ .name = arg_name, .value = value });
            } else {
                try positional.append(self.barAlloc(), value);
            }
        }

        if (positional.items.len > type_object.fields.len) {
            try self.addDiagnosticFmt(node.span, "`{s}` takes at most {d} field argument(s), got {d}", .{
                type_object.name,
                type_object.fields.len,
                positional.items.len,
            });
            return .na;
        }

        const provided = try self.barAlloc().alloc(?Value, type_object.fields.len);
        @memset(provided, null);
        for (positional.items, 0..) |value, i| provided[i] = value;

        for (named.items) |arg| {
            const index = type_object.fieldIndex(arg.name) orelse {
                try self.addDiagnosticFmt(node.span, "unknown argument `{s}` for type `{s}`", .{ arg.name, type_object.name });
                return .na;
            };
            if (provided[index] != null) {
                try self.addDiagnosticFmt(node.span, "duplicate argument `{s}` for type `{s}`", .{ arg.name, type_object.name });
                return .na;
            }
            provided[index] = arg.value;
        }

        const fields = try self.runAlloc().alloc(value_mod.UdtField, type_object.fields.len);
        for (type_object.fields, 0..) |field, i| {
            const value = if (provided[i]) |v|
                v
            else if (field.default) |default|
                try self.evalExpr(default)
            else
                Value.na;
            fields[i] = .{
                .name = field.name,
                .value = try value.clone(self.runAlloc()),
            };
        }

        const instance = try self.runAlloc().create(value_mod.UdtInstance);
        instance.* = .{ .type_name = type_object.name, .fields = fields };
        _ = expr;
        return .{ .udt_instance = instance };
    }

    /// Series backing a written argument, when the expression is a
    /// series-backed name (host OHLCV, a subscripted local, a call result with
    /// history). Scalar expressions return `null`. Builtins that need a window
    /// (`math.sum(source, length)`) read the series instead of re-evaluating
    /// the AST; the interpreter and IR share this path.
    fn argSeries(self: *Context, expr: *const ast.Expr) ?*Series {
        switch (expr.*) {
            .Name => |n| return self.seriesForName(n.id),
            .Call => return self.series_store.get(@intFromPtr(expr)),
            .Subscript => |s| {
                switch (s.value.*) {
                    .Name => |n| return self.seriesForName(n.id),
                    .Call => return self.series_store.get(@intFromPtr(s.value)),
                    else => {},
                }
                return null;
            },
            .Specialize => |s| return self.argSeries(s.value),
            .Qualify => |q| return self.argSeries(q.value),
            else => return null,
        }
    }

    /// True only for a **bare** series-backed name. `close` is true;
    /// `close[0]`, `ta.sma(close, 3)` and scalar literals are false. PYNE
    /// passes a `PineSeries` object to non-incremental builtins for the bare
    /// shape, so this is the signal that reproduces its `isinstance` branch.
    fn isBareSeriesName(self: *Context, expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .Name => |n| self.seriesForName(n.id) != null,
            else => false,
        };
    }

    fn evalSubscript(self: *Context, expr: *const ast.Expr, node: *const ast.Subscript) EvalError!Value {
        _ = expr;
        switch (node.value.*) {
            .Name => |n| {
                const binding = self.vars.get(n.id);
                const offset = if (node.slice) |slice| try self.evalExpr(slice) else Value.na;
                if (binding) |b| {
                    if (b.series) |s| return s.at(offset);
                    return if (isOffsetZero(offset)) b.value else .na;
                }
                // E2: `year[1]`, `time_close[n]`, … read the seeded series.
                if (time_intrinsics.indexOf(n.id)) |i| {
                    if (self.time_series[i]) |s| return s.at(offset);
                    return if (isOffsetZero(offset)) .{ .int = 0 } else .na;
                }
                if (std.mem.eql(u8, n.id, "na")) return .na;
                try self.diagOnce(@intFromPtr(node.value), n.span, "undefined name `{s}`", .{n.id});
                return .na;
            },
            .Call => {
                const call_node: *const ast.Call = &node.value.Call;
                const current = try self.evalCall(node.value, call_node);
                const offset = if (node.slice) |slice| try self.evalExpr(slice) else Value.na;
                const site = @intFromPtr(node.value);
                const s = try self.series_store.getOrCreate(
                    self.runAlloc(),
                    site,
                    self.options.default_history_length,
                );
                const already = self.call_written_bar.get(site);
                if (already != null and already.? == self.bar_index) {
                    try s.setCurrent(self.runAlloc(), current);
                } else {
                    try s.append(self.runAlloc(), current);
                }
                try self.call_written_bar.put(self.runAlloc(), site, self.bar_index);
                return s.at(offset);
            },
            .Attribute => {
                // E5a: PYNE supports `[n]` on strategy.position_size,
                // strategy.position_avg_price and strategy.closedtrades.
                var buf: std.ArrayListUnmanaged(u8) = .empty;
                try self.appendQualified(&buf, node.value);
                if (strategy_mod.historyKey(buf.items)) |key| {
                    const offset = if (node.slice) |slice| try self.evalExpr(slice) else Value.na;
                    const off = toInt(offset) orelse return .na;
                    const state = try self.ensureStrategy();
                    return state.seriesAt(key, off);
                }
                const base = try self.evalExpr(node.value);
                const offset = if (node.slice) |slice| try self.evalExpr(slice) else Value.na;
                return if (isOffsetZero(offset)) base else .na;
            },
            else => {
                const base = try self.evalExpr(node.value);
                const offset = if (node.slice) |slice| try self.evalExpr(slice) else Value.na;
                return if (isOffsetZero(offset)) base else .na;
            },
        }
    }

    fn evalWhile(self: *Context, node: ast.While) EvalError!Value {
        var last: Value = .na;
        var iterations: usize = 0;
        while ((try self.evalExpr(node.@"test")).truthy()) {
            if (iterations >= MAX_LOOP_ITERATIONS) {
                try self.addDiagnosticFmt(node.span, "loop iteration cap of {d} exceeded", .{MAX_LOOP_ITERATIONS});
                break;
            }
            iterations += 1;
            const result = try self.evalStmtList(node.body);
            last = result.value;
            if (result.flow == .break_) break;
        }
        return last;
    }

    fn evalForTo(self: *Context, node: ast.ForTo) EvalError!Value {
        const target = switch (node.target.*) {
            .Name => |n| n,
            else => {
                try self.diagOnce(@intFromPtr(node.target), node.span, "for target must be a name in E0", .{});
                return .na;
            },
        };
        const start = toInt(try self.evalExpr(node.start)) orelse {
            try self.addDiagnosticFmt(node.span, "for start is not an integer", .{});
            return .na;
        };
        const end = toInt(try self.evalExpr(node.end)) orelse {
            try self.addDiagnosticFmt(node.span, "for end is not an integer", .{});
            return .na;
        };
        const step = if (node.step) |step_expr|
            (toInt(try self.evalExpr(step_expr)) orelse {
                try self.addDiagnosticFmt(node.span, "for step is not an integer", .{});
                return .na;
            })
        else
            @as(i64, 1);
        if (step == 0) {
            try self.addDiagnosticFmt(node.span, "for step cannot be zero", .{});
            return .na;
        }

        var last: Value = .na;
        var iterations: usize = 0;
        var i = start;
        while ((step > 0 and i <= end) or (step < 0 and i >= end)) {
            if (iterations >= MAX_LOOP_ITERATIONS) {
                try self.addDiagnosticFmt(node.span, "loop iteration cap of {d} exceeded", .{MAX_LOOP_ITERATIONS});
                break;
            }
            iterations += 1;
            _ = try self.bindPlain(target.id, .{ .int = i });
            const result = try self.evalStmtList(node.body);
            last = result.value;
            if (result.flow == .break_) break;
            i +%= step;
        }
        return last;
    }

    /// Phase 5b — `for … in …` with `break`/`continue` (PYNE
    /// `statements.py::visit_ForIn`, pyne-rust `eval_for_in`).
    ///
    /// - An array iterates its elements in index order. A single-name target
    ///   binds the element; `[index, value]` binds the position and element.
    /// - A map iterates insertion-ordered `(key, value)` pairs and requires
    ///   `[key, value]`; a single-name target is an explicit error even for
    ///   an empty map (PYNE would bind a Python tuple, which this engine has
    ///   no value for).
    /// - `na` is zero iterations, like an empty collection.
    /// - Any other value is a runtime error (diagnostic + `na`, the engine's
    ///   diagnostics-not-exceptions rule; pyne-rust aborts).
    ///
    /// The iterable is snapshotted at entry: pushing/setting an array or
    /// putting/removing a map inside the body does not extend or shorten the
    /// iteration (PYNE's `list(iterable)` / `list(items())`).
    fn evalForIn(self: *Context, node: ast.ForIn) EvalError!Value {
        const PairTarget = struct { index: []const u8, value: []const u8 };
        const Target = union(enum) {
            name: []const u8,
            pair: PairTarget,
        };

        const target: Target = switch (node.target.*) {
            .Name => |n| .{ .name = n.id },
            .Tuple => |t| blk: {
                if (t.elts.len != 2) {
                    try self.addDiagnosticFmt(t.span, "for-in destructuring target must be [index, value] names", .{});
                    return .na;
                }
                const first = switch (t.elts[0]) {
                    .Name => |n| n.id,
                    else => {
                        try self.addDiagnosticFmt(t.span, "for-in destructuring target must be [index, value] names", .{});
                        return .na;
                    },
                };
                const second = switch (t.elts[1]) {
                    .Name => |n| n.id,
                    else => {
                        try self.addDiagnosticFmt(t.span, "for-in destructuring target must be [index, value] names", .{});
                        return .na;
                    },
                };
                break :blk .{ .pair = .{ .index = first, .value = second } };
            },
            else => {
                try self.addDiagnosticFmt(node.target.span(), "for-in target must be a name or [index, value]", .{});
                return .na;
            },
        };

        const iterable = try self.evalExpr(node.iter);
        const Iterable = union(enum) {
            array: []const Value,
            map: []const value_mod.MapEntry,
        };
        const items: Iterable = switch (iterable) {
            .na => .{ .array = &.{} },
            .array => |arr| .{ .array = try self.barAlloc().dupe(Value, arr.itemsSlice()) },
            .map => |m| switch (target) {
                .name => {
                    try self.addDiagnosticFmt(node.span, "for-in over a map requires [key, value] destructuring", .{});
                    return .na;
                },
                .pair => .{ .map = try self.barAlloc().dupe(value_mod.MapEntry, m.entries.items) },
            },
            else => {
                try self.addDiagnosticFmt(node.span, "for-in over {s} is not supported (expected an array or map)", .{iterable.typeName()});
                return .na;
            },
        };

        const len: usize = switch (items) {
            .array => |arr| arr.len,
            .map => |entries| entries.len,
        };

        var last: Value = .na;
        var iterations: usize = 0;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            if (iterations >= MAX_LOOP_ITERATIONS) {
                try self.addDiagnosticFmt(node.span, "loop iteration cap of {d} exceeded", .{MAX_LOOP_ITERATIONS});
                break;
            }
            iterations += 1;

            switch (target) {
                .name => |name| {
                    const value = switch (items) {
                        .array => |arr| arr[i],
                        .map => unreachable,
                    };
                    _ = try self.bindPlain(name, value);
                },
                .pair => |pair| switch (items) {
                    .array => |arr| {
                        _ = try self.bindPlain(pair.index, .{ .int = @as(i64, @intCast(i)) });
                        _ = try self.bindPlain(pair.value, arr[i]);
                    },
                    .map => |entries| {
                        _ = try self.bindPlain(pair.index, value_mod.valueFromMapKey(entries[i].key));
                        _ = try self.bindPlain(pair.value, entries[i].value);
                    },
                },
            }

            const result = try self.evalStmtList(node.body);
            last = result.value;
            if (result.flow == .break_) break;
        }
        return last;
    }

    fn evalSwitch(self: *Context, node: ast.Switch) EvalError!Value {
        const subject: ?Value = if (node.subject) |subject_expr| try self.evalExpr(subject_expr) else null;
        var default_body: ?[]const ast.Stmt = null;
        for (node.cases) |case| {
            if (case.pattern) |pattern_expr| {
                const pattern = try self.evalExpr(pattern_expr);
                const matched = if (subject) |s| pineMatch(s, pattern) else pattern.truthy();
                if (matched) {
                    const result = try self.evalStmtList(case.body);
                    if (result.flow != .normal) self.pending_flow = result.flow;
                    return result.value;
                }
            } else {
                default_body = case.body;
            }
        }
        if (default_body) |body| {
            const result = try self.evalStmtList(body);
            if (result.flow != .normal) self.pending_flow = result.flow;
            return result.value;
        }
        return .na;
    }

    fn evalOnce(self: *Context, expr: *const ast.Expr, node: ast.Once) EvalError!Value {
        const site = @intFromPtr(expr);
        if (self.once_sites.contains(site)) return .na;
        const fire = if (node.@"test") |test_expr|
            (try self.evalExpr(test_expr)).truthy()
        else
            true;
        if (!fire) return .na;
        const result = try self.evalStmtList(node.body);
        if (result.flow != .normal) self.pending_flow = result.flow;
        try self.once_sites.put(self.runAlloc(), site, {});
        return .na;
    }

    // -- call names --------------------------------------------------------

    fn calleeName(self: *Context, expr: *const ast.Expr) EvalError!?[]const u8 {
        switch (expr.*) {
            .Name => |n| return n.id,
            .Attribute => {
                var buf: std.ArrayListUnmanaged(u8) = .empty;
                try self.appendQualified(&buf, expr);
                if (buf.items.len == 0) return null;
                return try buf.toOwnedSlice(self.barAlloc());
            },
            .Specialize => |s| return self.calleeName(s.value),
            .Qualify => |q| return self.calleeName(q.value),
            else => return null,
        }
    }

    fn appendQualified(self: *Context, buf: *std.ArrayListUnmanaged(u8), expr: *const ast.Expr) EvalError!void {
        switch (expr.*) {
            .Name => |n| try buf.appendSlice(self.barAlloc(), n.id),
            .Attribute => |a| {
                try self.appendQualified(buf, a.value);
                try buf.append(self.barAlloc(), '.');
                try buf.appendSlice(self.barAlloc(), a.attr);
            },
            else => {},
        }
    }

    // -- history-name scan -------------------------------------------------

    fn collectHistoryNames(self: *Context, script: *const ast.Script) EvalError!void {
        for (script.body) |*stmt| try self.scanStmt(stmt);
    }

    fn scanStmt(self: *Context, stmt: *const ast.Stmt) EvalError!void {
        switch (stmt.*) {
            .Expr => |e| try self.scanExpr(e.value),
            .Assign => |a| {
                try self.scanExpr(a.target);
                if (a.value) |v| try self.scanExpr(v);
                if (a.type) |t| try self.scanExpr(t);
            },
            .ReAssign => |r| {
                try self.scanExpr(r.target);
                try self.scanExpr(r.value);
            },
            .AugAssign => |a| {
                try self.scanExpr(a.target);
                try self.scanExpr(a.value);
            },
            .FunctionDef => |f| {
                for (f.args) |*param| {
                    if (param.default) |d| try self.scanExpr(d);
                    if (param.type) |t| try self.scanExpr(t);
                }
                for (f.body) |*body_stmt| try self.scanStmt(body_stmt);
                if (f.returns) |r| try self.scanExpr(r);
            },
            .TypeDef => |t| {
                for (t.body) |*body_stmt| try self.scanStmt(body_stmt);
            },
            .EnumDef => |e| {
                for (e.body) |*body_stmt| try self.scanStmt(body_stmt);
            },
            .Import, .Break, .Continue => {},
        }
    }

    fn scanExpr(self: *Context, expr: *const ast.Expr) EvalError!void {
        switch (expr.*) {
            .BoolOp => |b| for (b.values) |*v| try self.scanExpr(v),
            .BinOp => |b| {
                try self.scanExpr(b.left);
                try self.scanExpr(b.right);
            },
            .UnaryOp => |u| try self.scanExpr(u.operand),
            .Conditional => |c| {
                try self.scanExpr(c.@"test");
                try self.scanExpr(c.body);
                try self.scanExpr(c.@"orelse");
            },
            .Compare => |c| {
                try self.scanExpr(c.left);
                for (c.comparators) |*comp| try self.scanExpr(comp);
            },
            .Call => |c| {
                try self.scanExpr(c.func);
                for (c.args) |*arg| try self.scanExpr(arg.value);
            },
            .Constant => {},
            .Attribute => |a| try self.scanExpr(a.value),
            .Subscript => |s| {
                switch (s.value.*) {
                    .Name => |n| try self.history_names.put(self.runAlloc(), n.id, {}),
                    else => {},
                }
                try self.scanExpr(s.value);
                if (s.slice) |slice| try self.scanExpr(slice);
            },
            .Name => {},
            .Tuple => |t| for (t.elts) |*elt| try self.scanExpr(elt),
            .ForTo => |f| {
                try self.scanExpr(f.target);
                try self.scanExpr(f.start);
                try self.scanExpr(f.end);
                if (f.step) |step| try self.scanExpr(step);
                for (f.body) |*body_stmt| try self.scanStmt(body_stmt);
            },
            .ForIn => |f| {
                try self.scanExpr(f.target);
                try self.scanExpr(f.iter);
                for (f.body) |*body_stmt| try self.scanStmt(body_stmt);
            },
            .While => |w| {
                try self.scanExpr(w.@"test");
                for (w.body) |*body_stmt| try self.scanStmt(body_stmt);
            },
            .If => |i| {
                try self.scanExpr(i.@"test");
                for (i.body) |*body_stmt| try self.scanStmt(body_stmt);
                for (i.@"orelse") |*body_stmt| try self.scanStmt(body_stmt);
            },
            .Switch => |s| {
                if (s.subject) |subject| try self.scanExpr(subject);
                for (s.cases) |case| {
                    if (case.pattern) |pattern| try self.scanExpr(pattern);
                    for (case.body) |*body_stmt| try self.scanStmt(body_stmt);
                }
            },
            .Once => |o| {
                if (o.@"test") |test_expr| try self.scanExpr(test_expr);
                for (o.body) |*body_stmt| try self.scanStmt(body_stmt);
            },
            .Qualify => |q| try self.scanExpr(q.value),
            .Specialize => |s| {
                try self.scanExpr(s.value);
                try self.scanExpr(s.args);
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Entry points
// ---------------------------------------------------------------------------

/// Evaluate `script` over `bars` on the interpreter surface (no IR trace).
pub fn evalBars(
    gpa: std.mem.Allocator,
    script: *const ast.Script,
    bars: []const Bar,
    registry: *const BuiltinRegistry,
) EvalError!Result {
    return evalBarsWithOptions(gpa, script, bars, registry, .{});
}

/// Evaluate `script` over `bars`. `options.trace` selects the IR surface
/// (the IR module installs a sink); null is the interpreter.
///
/// Ownership: the returned [`Result`] owns the run arena. `output` slices
/// alias it and are valid until `Result.deinit`.
pub fn evalBarsWithOptions(
    gpa: std.mem.Allocator,
    script: *const ast.Script,
    bars: []const Bar,
    registry: *const BuiltinRegistry,
    options: Options,
) EvalError!Result {
    var run_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer run_arena.deinit();
    var bar_arena = std.heap.ArenaAllocator.init(gpa);
    defer bar_arena.deinit();

    var ctx = Context{
        .run_arena = &run_arena,
        .bar_arena = &bar_arena,
        .registry = registry,
        .options = options,
        .random_state = options.random_seed,
        .fuel = options.fuel orelse std.math.maxInt(i64),
    };
    try ctx.initHostSeries();
    try ctx.run(script, bars);
    const output = try ctx.finish();
    return .{ .arena = run_arena, .output = output };
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

fn binOpName(op: ast.BinOpKind) []const u8 {
    return switch (op) {
        .Add => "+",
        .Sub => "-",
        .Mult => "*",
        .Div => "/",
        .Mod => "%",
        .BitAnd => "&",
        .BitOr => "|",
        .BitXor => "^",
        .LShift => "<<",
        .RShift => ">>",
    };
}

fn isOffsetZero(v: Value) bool {
    return switch (v) {
        .int => |i| i == 0,
        .bool => |b| !b,
        .float => |f| f == 0.0,
        else => false,
    };
}

/// Builtin names legal as a UDT field default (PYNE: "only a literal value
/// or a compatible built-in variable"). Mirrors pyne-rust's
/// `BUILTIN_FIELD_DEFAULT_NAMES`; the OHLCV names that are not seeded in a
/// headless run still validate here and diagnose at construction, exactly
/// like pyne-rust.
const builtin_field_default_names = [_][]const u8{
    "na",
    "time",
    "bar_index",
    "open",
    "high",
    "low",
    "close",
    "volume",
    "hl2",
    "hlc3",
    "ohlc4",
    "hlcc4",
};

/// `math.pi` / `math.e` / `math.phi` / `math.rphi` are constants usable as a
/// field default.
const math_field_default_members = [_][]const u8{ "pi", "e", "phi", "rphi" };

/// A field default must be a literal, a signed literal, a builtin variable
/// or a `math` constant — not a call or an arbitrary expression. This is a
/// declaration-time validation only; the expression is evaluated at
/// construction time.
fn isSimpleFieldDefault(expr: *const ast.Expr) bool {
    return switch (expr.*) {
        .Constant => true,
        .UnaryOp => |u| (u.op == .USub or u.op == .UAdd) and isSimpleFieldDefault(u.operand),
        .Name => |n| blk: {
            for (builtin_field_default_names) |name| {
                if (std.mem.eql(u8, n.id, name)) break :blk true;
            }
            break :blk false;
        },
        .Attribute => |a| blk: {
            if (a.value.* != .Name) break :blk false;
            if (!std.mem.eql(u8, a.value.Name.id, "math")) break :blk false;
            for (math_field_default_members) |name| {
                if (std.mem.eql(u8, a.attr, name)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn toInt(v: Value) ?i64 {
    return switch (v) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) break :blk null;
            const truncated = @trunc(f);
            const min: f64 = @floatFromInt(std.math.minInt(i64));
            const max: f64 = @floatFromInt(std.math.maxInt(i64));
            if (truncated < min or truncated > max) break :blk null;
            break :blk @as(i64, @intFromFloat(truncated));
        },
        else => null,
    };
}

/// `switch` matching: `na` matches `na` (including NaN), a tuple pattern
/// matches when any element matches, otherwise Pine equality.
fn pineMatch(subject: Value, pattern: Value) bool {
    switch (pattern) {
        .tuple => |items| {
            for (items) |item| {
                if (pineMatch(subject, item)) return true;
            }
            return false;
        },
        else => {},
    }
    if (subject.isNa() or pattern.isNa()) return subject.isNa() and pattern.isNa();
    return Value.equals(subject, pattern);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "eval: registry lookup is exact and empty by default" {
    var registry = BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try testing.expect(registry.get("plot") == null);
    try registry.register(testing.allocator, .{ .name = "plot", .func = dummyBuiltin });
    try testing.expect(registry.get("plot") != null);
    try testing.expect(registry.get("Plot") == null);
}

fn dummyBuiltin(ctx: *Context, call: *const CallSite) EvalError!Value {
    _ = ctx;
    _ = call;
    return .na;
}

test "eval: dispatch of an unknown builtin records a diagnostic" {
    var run_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer run_arena.deinit();
    var bar_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer bar_arena.deinit();
    var registry = BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    var ctx = Context{
        .run_arena = &run_arena,
        .bar_arena = &bar_arena,
        .registry = &registry,
    };
    const call = CallSite{ .id = 1, .name = "missing" };
    const value = try dispatch(&ctx, &call);
    try testing.expect(Value.eql(value, .na));
    try testing.expectEqual(@as(usize, 1), ctx.diagnostics.items.len);
    try testing.expect(std.mem.indexOf(u8, ctx.diagnostics.items[0].message, "missing") != null);
}
