// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E9c — bare declarations, plot-family recorders, scalar casts, `time`,
//! `timestamp` and `alertcondition`.
//!
//! PYNE 0.7.6 is the source of truth:
//!
//! - `declarations.py` / `builtins/__init__.py`: `indicator`, `study` (the v4
//!   spelling of `indicator`), `library`, and `strategy`. They accept any
//!   keyword arguments; only `strategy` has observable engine state here
//!   ([`strategy.applyDeclaration`]). They return `na`.
//! - `plotting.py`: `plot`, `plotshape`, `plotchar`, `plotarrow`,
//!   `plotcandle`, `plotbar`, `hline`, `fill`, `bgcolor`, `barcolor`.
//!   Record-only; nothing is rendered. `plot*`/`hline` return an int handle
//!   (the plot-column index), `fill`/`bgcolor`/`barcolor` return `na`.
//! - `numeric.py`: `int`, `float`, `bool` casts.
//! - `drawing.py`: `line`, `label`, `table` are identity type casts
//!   (`line(na)` → `na`); `box` lives beside `fixnan`/`tickerid` in
//!   `legacy.zig` because it has no namespaced target either.
//! - `utility.py`: `time(timeframe?, …)` returns the chart bar open or the
//!   UTC fixed-width bucket start of a coarser timeframe (PYNE
//!   `_eval_time_call`: fixed-width buckets for *every* frame, no calendar
//!   D/W/M path); `timestamp(…)` returns epoch seconds (this engine's
//!   unit, not PYNE's milliseconds).
//! - `alerts.py`: `alertcondition(condition, title, message)` records a
//!   host alert when the condition is true.
//!
//! Documented divergences (see `docs/port/PARITY.md`):
//!
//! - `timestamp` accepts the component and common date-string forms, with
//!   fixed-offset timezones only (no IANA database), and returns epoch
//!   **seconds** like every other engine time value.
//! - `time` applies UTC fixed-width buckets for intraday, D/W/M and every
//!   other coarser frame alike (no calendar-aware buckets — PYNE
//!   `_eval_time_call` uses `timeframe_bucket_ms` throughout).
//!   Session/timezone arguments are accepted and ignored (PYNE also does
//!   not apply them).
//! - Declaration metadata is not exposed on `EvalOutput`; only the
//!   `strategy()` settings are observable (through the ledger). Re-declaring
//!   the same script every bar is a no-op.

