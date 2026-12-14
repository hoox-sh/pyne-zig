// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 3a: `POST /run` — request validation (3a-1) and interpret
//! evaluation + response envelope (3a-2).
//!
//! Replays both frozen corpus cases (`post_run_unknown_fields` as a 400,
//! `post_run_interpret` end-to-end against the frozen expected JSON with the
//! rules-v5 volatile placeholders), pins the four oracle validator codes and
//! their precedence, the run-plane guards (`NO_SCRIPT`, `NO_DATA`,
//! `INLINE_KEYS_NOT_ALLOWED`, `WEBHOOK_URL_BLOCKED`, `DATA_SOURCE_ERROR`),
//! the mode dispatch, the parse/runtime `EXECUTION_ERROR` classification, and
//! the plot-column packaging (titles, dedupe, OHLC sub-columns, `hline`
//! constant fill, windowing).

const std = @import("std");
const app = @import("backend_app");
const run = @import("backend_run");
const pyne = @import("pyne");

const unknown_fields_case = @embedFile("contract/cases/post_run_unknown_fields.json");
const interpret_case = @embedFile("contract/cases/post_run_interpret.json");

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

fn callRun(allocator: std.mem.Allocator, body: []const u8) !app.Response {
    return app.handleRequest(allocator, .{
        .method = .POST,
        .target = "/run",
        .headers = &json_headers,
        .body = body,
    });
}

fn expectError(
    response: app.Response,
    status: std.http.Status,
    code: []const u8,
    message: []const u8,
) !void {
    try std.testing.expectEqual(status, response.status);
    try expectHeader(response, "content-type", "application/json");

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();

    const object = parsed.value.object;
    try std.testing.expectEqualStrings("error", object.get("status").?.string);
    try std.testing.expectEqualStrings(code, object.get("code").?.string);
    try std.testing.expectEqualStrings(message, object.get("message").?.string);
}

fn expectRunOk(result: run.ParseResult) !run.RunRequest {
    return switch (result) {
        .ok => |request| request,
        .err => |err| {
            std.debug.print("unexpected {s}: {s}\n", .{ err.code.text(), err.message });
            return error.TestUnexpectedResult;
        },
    };
}

/// Parse a request body and validate it. `allocator` must be an arena: the
/// returned request borrows strings from the parsed JSON tree.
fn parseRequestText(allocator: std.mem.Allocator, text: []const u8) !run.RunRequest {
    var parsed = try parseJson(allocator, text);
    defer parsed.deinit();
    return expectRunOk(try run.parseRunRequest(allocator, parsed.value));
}

/// Semantic JSON comparison against a frozen expected value, honouring the
/// rules-v5 volatile placeholders: `<run_id>` accepts any string and
/// `<duration>` any number. Objects compare unordered with equal key counts;
/// numbers compare numerically across the int/float tag boundary.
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
            if (std.mem.eql(u8, text, "<run_id>")) {
                try std.testing.expect(actual == .string);
                return;
            }
            if (std.mem.eql(u8, text, "<duration>")) {
                if (actual != .float and actual != .integer) return error.TestExpectedEqual;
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

// ---------------------------------------------------------------------------
// Corpus replay: the one frozen /run validation case
// ---------------------------------------------------------------------------

test "POST /run replays post_run_unknown_fields as 400 UNKNOWN_FIELDS" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var case = try parseJson(allocator, unknown_fields_case);
    defer case.deinit();

    const body = try caseBody(allocator, case.value);
    const response = try callRun(allocator, body);

    try expectError(
        response,
        .bad_request,
        "UNKNOWN_FIELDS",
        "Unexpected field(s): ['bogus'].",
    );
}

// ---------------------------------------------------------------------------
// Validator code matrix
// ---------------------------------------------------------------------------

test "POST /run: missing script is 400 MISSING_FIELD" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(allocator, "{\"data\":[]}");
    try expectError(
        response,
        .bad_request,
        "MISSING_FIELD",
        "Missing required field: 'script'.",
    );
}

