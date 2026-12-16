// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Pure, in-process HTTP request handling for the pyne backend skeleton.
//!
//! Phase 1 implements `GET /`, `GET /health`, `GET /stats`, the shared
//! middleware (JSON content type, CORS, request id, 5 MB body cap), and the
//! shared error envelope. Phase 2c adds `POST /auth/create_key`,
//! `GET /auth/usage`, and `POST /auth/validate`, backed by an optional
//! `backend_key_store.KeyStore`. The auth routes are always registered; when
//! the store is absent they fail closed with 503 SERVICE_UNAVAILABLE.
//! Phase 2d adds the per-IP auth rate limiter on `POST /auth/validate`, checked
//! before body parsing and before the store lookup. The limiter is optional in
//! `Config` so pure tests default to unlimited; `main.zig` always installs one.
//! Phase 3a-1 adds `POST /run` request validation (`backend/run.zig`); phase
//! 3a-2 completes the route with interpret evaluation and the frozen
//! `run.schema.json` response envelope (`run.executeRun`).
//! Phase 3b adds `POST /run/batch` (`run.parseBatchRequest` +
//! `run.executeBatch`): the flat `RUN_BATCH_SCHEMA`, the oracle's guard
//! order, and one `executeRun` per script over the shared bars, projected to
//! the frozen `run_batch.schema.json` envelope.
//! Phase 3c adds `POST /compile/prewarm` (`backend/prewarm.zig`): a manual
//! unvalidated body, per-script parse isolation, and the oracle's
//! `prewarm_scripts` result keys.
//! There is no socket code here: `main.zig` adapts `std.http.Server` to this
//! interface and tests call it directly.
//!
//! Contract notes:
//!   * `status` and `code` are exact; `message` is best-effort (owner decision
//!     5 in docs/port/BACKEND-PLAN.md §7).
//!   * Volatile fields (`timestamp`, `version`, `git_sha`, cache counters) are
//!     emitted with the same shape as the Python oracle and are ignored by the
//!     rules-v5 comparison in the tests.
//!   * Phase 1 reports the frozen health/stats shape. Capability flags are
//!     contract shims until later phases wire them to real backend features.

const std = @import("std");
const auth_routes = @import("backend_auth");
const key_store = @import("backend_key_store");
const optimize_routes = @import("backend_optimize");
const osal = @import("backend_osal");
const prewarm_routes = @import("backend_prewarm");
const rate_limit = @import("backend_rate_limit");
const run_routes = @import("backend_run");

const Allocator = std.mem.Allocator;
const Header = std.http.Header;

/// Allocation failures plus the allocating JSON writer's OOM-mapped failure.
pub const Error = Allocator.Error || std.Io.Writer.Error;

/// Flask `MAX_CONTENT_LENGTH` parity.
pub const max_body_bytes: usize = 5 * 1024 * 1024;

/// Upper bound on an echoed `X-Request-Id`; anything longer is replaced.
const max_request_id_len: usize = 128;

pub const Request = struct {
    method: std.http.Method,
    /// Request target as received; the query string is ignored for routing.
    target: []const u8,
    headers: []const Header = &.{},
    body: []const u8 = &.{},
};

pub const Response = struct {
    status: std.http.Status,
    headers: []const Header = &.{},
    body: []const u8 = &.{},
};

pub const Config = struct {
    /// `ALLOWED_ORIGINS` allowlist for non-free paths. Free AXIS paths echo
    /// any origin (docs/port/BACKEND-PLAN.md §1.3).
    allowed_origins: []const []const u8 = &.{},
    max_body_bytes: usize = max_body_bytes,
    /// Optional clock for the health/stats `timestamp`; tests pin it.
    io: ?std.Io = null,
    timestamp_seconds: ?i64 = null,
    /// Phase 2c auth routes. The routes are always registered; without a
    /// store they fail closed with 503 SERVICE_UNAVAILABLE (a Zig-only
    /// condition; the Python oracle always has a key store).
    key_store: ?*key_store.KeyStore = null,
    auth: auth_routes.Config = .{},
    /// Phase 2d: optional per-IP auth limiter. `null` means unlimited (tests
    /// and embedders); `main.zig` always installs one. `client_ip` is the
    /// already-extracted client address (`rate_limit.clientIp`); when absent
    /// every request shares `"unknown"`.
    auth_rate_limiter: ?*rate_limit.RateLimiter = null,
    client_ip: []const u8 = "unknown",
    /// Phase 3a-2: `POST /run` evaluation knobs (env-shaped; `main.zig`
    /// reads the environment once per process).
    run: run_routes.Config = .{},
};