const std = @import("std");
const ast = @import("ast.zig");
const eval = @import("eval.zig");
const request = @import("request.zig");
const strategy = @import("strategy.zig");
const time_intrinsics = @import("time_intrinsics.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Context = eval.Context;
pub const CallSite = eval.CallSite;
pub const EvalError = eval.EvalError;

/// The 23 bare names this module implements. `box`, `fixnan` and
/// `tickerid` are in `legacy.zig`.
pub const names = [_][]const u8{
    "alertcondition",
    "barcolor",
    "bgcolor",
    "bool",
    "fill",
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
    "time",
    "timestamp",
};

pub fn call(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    const name = call_site.name;
    if (std.mem.eql(u8, name, "plot")) return plot(ctx, call_site, .plot);
    if (std.mem.eql(u8, name, "plotshape")) return plot(ctx, call_site, .plotshape);
    if (std.mem.eql(u8, name, "plotchar")) return plot(ctx, call_site, .plotchar);
    if (std.mem.eql(u8, name, "plotarrow")) return plot(ctx, call_site, .plotarrow);
    if (std.mem.eql(u8, name, "plotcandle")) return plot(ctx, call_site, .plotcandle);
    if (std.mem.eql(u8, name, "plotbar")) return plot(ctx, call_site, .plotbar);
    if (std.mem.eql(u8, name, "hline")) return plot(ctx, call_site, .hline);
    if (std.mem.eql(u8, name, "fill")) return fill(ctx, call_site);
    if (std.mem.eql(u8, name, "bgcolor")) return colorBand(ctx, call_site, .bgcolor);
    if (std.mem.eql(u8, name, "barcolor")) return colorBand(ctx, call_site, .barcolor);
    if (std.mem.eql(u8, name, "alertcondition")) return alertCondition(ctx, call_site);
    if (std.mem.eql(u8, name, "int")) return castInt(ctx, call_site);
    if (std.mem.eql(u8, name, "float")) return castFloat(ctx, call_site);
    if (std.mem.eql(u8, name, "bool")) return castBool(ctx, call_site);
    if (std.mem.eql(u8, name, "line") or std.mem.eql(u8, name, "label") or std.mem.eql(u8, name, "table")) {
        // PYNE `_handle_type_cast`: `args[0] if args else None` — an
        // identity cast with no arity diagnostic, whatever the extra args.
        return if (call_site.positional.len > 0) call_site.positional[0] else .na;
    }
    if (std.mem.eql(u8, name, "indicator") or std.mem.eql(u8, name, "study") or
        std.mem.eql(u8, name, "library"))
    {
        // PYNE stores the declaration; the engine has no public declaration
        // record. Accept every shape and return `na`.
        return .na;
    }
    if (std.mem.eql(u8, name, "strategy")) {
        const state = try ctx.ensureStrategy();
        try strategy.applyDeclaration(ctx, state, call_site);
        return .na;
    }
    if (std.mem.eql(u8, name, "time")) return timeCall(ctx, call_site);
    if (std.mem.eql(u8, name, "timestamp")) return timestampCall(ctx, call_site);
    return fail(ctx, call_site, "unknown declaration builtin `{s}`", .{name});
}

// ---------------------------------------------------------------------------
// Plot family
// ---------------------------------------------------------------------------

const PlotKind = enum { plot, plotshape, plotchar, plotarrow, plotcandle, plotbar, hline };

/// PYNE's capture-time title defaults (the per-handler literal defaults in
/// `plotting.py`). `plot` captures `_EMPTY`: the omission is itself data, and
/// the host packer turns it into `plot_<index>` (`_pack_interpret_plot_columns`
/// in `runtime/host.py`). `DEFAULT_VISUAL_TITLES` applies to the compile path,
/// not this capture.
fn defaultTitle(kind: PlotKind) []const u8 {
    return switch (kind) {
        .plot => "",
        .plotshape => "shape",
        .plotchar => "char",
        .plotarrow => "arrow",
        .plotcandle => "candles",
        .plotbar => "bars",
        .hline => "hline",
    };
}

/// Per-kind wire metadata, mirroring the oracle's `_capture_plot` /
/// `_register_ohlc_site` columns: the `color=` argument slot, the `linewidth`
/// slot (`plot` and `hline` only — every other family captures 1), and the
/// `style` value (families with a constant style never read a style argument;
/// `plot` reads slot 4 and `plotshape` slot 2, both defaulting like PYNE).
fn plotMeta(kind: PlotKind, call_site: *const CallSite) eval.PlotMeta {
    return switch (kind) {
        .plot => .{
            .kind = "plot",
            .color = call_site.arg(2, "color"),
            .linewidth = lineWidthOf(call_site.arg(3, "linewidth")),
            .style = styleText(call_site.arg(4, "style"), ""),
        },
        .plotshape => .{
            .kind = "plotshape",
            .color = call_site.arg(4, "color"),
            .style = styleText(call_site.arg(2, "style"), "shape"),
        },
        .plotchar => .{
            .kind = "plotchar",
            .color = call_site.arg(4, "color"),
            .style = "char",
        },
        .plotarrow => .{
            .kind = "plotarrow",
            .color = call_site.arg(2, "color"),
            .style = "arrow",
        },
        .plotcandle => .{
            .kind = "plotcandle",
            .color = call_site.arg(5, "color"),
            .style = "candles",
        },
        .plotbar => .{
            .kind = "plotbar",
            .color = call_site.arg(5, "color"),
            .style = "bars",
        },
        .hline => .{
            .kind = "hline",
            .color = call_site.arg(2, "color"),
            .linewidth = lineWidthOf(call_site.arg(4, "linewidth")),
        },
    };
}

/// PYNE `_as_int(v, 1)` for the wire `linewidth`: ints pass through, bools
/// widen to 0/1, floats truncate (NaN falls back to 1), numeric strings parse,
/// everything else is 1.
fn lineWidthOf(v: Value) i64 {
    return switch (v) {
        .na => 1,
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| blk: {
            if (std.math.isNan(f) or !std.math.isFinite(f)) break :blk 1;
            if (f < @as(f64, @floatFromInt(std.math.minInt(i64))) or
                f >= @as(f64, @floatFromInt(std.math.maxInt(i64))))
            {
                break :blk 1;
            }
            break :blk @intFromFloat(@trunc(f));
        },
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch 1,
        else => 1,
    };
}

/// PYNE `_as_str(v, default)` for the wire `style`: strings pass through,
/// `na` (and anything the engine cannot stringify) takes the default.
fn styleText(v: Value, default: []const u8) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => default,
    };
}