test "POST /run: missing data is 400 MISSING_FIELD" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(allocator, "{\"script\":\"plot(close)\"}");
    try expectError(
        response,
        .bad_request,
        "MISSING_FIELD",
        "Missing required field: 'data'.",
    );
}

test "POST /run: wrong field type is 400 INVALID_FIELD" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const response = try callRun(allocator, "{\"script\":123,\"data\":[]}");
        try expectError(
            response,
            .bad_request,
            "INVALID_FIELD",
            "Field 'script' must be a string.",
        );
    }
    {
        const response = try callRun(allocator, "{\"script\":\"x\",\"data\":\"nope\"}");
        try expectError(
            response,
            .bad_request,
            "INVALID_FIELD",
            "Field 'data' must be a list.",
        );
    }
    {
        const response = try callRun(
            allocator,
            "{\"script\":\"x\",\"data\":[],\"from_bar\":true}",
        );
        try expectError(
            response,
            .bad_request,
            "INVALID_FIELD",
            "Field 'from_bar' must be an integer.",
        );
    }
}

test "POST /run: truthy non-object body is 400 INVALID_BODY" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(allocator, "[1,2,3]");
    try expectError(
        response,
        .bad_request,
        "INVALID_BODY",
        "Request body must be a JSON object.",
    );
}

test "POST /run: required fields win over unknown fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(allocator, "{\"bogus\":1}");
    try expectError(
        response,
        .bad_request,
        "MISSING_FIELD",
        "Missing required field: 'script'.",
    );
}

test "POST /run: unknown fields are sorted like the Python list repr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(
        allocator,
        "{\"script\":\"x\",\"data\":[],\"z\":1,\"a\":2}",
    );
    try expectError(
        response,
        .bad_request,
        "UNKNOWN_FIELDS",
        "Unexpected field(s): ['a', 'z'].",
    );
}

test "POST /run: malformed inline bar names the nested field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(
        allocator,
        "{\"script\":\"x\",\"data\":[{\"time\":1,\"open\":1,\"high\":2,\"low\":0.5}]}",
    );
    try expectError(
        response,
        .bad_request,
        "MISSING_FIELD",
        "Missing required field: 'data[0].close'.",
    );
}

test "POST /run: absent JSON content type decodes as an empty body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Flask `get_json(silent=True)` returns None without a JSON content type;
    // `or {}` then makes this a missing-script error, not INVALID_BODY.
    const response = try app.handleRequest(allocator, .{
        .method = .POST,
        .target = "/run",
        .body = "{\"script\":\"x\",\"data\":[]}",
    });
    try expectError(
        response,
        .bad_request,
        "MISSING_FIELD",
        "Missing required field: 'script'.",
    );
}

test "POST /run: method and preflight are handled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const response = try app.handleRequest(allocator, .{ .method = .GET, .target = "/run" });
        try std.testing.expectEqual(.method_not_allowed, response.status);
        const allow = findHeader(response, "allow") orelse return error.TestExpectedHeader;
        try std.testing.expect(std.mem.indexOf(u8, allow, "POST") != null);
    }
    {
        const response = try app.handleRequest(allocator, .{ .method = .OPTIONS, .target = "/run" });
        try std.testing.expectEqual(.no_content, response.status);
    }
}

// ---------------------------------------------------------------------------
// Valid post_run_interpret request
// ---------------------------------------------------------------------------

test "POST /run: post_run_interpret parses into RunRequest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var case = try parseJson(allocator, interpret_case);
    defer case.deinit();

    const request_json = case.value.object.get("request").?.object.get("json").?;
    const request = try expectRunOk(try run.parseRunRequest(allocator, request_json));

    try std.testing.expectEqualStrings("plot(close)", request.script);
    try std.testing.expectEqualStrings("interpret", request.mode);
    try std.testing.expectEqualStrings("CHART", request.symbol);
    try std.testing.expectEqual(@as(usize, 5), request.data.len);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), request.data[0].time);
    try std.testing.expectEqual(@as(f64, 100.5), request.data[0].close);
    try std.testing.expectEqual(@as(f64, 1_004.0), request.data[4].volume);
}

