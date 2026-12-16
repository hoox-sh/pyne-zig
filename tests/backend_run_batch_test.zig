// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 3b: `POST /run/batch`.
//!
//! Replays both frozen corpus cases (`post_run_batch` end-to-end against the
//! expected JSON with the rules-v5 volatile placeholders,
//! `post_run_batch_no_scripts` as the exact 400 `NO_SCRIPTS`), and pins the
//! route semantics: the flat-schema validator matrix, the oracle guard order
//! (`NO_SCRIPTS` → `TOO_MANY_SCRIPTS` → `NO_DATA` → webhook SSRF → jobs
//! normalization → `DATA_SOURCE_ERROR`), the jobs normalization matrix over
//! HTTP (string/object/blank/missing-script variants, `script_{i}` id
//! defaults), per-script failure isolation (`EXECUTION_ERROR` + sanitized
//! message, never the per-script codes), the success/partial envelope, and
//! the exactly-12-key success item.

const std = @import("std");
const app = @import("backend_app");
const run = @import("backend_run");

const batch_case = @embedFile("contract/cases/post_run_batch.json");
const no_scripts_case = @embedFile("contract/cases/post_run_batch_no_scripts.json");

// Referencing the module forces its top-level analysis (naming every pub
// decl). `zig build test` does NOT collect inline tests from named modules,
// so this file owns the batch unit tests as well as the route tests.
test "batch: module analysed" {
    _ = run;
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

fn callBatch(allocator: std.mem.Allocator, body: []const u8) !app.Response {
    return app.handleRequest(allocator, .{
        .method = .POST,
        .target = "/run/batch",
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

/// The five frozen contract bars shared by the corpus cases (and reused by
/// the guard tests below).
const bars_json =
    \\[{"time":1700000000,"open":100.0,"high":101.0,"low":99.0,"close":100.5,"volume":1000.0},
    \\ {"time":1700086400,"open":101.0,"high":102.0,"low":100.0,"close":101.5,"volume":1001.0},
    \\ {"time":1700172800,"open":102.0,"high":103.0,"low":101.0,"close":102.5,"volume":1002.0},
    \\ {"time":1700259200,"open":103.0,"high":104.0,"low":102.0,"close":103.5,"volume":1003.0},
    \\ {"time":1700345600,"open":104.0,"high":105.0,"low":103.0,"close":104.5,"volume":1004.0}]
;

/// Semantic JSON comparison against a frozen expected value, honouring the
/// rules-v5 placeholders this route normalizes: `<run_id>` and `<message>`
/// accept any string, `<duration>` any number or null, `<count>` any integer
/// or null. Objects compare unordered with equal key counts (so a 13th key
/// on a success item fails); numbers compare numerically across the
/// int/float tag boundary.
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

// ---------------------------------------------------------------------------
// Corpus replay
// ---------------------------------------------------------------------------

test "POST /run/batch replays post_run_batch as 200" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var case = try parseJson(allocator, batch_case);
    defer case.deinit();

    const body = try caseBody(allocator, case.value);
    const response = try callBatch(allocator, body);

    try std.testing.expectEqual(.ok, response.status);
    try expectHeader(response, "content-type", "application/json");

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const expected = case.value.object.get("expected").?.object.get("json").?;
    try expectJsonMatches(expected, parsed.value);
}

test "POST /run/batch replays post_run_batch_no_scripts as 400 NO_SCRIPTS" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var case = try parseJson(allocator, no_scripts_case);
    defer case.deinit();

    const body = try caseBody(allocator, case.value);
    const response = try callBatch(allocator, body);

    try expectError(response, .bad_request, "NO_SCRIPTS", "Provide a non-empty 'scripts' array.");
}

// ---------------------------------------------------------------------------
// Flat-schema validator matrix
// ---------------------------------------------------------------------------

test "POST /run/batch validator matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const response = try callBatch(allocator, "{}");
        try expectError(response, .bad_request, "MISSING_FIELD", "Missing required field: 'scripts'.");
    }
    {
        const response = try callBatch(allocator, "{\"scripts\":[]}");
        try expectError(response, .bad_request, "MISSING_FIELD", "Missing required field: 'data'.");
    }
    {
        const response = try callBatch(allocator, "{\"scripts\":\"x\",\"data\":[]}");
        try expectError(response, .bad_request, "INVALID_FIELD", "Field 'scripts' must be a list.");
    }
    {
        // `inputs`/`from_bar`/`to_bar`/`timeframe` are per-script defaults in
        // the batch — the flat schema rejects them.
        const response = try callBatch(
            allocator,
            "{\"scripts\":[],\"data\":[],\"inputs\":{}}",
        );
        try expectError(response, .bad_request, "UNKNOWN_FIELDS", "Unexpected field(s): ['inputs'].");
    }
    {
        // Optional null uses the default.
        const response = try callBatch(
            allocator,
            "{\"scripts\":[{\"script\":\"plot(close)\"}],\"data\":" ++ bars_json ++
                ",\"symbol\":null,\"mode\":null}",
        );
        try std.testing.expectEqual(.ok, response.status);
    }
    {
        const response = try callBatch(allocator, "[1,2]");
        try expectError(
            response,
            .bad_request,
            "INVALID_BODY",
            "Request body must be a JSON object.",
        );
    }
}

