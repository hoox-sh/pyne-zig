// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E0 — evaluator skeleton contract tests.
//!
//! Covers the five required checks:
//!
//!   (a) bar loop: N synthetic bars → correct bar count/times and plot column
//!   (b) `na` propagation: division by zero, `na` literal, comparison rules
//!   (c) series history: a `var` seeded once persists and `x[1]` is the prior
//!       bar's final value
//!   (d) `CallDyn` seam: one dummy builtin registered once, invoked by both
//!       the interpreter and the IR with identical output
//!   (e) no panics on an empty script, a single bar, or zero bars
//!
//! No builtin semantics are implemented or counted in parity; the dummy
//! builtins below exist only to exercise the dispatch seam.

const std = @import("std");
const pyne = @import("pyne");

const ast = pyne.ast;
const eval = pyne.eval;
const ir = pyne.ir;
const value_mod = pyne.value;

const Value = value_mod.Value;
const testing = std.testing;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

const Run = struct {
    parsed: pyne.parser.ParseResult,
    result: eval.Result,

    fn deinit(self: *Run) void {
        self.result.deinit();
        self.parsed.deinit();
    }
};

fn runScript(
    gpa: std.mem.Allocator,
    source: []const u8,
    bars: []const eval.Bar,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) !Run {
    var parsed = try pyne.parser.parse(gpa, source);
    errdefer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    const result = try eval.evalBarsWithOptions(gpa, parsed.script, bars, registry, options);
    return .{ .parsed = parsed, .result = result };
}

const IrRun = struct {
    parsed: pyne.parser.ParseResult,
    result: ir.Result,

    fn deinit(self: *IrRun) void {
        self.result.deinit();
        self.parsed.deinit();
    }
};

fn runIrScript(
    gpa: std.mem.Allocator,
    source: []const u8,
    bars: []const eval.Bar,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) !IrRun {
    var parsed = try pyne.parser.parse(gpa, source);
    errdefer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
    const result = try ir.run(gpa, parsed.script, bars, registry, options);
    return .{ .parsed = parsed, .result = result };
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

fn oneBar(close: f64) [1]eval.Bar {
    return .{.{
        .open = close - 1.0,
        .high = close + 1.0,
        .low = close - 2.0,
        .close = close,
        .volume = 1000.0,
        .time = 1_700_000_000,
        .bar_index = 0,
    }};
}

fn threeBars() [3]eval.Bar {
    return .{
        .{ .open = 9, .high = 11, .low = 8, .close = 10, .volume = 100, .time = 100, .bar_index = 0 },
        .{ .open = 10, .high = 12, .low = 9, .close = 11, .volume = 200, .time = 200, .bar_index = 1 },
        .{ .open = 11, .high = 13, .low = 10, .close = 12, .volume = 300, .time = 300, .bar_index = 2 },
    };
}

// ---------------------------------------------------------------------------
// (a) bar loop and output records
// ---------------------------------------------------------------------------

const RecordState = struct {
    calls: usize = 0,
};

/// Dummy builtin: records its argument as a plot column and returns it.
/// Not a Pine builtin and never counted in the parity manifest.
fn recordBuiltin(ctx: *eval.Context, call: *const eval.CallSite) eval.EvalError!Value {
    const state = ctx.userData(RecordState) orelse return .na;
    state.calls += 1;
    const v = call.positionalArg(0);
    _ = try ctx.addPlotValue(call.id, "record", v);
    return v;
}

test "E0(a): bar loop feeds N bars; output carries bar count, times and plot column" {
    const bars = threeBars();
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, .{ .name = "record", .func = recordBuiltin });

    var state = RecordState{};
    var run = try runScript(testing.allocator, "record(bar_index)", &bars, &registry, .{ .user_data = &state });
    defer run.deinit();

    try testing.expectEqual(@as(usize, 3), run.result.output.bar_count);
    try testing.expectEqual(@as(usize, 3), run.result.output.bar_times.len);
    try testing.expectEqual(@as(usize, 3), state.calls);

    for (bars, run.result.output.bar_times) |bar, time| {
        try testing.expectEqual(bar.time, time);
    }
    try expectValues(
        &.{ .{ .int = 0 }, .{ .int = 1 }, .{ .int = 2 } },
        run.result.output.values,
    );

    try testing.expectEqual(@as(usize, 1), run.result.output.plots.len);
    const plot = run.result.output.plots[0];
    try testing.expectEqualStrings("record", plot.name);
    try testing.expectEqual(@as(usize, 3), plot.values.len);
    try expectValues(&.{ .{ .int = 0 }, .{ .int = 1 }, .{ .int = 2 } }, plot.values);
    try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
}

