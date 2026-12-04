// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E5a/E5b/E5c — `strategy.*` ledger, order engine, risk gates and costs.
//!
//! This module is the per-run strategy broker: it owns the position, the
//! open/closed trade books, the pending-order queue, the OCA groups, the
//! day-scoped risk state and the equity curve, and it implements the
//! order/effect builtins plus their accessors, aggregates, risk gates and
//! commission models.
//!
//! # Source of truth
//!
//! PYNE 0.7.6 `pynescript/ast/evaluator/builtins/strategy.py` (and
//! `strategy_risk_core.py`) is authoritative. The fill model is PYNE's
//! interpreter model:
//!
//! - a market order placed during bar *N* becomes active on bar *N+1* and
//!   fills at that bar's **open** (`process_pending_orders` runs at bar start);
//!   with `process_orders_on_close` it fills at bar *N*'s close instead
//!   (TradingView/pyne-rust semantics; PYNE leaves the declaration unmodelled);
//! - limit/stop/stop-limit orders rest until the bar OHLC touches them and
//!   fill at the limit/stop (or the better gapped open);
//! - fills apply adverse `slippage` ticks, are rounded to `mintick` (nearest),
//!   and bracket prices are rounded outward from the current mark;
//! - `strategy.entry` market orders use target-position semantics (an
//!   opposite fill closes the whole position first); pending limit/stop
//!   entries and raw `strategy.order` fills cover only the filled quantity;
//! - `pyramiding == 0` merges same-direction adds into one VWAP leg;
//!   `pyramiding > 0` appends legs up to `pyramiding + 1`;
//! - `strategy.exit` places an OCA-cancel bracket (`:limit` / `:stop` /
//!   `:trail`) or a next-open market close when no level is set; a trailing
//!   leg ratchets from the bar's favorable extreme before its fill test;
//! - commission is charged on every entry and exit fill using the configured
//!   `percent` / `cash_per_order` / `cash_per_contract` model, and the entry
//!   share is carried on the open leg until the trade closes.
//!
//! # Risk gates
//!
//! `strategy.risk.*` handlers configure the six PYNE gates. They are checked
//! when an entry is placed and again before a pending order opens a position:
//! `allow_entry_in`, `max_position_size` (qty cap), `max_drawdown`,
//! `max_intraday_loss`, `max_intraday_filled_orders` and
//! `max_cons_loss_days`. Drawdown and consecutive-loss halts are permanent;
//! intraday loss and fill caps reset on the UTC calendar day of the bar time.
//! A blocked order records a zero-qty order event and is removed.
//!
//! # Bar lifecycle
//!
//! `eval.Context` owns one [`State`] per run (a strategy is one-per-script)
//! and calls [`State.onBarStart`] before the script sees each bar and
//! [`State.onBarEnd`] after it. `onBarStart` updates open-trade MAE/MFE from
//! the bar envelope, processes pending orders at the open, then re-applies the
//! envelope so a leg opened by that fill keeps the bar's excursion. `onBarEnd`
//! optionally fills the bar's market orders at the close and snapshots
//! `position_size` / `position_avg_price` / `closedtrades` history for Pine
//! `[n]` reads (PYNE `snapshot_bar_series`).
//!
//! # Scope
//!
//! E5a implements the ledger/order-engine registry names (47), E5b adds the
//! performance aggregates and constants (37), E5c adds the six risk gates
//! and three commission constants (9), and E9c2 completes the final accessor
//! (`strategy.opentrades.capital_held`) for 94 of the 94 dotted `strategy.*`
//! names in `builtins.registered_names`. The bare `strategy()` declaration
//! lives in `declarations.zig`; settings are exposed on [`Config`] so the
//! host/tests pin them through `eval.Options.strategy`. Defaults are PYNE's
//! defaults.
//!
//! # Documented divergences (see `docs/port/PARITY.md`)
//!
//! - `strategy.closedtrades.exit_id` / `exit_comment` are populated from the
//!   closing order (the PYNE interpreter leaves them empty; its compiler
//!   broker records them). The task requires entry/exit ids preserved.
//! - No `strategy()` declaration handler yet: the script keeps PYNE defaults
//!   unless the host sets `eval.Options.strategy`. Unknown `strategy(...)`
//!   calls record the usual unknown-function diagnostic and do not abort.
//! - `process_orders_on_close` is not modelled by PYNE; the engine implements
//!   the TradingView/pyne-rust rule (market orders placed on bar *N* fill at
//!   bar *N*'s close; resting limit/stop orders keep the next-bar rule).
//! - Day-scoped risk uses UTC epoch-day buckets; there is no host timezone
//!   seam, so `syminfo.timezone` is always UTC. PYNE's bucket is the same
//!   calendar day for the same instant.
//! - `strategy.cash` returns a plain `f64`; PYNE's `StrategyCashAmount` tag is
//!   not observable, so `max_intraday_loss(..., strategy.cash)` must use the
//!   string form `"cash"` / `"strategy.cash"` at the engine seam.
//! - `strategy.order`/`strategy.exit` accept the PYNE positional forms, but
//!   the canonical form is keyword arguments. `strategy.entry` follows PYNE
//!   and reads `comment` only as a keyword (positional `args[5]` is
//!   `oca_name` in Pine).

const std = @import("std");
const eval = @import("eval.zig");
const stringify = @import("stringify.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Context = eval.Context;
pub const CallSite = eval.CallSite;
pub const EvalError = eval.EvalError;

/// History retention for `strategy.position_size[n]` etc. Matches PYNE
/// `_HIST_KEEP`; offsets beyond this already read `na`.
pub const HIST_KEEP: usize = 512;

/// Apply the `strategy(...)` declaration kwargs to the live broker and the
/// host-facing [`eval.Options.strategy`] seam.
///
/// PYNE `declarations.py` stores the kwargs verbatim and
/// `strategy.py::_apply_strategy_declaration` normalizes the subset that
/// affects the ledger. Unknown kwargs are accepted and ignored (PYNE stores
/// them too). Re-declaring the same script every bar is idempotent; a
/// changed `initial_capital` before any fill also re-bases the equity
/// extremes so `max_drawdown` starts from the declared capital.
pub fn applyDeclaration(ctx: *Context, state: *State, site: *const CallSite) EvalError!void {
    const config = &state.config;
    const untouched = state.closed_trades.items.len == 0 and
        state.open_trades.items.len == 0 and
        state.pending_orders.items.len == 0;

    if (site.hasArg(std.math.maxInt(usize), "initial_capital")) {
        if (numberOf(site.namedArg("initial_capital"))) |capital| {
            if (std.math.isFinite(capital)) {
                if (untouched and config.initial_capital != capital) {
                    state.equity_peak = capital;
                    state.equity_trough = capital;
                }
                config.initial_capital = capital;
            }
        }
    }
    if (site.hasArg(std.math.maxInt(usize), "currency")) {
        const currency = textOf(site.namedArg("currency"));
        if (currency.len != 0) config.account_currency = try state.alloc.dupe(u8, currency);
    }
    if (site.hasArg(std.math.maxInt(usize), "pyramiding")) {
        if (integerOf(site.namedArg("pyramiding"))) |p| config.pyramiding = @max(0, p);
    }
    if (site.hasArg(std.math.maxInt(usize), "default_qty_type")) {
        const raw = textOf(site.namedArg("default_qty_type"));
        const name = stripPrefix(raw, "strategy.");
        if (std.mem.eql(u8, name, "fixed")) {
            config.default_qty_type = .fixed;
        } else if (std.mem.eql(u8, name, "percent_of_equity") or std.mem.eql(u8, name, "percent") or
            std.mem.eql(u8, name, "percentage"))
        {
            config.default_qty_type = .percent_of_equity;
        } else if (std.mem.eql(u8, name, "cash")) {
            config.default_qty_type = .cash;
        }
    }
    if (site.hasArg(std.math.maxInt(usize), "default_qty_value")) {
        if (numberOf(site.namedArg("default_qty_value"))) |value| {
            if (std.math.isFinite(value)) config.default_qty_value = value;
        }
    }
    if (site.hasArg(std.math.maxInt(usize), "leverage")) {
        const raw = numberOf(site.namedArg("leverage")) orelse 1.0;
        const leverage = if (!std.math.isFinite(raw) or raw < 1.0) 1.0 else raw;
        config.leverage = leverage;
        config.margin_long = 100.0 / leverage;
        config.margin_short = 100.0 / leverage;
    } else {
        const has_long = site.hasArg(std.math.maxInt(usize), "margin_long");
        if (has_long) {
            if (numberOf(site.namedArg("margin_long"))) |margin| {
                if (std.math.isFinite(margin) and margin > 0.0) {
                    config.margin_long = margin;
                    config.leverage = @max(1.0, 100.0 / margin);
                }
            }
        }
        if (site.hasArg(std.math.maxInt(usize), "margin_short")) {
            if (numberOf(site.namedArg("margin_short"))) |margin| {
                if (std.math.isFinite(margin) and margin > 0.0) {
                    config.margin_short = margin;
                    const long = config.margin_long orelse margin;
                    config.leverage = @max(1.0, 100.0 / @max(long, margin));
                }
            }
        }
    }
    if (site.hasArg(std.math.maxInt(usize), "commission_type")) {
        const raw = textOf(site.namedArg("commission_type"));
        const name = stripPrefix(raw, "strategy.commission.");
        if (std.mem.eql(u8, name, "percent")) {
            config.commission_type = .percent;
        } else if (std.mem.eql(u8, name, "cash_per_order")) {
            config.commission_type = .cash_per_order;
        } else if (std.mem.eql(u8, name, "cash_per_contract")) {
            config.commission_type = .cash_per_contract;
        }
    }
    if (site.hasArg(std.math.maxInt(usize), "commission_value")) {
        if (numberOf(site.namedArg("commission_value"))) |value| {
            if (std.math.isFinite(value)) config.commission_value = value;
        }
    }
    if (site.hasArg(std.math.maxInt(usize), "slippage")) {
        if (integerOf(site.namedArg("slippage"))) |ticks| config.slippage_ticks = ticks;
    }
    if (site.hasArg(std.math.maxInt(usize), "process_orders_on_close")) {
        config.process_orders_on_close = boolOf(site.namedArg("process_orders_on_close"));
    }
    if (site.hasArg(std.math.maxInt(usize), "default_max_fill_per_bar")) {
        if (numberOf(site.namedArg("default_max_fill_per_bar"))) |value| {
            if (std.math.isFinite(value)) config.default_max_fill_per_bar = @max(0.0, value);
        }
    }
    // Keep the host seam in sync so a later `ensureStrategy` (headless
    // dispatch, tests) sees the same settings.
    ctx.options.strategy = config.*;
}

fn numberOf(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .bool => |b| if (b) 1.0 else 0.0,
        .string => |s| std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n")) catch null,
        else => null,
    };
}

fn integerOf(v: Value) ?i64 {
    return switch (v) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| if (std.math.isFinite(f)) @as(i64, @intFromFloat(@trunc(f))) else null,
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch null,
        else => null,
    };
}

fn boolOf(v: Value) bool {
    return switch (v) {
        .bool => |b| b,
        .int => |i| i != 0,
        .float => |f| std.math.isFinite(f) and f != 0.0,
        .string => |s| !std.mem.eql(u8, std.mem.trim(u8, s, " \t\r\n"), "") and
            !std.ascii.eqlIgnoreCase(std.mem.trim(u8, s, " \t\r\n"), "false") and
            !std.mem.eql(u8, std.mem.trim(u8, s, " \t\r\n"), "0"),
        else => false,
    };
}

fn textOf(v: Value) []const u8 {
    return switch (v) {
        .string => |s| std.mem.trim(u8, s, " \t\r\n"),
        .color => |s| s,
        .int => |i| if (i == 0) "0" else if (i == 1) "1" else "number",
        .float => |f| if (f == 0.0) "0" else if (f == 1.0) "1" else "number",
        .bool => |b| if (b) "true" else "false",
        else => "",
    };
}

fn stripPrefix(raw: []const u8, prefix: []const u8) []const u8 {
    if (std.mem.startsWith(u8, raw, prefix)) return raw[prefix.len..];
    return raw;
}

pub const Direction = enum { flat, long, short };
pub const Action = enum { buy, sell };
pub const OrderType = enum { market, limit, stop, stop_limit };
pub const OcaType = enum { none, cancel, reduce };
pub const QtyType = enum { fixed, percent_of_equity, cash };
pub const AvgPriceModel = enum { stock, futures, inverse };
pub const CommissionType = enum { percent, cash_per_order, cash_per_contract };
pub const AllowEntry = enum { all, long, short };

/// Strategy settings normally read from the `strategy()` declaration.
///
/// The declaration builtin is not in the 9-name E5c scope, so the host
/// supplies the same values through `eval.Options.strategy`. The defaults are
/// PYNE's `StrategyState.__init__` defaults.
pub const Config = struct {
    initial_capital: f64 = 1_000_000.0,
    /// `0` = one entry; `>0` allows `pyramiding + 1` open legs (PYNE).
    pyramiding: i64 = 0,
    default_qty_type: QtyType = .fixed,
    default_qty_value: f64 = 1.0,
    /// `syminfo.mintick`; the headless host default is `0.01`.
    mintick: f64 = 0.01,
    /// Futures-style buying power for percent/cash sizing.
    leverage: f64 = 1.0,
    /// `margin_long` / `margin_short` are percent-of-notional margins. When
    /// `leverage` is left at its 1.0 default and either margin is set,
    /// [`State.init`] derives leverage as `100 / max(margin_long, margin_short)`
    /// (PYNE declaration order). An explicit non-1.0 leverage wins.
    margin_long: ?f64 = null,
    margin_short: ?f64 = null,
    avg_price_model: AvgPriceModel = .stock,
    /// `strategy(..., commission_type=…)` / `commission_value=…`.
    commission_type: CommissionType = .percent,
    commission_value: f64 = 0.0,
    /// `strategy(..., slippage=…)` in ticks; applied adversely to every fill.
    slippage_ticks: i64 = 0,
    /// `strategy(..., process_orders_on_close=…)`: fill market orders placed
    /// during a bar at that bar's close (TradingView/pyne-rust rule).
    process_orders_on_close: bool = false,
    /// `strategy(..., max_fill_per_bar=…)` default for `strategy.entry` /
    /// `strategy.order` (0 = fill the full remaining quantity).
    default_max_fill_per_bar: f64 = 0.0,
    /// `strategy.account_currency`.
    account_currency: []const u8 = "USD",
};

