// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E8b — `footprint.*` and `volume_row.*` (PYNE `FootprintBuiltinsMixin`).
//!
//! The seventeen registry names implemented here are the exact PYNE 0.7.6
//! spellings: nine `footprint.*` names (`rows`, `get_row_by_price`,
//! `buy_volume`, `sell_volume`, `delta`, `total_volume`, `poc`, `vah`, `val`)
//! and eight `volume_row.*` names (`up_price`, `down_price`, `buy_volume`,
//! `sell_volume`, `delta`, `total_volume`, `has_buy_imbalance`,
//! `has_sell_imbalance`).
//!
//! # Model
//!
//! - `request.footprint(...)` builds the arena-owned [`value_mod.Footprint`]
//!   via [`build`]: the provider's rows are copied verbatim (provider order,
//!   normally ascending prices), the aggregates (`buy_volume`, `sell_volume`,
//!   `delta`, `total_volume`) are summed at construction, and the
//!   `poc`/`vah`/`val` row indices are derived once, also at construction.
//!   Nothing is stored twice; the accessors read the same record.
//! - `footprint.rows` returns a **fresh** mutable array of `.volume_row`
//!   values pointing at the footprint's own rows (PYNE returns `list(rows)`).
//!   Mutating the returned array never mutates the footprint.
//! - `footprint.poc` / `vah` / `val` return the row (a `.volume_row` value),
//!   or `na` when the footprint holds no rows (only reachable by
//!   hand-built records; `request.footprint` maps an empty provider row set
//!   to `na`).
//!
//! # POC / value area derivation (engine-derived, not feed-stored)
//!
//! PYNE's mock feed stamps `is_poc`/`is_vah`/`is_val`/`is_imbalance` flags on
//! each row and stores `poc_row`/`vah_row`/`val_row` on the `Footprint`. The
//! provider seam carries only `(up_price, down_price, buy_volume,
//! sell_volume)`, so this engine derives them instead:
//!
//! - **POC** — the row with the greatest `buy_volume + sell_volume`; ties go
//!   to the lowest-priced row (first in provider order).
//! - **Value area** — rows are taken in descending total-volume order
//!   (stable: equal-volume ties keep provider order, i.e. ascending price)
//!   until their cumulative volume reaches `va_percentage`% of the
//!   footprint's total volume; then `vah` is the highest `up_price` among
//!   the selected rows and `val` the lowest `down_price`. At least one row
//!   is always selected, so a zero-volume footprint yields `poc`/`vah`/`val`
//!   all pointing at the first row instead of `na`.
//!
//! # PYNE quirks preserved
//!
//! - `footprint.get_row_by_price` returns the **first** row (provider order)
//!   whose `min(up, down) <= price <= max(up, down)`, matching PYNE.
//! - `volume_row.delta` is `buy_volume - sell_volume`; `total_volume` is
//!   `buy_volume + sell_volume` (PYNE stores `delta`, derives the rest).
//! - `footprint.rows` on a non-footprint receiver yields one diagnostic plus
//!   `na`, never a crash.
//!
//! # Deliberate divergences (see docs/port/PARITY.md)
//!
//! - **POC/VA are derived** (above), not feed-stored flags; a provider that
//!   disagrees with the derivation is not consulted.
//! - **Imbalances are strict-majority**: `has_buy_imbalance` is true iff
//!   `buy_volume > sell_volume` (and `has_sell_imbalance` the mirror). PYNE
//!   requires the feed-side `is_imbalance` flag *and* a strict majority; the
//!   engine has no such flag, so majority alone decides.
//! - **Wrong receiver** (a non-footprint value to `footprint.*`, a
//!   non-row value to `volume_row.*`) records one diagnostic per call site
//!   and returns `na`. PYNE silently returns `0.0`/`False`/`[]`/`None`.
//! - A non-numeric `price` argument to `footprint.get_row_by_price` yields
//!   `na` (PYNE raises `TypeError`); numeric strings are accepted like
//!   PYNE's `float()`.
//!
//! # Argument passing
//!
//! PYNE's handlers read `args[0]` positionally. The engine reads the
//! receiver positionally first, then falls back to the named argument
//! `fp`/`footprint` (footprint receiver) or `vr`/`volume_row` (volume_row
//! receiver). `footprint.get_row_by_price` reads `price` positionally second,
//! then named `price`.
//!
//! Both evaluator surfaces share [`call`] via `eval.dispatch`; there is no
//! per-surface implementation.