test "E0(a): plot columns use the run bar ordinal, not the input bar_index" {
    const bars = [1]eval.Bar{.{
        .open = 1,
        .high = 2,
        .low = 0,
        .close = 1.5,
        .volume = 10,
        .time = 555,
        .bar_index = 99,
    }};
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, .{ .name = "record", .func = recordBuiltin });

    var state = RecordState{};
    var run = try runScript(testing.allocator, "record(bar_index)", &bars, &registry, .{ .user_data = &state });
    defer run.deinit();

    try testing.expectEqual(@as(usize, 1), run.result.output.bar_count);
    try testing.expectEqual(@as(usize, 1), run.result.output.plots.len);
    try testing.expectEqual(@as(usize, 1), run.result.output.plots[0].values.len);
    try expectValues(&.{.{ .int = 99 }}, run.result.output.plots[0].values);
}

const EmitState = struct {
    calls: usize = 0,
};

/// Dummy builtin: writes one record of every kind so E0 proves the output
/// surface exists. Not a Pine builtin and never counted in parity.
fn emitBuiltin(ctx: *eval.Context, call: *const eval.CallSite) eval.EvalError!Value {
    _ = call;
    try ctx.addFill(.{
        .plot1 = "a",
        .plot2 = "b",
        .color = .{ .color = "#F23645" },
        .title = "f",
        .bar_index = ctx.bar_index,
    });
    try ctx.addDrawing(.{
        .kind = .line,
        .id = 7,
        .bar_index = ctx.bar_index,
        .line = .{
            .x1 = .{ .int = 0 },
            .y1 = .{ .float = 1.5 },
            .x2 = .{ .int = 1 },
            .y2 = .{ .float = 2.5 },
        },
    });
    try ctx.addStrategyEvent(.{
        .kind = .entry,
        .bar_index = ctx.bar_index,
        .direction = "long",
        .id = "L",
        .qty = .{ .int = 1 },
        .price = .{ .float = 2.0 },
    });
    try ctx.addAlert(.{
        .kind = .alert,
        .bar_index = ctx.bar_index,
        .message = "hello",
        .freq = "once",
    });
    try ctx.addLog(.{
        .level = .info,
        .bar_index = ctx.bar_index,
        .message = "log",
    });
    return .na;
}

test "E0(a): fills, drawings, strategy events, alerts and logs are record-only output" {
    const bars = oneBar(10.0);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, .{ .name = "emit", .func = emitBuiltin });

    var state = EmitState{};
    var run = try runScript(testing.allocator, "emit()", &bars, &registry, .{ .user_data = &state });
    defer run.deinit();

    const output = run.result.output;
    try testing.expectEqual(@as(usize, 1), output.fills.len);
    try testing.expectEqualStrings("a", output.fills[0].plot1);
    try testing.expectEqualStrings("f", output.fills[0].title);
    try testing.expect(Value.eql(output.fills[0].color, .{ .color = "#F23645" }));

    try testing.expectEqual(@as(usize, 1), output.drawings.len);
    try testing.expectEqual(eval.DrawingKind.line, output.drawings[0].kind);
    try testing.expectEqual(@as(usize, 0), output.drawings[0].id);
    try testing.expect(Value.eql(output.drawings[0].line.y1, .{ .float = 1.5 }));
    try testing.expect(Value.eql(output.drawings[0].line.x2, .{ .int = 1 }));

    try testing.expectEqual(@as(usize, 1), output.strategy_events.len);
    try testing.expectEqual(eval.StrategyEventKind.entry, output.strategy_events[0].kind);
    try testing.expectEqualStrings("long", output.strategy_events[0].direction);
    try testing.expect(Value.eql(output.strategy_events[0].qty, .{ .int = 1 }));

    try testing.expectEqual(@as(usize, 1), output.alerts.len);
    try testing.expectEqualStrings("hello", output.alerts[0].message);
    try testing.expectEqual(@as(usize, 1), output.logs.len);
    try testing.expectEqual(eval.LogLevel.info, output.logs[0].level);
    try testing.expectEqualStrings("log", output.logs[0].message);
    try testing.expectEqual(@as(usize, 0), output.diagnostics.len);
}