/// Default entry point: deterministic except for the wall-clock timestamp.
pub fn handleRequest(allocator: Allocator, req: Request) Error!Response {
    return handleRequestWithConfig(allocator, req, .{});
}

pub fn handleRequestWithConfig(
    allocator: Allocator,
    req: Request,
    config: Config,
) Error!Response {
    const path = requestPath(req.target);
    const request_id = try resolveRequestId(allocator, req);
    const cors = try buildCorsHeaders(allocator, req, path, config);

    // Middleware order: body cap, preflight, then routing.
    if (req.body.len > config.max_body_bytes) {
        return errorResponse(
            allocator,
            .payload_too_large,
            "BODY_TOO_LARGE",
            "request body exceeds the 5 MB limit",
            request_id,
            cors,
        );
    }

    if (req.method == .OPTIONS) {
        if (!isKnownPath(path)) {
            return errorResponse(allocator, .not_found, "NOT_FOUND", "no such route", request_id, cors);
        }
        return .{
            .status = .no_content,
            .headers = try joinHeaders(allocator, request_id, cors, false),
            .body = &.{},
        };
    }

    if (isHealthPath(path)) {
        if (req.method != .GET) return methodNotAllowed(allocator, request_id, cors, "GET, OPTIONS");
        const body = try healthBody(allocator, config);
        return jsonResponse(allocator, .ok, body, request_id, cors);
    }

    if (std.mem.eql(u8, path, "/stats")) {
        if (req.method != .GET) return methodNotAllowed(allocator, request_id, cors, "GET, OPTIONS");
        const body = try statsBody(allocator, config);
        return jsonResponse(allocator, .ok, body, request_id, cors);
    }

    if (std.mem.eql(u8, path, "/run")) {
        if (req.method != .POST) return methodNotAllowed(allocator, request_id, cors, "POST, OPTIONS");
        return handleRun(allocator, req, request_id, cors, config);
    }

    if (std.mem.eql(u8, path, "/run/batch")) {
        if (req.method != .POST) return methodNotAllowed(allocator, request_id, cors, "POST, OPTIONS");
        return handleBatch(allocator, req, request_id, cors, config);
    }

    if (std.mem.eql(u8, path, "/compile/prewarm")) {
        if (req.method != .POST) return methodNotAllowed(allocator, request_id, cors, "POST, OPTIONS");
        return handlePrewarm(allocator, req, request_id, cors);
    }

    if (std.mem.eql(u8, path, "/optimize")) {
        if (req.method != .POST) return methodNotAllowed(allocator, request_id, cors, "POST, OPTIONS");
        return handleOptimize(allocator, req, request_id, cors);
    }

    if (std.mem.eql(u8, path, "/auth/create_key")) {
        if (req.method != .POST) return methodNotAllowed(allocator, request_id, cors, "POST, OPTIONS");
        const store = config.key_store orelse return storeUnavailable(allocator, request_id, cors);
        const auth_request: auth_routes.Request = .{
            .target = req.target,
            .headers = req.headers,
            .body = req.body,
        };
        const auth_response = auth_routes.createKey(
            allocator,
            auth_request,
            store,
            config.auth,
        ) catch |err| return authFailure(allocator, err, request_id, cors);
        return jsonResponse(allocator, auth_response.status, auth_response.body, request_id, cors);
    }

    if (std.mem.eql(u8, path, "/auth/usage")) {
        if (req.method != .GET) return methodNotAllowed(allocator, request_id, cors, "GET, OPTIONS");
        const store = config.key_store orelse return storeUnavailable(allocator, request_id, cors);
        const auth_request: auth_routes.Request = .{
            .target = req.target,
            .headers = req.headers,
            .body = req.body,
        };
        const auth_response = auth_routes.usage(
            allocator,
            auth_request,
            store,
            config.auth,
        ) catch |err| return authFailure(allocator, err, request_id, cors);
        return jsonResponse(allocator, auth_response.status, auth_response.body, request_id, cors);
    }

    if (std.mem.eql(u8, path, "/auth/validate")) {
        if (req.method != .POST) return methodNotAllowed(allocator, request_id, cors, "POST, OPTIONS");

        // Python `validate_api_key` calls `check_auth_rate_limit()` before
        // `request.get_json()`. Keep that order: a throttled caller must not
        // reach body parsing or the key store.
        if (config.auth_rate_limiter) |limiter| {
            if (!limiter.allow(config.client_ip, authRateNowMs())) {
                return authRateLimited(allocator, limiter, request_id, cors);
            }
        }

        const store = config.key_store orelse return storeUnavailable(allocator, request_id, cors);
        const auth_request: auth_routes.Request = .{
            .target = req.target,
            .headers = req.headers,
            .body = req.body,
        };
        const auth_response = auth_routes.validate(
            allocator,
            auth_request,
            store,
            config.auth,
        ) catch |err| return authFailure(allocator, err, request_id, cors);
        return jsonResponse(allocator, auth_response.status, auth_response.body, request_id, cors);
    }

    return errorResponse(allocator, .not_found, "NOT_FOUND", "no such route", request_id, cors);
}