fn plot(ctx: *Context, call_site: *const CallSite, kind: PlotKind) EvalError!Value {
    const value: Value = switch (kind) {
        .plot, .plotshape, .plotchar, .plotarrow => call_site.arg(0, "series"),
        // PYNE `_builtin_hline`: `price` defaults to `0.0` (an explicit `na`
        // also selects the default via `_kw`'s `None` check).
        .hline => blk: {
            const price = call_site.arg(0, "price");
            break :blk if (price == .na) .{ .float = 0.0 } else price;
        },
        .plotcandle, .plotbar => blk: {
            // PYNE `_builtin_plotcandle`/`_builtin_plotbar`: every OHLC slot
            // defaults to `None`; a missing argument records `na`, it is not
            // an arity error. Both positional and keyword forms are accepted.
            const tuple = try ctx.runAlloc().alloc(Value, 4);
            tuple[0] = try (call_site.arg(0, "open")).clone(ctx.runAlloc());
            tuple[1] = try (call_site.arg(1, "high")).clone(ctx.runAlloc());
            tuple[2] = try (call_site.arg(2, "low")).clone(ctx.runAlloc());
            tuple[3] = try (call_site.arg(3, "close")).clone(ctx.runAlloc());
            break :blk .{ .tuple = tuple };
        },
    };
    const title = try titleOf(ctx, call_site, switch (kind) {
        .plot => 1,
        .plotshape => 1,
        .plotchar => 1,
        .plotarrow => 1,
        .plotcandle => 4,
        .plotbar => 4,
        .hline => 1,
    }, defaultTitle(kind));
    const index = try ctx.addPlotValueMeta(call_site.id, title, value, plotMeta(kind, call_site));
    return .{ .int = @intCast(index) };
}

fn fill(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    const plot1_value = call_site.arg(0, "plot1");
    const plot2_value = call_site.arg(1, "plot2");
    if (plot1_value == .na or plot2_value == .na) {
        return fail(ctx, call_site, "fill() requires plot1 and plot2", .{});
    }
    const plot1 = try textOf(ctx.runAlloc(), plot1_value);
    const plot2 = try textOf(ctx.runAlloc(), plot2_value);
    try ctx.addFill(.{
        .plot1 = plot1,
        .plot2 = plot2,
        .color = call_site.arg(2, "color"),
        .title = try titleOf(ctx, call_site, 3, "fill"),
        .bar_index = ctx.bar_index,
    });
    return .na;
}

const ColorBandKind = enum { bgcolor, barcolor };

fn colorBand(ctx: *Context, call_site: *const CallSite, kind: ColorBandKind) EvalError!Value {
    const value = call_site.arg(0, "color");
    const title = switch (kind) {
        // PYNE `_builtin_bgcolor`: `title` is keyword-first; the 2nd
        // positional is a title only when it is a **string**. A numeric
        // `offset` must not leak into the series key.
        .bgcolor => try titleOf(ctx, call_site, 1, "bgcolor"),
        // PYNE `_builtin_barcolor`: `title` is keyword-only; the 2nd
        // positional is `offset`, never a title.
        .barcolor => try namedTitleOf(ctx, call_site, "barcolor"),
    };
    const meta: eval.PlotMeta = switch (kind) {
        .bgcolor => .{ .kind = "bgcolor", .color = value, .style = "bgcolor" },
        .barcolor => .{ .kind = "barcolor", .color = value, .style = "barcolor" },
    };
    _ = try ctx.addPlotValueMeta(call_site.id, title, value, meta);
    return .na;
}

