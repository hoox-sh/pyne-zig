// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 3 closeout: the cooperative fuel/check budget
//! (BACKEND-PLAN §7 decision 6) and its 504 mapping.
//!
//! The engine hook is inert when no budget is set (`Options.fuel = null`),
//! which is what the whole 942/942 parity suite runs under; the HTTP layer
//! always sets a budget derived from `timeout_seconds` (request value, else
//! the server default) and answers `504` with `timed_out: true` when it
//! runs out — the owner-decided divergence from the oracle's 500
//! `EXECUTION_ERROR` + `timed_out`.

const std = @import("std");
const app = @import("backend_app");
const run = @import("backend_run");
const pyne = @import("pyne");

const eval = pyne.eval;
const parser = pyne.parser;
const builtins = pyne.builtins;
const ir = pyne.ir;

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};

const bars_json =
    \\[{"time":1700000000,"open":100.0,"high":101.0,"low":99.0,"close":100.5,"volume":1000.0},
    \\ {"time":1700086400,"open":101.0,"high":102.0,"low":100.0,"close":101.5,"volume":1001.0},
    \\ {"time":1700172800,"open":102.0,"high":103.0,"low":101.0,"close":102.5,"volume":1002.0},
    \\ {"time":1700259200,"open":103.0,"high":104.0,"low":102.0,"close":103.5,"volume":1003.0},
    \\ {"time":1700345600,"open":104.0,"high":105.0,"low":103.0,"close":104.5,"volume":1004.0}]
;

fn callRun(allocator: std.mem.Allocator, body: []const u8) !app.Response {
    return app.handleRequest(allocator, .{
        .method = .POST,
        .target = "/run",
        .headers = &json_headers,
        .body = body,
    });
}

fn expectStringField(body: []const u8, allocator: std.mem.Allocator, key: []const u8, want: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const got = parsed.value.object.get(key) orelse {
        std.debug.print("missing key: {s}\n", .{key});
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqualStrings(want, got.string);
}

test "budget: a tiny timeout_seconds answers 504 with timed_out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"plot(close)\",\"data\":{s},\"mode\":\"interpret\",\"timeout_seconds\":1e-9}}",
        .{bars_json},
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.gateway_timeout, response.status);
    try expectStringField(response.body, allocator, "status", "error");
    try expectStringField(response.body, allocator, "code", "EXECUTION_ERROR");
    try expectStringField(response.body, allocator, "error_kind", "timeout");
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.body, .{});
    try std.testing.expectEqual(true, parsed.value.object.get("timed_out").?.bool);
}

test "budget: the default server budget is inert on the corpus bars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // No timeout_seconds: the server default (30 s -> 3e8 fuel) must not
    // trip on the five-bar corpus script.
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"plot(close)\",\"data\":{s},\"mode\":\"interpret\"}}",
        .{bars_json},
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);
    try expectStringField(response.body, allocator, "status", "success");
}

// ---------------------------------------------------------------------------
// Engine-level pins: the hook fires identically on both surfaces and stays
// inert when no budget is set.
// ---------------------------------------------------------------------------

const probe_script = "//@version=6\nindicator(\"f\")\nplot(close)\n";

fn probeBars(allocator: std.mem.Allocator) ![]eval.Bar {
    const bars = try allocator.alloc(eval.Bar, 5);
    for (bars, 0..) |*bar, i| {
        bar.* = .{
            .time = 1700000000 + @as(i64, @intCast(i)) * 86_400,
            .open = 100.0 + @as(f64, @floatFromInt(i)),
            .high = 101.0 + @as(f64, @floatFromInt(i)),
            .low = 99.0 + @as(f64, @floatFromInt(i)),
            .close = 100.5 + @as(f64, @floatFromInt(i)),
            .volume = 1000,
        };
    }
    return bars;
}

fn probeSetup(allocator: std.mem.Allocator) !struct { script: *const pyne.ast.Script, registry: eval.BuiltinRegistry } {
    const parsed = try parser.parse(allocator, probe_script);
    var registry = eval.BuiltinRegistry.init();
    try builtins.registerAll(&registry, allocator);
    return .{ .script = parsed.script, .registry = registry };
}

test "budget: both surfaces exhaust a one-check budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const setup = try probeSetup(allocator);
    const bars = try probeBars(allocator);

    // fuel = 1: the first bar iteration consumes it; the second check
    // trips on both surfaces.
    try std.testing.expectError(
        error.BudgetExhausted,
        eval.evalBarsWithOptions(allocator, setup.script, bars, &setup.registry, .{ .fuel = 1 }),
    );
    try std.testing.expectError(
        error.BudgetExhausted,
        ir.run(allocator, setup.script, bars, &setup.registry, .{ .fuel = 1 }),
    );
}

test "budget: null fuel keeps both surfaces running (parity mode)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const setup = try probeSetup(allocator);
    const bars = try probeBars(allocator);

    var interpreted = try eval.evalBarsWithOptions(allocator, setup.script, bars, &setup.registry, .{});
    defer interpreted.deinit();
    try std.testing.expectEqual(@as(usize, 5), interpreted.output.bar_count);

    const compiled = try ir.run(allocator, setup.script, bars, &setup.registry, .{});
    var compiled_result = compiled;
    defer compiled_result.deinit();
    try std.testing.expectEqual(@as(usize, 5), compiled_result.eval.output.bar_count);
}

test "budget: run module analysed" {
    _ = run;
}