const std = @import("std");
const eval = @import("eval.zig");
const value_mod = @import("value.zig");

const Value = value_mod.Value;
const CallSite = eval.CallSite;
const Context = eval.Context;
const VolumeRow = value_mod.VolumeRow;
const Footprint = value_mod.Footprint;

/// Exact PYNE 0.7.6 registry spellings implemented by E8b. The inventory
/// test, `builtins.registerAll` and the manifest use this list as the single
/// in-code inventory.
pub const registered_names = [_][]const u8{
    // footprint.* (9)
    "footprint.rows",
    "footprint.get_row_by_price",
    "footprint.buy_volume",
    "footprint.sell_volume",
    "footprint.delta",
    "footprint.total_volume",
    "footprint.poc",
    "footprint.vah",
    "footprint.val",
    // volume_row.* (8)
    "volume_row.up_price",
    "volume_row.down_price",
    "volume_row.buy_volume",
    "volume_row.sell_volume",
    "volume_row.delta",
    "volume_row.total_volume",
    "volume_row.has_buy_imbalance",
    "volume_row.has_sell_imbalance",
};

const Handler = *const fn (*Context, *const CallSite) eval.EvalError!Value;

const handlers = std.StaticStringMap(Handler).initComptime(.{
    .{ "footprint.rows", footprintRows },
    .{ "footprint.get_row_by_price", footprintGetRowByPrice },
    .{ "footprint.buy_volume", footprintBuyVolume },
    .{ "footprint.sell_volume", footprintSellVolume },
    .{ "footprint.delta", footprintDelta },
    .{ "footprint.total_volume", footprintTotalVolume },
    .{ "footprint.poc", footprintPoc },
    .{ "footprint.vah", footprintVah },
    .{ "footprint.val", footprintVal },
    .{ "volume_row.up_price", volumeRowUpPrice },
    .{ "volume_row.down_price", volumeRowDownPrice },
    .{ "volume_row.buy_volume", volumeRowBuyVolume },
    .{ "volume_row.sell_volume", volumeRowSellVolume },
    .{ "volume_row.delta", volumeRowDelta },
    .{ "volume_row.total_volume", volumeRowTotalVolume },
    .{ "volume_row.has_buy_imbalance", volumeRowHasBuyImbalance },
    .{ "volume_row.has_sell_imbalance", volumeRowHasSellImbalance },
});

/// Registry adapter: switch on the exact Pine name.
pub fn call(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const handler = handlers.get(call_site.name) orelse return .na;
    return handler(ctx, call_site);
}

// ─────────────────────────────────────────────────────────────────────────
// Construction (called by `request.footprint`)
// ─────────────────────────────────────────────────────────────────────────

