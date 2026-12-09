// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 2c: auth route tests.
//!
//! Covers the exact Python oracle behavior for POST /auth/create_key,
//! GET /auth/usage, and POST /auth/validate: admin fail-closed, tier
//! validation, Bearer/ApiKey/query extraction, 401/429 envelopes, tier_info,
//! and the UTC month reset clock. The auth corpus cases are replayed against
//! the recorded normalized responses with `<placeholder>` wildcards.
//!
//! Deliberate wire divergence (owner decision 5): unlimited tiers emit
//! `calls_remaining: null` instead of Python's non-finite `Infinity`.
//! Rules-v5 records non-finite floats as `<inf>` at the harness boundary, so
//! the free/enterprise unlimited replay maps the live Zig `null` to `<inf>`
//! before semantic comparison; the corpus files are not modified.

const std = @import("std");
const app = @import("backend_app");
const auth = @import("backend_auth");
const key_store = @import("backend_key_store");
const db = @import("backend_db");

const admin = "contract-admin-token";
const fixed_now: i64 = 1_710_506_096; // 2024-03-15T12:34:56Z
const fixed_month_start: i64 = 1_709_251_200; // 2024-03-01T00:00:00Z
const legacy_raw = "pyn_TESTONLY_legacy_contract_fixture_0123456789";
const legacy_key_id = "0f1e2d3c4b5a";

const create_key_success_case = @embedFile("contract/cases/post_auth_create_key_success.json");
const create_key_wrong_token_case = @embedFile("contract/cases/post_auth_create_key_wrong_token.json");
const create_key_invalid_tier_case = @embedFile("contract/cases/post_auth_create_key_invalid_tier.json");
const create_key_unknown_fields_case = @embedFile("contract/cases/post_auth_create_key_unknown_fields.json");
const create_key_forbidden_unset_case = @embedFile("contract/cases/post_auth_create_key_forbidden_unset.json");
const usage_case = @embedFile("contract/cases/get_auth_usage.json");
const usage_unauthorized_case = @embedFile("contract/cases/get_auth_usage_unauthorized.json");
const validate_case = @embedFile("contract/cases/post_auth_validate.json");
const validate_invalid_case = @embedFile("contract/cases/post_auth_validate_invalid.json");
const validate_missing_case = @embedFile("contract/cases/post_auth_validate_missing.json");
const validate_legacy_case = @embedFile("contract/cases/post_auth_validate_legacy.json");

const json_headers = [_]std.http.Header{
    .{ .name = "Content-Type", .value = "application/json" },
};

const admin_json_headers = [_]std.http.Header{
    .{ .name = "Content-Type", .value = "application/json" },
    .{ .name = "X-Admin-Token", .value = admin },
};

fn openTestStore(database: *db.Db, store: *key_store.KeyStore) !void {
    database.* = try db.Db.open(":memory:");
    errdefer database.close();
    store.* = try key_store.KeyStore.init(std.testing.allocator, database);
}

fn closeTestStore(database: *db.Db, store: *key_store.KeyStore) void {
    store.deinit();
    database.close();
}

fn authConfig(admin_token: ?[]const u8, allow_query: bool) app.Config {
    return .{ .auth = .{
        .admin_token = admin_token,
        .allow_api_key_query = allow_query,
        .now_seconds = fixed_now,
    } };
}

fn call(
    allocator: std.mem.Allocator,
    store: ?*key_store.KeyStore,
    method: std.http.Method,
    target: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
    config: app.Config,
) !app.Response {
    var effective = config;
    effective.key_store = store;
    return app.handleRequestWithConfig(allocator, .{
        .method = method,
        .target = target,
        .headers = headers,
        .body = body,
    }, effective);
}

fn parseJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return value.object.get(name).?;
}

fn setStringField(value: std.json.Value, name: []const u8, text: []const u8) !void {
    const slot = value.object.getPtr(name) orelse return error.TestMissingField;
    slot.* = .{ .string = text };
}