/// One pending order. `order_id` is the map key PYNE uses (it may carry a
/// `:close` / `:limit` / `:stop` suffix); `exit_base` is the base id recorded
/// on the closed trade (PYNE's compiler broker records it).
pub const Order = struct {
    order_id: []const u8,
    order_type: OrderType,
    action: Action,
    quantity: f64,
    limit_price: ?f64 = null,
    stop_price: ?f64 = null,
    comment: []const u8 = "",
    filled_qty: f64 = 0.0,
    max_fill_per_bar: f64 = 0.0,
    oca_name: ?[]const u8 = null,
    oca_type: OcaType = .none,
    from_entry: ?[]const u8 = null,
    trail_offset: ?f64 = null,
    trail_activation: ?f64 = null,
    trail_active: bool = false,
    is_entry: bool = false,
    /// Base id for the closed-trade `exit_id` (suffix stripped).
    exit_base: ?[]const u8 = null,
    /// Bar the order was placed on; it cannot fill on its own bar.
    placed_bar: i64 = -1,

    pub fn remainingQty(self: Order) f64 {
        return @max(0.0, self.quantity - self.filled_qty);
    }
};

/// One open (unrealized) leg.
pub const OpenTrade = struct {
    entry_id: []const u8,
    entry_bar: i64,
    entry_time: i64,
    entry_price: f64,
    direction: Direction,
    size: f64,
    commission: f64 = 0.0,
    entry_comment: []const u8 = "",
    max_drawdown: f64 = 0.0,
    max_runup: f64 = 0.0,
};

/// One closed trade (oldest first in [`State.closed_trades`]).
pub const Trade = struct {
    entry_bar: i64,
    entry_time: i64,
    entry_price: f64,
    exit_bar: i64,
    exit_time: i64,
    exit_price: f64,
    direction: Direction,
    size: f64,
    profit: f64,
    commission: f64 = 0.0,
    entry_id: []const u8 = "",
    exit_id: []const u8 = "",
    entry_comment: []const u8 = "",
    exit_comment: []const u8 = "",
    max_drawdown: f64 = 0.0,
    max_runup: f64 = 0.0,
};

/// Pine history keys supported on strategy series (`[n]`).
pub const HistoryKey = enum { position_size, position_avg_price, closedtrades };

pub fn historyKey(name: []const u8) ?HistoryKey {
    if (std.mem.eql(u8, name, "strategy.position_size")) return .position_size;
    if (std.mem.eql(u8, name, "strategy.position_avg_price")) return .position_avg_price;
    if (std.mem.eql(u8, name, "strategy.closedtrades")) return .closedtrades;
    return null;
}