/// Phase 3a `POST /run`: schema validation, then interpret evaluation and
/// the frozen `run.schema.json` envelope (`run.executeRun`).
fn handleRun(
    allocator: Allocator,
    req: Request,
    request_id: []const u8,
    cors: []const Header,
    config: Config,
) Error!Response {
    const content_type = findHeader(req.headers, "content-type");
    const body = try run_routes.parseBody(allocator, req.body, content_type);

    const result = switch (body) {
        .invalid => return errorResponse(
            allocator,
            .bad_request,
            "INVALID_BODY",
            "Request body must be a JSON object.",
            request_id,
            cors,
        ),
        // Flask `request.get_json(silent=True) or {}` turns an absent/invalid
        // body into an empty object, so the schema reports the missing field.
        .empty => try run_routes.parseRunRequest(allocator, .{ .object = .empty }),
        .object => |object| try run_routes.parseRunRequest(allocator, .{ .object = object }),
    };

    switch (result) {
        .err => |validation| return errorResponse(
            allocator,
            .bad_request,
            validation.code.text(),
            validation.message,
            request_id,
            cors,
        ),
        .ok => |request| {
            const parsed = try run_routes.executeRun(allocator, request, config.run);
            return jsonResponse(allocator, parsed.status, parsed.body, request_id, cors);
        },
    }
}

/// Phase 3b `POST /run/batch`: flat `RUN_BATCH_SCHEMA` validation, the
/// oracle's guard order, and per-script `executeRun` projection.
fn handleBatch(
    allocator: Allocator,
    req: Request,
    request_id: []const u8,
    cors: []const Header,
    config: Config,
) Error!Response {
    const content_type = findHeader(req.headers, "content-type");
    const body = try run_routes.parseBody(allocator, req.body, content_type);

    // Same decode convention as `/run`: absent/falsy bodies decode as `{}`
    // (the schema reports the missing field) and a truthy non-object is
    // `400 INVALID_BODY` (`validate()`'s `isinstance(body, dict)` check).
    const value: std.json.Value = switch (body) {
        .empty => .{ .object = .empty },
        .object => |object| .{ .object = object },
        .invalid => return errorResponse(
            allocator,
            .bad_request,
            "INVALID_BODY",
            "Request body must be a JSON object.",
            request_id,
            cors,
        ),
    };

    const parsed = try run_routes.parseBatchRequest(allocator, value);
    switch (parsed) {
        .err => |validation| return errorResponse(
            allocator,
            .bad_request,
            validation.code.text(),
            validation.message,
            request_id,
            cors,
        ),
        .ok => |request| {
            const result = try run_routes.executeBatch(allocator, request, config.run);
            switch (result) {
                .err => |failure| return errorResponse(
                    allocator,
                    .bad_request,
                    failure.code,
                    failure.message,
                    request_id,
                    cors,
                ),
                .ok => |response| return jsonResponse(
                    allocator,
                    response.status,
                    response.body,
                    request_id,
                    cors,
                ),
            }
        },
    }
}

