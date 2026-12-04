// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E9c2 — the fifteen `timeframe.*` registry names.
//!
//! Source of truth: PYNE 0.7.6
//! `pynescript/ast/evaluator/builtins/timeframe.py` and the
//! `timeframe.*` handlers in `builtins/utility.py`:
//!
//! - `period`, `main_period` — the chart period string (`"D"` when the host
//!   leaves `eval.Options.chart_timeframe` empty).
//! - `multiplier` — the period's numeric prefix (`"60"` → 60, `"3D"` → 3).
//! - `isintraday`, `isdaily`, `isweekly`, `ismonthly`, `isseconds`,
//!   `isinseconds`, `isminutes`, `ishours`, `isdwm` — `_period_flags`.
//! - `in_seconds(tf?)` — `timeframe_in_seconds`, defaulting to the chart
//!   period when the argument is omitted or an empty string.
//! - `from_seconds(seconds)` — `timeframe_from_seconds`.
//! - `change(tf?)` — true on the first bar of a new period; bare `D`/`W`/`M`
//!   (and `1D`/`1W`/`1M`) resolve on the UTC calendar, everything else on
//!   fixed-width UTC buckets. Bar 0 is a new period; no argument, `na`, an
//!   unusable timeframe, or a missing previous bar time is `false`.
//!
//! # Divergences (see `docs/port/PARITY.md`)
//!
//! - No timezone database: `change` resolves calendar frames in UTC, which is
//!   PYNE's own fallback when `syminfo.timezone` is unset or unknown.
//! - `timeframe.in_seconds(na)` is a diagnostic + `na` (PYNE stringifies `na`
//!   and raises `ValueError`); an omitted/empty argument falls back to the
//!   chart period exactly like PYNE.
//! - `from_seconds` coerces numeric strings and truncates non-integral
//!   seconds to `i64` (PYNE's Python signature expects an int).
//! - Unknown members (`timeframe.foo`) stay an evaluator diagnostic; only the
//!   fifteen registry names are registered.