/// Build the arena-owned footprint for one bar. `rows` must come from
/// `alloc`; ownership passes to the returned record. Aggregates and the
/// POC/VA indices are computed here, once; nothing else mutates them.
///
/// - Aggregates: `buy_volume`/`sell_volume` are plain sums, `delta` and
///   `total_volume` derive from them.
/// - POC: the greatest `buy_volume + sell_volume`; ties go to the
///   lowest-priced (first) row.
/// - Value area: rows taken in descending total-volume order (stable, so
///   equal-volume rows keep provider/price order) until the running sum
///   reaches `va_percentage`% of the total volume. At least one row is
///   always selected, so a zero-volume footprint still yields a `poc`/`vah`/
///   `val` (all pointing at the first row) instead of `null`. `vah` is the
///   highest `up_price` among the selected rows, `val` the lowest
///   `down_price`.
pub fn build(
    alloc: std.mem.Allocator,
    num_ticks: i64,
    va_percentage: f64,
    rows: []const VolumeRow,
) std.mem.Allocator.Error!*Footprint {
    var buy: f64 = 0;
    var sell: f64 = 0;
    for (rows) |row| {
        buy += row.buy_volume;
        sell += row.sell_volume;
    }

    // POC: strict `>` keeps the first (lowest-priced) row on ties. NaN
    // totals never compare greater, so they never win a tie.
    var poc: ?usize = null;
    var best: f64 = 0;
    for (rows, 0..) |row, i| {
        const total = row.buy_volume + row.sell_volume;
        if (poc == null or total > best) {
            poc = i;
            best = total;
        }
    }

    var vah: ?usize = null;
    var val: ?usize = null;
    if (rows.len != 0) {
        const order = try alloc.alloc(usize, rows.len);
        defer alloc.free(order);
        for (order, 0..) |*slot, i| slot.* = i;
        // Stable descending sort by row total (NaN totals sink to the end).
        std.mem.sort(usize, order, RowTotals{ .rows = rows }, rowTotalDesc);

        const target = (buy + sell) * (va_percentage / 100.0);
        var selected = try alloc.alloc(bool, rows.len);
        defer alloc.free(selected);
        @memset(selected, false);
        var cumulative: f64 = 0;
        for (order) |i| {
            selected[i] = true;
            cumulative += rows[i].buy_volume + rows[i].sell_volume;
            if (cumulative >= target) break;
        }

        for (rows, 0..) |row, i| {
            if (!selected[i]) continue;
            if (vah == null or row.up_price > rows[vah.?].up_price) vah = i;
            if (val == null or row.down_price < rows[val.?].down_price) val = i;
        }
    }

    const fp = try alloc.create(Footprint);
    fp.* = .{
        .num_ticks = num_ticks,
        .va_percentage = va_percentage,
        .rows = rows,
        .buy_volume = buy,
        .sell_volume = sell,
        .delta = buy - sell,
        .total_volume = buy + sell,
        .poc = poc,
        .vah = vah,
        .val = val,
    };
    return fp;
}

const RowTotals = struct { rows: []const VolumeRow };

/// Descending by row total; NaN totals sink below every number. Stability is
/// provided by `std.mem.sort` (block sort), so equal totals keep provider
/// order.
fn rowTotalDesc(ctx: RowTotals, a: usize, b: usize) bool {
    const ta = ctx.rows[a].buy_volume + ctx.rows[a].sell_volume;
    const tb = ctx.rows[b].buy_volume + ctx.rows[b].sell_volume;
    if (std.math.isNan(ta)) return false;
    if (std.math.isNan(tb)) return true;
    return ta > tb;
}

// ─────────────────────────────────────────────────────────────────────────
// Argument helpers
// ─────────────────────────────────────────────────────────────────────────

fn namedArg(call_site: *const CallSite, name: []const u8) ?Value {
    for (call_site.named) |named| {
        if (std.mem.eql(u8, named.name, name)) return named.value;
    }
    return null;
}

/// Receiver of a `footprint.*` call: positional slot 0, then the named
/// `fp` / `footprint` fallbacks (PYNE's handlers read positional only).
fn footprintReceiver(call_site: *const CallSite) Value {
    if (call_site.positional.len > 0) return call_site.positional[0];
    if (namedArg(call_site, "fp")) |v| return v;
    if (namedArg(call_site, "footprint")) |v| return v;
    return .na;
}

/// Receiver of a `volume_row.*` call: positional slot 0, then the named
/// `vr` / `volume_row` fallbacks (PYNE's handlers read positional only).
fn volumeRowReceiver(call_site: *const CallSite) Value {
    if (call_site.positional.len > 0) return call_site.positional[0];
    if (namedArg(call_site, "vr")) |v| return v;
    if (namedArg(call_site, "volume_row")) |v| return v;
    return .na;
}

/// `footprint.get_row_by_price`'s `price` argument: positional slot 1, then
/// the named `price`. Numeric strings are accepted (PYNE's `float()`);
/// anything else is `null` (the handler answers `na`, PYNE would raise).
fn priceArg(call_site: *const CallSite) ?f64 {
    const raw: Value = if (call_site.positional.len > 1)
        call_site.positional[1]
    else if (namedArg(call_site, "price")) |v|
        v
    else
        return null;
    return coerceNumber(raw);
}