// ---------------------------------------------------------------------------
// Guard order
// ---------------------------------------------------------------------------

test "POST /run/batch guards in oracle order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const response = try callBatch(
            allocator,
            "{\"scripts\":[" ++
                "\"plot(close)\",\"plot(close)\",\"plot(close)\",\"plot(close)\"," ++
                "\"plot(close)\",\"plot(close)\",\"plot(close)\",\"plot(close)\"," ++
                "\"plot(close)\"],\"data\":" ++ bars_json ++ "}",
        );
        try expectError(
            response,
            .bad_request,
            "TOO_MANY_SCRIPTS",
            "At most 8 scripts per batch.",
        );
    }
    {
        const response = try callBatch(
            allocator,
            "{\"scripts\":[{\"script\":\"plot(close)\"}],\"data\":[]}",
        );
        try expectError(response, .bad_request, "NO_DATA", "No 'data' provided.");
    }
    {
        const response = try callBatch(
            allocator,
            "{\"scripts\":[{\"script\":\"plot(close)\"}],\"data\":" ++ bars_json ++
                ",\"webhook_url\":\"http://localhost/hook\"}",
        );
        try expectError(response, .bad_request, "WEBHOOK_URL_BLOCKED", "webhook_url is invalid or blocked (private/loopback/metadata hosts are not allowed). Use a public https URL or set ALERT_WEBHOOK_ALLOW_PRIVATE=1 for private demos.");
    }
    {
        const response = try callBatch(
            allocator,
            "{\"scripts\":[42],\"data\":" ++ bars_json ++ "}",
        );
        try expectError(
            response,
            .bad_request,
            "INVALID_SCRIPT",
            "scripts[0] must be a string or object with 'script'.",
        );
    }
    {
        const response = try callBatch(
            allocator,
            "{\"scripts\":[{\"id\":\"x\"}],\"data\":" ++ bars_json ++ "}",
        );
        try expectError(
            response,
            .bad_request,
            "INVALID_SCRIPT",
            "scripts[0].script must be a non-empty string.",
        );
    }
    {
        const response = try callBatch(
            allocator,
            "{\"scripts\":[{\"script\":\" \"}],\"data\":" ++ bars_json ++ "}",
        );
        try expectError(
            response,
            .bad_request,
            "INVALID_SCRIPT",
            "scripts[0].script must be a non-empty string.",
        );
    }
    {
        const response = try callBatch(
            allocator,
            "{\"scripts\":[{\"script\":\"plot(close)\"}],\"data\":" ++ bars_json ++
                ",\"data_source\":\"binance\"}",
        );
        try expectError(
            response,
            .bad_request,
            "DATA_SOURCE_ERROR",
            "Failed to configure data source",
        );
    }
}