/// Phase 3c `POST /compile/prewarm`: manual body, per-script failure
/// isolation, and the oracle's `prewarm_scripts` result keys.
fn handlePrewarm(
    allocator: Allocator,
    req: Request,
    request_id: []const u8,
    cors: []const Header,
) Error!Response {
    const content_type = findHeader(req.headers, "content-type");
    const body = try run_routes.parseBody(allocator, req.body, content_type);

    // The oracle runs `dict(request.get_json(silent=True) or {})`: an
    // absent/falsy body becomes `{}` and a truthy non-object raises
    // `TypeError` (Flask 500). This build answers the shared INTERNAL
    // envelope instead (documented divergence; no frozen case pins it).
    const payload: std.json.Value = switch (body) {
        .empty => .{ .object = .empty },
        .object => |object| .{ .object = object },
        .invalid => return errorResponse(
            allocator,
            .internal_server_error,
            "INTERNAL",
            "internal server error",
            request_id,
            cors,
        ),
    };

    const response = try prewarm_routes.executePrewarm(allocator, payload);
    return jsonResponse(allocator, response.status, response.body, request_id, cors);
}

/// Phase 3d `POST /optimize`: `OPTIMIZE_SCHEMA` validation, the oracle's
/// guard order, and the full `run_study` + `to_dict()` body.
fn handleOptimize(
    allocator: Allocator,
    req: Request,
    request_id: []const u8,
    cors: []const Header,
) Error!Response {
    const content_type = findHeader(req.headers, "content-type");
    const body = try run_routes.parseBody(allocator, req.body, content_type);

    // Same decode convention as `/run` and `/run/batch`.
    const value: std.json.Value = switch (body) {
        .empty => .{ .object = .empty },
        .object => |object| .{ .object = object },
        .invalid => return errorResponse(
            allocator,
            .bad_request,
            "INVALID_BODY",
            "Request body must be a JSON object.",
            request_id,
            cors,
        ),
    };

    const parsed = try optimize_routes.parseOptimizeRequest(allocator, value);
    // Frees the validation message on .err and the parsed bars/libraries on
    // .ok (the response body is an owned slice built from them already).
    defer parsed.deinit(allocator);
    switch (parsed) {
        .err => |validation| return errorResponse(
            allocator,
            .bad_request,
            validation.code.text(),
            validation.message,
            request_id,
            cors,
        ),
        .ok => |request| {
            const response = try optimize_routes.executeOptimize(allocator, request);
            return jsonResponse(allocator, response.status, response.body, request_id, cors);
        },
    }
}

fn storeUnavailable(
    allocator: Allocator,
    request_id: []const u8,
    cors: []const Header,
) Error!Response {
    return errorResponse(
        allocator,
        .service_unavailable,
        "SERVICE_UNAVAILABLE",
        "API key store is not configured",
        request_id,
        cors,
    );
}

/// Exact Python `check_auth_rate_limit` envelope:
/// `{"status":"error","code":"RATE_LIMITED","message":"Auth rate limit
/// exceeded (<max> requests / <window>s). Retry later."}`.
fn authRateLimited(
    allocator: Allocator,
    limiter: *rate_limit.RateLimiter,
    request_id: []const u8,
    cors: []const Header,
) Error!Response {
    const message = try std.fmt.allocPrint(
        allocator,
        "Auth rate limit exceeded ({d} requests / {d}s). Retry later.",
        .{ limiter.maxRequests(), limiter.windowSeconds() },
    );
    defer allocator.free(message);
    return errorResponse(
        allocator,
        .too_many_requests,
        "RATE_LIMITED",
        message,
        request_id,
        cors,
    );
}

/// Monotonic milliseconds for the limiter, through the `backend_osal` seam
/// (`CLOCK_MONOTONIC` on POSIX, the query performance counter on Windows).
/// A clock failure returns 0, which collapses the window to simultaneous
/// hits and still enforces the cap.
fn authRateNowMs() i64 {
    return osal.monotonicMs();
}