/// Per-run strategy broker state.
pub const State = struct {
    alloc: std.mem.Allocator,
    config: Config,

    position_direction: Direction = .flat,
    entry_price: f64 = 0.0,
    entry_bar: i64 = 0,
    entry_time: i64 = 0,
    /// Non-negative quantity; sign lives in `position_direction`.
    position_size: f64 = 0.0,
    position_entry_name: []const u8 = "",
    /// Last fill commission cache (PYNE `StrategyState.commission`).
    commission: f64 = 0.0,

    open_trades: std.ArrayListUnmanaged(OpenTrade) = .empty,
    closed_trades: std.ArrayListUnmanaged(Trade) = .empty,
    pending_orders: std.ArrayListUnmanaged(Order) = .empty,

    // -- E5c risk configuration (strategy.risk.*) --------------------------
    allow_entry_in: AllowEntry = .all,
    /// `max_position_size` percent of equity at the entry fill price.
    max_position_size_percent: ?f64 = null,
    max_drawdown_risk: ?f64 = null,
    max_drawdown_risk_percent: ?f64 = null,
    /// Percent-of-initial-capital cap; `max_intraday_loss_cash` is the
    /// absolute-currency alternative. PYNE keeps them mutually exclusive.
    max_intraday_loss: ?f64 = null,
    max_intraday_loss_cash: ?f64 = null,
    max_intraday_filled_orders: ?i64 = null,
    max_cons_loss_days: ?i64 = null,

    // -- E5c day-scoped risk state -----------------------------------------
    entries_blocked: bool = false,
    consecutive_loss_days: i64 = 0,
    last_trade_day: ?i64 = null,
    day_pnl: f64 = 0.0,
    fills_day: ?i64 = null,
    day_filled_orders: i64 = 0,
    calendar_day: ?i64 = null,

    /// Per-bar partial-fill budget, keyed by order id (PYNE
    /// `_bar_fill_budget`); reset when the bar changes.
    bar_fill_budget: std.StringHashMapUnmanaged(f64) = .empty,
    bar_fill_bar: i64 = -1,

    closedtrades_first_index: i64 = 0,

    netprofit: f64 = 0.0,
    grossprofit: f64 = 0.0,
    grossloss: f64 = 0.0,
    wintrades: i64 = 0,
    losstrades: i64 = 0,
    eventrades: i64 = 0,

    /// Equity-curve extremes (PYNE `_equity_peak` / `_equity_trough`).
    equity_peak: f64,
    equity_trough: f64,
    max_drawdown: f64 = 0.0,
    max_drawdown_percent: f64 = 0.0,
    max_runup: f64 = 0.0,
    max_runup_percent: f64 = 0.0,

    /// Largest position ever held, per direction (PYNE `note_position_size`).
    max_contracts_held_all: f64 = 0.0,
    max_contracts_held_long: f64 = 0.0,
    max_contracts_held_short: f64 = 0.0,

    size_hist: std.ArrayListUnmanaged(f64) = .empty,
    avg_price_hist: std.ArrayListUnmanaged(f64) = .empty,
    closed_trades_hist: std.ArrayListUnmanaged(f64) = .empty,

    pub fn init(alloc: std.mem.Allocator, config_in: Config) State {
        var config = config_in;
        // PYNE `_apply_strategy_declaration`: an explicit non-default
        // leverage wins; otherwise `margin_long` / `margin_short` derive it.
        if (!(config.leverage > 0.0) or !std.math.isFinite(config.leverage)) {
            config.leverage = 1.0;
        } else if (config.leverage == 1.0 and
            (config.margin_long != null or config.margin_short != null))
        {
            const has_long = config.margin_long != null;
            const has_short = config.margin_short != null;
            const ml = config.margin_long orelse 100.0;
            const ms = config.margin_short orelse 100.0;
            const long_ok = ml > 0.0 and std.math.isFinite(ml);
            const short_ok = ms > 0.0 and std.math.isFinite(ms);
            if (has_long and has_short and long_ok and short_ok) {
                config.leverage = @max(1.0, 100.0 / @max(ml, ms));
            } else if (has_long and long_ok) {
                config.leverage = @max(1.0, 100.0 / ml);
            } else if (has_short and short_ok) {
                config.leverage = @max(1.0, 100.0 / ms);
            }
        }
        return .{
            .alloc = alloc,
            .config = config,
            .equity_peak = config.initial_capital,
            .equity_trough = config.initial_capital,
        };
    }

    // -- allocation helpers ------------------------------------------------

    fn dupe(self: *State, s: []const u8) EvalError![]const u8 {
        return self.alloc.dupe(u8, s);
    }

    fn dupeOpt(self: *State, s: ?[]const u8) EvalError!?[]const u8 {
        const value = s orelse return null;
        return try self.dupe(value);
    }

    // -- order queue (insertion-ordered, like a Python dict) ---------------

    pub fn findOrder(self: *State, id: []const u8) ?usize {
        for (self.pending_orders.items, 0..) |order, i| {
            if (std.mem.eql(u8, order.order_id, id)) return i;
        }
        return null;
    }

    /// Insert or replace in place. Replacing an existing key keeps its
    /// original position, matching Python dict assignment order.
    pub fn putOrder(self: *State, order: Order) EvalError!void {
        if (self.findOrder(order.order_id)) |i| {
            self.pending_orders.items[i] = order;
            return;
        }
        try self.pending_orders.append(self.alloc, order);
    }

    pub fn removeOrder(self: *State, id: []const u8) bool {
        if (self.findOrder(id)) |i| {
            _ = self.pending_orders.orderedRemove(i);
            return true;
        }
        return false;
    }

    fn removeOrdersWithBase(self: *State, base: []const u8) void {
        var i: usize = 0;
        while (i < self.pending_orders.items.len) {
            const id = self.pending_orders.items[i].order_id;
            const matches = std.mem.eql(u8, id, base) or
                (std.mem.startsWith(u8, id, base) and id.len > base.len and id[base.len] == ':');
            if (matches) {
                _ = self.pending_orders.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    // -- position / P&L helpers -------------------------------------------

    pub fn signedPositionSize(self: *const State) f64 {
        return switch (self.position_direction) {
            .long => self.position_size,
            .short => -self.position_size,
            .flat => 0.0,
        };
    }

    pub fn openProfit(self: *const State, mark: f64) f64 {
        var total: f64 = 0.0;
        for (self.open_trades.items) |trade| {
            if (trade.direction == .long) {
                total += (mark - trade.entry_price) * trade.size - trade.commission;
            } else {
                total += (trade.entry_price - mark) * trade.size - trade.commission;
            }
        }
        return total;
    }

    pub fn noteClosedProfit(self: *State, profit: f64) void {
        self.netprofit += profit;
        if (profit > 0) {
            self.grossprofit += profit;
            self.wintrades += 1;
        } else if (profit < 0) {
            self.grossloss += -profit;
            self.losstrades += 1;
        } else {
            self.eventrades += 1;
        }
    }

    /// PYNE `equity`: initial capital + realized net profit + open MTM. Every
    /// read folds the sample into the running peak/trough (PYNE
    /// `_track_equity_curve`).
    pub fn equity(self: *State, mark: f64) f64 {
        const eq = self.config.initial_capital + self.netprofit + self.openProfit(mark);
        self.trackEquity(eq);
        return eq;
    }

    fn trackEquity(self: *State, eq: f64) void {
        // PYNE's max/min ignore a NaN sample; do the same instead of poisoning
        // the curve.
        if (!std.math.isFinite(eq)) return;
        if (eq > self.equity_peak) self.equity_peak = eq;
        if (eq < self.equity_trough) self.equity_trough = eq;
        const dd = self.equity_peak - eq;
        if (dd > self.max_drawdown) {
            self.max_drawdown = dd;
            if (self.equity_peak > 0.0) {
                self.max_drawdown_percent = 100.0 * dd / self.equity_peak;
            }
        }
        const ru = eq - self.equity_trough;
        if (ru > self.max_runup) {
            self.max_runup = ru;
            if (self.equity_trough > 0.0) {
                self.max_runup_percent = 100.0 * ru / self.equity_trough;
            }
        }
    }

    /// PYNE `capital_held`: open notional / leverage (leverage <= 0 → 1).
    pub fn capitalHeld(self: *const State) f64 {
        var notional: f64 = 0.0;
        for (self.open_trades.items) |trade| {
            notional += @abs(trade.entry_price * trade.size);
        }
        const lev: f64 = if (self.config.leverage > 0.0) self.config.leverage else 1.0;
        return notional / lev;
    }

    /// PYNE `cash`: equity minus capital locked in open positions.
    pub fn cash(self: *State, mark: f64) f64 {
        return self.equity(mark) - self.capitalHeld();
    }

    /// PYNE `_pct_of_initial`: percentage of initial capital, never equity.
    pub fn pctOfInitial(self: *const State, amount: f64) f64 {
        if (self.config.initial_capital == 0.0) return 0.0;
        return 100.0 * amount / self.config.initial_capital;
    }

    pub fn avgTrade(self: *const State) f64 {
        const n = self.closed_trades.items.len;
        if (n == 0) return 0.0;
        return self.netprofit / @as(f64, @floatFromInt(n));
    }

    pub fn avgWinningTrade(self: *const State) f64 {
        if (self.wintrades == 0) return 0.0;
        return self.grossprofit / @as(f64, @floatFromInt(self.wintrades));
    }

    pub fn avgLosingTrade(self: *const State) f64 {
        if (self.losstrades == 0) return 0.0;
        return self.grossloss / @as(f64, @floatFromInt(self.losstrades));
    }

    /// PYNE `note_position_size`: track the largest position ever held.
    pub fn notePositionSize(self: *State) void {
        const size = self.position_size;
        if (size > self.max_contracts_held_all) self.max_contracts_held_all = size;
        switch (self.position_direction) {
            .long => if (size > self.max_contracts_held_long) {
                self.max_contracts_held_long = size;
            },
            .short => if (size > self.max_contracts_held_short) {
                self.max_contracts_held_short = size;
            },
            .flat => {},
        }
    }

    /// PYNE `margin_liquidation_price`: `null` (`na`) while flat, at
    /// leverage <= 1, or with a non-positive entry; else
    /// `entry * (1 -/+ 1/leverage)` for long / short.
    pub fn marginLiquidationPrice(self: *const State) ?f64 {
        if (self.position_direction == .flat or self.position_size <= 0.0) return null;
        const lev: f64 = if (self.config.leverage > 0.0) self.config.leverage else 1.0;
        if (lev <= 1.0) return null;
        const entry = self.entry_price;
        if (!(entry > 0.0) or !std.math.isFinite(entry)) return null;
        return switch (self.position_direction) {
            .long => entry * (1.0 - 1.0 / lev),
            .short => entry * (1.0 + 1.0 / lev),
            .flat => null,
        };
    }

    /// PYNE `_handle_strategy_leverage`: `0` reads as the 1x default.
    pub fn leverageValue(self: *const State) f64 {
        const lev = self.config.leverage;
        return if (lev == 0.0) 1.0 else lev;
    }

    // -- E5c commission / slippage -----------------------------------------

    /// PYNE `_calc_commission`: commission for a fill of `qty` at `price`.
    /// `percent` is percent of notional; `cash_per_order` is flat;
    /// `cash_per_contract` scales by quantity.
    pub fn calcCommission(self: *const State, qty: f64, price: f64) f64 {
        const value = self.config.commission_value;
        if (value == 0.0 or !std.math.isFinite(value)) return 0.0;
        const q = @abs(qty);
        const p = @abs(price);
        return switch (self.config.commission_type) {
            .percent => q * p * (value / 100.0),
            .cash_per_order => value,
            .cash_per_contract => value * q,
        };
    }

    /// PYNE `_apply_slippage`: shift the fill adversely by `slippage_ticks`.
    pub fn applySlippage(self: *const State, price: f64, action: Action) f64 {
        const ticks = self.config.slippage_ticks;
        if (ticks <= 0) return price;
        const slip = @as(f64, @floatFromInt(ticks)) * self.config.mintick;
        return if (action == .buy) price + slip else price - slip;
    }

    // -- E5c day-scoped risk -----------------------------------------------

    /// UTC calendar-day bucket (PYNE `StrategyState._day_bucket`): small
    /// integers are already-bucketed ids; millisecond epochs divide by a day
    /// in ms; second epochs (the engine's bar-time unit) by a day in seconds.
    pub fn dayBucket(ts: i64) i64 {
        if (ts <= 10_000_000) return ts;
        if (ts > 10_000_000_000) return @divFloor(ts, 86_400_000);
        return @divFloor(ts, 86_400);
    }

    /// PYNE `_permanent_risk_halt`: max drawdown / consecutive loss days.
    pub fn permanentRiskHalt(self: *const State) bool {
        if (self.max_drawdown_risk) |v| {
            if (self.max_drawdown >= v) return true;
        }
        if (self.max_drawdown_risk_percent) |v| {
            if (self.max_drawdown_percent >= v) return true;
        }
        if (self.max_cons_loss_days) |n| {
            if (self.consecutive_loss_days >= n) return true;
        }
        return false;
    }

    /// PYNE `StrategyRiskCore._ensure_calendar_day`: roll day P&L / fill
    /// counters and clear every halt except the permanent ones.
    pub fn ensureCalendarDay(self: *State, ts: i64) void {
        const day = dayBucket(ts);
        if (self.calendar_day == null) {
            self.calendar_day = day;
            self.fills_day = day;
            return;
        }
        if (day == self.calendar_day.?) return;
        if (self.last_trade_day) |last| {
            if (last != day) {
                if (self.day_pnl < 0.0) {
                    self.consecutive_loss_days += 1;
                } else if (self.day_pnl > 0.0) {
                    self.consecutive_loss_days = 0;
                }
                if (self.max_cons_loss_days) |n| {
                    if (self.consecutive_loss_days >= n) self.entries_blocked = true;
                }
                self.last_trade_day = day;
            }
        }
        self.calendar_day = day;
        self.day_pnl = 0.0;
        self.day_filled_orders = 0;
        self.fills_day = day;
        self.entries_blocked = self.permanentRiskHalt();
    }

    /// PYNE `note_fill_day`: one filled order toward the day's fill cap.
    pub fn noteFillDay(self: *State, bar_time: i64) void {
        self.ensureCalendarDay(bar_time);
        self.day_filled_orders += 1;
    }

    /// PYNE `note_closed_trade_day`: accumulate the day's realized P&L and
    /// update the consecutive-loss-day counter.
    pub fn noteClosedTradeDay(self: *State, exit_time: i64, profit: f64) void {
        self.ensureCalendarDay(exit_time);
        if (self.last_trade_day == null) self.last_trade_day = dayBucket(exit_time);
        self.day_pnl += profit;
        if (self.max_cons_loss_days) |n| {
            if (self.consecutive_loss_days >= n) self.entries_blocked = true;
        }
    }

    /// PYNE `_risk_allows_entry`: every `strategy.risk.*` gate, evaluated
    /// before an entry opens at `price`.
    pub fn riskAllowsEntry(self: *State, direction: Direction, price: f64, bar_time: i64) bool {
        self.ensureCalendarDay(bar_time);
        switch (self.allow_entry_in) {
            .all => {},
            .long => if (direction != .long) return false,
            .short => if (direction != .short) return false,
        }
        if (self.entries_blocked) return false;
        // PYNE marks the book at the fill price before checking drawdown.
        _ = self.equity(price);
        if (self.max_drawdown_risk) |v| {
            if (self.max_drawdown >= v) {
                self.entries_blocked = true;
                return false;
            }
        }
        if (self.max_drawdown_risk_percent) |v| {
            if (self.max_drawdown_percent >= v) {
                self.entries_blocked = true;
                return false;
            }
        }
        if (self.max_cons_loss_days) |n| {
            if (self.consecutive_loss_days >= n) {
                self.entries_blocked = true;
                return false;
            }
        }
        if (self.max_intraday_loss) |pct| {
            if (self.day_pnl < 0.0 and self.config.initial_capital > 0.0 and
                100.0 * (-self.day_pnl) / self.config.initial_capital >= pct)
            {
                self.entries_blocked = true;
                return false;
            }
        }
        if (self.max_intraday_loss_cash) |cash_cap| {
            if (self.day_pnl < 0.0 and -self.day_pnl >= cash_cap) {
                self.entries_blocked = true;
                return false;
            }
        }
        if (self.max_intraday_filled_orders) |n| {
            if (self.day_filled_orders >= n) return false;
        }
        return true;
    }

    /// PYNE `_handle_strategy_entry` max-position-size cap:
    /// `qty * price <= equity * pct / 100`.
    pub fn capEntryQty(self: *State, qty: f64, price: f64) f64 {
        const pct = self.max_position_size_percent orelse return qty;
        if (!std.math.isFinite(pct) or pct <= 0.0) return qty;
        if (!std.math.isFinite(price) or price <= 0.0) return qty;
        const eq = self.equity(price);
        const max_qty = (eq * (pct / 100.0)) / price;
        if (qty > max_qty) return @max(0.0, max_qty);
        return qty;
    }

    /// Approximate per-leg MAE/MFE from the bar high/low (currency units).
    /// PYNE `StrategyState.update_open_trade_extremes`; commission ignored.
    pub fn updateOpenTradeExtremes(self: *State, high: f64, low: f64) void {
        if (self.open_trades.items.len == 0) return;
        if (!std.math.isFinite(high) or !std.math.isFinite(low)) return;
        for (self.open_trades.items) |*trade| {
            if (trade.size <= 0.0 or !std.math.isFinite(trade.entry_price)) continue;
            const favorable = if (trade.direction == .long)
                (high - trade.entry_price) * trade.size
            else
                (trade.entry_price - low) * trade.size;
            const adverse = if (trade.direction == .long)
                (trade.entry_price - low) * trade.size
            else
                (high - trade.entry_price) * trade.size;
            if (favorable > trade.max_runup) trade.max_runup = favorable;
            if (adverse > trade.max_drawdown) trade.max_drawdown = adverse;
        }
    }

    // -- end-of-bar history ------------------------------------------------

    pub fn snapshotBarSeries(self: *State) EvalError!void {
        try self.size_hist.append(self.alloc, self.signedPositionSize());
        try self.avg_price_hist.append(
            self.alloc,
            if (self.position_direction == .flat) std.math.nan(f64) else self.entry_price,
        );
        try self.closed_trades_hist.append(self.alloc, @floatFromInt(self.closed_trades.items.len));
        if (self.size_hist.items.len > HIST_KEEP) {
            const drop = self.size_hist.items.len - HIST_KEEP;
            trimHistory(f64, &self.size_hist, drop);
            trimHistory(f64, &self.avg_price_hist, drop);
            trimHistory(f64, &self.closed_trades_hist, drop);
        }
    }

    fn trimHistory(comptime T: type, list: *std.ArrayListUnmanaged(T), drop: usize) void {
        if (drop == 0 or drop >= list.items.len) return;
        std.mem.copyForwards(T, list.items[0 .. list.items.len - drop], list.items[drop..]);
        list.items.len -= drop;
    }

    /// Pine `strategy.*[n]` read. Offset `0` is the live value; `n > 0` is
    /// the end-of-bar snapshot `n` bars ago. NaN snapshots read as `na`.
    pub fn seriesAt(self: *const State, key: HistoryKey, offset: i64) Value {
        if (offset < 0) return .na;
        if (offset == 0) {
            return switch (key) {
                .position_size => .{ .float = self.signedPositionSize() },
                .position_avg_price => if (self.position_direction == .flat)
                    .na
                else
                    .{ .float = self.entry_price },
                .closedtrades => .{ .float = @floatFromInt(self.closed_trades.items.len) },
            };
        }
        const hist: []const f64 = switch (key) {
            .position_size => self.size_hist.items,
            .position_avg_price => self.avg_price_hist.items,
            .closedtrades => self.closed_trades_hist.items,
        };
        const off: usize = @intCast(offset);
        if (hist.len == 0 or off > hist.len) return .na;
        const value = hist[hist.len - off];
        if (std.math.isNan(value)) return .na;
        return .{ .float = value };
    }

    // -- settings / pricing ------------------------------------------------

    pub fn markPrice(self: *const State, ctx: *const Context) f64 {
        _ = self;
        const close = ctx.bar.close;
        if (std.math.isFinite(close)) return close;
        return 100.0;
    }

    pub fn resolveDefaultEntryQty(self: *State, fill_price: f64) f64 {
        const value = self.config.default_qty_value;
        const leverage = if (self.config.leverage > 0.0) self.config.leverage else 1.0;
        var price = fill_price;
        if (!(price > 0.0) or !std.math.isFinite(price)) price = 1.0;
        switch (self.config.default_qty_type) {
            .percent_of_equity => {
                // PYNE sizes from `st.equity(price)`, so the read samples the
                // equity curve too.
                const eq = self.equity(price);
                const margin = eq * (value / 100.0);
                return @max(0.0, (margin * leverage) / price);
            },
            .cash => return @max(0.0, (value * leverage) / price),
            .fixed => return @max(0.0, if (value > 0.0) value else 1.0),
        }
    }

    pub const RoundMode = enum { nearest, up, down };

    pub fn roundTick(self: *const State, price: f64, mode: RoundMode) f64 {
        const tick = self.config.mintick;
        if (!(tick > 0.0) or !std.math.isFinite(price)) return price;
        const scaled = price / tick;
        const rounded = switch (mode) {
            .up => @ceil(scaled - 1e-9),
            .down => @floor(scaled + 1e-9),
            .nearest => if (scaled >= 0.0) @floor(scaled + 0.5) else @ceil(scaled - 0.5),
        };
        return rounded * tick;
    }

    /// Round a resting order price away from the current mark.
    pub fn roundOrderPrice(self: *const State, price: ?f64, mark: f64) ?f64 {
        const px = price orelse return null;
        if (!std.math.isFinite(px)) return px;
        if (px > mark) return self.roundTick(px, .up);
        if (px < mark) return self.roundTick(px, .down);
        return self.roundTick(px, .nearest);
    }

    // -- bracket helpers ---------------------------------------------------

    pub fn entryOpenSize(self: *const State, from_entry: ?[]const u8) f64 {
        const fe = from_entry orelse return self.position_size;
        if (self.open_trades.items.len == 0 and self.position_size > 0.0) return self.position_size;
        var total: f64 = 0.0;
        for (self.open_trades.items) |trade| {
            if (std.mem.eql(u8, trade.entry_id, fe)) total += trade.size;
        }
        return total;
    }

    pub fn exitEntryAvg(self: *const State, from_entry: ?[]const u8) ?f64 {
        if (from_entry) |fe| {
            var total: f64 = 0.0;
            var notional: f64 = 0.0;
            for (self.open_trades.items) |trade| {
                if (!std.mem.eql(u8, trade.entry_id, fe)) continue;
                total += trade.size;
                notional += trade.entry_price * trade.size;
            }
            if (total > 0.0) return notional / total;
            if (self.open_trades.items.len == 0 and self.position_size > 0.0 and
                std.math.isFinite(self.entry_price))
            {
                return self.entry_price;
            }
            return null;
        }
        if (self.position_direction == .flat) return null;
        if (!std.math.isFinite(self.entry_price)) return null;
        return self.entry_price;
    }

    pub fn tickOffsetPrice(
        self: *const State,
        ticks: ?f64,
        entry_avg: ?f64,
        is_long: bool,
        is_profit: bool,
    ) ?f64 {
        const t = ticks orelse return null;
        const avg = entry_avg orelse return null;
        if (!(t > 0.0) or !std.math.isFinite(t) or !std.math.isFinite(avg)) return null;
        const offset = t * self.config.mintick;
        if (!(offset > 0.0) or !std.math.isFinite(offset)) return null;
        if (is_long) return if (is_profit) avg + offset else avg - offset;
        return if (is_profit) avg - offset else avg + offset;
    }

    // -- bar lifecycle -----------------------------------------------------

    pub fn onBarStart(self: *State, ctx: *Context) EvalError!void {
        self.updateOpenTradeExtremes(ctx.bar.high, ctx.bar.low);
        if (self.pending_orders.items.len != 0) try self.processPendingOrders(ctx);
        self.updateOpenTradeExtremes(ctx.bar.high, ctx.bar.low);
    }

    pub fn onBarEnd(self: *State, ctx: *Context) EvalError!void {
        // `process_orders_on_close` (TradingView/pyne-rust): market orders
        // placed during this bar fill at its close. Resting limit/stop orders
        // keep the next-bar rule.
        if (self.config.process_orders_on_close and self.pending_orders.items.len != 0) {
            try self.fillMarketOrdersOnClose(ctx);
        }
        try self.snapshotBarSeries();
    }

    // -- fill engine -------------------------------------------------------

    pub fn processPendingOrders(self: *State, ctx: *Context) EvalError!void {
        if (self.pending_orders.items.len == 0) return;
        const ids = try ctx.barAlloc().alloc([]const u8, self.pending_orders.items.len);
        for (self.pending_orders.items, 0..) |order, i| ids[i] = order.order_id;

        const open = ctx.bar.open;
        const high = ctx.bar.high;
        const low = ctx.bar.low;
        const current_bar = ctx.bar_index;

        if (self.bar_fill_bar != current_bar) {
            self.bar_fill_budget.clearRetainingCapacity();
            self.bar_fill_bar = current_bar;
        }

        for (ids) |id| {
            const idx = self.findOrder(id) orelse continue;
            var order = self.pending_orders.items[idx];
            if (order.remainingQty() <= 0.0) {
                _ = self.pending_orders.orderedRemove(idx);
                continue;
            }
            // Reference Pine: an order placed on this bar is active next bar.
            if (order.placed_bar == current_bar) continue;
            // Trail: ratchet the stop from this bar's favorable extreme before
            // testing the fill (PYNE intratick convention).
            if (order.trail_offset != null and order.trail_offset.? > 0.0) {
                self.updateTrailStop(&self.pending_orders.items[idx], high, low);
                order = self.pending_orders.items[idx];
            }
            const fill_price = orderFillPrice(order, open, high, low) orelse continue;
            var fill_qty = order.remainingQty();
            var budget_cap: f64 = 0.0;
            if (order.max_fill_per_bar > 0.0) {
                const used = self.bar_fill_budget.get(id) orelse 0.0;
                budget_cap = @max(0.0, order.max_fill_per_bar - used);
                fill_qty = @min(fill_qty, budget_cap);
            }
            if (fill_qty <= 0.0) continue;
            try self.fillOrder(ctx, order, fill_price, fill_qty);
            // A leg opened by this fill sees the current bar envelope.
            self.updateOpenTradeExtremes(high, low);
            if (budget_cap > 0.0) {
                const used = self.bar_fill_budget.get(id) orelse 0.0;
                try self.bar_fill_budget.put(self.alloc, id, used + fill_qty);
            }
        }
    }

    /// PYNE `_update_trail_stop`: ratchet a trailing stop from the bar's
    /// favorable extreme once armed. A long exit is a sell stop (`high -
    /// offset`, only rising); a short exit is a buy stop (`low + offset`,
    /// only falling). A fixed `stop_price` set at placement is the initial
    /// floor/ceiling.
    fn updateTrailStop(self: *State, order: *Order, high: f64, low: f64) void {
        _ = self;
        const offset = order.trail_offset orelse return;
        if (offset <= 0.0) return;
        if (!order.trail_active) {
            if (order.trail_activation) |act| {
                if (order.action == .sell) {
                    if (high >= act) order.trail_active = true else return;
                } else {
                    if (low <= act) order.trail_active = true else return;
                }
            } else {
                order.trail_active = true;
            }
        }
        if (order.action == .sell) {
            const candidate = high - offset;
            if (order.stop_price == null or candidate > order.stop_price.?) {
                order.stop_price = candidate;
            }
        } else {
            const candidate = low + offset;
            if (order.stop_price == null or candidate < order.stop_price.?) {
                order.stop_price = candidate;
            }
        }
    }

    /// `process_orders_on_close`: fill market orders placed during the
    /// current bar at its close. Exit orders keep their reduce/open rule;
    /// OCA and the day fill counter apply exactly as at a bar-open fill.
    fn fillMarketOrdersOnClose(self: *State, ctx: *Context) EvalError!void {
        const ids = try ctx.barAlloc().alloc([]const u8, self.pending_orders.items.len);
        for (self.pending_orders.items, 0..) |order, i| ids[i] = order.order_id;
        const close = ctx.bar.close;
        const current_bar = ctx.bar_index;
        for (ids) |id| {
            const idx = self.findOrder(id) orelse continue;
            const order = self.pending_orders.items[idx];
            if (order.order_type != .market) continue;
            if (order.placed_bar != current_bar) continue;
            if (order.remainingQty() <= 0.0) continue;
            try self.fillOrder(ctx, order, close, order.remainingQty());
        }
    }

    fn orderFillPrice(order: Order, open: f64, high: f64, low: f64) ?f64 {
        switch (order.order_type) {
            .market => return open,
            .limit => {
                const limit = order.limit_price orelse return null;
                if (order.action == .buy) {
                    if (low <= limit) return if (open < limit) @min(limit, open) else limit;
                } else {
                    if (high >= limit) return if (open > limit) @max(limit, open) else limit;
                }
                return null;
            },
            .stop => {
                const stop = order.stop_price orelse return null;
                if (order.action == .buy) {
                    if (high >= stop) return if (open > stop) @max(stop, open) else stop;
                } else {
                    if (low <= stop) return if (open < stop) @min(stop, open) else stop;
                }
                return null;
            },
            .stop_limit => {
                const stop = order.stop_price orelse return null;
                const limit = order.limit_price orelse return null;
                if (order.action == .buy) {
                    if (high >= stop and low <= limit) return limit;
                } else {
                    if (low <= stop and high >= limit) return limit;
                }
                return null;
            },
        }
    }

    fn fillOrder(
        self: *State,
        ctx: *Context,
        order_in: Order,
        fill_price_in: f64,
        fill_qty_in: f64,
    ) EvalError!void {
        var order = order_in;
        const fill_qty = @min(fill_qty_in, order.remainingQty());
        if (fill_qty <= 0.0) return;
        // PYNE `_fill_order`: slippage shifts the fill adversely, then the
        // price is quoted on the nearest tick.
        var fill_price = self.roundTick(
            self.applySlippage(fill_price_in, order.action),
            .nearest,
        );
        if (!std.math.isFinite(fill_price)) fill_price = fill_price_in;

        // PYNE gates the opening side before consuming the order quantity. A
        // blocked pure entry is removed; a cover/reversal close still runs.
        const opening_long = order.action == .buy and self.position_direction != .short;
        const opening_short = order.action == .sell and self.position_direction != .long;
        if (opening_long and !self.riskAllowsEntry(.long, fill_price, ctx.bar.time)) {
            try rejectOrder(ctx, order.order_id, .long, order.limit_price, order.stop_price);
            _ = self.removeOrder(order.order_id);
            return;
        }
        if (opening_short and !self.riskAllowsEntry(.short, fill_price, ctx.bar.time)) {
            try rejectOrder(ctx, order.order_id, .short, order.limit_price, order.stop_price);
            _ = self.removeOrder(order.order_id);
            return;
        }

        order.filled_qty += fill_qty;
        const fill_commission = self.calcCommission(fill_qty, fill_price);
        self.commission = fill_commission;

        const entry_target = order.is_entry;
        const from_entry = order.from_entry;

        if (order.action == .buy) {
            if (self.position_direction == .short) {
                if (entry_target) {
                    const closed_dir = self.position_direction;
                    const closed_qty = self.position_size;
                    const realized = try self.closePosition(
                        ctx,
                        fill_price,
                        closed_qty,
                        order.exit_base orelse order.order_id,
                        order.comment,
                        from_entry,
                    );
                    try recordEvent(ctx, .close, order.order_id, closed_dir, closed_qty, fill_price);
                    _ = realized;
                    if (self.riskAllowsEntry(.long, fill_price, ctx.bar.time)) {
                        try self.openPositionQty(ctx, .long, fill_qty, fill_price, order, fill_commission);
                    } else {
                        try rejectOrder(ctx, order.order_id, .long, order.limit_price, order.stop_price);
                    }
                } else {
                    const closed_dir = self.position_direction;
                    const cover = @min(fill_qty, self.entryOpenSize(from_entry));
                    const realized = try self.closePosition(
                        ctx,
                        fill_price,
                        cover,
                        order.exit_base orelse order.order_id,
                        order.comment,
                        from_entry,
                    );
                    if (realized > 1e-12) {
                        try recordEvent(ctx, .close, order.order_id, closed_dir, realized, fill_price);
                    }
                    const leftover = fill_qty - cover;
                    if (leftover > 1e-12) {
                        if (self.riskAllowsEntry(.long, fill_price, ctx.bar.time)) {
                            try self.openPositionQty(ctx, .long, leftover, fill_price, order, fill_commission);
                        } else {
                            try rejectOrder(ctx, order.order_id, .long, order.limit_price, order.stop_price);
                        }
                    }
                }
            } else {
                try self.openPositionQty(ctx, .long, fill_qty, fill_price, order, fill_commission);
            }
        } else {
            if (self.position_direction == .long) {
                if (entry_target) {
                    const closed_dir = self.position_direction;
                    const closed_qty = self.position_size;
                    const realized = try self.closePosition(
                        ctx,
                        fill_price,
                        closed_qty,
                        order.exit_base orelse order.order_id,
                        order.comment,
                        from_entry,
                    );
                    try recordEvent(ctx, .close, order.order_id, closed_dir, closed_qty, fill_price);
                    _ = realized;
                    if (self.riskAllowsEntry(.short, fill_price, ctx.bar.time)) {
                        try self.openPositionQty(ctx, .short, fill_qty, fill_price, order, fill_commission);
                    } else {
                        try rejectOrder(ctx, order.order_id, .short, order.limit_price, order.stop_price);
                    }
                } else {
                    const closed_dir = self.position_direction;
                    const cover = @min(fill_qty, self.entryOpenSize(from_entry));
                    const realized = try self.closePosition(
                        ctx,
                        fill_price,
                        cover,
                        order.exit_base orelse order.order_id,
                        order.comment,
                        from_entry,
                    );
                    if (realized > 1e-12) {
                        try recordEvent(ctx, .close, order.order_id, closed_dir, realized, fill_price);
                    }
                    const leftover = fill_qty - cover;
                    if (leftover > 1e-12) {
                        if (self.riskAllowsEntry(.short, fill_price, ctx.bar.time)) {
                            try self.openPositionQty(ctx, .short, leftover, fill_price, order, fill_commission);
                        } else {
                            try rejectOrder(ctx, order.order_id, .short, order.limit_price, order.stop_price);
                        }
                    }
                }
            } else {
                try self.openPositionQty(ctx, .short, fill_qty, fill_price, order, fill_commission);
            }
        }

        try recordEvent(
            ctx,
            .order,
            order.order_id,
            if (order.action == .buy) .long else .short,
            fill_qty,
            fill_price,
        );
        try self.applyOcaAfterFill(ctx, order, fill_qty);

        if (self.findOrder(order.order_id)) |idx| {
            if (order.remainingQty() <= 1e-12) {
                _ = self.pending_orders.orderedRemove(idx);
            } else {
                self.pending_orders.items[idx].filled_qty = order.filled_qty;
            }
        }
    }

    fn applyOcaAfterFill(self: *State, ctx: *Context, filled: Order, fill_qty: f64) EvalError!void {
        const name = filled.oca_name orelse return;
        if (filled.oca_type == .none) return;
        const ids = try ctx.barAlloc().alloc([]const u8, self.pending_orders.items.len);
        for (self.pending_orders.items, 0..) |order, i| ids[i] = order.order_id;
        for (ids) |id| {
            if (std.mem.eql(u8, id, filled.order_id)) continue;
            const idx = self.findOrder(id) orelse continue;
            const other = &self.pending_orders.items[idx];
            const other_name = other.oca_name orelse continue;
            if (!std.mem.eql(u8, other_name, name)) continue;
            switch (filled.oca_type) {
                .cancel => {
                    _ = self.pending_orders.orderedRemove(idx);
                    try recordEvent(ctx, .cancel, id, null, null, null);
                },
                .reduce => {
                    other.quantity = @max(0.0, other.quantity - fill_qty);
                    if (other.remainingQty() <= 1e-12) {
                        _ = self.pending_orders.orderedRemove(idx);
                        try recordEvent(ctx, .cancel, id, null, null, null);
                    }
                },
                .none => {},
            }
        }
    }

    fn openPositionQty(
        self: *State,
        ctx: *Context,
        direction: Direction,
        qty: f64,
        fill_price: f64,
        order: Order,
        commission: f64,
    ) EvalError!void {
        const q = qty;
        const px = fill_price;
        const entry_id = order.order_id;
        const comment = order.comment;

        if (self.position_direction == direction and self.position_size > 0.0) {
            if (self.config.pyramiding <= 0) {
                const old_size = self.position_size;
                const new_size = old_size + q;
                if (new_size <= 0.0) return;
                self.entry_price = blendArithmeticAvg(self.entry_price, old_size, px, q);
                self.position_size = new_size;
                self.position_entry_name = try self.dupe(entry_id);
                if (self.open_trades.items.len != 0) {
                    const first = self.open_trades.items[0];
                    var total_comm: f64 = commission;
                    for (self.open_trades.items) |trade| total_comm += trade.commission;
                    self.open_trades.clearRetainingCapacity();
                    try self.open_trades.append(self.alloc, .{
                        .entry_id = first.entry_id,
                        .entry_bar = first.entry_bar,
                        .entry_time = first.entry_time,
                        .entry_price = self.entry_price,
                        .direction = direction,
                        .size = new_size,
                        .commission = total_comm,
                        .entry_comment = first.entry_comment,
                    });
                } else {
                    try self.open_trades.append(self.alloc, .{
                        .entry_id = try self.dupe(entry_id),
                        .entry_bar = ctx.bar_index,
                        .entry_time = ctx.bar.time,
                        .entry_price = self.entry_price,
                        .direction = direction,
                        .size = new_size,
                        .commission = commission,
                        .entry_comment = try self.dupe(comment),
                    });
                }
            } else if (@as(i64, @intCast(self.open_trades.items.len)) >= self.config.pyramiding + 1) {
                return;
            } else {
                const total = self.position_size + q;
                self.entry_price = blendArithmeticAvg(self.entry_price, self.position_size, px, q);
                self.position_size = total;
                self.position_entry_name = try self.dupe(entry_id);
                try self.open_trades.append(self.alloc, .{
                    .entry_id = try self.dupe(entry_id),
                    .entry_bar = ctx.bar_index,
                    .entry_time = ctx.bar.time,
                    .entry_price = px,
                    .direction = direction,
                    .size = q,
                    .commission = commission,
                    .entry_comment = try self.dupe(comment),
                });
            }
        } else {
            self.position_direction = direction;
            self.entry_price = px;
            self.entry_bar = ctx.bar_index;
            self.entry_time = ctx.bar.time;
            self.position_size = q;
            self.position_entry_name = try self.dupe(entry_id);
            self.open_trades.clearRetainingCapacity();
            try self.open_trades.append(self.alloc, .{
                .entry_id = try self.dupe(entry_id),
                .entry_bar = ctx.bar_index,
                .entry_time = ctx.bar.time,
                .entry_price = px,
                .direction = direction,
                .size = q,
                .commission = commission,
                .entry_comment = try self.dupe(comment),
            });
        }

        // PYNE `_open_position_qty`: the fill updates the max-contracts
        // ledger, samples the equity curve and counts toward the day's fill
        // cap.
        self.notePositionSize();
        _ = self.equity(px);
        self.noteFillDay(ctx.bar.time);
        try recordEvent(ctx, .entry, entry_id, direction, q, px);
    }

    fn closePosition(
        self: *State,
        ctx: *Context,
        exit_price: f64,
        qty: f64,
        exit_id: []const u8,
        exit_comment: []const u8,
        from_entry: ?[]const u8,
    ) EvalError!f64 {
        if (self.position_direction == .flat or qty <= 0.0) return 0.0;
        const fe = from_entry;

        // Tests / thin hosts may seed position fields without open legs.
        if (self.open_trades.items.len == 0 and self.position_size > 0.0) {
            try self.open_trades.append(self.alloc, .{
                .entry_id = try self.dupe(fe orelse self.position_entry_name),
                .entry_bar = self.entry_bar,
                .entry_time = self.entry_time,
                .entry_price = self.entry_price,
                .direction = self.position_direction,
                .size = self.position_size,
                .commission = self.commission,
            });
        }

        if (fe) |needle| {
            var matched = false;
            for (self.open_trades.items) |trade| {
                if (std.mem.eql(u8, trade.entry_id, needle)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return 0.0;
        }

        var remaining = qty;
        const exit_bar = ctx.bar_index;
        const exit_time = ctx.bar.time;
        const sticky_avg = self.entry_price;
        const use_sticky = self.config.avg_price_model != .stock;

        var eligible_total: f64 = 0.0;
        for (self.open_trades.items) |trade| {
            if (fe) |needle| {
                if (!std.mem.eql(u8, trade.entry_id, needle)) continue;
            }
            eligible_total += trade.size;
        }
        const total_close = @min(remaining, eligible_total);
        if (total_close <= 0.0) return 0.0;

        // PYNE `_close_position`: the fill counts toward the day's fill cap;
        // entry and exit commission are pro-rated across the closed quantity.
        self.noteFillDay(exit_time);
        const exit_comm_total = self.calcCommission(total_close, exit_price);
        self.commission = exit_comm_total;

        var new_open = std.ArrayListUnmanaged(OpenTrade).empty;
        for (self.open_trades.items) |trade| {
            if (fe) |needle| {
                if (!std.mem.eql(u8, trade.entry_id, needle)) {
                    try new_open.append(self.alloc, trade);
                    continue;
                }
            }
            if (remaining <= 0.0) {
                try new_open.append(self.alloc, trade);
                continue;
            }
            const close_qty = @min(trade.size, remaining);
            const entry_comm = if (trade.size > 0.0)
                trade.commission * (close_qty / trade.size)
            else
                0.0;
            const exit_comm = if (total_close > 0.0)
                exit_comm_total * (close_qty / total_close)
            else
                0.0;
            const basis = if (use_sticky) sticky_avg else trade.entry_price;
            const gross = if (trade.direction == .long)
                (exit_price - basis) * close_qty
            else
                (basis - exit_price) * close_qty;
            const profit = gross - entry_comm - exit_comm;

            try self.closed_trades.append(self.alloc, .{
                .entry_bar = trade.entry_bar,
                .entry_time = trade.entry_time,
                .entry_price = basis,
                .exit_bar = exit_bar,
                .exit_time = exit_time,
                .exit_price = exit_price,
                .direction = trade.direction,
                .size = close_qty,
                .profit = profit,
                .commission = entry_comm + exit_comm,
                .entry_id = trade.entry_id,
                .exit_id = try self.dupe(exit_id),
                .entry_comment = trade.entry_comment,
                .exit_comment = try self.dupe(exit_comment),
                .max_drawdown = trade.max_drawdown,
                .max_runup = trade.max_runup,
            });
            self.noteClosedProfit(profit);
            self.noteClosedTradeDay(exit_time, profit);

            const leftover = trade.size - close_qty;
            if (leftover > 1e-12) {
                try new_open.append(self.alloc, .{
                    .entry_id = trade.entry_id,
                    .entry_bar = trade.entry_bar,
                    .entry_time = trade.entry_time,
                    .entry_price = trade.entry_price,
                    .direction = trade.direction,
                    .size = leftover,
                    .commission = trade.commission - entry_comm,
                    .entry_comment = trade.entry_comment,
                    .max_drawdown = trade.max_drawdown,
                    .max_runup = trade.max_runup,
                });
            }
            remaining -= close_qty;
        }

        self.open_trades = new_open;
        self.position_size = 0.0;
        for (self.open_trades.items) |trade| self.position_size += trade.size;

        if (self.position_size <= 1e-12) {
            self.position_direction = .flat;
            self.position_size = 0.0;
            self.entry_price = 0.0;
            self.position_entry_name = "";
        } else {
            if (use_sticky) {
                self.entry_price = sticky_avg;
            } else {
                var total: f64 = 0.0;
                var notional: f64 = 0.0;
                for (self.open_trades.items) |trade| {
                    total += trade.size;
                    notional += trade.entry_price * trade.size;
                }
                self.entry_price = if (total > 0.0) notional / total else 0.0;
            }
            const first = self.open_trades.items[0];
            self.position_direction = first.direction;
            self.entry_bar = first.entry_bar;
            self.entry_time = first.entry_time;
            self.position_entry_name = first.entry_id;
        }
        // PYNE `_close_position`: sample the equity curve at the exit price.
        _ = self.equity(exit_price);
        return total_close;
    }
};

fn blendArithmeticAvg(old_avg: f64, old_qty: f64, fill_px: f64, add_qty: f64) f64 {
    const old_size = @abs(old_qty);
    const add_size = @abs(add_qty);
    const total = old_size + add_size;
    if (total <= 0.0) return fill_px;
    return (old_avg * old_size + fill_px * add_size) / total;
}

// ---------------------------------------------------------------------------
// Context seam
// ---------------------------------------------------------------------------

/// The run's strategy state, allocated lazily for headless dispatch tests.
pub fn ensureState(ctx: *Context) EvalError!*State {
    if (ctx.strategy_state) |state| return state;
    const state = try ctx.runAlloc().create(State);
    state.* = State.init(ctx.runAlloc(), ctx.options.strategy);
    ctx.strategy_state = state;
    return state;
}

// ---------------------------------------------------------------------------
// Value helpers
// ---------------------------------------------------------------------------

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn normalizeDirection(value: Value) ?Direction {
    switch (value) {
        .string => |s| return normalizeDirectionString(s),
        .color => |s| return normalizeDirectionString(s),
        .int => |i| {
            if (i == 1) return .long;
            if (i == -1) return .short;
            return null;
        },
        .float => |f| {
            if (f == 1.0) return .long;
            if (f == -1.0) return .short;
            return null;
        },
        else => return null,
    }
}

fn normalizeDirectionString(raw: []const u8) ?Direction {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (asciiEqlIgnoreCase(s, "strategy.long") or
        asciiEqlIgnoreCase(s, "long") or
        eql(s, "1") or
        asciiEqlIgnoreCase(s, "buy"))
    {
        return .long;
    }
    if (asciiEqlIgnoreCase(s, "strategy.short") or
        asciiEqlIgnoreCase(s, "short") or
        eql(s, "-1") or
        asciiEqlIgnoreCase(s, "sell"))
    {
        return .short;
    }
    return null;
}

fn normalizeOcaType(value: Value) OcaType {
    const raw = switch (value) {
        .na => return .none,
        .string => |s| s,
        .color => |s| s,
        else => return .none,
    };
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (asciiEqlIgnoreCase(s, "strategy.oca.cancel") or
        asciiEqlIgnoreCase(s, "oca.cancel") or
        asciiEqlIgnoreCase(s, "cancel"))
    {
        return .cancel;
    }
    if (asciiEqlIgnoreCase(s, "strategy.oca.reduce") or
        asciiEqlIgnoreCase(s, "oca.reduce") or
        asciiEqlIgnoreCase(s, "reduce"))
    {
        return .reduce;
    }
    return .none;
}

fn optionalPrice(value: Value) ?f64 {
    switch (value) {
        .na => return null,
        .int => |i| return @floatFromInt(i),
        .float => |f| return if (std.math.isFinite(f)) f else null,
        .bool => |b| return if (b) 1.0 else 0.0,
        .string => |raw| {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len == 0 or asciiEqlIgnoreCase(s, "na") or
                asciiEqlIgnoreCase(s, "nan") or asciiEqlIgnoreCase(s, "none"))
            {
                return null;
            }
            const parsed = std.fmt.parseFloat(f64, s) catch return null;
            return if (std.math.isFinite(parsed)) parsed else null;
        },
        else => return null,
    }
}

/// Whole-number coercion for risk counters (Python `int(value)` truncation).
fn optionalInt(value: Value) ?i64 {
    const f: f64 = switch (value) {
        .int => |i| return i,
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        .string => |raw| blk: {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len == 0 or asciiEqlIgnoreCase(s, "na") or
                asciiEqlIgnoreCase(s, "nan") or asciiEqlIgnoreCase(s, "none"))
            {
                return null;
            }
            break :blk std.fmt.parseFloat(f64, s) catch return null;
        },
        else => return null,
    };
    if (!std.math.isFinite(f)) return null;
    const truncated = @trunc(f);
    if (truncated < @as(f64, @floatFromInt(std.math.minInt(i64))) or
        truncated > @as(f64, @floatFromInt(std.math.maxInt(i64))))
    {
        return null;
    }
    return @intFromFloat(truncated);
}

fn coerceNumber(value: Value, default: f64) f64 {
    switch (value) {
        .na => return default,
        .int => |i| return @floatFromInt(i),
        .float => |f| return if (std.math.isFinite(f)) f else default,
        .bool => |b| return if (b) 1.0 else 0.0,
        .string => |raw| {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len == 0 or asciiEqlIgnoreCase(s, "na") or
                asciiEqlIgnoreCase(s, "nan") or asciiEqlIgnoreCase(s, "none"))
            {
                return default;
            }
            const parsed = std.fmt.parseFloat(f64, s) catch return default;
            return if (std.math.isFinite(parsed)) parsed else default;
        },
        else => return default,
    }
}

const QtyStatus = enum { ok, missing, invalid };
const QtyParse = struct { status: QtyStatus, value: f64 };

fn parseOrderQty(value: Value) QtyParse {
    switch (value) {
        .na => return .{ .status = .missing, .value = 0.0 },
        .int => |i| {
            if (i < 0) return .{ .status = .invalid, .value = 0.0 };
            return .{ .status = .ok, .value = @floatFromInt(i) };
        },
        .float => |f| {
            if (!std.math.isFinite(f) or f < 0.0) return .{ .status = .invalid, .value = 0.0 };
            return .{ .status = .ok, .value = f };
        },
        .bool => |b| return .{ .status = .ok, .value = if (b) 1.0 else 0.0 },
        .string => |raw| {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len == 0 or asciiEqlIgnoreCase(s, "na") or
                asciiEqlIgnoreCase(s, "nan") or asciiEqlIgnoreCase(s, "none"))
            {
                return .{ .status = .missing, .value = 0.0 };
            }
            const parsed = std.fmt.parseFloat(f64, s) catch
                return .{ .status = .invalid, .value = 0.0 };
            if (!std.math.isFinite(parsed) or parsed < 0.0) {
                return .{ .status = .invalid, .value = 0.0 };
            }
            return .{ .status = .ok, .value = parsed };
        },
        else => return .{ .status = .invalid, .value = 0.0 },
    }
}

/// Python-ish `str(value)` for order ids/comments. Strings dominate; numeric
/// ids get a stable decimal spelling.
fn stringOf(ctx: *Context, value: Value) EvalError![]const u8 {
    return switch (value) {
        .na => "None",
        .string => |s| s,
        .color => |s| s,
        .int => |i| std.fmt.allocPrint(ctx.runAlloc(), "{d}", .{i}),
        .float => |f| blk: {
            if (std.math.isNan(f)) break :blk "nan";
            if (std.math.isInf(f)) break :blk if (f > 0) "inf" else "-inf";
            const text = try std.fmt.allocPrint(ctx.runAlloc(), "{d}", .{f});
            if (std.mem.indexOfAny(u8, text, ".eE") != null) break :blk text;
            break :blk try std.fmt.allocPrint(ctx.runAlloc(), "{s}.0", .{text});
        },
        .bool => |b| if (b) "True" else "False",
        .tuple => "()",
        // Python `str(list)` shape. Order ids/comments are scalars in
        // practice; this keeps the fallback honest without duplicating the
        // repr machinery in builtins.zig (which imports this module).
        .array => |arr| blk: {
            var buf = std.ArrayListUnmanaged(u8).empty;
            try buf.append(ctx.runAlloc(), '[');
            for (arr.itemsSlice(), 0..) |item, i| {
                if (i != 0) try buf.appendSlice(ctx.runAlloc(), ", ");
                try buf.appendSlice(ctx.runAlloc(), try stringOf(ctx, item));
            }
            try buf.append(ctx.runAlloc(), ']');
            break :blk try buf.toOwnedSlice(ctx.runAlloc());
        },
        // PYNE `str(map)` is `Map.__repr__` == `map(N)`.
        .map => |m| try std.fmt.allocPrint(ctx.runAlloc(), "map({d})", .{m.len()}),
        // PYNE `str(matrix)` is `Matrix.__repr__` == `matrix(RxC)`.
        .matrix => |m| try std.fmt.allocPrint(ctx.runAlloc(), "matrix({d}x{d})", .{ m.rows, m.cols }),
        // PYNE binds an enum as a plain dict, so `str(Enum)` is Python's
        // `repr(dict)`. `stringify.appendEnumRepr` is the canonical formatter
        // below the registry (this module cannot import `builtins.zig`, which
        // imports it).
        .enum_value => |e| blk: {
            var buf = std.ArrayListUnmanaged(u8).empty;
            try stringify.appendEnumRepr(&buf, ctx.runAlloc(), e);
            break :blk try buf.toOwnedSlice(ctx.runAlloc());
        },
        // Drawing values use the engine's compact placeholders (see
        // `Value.drawingText`); PYNE would render dataclass reprs.
        .line, .label, .linefill, .box, .polyline, .table, .chart_point, .footprint, .volume_row => value.drawingText().?,
        // User types (Phase 5b): class placeholder / dataclass-style display.
        .type_object => |t| try std.fmt.allocPrint(ctx.runAlloc(), "<type {s}>", .{t.name}),
        .udt_instance => |o| blk: {
            var buf = std.ArrayListUnmanaged(u8).empty;
            try stringify.appendUdtInstanceStr(&buf, ctx.runAlloc(), o);
            break :blk try buf.toOwnedSlice(ctx.runAlloc());
        },
    };
}

fn namedValue(site: *const CallSite, name: []const u8) ?Value {
    for (site.named) |arg| {
        if (std.mem.eql(u8, arg.name, name)) return arg.value;
    }
    return null;
}

/// `kw.get(name)` semantics: absent **or explicit `na`** yields null.
fn namedOrNull(site: *const CallSite, name: []const u8) ?Value {
    const value = namedValue(site, name) orelse return null;
    if (value == .na) return null;
    return value;
}

fn positionalOrNull(site: *const CallSite, index: usize) ?Value {
    if (index >= site.positional.len) return null;
    const value = site.positional[index];
    if (value == .na) return null;
    return value;
}

fn hasNamed(site: *const CallSite, name: []const u8) bool {
    return namedValue(site, name) != null;
}

fn callComment(ctx: *Context, site: *const CallSite) EvalError![]const u8 {
    const value = namedOrNull(site, "comment") orelse return "";
    return stringOf(ctx, value);
}

fn barIndex(ctx: *Context) i64 {
    return ctx.bar_index;
}

fn barTime(ctx: *Context) i64 {
    return ctx.bar.time;
}

fn recordEvent(
    ctx: *Context,
    kind: eval.StrategyEventKind,
    id: []const u8,
    direction: ?Direction,
    qty: ?f64,
    price: ?f64,
) EvalError!void {
    const dir_text: []const u8 = if (direction) |d| switch (d) {
        .long => "long",
        .short => "short",
        .flat => "",
    } else "";
    try ctx.addStrategyEvent(.{
        .kind = kind,
        .bar_index = ctx.bar_index,
        .direction = dir_text,
        .id = id,
        .qty = if (qty) |q| Value{ .float = q } else Value.na,
        .price = if (price) |p| Value{ .float = p } else Value.na,
    });
}

fn rejectOrder(
    ctx: *Context,
    id: []const u8,
    direction: ?Direction,
    limit: ?f64,
    stop: ?f64,
) EvalError!void {
    try recordEvent(ctx, .order, id, direction, 0.0, limit orelse stop);
}

// ---------------------------------------------------------------------------
// Builtin dispatch
// ---------------------------------------------------------------------------

/// Single entry point for every registered `strategy.*` name. The registry
/// maps all 84 names to this function; the switch is on the exact Pine name.
pub fn call(ctx: *Context, site: *const CallSite) EvalError!Value {
    const name = site.name;

    // Effects
    if (eql(name, "strategy.entry")) return handleEntry(ctx, site);
    if (eql(name, "strategy.exit")) return handleExit(ctx, site);
    if (eql(name, "strategy.close")) return handleClose(ctx, site);
    if (eql(name, "strategy.close_all")) return handleCloseAll(ctx, site);
    if (eql(name, "strategy.order")) return handleOrder(ctx, site);
    if (eql(name, "strategy.cancel")) return handleCancel(ctx, site);
    if (eql(name, "strategy.cancel_all")) return handleCancelAll(ctx, site);

    // E5c risk gates
    if (eql(name, "strategy.risk.allow_entry_in")) return handleRiskAllowEntryIn(ctx, site);
    if (eql(name, "strategy.risk.max_cons_loss_days")) return handleRiskMaxConsLossDays(ctx, site);
    if (eql(name, "strategy.risk.max_drawdown")) return handleRiskMaxDrawdown(ctx, site);
    if (eql(name, "strategy.risk.max_intraday_filled_orders")) return handleRiskMaxIntradayFilledOrders(ctx, site);
    if (eql(name, "strategy.risk.max_intraday_loss")) return handleRiskMaxIntradayLoss(ctx, site);
    if (eql(name, "strategy.risk.max_position_size")) return handleRiskMaxPositionSize(ctx, site);

    // Constants
    if (eql(name, "strategy.long") or eql(name, "strategy.direction.long")) return .{ .string = "long" };
    if (eql(name, "strategy.short") or eql(name, "strategy.direction.short")) return .{ .string = "short" };
    if (eql(name, "strategy.direction.all")) return .{ .string = "all" };
    if (eql(name, "strategy.oca.none")) return .{ .string = "none" };
    if (eql(name, "strategy.oca.cancel")) return .{ .string = "cancel" };
    if (eql(name, "strategy.oca.reduce")) return .{ .string = "reduce" };
    if (eql(name, "strategy.commission.percent")) return .{ .string = "percent" };
    if (eql(name, "strategy.commission.cash_per_order")) return .{ .string = "cash_per_order" };
    if (eql(name, "strategy.commission.cash_per_contract")) return .{ .string = "cash_per_contract" };
    if (eql(name, "strategy.avg_price_stock")) return .{ .string = "stock" };
    if (eql(name, "strategy.avg_price_futures")) return .{ .string = "futures" };
    if (eql(name, "strategy.avg_price_inverse")) return .{ .string = "inverse" };
    if (eql(name, "strategy.fixed")) return .{ .string = "fixed" };
    if (eql(name, "strategy.percent_of_equity")) return .{ .string = "percent_of_equity" };

    // Position / book counts
    if (eql(name, "strategy.position_size")) {
        const state = try ensureState(ctx);
        return .{ .float = state.signedPositionSize() };
    }
    if (eql(name, "strategy.position_avg_price")) {
        const state = try ensureState(ctx);
        if (state.position_direction == .flat) return .na;
        return .{ .float = state.entry_price };
    }
    if (eql(name, "strategy.position_entry_name")) {
        const state = try ensureState(ctx);
        return .{ .string = state.position_entry_name };
    }
    if (eql(name, "strategy.opentrades")) {
        const state = try ensureState(ctx);
        return .{ .int = @intCast(state.open_trades.items.len) };
    }
    if (eql(name, "strategy.closedtrades")) {
        const state = try ensureState(ctx);
        return .{ .int = @intCast(state.closed_trades.items.len) };
    }
    if (eql(name, "strategy.closedtrades.first_index")) {
        const state = try ensureState(ctx);
        return .{ .int = state.closedtrades_first_index };
    }
    if (eql(name, "strategy.eventrades")) {
        const state = try ensureState(ctx);
        return .{ .int = state.eventrades };
    }

    // Performance aggregates (E5b)
    if (eql(name, "strategy.netprofit")) {
        const state = try ensureState(ctx);
        return .{ .float = state.netprofit };
    }
    if (eql(name, "strategy.netprofit_percent")) {
        const state = try ensureState(ctx);
        return .{ .float = state.pctOfInitial(state.netprofit) };
    }
    if (eql(name, "strategy.grossprofit")) {
        const state = try ensureState(ctx);
        return .{ .float = state.grossprofit };
    }
    if (eql(name, "strategy.grossprofit_percent")) {
        const state = try ensureState(ctx);
        return .{ .float = state.pctOfInitial(state.grossprofit) };
    }
    if (eql(name, "strategy.grossloss")) {
        const state = try ensureState(ctx);
        return .{ .float = state.grossloss };
    }
    if (eql(name, "strategy.grossloss_percent")) {
        const state = try ensureState(ctx);
        return .{ .float = state.pctOfInitial(state.grossloss) };
    }
    if (eql(name, "strategy.wintrades")) {
        const state = try ensureState(ctx);
        return .{ .int = state.wintrades };
    }
    if (eql(name, "strategy.losstrades")) {
        const state = try ensureState(ctx);
        return .{ .int = state.losstrades };
    }
    if (eql(name, "strategy.avg_trade")) {
        const state = try ensureState(ctx);
        return .{ .float = state.avgTrade() };
    }
    if (eql(name, "strategy.avg_trade_percent")) {
        const state = try ensureState(ctx);
        return .{ .float = state.pctOfInitial(state.avgTrade()) };
    }
    if (eql(name, "strategy.avg_winning_trade")) {
        const state = try ensureState(ctx);
        return .{ .float = state.avgWinningTrade() };
    }
    if (eql(name, "strategy.avg_winning_trade_percent")) {
        const state = try ensureState(ctx);
        return .{ .float = state.pctOfInitial(state.avgWinningTrade()) };
    }
    if (eql(name, "strategy.avg_losing_trade")) {
        const state = try ensureState(ctx);
        return .{ .float = state.avgLosingTrade() };
    }
    if (eql(name, "strategy.avg_losing_trade_percent")) {
        const state = try ensureState(ctx);
        return .{ .float = state.pctOfInitial(state.avgLosingTrade()) };
    }
    if (eql(name, "strategy.openprofit")) {
        const state = try ensureState(ctx);
        return .{ .float = state.openProfit(state.markPrice(ctx)) };
    }
    if (eql(name, "strategy.openprofit_percent")) {
        const state = try ensureState(ctx);
        return .{ .float = state.pctOfInitial(state.openProfit(state.markPrice(ctx))) };
    }
    if (eql(name, "strategy.equity")) {
        const state = try ensureState(ctx);
        return .{ .float = state.equity(state.markPrice(ctx)) };
    }
    if (eql(name, "strategy.cash")) {
        const state = try ensureState(ctx);
        return .{ .float = state.cash(state.markPrice(ctx)) };
    }
    if (eql(name, "strategy.max_drawdown")) {
        const state = try ensureState(ctx);
        _ = state.equity(state.markPrice(ctx));
        return .{ .float = state.max_drawdown };
    }
    if (eql(name, "strategy.max_drawdown_percent")) {
        const state = try ensureState(ctx);
        _ = state.equity(state.markPrice(ctx));
        return .{ .float = state.max_drawdown_percent };
    }
    if (eql(name, "strategy.max_runup")) {
        const state = try ensureState(ctx);
        _ = state.equity(state.markPrice(ctx));
        return .{ .float = state.max_runup };
    }
    if (eql(name, "strategy.max_runup_percent")) {
        const state = try ensureState(ctx);
        _ = state.equity(state.markPrice(ctx));
        return .{ .float = state.max_runup_percent };
    }
    if (eql(name, "strategy.max_contracts_held_all")) {
        const state = try ensureState(ctx);
        return .{ .float = state.max_contracts_held_all };
    }
    if (eql(name, "strategy.max_contracts_held_long")) {
        const state = try ensureState(ctx);
        return .{ .float = state.max_contracts_held_long };
    }
    if (eql(name, "strategy.max_contracts_held_short")) {
        const state = try ensureState(ctx);
        return .{ .float = state.max_contracts_held_short };
    }
    if (eql(name, "strategy.initial_capital")) {
        const state = try ensureState(ctx);
        return .{ .float = state.config.initial_capital };
    }
    if (eql(name, "strategy.account_currency")) {
        const state = try ensureState(ctx);
        return .{ .string = state.config.account_currency };
    }
    if (eql(name, "strategy.leverage")) {
        const state = try ensureState(ctx);
        return .{ .float = state.leverageValue() };
    }
    if (eql(name, "strategy.margin_liquidation_price")) {
        const state = try ensureState(ctx);
        const liq = state.marginLiquidationPrice() orelse return .na;
        return .{ .float = liq };
    }
    if (eql(name, "strategy.default_entry_qty")) return handleDefaultEntryQty(ctx, site);
    if (eql(name, "strategy.convert_to_account") or
        eql(name, "strategy.convert_to_symbol"))
    {
        return handleConvert(site);
    }

    // Open-trade accessors
    if (eql(name, "strategy.opentrades.capital_held")) {
        const state = try ensureState(ctx);
        return .{ .float = state.capitalHeld() };
    }
    if (eql(name, "strategy.opentrades.entry_bar_index")) return openInt(ctx, site, .entry_bar);
    if (eql(name, "strategy.opentrades.entry_time")) return openInt(ctx, site, .entry_time);
    if (eql(name, "strategy.opentrades.entry_price")) return openFloat(ctx, site, .entry_price);
    if (eql(name, "strategy.opentrades.entry_id")) return openString(ctx, site, .entry_id);
    if (eql(name, "strategy.opentrades.entry_comment")) return openString(ctx, site, .entry_comment);
    if (eql(name, "strategy.opentrades.size")) return openFloat(ctx, site, .size);
    if (eql(name, "strategy.opentrades.commission")) return openFloat(ctx, site, .commission);
    if (eql(name, "strategy.opentrades.max_drawdown")) return openFloat(ctx, site, .max_drawdown);
    if (eql(name, "strategy.opentrades.max_runup")) return openFloat(ctx, site, .max_runup);
    if (eql(name, "strategy.opentrades.profit")) {
        const state = try ensureState(ctx);
        const idx = tradeIndex(site);
        if (idx == null or idx.? >= state.open_trades.items.len) return .{ .float = 0.0 };
        const trade = state.open_trades.items[idx.?];
        const mark = state.markPrice(ctx);
        const profit = if (trade.direction == .long)
            (mark - trade.entry_price) * trade.size - trade.commission
        else
            (trade.entry_price - mark) * trade.size - trade.commission;
        return .{ .float = profit };
    }

    // Closed-trade accessors
    if (eql(name, "strategy.closedtrades.entry_bar_index")) return closedInt(ctx, site, .entry_bar);
    if (eql(name, "strategy.closedtrades.entry_time")) return closedInt(ctx, site, .entry_time);
    if (eql(name, "strategy.closedtrades.entry_price")) return closedFloat(ctx, site, .entry_price);
    if (eql(name, "strategy.closedtrades.entry_id")) return closedString(ctx, site, .entry_id);
    if (eql(name, "strategy.closedtrades.entry_comment")) return closedString(ctx, site, .entry_comment);
    if (eql(name, "strategy.closedtrades.exit_bar_index")) return closedInt(ctx, site, .exit_bar);
    if (eql(name, "strategy.closedtrades.exit_time")) return closedInt(ctx, site, .exit_time);
    if (eql(name, "strategy.closedtrades.exit_price")) return closedFloat(ctx, site, .exit_price);
    if (eql(name, "strategy.closedtrades.exit_id")) return closedString(ctx, site, .exit_id);
    if (eql(name, "strategy.closedtrades.exit_comment")) return closedString(ctx, site, .exit_comment);
    if (eql(name, "strategy.closedtrades.profit")) return closedFloat(ctx, site, .profit);
    if (eql(name, "strategy.closedtrades.size")) return closedFloat(ctx, site, .size);
    if (eql(name, "strategy.closedtrades.commission")) return closedFloat(ctx, site, .commission);
    if (eql(name, "strategy.closedtrades.max_drawdown")) return closedFloat(ctx, site, .max_drawdown);
    if (eql(name, "strategy.closedtrades.max_runup")) return closedFloat(ctx, site, .max_runup);

    // A registered name always matches above; keep `na` for safety.
    return .na;
}

// ---------------------------------------------------------------------------
// Effects
// ---------------------------------------------------------------------------

fn handleEntry(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const id_value = site.arg(0, "id");
    const id = if (site.hasArg(0, "id")) try stringOf(ctx, id_value) else "entry";

    const direction_value = if (site.hasArg(1, "direction")) site.arg(1, "direction") else Value{ .string = "long" };
    const direction = normalizeDirection(direction_value);
    const limit_price = optionalPrice(site.arg(3, "limit"));
    const stop_price = optionalPrice(site.arg(4, "stop"));
    const fill_price = limit_price orelse state.markPrice(ctx);

    if (direction == null) {
        try rejectOrder(ctx, id, null, limit_price, stop_price);
        return .na;
    }
    const dir = direction.?;

    var qty: f64 = 0.0;
    if (site.hasArg(2, "qty")) {
        const parsed = parseOrderQty(site.arg(2, "qty"));
        switch (parsed.status) {
            .invalid => {
                try rejectOrder(ctx, id, dir, limit_price, stop_price);
                return .na;
            },
            .missing => qty = state.resolveDefaultEntryQty(fill_price),
            .ok => qty = parsed.value,
        }
    } else {
        qty = state.resolveDefaultEntryQty(fill_price);
    }

    // PYNE gates every entry at placement (market and resting alike), then
    // caps the quantity by `strategy.risk.max_position_size`.
    if (!state.riskAllowsEntry(dir, fill_price, ctx.bar.time)) {
        try rejectOrder(ctx, id, dir, limit_price, stop_price);
        return .na;
    }
    qty = state.capEntryQty(qty, fill_price);
    if (qty <= 0.0 or !std.math.isFinite(qty)) {
        try rejectOrder(ctx, id, dir, limit_price, stop_price);
        return .na;
    }

    const comment = try callComment(ctx, site);
    var max_fill = state.config.default_max_fill_per_bar;
    if (namedValue(site, "max_fill_per_bar")) |v| {
        max_fill = coerceNumber(v, state.config.default_max_fill_per_bar);
    }

    // Resting entry orders (limit/stop) bypass the same-direction gate at
    // placement; PYNE's fill path handles pyramiding.
    if (limit_price != null or stop_price != null) {
        const action: Action = if (dir == .long) .buy else .sell;
        const order_type: OrderType = if (limit_price != null and stop_price != null)
            .stop_limit
        else if (stop_price != null)
            .stop
        else
            .limit;
        try state.putOrder(.{
            .order_id = try state.dupe(id),
            .order_type = order_type,
            .action = action,
            .quantity = qty,
            .limit_price = limit_price,
            .stop_price = stop_price,
            .comment = try state.dupe(comment),
            .max_fill_per_bar = max_fill,
            .is_entry = false,
            .exit_base = try state.dupe(id),
            .placed_bar = barIndex(ctx),
        });
        try recordEvent(
            ctx,
            .order,
            id,
            dir,
            qty,
            limit_price orelse stop_price,
        );
        return .na;
    }

    // Same-direction market entry: PYNE only allows it when pyramiding has
    // room; otherwise it is a silent no-op (no event).
    if (state.position_direction == dir and state.position_size > 0.0) {
        const max_entries = state.config.pyramiding + 1;
        if (state.config.pyramiding > 0 and
            @as(i64, @intCast(state.open_trades.items.len)) < max_entries)
        {
            // allowed: adds a leg at the next bar open
        } else {
            return .na;
        }
    }

    try state.putOrder(.{
        .order_id = try state.dupe(id),
        .order_type = .market,
        .action = if (dir == .long) .buy else .sell,
        .quantity = qty,
        .comment = try state.dupe(comment),
        .max_fill_per_bar = max_fill,
        .is_entry = true,
        .exit_base = try state.dupe(id),
        .placed_bar = barIndex(ctx),
    });
    try recordEvent(ctx, .order, id, dir, qty, null);
    return .na;
}

fn handleExit(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const id_value = site.arg(0, "id");
    const exit_id = if (site.hasArg(0, "id")) try stringOf(ctx, id_value) else "exit";

    var from_entry: ?[]const u8 = null;
    if (site.hasArg(1, "from_entry")) {
        const raw = site.arg(1, "from_entry");
        if (raw != .na) {
            const text = try stringOf(ctx, raw);
            if (text.len != 0) from_entry = text;
        }
    }

    const target_size = state.entryOpenSize(from_entry);
    const raw_qty = site.arg(2, "qty");

    var raw_qty_percent: ?Value = namedValue(site, "qty_percent");
    if (raw_qty_percent == null and site.positional.len > 3) {
        if (hasNamed(site, "qty_percent")) {
            // keyword wins
        } else if (hasNamed(site, "limit") or hasNamed(site, "stop") or
            hasNamed(site, "profit") or hasNamed(site, "loss") or
            hasNamed(site, "trail_price") or hasNamed(site, "trail_points") or
            hasNamed(site, "trail_offset"))
        {
            raw_qty_percent = site.positional[3];
        } else if (site.positional.len == 4 or site.positional.len > 5) {
            raw_qty_percent = site.positional[3];
        }
    }

    const resolved = resolveExitQty(target_size, raw_qty, raw_qty_percent);
    if (resolved.status == .invalid) {
        try rejectOrder(ctx, exit_id, null, null, null);
        return .na;
    }
    const qty = resolved.qty;

    const full_positional = site.positional.len > 5 or
        (raw_qty_percent != null and site.positional.len > 4);

    var limit_raw: ?Value = namedOrNull(site, "limit");
    var stop_raw: ?Value = namedOrNull(site, "stop");
    var profit_raw: ?Value = namedOrNull(site, "profit");
    var loss_raw: ?Value = namedOrNull(site, "loss");

    if (limit_raw == null) {
        if (site.positional.len > 5) {
            limit_raw = positionalOrNull(site, 5);
        } else if (site.positional.len > 3 and raw_qty_percent == null) {
            limit_raw = positionalOrNull(site, 3);
        }
    }
    if (stop_raw == null) {
        if (site.positional.len > 7) {
            stop_raw = positionalOrNull(site, 7);
        } else if (site.positional.len > 4 and raw_qty_percent == null and !full_positional) {
            stop_raw = positionalOrNull(site, 4);
        }
    }
    if (profit_raw == null and full_positional and site.positional.len > 4) {
        profit_raw = positionalOrNull(site, 4);
    }
    if (loss_raw == null and site.positional.len > 6) {
        loss_raw = positionalOrNull(site, 6);
    }

    var limit_p = if (limit_raw) |v| optionalPrice(v) else null;
    var stop_p = if (stop_raw) |v| optionalPrice(v) else null;
    const profit_ticks = if (profit_raw) |v| optionalPrice(v) else null;
    const loss_ticks = if (loss_raw) |v| optionalPrice(v) else null;

    const trail = resolveTrailParams(state, site);
    const has_trail = trail.offset_px != null;

    const comment = try callComment(ctx, site);
    const is_long = state.position_direction == .long;
    const is_flat = state.position_direction == .flat;

    if (!is_flat) {
        const entry_avg = state.exitEntryAvg(from_entry);
        if (limit_p == null) {
            limit_p = state.tickOffsetPrice(profit_ticks, entry_avg, is_long, true);
        }
        if (stop_p == null) {
            stop_p = state.tickOffsetPrice(loss_ticks, entry_avg, is_long, false);
        }
    }

    const action: Action = if (is_long) .sell else .buy;
    const mark = state.markPrice(ctx);
    limit_p = state.roundOrderPrice(limit_p, mark);
    stop_p = state.roundOrderPrice(stop_p, mark);

    try recordEvent(
        ctx,
        .exit,
        exit_id,
        null,
        qty,
        limit_p orelse stop_p orelse (if (has_trail) trail.activation else null),
    );

    if (is_flat or qty <= 0.0) return .na;
    if (from_entry != null and target_size <= 0.0) return .na;

    if (limit_p == null and stop_p == null and !has_trail) {
        const key = try std.fmt.allocPrint(ctx.runAlloc(), "{s}:close", .{exit_id});
        try state.putOrder(.{
            .order_id = key,
            .order_type = .market,
            .action = action,
            .quantity = qty,
            .comment = try state.dupe(comment),
            .from_entry = try state.dupeOpt(from_entry),
            .exit_base = try state.dupe(exit_id),
            .placed_bar = barIndex(ctx),
        });
        try recordEvent(ctx, .order, exit_id, if (action == .buy) .long else .short, qty, null);
        return .na;
    }

    state.removeOrdersWithBase(exit_id);
    const oca_name = try state.dupe(exit_id);
    const comment_owned = try state.dupe(comment);
    const from_owned = try state.dupeOpt(from_entry);
    const base_owned = try state.dupe(exit_id);

    if (limit_p != null and stop_p != null) {
        const lim_id = try std.fmt.allocPrint(ctx.runAlloc(), "{s}:limit", .{exit_id});
        const stop_id = try std.fmt.allocPrint(ctx.runAlloc(), "{s}:stop", .{exit_id});
        try state.putOrder(.{
            .order_id = lim_id,
            .order_type = .limit,
            .action = action,
            .quantity = qty,
            .limit_price = limit_p,
            .comment = comment_owned,
            .oca_name = oca_name,
            .oca_type = .cancel,
            .from_entry = from_owned,
            .exit_base = base_owned,
            .placed_bar = barIndex(ctx),
        });
        try state.putOrder(.{
            .order_id = stop_id,
            .order_type = .stop,
            .action = action,
            .quantity = qty,
            .stop_price = stop_p,
            .comment = comment_owned,
            .oca_name = oca_name,
            .oca_type = .cancel,
            .from_entry = from_owned,
            .exit_base = base_owned,
            .trail_offset = trail.offset_px,
            .trail_activation = trail.activation,
            .trail_active = has_trail and trail.activation == null,
            .placed_bar = barIndex(ctx),
        });
    } else if (limit_p != null and has_trail) {
        const lim_id = try std.fmt.allocPrint(ctx.runAlloc(), "{s}:limit", .{exit_id});
        const trail_id = try std.fmt.allocPrint(ctx.runAlloc(), "{s}:trail", .{exit_id});
        try state.putOrder(.{
            .order_id = lim_id,
            .order_type = .limit,
            .action = action,
            .quantity = qty,
            .limit_price = limit_p,
            .comment = comment_owned,
            .oca_name = oca_name,
            .oca_type = .cancel,
            .from_entry = from_owned,
            .exit_base = base_owned,
            .placed_bar = barIndex(ctx),
        });
        try state.putOrder(.{
            .order_id = trail_id,
            .order_type = .stop,
            .action = action,
            .quantity = qty,
            .stop_price = stop_p,
            .comment = comment_owned,
            .oca_name = oca_name,
            .oca_type = .cancel,
            .from_entry = from_owned,
            .exit_base = base_owned,
            .trail_offset = trail.offset_px,
            .trail_activation = trail.activation,
            .trail_active = trail.activation == null,
            .placed_bar = barIndex(ctx),
        });
    } else if (limit_p != null) {
        try state.putOrder(.{
            .order_id = base_owned,
            .order_type = .limit,
            .action = action,
            .quantity = qty,
            .limit_price = limit_p,
            .comment = comment_owned,
            .from_entry = from_owned,
            .exit_base = base_owned,
            .placed_bar = barIndex(ctx),
        });
    } else if (has_trail) {
        try state.putOrder(.{
            .order_id = base_owned,
            .order_type = .stop,
            .action = action,
            .quantity = qty,
            .stop_price = stop_p,
            .comment = comment_owned,
            .from_entry = from_owned,
            .exit_base = base_owned,
            .trail_offset = trail.offset_px,
            .trail_activation = trail.activation,
            .trail_active = trail.activation == null,
            .placed_bar = barIndex(ctx),
        });
    } else if (stop_p != null) {
        try state.putOrder(.{
            .order_id = base_owned,
            .order_type = .stop,
            .action = action,
            .quantity = qty,
            .stop_price = stop_p,
            .comment = comment_owned,
            .from_entry = from_owned,
            .exit_base = base_owned,
            .placed_bar = barIndex(ctx),
        });
    }

    // Probe older pending orders against this bar (PYNE does this at the end
    // of the exit handler). Orders placed above are on this bar and skip.
    try state.processPendingOrders(ctx);
    return .na;
}

const ExitQty = struct { status: QtyStatus, qty: f64 };

fn resolveExitQty(target_size: f64, raw_qty: Value, raw_qty_percent: ?Value) ExitQty {
    const target = @max(0.0, target_size);
    if (raw_qty_percent) |percent_value| {
        if (optionalPrice(percent_value)) |pct| {
            if (pct <= 0.0) return .{ .status = .ok, .qty = 0.0 };
            const capped = @min(pct, 100.0);
            return .{ .status = .ok, .qty = target * (capped / 100.0) };
        }
    }
    if (raw_qty == .na) return .{ .status = .ok, .qty = target };
    const parsed = parseOrderQty(raw_qty);
    switch (parsed.status) {
        .invalid => return .{ .status = .invalid, .qty = 0.0 },
        .missing => return .{ .status = .ok, .qty = target },
        .ok => return .{ .status = .ok, .qty = @min(parsed.value, target) },
    }
}

const TrailParams = struct { activation: ?f64, offset_px: ?f64 };

/// PYNE `_resolve_trail_params`: `trail_points` (ticks) wins over
/// `trail_offset` (ticks) when both are positive; `trail_price` is the
/// activation level. `na` / `<= 0` distances are ignored.
fn resolveTrailParams(state: *State, site: *const CallSite) TrailParams {
    var activation: ?f64 = null;
    var points: ?f64 = null;
    var offset: ?f64 = null;
    if (namedOrNull(site, "trail_price")) |v| activation = optionalPrice(v);
    if (namedOrNull(site, "trail_points")) |v| points = optionalPrice(v);
    if (namedOrNull(site, "trail_offset")) |v| offset = optionalPrice(v);
    if (site.positional.len > 8) activation = optionalPrice(site.positional[8]);
    if (site.positional.len > 9) points = optionalPrice(site.positional[9]);
    if (site.positional.len > 10) offset = optionalPrice(site.positional[10]);
    const ticks = if (points != null and points.? > 0.0)
        points.?
    else if (offset != null and offset.? > 0.0)
        offset.?
    else
        return .{ .activation = null, .offset_px = null };
    const px = ticks * state.config.mintick;
    return .{
        .activation = activation,
        .offset_px = if (px > 0.0) px else null,
    };
}

// ---------------------------------------------------------------------------
// E5c risk gates
// ---------------------------------------------------------------------------

fn handleRiskAllowEntryIn(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const raw = site.arg(0, "value");
    if (raw == .na) return .na;
    const text = try stringOf(ctx, raw);
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (asciiEqlIgnoreCase(s, "long") or asciiEqlIgnoreCase(s, "strategy.long")) {
        state.allow_entry_in = .long;
    } else if (asciiEqlIgnoreCase(s, "short") or asciiEqlIgnoreCase(s, "strategy.short")) {
        state.allow_entry_in = .short;
    } else {
        // PYNE stores the raw string; only the long/short tokens restrict.
        state.allow_entry_in = .all;
    }
    return .na;
}

fn handleRiskMaxPositionSize(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const raw = site.arg(0, "percent");
    if (raw == .na) return .na;
    const value = optionalPrice(raw) orelse return .na;
    state.max_position_size_percent = value;
    return .na;
}

fn handleRiskMaxIntradayFilledOrders(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    var raw: Value = .na;
    if (namedValue(site, "max_orders")) |v| {
        raw = v;
    } else if (namedValue(site, "value")) |v| {
        raw = v;
    } else if (namedValue(site, "max")) |v| {
        raw = v;
    } else {
        raw = site.arg(0, "");
    }
    if (raw == .na) return .na;
    const n = optionalInt(raw) orelse return .na;
    if (n < 0) return .na;
    state.max_intraday_filled_orders = n;
    return .na;
}

fn handleRiskMaxIntradayLoss(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const raw = site.arg(0, "value");
    if (raw == .na) return .na;
    const value = optionalPrice(raw) orelse return .na;
    if (value < 0.0) return .na;
    const raw_type = site.arg(1, "type");
    var is_cash = false;
    switch (raw_type) {
        .string => |s| is_cash = asciiEqlIgnoreCase(std.mem.trim(u8, s, " \t\r\n"), "cash") or
            asciiEqlIgnoreCase(std.mem.trim(u8, s, " \t\r\n"), "strategy.cash"),
        .color => |s| is_cash = asciiEqlIgnoreCase(std.mem.trim(u8, s, " \t\r\n"), "cash") or
            asciiEqlIgnoreCase(std.mem.trim(u8, s, " \t\r\n"), "strategy.cash"),
        else => {},
    }
    if (is_cash) {
        state.max_intraday_loss_cash = value;
        state.max_intraday_loss = null;
    } else {
        state.max_intraday_loss = value;
        state.max_intraday_loss_cash = null;
    }
    return .na;
}

fn handleRiskMaxDrawdown(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const raw = site.arg(0, "value");
    if (raw == .na) return .na;
    const value = optionalPrice(raw) orelse return .na;
    const raw_type = site.arg(1, "type");
    var is_percent = false;
    switch (raw_type) {
        .string => |s| is_percent = isPercentDrawdownType(s),
        .color => |s| is_percent = isPercentDrawdownType(s),
        else => {},
    }
    if (is_percent) {
        state.max_drawdown_risk_percent = value;
    } else {
        state.max_drawdown_risk = value;
    }
    return .na;
}

fn isPercentDrawdownType(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    return asciiEqlIgnoreCase(s, "percent") or
        asciiEqlIgnoreCase(s, "percentage") or
        asciiEqlIgnoreCase(s, "strategy.percent_of_equity") or
        eql(s, "%");
}

fn handleRiskMaxConsLossDays(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const raw = site.arg(0, "days");
    if (raw == .na) return .na;
    const n = optionalInt(raw) orelse return .na;
    state.max_cons_loss_days = n;
    return .na;
}

fn handleClose(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const id_value = site.arg(0, "id");
    const id = if (site.hasArg(0, "id")) try stringOf(ctx, id_value) else "close";

    var qty = state.position_size;
    const raw_qty = site.arg(1, "qty");
    if (raw_qty != .na) {
        const parsed = parseOrderQty(raw_qty);
        switch (parsed.status) {
            .invalid => {
                try rejectOrder(ctx, id, null, null, null);
                return .na;
            },
            .missing => qty = state.position_size,
            .ok => qty = parsed.value,
        }
    }

    if (state.position_direction != .flat) {
        const key = try std.fmt.allocPrint(ctx.runAlloc(), "{s}:close", .{id});
        try state.putOrder(.{
            .order_id = key,
            .order_type = .market,
            .action = if (state.position_direction == .long) .sell else .buy,
            .quantity = qty,
            .comment = try state.dupe(try callComment(ctx, site)),
            .exit_base = try state.dupe(id),
            .placed_bar = barIndex(ctx),
        });
    }

    try recordEvent(ctx, .close, id, null, qty, null);
    return .na;
}

fn handleCloseAll(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    if (state.position_direction != .flat) {
        try state.putOrder(.{
            .order_id = "close_all",
            .order_type = .market,
            .action = if (state.position_direction == .long) .sell else .buy,
            .quantity = state.position_size,
            .comment = try state.dupe(try callComment(ctx, site)),
            .exit_base = "close_all",
            .placed_bar = barIndex(ctx),
        });
    }
    try recordEvent(ctx, .close, "close_all", null, null, null);
    return .na;
}

fn handleOrder(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const id_value = site.arg(0, "id");
    const id = if (site.hasArg(0, "id")) try stringOf(ctx, id_value) else "order_1";

    const raw_action: Value = if (hasNamed(site, "direction"))
        site.namedArg("direction")
    else if (hasNamed(site, "action"))
        site.namedArg("action")
    else if (site.positional.len > 1)
        site.positional[1]
    else
        Value{ .string = "buy" };

    var action: ?Action = null;
    if (normalizeDirection(raw_action)) |dir| {
        action = if (dir == .long) .buy else .sell;
    } else {
        const text = try stringOf(ctx, raw_action);
        if (asciiEqlIgnoreCase(text, "buy")) {
            action = .buy;
        } else if (asciiEqlIgnoreCase(text, "sell")) {
            action = .sell;
        }
    }
    if (action == null) {
        try rejectOrder(ctx, id, null, null, null);
        return .na;
    }

    var qty: f64 = 1.0;
    if (site.hasArg(2, "qty")) {
        const parsed = parseOrderQty(site.arg(2, "qty"));
        switch (parsed.status) {
            .missing => qty = 1.0,
            .invalid => {
                try rejectOrder(ctx, id, if (action.? == .buy) .long else .short, null, null);
                return .na;
            },
            .ok => {
                if (parsed.value <= 0.0) {
                    try rejectOrder(ctx, id, if (action.? == .buy) .long else .short, null, null);
                    return .na;
                }
                qty = parsed.value;
            },
        }
    }

    const limit_price = optionalPrice(site.arg(3, "limit"));
    const stop_price = optionalPrice(site.arg(4, "stop"));

    var oca_name_value: ?Value = namedOrNull(site, "oca_name");
    if (oca_name_value == null and site.positional.len > 5) oca_name_value = positionalOrNull(site, 5);
    var oca_type_value: ?Value = namedOrNull(site, "oca_type");
    if (oca_type_value == null and site.positional.len > 6) oca_type_value = positionalOrNull(site, 6);
    var comment_value: ?Value = namedOrNull(site, "comment");
    if (comment_value == null and site.positional.len > 7) comment_value = positionalOrNull(site, 7);

    // PYNE heuristic: args[5] that looks like an OCA type is the type, not a
    // group name.
    if (oca_name_value) |value| {
        if (value == .string) {
            const text = std.mem.trim(u8, value.string, " \t\r\n");
            if (asciiEqlIgnoreCase(text, "none") or
                asciiEqlIgnoreCase(text, "cancel") or
                asciiEqlIgnoreCase(text, "reduce"))
            {
                oca_type_value = value;
                oca_name_value = namedValue(site, "oca_name");
                if (namedOrNull(site, "comment") != null) {
                    comment_value = namedValue(site, "comment");
                } else if (site.positional.len > 6) {
                    comment_value = positionalOrNull(site, 6);
                }
            }
        }
    }

    const oca_type = if (oca_type_value) |v| normalizeOcaType(v) else .none;
    var oca_name: ?[]const u8 = null;
    if (oca_name_value) |v| {
        if (v != .na) {
            const text = try stringOf(ctx, v);
            if (!(asciiEqlIgnoreCase(text, "none") or
                asciiEqlIgnoreCase(text, "cancel") or
                asciiEqlIgnoreCase(text, "reduce")))
            {
                oca_name = text;
            }
        }
    }

    const order_type: OrderType = if (limit_price != null and stop_price != null)
        .stop_limit
    else if (stop_price != null)
        .stop
    else if (limit_price != null)
        .limit
    else
        .market;

    const comment = if (comment_value) |v| try stringOf(ctx, v) else "";
    var max_fill = state.config.default_max_fill_per_bar;
    if (namedValue(site, "max_fill_per_bar")) |v| {
        max_fill = coerceNumber(v, state.config.default_max_fill_per_bar);
    }

    try state.putOrder(.{
        .order_id = try state.dupe(id),
        .order_type = order_type,
        .action = action.?,
        .quantity = qty,
        .limit_price = limit_price,
        .stop_price = stop_price,
        .comment = try state.dupe(comment),
        .max_fill_per_bar = max_fill,
        .oca_name = try state.dupeOpt(oca_name),
        .oca_type = oca_type,
        .exit_base = try state.dupe(id),
        .placed_bar = barIndex(ctx),
    });
    try recordEvent(
        ctx,
        .order,
        id,
        if (action.? == .buy) .long else .short,
        qty,
        limit_price orelse stop_price,
    );
    return .na;
}

fn handleCancel(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    const id_value = site.arg(0, "id");
    const id = if (site.hasArg(0, "id")) try stringOf(ctx, id_value) else "order_1";
    _ = state.removeOrder(id);
    try recordEvent(ctx, .cancel, id, null, null, null);
    return .na;
}

fn handleCancelAll(ctx: *Context, site: *const CallSite) EvalError!Value {
    _ = site;
    const state = try ensureState(ctx);
    state.pending_orders.clearRetainingCapacity();
    try recordEvent(ctx, .cancel, "", null, null, null);
    return .na;
}

/// Strict Pine numeric scalar: no numeric-string coercion (PYNE would raise
/// `TypeError` on `str * float`).
fn numericValue(value: Value) ?f64 {
    return switch (value) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| @as(f64, if (b) 1.0 else 0.0),
        else => null,
    };
}