fn setIntegerField(value: std.json.Value, name: []const u8, number: i64) !void {
    const slot = value.object.getPtr(name) orelse return error.TestMissingField;
    slot.* = .{ .integer = number };
}

fn expectStringField(value: std.json.Value, name: []const u8, expected: []const u8) !void {
    const found = value.object.get(name) orelse {
        std.debug.print("missing field: {s}\n", .{name});
        return error.TestMissingField;
    };
    if (found != .string) {
        std.debug.print("field is not a string: {s}\n", .{name});
        return error.TestJsonMismatch;
    }
    try std.testing.expectEqualStrings(expected, found.string);
}

fn expectIntegerField(value: std.json.Value, name: []const u8, expected: i64) !void {
    const found = value.object.get(name) orelse {
        std.debug.print("missing field: {s}\n", .{name});
        return error.TestMissingField;
    };
    if (found != .integer) {
        std.debug.print("field is not an integer: {s}\n", .{name});
        return error.TestJsonMismatch;
    }
    try std.testing.expectEqual(expected, found.integer);
}

fn expectNumberField(value: std.json.Value, name: []const u8) !void {
    const found = value.object.get(name) orelse return error.TestMissingField;
    switch (found) {
        .integer, .float => {},
        else => {
            std.debug.print("field is not a number: {s}\n", .{name});
            return error.TestJsonMismatch;
        },
    }
}

fn expectNullField(value: std.json.Value, name: []const u8) !void {
    const found = value.object.get(name) orelse return error.TestMissingField;
    try std.testing.expect(found == .null);
}

fn expectErrorEnvelope(response: app.Response, status: std.http.Status, code: []const u8) !void {
    try std.testing.expectEqual(status, response.status);
    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    try expectStringField(parsed.value, "status", "error");
    try expectStringField(parsed.value, "code", code);
    const message = field(parsed.value, "message");
    try std.testing.expect(message == .string and message.string.len != 0);
}

fn isLowerHex(text: []const u8) bool {
    for (text) |byte| {
        const is_digit = byte >= '0' and byte <= '9';
        const is_hex_alpha = byte >= 'a' and byte <= 'f';
        if (!is_digit and !is_hex_alpha) return false;
    }
    return true;
}

fn rowCount(database: *db.Db) !i64 {
    var statement = try database.prepare("SELECT COUNT(*) FROM api_keys;");
    defer statement.finalize();
    _ = try statement.step();
    return statement.columnInt(0);
}

fn insertLegacyKey(database: *db.Db) !void {
    const hash = key_store.hashKey(legacy_raw);
    var statement = try database.prepare(
        "INSERT INTO api_keys" ++
            " (key_hash, key_fingerprint, key_id, tier, calls_used, calls_limit, created_at, last_used)" ++
            " VALUES (?, '', ?, 'hobby', 3, 5000, 1700000000, 0)",
    );
    defer statement.finalize();
    try statement.bindText(1, &hash);
    try statement.bindText(2, legacy_key_id);
    try std.testing.expect(!try statement.step());
}

fn numbersEqual(expected: std.json.Value, actual: std.json.Value) bool {
    const left: f64 = switch (expected) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => return false,
    };
    const right: f64 = switch (actual) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => return false,
    };
    return left == right;
}

