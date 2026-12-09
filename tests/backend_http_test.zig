// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Phase 1 in-process HTTP tests. No sockets, no server start.
//!
//! The health/stats assertions compare against the frozen phase-1 corpus cases
//! and ignore exactly the rules-v5 volatile fields (timestamp, version,
//! git_sha, cache paths/counters, session counts, message text).

const std = @import("std");
const app = @import("backend_app");

const health_case = @embedFile("contract/cases/get_health.json");
const health_alias_case = @embedFile("contract/cases/get_health_alias.json");
const stats_case = @embedFile("contract/cases/get_stats.json");

const volatile_scalar_keys = [_][]const u8{
    "timestamp",
    "version",
    "git_sha",
    "disk_cache_dir",
    "source_entries",
    "ir_entries",
    "persisted",
    "sessions",
    "shared",
    "message",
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

fn expectNoHeader(response: app.Response, name: []const u8) !void {
    if (findHeader(response, name) != null) {
        std.debug.print("unexpected header: {s}\n", .{name});
        return error.TestUnexpectedHeader;
    }
}

fn isVolatileScalar(key: []const u8, value: std.json.Value) bool {
    switch (value) {
        .object, .array => return false,
        else => {},
    }
    for (volatile_scalar_keys) |candidate| {
        if (std.mem.eql(u8, key, candidate)) return true;
    }
    return false;
}

fn numbersEqual(expected: std.json.Value, actual: std.json.Value) bool {
    const e: f64 = switch (expected) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => return false,
    };
    const a: f64 = switch (actual) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => return false,
    };
    return e == a;
}

fn expectJsonEqual(expected: std.json.Value, actual: std.json.Value, key: []const u8) !void {
    switch (expected) {
        .object => |expected_object| {
            if (actual != .object) {
                std.debug.print("expected object at {s}\n", .{key});
                return error.TestJsonMismatch;
            }
            var it = expected_object.iterator();
            while (it.next()) |entry| {
                const child_key = entry.key_ptr.*;
                const child_expected = entry.value_ptr.*;
                if (isVolatileScalar(child_key, child_expected)) continue;
                const child_actual = actual.object.get(child_key) orelse {
                    std.debug.print("missing JSON field: {s}\n", .{child_key});
                    return error.TestJsonMismatch;
                };
                try expectJsonEqual(child_expected, child_actual, child_key);
            }
        },
        .array => |expected_items| {
            if (actual != .array or actual.array.items.len != expected_items.items.len) {
                std.debug.print("array length mismatch at {s}\n", .{key});
                return error.TestJsonMismatch;
            }
            for (expected_items.items, actual.array.items) |child_expected, child_actual| {
                try expectJsonEqual(child_expected, child_actual, key);
            }
        },
        .string => |expected_string| {
            if (actual != .string or !std.mem.eql(u8, expected_string, actual.string)) {
                std.debug.print("string mismatch at {s}: expected {s}\n", .{ key, expected_string });
                return error.TestJsonMismatch;
            }
        },
        .integer, .float => {
            if (!numbersEqual(expected, actual)) {
                std.debug.print("number mismatch at {s}\n", .{key});
                return error.TestJsonMismatch;
            }
        },
        .bool => |expected_bool| {
            if (actual != .bool or expected_bool != actual.bool) {
                std.debug.print("bool mismatch at {s}\n", .{key});
                return error.TestJsonMismatch;
            }
        },
        .null => {
            if (actual != .null) {
                std.debug.print("null mismatch at {s}\n", .{key});
                return error.TestJsonMismatch;
            }
        },
        .number_string => |expected_string| {
            if (actual != .number_string or !std.mem.eql(u8, expected_string, actual.number_string)) {
                std.debug.print("number_string mismatch at {s}\n", .{key});
                return error.TestJsonMismatch;
            }
        },
    }
}

fn expectCase(
    allocator: std.mem.Allocator,
    case_json: []const u8,
    request: app.Request,
) !void {
    var case = try parseJson(allocator, case_json);
    defer case.deinit();
    const expected = case.value.object.get("expected").?;
    const expected_status = expected.object.get("status").?.integer;
    const expected_json = expected.object.get("json").?;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const response = try app.handleRequest(arena.allocator(), request);

    try std.testing.expectEqual(@as(u16, @intCast(expected_status)), @backingInt(response.status));
    try expectHeader(response, "content-type", "application/json");

    var actual = try parseJson(allocator, response.body);
    defer actual.deinit();
    try expectJsonEqual(expected_json, actual.value, "$");
}

fn expectErrorEnvelope(response: app.Response, status: std.http.Status, code: []const u8) !void {
    try std.testing.expectEqual(status, response.status);
    try expectHeader(response, "content-type", "application/json");

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("error", parsed.value.object.get("status").?.string);
    try std.testing.expectEqualStrings(code, parsed.value.object.get("code").?.string);
    const message = parsed.value.object.get("message").?;
    try std.testing.expect(message == .string and message.string.len != 0);
}

test "GET / matches the frozen health corpus" {
    const request: app.Request = .{ .method = .GET, .target = "/" };
    try expectCase(std.testing.allocator, health_case, request);
}

test "GET /health matches the frozen alias corpus" {
    const request: app.Request = .{ .method = .GET, .target = "/health" };
    try expectCase(std.testing.allocator, health_alias_case, request);
}

test "GET /stats matches the frozen stats corpus" {
    const request: app.Request = .{ .method = .GET, .target = "/stats" };
    try expectCase(std.testing.allocator, stats_case, request);
}

