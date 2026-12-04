// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Bare Pine v6 time intrinsics — UTC calendar math and per-bar seed values.
//!
//! This module is pure: no evaluator, no allocator, no I/O beyond the host
//! wall clock in [`nowSeconds`]. `eval.zig` uses it to seed the fourteen bare
//! time names as per-bar series (like `time` / `bar_index`); `builtins.zig`
//! uses the same parts for the zero-arg and optional-timestamp call forms.
//!
//! # Units
//!
//! The engine's bar time is **epoch seconds** (see `eval.Bar.time`). PYNE's
//! runtime stores bar times as milliseconds internally; this is the one
//! global time-unit divergence, documented in `docs/port/PARITY.md`. Calendar
//! fields are identical either way once the timestamp is decomposed.
//!
//! # Calendar rules (PYNE `utility.py`)
//!
//! - UTC, proleptic Gregorian; no timezone database is linked.
//! - `dayofweek` uses the Pine convention **1 = Sunday … 7 = Saturday**.
//! - `weekofyear` is Python's `datetime.isocalendar()[1]` — the ISO-8601
//!   week number, not a simple day-of-year division.
//! - `time_tradingday` is UTC midnight of the bar's day (epoch seconds).
//! - `time_close` is the next bar's open time; the last bar gets
//!   `time + 86_400` (PYNE's documented host fallback: "next bar open; last
//!   bar open plus one day").
//! - `last_bar_index` is the final bar's injected `bar_index`;
//!   `last_bar_time` is the final bar's time.
//! - `timenow` is the host wall clock captured once per run (seconds).
//!
//! All fourteen values are seeded every bar, so `year[1]`,
//! `time_close[1]`, … read the prior bar. A zero-bar run seeds nothing.

const std = @import("std");
const builtin = @import("builtin");

/// Seed order. Append-only: `eval.Context.time_series` and the IR's seeded
/// globals index this array.
pub const names = [_][]const u8{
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
};

/// Index of a bare time name in [`names`], or `null` for any other name.
/// `eval` uses this to resolve the bare forms and their history series;
/// `builtins` uses [`idx`] for the registered handlers.
pub fn indexOf(name: []const u8) ?usize {
    for (names, 0..) |candidate, i| {
        if (std.mem.eql(u8, name, candidate)) return i;
    }
    return null;
}

/// Compile-time indices into [`names`]. Kept next to the array so a reorder
/// is a compile error here, not a silent mismatch in the handlers.
pub const idx = struct {
    pub const timenow: usize = indexOf("timenow").?;
    pub const time_close: usize = indexOf("time_close").?;
    pub const time_tradingday: usize = indexOf("time_tradingday").?;
    pub const year: usize = indexOf("year").?;
    pub const month: usize = indexOf("month").?;
    pub const weekofyear: usize = indexOf("weekofyear").?;
    pub const dayofyear: usize = indexOf("dayofyear").?;
    pub const dayofmonth: usize = indexOf("dayofmonth").?;
    pub const dayofweek: usize = indexOf("dayofweek").?;
    pub const hour: usize = indexOf("hour").?;
    pub const minute: usize = indexOf("minute").?;
    pub const second: usize = indexOf("second").?;
    pub const last_bar_index: usize = indexOf("last_bar_index").?;
    pub const last_bar_time: usize = indexOf("last_bar_time").?;
};

pub const Civil = struct { year: i64, month: u8, day: u8 };

/// Days since 1970-01-01 → (year, month, day). Howard Hinnant's algorithm
/// (`civil_from_days`), valid for the whole i64 range.
pub fn civilFromDays(days_in: i64) Civil {
    const z = days_in + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097; // [0, 146096]
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365); // [0, 399]
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100)); // [0, 365]
    const mp = @divFloor(5 * doy + 2, 153); // [0, 11]
    const day: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1); // [1, 31]
    const month_i = mp + (if (mp < 10) @as(i64, 3) else -9); // [1, 12]
    if (month_i <= 2) year += 1;
    return .{ .year = year, .month = @intCast(month_i), .day = day };
}

/// (year, month, day) → days since 1970-01-01. Howard Hinnant's
/// `days_from_civil`.
pub fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400; // [0, 399]
    const mp = if (month > 2) month - 3 else month + 9; // [0, 11]
    const doy = @divFloor(153 * mp + 2, 5) + day - 1; // [0, 365]
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy; // [0, 146096]
    return era * 146_097 + doe - 719_468;
}