/// `title=` keyword only; `na`/absent selects `fallback` (PYNE `_kw` treats
/// an explicit `None` as omitted).
fn namedTitleOf(ctx: *Context, call_site: *const CallSite, fallback: []const u8) EvalError![]const u8 {
    const named = call_site.namedArg("title");
    if (named != .na) return textOf(ctx.runAlloc(), named);
    return fallback;
}

fn titleOf(ctx: *Context, call_site: *const CallSite, positional: usize, fallback: []const u8) EvalError![]const u8 {
    const named = call_site.namedArg("title");
    if (named != .na) return textOf(ctx.runAlloc(), named);
    if (positional < call_site.positional.len) {
        const value = call_site.positional[positional];
        if (value == .string) return value.string;
    }
    return fallback;
}

// ---------------------------------------------------------------------------
// alertcondition
// ---------------------------------------------------------------------------

fn alertCondition(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    if (!call_site.hasArg(0, "condition")) {
        return fail(ctx, call_site, "alertcondition() requires at least a condition argument", .{});
    }
    const condition = call_site.arg(0, "condition");
    // PYNE defaults both title and message to "Alert"; an explicit `na` also
    // selects the default. The title is part of the fired record (and of the
    // once-per-bar key, `_alert_fire_bars`).
    const title = try alertTextOf(ctx, call_site, 1, "title");
    const message = try alertTextOf(ctx, call_site, 2, "message");
    if (!condition.truthy()) return .na;
    if (!try ctx.shouldFireAlert(.alertcondition, title, message, "once_per_bar")) return .na;
    try ctx.addAlert(.{
        .kind = .alertcondition,
        .bar_index = ctx.bar_index,
        .title = title,
        .message = message,
        .freq = "once_per_bar",
    });
    return .na;
}

/// `alertcondition` text slot: keyword first, then the positional slot,
/// stringified with PYNE `str()`; `na`/absent is the `"Alert"` default.
fn alertTextOf(ctx: *Context, call_site: *const CallSite, positional: usize, name: []const u8) EvalError![]const u8 {
    const named = call_site.namedArg(name);
    if (named != .na) return textOf(ctx.runAlloc(), named);
    if (positional < call_site.positional.len) {
        const value = call_site.positional[positional];
        if (value != .na) return textOf(ctx.runAlloc(), value);
    }
    return "Alert";
}

// ---------------------------------------------------------------------------
// Casts
// ---------------------------------------------------------------------------

fn castInt(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call_site, 1, 1)) return .na;
    return switch (call_site.positional[0]) {
        .na => .na,
        .int => |i| .{ .int = i },
        .bool => |b| .{ .int = if (b) 1 else 0 },
        .float => |f| intFromFloat(ctx, call_site, f),
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            const f = std.fmt.parseFloat(f64, trimmed) catch break :blk .na;
            break :blk intFromFloat(ctx, call_site, f);
        },
        else => .na,
    };
}

/// Shared tail of the `int` cast: truncate toward zero, range-check against
/// i64. NaN is the `na` value (silent); ±inf or an out-of-range finite value
/// is an overflow diagnostic + `na` (PYNE raises; the engine records and
/// continues).
fn intFromFloat(ctx: *Context, call_site: *const CallSite, f: f64) EvalError!Value {
    if (std.math.isNan(f)) return .na;
    const t = @trunc(f);
    // 2^63 is exactly representable; i64 min is too. trunc never grows the
    // magnitude, so `t` is in range iff the check passes.
    if (!std.math.isFinite(t) or t >= 9223372036854775808.0 or t < -9223372036854775808.0) {
        return fail(ctx, call_site, "int() argument is out of range", .{});
    }
    return .{ .int = @intFromFloat(t) };
}