/// PYNE `strategy.default_entry_qty(percent_equity)` is a mock:
/// `risk_free_capital * pct/100 / 100` (it assumes a price of 100). pyne-rust
/// implements documented equity sizing instead; PYNE wins here.
fn handleDefaultEntryQty(ctx: *Context, site: *const CallSite) EvalError!Value {
    const state = try ensureState(ctx);
    var percent: f64 = 100.0;
    if (site.hasArg(0, "percent_equity")) {
        const raw = site.arg(0, "percent_equity");
        if (raw == .na) return .na;
        percent = numericValue(raw) orelse {
            try ctx.addCallDiagnostic(
                site,
                "strategy.default_entry_qty expects a numeric percent_equity",
                .{},
            );
            return .na;
        };
        if (!std.math.isFinite(percent)) return .na;
    }
    return .{ .float = state.config.initial_capital * (percent / 100.0) / 100.0 };
}

/// PYNE `strategy.convert_to_account` / `convert_to_symbol` are identity
/// mocks: `value * 1.0`, default `1.0` when the argument is omitted.
fn handleConvert(site: *const CallSite) Value {
    if (!site.hasArg(0, "value")) return .{ .float = 1.0 };
    const raw = site.arg(0, "value");
    if (raw == .na) return .na;
    const value = numericValue(raw) orelse return .na;
    return .{ .float = value };
}

