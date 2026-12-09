// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Auth routes for the pyne backend, matching the Python oracle
//! (`pynescript/backend/app.py` create_api_key/get_usage/validate_api_key and
//! `pynescript/backend/middleware/auth.py`).
//!
//! Routes:
//!   * `POST /auth/create_key` — admin token required, mints a `pyn_v2_` key.
//!   * `GET  /auth/usage`     — API key required; 401/429/success envelope.
//!   * `POST /auth/validate`  — body `{api_key}`; 401 INVALID_KEY or success.
//!
//! Extraction is oracle-exact:
//!   * API key: `Authorization: Bearer <key>` or `Authorization: ApiKey <key>`
//!     (case-sensitive prefixes, no trimming). The `?api_key=` fallback is
//!     used only when `ALLOW_API_KEY_QUERY` is truthy; it is off by default.
//!   * Admin token: `X-Admin-Token`, then `Authorization: Bearer <token>`, then
//!     `Authorization: AdminToken <token>`; every value is whitespace-trimmed.
//!     Comparison is constant-time. An unset/empty `ADMIN_TOKEN` fails closed
//!     with 403 FORBIDDEN, exactly like the Python decorator.
//!
//! Phase 2c intentionally omits the oracle's per-IP auth rate limiter
//! (`check_auth_rate_limit` in `backend/middleware/free_limits.py`); the card
//! records that as a later phase. Everything else on these routes is replayed
//! from the auth corpus.
//!
//! Wire normalization (owner decision 5): Python emits non-finite
//! `calls_remaining = Infinity` for unlimited tiers (free/enterprise). The Zig
//! boundary never emits invalid JSON, so unlimited `calls_remaining` is `null`.
//! Finite tiers keep the exact integer value. This is the one deliberate wire
//! divergence from the oracle.
//!
//! No secret is ever logged here. The raw key is returned once by create_key
//! and is never stored in a `KeyRecord` or written to a diagnostic.

const std = @import("std");
const key_store = @import("backend_key_store");

const Allocator = std.mem.Allocator;
const Header = std.http.Header;

/// Allocation failures, the JSON writer, and every key-store failure. Store
/// failures are mapped to a 500 by the HTTP adapter; they are never auth
/// results.
pub const Error = key_store.Error || Allocator.Error || std.Io.Writer.Error;

pub const Config = struct {
    /// `ADMIN_TOKEN`; `null` or whitespace-only disables admin minting.
    admin_token: ?[]const u8 = null,
    /// `ALLOW_API_KEY_QUERY`; the query fallback is opt-in only.
    allow_api_key_query: bool = false,
    /// Epoch seconds used for `tier_info.reset_at`. `null` reads the realtime
    /// clock (libc `clock_gettime`); tests pin it.
    now_seconds: ?i64 = null,
};

/// The subset of the HTTP request the auth handlers need.
pub const Request = struct {
    /// Request target including the query string.
    target: []const u8,
    headers: []const Header = &.{},
    body: []const u8 = &.{},
};

/// A finished auth envelope. Header decoration (content-type, request id,
/// CORS) belongs to the HTTP adapter.
pub const Response = struct {
    status: std.http.Status,
    body: []u8,
};

pub const valid_tiers = [_][]const u8{ "free", "hobby", "pro", "team", "enterprise" };

const default_tier = "hobby";
const forbidden_disabled_message =
    "Admin access is disabled (ADMIN_TOKEN not configured).";
const forbidden_message = "Invalid or missing admin token (X-Admin-Token).";
const unauthorized_message =
    "Invalid or missing API key. Get one at https://pynescript.ai";
const invalid_key_message = "Invalid API key.";
const create_message = "Store this API key securely. It will not be shown again.";