const std = @import("std");
const eval = @import("eval.zig");
const request = @import("request.zig");
const time_intrinsics = @import("time_intrinsics.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Context = eval.Context;
pub const CallSite = eval.CallSite;
pub const EvalError = eval.EvalError;

/// The fifteen registry names implemented here.
pub const names = [_][]const u8{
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
};

const SECONDS_PER_MINUTE: i64 = 60;
const SECONDS_PER_HOUR: i64 = 3_600;
const SECONDS_PER_DAY: i64 = 86_400;
const SECONDS_PER_WEEK: i64 = 604_800;

/// PYNE `_period_flags` output. `period`/`main_period` keep the original
/// spelling (empty input becomes `"D"`).
pub const PeriodFlags = struct {
    period: []const u8,
    main_period: []const u8,
    multiplier: i64,
    isintraday: bool,
    isdaily: bool,
    isweekly: bool,
    ismonthly: bool,
    isseconds: bool,
    isinseconds: bool,
    isminutes: bool,
    ishours: bool,
    isdwm: bool,
};

fn upperBuf(buf: *[32]u8, raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > buf.len) return null;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
    return buf[0..trimmed.len];
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn parseDigits(s: []const u8) ?i64 {
    if (!allDigits(s)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// Exact port of PYNE `_period_flags(period)`.
pub fn periodFlags(period_in: []const u8) PeriodFlags {
    var buf: [32]u8 = undefined;
    const raw = std.mem.trim(u8, period_in, " \t\r\n");
    const period = if (raw.len == 0) "D" else raw;
    const upper = upperBuf(&buf, period) orelse "D";
    var norm = upper;
    if (std.mem.eql(u8, upper, "1D") or std.mem.eql(u8, upper, "DAY") or
        std.mem.eql(u8, upper, "DAYS"))
    {
        norm = "D";
    } else if (std.mem.eql(u8, upper, "1W") or std.mem.eql(u8, upper, "WEEK") or
        std.mem.eql(u8, upper, "WEEKS"))
    {
        norm = "W";
    } else if (std.mem.eql(u8, upper, "1M") or std.mem.eql(u8, upper, "MO") or
        std.mem.eql(u8, upper, "MONTH") or std.mem.eql(u8, upper, "MONTHS"))
    {
        norm = "M";
    }

    const digits = allDigits(norm);
    const nm_month = norm.len > 1 and norm[norm.len - 1] == 'M' and allDigits(norm[0 .. norm.len - 1]);
    const is_seconds = norm.len > 1 and norm[norm.len - 1] == 'S' and allDigits(norm[0 .. norm.len - 1]);
    var is_minutes = digits;
    var is_hours = (norm.len > 0 and norm[norm.len - 1] == 'H') or
        (digits and parseDigits(norm).? >= 60 and @mod(parseDigits(norm).?, 60) == 0 and parseDigits(norm).? < 1440);
    var is_daily = std.mem.eql(u8, norm, "D") or std.mem.eql(u8, norm, "1D") or
        (norm.len > 1 and norm[norm.len - 1] == 'D' and allDigits(norm[0 .. norm.len - 1]));
    var is_weekly = std.mem.eql(u8, norm, "W") or std.mem.eql(u8, norm, "1W") or
        (norm.len > 1 and norm[norm.len - 1] == 'W' and allDigits(norm[0 .. norm.len - 1]));
    var is_monthly = std.mem.eql(u8, norm, "M") or std.mem.eql(u8, norm, "1M") or
        std.mem.eql(u8, norm, "MO") or std.mem.endsWith(u8, norm, "MO") or nm_month;
    if (digits) {
        is_minutes = true;
        is_hours = parseDigits(norm).? >= 60;
        is_daily = false;
        is_weekly = false;
        is_monthly = false;
    }
    const is_intraday = is_seconds or is_minutes or is_hours;
    const is_dwm = is_daily or is_weekly or is_monthly;

    var multiplier: i64 = 1;
    if (digits) {
        multiplier = parseDigits(norm) orelse 1;
    } else {
        const suffixes = [_][]const u8{ "MO", "S", "H", "D", "W", "M" };
        for (suffixes) |suffix| {
            if (norm.len <= suffix.len) continue;
            if (!std.mem.endsWith(u8, norm, suffix)) continue;
            const prefix = norm[0 .. norm.len - suffix.len];
            if (parseDigits(prefix)) |n| {
                multiplier = if (n == 0) 1 else n;
                break;
            }
        }
    }

    return .{
        .period = period,
        .main_period = period,
        .multiplier = multiplier,
        .isintraday = is_intraday and !is_dwm,
        .isdaily = is_daily,
        .isweekly = is_weekly,
        .ismonthly = is_monthly,
        .isseconds = is_seconds,
        .isinseconds = is_seconds,
        .isminutes = is_minutes and !is_hours,
        .ishours = is_hours and !is_daily,
        .isdwm = is_dwm,
    };
}

/// Chart period: the host pin, else PYNE's daily default.
pub fn chartPeriod(ctx: *const Context) []const u8 {
    const raw = std.mem.trim(u8, ctx.options.chart_timeframe, " \t\r\n");
    return if (raw.len == 0) "D" else raw;
}

pub fn call(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    const name = call_site.name;
    if (std.mem.eql(u8, name, "timeframe.period")) return .{ .string = chartPeriod(ctx) };
    if (std.mem.eql(u8, name, "timeframe.main_period")) return .{ .string = chartPeriod(ctx) };
    if (std.mem.eql(u8, name, "timeframe.multiplier")) {
        return .{ .int = periodFlags(chartPeriod(ctx)).multiplier };
    }
    if (std.mem.eql(u8, name, "timeframe.isintraday")) return .{ .bool = periodFlags(chartPeriod(ctx)).isintraday };
    if (std.mem.eql(u8, name, "timeframe.isdaily")) return .{ .bool = periodFlags(chartPeriod(ctx)).isdaily };
    if (std.mem.eql(u8, name, "timeframe.isweekly")) return .{ .bool = periodFlags(chartPeriod(ctx)).isweekly };
    if (std.mem.eql(u8, name, "timeframe.ismonthly")) return .{ .bool = periodFlags(chartPeriod(ctx)).ismonthly };
    if (std.mem.eql(u8, name, "timeframe.isseconds")) return .{ .bool = periodFlags(chartPeriod(ctx)).isseconds };
    if (std.mem.eql(u8, name, "timeframe.isinseconds")) return .{ .bool = periodFlags(chartPeriod(ctx)).isinseconds };
    if (std.mem.eql(u8, name, "timeframe.isminutes")) return .{ .bool = periodFlags(chartPeriod(ctx)).isminutes };
    if (std.mem.eql(u8, name, "timeframe.ishours")) return .{ .bool = periodFlags(chartPeriod(ctx)).ishours };
    if (std.mem.eql(u8, name, "timeframe.isdwm")) return .{ .bool = periodFlags(chartPeriod(ctx)).isdwm };
    if (std.mem.eql(u8, name, "timeframe.in_seconds")) return inSeconds(ctx, call_site);
    if (std.mem.eql(u8, name, "timeframe.from_seconds")) return fromSeconds(ctx, call_site);
    if (std.mem.eql(u8, name, "timeframe.change")) return change(ctx, call_site);
    return fail(ctx, call_site, "unknown timeframe builtin `{s}`", .{name});
}

fn inSeconds(ctx: *Context, site: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, site, 0, 1)) return .na;
    const supplied = site.hasArg(0, "timeframe");
    var tf: []const u8 = chartPeriod(ctx);
    if (supplied) {
        const raw = site.arg(0, "timeframe");
        if (raw == .na) {
            return fail(ctx, site, "timeframe.in_seconds() cannot use timeframe 'na'", .{});
        }
        const text = try timeframeText(ctx.runAlloc(), raw);
        if (text.len != 0) tf = text;
    }
    const seconds = request.timeframeSeconds(tf) orelse {
        return fail(ctx, site, "Invalid timeframe format: {s}", .{tf});
    };
    return .{ .int = seconds };
}

fn fromSeconds(ctx: *Context, site: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, site, 1, 1)) return .na;
    const seconds = coerceSeconds(site.positional[0]) orelse {
        return fail(ctx, site, "timeframe.from_seconds expects an integer number of seconds", .{});
    };
    return .{ .string = try formatFromSeconds(ctx.runAlloc(), seconds) };
}