// ---------------------------------------------------------------------------
// Accessors
// ---------------------------------------------------------------------------

fn tradeIndex(site: *const CallSite) ?usize {
    if (site.positional.len == 0) return 0;
    const value = site.positional[0];
    const idx = switch (value) {
        .na => return null,
        .int => |i| i,
        .float => |f| if (std.math.isFinite(f)) @as(i64, @intFromFloat(@trunc(f))) else return null,
        .bool => |b| @as(i64, if (b) 1 else 0),
        else => return null,
    };
    if (idx < 0) return null;
    return @intCast(idx);
}

const OpenField = enum { entry_bar, entry_time, entry_price, entry_id, entry_comment, size, commission, max_drawdown, max_runup };

fn openInt(ctx: *Context, site: *const CallSite, comptime field: OpenField) EvalError!Value {
    const state = try ensureState(ctx);
    const idx = tradeIndex(site) orelse return .{ .int = 0 };
    if (idx >= state.open_trades.items.len) return .{ .int = 0 };
    const trade = state.open_trades.items[idx];
    return switch (field) {
        .entry_bar => .{ .int = trade.entry_bar },
        .entry_time => .{ .int = trade.entry_time },
        else => .{ .int = 0 },
    };
}

fn openFloat(ctx: *Context, site: *const CallSite, comptime field: OpenField) EvalError!Value {
    const state = try ensureState(ctx);
    const idx = tradeIndex(site) orelse return .{ .float = 0.0 };
    if (idx >= state.open_trades.items.len) return .{ .float = 0.0 };
    const trade = state.open_trades.items[idx];
    return switch (field) {
        .entry_price => .{ .float = trade.entry_price },
        .size => .{ .float = trade.size },
        .commission => .{ .float = trade.commission },
        .max_drawdown => .{ .float = trade.max_drawdown },
        .max_runup => .{ .float = trade.max_runup },
        else => .{ .float = 0.0 },
    };
}