test "POST /run replays post_run_interpret as 200 with the frozen envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var case = try parseJson(allocator, interpret_case);
    defer case.deinit();

    const body = try caseBody(allocator, case.value);
    const response = try callRun(allocator, body);

    try std.testing.expectEqual(.ok, response.status);
    try expectHeader(response, "content-type", "application/json");

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const expected = case.value.object.get("expected").?.object.get("json").?;
    try expectJsonMatches(expected, parsed.value);
}

test "RunRequest converts inline bars with index-based bar_index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var case = try parseJson(allocator, interpret_case);
    defer case.deinit();

    const request_json = case.value.object.get("request").?.object.get("json").?;
    const request = try expectRunOk(try run.parseRunRequest(allocator, request_json));

    // The explicit type pins the engine type: a backend lookalike would not
    // compile here.
    const bars: []pyne.eval.Bar = try request.toEvalBars(allocator);
    try std.testing.expectEqual(@as(usize, 5), bars.len);

    const expected_times = [_]i64{
        1_700_000_000,
        1_700_086_400,
        1_700_172_800,
        1_700_259_200,
        1_700_345_600,
    };
    const expected_closes = [_]f64{ 100.5, 101.5, 102.5, 103.5, 104.5 };

    for (bars, 0..) |bar, index| {
        const expected_bar_index: i64 = @intCast(index);
        try std.testing.expectEqual(expected_times[index], bar.time);
        try std.testing.expectEqual(expected_closes[index], bar.close);
        try std.testing.expectEqual(expected_bar_index, bar.bar_index);
        try std.testing.expectEqual(@as(f64, 1_000.0 + @as(f64, @floatFromInt(index))), bar.volume);
    }
}

test "RunRequest optional nulls use defaults; int timeout becomes a float" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const request = try parseRequestText(
        allocator,
        "{\"script\":\"x\",\"data\":[],\"symbol\":null,\"mode\":null,\"profiler\":null," ++
            "\"timeout_seconds\":30,\"from_bar\":2,\"to_bar\":4}",
    );

    try std.testing.expectEqualStrings("CHART", request.symbol);
    try std.testing.expectEqualStrings("", request.data_source);
    try std.testing.expectEqualStrings("auto", request.mode);
    try std.testing.expectEqualStrings("", request.webhook_url);
    try std.testing.expectEqualStrings("", request.timeframe);
    try std.testing.expectEqual(false, request.profiler);
    try std.testing.expectEqual(true, request.forward_alerts);
    try std.testing.expectEqual(true, request.alert_last_bar);
    try std.testing.expectEqual(true, request.alert_batch);
    try std.testing.expectEqual(@as(usize, 0), request.libraries.len);
    try std.testing.expect(request.data_options == .object);
    try std.testing.expectEqual(@as(usize, 0), request.data_options.object.count());
    try std.testing.expect(request.inputs == .object);
    try std.testing.expectEqual(@as(usize, 0), request.inputs.object.count());
    try std.testing.expectEqual(@as(?f64, 30.0), request.timeout_seconds);
    try std.testing.expectEqual(@as(?i64, 2), request.from_bar);
    try std.testing.expectEqual(@as(?i64, 4), request.to_bar);
}

test "barToEval injects an arbitrary bar index" {
    const bar: run.BarIn = .{
        .time = 1_700_000_000,
        .open = 100.25,
        .high = 101.5,
        .low = 99.75,
        .close = 100.5,
        .volume = 1_234.5,
    };
    const converted = run.barToEval(bar, 7);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), converted.time);
    try std.testing.expectEqual(@as(f64, 100.25), converted.open);
    try std.testing.expectEqual(@as(f64, 101.5), converted.high);
    try std.testing.expectEqual(@as(f64, 99.75), converted.low);
    try std.testing.expectEqual(@as(f64, 100.5), converted.close);
    try std.testing.expectEqual(@as(f64, 1_234.5), converted.volume);
    try std.testing.expectEqual(@as(i64, 7), converted.bar_index);
}

// ---------------------------------------------------------------------------
// Phase 3a-2: run-plane guards, mode dispatch, error classification
// ---------------------------------------------------------------------------