// ---------------------------------------------------------------------------
// Jobs normalization over HTTP + per-script isolation
// ---------------------------------------------------------------------------

test "POST /run/batch string entries default to script_{i} ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callBatch(
        allocator,
        "{\"scripts\":[\"plot(close)\",{\"script\":\"plot(open)\"}],\"data\":" ++ bars_json ++ "}",
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("success", object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 2), object.get("count").?.integer);
    try std.testing.expectEqual(@as(i64, 2), object.get("ok").?.integer);
    try std.testing.expectEqualStrings("chart", object.get("data_source").?.string);

    const results = object.get("results").?.array.items;
    try std.testing.expectEqualStrings("script_0", results[0].object.get("id").?.string);
    // The object entry without an id defaults to its index too.
    try std.testing.expectEqualStrings("script_1", results[1].object.get("id").?.string);
    try std.testing.expectEqualStrings("bbde21169efcad82", results[0].object.get("script_id").?.string);
    try std.testing.expectEqualStrings("68ab907900f53e91", results[1].object.get("script_id").?.string);
}

test "POST /run/batch isolates per-script failures as sanitized EXECUTION_ERROR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callBatch(
        allocator,
        "{\"scripts\":[\"plot(close)\",\"indicator(\"],\"data\":" ++ bars_json ++ "}",
    );
    // Per-script failures never fail the batch: HTTP 200, status partial.
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("partial", object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 2), object.get("count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), object.get("ok").?.integer);

    const results = object.get("results").?.array.items;
    // The success item carries EXACTLY the oracle's 12 keys.
    try std.testing.expectEqual(@as(usize, 12), results[0].object.count());
    try std.testing.expectEqualStrings("success", results[0].object.get("status").?.string);

    // The failure item is {id, status, code, message} — the per-script code
    // (here the parse failure) collapses to EXECUTION_ERROR and the message
    // is sanitized (traceback/path lines dropped).
    const failure = results[1].object;
    try std.testing.expectEqual(@as(usize, 4), failure.count());
    try std.testing.expectEqualStrings("script_1", failure.get("id").?.string);
    try std.testing.expectEqualStrings("error", failure.get("status").?.string);
    try std.testing.expectEqualStrings("EXECUTION_ERROR", failure.get("code").?.string);
    const message = failure.get("message").?.string;
    try std.testing.expect(std.mem.startsWith(u8, message, "Parse Error: "));
    try std.testing.expect(std.mem.indexOfScalar(u8, message, '\n') == null);
}

test "POST /run/batch rejects malformed shared bars once, at the batch level" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Documented divergence: the strict frozen `run.schema.json` bar shape
    // (the recorded /run boundary) applies to the shared bars — a clean 400
    // instead of eight identical per-script failures.
    const response = try callBatch(
        allocator,
        "{\"scripts\":[\"plot(close)\"],\"data\":[{\"time\":\"nope\",\"open\":1,\"high\":2,\"low\":0.5,\"close\":1}]}",
    );
    try expectError(
        response,
        .bad_request,
        "INVALID_FIELD",
        "Field 'data[0].time' must be an integer.",
    );
}

// ---------------------------------------------------------------------------
// Route matrix
// ---------------------------------------------------------------------------

test "POST /run/batch answers method errors and preflight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const get_response = try app.handleRequest(allocator, .{
        .method = .GET,
        .target = "/run/batch",
        .headers = &.{},
        .body = &.{},
    });
    try std.testing.expectEqual(.method_not_allowed, get_response.status);
    try std.testing.expectEqualStrings(
        "POST, OPTIONS",
        findHeader(get_response, "allow") orelse "",
    );

    const options_response = try app.handleRequest(allocator, .{
        .method = .OPTIONS,
        .target = "/run/batch",
        .headers = &.{},
        .body = &.{},
    });
    try std.testing.expectEqual(.no_content, options_response.status);
}