test "health ignores the query string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try app.handleRequest(arena.allocator(), .{
        .method = .GET,
        .target = "/health?probe=1",
    });
    try std.testing.expectEqual(.ok, response.status);
    try expectHeader(response, "content-type", "application/json");
}

test "unknown path is a JSON 404 envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try app.handleRequest(arena.allocator(), .{
        .method = .GET,
        .target = "/does-not-exist",
    });
    try expectErrorEnvelope(response, .not_found, "NOT_FOUND");
}

test "known path with the wrong method is a 405 with Allow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try app.handleRequest(arena.allocator(), .{
        .method = .POST,
        .target = "/",
    });
    try expectErrorEnvelope(response, .method_not_allowed, "METHOD_NOT_ALLOWED");
    const allow = findHeader(response, "allow") orelse return error.TestExpectedHeader;
    try std.testing.expect(std.mem.indexOf(u8, allow, "GET") != null);
}

test "DELETE /stats is a 405" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try app.handleRequest(arena.allocator(), .{
        .method = .DELETE,
        .target = "/stats",
    });
    try expectErrorEnvelope(response, .method_not_allowed, "METHOD_NOT_ALLOWED");
}

test "body cap constant is 5 MB" {
    try std.testing.expectEqual(@as(usize, 5 * 1024 * 1024), app.max_body_bytes);
}

test "body over the cap is a 413 before routing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try app.handleRequestWithConfig(arena.allocator(), .{
        .method = .POST,
        .target = "/",
        .body = "123456789",
    }, .{ .max_body_bytes = 8 });
    try expectErrorEnvelope(response, .payload_too_large, "BODY_TOO_LARGE");
}

test "500 envelope is the shared error shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const response = try app.errorResponse(
        arena.allocator(),
        .internal_server_error,
        "INTERNAL",
        "boom",
        "req-test",
        &.{},
    );
    try expectErrorEnvelope(response, .internal_server_error, "INTERNAL");
}

test "CORS echoes any origin on free paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const headers = [_]std.http.Header{
        .{ .name = "Origin", .value = "https://axis.example" },
    };
    const response = try app.handleRequest(arena.allocator(), .{
        .method = .GET,
        .target = "/health",
        .headers = &headers,
    });
    try expectHeader(response, "access-control-allow-origin", "https://axis.example");
    try expectHeader(response, "vary", "Origin");
}

test "CORS uses the allowlist on non-free paths" {
    const headers = [_]std.http.Header{
        .{ .name = "Origin", .value = "https://allowed.example" },
    };
    const allowed = [_][]const u8{"https://allowed.example"};

    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const response = try app.handleRequestWithConfig(arena.allocator(), .{
            .method = .GET,
            .target = "/stats",
            .headers = &headers,
        }, .{ .allowed_origins = &allowed });
        try expectHeader(response, "access-control-allow-origin", "https://allowed.example");
    }

    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const response = try app.handleRequestWithConfig(arena.allocator(), .{
            .method = .GET,
            .target = "/stats",
            .headers = &headers,
        }, .{ .allowed_origins = &.{"https://other.example"} });
        try expectNoHeader(response, "access-control-allow-origin");
    }
}

test "OPTIONS preflight is 204 with the CORS header matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const headers = [_]std.http.Header{
        .{ .name = "Origin", .value = "https://axis.example" },
        .{ .name = "Access-Control-Request-Method", .value = "GET" },
    };
    const response = try app.handleRequest(arena.allocator(), .{
        .method = .OPTIONS,
        .target = "/",
        .headers = &headers,
    });
    try std.testing.expectEqual(.no_content, response.status);
    try std.testing.expectEqual(@as(usize, 0), response.body.len);
    try expectHeader(response, "access-control-allow-origin", "https://axis.example");
    const methods = findHeader(response, "access-control-allow-methods") orelse
        return error.TestExpectedHeader;
    try std.testing.expect(std.mem.indexOf(u8, methods, "GET") != null);
    const allowed_headers = findHeader(response, "access-control-allow-headers") orelse
        return error.TestExpectedHeader;
    try std.testing.expect(std.mem.indexOf(u8, allowed_headers, "X-Api-Key") != null);
    try expectNoHeader(response, "content-type");
}

test "request id is echoed when supplied and generated otherwise" {
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const headers = [_]std.http.Header{
            .{ .name = "X-Request-Id", .value = "trace-42" },
        };
        const response = try app.handleRequest(arena.allocator(), .{
            .method = .GET,
            .target = "/health",
            .headers = &headers,
        });
        try expectHeader(response, "x-request-id", "trace-42");
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const response = try app.handleRequest(arena.allocator(), .{
            .method = .GET,
            .target = "/health",
        });
        const id = findHeader(response, "x-request-id") orelse return error.TestExpectedHeader;
        try std.testing.expect(std.mem.startsWith(u8, id, "req-"));
        try std.testing.expect(id.len > 4);
    }
}

test "unsafe request id is replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const headers = [_]std.http.Header{
        .{ .name = "X-Request-Id", .value = "bad\r\nid" },
    };
    const response = try app.handleRequest(arena.allocator(), .{
        .method = .GET,
        .target = "/health",
        .headers = &headers,
    });
    const id = findHeader(response, "x-request-id") orelse return error.TestExpectedHeader;
    try std.testing.expect(std.mem.startsWith(u8, id, "req-"));
}