/// Two inline bars for the evaluation tests.
const two_bars =
    \\[{"time":1700000000,"open":10,"high":11,"low":9,"close":10.5,"volume":100},
    \\ {"time":1700086400,"open":11,"high":12,"low":10,"close":11.5,"volume":101}]
;

/// The five inline bars of the frozen `post_run_interpret` case.
const five_bars =
    \\[{"time":1700000000,"open":100.0,"high":101.0,"low":99.0,"close":100.5,"volume":1000.0},
    \\ {"time":1700086400,"open":101.0,"high":102.0,"low":100.0,"close":101.5,"volume":1001.0},
    \\ {"time":1700172800,"open":102.0,"high":103.0,"low":101.0,"close":102.5,"volume":1002.0},
    \\ {"time":1700259200,"open":103.0,"high":104.0,"low":102.0,"close":103.5,"volume":1003.0},
    \\ {"time":1700345600,"open":104.0,"high":105.0,"low":103.0,"close":104.5,"volume":1004.0}]
;

fn runBody(allocator: std.mem.Allocator, tail: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"plot(close)\",\"data\":{s}{s}}}",
        .{ two_bars, tail },
    );
}

fn runScript(allocator: std.mem.Allocator, script: []const u8, tail: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"{s}\",\"data\":{s}{s}}}",
        .{ script, two_bars, tail },
    );
}

/// Parse a run body into the caller's arena and validate it. The JSON tree
/// stays alive for the request's lifetime; pass an arena allocator.
fn parseRequestArena(allocator: std.mem.Allocator, text: []const u8) !run.RunRequest {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    return expectRunOk(try run.parseRunRequest(allocator, parsed.value));
}

fn expectCode(
    response: app.Response,
    status: std.http.Status,
    code: []const u8,
) !std.json.Parsed(std.json.Value) {
    try std.testing.expectEqual(status, response.status);
    var parsed = try parseJson(std.testing.allocator, response.body);
    errdefer parsed.deinit();
    try std.testing.expectEqualStrings("error", parsed.value.object.get("status").?.string);
    try std.testing.expectEqualStrings(code, parsed.value.object.get("code").?.string);
    return parsed;
}

test "POST /run: empty script is 400 NO_SCRIPT" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(allocator, "{\"script\":\"\",\"data\":[]}");
    var parsed = try expectCode(response, .bad_request, "NO_SCRIPT");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "No 'script' provided.",
        parsed.value.object.get("message").?.string,
    );
}

test "POST /run: empty data is 400 NO_DATA" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callRun(allocator, "{\"script\":\"plot(close)\",\"data\":[]}");
    var parsed = try expectCode(response, .bad_request, "NO_DATA");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "No 'data' provided.",
        parsed.value.object.get("message").?.string,
    );
}

test "POST /run: inline api keys are rejected unless allowed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runBody(allocator, ",\"data_options\":{\"api_key\":\"k\"}");
    const response = try callRun(allocator, body);
    var parsed = try expectCode(response, .bad_request, "INLINE_KEYS_NOT_ALLOWED");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "Inline API keys are not allowed. Use /datafeed/session instead.",
        parsed.value.object.get("message").?.string,
    );

    // `DATAFEED_ALLOW_INLINE_KEYS=1` reaches the evaluator.
    const request = try parseRequestArena(allocator, body);
    const allowed = try run.executeRun(allocator, request, .{ .allow_inline_keys = true });
    try std.testing.expectEqual(.ok, allowed.status);
}

