// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E2 — bare time intrinsics on both surfaces.
//!
//! Four pinned UTC bars (1970-01-01, 2000-02-29, 2023-11-14 22:13:20,
//! 2024-01-07 09:00) drive every calendar field, `time_close`,
//! `time_tradingday`, `last_bar_index`/`last_bar_time`, pinned `timenow`,
//! history (`year[1]`), the headless placeholder, `offset`, and
//! `max_bars_back`.
//!
//! Every case is parsed once, run through `eval.evalBarsWithOptions` **and**
//! `ir.run` (the shared `CallDyn` dispatch seam), and compared value-for-value
//! on both surfaces. One green surface is not done (both-engines rule).

const std = @import("std");
const pyne = @import("pyne");

const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

const bars = [_]eval.Bar{
    .{ .open = 9, .high = 11, .low = 8, .close = 10, .volume = 100, .time = 0, .bar_index = 0 },
    .{ .open = 10, .high = 12, .low = 9, .close = 11, .volume = 200, .time = 951_782_400, .bar_index = 1 },
    .{ .open = 11, .high = 13, .low = 10, .close = 12, .volume = 300, .time = 1_700_000_000, .bar_index = 2 },
    .{ .open = 12, .high = 14, .low = 11, .close = 13, .volume = 400, .time = 1_704_618_000, .bar_index = 3 },
};

const Both = struct {
    parsed: pyne.parser.ParseResult,
    interp: eval.Result,
    ir_result: ir.Result,

    fn deinit(self: *Both) void {
        self.ir_result.deinit();
        self.interp.deinit();
        self.parsed.deinit();
    }
};

fn runBoth(
    alloc: std.mem.Allocator,
    source: []const u8,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) !Both {
    const script_src = try std.fmt.allocPrint(alloc, "{s}\n", .{source});
    defer alloc.free(script_src);
    var parsed = try pyne.parser.parse(alloc, script_src);
    errdefer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    var interp = try eval.evalBarsWithOptions(alloc, parsed.script, &bars, registry, options);
    errdefer interp.deinit();
    const ir_result = try ir.run(alloc, parsed.script, &bars, registry, options);
    return .{ .parsed = parsed, .interp = interp, .ir_result = ir_result };
}

fn expectValues(expected: []const Value, actual: []const Value) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        if (!Value.eql(want, got)) {
            std.debug.print("value mismatch: want {s}, got {s}\n", .{ want.typeName(), got.typeName() });
            return error.TestUnexpectedResult;
        }
    }
}

fn check(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    source: []const u8,
    expected: []const Value,
    options: eval.Options,
) !void {
    var run = try runBoth(alloc, source, registry, options);
    defer run.deinit();

    if (run.interp.output.diagnostics.len != 0) {
        for (run.interp.output.diagnostics) |diag| {
            std.debug.print("{s}: interpreter diagnostic: {s}\n", .{ source, diag.message });
        }
    }
    try testing.expectEqual(@as(usize, 0), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), run.ir_result.eval.output.diagnostics.len);

    expectValues(expected, run.interp.output.values) catch |err| {
        std.debug.print("{s}: interpreter surface\n", .{source});
        return err;
    };
    expectValues(expected, run.ir_result.eval.output.values) catch |err| {
        std.debug.print("{s}: IR surface\n", .{source});
        return err;
    };
    try testing.expectEqual(run.interp.output.values.len, run.ir_result.eval.output.values.len);
    for (run.interp.output.values, run.ir_result.eval.output.values) |a, b| {
        try testing.expect(Value.eql(a, b));
    }
}

fn checkInts(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    source: []const u8,
    expected: []const ?i64,
    options: eval.Options,
) !void {
    var values: [4]Value = undefined;
    try testing.expectEqual(expected.len, values.len);
    for (expected, 0..) |want, i| {
        values[i] = if (want) |v| .{ .int = v } else .na;
    }
    try check(alloc, registry, source, &values, options);
}

