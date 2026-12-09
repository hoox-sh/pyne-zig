// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 2d: auth rate limiter tests.
//!
//! The oracle is `_IpRateLimiter.allow`, `auth_rate_limit`, `client_ip`, and
//! `check_auth_rate_limit` in
//! `pynescript/backend/middleware/free_limits.py`, applied by
//! `validate_api_key` before `request.get_json()`. These tests pin:
//!
//!   * 30 requests / 60 s sliding-window behavior, including the strict
//!     `timestamp < cutoff` boundary and the window slide,
//!   * per-IP isolation and `max_req = 0` disabling,
//!   * the 10_000-IP memory bound (exercised with a small `max_ips` cap),
//!   * `X-Real-IP` -> rightmost `X-Forwarded-For` -> socket peer precedence,
//!   * the exact 429 envelope, returned before body parsing, with another IP
//!     unaffected,
//!   * `AUTH_RATE_LIMIT` / `AUTH_RATE_WINDOW_SEC` parsing parity.

const std = @import("std");
const rate_limit = @import("backend_rate_limit");
const app = @import("backend_app");
const key_store = @import("backend_key_store");
const db = @import("backend_db");

const fixed_now: i64 = 1_710_506_096; // 2024-03-15T12:34:56Z

const json_headers = [_]std.http.Header{
    .{ .name = "Content-Type", .value = "application/json" },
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

// ---------------------------------------------------------------------------
// Sliding window
// ---------------------------------------------------------------------------

test "limiter: 30 allowed, 31st blocked, and the window slide re-allows" {
    var limiter = rate_limit.RateLimiter.init(std.testing.allocator, 30, 60.0);
    defer limiter.deinit();

    const ip = "203.0.113.9";
    var attempt: usize = 0;
    while (attempt < 30) : (attempt += 1) {
        try std.testing.expect(limiter.allow(ip, 1_000));
    }
    try std.testing.expect(!limiter.allow(ip, 1_000));

    // Python keeps hits at exactly `now - window` (`q[0] < cutoff`), so the
    // boundary instant is still blocked.
    try std.testing.expect(!limiter.allow(ip, 61_000));

    // One millisecond later every hit is older than the cutoff and the budget
    // resets.
    try std.testing.expect(limiter.allow(ip, 61_001));
}

test "limiter: per-IP isolation" {
    var limiter = rate_limit.RateLimiter.init(std.testing.allocator, 2, 60.0);
    defer limiter.deinit();

    try std.testing.expect(limiter.allow("192.0.2.1", 0));
    try std.testing.expect(limiter.allow("192.0.2.1", 0));
    try std.testing.expect(!limiter.allow("192.0.2.1", 0));

    // A different IP has its own window.
    try std.testing.expect(limiter.allow("192.0.2.2", 0));
    try std.testing.expect(limiter.allow("192.0.2.2", 0));
    try std.testing.expect(!limiter.allow("192.0.2.2", 0));
}

test "limiter: max_req = 0 disables the limit and tracks nothing" {
    var limiter = rate_limit.RateLimiter.init(std.testing.allocator, 0, 60.0);
    defer limiter.deinit();

    var attempt: usize = 0;
    while (attempt < 100) : (attempt += 1) {
        try std.testing.expect(limiter.allow("203.0.113.5", 0));
    }
    try std.testing.expectEqual(@as(usize, 0), limiter.trackedIps());
}

// ---------------------------------------------------------------------------
// Memory bound
// ---------------------------------------------------------------------------

test "limiter: stale IPs are evicted once the map exceeds the bound" {
    var limiter = rate_limit.RateLimiter.init(std.testing.allocator, 1, 1.0);
    defer limiter.deinit();
    limiter.max_ips = 3;

    try std.testing.expect(limiter.allow("a", 0));
    try std.testing.expect(limiter.allow("b", 0));
    try std.testing.expect(limiter.allow("c", 0));
    try std.testing.expectEqual(@as(usize, 3), limiter.trackedIps());

    // window = 1 s: at t = 2 s the cutoff is 1 s, so a/b/c are stale.
    try std.testing.expect(limiter.allow("d", 2_000));
    try std.testing.expectEqual(@as(usize, 1), limiter.trackedIps());

    // The new entry is still live and immediately blocks a second hit.
    try std.testing.expect(!limiter.allow("d", 2_000));
}

test "limiter: fresh IPs are trimmed oldest-first at the hard bound" {
    var limiter = rate_limit.RateLimiter.init(std.testing.allocator, 1, 60.0);
    defer limiter.deinit();
    limiter.max_ips = 3;

    try std.testing.expect(limiter.allow("a", 0));
    try std.testing.expect(limiter.allow("b", 0));
    try std.testing.expect(limiter.allow("c", 0));
    try std.testing.expectEqual(@as(usize, 3), limiter.trackedIps());

    // All entries are fresh (cutoff is negative); the bound still holds by
    // evicting the oldest last-hit entry.
    try std.testing.expect(limiter.allow("d", 1));
    try std.testing.expectEqual(@as(usize, 3), limiter.trackedIps());
}

// ---------------------------------------------------------------------------
// Client IP precedence
// ---------------------------------------------------------------------------

test "client ip: X-Real-IP wins over X-Forwarded-For and the peer" {
    const headers = [_]std.http.Header{
        .{ .name = "X-Real-IP", .value = " 203.0.113.7 " },
        .{ .name = "X-Forwarded-For", .value = "1.1.1.1, 2.2.2.2" },
    };
    try std.testing.expectEqualStrings(
        "203.0.113.7",
        rate_limit.clientIp(&headers, "9.9.9.9"),
    );

    // Header lookup is case-insensitive, like Flask's `request.headers`.
    const lower = [_]std.http.Header{
        .{ .name = "x-real-ip", .value = "198.51.100.4" },
    };
    try std.testing.expectEqualStrings(
        "198.51.100.4",
        rate_limit.clientIp(&lower, "9.9.9.9"),
    );
}

test "client ip: the rightmost X-Forwarded-For hop is used" {
    const headers = [_]std.http.Header{
        .{ .name = "X-Forwarded-For", .value = " 1.1.1.1 , 2.2.2.2 " },
    };
    try std.testing.expectEqualStrings(
        "2.2.2.2",
        rate_limit.clientIp(&headers, "9.9.9.9"),
    );

    const single = [_]std.http.Header{
        .{ .name = "X-Forwarded-For", .value = "203.0.113.8" },
    };
    try std.testing.expectEqualStrings(
        "203.0.113.8",
        rate_limit.clientIp(&single, "9.9.9.9"),
    );
}

test "client ip: peer fallback, empty values, and unknown" {
    try std.testing.expectEqualStrings("9.9.9.9", rate_limit.clientIp(&.{}, " 9.9.9.9 "));
    try std.testing.expectEqualStrings("unknown", rate_limit.clientIp(&.{}, null));
    try std.testing.expectEqualStrings("unknown", rate_limit.clientIp(&.{}, "   "));

    // A whitespace-only X-Real-IP falls through to X-Forwarded-For.
    const blank_real = [_]std.http.Header{
        .{ .name = "X-Real-IP", .value = "   " },
        .{ .name = "X-Forwarded-For", .value = "198.51.100.9" },
    };
    try std.testing.expectEqualStrings(
        "198.51.100.9",
        rate_limit.clientIp(&blank_real, "9.9.9.9"),
    );
}

test "client ip: an empty rightmost XFF hop is unknown, not the peer" {
    const headers = [_]std.http.Header{
        .{ .name = "X-Forwarded-For", .value = "1.1.1.1, " },
    };
    try std.testing.expectEqualStrings(
        "unknown",
        rate_limit.clientIp(&headers, "9.9.9.9"),
    );
}

// ---------------------------------------------------------------------------
// Environment parsing
// ---------------------------------------------------------------------------

test "env: AUTH_RATE_LIMIT defaults, clamps, and zero-disables" {
    try std.testing.expectEqual(@as(i64, 30), rate_limit.envMaxRequests(null));
    try std.testing.expectEqual(@as(i64, 30), rate_limit.envMaxRequests(""));
    try std.testing.expectEqual(@as(i64, 30), rate_limit.envMaxRequests("   "));
    try std.testing.expectEqual(@as(i64, 30), rate_limit.envMaxRequests("bogus"));
    try std.testing.expectEqual(@as(i64, 0), rate_limit.envMaxRequests("0"));
    try std.testing.expectEqual(@as(i64, 0), rate_limit.envMaxRequests("-5"));
    try std.testing.expectEqual(@as(i64, 45), rate_limit.envMaxRequests(" 45 "));
}

test "env: AUTH_RATE_WINDOW_SEC maps non-positive and invalid to 60" {
    try std.testing.expectEqual(@as(i64, 60), rate_limit.envWindowSeconds(null));
    try std.testing.expectEqual(@as(i64, 60), rate_limit.envWindowSeconds(""));
    try std.testing.expectEqual(@as(i64, 60), rate_limit.envWindowSeconds("bogus"));
    try std.testing.expectEqual(@as(i64, 60), rate_limit.envWindowSeconds("0"));
    try std.testing.expectEqual(@as(i64, 60), rate_limit.envWindowSeconds("-10"));
    try std.testing.expectEqual(@as(i64, 15), rate_limit.envWindowSeconds("15"));
}

// ---------------------------------------------------------------------------
// /auth/validate wiring
// ---------------------------------------------------------------------------

test "auth/validate: 429 exact envelope before body parsing; other IP unaffected" {
    var database: db.Db = undefined;
    var store: key_store.KeyStore = undefined;
    try openTestStore(&database, &store);
    defer closeTestStore(&database, &store);

    var limiter = rate_limit.RateLimiter.init(std.testing.allocator, 30, 60.0);
    defer limiter.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const config: app.Config = .{
        .auth = .{ .now_seconds = fixed_now },
        .key_store = &store,
        .auth_rate_limiter = &limiter,
        .client_ip = "198.51.100.10",
    };

    // A v2-shaped key that misses the fingerprint index: 401 without PBKDF2,
    // so the 30 allowed requests stay cheap. Each one consumes limiter budget.
    const invalid_key_body =
        "{\"api_key\":\"pyn_v2_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"}";

    var attempt: usize = 0;
    while (attempt < 30) : (attempt += 1) {
        const response = try app.handleRequestWithConfig(allocator, .{
            .method = .POST,
            .target = "/auth/validate",
            .headers = &json_headers,
            .body = invalid_key_body,
        }, config);
        try std.testing.expectEqual(.unauthorized, response.status);
    }

    // `{}` would be 400 MISSING_FIELD if the body were parsed. The limiter runs
    // first, so the 31st request is 429 with the exact Python envelope.
    const blocked = try app.handleRequestWithConfig(allocator, .{
        .method = .POST,
        .target = "/auth/validate",
        .headers = &json_headers,
        .body = "{}",
    }, config);
    try std.testing.expectEqual(.too_many_requests, blocked.status);
    try std.testing.expectEqualStrings(
        "{\"status\":\"error\",\"code\":\"RATE_LIMITED\"," ++
            "\"message\":\"Auth rate limit exceeded (30 requests / 60s). Retry later.\"}",
        blocked.body,
    );

    // A different client IP still reaches body parsing.
    var other_config = config;
    other_config.client_ip = "198.51.100.11";
    const other = try app.handleRequestWithConfig(allocator, .{
        .method = .POST,
        .target = "/auth/validate",
        .headers = &json_headers,
        .body = "{}",
    }, other_config);
    try std.testing.expectEqual(.bad_request, other.status);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, other.body, .{});
    defer parsed.deinit();
    const code = parsed.value.object.get("code") orelse return error.TestMissingField;
    try std.testing.expectEqualStrings("MISSING_FIELD", code.string);
}