test "POST /run: blocked webhook URLs are rejected; public https passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const body = try runBody(allocator, ",\"webhook_url\":\"http://127.0.0.1:8080/hook\"");
        const response = try callRun(allocator, body);
        var parsed = try expectCode(response, .bad_request, "WEBHOOK_URL_BLOCKED");
        defer parsed.deinit();
        try std.testing.expect(std.mem.startsWith(
            u8,
            parsed.value.object.get("message").?.string,
            "webhook_url is invalid or blocked",
        ));
    }
    {
        const body = try runBody(allocator, ",\"webhook_url\":\"https://example.com/hook\"");
        const response = try callRun(allocator, body);
        try std.testing.expectEqual(.ok, response.status);
    }
    {
        const body = try runBody(allocator, ",\"webhook_url\":\"ftp://example.com/hook\"");
        const response = try callRun(allocator, body);
        var parsed = try expectCode(response, .bad_request, "WEBHOOK_URL_BLOCKED");
        defer parsed.deinit();
    }
    {
        // `ALERT_WEBHOOK_ALLOW_PRIVATE=1` unblocks private targets.
        const body = try runBody(allocator, ",\"webhook_url\":\"http://127.0.0.1:8080/hook\"");
        const request = try parseRequestArena(allocator, body);
        const allowed = try run.executeRun(allocator, request, .{ .allow_private_webhook = true });
        try std.testing.expectEqual(.ok, allowed.status);
    }
}

test "POST /run: non-chart data sources are 400 DATA_SOURCE_ERROR (fail-closed)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runBody(allocator, ",\"data_source\":\"ccxt:binance\"");
    const response = try callRun(allocator, body);
    var parsed = try expectCode(response, .bad_request, "DATA_SOURCE_ERROR");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "Failed to configure data source",
        parsed.value.object.get("message").?.string,
    );
}

test "POST /run: compile mode answers EXECUTION_ERROR like the oracle without a compiler" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runBody(allocator, ",\"mode\":\"compile\"");
    const response = try callRun(allocator, body);
    var parsed = try expectCode(response, .internal_server_error, "EXECUTION_ERROR");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "compile",
        parsed.value.object.get("error_kind").?.string,
    );
    try std.testing.expectEqualStrings(
        "Compile mode unavailable: compiler package unavailable",
        parsed.value.object.get("message").?.string,
    );
    // `_attach_logs_profile` shape: logs + profile + meta on error bodies.
    try std.testing.expect(parsed.value.object.get("logs").? == .array);
    try std.testing.expect(parsed.value.object.get("profile").? == .object);
    try std.testing.expect(parsed.value.object.get("meta").? == .object);
}

test "POST /run: unknown mode answers EXECUTION_ERROR with error_kind=mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runBody(allocator, ",\"mode\":\"fast\"");
    const response = try callRun(allocator, body);
    var parsed = try expectCode(response, .internal_server_error, "EXECUTION_ERROR");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "mode",
        parsed.value.object.get("error_kind").?.string,
    );
    try std.testing.expectEqualStrings(
        "Unknown mode: 'fast' (use interpret|compile|auto)",
        parsed.value.object.get("message").?.string,
    );
    // The oracle's unknown-mode payload carries no logs/profile/meta.
    try std.testing.expect(parsed.value.object.get("logs") == null);
    try std.testing.expect(parsed.value.object.get("profile") == null);
}

test "POST /run: auto mode falls back to interpret with the compile reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runBody(allocator, ",\"mode\":\"auto\"");
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "interpret",
        parsed.value.object.get("mode").?.string,
    );
    try std.testing.expectEqualStrings(
        "interpret",
        parsed.value.object.get("auto_backend").?.string,
    );
    try std.testing.expectEqualStrings(
        "compiler package unavailable",
        parsed.value.object.get("compile_fallback_reason").?.string,
    );
}

test "POST /run: auto mode with inputs overrides routes through interpret" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runBody(allocator, ",\"mode\":\"auto\",\"inputs\":{\"length\":5}");
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "input.* overrides require interpret path",
        parsed.value.object.get("compile_fallback_reason").?.string,
    );
}

test "POST /run: parse diagnostics answer EXECUTION_ERROR with error_kind=parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // The Zig parser records a diagnostic for the unterminated call instead
    // of raising; the oracle raises Parse Error.
    const body = try runScript(allocator, "plot(close", "");
    const response = try callRun(allocator, body);
    var parsed = try expectCode(response, .internal_server_error, "EXECUTION_ERROR");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "parse",
        parsed.value.object.get("error_kind").?.string,
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        parsed.value.object.get("message").?.string,
        "Parse Error: ",
    ));
    const profile = parsed.value.object.get("profile").?.object;
    try std.testing.expectEqual(@as(i64, 2), profile.get("bars").?.integer);
    try std.testing.expectEqualStrings("interpret", profile.get("mode").?.string);
}

