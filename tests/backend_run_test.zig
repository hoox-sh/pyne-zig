// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 3a-1: `POST /run` request validation.
//!
//! Replays the frozen `post_run_unknown_fields` case, pins the four oracle
//! validator codes and their precedence, and proves a valid
//! `post_run_interpret` body parses into `RunRequest` (5 bars, interpret
//! mode) while the route answers the temporary 501 placeholder. No engine
//! evaluation happens in this phase.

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

test "POST /run: post_run_interpret parses into RunRequest and answers 501" {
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

    const body = try caseBody(allocator, case.value);
    const response = try callRun(allocator, body);
    try expectError(
        response,
        .not_implemented,
        "NOT_IMPLEMENTED",
        "/run evaluation lands in phase 3a-2",
    );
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
