// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 3c: `POST /compile/prewarm`.
//!
//! Replays the frozen corpus case (`post_compile_prewarm`) end-to-end against
//! the expected JSON with the rules-v5 volatile placeholders (`<path>`,
//! `<count>`, `<duration>`), and pins the manual body semantics: the
//! 16-script cap, silent blank/malformed entry drops, per-script parse
//! isolation (`scripts_failed` + `errors[]`, never a request failure),
//! per-call counters, the method/preflight matrix, and the truthy
//! non-object 500 path.

const std = @import("std");
const app = @import("backend_app");
const prewarm = @import("backend_prewarm");

const prewarm_case = @embedFile("contract/cases/post_compile_prewarm.json");

// Referencing the module collects its inline tests (same pattern as
// tests/backend_osal_test.zig).
test "prewarm: module analysed with its unit tests" {
    _ = prewarm;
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

fn callPrewarm(allocator: std.mem.Allocator, body: []const u8, headers: []const std.http.Header) !app.Response {
    return app.handleRequest(allocator, .{
        .method = .POST,
        .target = "/compile/prewarm",
        .headers = headers,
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

/// Semantic JSON comparison against a frozen expected value, honouring the
/// rules-v5 placeholders this route normalizes: `<path>` accepts any string
/// or null, `<count>` any integer or null, `<duration>` any number or null,
/// `<message>` any string. Objects compare unordered with equal key counts;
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
            if (std.mem.eql(u8, text, "<path>") or
                std.mem.eql(u8, text, "<count>") or
                std.mem.eql(u8, text, "<duration>") or
                std.mem.eql(u8, text, "<message>"))
            {
                if (std.mem.eql(u8, text, "<path>")) {
                    try std.testing.expect(actual == .string or actual == .null);
                } else if (std.mem.eql(u8, text, "<count>")) {
                    try std.testing.expect(actual == .integer or actual == .null);
                } else {
                    try std.testing.expect(actual == .integer or actual == .float or actual == .null);
                }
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
// Corpus replay
// ---------------------------------------------------------------------------

test "POST /compile/prewarm replays post_compile_prewarm as 200" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var case = try parseJson(allocator, prewarm_case);
    defer case.deinit();

    const body = try caseBody(allocator, case.value);
    const response = try callPrewarm(allocator, body, &json_headers);

    try std.testing.expectEqual(.ok, response.status);
    try expectHeader(response, "content-type", "application/json");

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const expected = case.value.object.get("expected").?.object.get("json").?;
    try expectJsonMatches(expected, parsed.value);
}

// ---------------------------------------------------------------------------
// Route matrix
// ---------------------------------------------------------------------------

test "POST /compile/prewarm answers method errors and preflight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const get_response = try app.handleRequest(allocator, .{
        .method = .GET,
        .target = "/compile/prewarm",
        .headers = &.{},
        .body = &.{},
    });
    try std.testing.expectEqual(.method_not_allowed, get_response.status);
    try std.testing.expectEqualStrings("POST, OPTIONS", allowHeaderValue(get_response) orelse "");

    const options_response = try app.handleRequest(allocator, .{
        .method = .OPTIONS,
        .target = "/compile/prewarm",
        .headers = &.{},
        .body = &.{},
    });
    try std.testing.expectEqual(.no_content, options_response.status);
}

fn allowHeaderValue(response: app.Response) ?[]const u8 {
    return findHeader(response, "allow");
}

test "POST /compile/prewarm: no JSON content type decodes as an empty body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const response = try callPrewarm(allocator, "", &.{});
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("success", object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 0), object.get("scripts_ok").?.integer);
    try std.testing.expectEqual(@as(i64, 0), object.get("scripts_failed").?.integer);
    try std.testing.expectEqual(@as(usize, 0), object.get("errors").?.array.items.len);
}

test "POST /compile/prewarm: a truthy non-object body is 500 INTERNAL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // The oracle's `dict(request.get_json(silent=True) or {})` raises
    // TypeError on a truthy non-object; this build answers the shared
    // INTERNAL envelope (documented divergence).
    const response = try callPrewarm(allocator, "[1,2]", &json_headers);
    try std.testing.expectEqual(.internal_server_error, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("error", parsed.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("INTERNAL", parsed.value.object.get("code").?.string);
}

// ---------------------------------------------------------------------------
// Manual body semantics over HTTP
// ---------------------------------------------------------------------------

test "POST /compile/prewarm counts a parse failure, keeps 200" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body =
        \\{"scripts": ["plot(close)", "indicator("]}
    ;
    const response = try callPrewarm(allocator, body, &json_headers);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("success", object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 1), object.get("scripts_ok").?.integer);
    try std.testing.expectEqual(@as(i64, 1), object.get("scripts_failed").?.integer);
    const errors = object.get("errors").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), errors.len);
    try std.testing.expect(std.mem.startsWith(u8, errors[0].string, "scripts[1]: Parse Error: "));
    try std.testing.expectEqual(@as(i64, 1), object.get("source_entries").?.integer);
    try std.testing.expectEqual(@as(i64, 1), object.get("ir_entries").?.integer);
}

test "POST /compile/prewarm caps scripts at 16 and drops malformed entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("scripts");
    try js.beginArray();
    for (0..20) |i| try js.print("\"plot({d})\"", .{i});
    try js.write("   ");
    try js.write(42);
    try js.beginObject();
    try js.objectField("script");
    try js.write("//@version=6\nindicator(\"ok\")\nplot(close)");
    try js.endObject();
    try js.endArray();
    try js.objectField("force");
    try js.write(true);
    try js.endObject();
    const body = try aw.toOwnedSlice();

    const response = try callPrewarm(allocator, body, &json_headers);
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(allocator, response.body);
    defer parsed.deinit();
    const object = parsed.value.object;
    // First 16 string entries prewarm; the blank scalar and the integer are
    // dropped before the cap; the object is entry 16+ and never reaches
    // the cap slice.
    try std.testing.expectEqual(@as(i64, 16), object.get("scripts_ok").?.integer);
    try std.testing.expectEqual(@as(i64, 0), object.get("scripts_failed").?.integer);
}