fn openString(ctx: *Context, site: *const CallSite, comptime field: OpenField) EvalError!Value {
    const state = try ensureState(ctx);
    const idx = tradeIndex(site) orelse return .{ .string = "" };
    if (idx >= state.open_trades.items.len) return .{ .string = "" };
    const trade = state.open_trades.items[idx];
    return switch (field) {
        .entry_id => .{ .string = trade.entry_id },
        .entry_comment => .{ .string = trade.entry_comment },
        else => .{ .string = "" },
    };
}

const ClosedField = enum {
    entry_bar,
    entry_time,
    entry_price,
    entry_id,
    entry_comment,
    exit_bar,
    exit_time,
    exit_price,
    exit_id,
    exit_comment,
    profit,
    size,
    commission,
    max_drawdown,
    max_runup,
};

fn closedInt(ctx: *Context, site: *const CallSite, comptime field: ClosedField) EvalError!Value {
    const state = try ensureState(ctx);
    const idx = tradeIndex(site) orelse return .{ .int = 0 };
    if (idx >= state.closed_trades.items.len) return .{ .int = 0 };
    const trade = state.closed_trades.items[idx];
    return switch (field) {
        .entry_bar => .{ .int = trade.entry_bar },
        .entry_time => .{ .int = trade.entry_time },
        .exit_bar => .{ .int = trade.exit_bar },
        .exit_time => .{ .int = trade.exit_time },
        else => .{ .int = 0 },
    };
}

