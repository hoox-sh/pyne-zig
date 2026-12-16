// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 3d: `POST /optimize`.
//!
//! Replays both frozen corpus cases — `post_optimize` end-to-end against the
//! expected study envelope with the rules-v5 volatile placeholders (the
//! seed-7 MT19937 must reproduce the pinned params Period 3 then 2), and
//! `post_optimize_invalid_objective` as the exact 400 `INVALID_OBJECTIVE`
//! study error. Pins the bit-exact CPython 3.14 MT19937 port (seed 7 / 0 /
//! -7 / 2^64+7 sequences across every primitive the samplers use), the
//! route guard matrix, and the unit helpers (`pyRound` banker's rounding,
//! Python `repr`, the strategy-declaration check).

const std = @import("std");
const app = @import("backend_app");
const optimize = @import("backend_optimize");
const rng = @import("backend_optimize_rng");

const optimize_case = @embedFile("contract/cases/post_optimize.json");
const invalid_objective_case = @embedFile("contract/cases/post_optimize_invalid_objective.json");

// Referencing the modules forces their top-level analysis (naming every pub
// decl). `zig build test` does NOT collect inline tests from named modules,
// so this file owns the optimize unit tests as well as the route tests.
test "optimize: modules analysed" {
    _ = optimize;
    _ = rng;
}

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};

fn parseJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

fn findHeader(response: app.Response, name: []const u8) ?[]const u8 {
    for (response.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn expectHeader(response: app.Response, name: []const u8, value: []const u8) !void {
    const actual = findHeader(response, name) orelse {
        std.debug.print("missing header: {s}\n", .{name});
        return error.TestExpectedHeader;
    };
    try std.testing.expectEqualStrings(value, actual);
}

fn callOptimize(allocator: std.mem.Allocator, body: []const u8) !app.Response {
    return app.handleRequest(allocator, .{
        .method = .POST,
        .target = "/optimize",
        .headers = &json_headers,
        .body = body,
    });
}

/// Serialize the `request.json` payload from a frozen corpus case.
fn caseBody(allocator: std.mem.Allocator, case_value: std.json.Value) ![]u8 {
    const request = case_value.object.get("request").?.object;
    const json_value = request.get("json").?;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.write(json_value);
    return aw.toOwnedSlice();
}

/// The five frozen contract bars shared by the guard tests below.
const bars_json =
    \\[{"time":1700000000,"open":100.0,"high":101.0,"low":99.0,"close":100.5,"volume":1000.0},
    \\ {"time":1700086400,"open":101.0,"high":102.0,"low":100.0,"close":101.5,"volume":1001.0},
    \\ {"time":1700172800,"open":102.0,"high":103.0,"low":101.0,"close":102.5,"volume":1002.0},
    \\ {"time":1700259200,"open":103.0,"high":104.0,"low":102.0,"close":103.5,"volume":1003.0},
    \\ {"time":1700345600,"open":104.0,"high":105.0,"low":103.0,"close":104.5,"volume":1004.0}]
;

/// A minimal strategy script for the guard matrix (passes the declaration
/// check; the trials themselves are not under test there). Newlines are
/// JSON escapes — this constant is spliced into request bodies verbatim.
const strategy_script = "//@version=6\\nstrategy(\\\"s\\\")\\nplot(close)\\n";

/// Semantic JSON comparison against a frozen expected value, honouring the
/// rules-v5 placeholders this route normalizes: `<run_id>` and `<message>`
/// accept any string, `<duration>` any number or null, `<count>` any integer
/// or null. Objects compare unordered with equal key counts; numbers
/// compare numerically across the int/float tag boundary.
fn expectJsonMatches(expected: std.json.Value, actual: std.json.Value) !void {
    switch (expected) {
        .null => try std.testing.expect(actual == .null),
        .bool => |flag| {
            try std.testing.expect(actual == .bool);
            try std.testing.expectEqual(flag, actual.bool);
        },
        .integer => |n| try expectNumberMatches(@floatFromInt(n), actual),
        .float => |n| try expectNumberMatches(n, actual),
        .number_string => |text| {
            const n = std.fmt.parseFloat(f64, text) catch return error.TestExpectedEqual;
            try expectNumberMatches(n, actual);
        },
        .string => |text| {
            if (std.mem.eql(u8, text, "<run_id>") or std.mem.eql(u8, text, "<message>")) {
                try std.testing.expect(actual == .string);
                return;
            }
            if (std.mem.eql(u8, text, "<count>")) {
                try std.testing.expect(actual == .integer or actual == .null);
                return;
            }
            if (std.mem.eql(u8, text, "<duration>")) {
                try std.testing.expect(actual == .integer or actual == .float or actual == .null);
                return;
            }
            try std.testing.expectEqualStrings(text, actual.string);
        },
        .array => |items| {
            try std.testing.expect(actual == .array);
            try std.testing.expectEqual(items.items.len, actual.array.items.len);
            for (items.items, actual.array.items) |want, got| {
                try expectJsonMatches(want, got);
            }
        },
        .object => |obj| {
            try std.testing.expect(actual == .object);
            try std.testing.expectEqual(obj.count(), actual.object.count());
            var iterator = obj.iterator();
            while (iterator.next()) |entry| {
                const got = actual.object.get(entry.key_ptr.*) orelse {
                    std.debug.print("missing key: {s}\n", .{entry.key_ptr.*});
                    return error.TestExpectedEqual;
                };
                try expectJsonMatches(entry.value_ptr.*, got);
            }
        },
    }
}

fn expectNumberMatches(expected: f64, actual: std.json.Value) !void {
    const got: f64 = switch (actual) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => {
            std.debug.print("expected a number, found {s}\n", .{@tagName(actual)});
            return error.TestExpectedEqual;
        },
    };
    if (expected != got) {
        std.debug.print("expected {d}, found {d}\n", .{ expected, got });
        return error.TestExpectedEqual;
    }
}

/// Both optimize error shapes (the flat shared envelope and the study
/// envelope) carry a top-level `code` + `status:"error"`.
fn expectError(response: app.Response, status: std.http.Status, code: []const u8) !void {
    try std.testing.expectEqual(status, response.status);
    try expectHeader(response, "content-type", "application/json");

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();

    const object = parsed.value.object;
    try std.testing.expectEqualStrings("error", object.get("status").?.string);
    try std.testing.expectEqualStrings(code, object.get("code").?.string);
}

// ---------------------------------------------------------------------------
// Corpus replay
// ---------------------------------------------------------------------------

test "optimize replays the frozen success case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parseJson(allocator, optimize_case);
    const case_value = parsed.value;

    const response = try callOptimize(allocator, try caseBody(allocator, case_value));
    try std.testing.expectEqual(.ok, response.status);
    try expectHeader(response, "content-type", "application/json");

    const actual = try parseJson(allocator, response.body);
    try expectJsonMatches(case_value.object.get("expected").?.object.get("json").?, actual.value);
}