/// `POST /auth/create_key`.
pub fn createKey(
    allocator: Allocator,
    req: Request,
    store: *key_store.KeyStore,
    config: Config,
) Error!Response {
    switch (checkAdmin(req, config)) {
        .ok => {},
        .disabled => return errorResponse(allocator, .forbidden, "FORBIDDEN", forbidden_disabled_message),
        .forbidden => return errorResponse(allocator, .forbidden, "FORBIDDEN", forbidden_message),
    }

    const body = try parseBody(allocator, req);
    const tier = switch (try validateCreateBody(allocator, body)) {
        .ok => |value| value,
        .response => |response| return response,
    };

    if (!isValidTier(tier)) {
        return errorResponse(
            allocator,
            .bad_request,
            "INVALID_TIER",
            "Invalid tier. Must be one of: ['free', 'hobby', 'pro', 'team', 'enterprise']",
        );
    }

    const created = try store.createKey(tier);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("status");
    try js.write("success");
    try js.objectField("api_key");
    try js.write(created.raw_key[0..]);
    try js.objectField("key_id");
    try js.write(created.key_id[0..]);
    try js.objectField("tier");
    try js.write(tier);
    try js.objectField("message");
    try js.write(create_message);
    try js.endObject();
    return .{ .status = .ok, .body = try aw.toOwnedSlice() };
}

/// `GET /auth/usage`.
pub fn usage(
    allocator: Allocator,
    req: Request,
    store: *key_store.KeyStore,
    config: Config,
) Error!Response {
    const raw_key = try requestApiKey(allocator, req, config.allow_api_key_query);
    var record = (try store.validate(raw_key)) orelse
        return errorResponse(allocator, .unauthorized, "UNAUTHORIZED", unauthorized_message);
    defer record.deinit();

    if (isRateLimited(&record)) {
        const message = try std.fmt.allocPrint(
            allocator,
            "Monthly limit reached ({d} calls). Upgrade at https://pynescript.ai",
            .{record.calls_limit},
        );
        defer allocator.free(message);

        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        var js: std.json.Stringify = .{ .writer = &aw.writer };
        try js.beginObject();
        try js.objectField("status");
        try js.write("error");
        try js.objectField("code");
        try js.write("RATE_LIMITED");
        try js.objectField("message");
        try js.write(message);
        try js.objectField("tier_info");
        try writeTierInfo(&js, &record, resetAt(nowSeconds(config)));
        try js.endObject();
        return .{ .status = .too_many_requests, .body = try aw.toOwnedSlice() };
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("status");
    try js.write("success");
    try js.objectField("key_id");
    try js.write(record.key_id);
    try js.objectField("tier");
    try js.write(record.tier);
    try js.objectField("usage");
    try js.beginObject();
    try js.objectField("calls_used");
    try js.write(record.calls_used);
    try js.objectField("calls_limit");
    try js.write(record.calls_limit);
    try js.objectField("calls_remaining");
    try writeCallsRemaining(&js, record.calls_limit, record.calls_used);
    try js.objectField("last_used");
    try js.write(record.last_used);
    try js.objectField("created_at");
    try js.write(record.created_at);
    try js.endObject();
    try js.endObject();
    return .{ .status = .ok, .body = try aw.toOwnedSlice() };
}

/// `POST /auth/validate`.
pub fn validate(
    allocator: Allocator,
    req: Request,
    store: *key_store.KeyStore,
    config: Config,
) Error!Response {
    const body = try parseBody(allocator, req);
    const raw_key = switch (try validateValidateBody(allocator, body)) {
        .ok => |value| value,
        .response => |response| return response,
    };

    var record = (try store.validate(raw_key)) orelse
        return errorResponse(allocator, .unauthorized, "INVALID_KEY", invalid_key_message);
    defer record.deinit();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("status");
    try js.write("success");
    try js.objectField("key_id");
    try js.write(record.key_id);
    try js.objectField("tier");
    try js.write(record.tier);
    try js.objectField("active");
    try js.write(true);
    try js.objectField("rate_limited");
    try js.write(isRateLimited(&record));
    try js.objectField("tier_info");
    try writeTierInfo(&js, &record, resetAt(nowSeconds(config)));
    try js.endObject();
    return .{ .status = .ok, .body = try aw.toOwnedSlice() };
}

/// Epoch seconds at the start of the UTC month containing `now_seconds`.
/// Python `APIKey._get_reset_time`: `now.replace(day=1, ...)` in UTC.
pub fn resetAt(now_seconds: i64) i64 {
    // The epoch decoder takes unsigned seconds; the API clock is post-1970.
    if (now_seconds < 0) return 0;
    const seconds: u64 = @intCast(now_seconds);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds };
    const epoch_day = epoch_seconds.getEpochDay();
    const month_day = epoch_day.calculateYearDay().calculateMonthDay();
    const days = @as(i64, @intCast(epoch_day.day)) - @as(i64, month_day.day_index);
    return days * @as(i64, std.time.epoch.secs_per_day);
}