fn coerceSeconds(v: Value) ?i64 {
    return switch (v) {
        .int => |i| i,
        .bool => |b| @intFromBool(b),
        .float => |f| if (std.math.isFinite(f)) @as(i64, @intFromFloat(@trunc(f))) else null,
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            const f = std.fmt.parseFloat(f64, trimmed) catch break :blk null;
            if (!std.math.isFinite(f)) break :blk null;
            break :blk @as(i64, @intFromFloat(@trunc(f)));
        },
        else => null,
    };
}

fn formatFromSeconds(alloc: std.mem.Allocator, seconds: i64) EvalError![]const u8 {
    if (seconds < SECONDS_PER_MINUTE) return std.fmt.allocPrint(alloc, "{d}", .{seconds});
    if (seconds < SECONDS_PER_HOUR) return std.fmt.allocPrint(alloc, "{d}", .{@divFloor(seconds, SECONDS_PER_MINUTE)});
    if (seconds < SECONDS_PER_DAY) return std.fmt.allocPrint(alloc, "{d}H", .{@divFloor(seconds, SECONDS_PER_HOUR)});
    if (seconds < SECONDS_PER_WEEK) return std.fmt.allocPrint(alloc, "{d}D", .{@divFloor(seconds, SECONDS_PER_DAY)});
    return std.fmt.allocPrint(alloc, "{d}W", .{@divFloor(seconds, SECONDS_PER_WEEK)});
}