test "optimize replays the frozen INVALID_OBJECTIVE case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parseJson(allocator, invalid_objective_case);
    const case_value = parsed.value;

    const response = try callOptimize(allocator, try caseBody(allocator, case_value));
    try std.testing.expectEqual(.bad_request, response.status);
    try expectHeader(response, "content-type", "application/json");

    const actual = try parseJson(allocator, response.body);
    try expectJsonMatches(case_value.object.get("expected").?.object.get("json").?, actual.value);
}

// ---------------------------------------------------------------------------
// MT19937 pins (CPython 3.14.10, captured on this machine)
// ---------------------------------------------------------------------------

test "mt19937: seed 7 random() sequence" {
    var r = rng.Mt19937.init(7);
    const expected = [_]f64{
        0.32383276483316237, 0.15084917392450192, 0.6509344730398537,
        0.07243628666754276, 0.5358820043066892,
    };
    for (expected) |pin| try std.testing.expectEqual(pin, r.random());
}

test "mt19937: seed 7 randint / randrange / getrandbits" {
    // Each group re-seeds — the pins were captured from fresh Random(7)
    // instances per primitive, so the port must replay the same streams.
    var r = rng.Mt19937.init(7);
    const ints = [_]i64{ 3, 2, 4, 6, 1, 1, 5, 1 };
    for (ints) |pin| try std.testing.expectEqual(pin, r.randint(1, 6));

    r = rng.Mt19937.init(7);
    const ranges = [_]u32{ 5, 2, 6, 0, 1, 8, 1, 5 };
    for (ranges) |pin| try std.testing.expectEqual(pin, r.randrange(10));

    r = rng.Mt19937.init(7);
    const words = [_]u32{ 1390851128, 4071050724, 647892279, 1695753998 };
    for (words) |pin| try std.testing.expectEqual(pin, r.getrandbits(32));

    r = rng.Mt19937.init(7);
    const bits = [_]u32{ 0, 1, 0, 0, 1, 0, 0, 1 };
    for (bits) |pin| try std.testing.expectEqual(pin, r.getrandbits(1));
}