test "POST /run: runtime diagnostics answer EXECUTION_ERROR with error_kind=runtime" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runScript(allocator, "runtime.error(\\\"boom\\\")", "");
    const response = try callRun(allocator, body);
    var parsed = try expectCode(response, .internal_server_error, "EXECUTION_ERROR");
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "runtime",
        parsed.value.object.get("error_kind").?.string,
    );
    try std.testing.expectEqualStrings("boom", parsed.value.object.get("message").?.string);
}

// ---------------------------------------------------------------------------
// Phase 3a-2: plot packaging, windowing, logs, alerts
// ---------------------------------------------------------------------------

fn expectSeries(
    parsed: std.json.Value,
    key: []const u8,
    expected: []const f64,
) !void {
    const series = parsed.object.get("series").?.object;
    const column = series.get(key) orelse {
        std.debug.print("missing series key: {s}\n", .{key});
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(expected.len, column.array.items.len);
    for (column.array.items, expected) |cell, want| {
        const got: f64 = switch (cell) {
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            else => {
                std.debug.print("series cell is not a number: {s}\n", .{@tagName(cell)});
                return error.TestExpectedEqual;
            },
        };
        try std.testing.expectEqual(want, got);
    }
}

test "POST /run: plot packaging — default titles, dedupe, and the first column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Two untitled plots become plot_0/plot_1; a titled one keeps its title;
    // a duplicate title gets the _2 suffix.
    const body = try runScript(
        allocator,
        "plot(close)\\nplot(open)\\nplot(high, \\\"hp\\\")\\nplot(low, \\\"hp\\\")",
        "",
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try expectSeries(parsed.value, "plot_0", &.{ 10.5, 11.5 });
    try expectSeries(parsed.value, "plot_1", &.{ 10.0, 11.0 });
    try expectSeries(parsed.value, "hp", &.{ 11.0, 12.0 });
    try expectSeries(parsed.value, "hp_2", &.{ 9.0, 10.0 });

    // `plots` is the first column.
    const plots = parsed.value.object.get("plots").?.array;
    try std.testing.expectEqual(@as(usize, 2), plots.items.len);
    try std.testing.expectEqual(@as(f64, 10.5), plots.items[0].float);

    // plot_meta indexes the columns in creation order.
    const meta = parsed.value.object.get("plot_meta").?.object;
    try std.testing.expectEqual(@as(i64, 0), meta.get("plot_0").?.object.get("index").?.integer);
    try std.testing.expectEqual(@as(i64, 1), meta.get("plot_1").?.object.get("index").?.integer);
    try std.testing.expectEqualStrings(
        "plot",
        meta.get("plot_0").?.object.get("kind").?.string,
    );
    // The deduped entry keeps the original title.
    try std.testing.expectEqualStrings(
        "hp",
        meta.get("hp_2").?.object.get("orig_title").?.string,
    );
}

test "POST /run: plotcandle packs the close column plus OHLC sub-columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runScript(
        allocator,
        "plotcandle(open, high, low, close)\\nplot(close)",
        "",
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();

    // The candle parent is column 0 and the untitled plot after it occupies
    // column 4 (three OHLC sub-columns sit between), exactly like the
    // oracle's `_register_ohlc_site` slot accounting.
    try expectSeries(parsed.value, "candles", &.{ 10.5, 11.5 });
    try expectSeries(parsed.value, "candles.open", &.{ 10.0, 11.0 });
    try expectSeries(parsed.value, "candles.high", &.{ 11.0, 12.0 });
    try expectSeries(parsed.value, "candles.low", &.{ 9.0, 10.0 });
    try expectSeries(parsed.value, "plot_4", &.{ 10.5, 11.5 });

    const meta = parsed.value.object.get("plot_meta").?.object;
    const candle = meta.get("candles").?.object;
    try std.testing.expectEqualStrings("plotcandle", candle.get("kind").?.string);
    try std.testing.expectEqualStrings("candles", candle.get("close").?.string);
    try std.testing.expectEqualStrings("candles.open", candle.get("open").?.string);
    try std.testing.expectEqualStrings("candles.high", candle.get("high").?.string);
    try std.testing.expectEqualStrings("candles.low", candle.get("low").?.string);
    try std.testing.expectEqual(@as(i64, 0), candle.get("index").?.integer);
    try std.testing.expectEqual(@as(i64, 4), meta.get("plot_4").?.object.get("index").?.integer);
}