/// Compare a recorded normalized response with the live envelope. Strings of
/// the form `<placeholder>` are wildcards for the volatile fields the corpus
/// normalizes (key ids, counts, timestamps, messages, minted keys).
fn expectNormalized(expected: std.json.Value, actual: std.json.Value) !void {
    switch (expected) {
        .object => |object| {
            if (actual != .object) {
                std.debug.print("expected an object\n", .{});
                return error.TestJsonMismatch;
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const actual_value = actual.object.get(entry.key_ptr.*) orelse {
                    std.debug.print("missing field: {s}\n", .{entry.key_ptr.*});
                    return error.TestJsonMismatch;
                };
                try expectNormalized(entry.value_ptr.*, actual_value);
            }
        },
        .array => |array| {
            if (actual != .array or actual.array.items.len != array.items.len) {
                std.debug.print("array mismatch\n", .{});
                return error.TestJsonMismatch;
            }
            for (array.items, actual.array.items) |expected_item, actual_item| {
                try expectNormalized(expected_item, actual_item);
            }
        },
        .string => |text| {
            if (text.len >= 2 and text[0] == '<' and text[text.len - 1] == '>') return;
            if (actual != .string or !std.mem.eql(u8, text, actual.string)) {
                std.debug.print("string mismatch: expected {s}\n", .{text});
                return error.TestJsonMismatch;
            }
        },
        .integer, .float => {
            if (!numbersEqual(expected, actual)) {
                std.debug.print("number mismatch\n", .{});
                return error.TestJsonMismatch;
            }
        },
        .bool => |flag| {
            if (actual != .bool or actual.bool != flag) {
                std.debug.print("bool mismatch\n", .{});
                return error.TestJsonMismatch;
            }
        },
        .null => {
            if (actual != .null) {
                std.debug.print("null mismatch\n", .{});
                return error.TestJsonMismatch;
            }
        },
        .number_string => |text| {
            if (actual != .number_string or !std.mem.eql(u8, text, actual.number_string)) {
                std.debug.print("number_string mismatch\n", .{});
                return error.TestJsonMismatch;
            }
        },
    }
}

/// Rules-v5 records Python's non-finite floats as `<inf>` at the harness
/// boundary. Python emits `calls_remaining = Infinity` for the unlimited
/// free/enterprise tiers; the Zig boundary emits `null` (owner decision 5).
/// Rewrite the live value to the corpus placeholder only where the expected
/// value is `<inf>`, leaving every other null and every corpus file untouched.
fn normalizeUnlimitedCallsRemaining(expected: std.json.Value, actual: *std.json.Value) void {
    switch (expected) {
        .object => |object| {
            if (actual.* != .object) return;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const actual_value = actual.object.getPtr(entry.key_ptr.*) orelse continue;
                normalizeUnlimitedCallsRemaining(entry.value_ptr.*, actual_value);
            }
        },
        .array => |array| {
            if (actual.* != .array) return;
            const limit = @min(array.items.len, actual.array.items.len);
            for (array.items[0..limit], actual.array.items[0..limit]) |expected_item, *actual_item| {
                normalizeUnlimitedCallsRemaining(expected_item, actual_item);
            }
        },
        .string => |text| {
            if (std.mem.eql(u8, text, "<inf>") and actual.* == .null) {
                actual.* = .{ .string = "<inf>" };
            }
        },
        else => {},
    }
}

fn expectCase(
    allocator: std.mem.Allocator,
    case_json: []const u8,
    response: app.Response,
    expected_key_id: ?[]const u8,
) !void {
    var case = try parseJson(allocator, case_json);
    defer case.deinit();
    const expected = field(case.value, "expected");
    const expected_status = field(expected, "status").integer;
    try std.testing.expectEqual(
        @as(u16, @intCast(expected_status)),
        @backingInt(response.status),
    );

    var actual = try parseJson(allocator, response.body);
    defer actual.deinit();
    try expectNormalized(field(expected, "json"), actual.value);

    if (expected_key_id) |key_id| {
        try expectStringField(actual.value, "key_id", key_id);
    }
}

// ---------------------------------------------------------------------------
// create_key
// ---------------------------------------------------------------------------