fn change(ctx: *Context, site: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, site, 0, 1)) return .na;
    // PYNE: no argument is a soft `false`.
    if (!site.hasArg(0, "timeframe")) return .{ .bool = false };
    const raw = site.arg(0, "timeframe");
    if (raw == .na) return .{ .bool = false };
    const tf = try timeframeText(ctx.runAlloc(), raw);
    if (tf.len == 0) return .{ .bool = false };
    const seconds = request.timeframeSeconds(tf) orelse return .{ .bool = false };

    const time_series = ctx.host_series.time orelse return .{ .bool = false };
    if (time_series.len == 0) return .{ .bool = false };
    const current = time_series.current();
    const current_ts = switch (current) {
        .int => |i| i,
        .float => |f| if (std.math.isFinite(f)) @as(i64, @intFromFloat(@trunc(f))) else return .{ .bool = false },
        else => return .{ .bool = false },
    };

    if (ctx.bar_index <= 0) return .{ .bool = true };
    const prev = time_series.get(1) orelse return .{ .bool = false };
    const prev_ts = switch (prev) {
        .int => |i| i,
        .float => |f| if (std.math.isFinite(f)) @as(i64, @intFromFloat(@trunc(f))) else return .{ .bool = false },
        else => return .{ .bool = false },
    };

    const current_id = periodId(current_ts, tf, seconds) orelse return .{ .bool = false };
    const prev_id = periodId(prev_ts, tf, seconds) orelse return .{ .bool = false };
    return .{ .bool = current_id != prev_id };
}

fn isCalendarTf(tf: []const u8) bool {
    var buf: [32]u8 = undefined;
    const upper = upperBuf(&buf, tf) orelse return false;
    return std.mem.eql(u8, upper, "D") or std.mem.eql(u8, upper, "1D") or
        std.mem.eql(u8, upper, "W") or std.mem.eql(u8, upper, "1W") or
        std.mem.eql(u8, upper, "M") or std.mem.eql(u8, upper, "1M");
}

/// PYNE `_period_id`: calendar id for bare D/W/M, else the fixed bucket id.
fn periodId(t: i64, tf: []const u8, seconds: i64) ?i64 {
    if (seconds <= 0) return null;
    if (isCalendarTf(tf)) {
        const days = @divFloor(t, SECONDS_PER_DAY);
        var buf: [32]u8 = undefined;
        const upper = upperBuf(&buf, tf) orelse return null;
        if (upper[upper.len - 1] == 'D') return days;
        if (upper[upper.len - 1] == 'W') {
            const iso = time_intrinsics.isoYearWeek(days);
            return iso.year * 100 + iso.week;
        }
        const civil = time_intrinsics.civilFromDays(days);
        return civil.year * 12 + @as(i64, civil.month);
    }
    return @divFloor(t, seconds);
}

fn timeframeText(alloc: std.mem.Allocator, v: Value) EvalError![]const u8 {
    return switch (v) {
        .na => "",
        .string => |s| std.mem.trim(u8, s, " \t\r\n"),
        .int => |i| std.fmt.allocPrint(alloc, "{d}", .{i}),
        .bool => |b| if (b) "true" else "false",
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk "";
            if (f == @trunc(f)) {
                break :blk try std.fmt.allocPrint(alloc, "{d}", .{@as(i64, @intFromFloat(f))});
            }
            break :blk try std.fmt.allocPrint(alloc, "{d}", .{f});
        },
        else => "",
    };
}

fn expectArity(ctx: *Context, site: *const CallSite, min: usize, max: usize) EvalError!bool {
    const n = site.positional.len;
    if (n >= min and n <= max) return true;
    if (min == max) {
        try ctx.addCallDiagnostic(site, "{s} takes exactly {d} argument(s), got {d}", .{ site.name, min, n });
    } else {
        try ctx.addCallDiagnostic(site, "{s} takes {d}-{d} arguments, got {d}", .{ site.name, min, max, n });
    }
    return false;
}