fn castFloat(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call_site, 1, 1)) return .na;
    return switch (call_site.positional[0]) {
        .na => .na,
        .float => |f| .{ .float = f },
        .bool => |b| .{ .float = if (b) 1.0 else 0.0 },
        .int => |i| .{ .float = @floatFromInt(i) },
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            const f = std.fmt.parseFloat(f64, trimmed) catch {
                return fail(ctx, call_site, "Cannot convert '{s}' to float", .{s});
            };
            break :blk .{ .float = f };
        },
        else => .na,
    };
}

fn castBool(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call_site, 1, 1)) return .na;
    return switch (call_site.positional[0]) {
        .na => .{ .bool = false },
        .bool => |b| .{ .bool = b },
        .int => |i| .{ .bool = i != 0 },
        .float => |f| .{ .bool = f != 0.0 },
        // PYNE `bool(str)`: `value.lower() in {"true", "yes", "1"}` — no trim.
        .string => |s| .{ .bool = std.ascii.eqlIgnoreCase(s, "true") or
            std.ascii.eqlIgnoreCase(s, "yes") or
            std.mem.eql(u8, s, "1") },
        // Colors are objects in PYNE with no __bool__/__len__: always truthy.
        .color => .{ .bool = true },
        .tuple => |t| .{ .bool = t.len != 0 },
        .array => |a| .{ .bool = a.len() != 0 },
        // Map/Matrix and drawing handles have no __bool__ either: truthy.
        else => .{ .bool = true },
    };
}

// ---------------------------------------------------------------------------
// time / timestamp
// ---------------------------------------------------------------------------

fn timeCall(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    const supplied = call_site.hasArg(0, "timeframe");
    if (!supplied) return .{ .int = ctx.bar.time };
    const tf_value = call_site.arg(0, "timeframe");
    if (tf_value == .na) {
        return fail(ctx, call_site, "time() cannot use timeframe 'na'", .{});
    }
    const tf = switch (tf_value) {
        .string => |s| std.mem.trim(u8, s, " \t\r\n"),
        .int => |i| try std.fmt.allocPrint(ctx.runAlloc(), "{d}", .{i}),
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk "";
            if (f == @trunc(f)) break :blk try std.fmt.allocPrint(ctx.runAlloc(), "{d}", .{@as(i64, @intFromFloat(f))});
            break :blk try std.fmt.allocPrint(ctx.runAlloc(), "{d}", .{f});
        },
        .bool => |b| if (b) "true" else "false",
        else => "",
    };
    if (tf.len == 0) return .{ .int = ctx.bar.time };

    const chart_tf = if (ctx.options.chart_timeframe.len != 0) ctx.options.chart_timeframe else "D";
    if (request.timeframesEquivalent(tf, chart_tf)) return .{ .int = ctx.bar.time };

    const tf_seconds = request.timeframeSeconds(tf) orelse {
        return fail(ctx, call_site, "timeframe '{s}' is not supported", .{tf});
    };
    const chart_seconds = request.timeframeSeconds(chart_tf) orelse 86_400;
    if (tf_seconds < chart_seconds) {
        return fail(ctx, call_site, "timeframe '{s}' is finer than the chart timeframe", .{tf});
    }
    // PYNE `_eval_time_call`: a coarser timeframe returns the fixed-width UTC
    // bucket start, for every frame including D/W/M (not a calendar month).
    if (tf_seconds <= 0) return .na;
    return .{ .int = bucketStart(ctx.bar.time, tf_seconds) };
}

/// UTC fixed-width bucket start for `t` (epoch seconds) under a frame of
/// `tf_seconds` width. PYNE `_eval_time_call` / `timeframe_bucket_ms`:
/// epoch-aligned floor buckets for every frame — no calendar alignment.
fn bucketStart(t: i64, tf_seconds: i64) i64 {
    return @divFloor(t, tf_seconds) * tf_seconds;
}