test "create_key: 200 with the correct admin token" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/create_key",
        &admin_json_headers,
        "{\"tier\":\"hobby\"}",
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    const root = parsed.value;
    try expectStringField(root, "status", "success");
    try expectStringField(root, "tier", "hobby");
    try expectStringField(
        root,
        "message",
        "Store this API key securely. It will not be shown again.",
    );

    const api_key = field(root, "api_key");
    try std.testing.expect(api_key == .string);
    try std.testing.expect(std.mem.startsWith(u8, api_key.string, key_store.key_prefix));
    try std.testing.expectEqual(key_store.raw_key_len, api_key.string.len);

    const key_id = field(root, "key_id");
    try std.testing.expect(key_id == .string);
    try std.testing.expectEqual(key_store.key_id_len, key_id.string.len);
    try std.testing.expect(isLowerHex(key_id.string));

    var record = (try store.validate(api_key.string)).?;
    defer record.deinit();
    try std.testing.expectEqualStrings(key_id.string, record.key_id);
    try std.testing.expectEqualStrings("hobby", record.tier);
    try std.testing.expectEqual(@as(i64, 5_000), record.calls_limit);
}

test "create_key: 403 when ADMIN_TOKEN is unset or empty" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const tokens = [_]?[]const u8{ null, "", "   " };
    for (tokens) |token| {
        const response = try call(
            arena.allocator(),
            &store,
            .POST,
            "/auth/create_key",
            &admin_json_headers,
            "{\"tier\":\"hobby\"}",
            authConfig(token, false),
        );
        try expectErrorEnvelope(response, .forbidden, "FORBIDDEN");

        var parsed = try parseJson(std.testing.allocator, response.body);
        defer parsed.deinit();
        const message = field(parsed.value, "message").string;
        try std.testing.expect(std.mem.indexOf(u8, message, "disabled") != null);
    }

    try std.testing.expectEqual(@as(i64, 0), try rowCount(&database));
}

test "create_key: 403 with a wrong admin token" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const wrong_headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-Admin-Token", .value = "wrong-admin-token" },
    };
    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/create_key",
        &wrong_headers,
        "{\"tier\":\"hobby\"}",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .forbidden, "FORBIDDEN");
    try std.testing.expectEqual(@as(i64, 0), try rowCount(&database));
}

test "create_key: admin token extraction (X-Admin-Token, Bearer, AdminToken)" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const x_header = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-Admin-Token", .value = "  contract-admin-token  " },
    };
    const bearer_header = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = "Bearer contract-admin-token" },
    };
    const admin_token_header = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = "AdminToken contract-admin-token" },
    };

    const header_sets = [_][]const std.http.Header{
        &x_header,
        &bearer_header,
        &admin_token_header,
    };
    for (header_sets) |headers| {
        const response = try call(
            arena.allocator(),
            &store,
            .POST,
            "/auth/create_key",
            headers,
            "{\"tier\":\"hobby\"}",
            authConfig(admin, false),
        );
        try std.testing.expectEqual(.ok, response.status);
    }

    try std.testing.expectEqual(@as(i64, 3), try rowCount(&database));
}

test "create_key: 400 INVALID_TIER leaves the store empty" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/create_key",
        &admin_json_headers,
        "{\"tier\":\"gold\"}",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .bad_request, "INVALID_TIER");
    try std.testing.expectEqual(@as(i64, 0), try rowCount(&database));
}

test "create_key: unknown body fields are rejected before minting" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/create_key",
        &admin_json_headers,
        "{\"tier\":\"hobby\",\"bogus\":1}",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .bad_request, "UNKNOWN_FIELDS");

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    try expectStringField(parsed.value, "message", "Unexpected field(s): ['bogus'].");
    try std.testing.expectEqual(@as(i64, 0), try rowCount(&database));
}

test "create_key: empty body uses the hobby default" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/create_key",
        &admin_json_headers,
        "",
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    try expectStringField(parsed.value, "tier", "hobby");
}

// ---------------------------------------------------------------------------
// usage
// ---------------------------------------------------------------------------