test "POST /run: hline fills constant gaps and reports the price" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // The hline site runs on every bar here, so the constant fill is not
    // observable through gaps; the meta price and kind are.
    const body = try runScript(allocator, "hline(42.5, \\\"level\\\")", "");
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try expectSeries(parsed.value, "level", &.{ 42.5, 42.5 });
    const meta = parsed.value.object.get("plot_meta").?.object;
    const level = meta.get("level").?.object;
    try std.testing.expectEqualStrings("hline", level.get("kind").?.string);
    try std.testing.expectEqual(@as(f64, 42.5), level.get("price").?.float);
}

test "POST /run: bgcolor cells are color text; plotshape cells are true/null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runScript(
        allocator,
        "bgcolor(#ff0000)\\nplotshape(close > 10)",
        "",
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const series = parsed.value.object.get("series").?.object;

    const bg = series.get("bgcolor").?.array;
    try std.testing.expectEqualStrings("#ff0000", bg.items[0].string);
    try std.testing.expectEqualStrings("#ff0000", bg.items[1].string);

    const shape = series.get("shape").?.array;
    try std.testing.expect(shape.items[0] == .bool and shape.items[0].bool == true);
    try std.testing.expect(shape.items[1] == .bool and shape.items[1].bool == true);
}

test "POST /run: windowing slices series but keeps the evaluated count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"plot(close)\",\"data\":{s},\"from_bar\":1,\"to_bar\":3}}",
        .{five_bars},
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();

    // `count` stays the number of bars evaluated (5 bars of inline data).
    try std.testing.expectEqual(@as(i64, 5), parsed.value.object.get("count").?.integer);

    const series = parsed.value.object.get("series").?.object;
    try std.testing.expectEqual(@as(usize, 3), series.get("plot_0").?.array.items.len);

    const plots = parsed.value.object.get("plots").?.array;
    try std.testing.expectEqual(@as(usize, 3), plots.items.len);
    try std.testing.expectEqual(@as(f64, 101.5), plots.items[0].float);

    const window = parsed.value.object.get("window").?.object;
    try std.testing.expectEqual(@as(i64, 1), window.get("from_bar").?.integer);
    try std.testing.expectEqual(@as(i64, 3), window.get("to_bar").?.integer);
    try std.testing.expectEqual(@as(i64, 3), window.get("bars").?.integer);
    try std.testing.expectEqual(@as(i64, 5), window.get("total_bars").?.integer);

    // The top-level profile keeps the full bar count; the meta copy is
    // rewritten and flagged (`_mark_profile_windowed`).
    try std.testing.expectEqual(
        @as(i64, 5),
        parsed.value.object.get("profile").?.object.get("bars").?.integer,
    );
    const meta_profile = parsed.value.object.get("meta").?.object.get("profile").?.object;
    try std.testing.expectEqual(@as(i64, 3), meta_profile.get("bars").?.integer);
    try std.testing.expectEqual(true, meta_profile.get("windowed").?.bool);
}