// ---------------------------------------------------------------------------
// Admin token
// ---------------------------------------------------------------------------

const AdminCheck = enum { ok, disabled, forbidden };

fn checkAdmin(req: Request, config: Config) AdminCheck {
    const expected = trimWhitespace(config.admin_token orelse "");
    if (expected.len == 0) return .disabled;

    const provided = providedAdminToken(req);
    if (provided.len == 0) return .forbidden;
    if (!constantTimeEqual(provided, expected)) return .forbidden;
    return .ok;
}

/// Python `_provided_admin_token`: `X-Admin-Token`, then a `Bearer` or
/// `AdminToken` Authorization value; all trimmed.
fn providedAdminToken(req: Request) []const u8 {
    if (findHeader(req.headers, "x-admin-token")) |raw| {
        const value = trimWhitespace(raw);
        if (value.len != 0) return value;
    }

    const auth = trimWhitespace(findHeader(req.headers, "authorization") orelse "");
    if (std.mem.startsWith(u8, auth, "Bearer ")) {
        return trimWhitespace(auth[7..]);
    }
    if (std.ascii.startsWithIgnoreCase(auth, "AdminToken ")) {
        return trimWhitespace(auth[11..]);
    }
    return "";
}

/// Constant-time content comparison. The loop runs for the longer input and
/// folds the length check into the accumulator, so no early return on the
/// first mismatching byte. Only the length itself is not hidden.
fn constantTimeEqual(a: []const u8, b: []const u8) bool {
    const length = @max(a.len, b.len);
    var diff: u8 = @intFromBool(a.len != b.len);
    var index: usize = 0;
    while (index < length) : (index += 1) {
        const left: u8 = if (index < a.len) a[index] else 0;
        const right: u8 = if (index < b.len) b[index] else 0;
        diff |= left ^ right;
    }
    return diff == 0;
}

// ---------------------------------------------------------------------------
// API key extraction
// ---------------------------------------------------------------------------

fn requestApiKey(allocator: Allocator, req: Request, allow_query: bool) Error![]const u8 {
    if (findHeader(req.headers, "authorization")) |value| {
        if (std.mem.startsWith(u8, value, "Bearer ")) return value[7..];
        if (std.mem.startsWith(u8, value, "ApiKey ")) return value[7..];
    }

    // Query-string keys leak through access logs, Referer and proxies. The
    // oracle keeps the legacy fallback behind an explicit env flag.
    if (!allow_query) return "";
    return (try queryParameter(allocator, req.target, "api_key")) orelse "";
}

fn queryParameter(
    allocator: Allocator,
    target: []const u8,
    name: []const u8,
) Error!?[]const u8 {
    const query_start = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, target[query_start + 1 ..], '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, pair[0..equals], name)) continue;
        const raw = if (equals < pair.len) pair[equals + 1 ..] else "";
        return try percentDecode(allocator, raw);
    }
    return null;
}