test "usage: 200 with the usage envelope" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");
    try store.incrementCalls(created.key_id[0..], 3, 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var header_buffer: [256]u8 = undefined;
    const authorization = try std.fmt.bufPrint(
        &header_buffer,
        "Bearer {s}",
        .{created.raw_key[0..]},
    );
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = authorization },
    };

    const response = try call(
        arena.allocator(),
        &store,
        .GET,
        "/auth/usage",
        &headers,
        "",
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    const root = parsed.value;
    try expectStringField(root, "status", "success");
    try expectStringField(root, "key_id", created.key_id[0..]);
    try expectStringField(root, "tier", "hobby");

    const usage = field(root, "usage");
    try expectIntegerField(usage, "calls_used", 3);
    try expectIntegerField(usage, "calls_limit", 5_000);
    try expectIntegerField(usage, "calls_remaining", 4_997);
    try expectNumberField(usage, "last_used");
    try expectNumberField(usage, "created_at");
}

test "usage: missing and invalid keys are 401 UNAUTHORIZED" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        const response = try call(
            arena.allocator(),
            &store,
            .GET,
            "/auth/usage",
            &.{},
            "",
            authConfig(admin, false),
        );
        try expectErrorEnvelope(response, .unauthorized, "UNAUTHORIZED");

        var parsed = try parseJson(std.testing.allocator, response.body);
        defer parsed.deinit();
        try expectStringField(
            parsed.value,
            "message",
            "Invalid or missing API key. Get one at https://pynescript.ai",
        );
    }

    {
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = "Bearer pyn_v2_contract_invalid_key" },
        };
        const response = try call(
            arena.allocator(),
            &store,
            .GET,
            "/auth/usage",
            &headers,
            "",
            authConfig(admin, false),
        );
        try expectErrorEnvelope(response, .unauthorized, "UNAUTHORIZED");
    }
}

test "usage: exhausted quota is 429 RATE_LIMITED with tier_info" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");
    try store.incrementCalls(created.key_id[0..], 5_000, 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var header_buffer: [256]u8 = undefined;
    const authorization = try std.fmt.bufPrint(
        &header_buffer,
        "Bearer {s}",
        .{created.raw_key[0..]},
    );
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = authorization },
    };

    const response = try call(
        arena.allocator(),
        &store,
        .GET,
        "/auth/usage",
        &headers,
        "",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .too_many_requests, "RATE_LIMITED");

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    const root = parsed.value;
    try expectStringField(
        root,
        "message",
        "Monthly limit reached (5000 calls). Upgrade at https://pynescript.ai",
    );

    const tier_info = field(root, "tier_info");
    try expectStringField(tier_info, "tier", "hobby");
    try expectIntegerField(tier_info, "calls_used", 5_000);
    try expectIntegerField(tier_info, "calls_limit", 5_000);
    try expectIntegerField(tier_info, "calls_remaining", 0);
    try expectIntegerField(tier_info, "reset_at", fixed_month_start);
}

test "usage: free tier normalizes unlimited calls_remaining to null" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("free");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var header_buffer: [256]u8 = undefined;
    const authorization = try std.fmt.bufPrint(
        &header_buffer,
        "Bearer {s}",
        .{created.raw_key[0..]},
    );
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = authorization },
    };

    const response = try call(
        arena.allocator(),
        &store,
        .GET,
        "/auth/usage",
        &headers,
        "",
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    const usage = field(parsed.value, "usage");
    try expectIntegerField(usage, "calls_limit", 0);
    try expectNullField(usage, "calls_remaining");
}

// ---------------------------------------------------------------------------
// validate
// ---------------------------------------------------------------------------