test "mt19937: seed 7 uniform is bit-exact" {
    var r = rng.Mt19937.init(7);
    const pins = [_][]const u8{
        "2.647665529666325",  "2.301698347849004",
        "3.3018689460797077", "2.1448725733350855",
        "3.0717640086133784", "2.731377833825171",
    };
    for (pins) |pin| {
        const want = try std.fmt.parseFloat(f64, pin);
        try std.testing.expectEqual(want, r.uniform(2.0, 4.0));
    }
}

test "mt19937: seed 7 gauss is bit-exact" {
    var r = rng.Mt19937.init(7);
    const pins = [_][]const u8{
        "-0x1.06057b7a4b411p-2", "0x1.05da59e8cdf2bp-1",
        "-0x1.cf0b818bf4a85p-3", "-0x1.42a14be7a8b63p-2",
        "-0x1.dc2b58203e26dp-1",
    };
    for (pins) |pin| {
        const want = try std.fmt.parseFloat(f64, pin);
        try std.testing.expectEqual(want, r.gauss(0.0, 1.0));
    }
}

test "mt19937: weighted choice" {
    var r = rng.Mt19937.init(7);
    const pins = [_]usize{ 3, 1, 3, 0, 3, 3 };
    const weights = [_]f64{ 10, 10, 10, 70 };
    for (pins) |pin| try std.testing.expectEqual(pin, r.choice(4, &weights));
}

test "mt19937: seed 0, negative seed, two-word seed" {
    var r0 = rng.Mt19937.init(0);
    for ([_]i64{ 4, 4, 1, 3 }) |pin| try std.testing.expectEqual(pin, r0.randint(1, 6));

    var neg = rng.Mt19937.init(-7);
    for ([_]i64{ 3, 2, 4, 6 }) |pin| try std.testing.expectEqual(pin, neg.randint(1, 6));

    // 2^35+7 needs a two-word init_by_array key (the i64 API's wide path).
    var wide = rng.Mt19937.init((1 << 35) + 7);
    for ([_]i64{ 4, 4, 6, 6 }) |pin| try std.testing.expectEqual(pin, wide.randint(1, 6));
}

test "mt19937: interleaved primitives share one state stream" {
    var r = rng.Mt19937.init(7);
    const ints = [_]i64{ 3, 1, 3 };
    const rands = [_]f64{ 0.9478653606090632, 0.07243628666754276, 0.5827880059033551 };
    const ranges = [_]u32{ 6, 8, 8 };
    const bits = [_]u32{ 42659, 6168, 14070 };
    for (0..3) |i| {
        try std.testing.expectEqual(ints[i], r.randint(1, 6));
        try std.testing.expectEqual(rands[i], r.random());
        try std.testing.expectEqual(ranges[i], r.randrange(10));
        try std.testing.expectEqual(bits[i], r.getrandbits(16));
    }
}

// ---------------------------------------------------------------------------
// Guard matrix (HTTP)
// ---------------------------------------------------------------------------

fn requestText(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]u8 {
    return try std.fmt.allocPrint(allocator, fmt, args);
}

test "optimize: missing script answers MISSING_FIELD (schema first)" {
    // The oracle schema-validates before the route guards, so a missing
    // script is the flat MISSING_FIELD — NO_SCRIPT is unreachable behind the
    // validator, the same class as /run (BACKEND-PLAN 3a).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(allocator, "{{\"data\":{s},\"space\":{{}}}}", .{bars_json});
    const response = try callOptimize(allocator, text);
    try expectError(response, .bad_request, "MISSING_FIELD");
}

test "optimize: empty data answers NO_DATA" {
    // The schema accepts an empty list; the study's guard answers NO_DATA.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(allocator, "{{\"script\":\"{s}\",\"data\":[],\"space\":{{\"params\":[{{\"name\":\"Period\",\"kind\":\"int\",\"min\":1,\"max\":2}}]}}}}", .{strategy_script});
    const response = try callOptimize(allocator, text);
    try expectError(response, .bad_request, "NO_DATA");
}

test "optimize: unknown fields answer UNKNOWN_FIELDS" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(
        allocator,
        "{{\"script\":\"{s}\",\"data\":{s},\"space\":{{\"params\":{{}}}},\"mystery\":1}}",
        .{ strategy_script, bars_json },
    );
    const response = try callOptimize(allocator, text);
    try expectError(response, .bad_request, "UNKNOWN_FIELDS");
}

