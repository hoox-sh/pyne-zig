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

// Referencing the module forces its top-level analysis (naming every pub
// decl). Note: `zig build test` does NOT collect inline tests from named
// modules — only the root module's own files contribute test decls — so
// this suite (not `backend/prewarm.zig`) owns the prewarm unit tests below.
test "prewarm: module analysed" {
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

// ---------------------------------------------------------------------------
// Unit tests (owned by this file — named-module inline tests are not
// collected by `zig build test`)
// ---------------------------------------------------------------------------

fn objectWith(allocator: std.mem.Allocator, key: []const u8, value: std.json.Value) !std.json.ObjectMap {
    return std.json.ObjectMap.init(allocator, &[_][]const u8{key}, &[_]std.json.Value{value});
}

fn jsonArray(allocator: std.mem.Allocator, values: []const std.json.Value) !std.json.Value {
    var array = std.json.Array.init(allocator);
    try array.appendSlice(values);
    return .{ .array = array };
}

test "prewarm collectSources caps the source list at 16" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    for (0..20) |i| {
        try items.append(allocator, .{
            .string = try std.fmt.allocPrint(allocator, "plot({d})", .{i}),
        });
    }
    const body = try objectWith(
        allocator,
        "scripts",
        try jsonArray(allocator, items.items),
    );

    const sources = try prewarm.collectSources(allocator, .{ .object = body });
    try std.testing.expectEqual(@as(usize, 16), sources.len);
    try std.testing.expectEqualStrings("plot(0)", sources[0]);
    try std.testing.expectEqualStrings("plot(15)", sources[15]);
}

test "prewarm collectSources drops blank and malformed entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const entries = [_]std.json.Value{
        .{ .string = "plot(close)" },
        .{ .string = "   " },
        .{ .string = "" },
        .{ .integer = 42 },
        .{ .object = try objectWith(allocator, "script", .{ .string = "//@version=6\nindicator(\"x\")" }) },
        .{ .object = try objectWith(allocator, "script", .{ .string = "\t\n " }) },
        .{ .object = try objectWith(allocator, "script", .{ .integer = 1 }) },
        .{ .object = try objectWith(allocator, "other", .{ .string = "plot(1)" }) },
    };

    const body = try objectWith(
        allocator,
        "scripts",
        try jsonArray(allocator, &entries),
    );

    const sources = try prewarm.collectSources(allocator, .{ .object = body });
    try std.testing.expectEqual(@as(usize, 2), sources.len);
    try std.testing.expectEqualStrings("plot(close)", sources[0]);
    try std.testing.expectEqualStrings("//@version=6\nindicator(\"x\")", sources[1]);
}

test "prewarm collectSources ignores a non-list scripts field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try objectWith(allocator, "scripts", .{ .string = "plot(close)" });
    const sources = try prewarm.collectSources(allocator, .{ .object = body });
    try std.testing.expectEqual(@as(usize, 0), sources.len);
}

test "prewarm counts parse failures without failing the request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var stats = prewarm.PrewarmStats{};
    var errors: std.ArrayList([]const u8) = .empty;
    defer {
        for (errors.items) |message| allocator.free(message);
        errors.deinit(allocator);
    }

    try prewarm.prewarm(allocator, &.{ "plot(close)", "indicator(" }, &stats, &errors);

    try std.testing.expect(stats.parser_warmed);
    try std.testing.expect(stats.builtins_warmed);
    try std.testing.expectEqual(@as(usize, 1), stats.scripts_ok);
    try std.testing.expectEqual(@as(usize, 1), stats.scripts_failed);
    try std.testing.expectEqual(@as(usize, 1), errors.items.len);
    try std.testing.expect(std.mem.startsWith(u8, errors.items[0], "scripts[1]: Parse Error: "));
    try std.testing.expectEqual(@as(usize, 1), stats.source_entries);
    try std.testing.expectEqual(@as(usize, 1), stats.ir_entries);
}

test "prewarm counters are per-call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const sources = [_][]const u8{"plot(close)"};

    var first = prewarm.PrewarmStats{};
    var errors: std.ArrayList([]const u8) = .empty;
    defer errors.deinit(allocator);
    try prewarm.prewarm(allocator, &sources, &first, &errors);
    try std.testing.expectEqual(@as(usize, 1), first.source_entries);

    var second = prewarm.PrewarmStats{};
    var more: std.ArrayList([]const u8) = .empty;
    defer more.deinit(allocator);
    try prewarm.prewarm(allocator, &.{}, &second, &more);
    try std.testing.expectEqual(@as(usize, 0), second.source_entries);
    try std.testing.expectEqual(@as(usize, 0), second.scripts_failed);
    try std.testing.expect(second.parser_warmed);
}

test "prewarm truncateError mirrors the 240-byte oracle cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const short = try prewarm.truncateError(allocator, "scripts[0]: Parse Error: x");
    try std.testing.expectEqualStrings("scripts[0]: Parse Error: x", short);

    var long_raw: [300]u8 = undefined;
    @memset(&long_raw, 'a');
    const long = try prewarm.truncateError(allocator, &long_raw);
    try std.testing.expectEqual(@as(usize, 240), long.len);
    try std.testing.expectEqualStrings("...", long[237..]);
}

test "prewarm pyRound2 is banker's rounding to the hundredth" {
    try std.testing.expectEqual(@as(f64, 0.12), prewarm.pyRound2(0.125));
    try std.testing.expectEqual(@as(f64, 0.13), prewarm.pyRound2(0.126));
    try std.testing.expectEqual(@as(f64, 1.0), prewarm.pyRound2(1.0));
    try std.testing.expectEqual(@as(f64, 0.0), prewarm.pyRound2(0.004));
}