test "validate: 200 with active, rate_limited, and tier_info" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body = try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"api_key\":\"{s}\"}}",
        .{created.raw_key[0..]},
    );
    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/validate",
        &json_headers,
        body,
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    const root = parsed.value;
    try expectStringField(root, "status", "success");
    try expectStringField(root, "key_id", created.key_id[0..]);
    try expectStringField(root, "tier", "hobby");
    try std.testing.expect(field(root, "active") == .bool and field(root, "active").bool);
    try std.testing.expect(field(root, "rate_limited") == .bool and !field(root, "rate_limited").bool);

    const tier_info = field(root, "tier_info");
    try expectStringField(tier_info, "tier", "hobby");
    try expectIntegerField(tier_info, "calls_used", 0);
    try expectIntegerField(tier_info, "calls_limit", 5_000);
    try expectIntegerField(tier_info, "calls_remaining", 5_000);
    try expectIntegerField(tier_info, "reset_at", fixed_month_start);
}

test "validate: exhausted quota is still 200 with rate_limited true" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");
    try store.incrementCalls(created.key_id[0..], 5_000, 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body = try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"api_key\":\"{s}\"}}",
        .{created.raw_key[0..]},
    );
    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/validate",
        &json_headers,
        body,
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    try std.testing.expect(field(parsed.value, "rate_limited") == .bool);
    try std.testing.expect(field(parsed.value, "rate_limited").bool);

    const tier_info = field(parsed.value, "tier_info");
    try expectIntegerField(tier_info, "calls_remaining", 0);
}

test "validate: unknown key is 401 INVALID_KEY" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/validate",
        &json_headers,
        "{\"api_key\":\"pyn_v2_contract_invalid_key\"}",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .unauthorized, "INVALID_KEY");

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    try expectStringField(parsed.value, "message", "Invalid API key.");
}

test "validate: missing api_key is 400 MISSING_FIELD" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/validate",
        &json_headers,
        "{}",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .bad_request, "MISSING_FIELD");

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    try expectStringField(parsed.value, "message", "Missing required field: 'api_key'.");
}

test "validate: legacy pyn_ key validates through the PBKDF2 fallback" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    try insertLegacyKey(&database);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/validate",
        &json_headers,
        "{\"api_key\":\"" ++ legacy_raw ++ "\"}",
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    const root = parsed.value;
    try expectStringField(root, "key_id", legacy_key_id);
    try expectStringField(root, "tier", "hobby");

    const tier_info = field(root, "tier_info");
    try expectIntegerField(tier_info, "calls_used", 3);
    try expectIntegerField(tier_info, "calls_limit", 5_000);
    try expectIntegerField(tier_info, "calls_remaining", 4_997);
}

test "validate: free tier tier_info calls_remaining is null" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("enterprise");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body = try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"api_key\":\"{s}\"}}",
        .{created.raw_key[0..]},
    );
    const response = try call(
        arena.allocator(),
        &store,
        .POST,
        "/auth/validate",
        &json_headers,
        body,
        authConfig(admin, false),
    );
    try std.testing.expectEqual(.ok, response.status);

    var parsed = try parseJson(std.testing.allocator, response.body);
    defer parsed.deinit();
    const tier_info = field(parsed.value, "tier_info");
    try expectIntegerField(tier_info, "calls_limit", 0);
    try expectNullField(tier_info, "calls_remaining");
    try std.testing.expect(field(parsed.value, "rate_limited") == .bool);
    try std.testing.expect(!field(parsed.value, "rate_limited").bool);
}

test "validate: free/enterprise unlimited calls_remaining maps null to the corpus <inf> placeholder" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const tiers = [_][]const u8{ "free", "enterprise" };
    for (tiers) |tier| {
        const created = try store.createKey(tier);
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"api_key\":\"{s}\"}}",
            .{created.raw_key[0..]},
        );
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/validate",
            &json_headers,
            body,
            authConfig(admin, false),
        );
        try std.testing.expectEqual(.ok, response.status);

        var actual = try parseJson(allocator, response.body);
        defer actual.deinit();
        const actual_tier_info = field(actual.value, "tier_info");
        try expectIntegerField(actual_tier_info, "calls_limit", 0);
        // The live wire value is null: Zig never emits non-finite JSON.
        try expectNullField(actual_tier_info, "calls_remaining");

        // The corpus has no unlimited-tier case. Derive the expected envelope
        // from the recorded validate case and retarget the tier fields; the
        // corpus file itself is not modified.
        var case = try parseJson(allocator, validate_case);
        defer case.deinit();
        const expected = field(case.value, "expected");
        const expected_json = field(expected, "json");
        try setStringField(expected_json, "tier", tier);
        const expected_tier_info = field(expected_json, "tier_info");
        try setStringField(expected_tier_info, "tier", tier);
        try setIntegerField(expected_tier_info, "calls_limit", 0);
        try setStringField(expected_tier_info, "calls_remaining", "<inf>");

        normalizeUnlimitedCallsRemaining(expected_json, &actual.value);
        try expectNormalized(expected_json, actual.value);
    }
}