/// Werkzeug `parse_qs`-style decoding for the one legacy query value:
/// `+` becomes space and `%XX` becomes one byte. Malformed escapes are kept
/// literally, matching the lenient URL decoder.
fn percentDecode(allocator: Allocator, input: []const u8) Error![]u8 {
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(allocator);
    try decoded.ensureTotalCapacity(allocator, input.len);

    var index: usize = 0;
    while (index < input.len) {
        const byte = input[index];
        if (byte == '+') {
            try decoded.append(allocator, ' ');
            index += 1;
            continue;
        }
        if (byte == '%' and index + 2 < input.len) {
            const high = std.fmt.charToDigit(input[index + 1], 16) catch null;
            const low = std.fmt.charToDigit(input[index + 2], 16) catch null;
            if (high != null and low != null) {
                try decoded.append(allocator, @as(u8, high.?) * 16 + @as(u8, low.?));
                index += 3;
                continue;
            }
        }
        try decoded.append(allocator, byte);
        index += 1;
    }
    return decoded.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Request body validation (mirrors backend/middleware/schemas.py)
// ---------------------------------------------------------------------------

const Body = union(enum) {
    /// No JSON content type, invalid JSON, or a falsy JSON value: Python
    /// `request.get_json(silent=True) or {}`.
    empty,
    object: std.json.ObjectMap,
    /// A truthy non-object JSON value: 400 INVALID_BODY.
    invalid,
};

const FieldOutcome = union(enum) {
    ok: []const u8,
    response: Response,
};

fn parseBody(allocator: Allocator, req: Request) Error!Body {
    // Flask `get_json(silent=True)` returns None unless the request declares
    // a JSON content type; `or {}` then makes it an empty body.
    if (!isJsonContentType(req)) return .empty;
    if (req.body.len == 0) return .empty;

    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, req.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .empty,
    };
    return bodyFromValue(value);
}

fn bodyFromValue(value: std.json.Value) Body {
    return switch (value) {
        .object => |object| .{ .object = object },
        .null => .empty,
        .bool => |flag| if (flag) .invalid else .empty,
        .integer => |number| if (number == 0) .empty else .invalid,
        .float => |number| if (number == 0) .empty else .invalid,
        .number_string => |text| if (isZeroLiteral(text)) .empty else .invalid,
        .string => |text| if (text.len == 0) .empty else .invalid,
        .array => |array| if (array.items.len == 0) .empty else .invalid,
    };
}

fn isZeroLiteral(text: []const u8) bool {
    const value = std.fmt.parseFloat(f64, text) catch return false;
    return value == 0;
}

fn isJsonContentType(req: Request) bool {
    const raw = findHeader(req.headers, "content-type") orelse return false;
    const semicolon = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    const mime = trimWhitespace(raw[0..semicolon]);
    return std.ascii.eqlIgnoreCase(mime, "application/json") or
        std.ascii.endsWithIgnoreCase(mime, "+json");
}

fn validateCreateBody(allocator: Allocator, body: Body) Error!FieldOutcome {
    switch (body) {
        .invalid => return .{ .response = try invalidBodyResponse(allocator) },
        .empty => return .{ .ok = default_tier },
        .object => |object| {
            var tier: []const u8 = default_tier;
            if (object.get("tier")) |value| {
                switch (value) {
                    .null => {},
                    .string => |text| tier = text,
                    else => return .{ .response = try fieldTypeResponse(allocator, "tier", "must be a string") },
                }
            }
            if (try unknownFieldsResponse(allocator, object, "tier")) |response| {
                return .{ .response = response };
            }
            return .{ .ok = tier };
        },
    }
}

fn validateValidateBody(allocator: Allocator, body: Body) Error!FieldOutcome {
    switch (body) {
        .invalid => return .{ .response = try invalidBodyResponse(allocator) },
        .empty => return .{ .response = try missingFieldResponse(allocator, "api_key") },
        .object => |object| {
            const value = object.get("api_key") orelse
                return .{ .response = try missingFieldResponse(allocator, "api_key") };
            const api_key = switch (value) {
                .string => |text| text,
                else => return .{ .response = try fieldTypeResponse(allocator, "api_key", "must be a string") },
            };
            if (try unknownFieldsResponse(allocator, object, "api_key")) |response| {
                return .{ .response = response };
            }
            return .{ .ok = api_key };
        },
    }
}

fn invalidBodyResponse(allocator: Allocator) Error!Response {
    return errorResponse(
        allocator,
        .bad_request,
        "INVALID_BODY",
        "Request body must be a JSON object.",
    );
}