fn closedFloat(ctx: *Context, site: *const CallSite, comptime field: ClosedField) EvalError!Value {
    const state = try ensureState(ctx);
    const idx = tradeIndex(site) orelse return .{ .float = 0.0 };
    if (idx >= state.closed_trades.items.len) return .{ .float = 0.0 };
    const trade = state.closed_trades.items[idx];
    return switch (field) {
        .entry_price => .{ .float = trade.entry_price },
        .exit_price => .{ .float = trade.exit_price },
        .profit => .{ .float = trade.profit },
        .size => .{ .float = trade.size },
        .commission => .{ .float = trade.commission },
        .max_drawdown => .{ .float = trade.max_drawdown },
        .max_runup => .{ .float = trade.max_runup },
        else => .{ .float = 0.0 },
    };
}

fn closedString(ctx: *Context, site: *const CallSite, comptime field: ClosedField) EvalError!Value {
    const state = try ensureState(ctx);
    const idx = tradeIndex(site) orelse return .{ .string = "" };
    if (idx >= state.closed_trades.items.len) return .{ .string = "" };
    const trade = state.closed_trades.items[idx];
    return switch (field) {
        .entry_id => .{ .string = trade.entry_id },
        .entry_comment => .{ .string = trade.entry_comment },
        .exit_id => .{ .string = trade.exit_id },
        .exit_comment => .{ .string = trade.exit_comment },
        else => .{ .string = "" },
    };
}