// ---------------------------------------------------------------------------
// Key extraction
// ---------------------------------------------------------------------------

test "key extraction: Bearer and ApiKey Authorization prefixes both work" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var bearer_buffer: [256]u8 = undefined;
    const bearer = try std.fmt.bufPrint(&bearer_buffer, "Bearer {s}", .{created.raw_key[0..]});
    var api_key_buffer: [256]u8 = undefined;
    const api_key = try std.fmt.bufPrint(&api_key_buffer, "ApiKey {s}", .{created.raw_key[0..]});

    const header_sets = [_][]const std.http.Header{
        &.{.{ .name = "Authorization", .value = bearer }},
        &.{.{ .name = "Authorization", .value = api_key }},
    };
    for (header_sets) |headers| {
        const response = try call(
            arena.allocator(),
            &store,
            .GET,
            "/auth/usage",
            headers,
            "",
            authConfig(admin, false),
        );
        try std.testing.expectEqual(.ok, response.status);
    }
}

test "key extraction: query is ignored by default" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const target = try std.fmt.allocPrint(
        arena.allocator(),
        "/auth/usage?api_key={s}",
        .{created.raw_key[0..]},
    );
    const response = try call(
        arena.allocator(),
        &store,
        .GET,
        target,
        &.{},
        "",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .unauthorized, "UNAUTHORIZED");
}

test "key extraction: query is accepted when allow_api_key_query is true" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const target = try std.fmt.allocPrint(
        arena.allocator(),
        "/auth/usage?api_key={s}",
        .{created.raw_key[0..]},
    );
    const response = try call(
        arena.allocator(),
        &store,
        .GET,
        target,
        &.{},
        "",
        authConfig(admin, true),
    );
    try std.testing.expectEqual(.ok, response.status);
}

// ---------------------------------------------------------------------------
// Clock and store absence
// ---------------------------------------------------------------------------

test "reset_at is the UTC month start for a fixed clock" {
    // 2024-01-01T00:00:00Z is already a month start.
    try std.testing.expectEqual(@as(i64, 1_704_067_200), auth.resetAt(1_704_067_200));
    // 2024-03-15T12:34:56Z -> 2024-03-01T00:00:00Z.
    try std.testing.expectEqual(fixed_month_start, auth.resetAt(fixed_now));
    // 2025-01-31T23:59:59Z is still January; the next second rolls over.
    try std.testing.expectEqual(@as(i64, 1_735_689_600), auth.resetAt(1_738_367_999));
    try std.testing.expectEqual(@as(i64, 1_738_368_000), auth.resetAt(1_738_368_000));
    // Leap-year February: 2024-02-29T23:59:59Z -> 2024-02-01T00:00:00Z.
    try std.testing.expectEqual(@as(i64, 1_706_745_600), auth.resetAt(1_709_251_199));
}

test "auth routes fail closed with 503 when the key store is absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try call(
        arena.allocator(),
        null,
        .POST,
        "/auth/create_key",
        &admin_json_headers,
        "{\"tier\":\"hobby\"}",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(response, .service_unavailable, "SERVICE_UNAVAILABLE");

    const usage_response = try call(
        arena.allocator(),
        null,
        .GET,
        "/auth/usage",
        &.{},
        "",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(usage_response, .service_unavailable, "SERVICE_UNAVAILABLE");

    const validate_response = try call(
        arena.allocator(),
        null,
        .POST,
        "/auth/validate",
        &json_headers,
        "{}",
        authConfig(admin, false),
    );
    try expectErrorEnvelope(validate_response, .service_unavailable, "SERVICE_UNAVAILABLE");
}