fn missingFieldResponse(allocator: Allocator, field_name: []const u8) Error!Response {
    const message = try std.fmt.allocPrint(
        allocator,
        "Missing required field: '{s}'.",
        .{field_name},
    );
    defer allocator.free(message);
    return errorResponse(allocator, .bad_request, "MISSING_FIELD", message);
}

fn fieldTypeResponse(
    allocator: Allocator,
    field_name: []const u8,
    detail: []const u8,
) Error!Response {
    const message = try std.fmt.allocPrint(
        allocator,
        "Field '{s}' {s}.",
        .{ field_name, detail },
    );
    defer allocator.free(message);
    return errorResponse(allocator, .bad_request, "INVALID_FIELD", message);
}

fn unknownFieldsResponse(
    allocator: Allocator,
    object: std.json.ObjectMap,
    expected: []const u8,
) Error!?Response {
    var extras: std.ArrayList([]const u8) = .empty;
    defer extras.deinit(allocator);

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, expected)) {
            try extras.append(allocator, entry.key_ptr.*);
        }
    }
    if (extras.items.len == 0) return null;

    std.mem.sort([]const u8, extras.items, {}, lessThanString);

    var message_writer: std.Io.Writer.Allocating = .init(allocator);
    defer message_writer.deinit();
    try message_writer.writer.writeAll("Unexpected field(s): [");
    for (extras.items, 0..) |name, index| {
        if (index != 0) try message_writer.writer.writeAll(", ");
        try message_writer.writer.print("'{s}'", .{name});
    }
    try message_writer.writer.writeAll("].");

    return try errorResponse(
        allocator,
        .bad_request,
        "UNKNOWN_FIELDS",
        message_writer.writer.buffered(),
    );
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ---------------------------------------------------------------------------
// Envelope helpers
// ---------------------------------------------------------------------------

fn isValidTier(tier: []const u8) bool {
    for (valid_tiers) |candidate| {
        if (std.mem.eql(u8, candidate, tier)) return true;
    }
    return false;
}

fn isRateLimited(record: *const key_store.KeyRecord) bool {
    if (record.calls_limit == 0) return false;
    return record.calls_used >= record.calls_limit;
}

fn writeCallsRemaining(js: *std.json.Stringify, calls_limit: i64, calls_used: i64) !void {
    if (calls_limit == 0) {
        // Unlimited tier: Python's Infinity is normalized to JSON null.
        // Rules-v5 records non-finite floats as `<inf>`; the unlimited replay
        // in tests/backend_auth_test.zig maps this null to that placeholder
        // before comparison, without changing the corpus.
        try js.write(null);
        return;
    }
    try js.write(@max(@as(i64, 0), calls_limit - calls_used));
}

fn writeTierInfo(
    js: *std.json.Stringify,
    record: *const key_store.KeyRecord,
    reset_at: i64,
) !void {
    try js.beginObject();
    try js.objectField("tier");
    try js.write(record.tier);
    try js.objectField("calls_used");
    try js.write(record.calls_used);
    try js.objectField("calls_limit");
    try js.write(record.calls_limit);
    try js.objectField("calls_remaining");
    try writeCallsRemaining(js, record.calls_limit, record.calls_used);
    try js.objectField("reset_at");
    try js.write(reset_at);
    try js.endObject();
}

fn errorResponse(
    allocator: Allocator,
    status: std.http.Status,
    code: []const u8,
    message: []const u8,
) Error!Response {
    const body = try errorBody(allocator, code, message);
    return .{ .status = status, .body = body };
}

fn errorBody(allocator: Allocator, code: []const u8, message: []const u8) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("status");
    try js.write("error");
    try js.objectField("code");
    try js.write(code);
    try js.objectField("message");
    try js.write(message);
    try js.endObject();
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Small shared helpers
// ---------------------------------------------------------------------------

fn findHeader(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn trimWhitespace(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\n\r\x0b\x0c");
}

fn nowSeconds(config: Config) i64 {
    if (config.now_seconds) |seconds| return seconds;

    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &timestamp) != 0) return 0;
    return @intCast(timestamp.sec);
}