test "E2 time intrinsics: ten calendar fields match PYNE on four pinned bars" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    // Expected values from pynescript 0.7.6's utility builtins with the bar
    // context pinned to these exact UTC epochs.
    const cases = [_]struct { name: []const u8, want: [4]?i64 }{
        .{ .name = "year", .want = .{ 1970, 2000, 2023, 2024 } },
        .{ .name = "month", .want = .{ 1, 2, 11, 1 } },
        .{ .name = "weekofyear", .want = .{ 1, 9, 46, 1 } },
        .{ .name = "dayofyear", .want = .{ 1, 60, 318, 7 } },
        .{ .name = "dayofmonth", .want = .{ 1, 29, 14, 7 } },
        .{ .name = "dayofweek", .want = .{ 5, 3, 3, 1 } },
        .{ .name = "hour", .want = .{ 0, 0, 22, 9 } },
        .{ .name = "minute", .want = .{ 0, 0, 13, 0 } },
        .{ .name = "second", .want = .{ 0, 0, 20, 0 } },
        .{ .name = "time_tradingday", .want = .{ 0, 951_782_400, 1_699_920_000, 1_704_585_600 } },
    };
    for (cases) |case| {
        try checkInts(alloc, &registry, case.name, &case.want, .{});
        // The call form returns the same per-bar sample as the bare name.
        const call_src = try std.fmt.allocPrint(alloc, "{s}()", .{case.name});
        defer alloc.free(call_src);
        try checkInts(alloc, &registry, call_src, &case.want, .{});
    }
}

test "E2 time intrinsics: time_close, last_bar_index, last_bar_time" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    // Next bar open; last bar open + one day (PYNE host fallback).
    try checkInts(alloc, &registry, "time_close", &.{ 951_782_400, 1_700_000_000, 1_704_618_000, 1_704_704_400 }, .{});
    try checkInts(alloc, &registry, "time_close()", &.{ 951_782_400, 1_700_000_000, 1_704_618_000, 1_704_704_400 }, .{});
    try checkInts(alloc, &registry, "last_bar_index", &.{ 3, 3, 3, 3 }, .{});
    try checkInts(alloc, &registry, "last_bar_index()", &.{ 3, 3, 3, 3 }, .{});
    try checkInts(alloc, &registry, "last_bar_time", &.{ 1_704_618_000, 1_704_618_000, 1_704_618_000, 1_704_618_000 }, .{});
    try checkInts(alloc, &registry, "last_bar_time()", &.{ 1_704_618_000, 1_704_618_000, 1_704_618_000, 1_704_618_000 }, .{});
}

test "E2 time intrinsics: timenow uses the pinned Options.timenow" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    const pinned = eval.Options{ .timenow = 1_800_000_000 };
    try checkInts(alloc, &registry, "timenow", &.{ 1_800_000_000, 1_800_000_000, 1_800_000_000, 1_800_000_000 }, pinned);
    try checkInts(alloc, &registry, "timenow()", &.{ 1_800_000_000, 1_800_000_000, 1_800_000_000, 1_800_000_000 }, pinned);
}

test "E2 time intrinsics: history reads the seeded series" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    try checkInts(alloc, &registry, "year[1]", &.{ null, 1970, 2000, 2023 }, .{});
    try checkInts(alloc, &registry, "time_close[1]", &.{ null, 951_782_400, 1_700_000_000, 1_704_618_000 }, .{});
    try checkInts(alloc, &registry, "year[0]", &.{ 1970, 2000, 2023, 2024 }, .{});
}

test "E2 time intrinsics: call forms accept epoch seconds, ms, and a tz" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    try checkInts(alloc, &registry, "year(0)", &.{ 1970, 1970, 1970, 1970 }, .{});
    try checkInts(alloc, &registry, "hour(1700000000)", &.{ 22, 22, 22, 22 }, .{});
    // Pine dayofweek: 1 = Sunday.
    try checkInts(alloc, &registry, "dayofweek(1704618000)", &.{ 1, 1, 1, 1 }, .{});
    try checkInts(alloc, &registry, "time_tradingday(1700000000)", &.{ 1_699_920_000, 1_699_920_000, 1_699_920_000, 1_699_920_000 }, .{});
    // 22:13 UTC + 2h crosses into the next day; the hour is 0.
    try checkInts(alloc, &registry, "hour(1700000000, 'UTC+2')", &.{ 0, 0, 0, 0 }, .{});
    // A millisecond stamp passes through PYNE's |ts| >= 1e11 rule.
    try checkInts(alloc, &registry, "year(1700000000000)", &.{ 2023, 2023, 2023, 2023 }, .{});
    // `year(na)` is na, not a diagnostic.
    try checkInts(alloc, &registry, "year(na)", &.{ null, null, null, null }, .{});
}