fn timestampCall(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    const args = call_site.positional;
    if (args.len == 0) return fail(ctx, call_site, "timestamp() requires at least one argument", .{});
    if (args.len == 1) {
        switch (args[0]) {
            .na => return .na,
            .int => |i| return .{ .int = i },
            .float => |f| if (std.math.isFinite(f)) return .{ .int = @intFromFloat(@trunc(f)) } else return .na,
            .bool => |b| return .{ .int = if (b) 1 else 0 },
            .string => |s| return parseTimestampString(ctx, call_site, s, 0),
            else => return .na,
        }
    }

    var offset_seconds: i64 = 0;
    var start: usize = 0;
    if (args[0] == .string) {
        const s = args[0].string;
        if (looksLikeTimezone(s)) {
            offset_seconds = parseTimezoneOffset(s) orelse 0;
            start = 1;
        } else {
            return parseTimestampString(ctx, call_site, s, 0);
        }
    }
    if (args.len - start < 3) {
        return fail(ctx, call_site, "timestamp() requires year, month, day", .{});
    }
    const year = try componentInt(args[start]);
    const month = try componentInt(args[start + 1]);
    const day = try componentInt(args[start + 2]);
    if (year == null or month == null or day == null) return .na;
    const hour = if (args.len > start + 3) try componentInt(args[start + 3]) else 0;
    const minute = if (args.len > start + 4) try componentInt(args[start + 4]) else 0;
    const second = if (args.len > start + 5) try componentInt(args[start + 5]) else 0;
    return .{ .int = componentsToEpoch(
        year.?,
        month.?,
        day.?,
        hour orelse 0,
        minute orelse 0,
        second orelse 0,
        offset_seconds,
    ) };
}

fn componentInt(v: Value) EvalError!?i64 {
    return switch (v) {
        .na => null,
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| if (std.math.isFinite(f)) @as(i64, @intFromFloat(@trunc(f))) else null,
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch null,
        else => null,
    };
}

fn componentsToEpoch(year_in: i64, month_in: i64, day: i64, hour: i64, minute: i64, second: i64, offset: i64) i64 {
    var year = year_in;
    var month = month_in;
    if (month == 0) {
        month = 1;
    } else if (month < 1 or month > 12) {
        const m0 = month - 1;
        year += @divFloor(m0, 12);
        month = @mod(m0, 12) + 1;
    }
    year = std.math.clamp(year, 1, 9999);
    const days = time_intrinsics.daysFromCivil(year, month, 1);
    return days * 86_400 + (day - 1) * 86_400 + hour * 3_600 + minute * 60 + second - offset;
}

fn parseTimestampString(ctx: *Context, call_site: *const CallSite, raw: []const u8, offset: i64) EvalError!Value {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return fail(ctx, call_site, "timestamp() could not parse date string", .{});

    var body = s;
    var tz_offset = offset;
    if (findTimezoneSuffix(s)) |suffix| {
        tz_offset = parseTimezoneOffset(suffix) orelse tz_offset;
        body = std.mem.trimEnd(u8, s[0 .. s.len - suffix.len], " \t\r\n");
    }

    // ISO date / date-time.
    if (parseIso(body)) |parts| {
        return .{ .int = componentsToEpoch(parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second, tz_offset) };
    }
    // Month-name forms: "Dec 01 2021 23:59:59", "01 Dec 2021", "2021 Dec 01".
    if (parseMonthName(body)) |parts| {
        return .{ .int = componentsToEpoch(parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second, tz_offset) };
    }
    return fail(ctx, call_site, "timestamp() could not parse date string '{s}'", .{s});
}

const DateParts = struct { year: i64, month: i64, day: i64, hour: i64 = 0, minute: i64 = 0, second: i64 = 0 };

fn parseIso(body: []const u8) ?DateParts {
    var date_part = body;
    var time_part: []const u8 = "";
    if (std.mem.indexOfAny(u8, body, "T ")) |sep| {
        date_part = body[0..sep];
        time_part = std.mem.trim(u8, body[sep + 1 ..], " \t");
    }
    var it = std.mem.splitScalar(u8, date_part, '-');
    const ys = it.next() orelse return null;
    const ms = it.next() orelse return null;
    const ds = it.next() orelse return null;
    if (it.next() != null) return null;
    const year = std.fmt.parseInt(i64, ys, 10) catch return null;
    const month = std.fmt.parseInt(i64, ms, 10) catch return null;
    const day = std.fmt.parseInt(i64, ds, 10) catch return null;
    var parts = DateParts{ .year = year, .month = month, .day = day };
    if (time_part.len != 0) {
        var tit = std.mem.splitScalar(u8, time_part, ':');
        const hs = tit.next() orelse return null;
        const mins = tit.next() orelse "0";
        const secs = tit.next() orelse "0";
        parts.hour = std.fmt.parseInt(i64, hs, 10) catch return null;
        parts.minute = std.fmt.parseInt(i64, mins, 10) catch return null;
        parts.second = std.fmt.parseInt(i64, secs, 10) catch return null;
    }
    return parts;
}