/// Store/crypto failures are server faults, not auth results. Allocation and
/// writer failures propagate to the caller's 500 path; everything else is
/// rendered as the shared INTERNAL envelope.
fn authFailure(
    allocator: Allocator,
    err: auth_routes.Error,
    request_id: []const u8,
    cors: []const Header,
) Error!Response {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => error.WriteFailed,
        else => errorResponse(
            allocator,
            .internal_server_error,
            "INTERNAL",
            "internal server error",
            request_id,
            cors,
        ),
    };
}

fn methodNotAllowed(
    allocator: Allocator,
    request_id: []const u8,
    cors: []const Header,
    allow_methods: []const u8,
) Error!Response {
    var headers: std.ArrayList(Header) = .empty;
    try headers.append(allocator, .{ .name = "allow", .value = allow_methods });
    const allow = try headers.toOwnedSlice(allocator);

    var response = try errorResponse(
        allocator,
        .method_not_allowed,
        "METHOD_NOT_ALLOWED",
        "method not allowed for this route",
        request_id,
        cors,
    );
    response.headers = try concatHeaders(allocator, response.headers, allow);
    return response;
}

pub fn errorResponse(
    allocator: Allocator,
    status: std.http.Status,
    code: []const u8,
    message: []const u8,
    request_id: []const u8,
    cors: []const Header,
) Error!Response {
    const body = try errorBody(allocator, code, message);
    return jsonResponse(allocator, status, body, request_id, cors);
}

/// Exposed for the 500-envelope test and future server-level failures.
pub fn errorBody(allocator: Allocator, code: []const u8, message: []const u8) Error![]u8 {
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

fn jsonResponse(
    allocator: Allocator,
    status: std.http.Status,
    body: []const u8,
    request_id: []const u8,
    cors: []const Header,
) Error!Response {
    return .{
        .status = status,
        .headers = try joinHeaders(allocator, request_id, cors, true),
        .body = body,
    };
}

fn joinHeaders(
    allocator: Allocator,
    request_id: []const u8,
    cors: []const Header,
    with_json: bool,
) Error![]const Header {
    var headers: std.ArrayList(Header) = .empty;
    if (with_json) {
        try headers.append(allocator, .{ .name = "content-type", .value = "application/json" });
    }
    try headers.append(allocator, .{ .name = "x-request-id", .value = request_id });
    try headers.appendSlice(allocator, cors);
    return headers.toOwnedSlice(allocator);
}

fn concatHeaders(
    allocator: Allocator,
    first: []const Header,
    second: []const Header,
) Error![]const Header {
    var headers: std.ArrayList(Header) = .empty;
    try headers.appendSlice(allocator, first);
    try headers.appendSlice(allocator, second);
    return headers.toOwnedSlice(allocator);
}

fn requestPath(target: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    return target[0..end];
}

fn isHealthPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/health");
}

fn isKnownPath(path: []const u8) bool {
    return isHealthPath(path) or
        std.mem.eql(u8, path, "/stats") or
        std.mem.eql(u8, path, "/run") or
        std.mem.eql(u8, path, "/run/batch") or
        std.mem.eql(u8, path, "/compile/prewarm") or
        std.mem.eql(u8, path, "/optimize") or
        std.mem.eql(u8, path, "/auth/create_key") or
        std.mem.eql(u8, path, "/auth/usage") or
        std.mem.eql(u8, path, "/auth/validate");
}