/// ISO-8601 week-numbering year and week for a day count since 1970-01-01.
/// This is what Python's `date.isocalendar()` returns.
pub fn isoYearWeek(days: i64) struct { year: i64, week: i64 } {
    // 1970-01-01 was a Thursday (ISO weekday 4).
    const weekday = @mod(days + 3, 7) + 1; // Monday=1 .. Sunday=7
    const thursday = days + (4 - weekday);
    const iso_year = civilFromDays(thursday).year;
    const jan4 = daysFromCivil(iso_year, 1, 4); // Jan 4 is always in ISO week 1
    const jan4_weekday = @mod(jan4 + 3, 7) + 1;
    const week1_monday = jan4 - (jan4_weekday - 1);
    return .{ .year = iso_year, .week = @divFloor(days - week1_monday, 7) + 1 };
}

/// Calendar parts of a bar time in epoch seconds (UTC).
pub const BarTimeParts = struct {
    year: i64,
    month: i64,
    dayofmonth: i64,
    dayofyear: i64,
    dayofweek: i64,
    weekofyear: i64,
    hour: i64,
    minute: i64,
    second: i64,
    tradingday: i64,
};

/// Decompose epoch seconds (UTC) into the calendar fields PYNE exposes.
/// `dayofweek` uses the Pine convention: 1 = Sunday … 7 = Saturday.
pub fn barTimeParts(t_secs: i64) BarTimeParts {
    const days = @divFloor(t_secs, 86_400);
    const rem = @mod(t_secs, 86_400); // 0 .. 86399
    const civil = civilFromDays(days);
    const jan1 = daysFromCivil(civil.year, 1, 1);
    const iso = isoYearWeek(days);
    return .{
        .year = civil.year,
        .month = civil.month,
        .dayofmonth = civil.day,
        .dayofyear = days - jan1 + 1,
        .dayofweek = @mod(days + 4, 7) + 1, // 1970-01-01 was a Thursday (5)
        .weekofyear = iso.week,
        .hour = @divFloor(rem, 3600),
        .minute = @divFloor(@mod(rem, 3600), 60),
        .second = @mod(rem, 60),
        .tradingday = days * 86_400,
    };
}

/// Per-bar values for the fourteen intrinsics, in [`names`] order.
///
/// `t` is the current bar's time, `close` the bar's `time_close` (next open,
/// or `t + 86_400` on the last bar), `last_index` / `last_time` the final
/// bar's injected index/time, and `now` the run-constant host wall clock.
pub fn values(t: i64, close: i64, last_index: i64, last_time: i64, now: i64) [names.len]i64 {
    const p = barTimeParts(t);
    return .{
        now,
        close,
        p.tradingday,
        p.year,
        p.month,
        p.weekofyear,
        p.dayofyear,
        p.dayofmonth,
        p.dayofweek,
        p.hour,
        p.minute,
        p.second,
        last_index,
        last_time,
    };
}

/// Host wall clock in epoch seconds. POSIX `CLOCK_REALTIME`; other targets
/// return 0 (the deterministic "no host clock" placeholder). Captured once
/// per run by `eval.Context`, never per bar.
pub fn nowSeconds() i64 {
    if (builtin.os.tag == .windows) return 0;
    var ts: std.posix.timespec = undefined;
    switch (std.posix.errno(std.posix.system.clock_gettime(.REALTIME, &ts))) {
        .SUCCESS => return @intCast(ts.sec),
        else => return 0,
    }
}

// ---------------------------------------------------------------------------
// Tests — known dates cross-checked against PYNE/Python datetime
// ---------------------------------------------------------------------------

const testing = std.testing;

test "time_intrinsics: civil date round-trip across leap years" {
    const cases = [_]struct { days: i64, y: i64, m: u8, d: u8 }{
        .{ .days = 0, .y = 1970, .m = 1, .d = 1 },
        .{ .days = 11_016, .y = 2000, .m = 2, .d = 29 },
        .{ .days = 19_729, .y = 2024, .m = 1, .d = 7 },
        .{ .days = 19_675, .y = 2023, .m = 11, .d = 14 },
        .{ .days = -1, .y = 1969, .m = 12, .d = 31 },
        .{ .days = -719_162, .y = 1, .m = 1, .d = 1 },
    };
    for (cases) |case| {
        const civil = civilFromDays(case.days);
        try testing.expectEqual(case.y, civil.year);
        try testing.expectEqual(case.m, civil.month);
        try testing.expectEqual(case.d, civil.day);
        try testing.expectEqual(case.days, daysFromCivil(case.y, case.m, case.d));
    }
}