const month_names = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };

fn parseMonthName(body: []const u8) ?DateParts {
    var tokens: [6][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, body, " ,\t");
    while (it.next()) |token| {
        if (n == tokens.len) return null;
        tokens[n] = token;
        n += 1;
    }
    if (n < 3) return null;
    var month: ?i64 = null;
    var nums: [3]i64 = .{ 0, 0, 0 };
    var num_count: usize = 0;
    var year: ?i64 = null;
    var day: ?i64 = null;
    for (tokens[0..n]) |token| {
        const lower = token[0..@min(token.len, 3)];
        if (month == null) {
            for (month_names, 1..) |name, i| {
                if (std.ascii.eqlIgnoreCase(lower, name)) {
                    month = @intCast(i);
                    break;
                }
            }
        }
        if (std.fmt.parseInt(i64, token, 10) catch null) |num| {
            if (num_count < 3) {
                nums[num_count] = num;
                num_count += 1;
            }
        }
    }
    if (month == null) return null;
    // The first numeric token is the day when it precedes the month name, the
    // year when it is four digits. A trailing HH:MM:SS token is separate.
    for (nums[0..num_count]) |num| {
        if (year == null and (num >= 1000 or (day != null and num <= 31))) {
            year = num;
        } else if (day == null and num >= 1 and num <= 31) {
            day = num;
        } else if (year == null) {
            year = num;
        }
    }
    if (year == null or day == null) return null;
    var parts = DateParts{ .year = year.?, .month = month.?, .day = day.? };
    for (tokens[0..n]) |token| {
        if (std.mem.indexOfScalar(u8, token, ':') != null) {
            var tit = std.mem.splitScalar(u8, token, ':');
            const hs = tit.next() orelse return parts;
            const mins = tit.next() orelse "0";
            const secs = tit.next() orelse "0";
            parts.hour = std.fmt.parseInt(i64, hs, 10) catch return parts;
            parts.minute = std.fmt.parseInt(i64, mins, 10) catch return parts;
            parts.second = std.fmt.parseInt(i64, secs, 10) catch return parts;
            break;
        }
    }
    return parts;
}

fn looksLikeTimezone(s: []const u8) bool {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "UTC") or std.ascii.eqlIgnoreCase(t, "GMT") or std.ascii.eqlIgnoreCase(t, "Z")) return true;
    if (t.len > 0 and (t[0] == '+' or t[0] == '-')) return true;
    if (std.ascii.startsWithIgnoreCase(t, "UTC") or std.ascii.startsWithIgnoreCase(t, "GMT")) return true;
    return false;
}

fn findTimezoneSuffix(s: []const u8) ?[]const u8 {
    var i = s.len;
    while (i > 0) : (i -= 1) {
        if (s[i - 1] == ' ' or s[i - 1] == '\t') {
            const candidate = std.mem.trim(u8, s[i..], " \t\r\n");
            if (looksLikeTimezone(candidate)) return candidate;
        }
    }
    return null;
}