/// Free AXIS paths echo any Origin (BACKEND-PLAN §1.3).
fn isFreePath(path: []const u8) bool {
    const exact = [_][]const u8{
        "/",     "/health",   "/run",     "/session",
        "/data", "/optimize", "/compile", "/datafeed",
    };
    for (exact) |candidate| {
        if (std.mem.eql(u8, path, candidate)) return true;
    }
    const prefixes = [_][]const u8{
        "/run/",     "/session/", "/data/", "/optimize/",
        "/compile/", "/lsp/",     "/ws/",   "/datafeed/",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

fn buildCorsHeaders(
    allocator: Allocator,
    req: Request,
    path: []const u8,
    config: Config,
) Error![]const Header {
    var headers: std.ArrayList(Header) = .empty;
    if (findHeader(req.headers, "origin")) |origin| {
        if (isFreePath(path) or isAllowedOrigin(config.allowed_origins, origin)) {
            try headers.append(allocator, .{
                .name = "access-control-allow-origin",
                .value = try allocator.dupe(u8, origin),
            });
            try headers.append(allocator, .{ .name = "vary", .value = "Origin" });
        }
    }
    if (req.method == .OPTIONS) {
        try headers.append(allocator, .{
            .name = "access-control-allow-methods",
            .value = "GET, POST, PUT, DELETE, OPTIONS",
        });
        try headers.append(allocator, .{
            .name = "access-control-allow-headers",
            .value = "Content-Type, Authorization, X-Api-Key, X-Admin-Token, X-AXIS-Client, X-AXIS-Token, X-Request-Id",
        });
        try headers.append(allocator, .{ .name = "access-control-max-age", .value = "600" });
    }
    return headers.toOwnedSlice(allocator);
}

fn isAllowedOrigin(allowlist: []const []const u8, origin: []const u8) bool {
    for (allowlist) |allowed| {
        if (std.mem.eql(u8, allowed, origin)) return true;
    }
    return false;
}

fn findHeader(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

var request_counter = std.atomic.Value(u64).init(1);

fn resolveRequestId(allocator: Allocator, req: Request) Allocator.Error![]const u8 {
    if (findHeader(req.headers, "x-request-id")) |value| {
        if (value.len > 0 and value.len <= max_request_id_len and isSafeRequestId(value)) {
            return allocator.dupe(u8, value);
        }
    }
    const id = request_counter.fetchAdd(1, .monotonic);
    return std.fmt.allocPrint(allocator, "req-{x:0>16}", .{id});
}

fn isSafeRequestId(value: []const u8) bool {
    for (value) |c| {
        if (c < 0x21 or c > 0x7e) return false;
    }
    return true;
}

fn nowSeconds(config: Config) i64 {
    if (config.timestamp_seconds) |seconds| return seconds;
    if (config.io) |io| {
        const nanos = std.Io.Clock.real.now(io).nanoseconds;
        return @intCast(@divFloor(nanos, std.time.ns_per_s));
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Frozen phase-1 health/stats payloads (semantic parity, rules-v5).
// ---------------------------------------------------------------------------

const EndpointEntry = struct { name: []const u8, value: []const u8 };

const endpoint_entries = [_]EndpointEntry{
    .{ .name = "DELETE /data/series", .value = "Drop one stored series (client dataset flush)" },
    .{ .name = "DELETE /session/<session_id>", .value = "Release a session (else idle TTL)" },
    .{ .name = "GET /", .value = "This health check" },
    .{ .name = "GET /auth/usage", .value = "Get usage stats (Pro)" },
    .{ .name = "GET /data/series", .value = "Stored OHLCV series bounds (engine-owned data)" },
    .{ .name = "GET /data/series/bars", .value = "Newest stored bars for a series (chart paint)" },
    .{ .name = "GET /datafeed/health", .value = "Datafeed gateway + ccxt_exchanges" },
    .{ .name = "GET /datafeed/markets", .value = "CCXT markets for an exchange" },
    .{ .name = "GET /datafeed/ohlcv", .value = "CCXT historical OHLCV (AXIS ccxt-rest)" },
    .{ .name = "GET /health", .value = "Alias of GET /" },
    .{ .name = "GET /session/<session_id>", .value = "Live session status (bars, idle, TTL)" },
    .{ .name = "GET /session/<session_id>/tail", .value = "Bars after a cursor (degraded WS fallback)" },
    .{ .name = "GET /stats", .value = "Process runtime stats (engine, deltas, datafeed, http)" },
    .{ .name = "POST /auth/create_key", .value = "Create API key (requires admin)" },
    .{ .name = "POST /backtest/quick", .value = "Quick backtest (Pro)" },
    .{ .name = "POST /compile/prewarm", .value = "Warm Numba builtins / optional scripts (free)" },
    .{ .name = "POST /data/series/fetch", .value = "Fetch history via CCXT into the series store" },
    .{ .name = "POST /data/series/provide", .value = "Upload closed bars into the series store (max 5000)" },
    .{ .name = "POST /data/session", .value = "Create a live session bound to a stored series (DATA_MISS 409)" },
    .{ .name = "POST /data/session/<session_id>/tick", .value = "Advance a bound session from the engine feed" },
    .{ .name = "POST /lsp/completion", .value = "Pine completion (free, AXIS editor)" },
    .{ .name = "POST /lsp/convert", .value = "Rewrite older Pine toward v6 (free, AXIS editor)" },
    .{ .name = "POST /lsp/diagnostics", .value = "Pine parse+lint pre-eval (free, AXIS editor)" },
    .{ .name = "POST /lsp/hover", .value = "Pine hover docs (free, AXIS editor)" },
    .{ .name = "POST /lsp/preevaluate", .value = "Alias of /lsp/diagnostics" },
    .{ .name = "POST /optimize", .value = "Strategy hyperparameter search (free; interpret + inputs)" },
    .{ .name = "POST /preview/chart", .value = "Chart thumbnail (Pro)" },
    .{ .name = "POST /preview/indicator", .value = "Indicator preview (Pro)" },
    .{ .name = "POST /run", .value = "Run Pine Script (free; mode default auto = warm compile)" },
    .{ .name = "POST /run/batch", .value = "Run multiple Pine scripts on shared OHLCV (free)" },
    .{ .name = "POST /session", .value = "Create a live session (interpret only; O(1) re-tick)" },
    .{ .name = "POST /session/<session_id>/append", .value = "Append closed bars \u{2014} O(delta)" },
    .{ .name = "POST /session/<session_id>/tick", .value = "Re-tick the forming bar \u{2014} O(1)" },
    .{ .name = "WS /datafeed/watch", .value = "CCXT Pro OHLCV stream (AXIS ccxt-ws)" },
    .{ .name = "WS /ws/live", .value = "Engine-owned subscriptions: subscribe \u{2192} status \u{2192} full \u{2192} delta \u{2192} close" },
    .{ .name = "WS /ws/run", .value = "Run Pine Script over WebSocket (prefer WSS when available)" },
};

const FeatureValue = union(enum) {
    scalar: []const u8,
    boolean: bool,
    array: []const []const u8,
};

const FeatureEntry = struct { name: []const u8, value: FeatureValue };

const feature_entries = [_]FeatureEntry{
    .{ .name = "alert_webhook_default", .value = .{ .boolean = false } },
    .{ .name = "alert_webhooks", .value = .{ .boolean = true } },
    .{ .name = "alerts", .value = .{ .boolean = true } },
    .{ .name = "data_session", .value = .{ .boolean = true } },
    .{ .name = "default_run_mode", .value = .{ .scalar = "auto" } },
    .{ .name = "free_tier_limits", .value = .{ .boolean = false } },
    .{ .name = "gap_healer", .value = .{ .boolean = true } },
    .{ .name = "live_modes", .value = .{ .array = &.{ "every-tick", "bar-close" } } },
    .{ .name = "live_stream", .value = .{ .boolean = true } },
    .{ .name = "optimize", .value = .{ .boolean = true } },
    .{ .name = "script_runner", .value = .{ .boolean = false } },
    .{ .name = "script_runner_scheduler", .value = .{ .boolean = false } },
    .{ .name = "script_runner_store", .value = .{ .scalar = "sqlite" } },
    .{ .name = "session_delta", .value = .{ .boolean = true } },
    .{ .name = "warm_compile", .value = .{ .boolean = true } },
};

fn writeCommonTop(js: *std.json.Stringify, config: Config, status: []const u8) !void {
    try js.objectField("status");
    try js.write(status);
    try js.objectField("service");
    try js.write("pynescript-pro-api");
    try js.objectField("version");
    try js.write("0.1.0");
    try js.objectField("api_version");
    try js.write("1.0.0");
    try js.objectField("git_sha");
    try js.write("unknown");
    try js.objectField("timestamp");
    try js.write(nowSeconds(config));
}

fn healthBody(allocator: Allocator, config: Config) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };

    try js.beginObject();
    try writeCommonTop(&js, config, "healthy");
    try js.objectField("websocket");
    try js.write(true);

    try js.objectField("features");
    try js.beginObject();
    for (feature_entries) |entry| {
        try js.objectField(entry.name);
        switch (entry.value) {
            .scalar => |value| try js.write(value),
            .boolean => |value| try js.write(value),
            .array => |values| {
                try js.beginArray();
                for (values) |value| try js.write(value);
                try js.endArray();
            },
        }
    }
    try js.endObject();

    try js.objectField("compile");
    try js.beginObject();
    try js.objectField("has_numba");
    try js.write(true);
    try js.objectField("builtins_warmed");
    try js.write(false);
    try js.objectField("disk_cache_enabled");
    try js.write(true);
    try js.objectField("disk_cache_dir");
    try js.write("/tmp/pyne-zig/compile-cache");
    try js.objectField("prewarm_enabled");
    try js.write(true);
    try js.objectField("source_entries");
    try js.write(@as(u64, 0));
    try js.objectField("ir_entries");
    try js.write(@as(u64, 0));
    try js.objectField("default_mode");
    try js.write("auto");
    try js.objectField("host_prewarmed");
    try js.write(false);
    try js.endObject();

    try js.objectField("endpoints");
    try js.beginObject();
    for (endpoint_entries) |entry| {
        try js.objectField(entry.name);
        try js.write(entry.value);
    }
    try js.endObject();

    try js.endObject();
    return aw.toOwnedSlice();
}

fn statsBody(allocator: Allocator, config: Config) Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };

    try js.beginObject();
    try writeCommonTop(&js, config, "ok");

    try js.objectField("debug");
    try js.beginObject();
    try js.objectField("enabled");
    try js.write(false);
    try js.objectField("env");
    try js.write("PYNE_DEBUG");
    try js.objectField("level");
    try js.write("INFO");
    try js.objectField("notes");
    try js.write("development only; verbose per-bar-loop/compile/fetch logging");
    try js.objectField("scope_env");
    try js.write("PYNE_DEBUG_SCOPE");
    try js.objectField("scopes");
    try js.beginArray();
    try js.endArray();
    try js.endObject();

    try js.objectField("counters");
    try js.beginObject();
    try js.endObject();

    try js.objectField("latencies");
    try js.beginObject();
    try js.endObject();

    try js.objectField("gauges");
    try js.beginObject();
    try js.objectField("http.in_flight");
    try js.write(@as(u64, 1));
    try js.endObject();

    try js.objectField("compile_cache");
    try js.beginObject();
    try js.objectField("builtins_warmed");
    try js.write(false);
    try js.objectField("disk_cache_dir");
    try js.write("/tmp/pyne-zig/compile-cache");
    try js.objectField("disk_cache_enabled");
    try js.write(true);
    try js.objectField("has_numba");
    try js.write(true);
    try js.objectField("ir_entries");
    try js.write(@as(u64, 0));
    try js.objectField("ir_max");
    try js.write(@as(u64, 64));
    try js.objectField("library_key_entries");
    try js.write(@as(u64, 0));
    try js.objectField("library_key_hits");
    try js.write(@as(u64, 0));
    try js.objectField("library_key_max");
    try js.write(@as(u64, 32));
    try js.objectField("library_key_misses");
    try js.write(@as(u64, 0));
    try js.objectField("prewarm_enabled");
    try js.write(true);
    try js.objectField("source_entries");
    try js.write(@as(u64, 0));
    try js.objectField("source_max");
    try js.write(@as(u64, 128));
    try js.endObject();

    try js.objectField("sessions");
    try js.beginObject();
    try js.objectField("max_sessions");
    try js.write(@as(u64, 64));
    try js.objectField("persisted");
    try js.write(@as(u64, 0));
    try js.objectField("sessions");
    try js.write(@as(u64, 0));
    try js.objectField("shared");
    try js.write(@as(u64, 0));
    try js.objectField("ttl_seconds");
    try js.print("900.0", .{});
    try js.endObject();

    try js.objectField("gap_healer");
    try js.beginObject();
    try js.objectField("armed");
    try js.write(true);
    try js.objectField("enabled");
    try js.write(true);
    try js.objectField("filled");
    try js.write(@as(u64, 0));
    try js.objectField("last_sweep_at");
    try js.write(null);
    try js.objectField("sweep_s");
    try js.print("60.0", .{});
    try js.objectField("sweeps");
    try js.write(@as(u64, 0));
    try js.endObject();

    try js.objectField("notes");
    try js.write("in-process counters; reset on worker restart");

    try js.endObject();
    return aw.toOwnedSlice();
}