test "E2 time intrinsics: offset is series-aware (positional and named)" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    try checkInts(alloc, &registry, "offset(5)", &.{ 5, 5, 5, 5 }, .{});
    try checkInts(alloc, &registry, "offset(5, 2)", &.{ null, null, null, null }, .{});
    try checkInts(alloc, &registry, "offset(5, -3)", &.{ 5, 5, 5, 5 }, .{});
    try checkInts(alloc, &registry, "offset(source=5, length=0)", &.{ 5, 5, 5, 5 }, .{});
    try checkInts(alloc, &registry, "offset(year, 1)", &.{ null, 1970, 2000, 2023 }, .{});
    try checkInts(alloc, &registry, "offset(source=year, length=0)", &.{ 1970, 2000, 2023, 2024 }, .{});

    const previous_close = [_]Value{ .na, .{ .float = 10.0 }, .{ .float = 11.0 }, .{ .float = 12.0 } };
    try check(alloc, &registry, "offset(close, 1)", &previous_close, .{});
    try check(alloc, &registry, "offset(source=close, length=1)", &previous_close, .{});
}

test "E2 time intrinsics: max_bars_back returns na (arity 1-2)" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    try checkInts(alloc, &registry, "max_bars_back(close)", &.{ null, null, null, null }, .{});
    try checkInts(alloc, &registry, "max_bars_back(close, 10)", &.{ null, null, null, null }, .{});

    // Zero arguments is an arity error: one diagnostic per surface and na.
    var run = try runBoth(alloc, "max_bars_back()\n", &registry, .{});
    defer run.deinit();
    try testing.expectEqual(@as(usize, 1), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 1), run.ir_result.eval.output.diagnostics.len);
    for (run.interp.output.values) |value| try testing.expect(value.isNa());
    for (run.ir_result.eval.output.values) |value| try testing.expect(value.isNa());
}

test "E2 time intrinsics: headless dispatch and zero-bar runs are Int(0)" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    // Headless: no bars, so no seeded series. Every bare handler returns Int(0)
    // and records no diagnostic (PYNE's host placeholder, not an error).
    var run_arena = std.heap.ArenaAllocator.init(alloc);
    defer run_arena.deinit();
    var bar_arena = std.heap.ArenaAllocator.init(alloc);
    defer bar_arena.deinit();
    var ctx = eval.Context{
        .run_arena = &run_arena,
        .bar_arena = &bar_arena,
        .registry = &registry,
    };
    for (pyne.time_intrinsics.names, 0..) |name, i| {
        const call = eval.CallSite{ .id = i + 1, .name = name };
        const value = try eval.dispatch(&ctx, &call);
        try testing.expect(Value.eql(.{ .int = 0 }, value));
    }
    try testing.expectEqual(@as(usize, 0), ctx.diagnostics.items.len);

    // Zero bars: the script never runs, so there are no values and no errors.
    var parsed = try pyne.parser.parse(alloc, "year\n");
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    var interp = try eval.evalBars(alloc, parsed.script, &.{}, &registry);
    defer interp.deinit();
    try testing.expectEqual(@as(usize, 0), interp.output.values.len);
    try testing.expectEqual(@as(usize, 0), interp.output.diagnostics.len);
    var ir_result = try ir.run(alloc, parsed.script, &.{}, &registry, .{});
    defer ir_result.deinit();
    try testing.expectEqual(@as(usize, 0), ir_result.eval.output.values.len);
    try testing.expectEqual(@as(usize, 0), ir_result.eval.output.diagnostics.len);
}

test "E2 time intrinsics: time_close timeframe form is a documented diagnostic" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var run = try runBoth(alloc, "time_close('D')\n", &registry, .{});
    defer run.deinit();
    try testing.expectEqual(@as(usize, 1), run.interp.output.diagnostics.len);
    try testing.expectEqual(@as(usize, 1), run.ir_result.eval.output.diagnostics.len);
    for (run.interp.output.values) |value| try testing.expect(value.isNa());
    for (run.ir_result.eval.output.values) |value| try testing.expect(value.isNa());
}