fn parseTimezoneOffset(raw: []const u8) ?i64 {
    var t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(t, "UTC") or std.ascii.eqlIgnoreCase(t, "GMT") or std.ascii.eqlIgnoreCase(t, "Z")) return 0;
    if (std.ascii.startsWithIgnoreCase(t, "UTC")) t = t[3..];
    if (std.ascii.startsWithIgnoreCase(t, "GMT")) t = t[3..];
    t = std.mem.trim(u8, t, " \t\r\n");
    if (t.len == 0) return 0;
    var sign: i64 = 1;
    if (t[0] == '+') {
        t = t[1..];
    } else if (t[0] == '-') {
        sign = -1;
        t = t[1..];
    }
    t = std.mem.trim(u8, t, " \t\r\n");
    if (t.len == 0) return 0;
    var hours: i64 = 0;
    var minutes: i64 = 0;
    if (std.mem.indexOfScalar(u8, t, ':')) |colon| {
        hours = std.fmt.parseInt(i64, t[0..colon], 10) catch return null;
        minutes = std.fmt.parseInt(i64, t[colon + 1 ..], 10) catch return null;
    } else if (t.len <= 2) {
        hours = std.fmt.parseInt(i64, t, 10) catch return null;
    } else if (t.len == 3) {
        hours = std.fmt.parseInt(i64, t[0..1], 10) catch return null;
        minutes = std.fmt.parseInt(i64, t[1..3], 10) catch return null;
    } else {
        hours = std.fmt.parseInt(i64, t[0 .. t.len - 2], 10) catch return null;
        minutes = std.fmt.parseInt(i64, t[t.len - 2 ..], 10) catch return null;
    }
    return sign * (hours * 3_600 + minutes * 60);
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn expectArity(ctx: *Context, call_site: *const CallSite, min: usize, max: usize) EvalError!bool {
    const n = call_site.positional.len;
    if (n >= min and n <= max) return true;
    if (min == max) {
        try ctx.addCallDiagnostic(call_site, "{s} takes exactly {d} argument(s), got {d}", .{ call_site.name, min, n });
    } else {
        try ctx.addCallDiagnostic(call_site, "{s} takes {d}-{d} arguments, got {d}", .{ call_site.name, min, max, n });
    }
    return false;
}

fn fail(ctx: *Context, call_site: *const CallSite, comptime fmt: []const u8, args: anytype) EvalError!Value {
    try ctx.addCallDiagnostic(call_site, fmt, args);
    return .na;
}

fn textOf(alloc: std.mem.Allocator, v: Value) EvalError![]const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    try appendText(&buf, alloc, v);
    return buf.toOwnedSlice(alloc);
}

fn appendText(buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: Value) EvalError!void {
    switch (v) {
        .na => try buf.appendSlice(alloc, "na"),
        .int => |i| try buf.print(alloc, "{d}", .{i}),
        .float => |f| {
            var tmp: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&tmp, "{d}", .{f}) catch "nan";
            try buf.appendSlice(alloc, text);
        },
        .bool => |b| try buf.appendSlice(alloc, if (b) "true" else "false"),
        .string => |s| try buf.appendSlice(alloc, s),
        .color => |s| try buf.appendSlice(alloc, s),
        else => try buf.appendSlice(alloc, "na"),
    }
}

test "declarations: time bucket math (fixed-width UTC, epoch-aligned)" {
    const testing = std.testing;
    // Intraday: 03:00:20 into day 3 lands in the day-3 bucket.
    try testing.expectEqual(@as(i64, 86_400 * 3), bucketStart(86_400 * 3 + 500, 86_400));
    // Fixed-width property for D / W / M frames: epoch-aligned floor, no
    // calendar alignment (Wednesdays do not open a fresh week bucket).
    const wed = time_intrinsics.daysFromCivil(2024, 1, 3) * 86_400 + 3_600;
    const week = 604_800;
    const week_start = bucketStart(wed, week);
    try testing.expectEqual(@as(i64, @divFloor(wed, week)) * week, week_start);
    try testing.expect(week_start <= wed and wed < week_start + week);
    try testing.expectEqual(@as(i64, 0), @mod(week_start, week));
    const mid_month = time_intrinsics.daysFromCivil(2024, 3, 15) * 86_400;
    const month = 2_592_000; // PYNE timeframeSeconds("M"): fixed 30 days
    const month_start = bucketStart(mid_month, month);
    try testing.expectEqual(@as(i64, @divFloor(mid_month, month)) * month, month_start);
    try testing.expect(mid_month - month_start < month);
    try testing.expectEqual(@as(i64, 0), @mod(month_start, month));
}