test "optimize: garbage space answers INVALID_SPACE" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(
        allocator,
        "{{\"script\":\"{s}\",\"data\":{s},\"space\":{{\"params\":\"nope\"}}}}",
        .{ strategy_script, bars_json },
    );
    const response = try callOptimize(allocator, text);
    try expectError(response, .bad_request, "INVALID_SPACE");
}

test "optimize: unknown sampler answers INVALID_SAMPLER" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(
        allocator,
        "{{\"script\":\"{s}\",\"data\":{s},\"space\":{{\"params\":[{{\"name\":\"Period\",\"kind\":\"int\",\"min\":1,\"max\":2}}]}},\"sampler\":\"bogus\"}}",
        .{ strategy_script, bars_json },
    );
    const response = try callOptimize(allocator, text);
    try expectError(response, .bad_request, "INVALID_SAMPLER");
}

test "optimize: an indicator script answers NOT_A_STRATEGY" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(
        allocator,
        "{{\"script\":\"//@version=6\\nindicator(\\\"i\\\")\\nplot(close)\\n\",\"data\":{s},\"space\":{{\"params\":[{{\"name\":\"Period\",\"kind\":\"int\",\"min\":1,\"max\":2}}]}}}}",
        .{bars_json},
    );
    const response = try callOptimize(allocator, text);
    try expectError(response, .bad_request, "NOT_A_STRATEGY");
}

test "optimize: n_trials above the cap is capped with a warning" {
    // The oracle clamps n_trials to MAX_TRIALS with a warning — it does not
    // reject (study.py: `n_trials capped at {MAX_TRIALS}`).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(
        allocator,
        "{{\"script\":\"{s}\",\"data\":{s},\"space\":{{\"params\":[{{\"name\":\"Period\",\"kind\":\"int\",\"min\":1,\"max\":2}}]}},\"n_trials\":201,\"validation\":{{\"mode\":\"in-sample\"}}}}",
        .{ strategy_script, bars_json },
    );
    const response = try callOptimize(allocator, text);
    try std.testing.expectEqual(.ok, response.status);
    const parsed = try parseJson(allocator, response.body);
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("success", object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 200), object.get("n_trials").?.integer);
    const warning = object.get("warning").?.string;
    try std.testing.expect(std.mem.indexOf(u8, warning, "capped") != null);
}

test "optimize: estimated engine runs above the cap answers TOO_MANY_RUNS" {
    // Walk-forward over the 5-bar corpus: 3 folds x 2 x n_trials=200
    // estimates 1200 engine runs > MAX_ENGINE_RUNS (400) — rejected before
    // any trial runs (study.py: `TOO_MANY_RUNS: estimated …`).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try requestText(
        allocator,
        "{{\"script\":\"{s}\",\"data\":{s},\"space\":{{\"params\":[{{\"name\":\"Period\",\"kind\":\"int\",\"min\":1,\"max\":2}}]}},\"n_trials\":200,\"validation\":{{\"mode\":\"walk-forward\",\"train_bars\":2,\"test_bars\":1,\"step_bars\":1}}}}",
        .{ strategy_script, bars_json },
    );
    const response = try callOptimize(allocator, text);
    try expectError(response, .bad_request, "TOO_MANY_RUNS");
}

// ---------------------------------------------------------------------------
// Unit pins
// ---------------------------------------------------------------------------

test "optimize: pyRound is banker's rounding" {
    try std.testing.expectEqual(@as(i64, 0), optimize.pyRound(0.5));
    try std.testing.expectEqual(@as(i64, 2), optimize.pyRound(1.5));
    try std.testing.expectEqual(@as(i64, 2), optimize.pyRound(2.5));
    try std.testing.expectEqual(@as(i64, 4), optimize.pyRound(3.5));
    try std.testing.expectEqual(@as(i64, 0), optimize.pyRound(-0.5));
    try std.testing.expectEqual(@as(i64, -2), optimize.pyRound(-1.5));
    try std.testing.expectEqual(@as(i64, -2), optimize.pyRound(-2.5));
    try std.testing.expectEqual(@as(i64, 3), optimize.pyRound(2.6));
}

test "optimize: pythonRepr matches Python string repr" {
    const allocator = std.testing.allocator;
    const simple = try optimize.pythonRepr(allocator, "bogus");
    defer allocator.free(simple);
    try std.testing.expectEqualStrings("'bogus'", simple);
}

test "optimize: isStrategyScript detects the declaration" {
    try std.testing.expect(optimize.isStrategyScript("//@version=6\nstrategy(\"s\")\nplot(close)\n"));
    try std.testing.expect(!optimize.isStrategyScript("//@version=6\nindicator(\"i\")\nplot(close)\n"));
}