// ---------------------------------------------------------------------------
// (b) na propagation
// ---------------------------------------------------------------------------

test "E0(b): division by zero yields na and propagates through arithmetic" {
    const bars = oneBar(10.0);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runScript(testing.allocator, "a = 1 / 0\na + 1", &bars, &registry, .{});
    defer run.deinit();
    try expectValues(&.{Value.na}, run.result.output.values);
    try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
}

test "E0(b): comparisons with na are false, and na never equals na" {
    const bars = oneBar(10.0);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var cmp = try runScript(testing.allocator, "a = 1 / 0\na == 1", &bars, &registry, .{});
    defer cmp.deinit();
    try expectValues(&.{.{ .bool = false }}, cmp.result.output.values);

    var eq = try runScript(testing.allocator, "na == na", &bars, &registry, .{});
    defer eq.deinit();
    try expectValues(&.{.{ .bool = false }}, eq.result.output.values);
}

test "E0(b): the na literal evaluates to na" {
    const bars = oneBar(10.0);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runScript(testing.allocator, "na", &bars, &registry, .{});
    defer run.deinit();
    try expectValues(&.{Value.na}, run.result.output.values);
}

test "E0(b): unknown builtins become diagnostics, not crashes" {
    const bars = oneBar(10.0);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runScript(testing.allocator, "missing(1)", &bars, &registry, .{});
    defer run.deinit();
    try expectValues(&.{Value.na}, run.result.output.values);
    try testing.expectEqual(@as(usize, 1), run.result.output.diagnostics.len);
    try testing.expect(std.mem.indexOf(u8, run.result.output.diagnostics[0].message, "missing") != null);
}

// ---------------------------------------------------------------------------
// (c) series history and var persistence
// ---------------------------------------------------------------------------

test "E0(c): var seeds once, persists across bars, and x[1] sees the prior bar" {
    const bars = threeBars();
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runScript(testing.allocator, "var x = 0\nx := x + 1\nx[1]", &bars, &registry, .{});
    defer run.deinit();

    // bar 0: first sample only, x[1] is na.
    // bar 1: x is 1 from the persisted seed, x := 2, x[1] == 1.
    // bar 2: x is 2, x := 3, x[1] == 2.
    try expectValues(&.{ Value.na, .{ .int = 1 }, .{ .int = 2 } }, run.result.output.values);
    try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
}

// ---------------------------------------------------------------------------
// (d) CallDyn shared-dispatch seam
// ---------------------------------------------------------------------------

const DummyState = struct {
    calls: usize = 0,
    last_sum: Value = .na,
};

/// Dummy builtin: `dummy(a, b) -> a + b`. Registered once and invoked by
/// both surfaces through `eval.dispatch`.
fn dummyBuiltin(ctx: *eval.Context, call: *const eval.CallSite) eval.EvalError!Value {
    const state = ctx.userData(DummyState) orelse return .na;
    state.calls += 1;
    const sum = value_mod.binaryOp(.Add, call.positionalArg(0), call.positionalArg(1)) catch Value.na;
    state.last_sum = sum;
    return sum;
}