// ---------------------------------------------------------------------------
// Unit tests (owned by this file — named-module inline tests are not
// collected by `zig build test`)
// ---------------------------------------------------------------------------

fn parseLeakyValue(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
}

test "batch jobs normalization matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parseLeakyValue(allocator,
        \\["plot(close)",{"script":"plot(open)","id":"custom"},
        \\ {"script":"x"},{"script":"  y  ","id":"  "}]
    );
    const outcome = try run.normalizeBatchJobs(allocator, parsed.array.items);
    const jobs = switch (outcome) {
        .ok => |jobs| jobs,
        .err => |failure| {
            std.debug.print("unexpected {s}: {s}\n", .{ failure.code, failure.message });
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 4), jobs.len);
    try std.testing.expectEqualStrings("script_0", jobs[0].id);
    try std.testing.expectEqualStrings("plot(close)", jobs[0].script);
    try std.testing.expectEqualStrings("custom", jobs[1].id);
    try std.testing.expectEqualStrings("plot(open)", jobs[1].script);
    // A missing/blank id defaults to `script_{i}`; the script text itself
    // keeps its whitespace (the oracle only checks `src.strip()`).
    try std.testing.expectEqualStrings("script_2", jobs[2].id);
    try std.testing.expectEqualStrings("x", jobs[2].script);
    try std.testing.expectEqualStrings("script_3", jobs[3].id);
    try std.testing.expectEqualStrings("  y  ", jobs[3].script);
}

test "batch jobs normalization rejects malformed entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const parsed = try parseLeakyValue(allocator, "[42]");
        const outcome = try run.normalizeBatchJobs(allocator, parsed.array.items);
        try std.testing.expectEqualStrings(
            "scripts[0] must be a string or object with 'script'.",
            outcome.err.message,
        );
        try std.testing.expectEqualStrings("INVALID_SCRIPT", outcome.err.code);
    }
    {
        const parsed = try parseLeakyValue(allocator, "[{}]");
        const outcome = try run.normalizeBatchJobs(allocator, parsed.array.items);
        try std.testing.expectEqualStrings(
            "scripts[0].script must be a non-empty string.",
            outcome.err.message,
        );
    }
    {
        const parsed = try parseLeakyValue(allocator, "[{\"script\":\" \"}]");
        const outcome = try run.normalizeBatchJobs(allocator, parsed.array.items);
        try std.testing.expectEqualStrings(
            "scripts[0].script must be a non-empty string.",
            outcome.err.message,
        );
    }
}

test "batch per-script failure sanitization mirrors the oracle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // A one-line engine message passes through unchanged — including a
    // slash that is not a `.py` path.
    try std.testing.expectEqualStrings(
        "Parse Error: expected ')'",
        try run.sanitizeBatchError(allocator, "Parse Error: expected ')'"),
    );
    try std.testing.expectEqualStrings(
        "Parse Error: unexpected '/' in line 3",
        try run.sanitizeBatchError(allocator, "Parse Error: unexpected '/' in line 3"),
    );

    // Traceback frames and internal `.py`-path lines drop; the last
    // surviving line wins.
    const multiline =
        "Traceback (most recent call last):\n" ++
        "  File \"/srv/app/run.py\", line 3, in run\n" ++
        "RuntimeError: engine exploded\n" ++
        "The above exception was the direct cause of:";
    try std.testing.expectEqualStrings(
        "RuntimeError: engine exploded",
        try run.sanitizeBatchError(allocator, multiline),
    );

    // The 500-byte cap appends "...".
    var long: [600]u8 = undefined;
    @memset(&long, 'a');
    const capped = try run.sanitizeBatchError(allocator, &long);
    try std.testing.expectEqual(@as(usize, 503), capped.len);
    try std.testing.expectEqualStrings("...", capped[500..]);

    // Blank input falls back to the oracle's generic text.
    try std.testing.expectEqualStrings(
        "An error occurred",
        try run.sanitizeBatchError(allocator, " \n\t"),
    );
}