// ---------------------------------------------------------------------------
// Tests (pure helpers)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "strategy: direction and OCA tokens match PYNE" {
    try testing.expect(normalizeDirection(.{ .string = "strategy.long" }) == .long);
    try testing.expect(normalizeDirection(.{ .string = "long" }) == .long);
    try testing.expect(normalizeDirection(.{ .int = -1 }) == .short);
    try testing.expect(normalizeDirection(.{ .string = "buy" }) == .long);
    try testing.expect(normalizeDirection(.{ .string = "nope" }) == null);
    try testing.expect(normalizeOcaType(.{ .string = "strategy.oca.reduce" }) == .reduce);
    try testing.expect(normalizeOcaType(.{ .string = "cancel" }) == .cancel);
    try testing.expect(normalizeOcaType(.na) == .none);
}

test "strategy: qty parsing is strict" {
    try testing.expectEqual(QtyStatus.missing, parseOrderQty(.na).status);
    try testing.expectEqual(QtyStatus.invalid, parseOrderQty(.{ .float = -1.0 }).status);
    try testing.expectEqual(QtyStatus.invalid, parseOrderQty(.{ .string = "x" }).status);
    try testing.expectEqual(QtyStatus.ok, parseOrderQty(.{ .float = 2.5 }).status);
    try testing.expectEqual(@as(f64, 2.5), parseOrderQty(.{ .float = 2.5 }).value);
}

test "strategy: tick rounding matches PYNE" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const state = State.init(arena.allocator(), .{});
    try testing.expectEqual(@as(f64, 100.01), state.roundTick(100.005, .nearest));
    try testing.expectEqual(@as(f64, 100.01), state.roundTick(100.001, .up));
    try testing.expectEqual(@as(f64, 100.0), state.roundTick(100.009, .down));
}

test "strategy: history offsets read end-of-bar snapshots" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = State.init(arena.allocator(), .{});
    try state.snapshotBarSeries(); // flat
    state.position_direction = .long;
    state.position_size = 2.0;
    state.entry_price = 100.0;
    try state.snapshotBarSeries();
    state.position_direction = .flat;
    state.position_size = 0.0;
    state.entry_price = 0.0;
    try state.snapshotBarSeries();

    try testing.expectEqual(@as(f64, 0.0), state.seriesAt(.position_size, 0).float);
    // Offset 1 is the last end-of-bar snapshot (the flat bar just closed).
    try testing.expectEqual(@as(f64, 0.0), state.seriesAt(.position_size, 1).float);
    try testing.expectEqual(@as(f64, 2.0), state.seriesAt(.position_size, 2).float);
    try testing.expectEqual(@as(f64, 100.0), state.seriesAt(.position_avg_price, 2).float);
    try testing.expect(state.seriesAt(.position_avg_price, 1) == .na);
    try testing.expectEqual(@as(f64, 0.0), state.seriesAt(.closedtrades, 0).float);
}