test "POST /run: log records and alert firings export in the oracle shapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runScript(
        allocator,
        "log.info(\\\"hello\\\")\\nalertcondition(close > 10, title=\\\"Up\\\", message=\\\"rising\\\")",
        "",
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();

    const logs = parsed.value.object.get("logs").?.array;
    try std.testing.expectEqual(@as(usize, 2), logs.items.len);
    try std.testing.expectEqualStrings("info", logs.items[0].object.get("level").?.string);
    try std.testing.expectEqualStrings("hello", logs.items[0].object.get("message").?.string);

    const alerts = parsed.value.object.get("alerts").?.array;
    try std.testing.expectEqual(@as(usize, 2), alerts.items.len);
    const alert = alerts.items[0].object;
    try std.testing.expectEqualStrings("Up", alert.get("title").?.string);
    try std.testing.expectEqualStrings("rising", alert.get("message").?.string);
    try std.testing.expectEqualStrings("once_per_bar", alert.get("freq").?.string);
    try std.testing.expectEqualStrings("alertcondition", alert.get("source").?.string);
    try std.testing.expect(alert.get("time").? == .integer);
    try std.testing.expect(alert.get("script_id").? == .string);
    try std.testing.expect(alert.get("run_id").? == .string);
}

test "POST /run: script_id is the sha256 prefix of the source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try runScript(allocator, "plot(open)", "");
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    // The frozen `post_run_batch` corpus pins this id for `plot(open)`.
    try std.testing.expectEqualStrings(
        "68ab907900f53e91",
        parsed.value.object.get("script_id").?.string,
    );
}

// ---------------------------------------------------------------------------
// Phase 3a-2 extensions: windowing edges and sparse OHLC columns
// ---------------------------------------------------------------------------

test "POST /run: negative window indices follow Python slicing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // from_bar -2 over 5 bars resolves to bars 3..4 (the last two).
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"plot(close)\",\"data\":{s},\"from_bar\":-2}}",
        .{five_bars},
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 5), parsed.value.object.get("count").?.integer);
    try expectSeries(parsed.value, "plot_0", &.{ 103.5, 104.5 });

    const window = parsed.value.object.get("window").?.object;
    try std.testing.expectEqual(@as(i64, 3), window.get("from_bar").?.integer);
    try std.testing.expectEqual(@as(i64, 4), window.get("to_bar").?.integer);
    try std.testing.expectEqual(@as(i64, 2), window.get("bars").?.integer);
    try std.testing.expectEqual(@as(i64, 5), window.get("total_bars").?.integer);
}

test "POST /run: to_bar alone windows to the prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"plot(close)\",\"data\":{s},\"to_bar\":1}}",
        .{five_bars},
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try expectSeries(parsed.value, "plot_0", &.{ 100.5, 101.5 });
    const window = parsed.value.object.get("window").?.object;
    try std.testing.expectEqual(@as(i64, 0), window.get("from_bar").?.integer);
    try std.testing.expectEqual(@as(i64, 1), window.get("to_bar").?.integer);
}

test "POST /run: a whole-range window returns the untouched envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // normalize_window returns null for lo=0, hi=n-1: no window key, no
    // windowed profile flag — byte-identical to the unwindowed path.
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"plot(close)\",\"data\":{s},\"from_bar\":0,\"to_bar\":4}}",
        .{five_bars},
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("window") == null);
    try expectSeries(parsed.value, "plot_0", &.{ 100.5, 101.5, 102.5, 103.5, 104.5 });
    try std.testing.expect(parsed.value.object.get("meta").?.object.get("profile").?.object.get("windowed") == null);
}

test "POST /run: a plotcandle site that skips bars emits null cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // The engine pads a column with `na` for bars where the call site did
    // not run; the packer maps those to null in the parent and every OHLC
    // sub-column.
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"script\":\"if bar_index > 0\\n    plotcandle(open, high, low, close)\",\"data\":{s}}}",
        .{five_bars},
    );
    const response = try callRun(allocator, body);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const series = parsed.value.object.get("series").?.object;
    const candles = series.get("candles").?.array;
    try std.testing.expectEqual(@as(usize, 5), candles.items.len);
    try std.testing.expect(candles.items[0] == .null);
    try std.testing.expectEqual(@as(f64, 101.5), candles.items[1].float);

    for ([_][]const u8{ "candles.open", "candles.high", "candles.low" }) |key| {
        const cells = series.get(key).?.array;
        try std.testing.expectEqual(@as(usize, 5), cells.items.len);
        try std.testing.expect(cells.items[0] == .null);
        try std.testing.expect(cells.items[4] != .null);
    }
}