/// Python `float(v)` for the narrow set of scalars the engine supports:
/// numbers pass through, bools become 1/0, strings parse (whitespace, sign,
/// fraction, exponent, `inf`/`nan`, case-insensitive). Everything else, and
/// an empty string, is `null`.
fn coerceNumber(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        .string, .color => |s| parsePythonFloat(s),
        else => null,
    };
}

fn parsePythonFloat(raw: []const u8) ?f64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    var buf: [128]u8 = undefined;
    if (s.len > buf.len) return null;
    var n: usize = 0;
    for (s) |c| {
        if (c == '_') continue;
        buf[n] = c;
        n += 1;
    }
    return std.fmt.parseFloat(f64, buf[0..n]) catch null;
}

fn expectFootprint(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*const Footprint {
    switch (v) {
        .footprint => |fp| return fp,
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a footprint, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

fn expectVolumeRow(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*const VolumeRow {
    switch (v) {
        .volume_row => |row| return row,
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a volume_row, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

fn expectFootprintReceiver(ctx: *Context, call_site: *const CallSite) eval.EvalError!?*const Footprint {
    return expectFootprint(ctx, call_site, footprintReceiver(call_site));
}

fn expectVolumeRowReceiver(ctx: *Context, call_site: *const CallSite) eval.EvalError!?*const VolumeRow {
    return expectVolumeRow(ctx, call_site, volumeRowReceiver(call_site));
}

// ─────────────────────────────────────────────────────────────────────────
// footprint.*
// ─────────────────────────────────────────────────────────────────────────

fn footprintRows(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    const alloc = ctx.runAlloc();
    const items = try alloc.alloc(Value, fp.rows.len);
    for (fp.rows, 0..) |*row, i| items[i] = .{ .volume_row = row };
    return .{ .array = try value_mod.Array.fromSlice(alloc, items) };
}

fn footprintGetRowByPrice(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    const price = priceArg(call_site) orelse return .na;
    for (fp.rows) |*row| {
        const lo = @min(row.up_price, row.down_price);
        const hi = @max(row.up_price, row.down_price);
        if (lo <= price and price <= hi) return .{ .volume_row = row };
    }
    return .na;
}

fn footprintBuyVolume(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    return .{ .float = fp.buy_volume };
}

fn footprintSellVolume(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    return .{ .float = fp.sell_volume };
}

fn footprintDelta(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    return .{ .float = fp.delta };
}

fn footprintTotalVolume(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    return .{ .float = fp.total_volume };
}

fn footprintPoc(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    const index = fp.poc orelse return .na;
    return .{ .volume_row = &fp.rows[index] };
}

fn footprintVah(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    const index = fp.vah orelse return .na;
    return .{ .volume_row = &fp.rows[index] };
}

fn footprintVal(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const fp = try expectFootprintReceiver(ctx, call_site) orelse return .na;
    const index = fp.val orelse return .na;
    return .{ .volume_row = &fp.rows[index] };
}

// ─────────────────────────────────────────────────────────────────────────
// volume_row.*
// ─────────────────────────────────────────────────────────────────────────

fn volumeRowUpPrice(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .float = row.up_price };
}

fn volumeRowDownPrice(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .float = row.down_price };
}

fn volumeRowBuyVolume(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .float = row.buy_volume };
}

fn volumeRowSellVolume(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .float = row.sell_volume };
}

fn volumeRowDelta(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .float = row.delta() };
}

fn volumeRowTotalVolume(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .float = row.totalVolume() };
}

fn volumeRowHasBuyImbalance(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .bool = row.hasBuyImbalance() };
}

fn volumeRowHasSellImbalance(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const row = try expectVolumeRowReceiver(ctx, call_site) orelse return .na;
    return .{ .bool = row.hasSellImbalance() };
}

// ─────────────────────────────────────────────────────────────────────────
// Inventory pin
// ─────────────────────────────────────────────────────────────────────────

test "footprint registry inventory is exactly the E8b scope" {
    try std.testing.expectEqual(@as(usize, 17), registered_names.len);
    for (registered_names) |name| {
        try std.testing.expect(handlers.get(name) != null);
    }
}