test "E0(d): one builtin, both surfaces, identical output" {
    const bars = oneBar(10.0);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, .{ .name = "dummy", .func = dummyBuiltin });

    var interp_state = DummyState{};
    var interp = try runScript(testing.allocator, "dummy(2, 3)", &bars, &registry, .{ .user_data = &interp_state });
    defer interp.deinit();

    var ir_state = DummyState{};
    var ir_run = try runIrScript(testing.allocator, "dummy(2, 3)", &bars, &registry, .{ .user_data = &ir_state });
    defer ir_run.deinit();

    // Same value, same number of dispatches.
    try expectValues(interp.result.output.values, ir_run.result.eval.output.values);
    try expectValues(&.{.{ .int = 5 }}, ir_run.result.eval.output.values);
    try testing.expectEqual(@as(usize, 1), interp_state.calls);
    try testing.expectEqual(@as(usize, 1), ir_state.calls);
    try testing.expect(Value.eql(interp_state.last_sum, ir_state.last_sum));

    // The IR seam is real: the call was recorded as a CallDyn with metadata.
    try testing.expectEqual(@as(usize, 1), ir_run.result.module.instructions.len);
    try testing.expectEqual(@as(usize, 1), ir_run.result.module.callDynCount());
    switch (ir_run.result.module.instructions[0].op) {
        .call_dyn => |c| {
            try testing.expectEqual(@as(usize, 2), c.argc);
            try testing.expect(c.site < ir_run.result.module.call_sites.len);
            const site = ir_run.result.module.call_sites[c.site];
            try testing.expectEqualStrings("dummy", site.name);
            try testing.expectEqual(@as(usize, 2), site.argc);
        },
    }
}

test "E0(d): CallDyn records one instruction per bar execution" {
    const bars = threeBars();
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, .{ .name = "dummy", .func = dummyBuiltin });

    var state = DummyState{};
    var run = try runIrScript(testing.allocator, "dummy(bar_index, 1)", &bars, &registry, .{ .user_data = &state });
    defer run.deinit();

    try testing.expectEqual(@as(usize, 3), run.result.module.instructions.len);
    try testing.expectEqual(@as(usize, 3), run.result.module.callDynCount());
    try testing.expectEqual(@as(usize, 1), run.result.module.call_sites.len);
    try expectValues(
        &.{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } },
        run.result.eval.output.values,
    );
}

// ---------------------------------------------------------------------------
// (e) empty script / single bar / zero bars
// ---------------------------------------------------------------------------

test "E0(e): empty script over one bar does not panic and yields na" {
    const bars = oneBar(10.0);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runScript(testing.allocator, "", &bars, &registry, .{});
    defer run.deinit();
    try testing.expectEqual(@as(usize, 1), run.result.output.bar_count);
    try expectValues(&.{Value.na}, run.result.output.values);
    try testing.expectEqual(@as(usize, 0), run.result.output.diagnostics.len);
}

test "E0(e): single bar reads injected close" {
    const bars = oneBar(42.5);
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runScript(testing.allocator, "close", &bars, &registry, .{});
    defer run.deinit();
    try expectValues(&.{.{ .float = 42.5 }}, run.result.output.values);
}

test "E0(e): zero bars is a valid empty run" {
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runScript(testing.allocator, "close", &.{}, &registry, .{});
    defer run.deinit();
    try testing.expectEqual(@as(usize, 0), run.result.output.bar_count);
    try testing.expectEqual(@as(usize, 0), run.result.output.values.len);
    try testing.expectEqual(@as(usize, 0), run.result.output.plots.len);
}

test "E0(e): IR handles an empty script and zero bars" {
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(testing.allocator);

    var run = try runIrScript(testing.allocator, "", &.{}, &registry, .{});
    defer run.deinit();
    try testing.expectEqual(@as(usize, 0), run.result.eval.output.bar_count);
    try testing.expectEqual(@as(usize, 0), run.result.module.instructions.len);
}