// ---------------------------------------------------------------------------
// Contract corpus parity
// ---------------------------------------------------------------------------

test "parity: create_key corpus cases" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/create_key",
            &admin_json_headers,
            "{\"tier\":\"hobby\"}",
            authConfig(admin, false),
        );
        try expectCase(allocator, create_key_success_case, response, null);

        var parsed = try parseJson(allocator, response.body);
        defer parsed.deinit();
        const api_key = field(parsed.value, "api_key");
        try std.testing.expect(std.mem.startsWith(u8, api_key.string, key_store.key_prefix));
        try std.testing.expectEqual(key_store.raw_key_len, api_key.string.len);
        try std.testing.expect(isLowerHex(field(parsed.value, "key_id").string));
    }

    {
        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "X-Admin-Token", .value = "wrong-admin-token" },
        };
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/create_key",
            &headers,
            "{\"tier\":\"hobby\"}",
            authConfig(admin, false),
        );
        try expectCase(allocator, create_key_wrong_token_case, response, null);
    }

    {
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/create_key",
            &admin_json_headers,
            "{\"tier\":\"gold\"}",
            authConfig(admin, false),
        );
        try expectCase(allocator, create_key_invalid_tier_case, response, null);
    }

    {
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/create_key",
            &admin_json_headers,
            "{\"tier\":\"hobby\",\"bogus\":1}",
            authConfig(admin, false),
        );
        try expectCase(allocator, create_key_unknown_fields_case, response, null);
    }

    {
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/create_key",
            &admin_json_headers,
            "{\"tier\":\"hobby\"}",
            authConfig(null, false),
        );
        try expectCase(allocator, create_key_forbidden_unset_case, response, null);
    }
}

test "parity: usage corpus cases" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var header_buffer: [256]u8 = undefined;
    const authorization = try std.fmt.bufPrint(
        &header_buffer,
        "Bearer {s}",
        .{created.raw_key[0..]},
    );
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = authorization },
    };

    {
        const response = try call(
            allocator,
            &store,
            .GET,
            "/auth/usage",
            &headers,
            "",
            authConfig(admin, false),
        );
        try expectCase(allocator, usage_case, response, created.key_id[0..]);
    }

    {
        const response = try call(
            allocator,
            &store,
            .GET,
            "/auth/usage",
            &.{},
            "",
            authConfig(admin, false),
        );
        try expectCase(allocator, usage_unauthorized_case, response, null);
    }
}

test "parity: validate corpus cases" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    const created = try store.createKey("hobby");
    try insertLegacyKey(&database);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"api_key\":\"{s}\"}}",
            .{created.raw_key[0..]},
        );
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/validate",
            &json_headers,
            body,
            authConfig(admin, false),
        );
        try expectCase(allocator, validate_case, response, created.key_id[0..]);
    }

    {
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/validate",
            &json_headers,
            "{\"api_key\":\"pyn_v2_contract_invalid_key\"}",
            authConfig(admin, false),
        );
        try expectCase(allocator, validate_invalid_case, response, null);
    }

    {
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/validate",
            &json_headers,
            "{}",
            authConfig(admin, false),
        );
        try expectCase(allocator, validate_missing_case, response, null);
    }

    {
        const response = try call(
            allocator,
            &store,
            .POST,
            "/auth/validate",
            &json_headers,
            "{\"api_key\":\"" ++ legacy_raw ++ "\"}",
            authConfig(admin, false),
        );
        try expectCase(allocator, validate_legacy_case, response, legacy_key_id);
    }
}