test "time_intrinsics: calendar parts match PYNE for pinned UTC epochs" {
    // Expected values generated from pynescript 0.7.6 `_builtin_*` with the
    // bar context seeded to these exact times (UTC).
    const cases = [_]struct {
        t: i64,
        year: i64,
        month: i64,
        day: i64,
        yday: i64,
        wday: i64,
        week: i64,
        hour: i64,
        minute: i64,
        second: i64,
        tradingday: i64,
    }{
        .{ .t = 0, .year = 1970, .month = 1, .day = 1, .yday = 1, .wday = 5, .week = 1, .hour = 0, .minute = 0, .second = 0, .tradingday = 0 },
        .{ .t = 951_782_400, .year = 2000, .month = 2, .day = 29, .yday = 60, .wday = 3, .week = 9, .hour = 0, .minute = 0, .second = 0, .tradingday = 951_782_400 },
        .{ .t = 1_700_000_000, .year = 2023, .month = 11, .day = 14, .yday = 318, .wday = 3, .week = 46, .hour = 22, .minute = 13, .second = 20, .tradingday = 1_699_920_000 },
        .{ .t = 1_704_618_000, .year = 2024, .month = 1, .day = 7, .yday = 7, .wday = 1, .week = 1, .hour = 9, .minute = 0, .second = 0, .tradingday = 1_704_585_600 },
    };
    for (cases) |case| {
        const p = barTimeParts(case.t);
        try testing.expectEqual(case.year, p.year);
        try testing.expectEqual(case.month, p.month);
        try testing.expectEqual(case.day, p.dayofmonth);
        try testing.expectEqual(case.yday, p.dayofyear);
        try testing.expectEqual(case.wday, p.dayofweek);
        try testing.expectEqual(case.week, p.weekofyear);
        try testing.expectEqual(case.hour, p.hour);
        try testing.expectEqual(case.minute, p.minute);
        try testing.expectEqual(case.second, p.second);
        try testing.expectEqual(case.tradingday, p.tradingday);
    }
}

test "time_intrinsics: negative epochs use Euclidean day/clock split" {
    // 1969-12-31 23:59:59 UTC
    const p = barTimeParts(-1);
    try testing.expectEqual(@as(i64, 1969), p.year);
    try testing.expectEqual(@as(i64, 12), p.month);
    try testing.expectEqual(@as(i64, 31), p.dayofmonth);
    try testing.expectEqual(@as(i64, 23), p.hour);
    try testing.expectEqual(@as(i64, 59), p.minute);
    try testing.expectEqual(@as(i64, 59), p.second);
    try testing.expectEqual(@as(i64, -86_400), p.tradingday);
}

test "time_intrinsics: ISO week edges (Jan 1 belongs to prior year's week)" {
    // 2021-01-01 is a Friday: ISO week 53 of 2020.
    try testing.expectEqual(@as(i64, 53), barTimeParts(1_609_459_200).weekofyear);
    // 2020-12-31 is a Thursday: ISO week 53 of 2020.
    try testing.expectEqual(@as(i64, 53), barTimeParts(1_609_372_800).weekofyear);
    // 2016-01-03 is a Sunday: ISO week 53 of 2015.
    try testing.expectEqual(@as(i64, 53), barTimeParts(1_451_779_200).weekofyear);
    // 2016-01-04 is a Monday: ISO week 1 of 2016.
    try testing.expectEqual(@as(i64, 1), barTimeParts(1_451_865_600).weekofyear);
}

test "time_intrinsics: name index and compile-time indices agree" {
    for (names, 0..) |name, i| try testing.expectEqual(@as(?usize, i), indexOf(name));
    try testing.expectEqual(@as(?usize, null), indexOf("offset"));
    try testing.expectEqual(@as(?usize, null), indexOf("Year"));
    try testing.expectEqual(@as(usize, 0), idx.timenow);
    try testing.expectEqual(@as(usize, 13), idx.last_bar_time);
    try testing.expectEqual(names.len, idx.last_bar_time + 1);
}