fn fail(ctx: *Context, site: *const CallSite, comptime fmt: []const u8, args: anytype) EvalError!Value {
    try ctx.addCallDiagnostic(site, fmt, args);
    return .na;
}

const testing = std.testing;

test "timeframe: _period_flags matches PYNE for representative periods" {
    const cases = [_]struct {
        period: []const u8,
        multiplier: i64,
        intraday: bool,
        daily: bool,
        weekly: bool,
        monthly: bool,
        seconds: bool,
        minutes: bool,
        hours: bool,
        dwm: bool,
    }{
        .{ .period = "D", .multiplier = 1, .intraday = false, .daily = true, .weekly = false, .monthly = false, .seconds = false, .minutes = false, .hours = false, .dwm = true },
        .{ .period = "60", .multiplier = 60, .intraday = true, .daily = false, .weekly = false, .monthly = false, .seconds = false, .minutes = false, .hours = true, .dwm = false },
        .{ .period = "5", .multiplier = 5, .intraday = true, .daily = false, .weekly = false, .monthly = false, .seconds = false, .minutes = true, .hours = false, .dwm = false },
        .{ .period = "30S", .multiplier = 30, .intraday = true, .daily = false, .weekly = false, .monthly = false, .seconds = true, .minutes = false, .hours = false, .dwm = false },
        .{ .period = "3D", .multiplier = 3, .intraday = false, .daily = true, .weekly = false, .monthly = false, .seconds = false, .minutes = false, .hours = false, .dwm = true },
        .{ .period = "1W", .multiplier = 1, .intraday = false, .daily = false, .weekly = true, .monthly = false, .seconds = false, .minutes = false, .hours = false, .dwm = true },
        .{ .period = "3M", .multiplier = 3, .intraday = false, .daily = false, .weekly = false, .monthly = true, .seconds = false, .minutes = false, .hours = false, .dwm = true },
        .{ .period = "MONTH", .multiplier = 1, .intraday = false, .daily = false, .weekly = false, .monthly = true, .seconds = false, .minutes = false, .hours = false, .dwm = true },
    };
    for (cases) |c| {
        const f = periodFlags(c.period);
        try testing.expectEqual(c.multiplier, f.multiplier);
        try testing.expectEqual(c.intraday, f.isintraday);
        try testing.expectEqual(c.daily, f.isdaily);
        try testing.expectEqual(c.weekly, f.isweekly);
        try testing.expectEqual(c.monthly, f.ismonthly);
        try testing.expectEqual(c.seconds, f.isseconds);
        try testing.expectEqual(c.seconds, f.isinseconds);
        try testing.expectEqual(c.minutes, f.isminutes);
        try testing.expectEqual(c.hours, f.ishours);
        try testing.expectEqual(c.dwm, f.isdwm);
        try testing.expectEqualStrings(c.period, f.period);
        try testing.expectEqualStrings(c.period, f.main_period);
    }
}

test "timeframe: from_seconds matches PYNE boundaries" {
    const cases = [_]struct { seconds: i64, want: []const u8 }{
        .{ .seconds = 0, .want = "0" },
        .{ .seconds = 59, .want = "59" },
        .{ .seconds = 60, .want = "1" },
        .{ .seconds = 90, .want = "1" },
        .{ .seconds = 3600, .want = "1H" },
        .{ .seconds = 7200, .want = "2H" },
        .{ .seconds = 86400, .want = "1D" },
        .{ .seconds = 90000, .want = "1D" },
        .{ .seconds = 604800, .want = "1W" },
        .{ .seconds = 1209600, .want = "2W" },
    };
    for (cases) |c| {
        const got = try formatFromSeconds(testing.allocator, c.seconds);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
}
