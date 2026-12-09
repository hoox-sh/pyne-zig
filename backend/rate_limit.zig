// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Per-IP sliding-window rate limiter for the auth endpoints.
//!
//! Oracle: `_IpRateLimiter` and `check_auth_rate_limit` in
//! `pynescript/backend/middleware/free_limits.py`. The Python limiter keeps a
//! `dict[str, deque[float]]` of monotonic hit times per client IP, drops hits
//! older than `now - window`, denies when the window already holds `max_req`
//! entries, and otherwise records the hit. `max_req <= 0` disables the limit.
//! This module keeps the same semantics with millisecond timestamps:
//!
//!   * evict `timestamp < now_ms - window_ms` (the boundary entry at exactly
//!     the cutoff is kept, matching Python's strict `<`),
//!   * deny at `len >= max_req` before appending,
//!   * never allocate or record when `max_req <= 0`.
//!
//! Memory bound: Python starts stale eviction once the map holds more than
//! 10_000 IPs and removes up to 5_000 stale keys. The Zig limiter does the same
//! and then trims the oldest remaining entries until the hard `max_ips` bound
//! holds, so a flood of unique fresh IPs cannot grow the map without limit.
//! `max_ips` is public so tests can exercise the bound with a small cap.
//!
//! Failure policy: **fail open**. Allocation failure while tracking a request
//! returns `true` (the request is allowed) instead of erroring. The Python
//! Redis limiter takes the same stance ("never blocks a request on a
//! rate-limiter outage"); the in-memory limiter must not turn OOM into a 500.
//!
//! Clock: `allow` takes `now_ms` explicitly. Production callers use a
//! monotonic clock (`clock_gettime(CLOCK_MONOTONIC)` in `app.zig`); tests
//! inject a clock and never read wall time.
//!
//! Concurrency: the map is guarded by a tiny spin lock. The current
//! `pyne-backend` accept loop is single-threaded, so the lock is uncontended;
//! it keeps the limiter safe if it is later shared by worker threads.
//!
//! Client IP extraction is here too (`clientIp`), mirroring Python
//! `client_ip()`: `X-Real-IP`, then the rightmost `X-Forwarded-For` hop, then
//! the socket peer, with empty values becoming `"unknown"`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Header = std.http.Header;

pub const default_max_requests: i64 = 30;
pub const default_window_seconds: i64 = 60;
pub const default_max_ips: usize = 10_000;

/// Python removes at most this many stale keys in one eviction pass.
const eviction_batch: usize = 5_000;

const Entry = struct {
    /// Monotonic hit timestamps in milliseconds, oldest first.
    timestamps: std.ArrayList(i64) = .empty,
};

pub const RateLimiter = struct {
    allocator: Allocator,
    /// `AUTH_RATE_LIMIT`; `<= 0` disables the limiter.
    max_req: i64,
    /// `AUTH_RATE_WINDOW_SEC * 1000`.
    window_ms: i64,
    /// Python `int(window)`; used verbatim in the 429 message.
    window_seconds: i64,
    /// Hard bound on tracked IPs. Python's threshold is 10_000; tests lower it.
    max_ips: usize = default_max_ips,
    hits: std.StringHashMap(Entry),
    lock_state: std.atomic.Mutex = .unlocked,

    /// `max_req` is the request budget; `window_seconds` is the sliding window.
    /// A non-positive window is clamped to zero (an instantaneous window); the
    /// env parser below already maps non-positive `AUTH_RATE_WINDOW_SEC` to 60.
    /// Extreme/NaN windows saturate instead of panicking in safe builds.
    pub fn init(allocator: Allocator, max_req: i64, window_seconds: f64) RateLimiter {
        const window_ms = secondsToMilliseconds(window_seconds);
        return .{
            .allocator = allocator,
            .max_req = max_req,
            .window_ms = window_ms,
            // Python `int(window)` truncates toward zero; deriving it from the
            // clamped millisecond value keeps the 429 message consistent.
            .window_seconds = @divTrunc(window_ms, 1000),
            .hits = std.StringHashMap(Entry).init(allocator),
        };
    }

    pub fn deinit(self: *RateLimiter) void {
        self.lock();
        defer self.unlock();

        var iterator = self.hits.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.timestamps.deinit(self.allocator);
        }
        self.hits.deinit();
    }

    /// Record one request from `ip` at `now_ms`. Returns `false` when the
    /// sliding window already holds `max_req` hits. Allocation failure fails
    /// open (`true`) so a limiter outage never blocks auth traffic.
    pub fn allow(self: *RateLimiter, ip: []const u8, now_ms: i64) bool {
        if (self.max_req <= 0) return true;

        self.lock();
        defer self.unlock();

        // Python `cutoff = now - window`; saturate so an extreme injected
        // timestamp cannot overflow into a panic in safe builds.
        const cutoff = now_ms -| self.window_ms;

        const gop = self.hits.getOrPut(ip) catch return true;
        if (!gop.found_existing) {
            const owned_key = self.allocator.dupe(u8, ip) catch {
                // Undo the placeholder entry inserted by getOrPut; the key is
                // still the caller's slice, so it must not be freed.
                _ = self.hits.remove(ip);
                return true;
            };
            gop.key_ptr.* = owned_key;
            gop.value_ptr.* = .{};
        }

        const entry = gop.value_ptr;
        const timestamps = &entry.timestamps;

        // Drop hits strictly older than the cutoff. `copyForwards` keeps the
        // retained suffix contiguous instead of shifting one element at a time.
        var drop: usize = 0;
        while (drop < timestamps.items.len and timestamps.items[drop] < cutoff) {
            drop += 1;
        }
        if (drop != 0) {
            const remaining = timestamps.items.len - drop;
            std.mem.copyForwards(i64, timestamps.items[0..remaining], timestamps.items[drop..]);
            timestamps.shrinkRetainingCapacity(remaining);
        }

        const hits_in_window: i64 = @intCast(timestamps.items.len);
        if (hits_in_window >= self.max_req) return false;

        timestamps.append(self.allocator, now_ms) catch return true;
        self.enforceBound(cutoff);
        return true;
    }

    /// Number of tracked client IPs. Tests use this to assert the memory bound.
    pub fn trackedIps(self: *RateLimiter) usize {
        self.lock();
        defer self.unlock();
        return self.hits.count();
    }

    pub fn maxRequests(self: *const RateLimiter) i64 {
        return self.max_req;
    }

    pub fn windowSeconds(self: *const RateLimiter) i64 {
        return self.window_seconds;
    }

    fn lock(self: *RateLimiter) void {
        while (!self.lock_state.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *RateLimiter) void {
        self.lock_state.unlock();
    }

    /// Keep the map bounded. First pass mirrors Python: remove up to 5_000
    /// stale keys (empty or newest hit older than the cutoff). If the map is
    /// still over `max_ips`, evict oldest-last-hit entries until it fits; this
    /// is the hard bound Python's best-effort stale sweep does not provide.
    fn enforceBound(self: *RateLimiter, cutoff: i64) void {
        if (self.hits.count() <= self.max_ips) return;

        var stale_keys: std.ArrayList([]const u8) = .empty;
        defer stale_keys.deinit(self.allocator);

        var iterator = self.hits.iterator();
        while (iterator.next()) |entry| {
            const timestamps = entry.value_ptr.timestamps.items;
            const stale = timestamps.len == 0 or timestamps[timestamps.len - 1] < cutoff;
            if (!stale) continue;
            stale_keys.append(self.allocator, entry.key_ptr.*) catch return;
            if (stale_keys.items.len >= eviction_batch) break;
        }
        for (stale_keys.items) |key| self.removeEntry(key);

        while (self.hits.count() > self.max_ips) {
            var oldest_key: ?[]const u8 = null;
            var oldest_stamp: i64 = std.math.maxInt(i64);

            var scan = self.hits.iterator();
            while (scan.next()) |entry| {
                const timestamps = entry.value_ptr.timestamps.items;
                const last: i64 = if (timestamps.len == 0)
                    std.math.minInt(i64)
                else
                    timestamps[timestamps.len - 1];
                if (oldest_key == null or last < oldest_stamp) {
                    oldest_stamp = last;
                    oldest_key = entry.key_ptr.*;
                }
            }

            const key = oldest_key orelse break;
            self.removeEntry(key);
        }
    }

    fn removeEntry(self: *RateLimiter, key: []const u8) void {
        if (self.hits.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
            var timestamps = removed.value.timestamps;
            timestamps.deinit(self.allocator);
        }
    }
};

fn secondsToMilliseconds(seconds: f64) i64 {
    if (!(seconds > 0)) return 0;

    // Keep the arithmetic inside i64 even when a hostile env value produces a
    // huge or non-finite f64. Half of i64::MAX leaves ample headroom for the
    // `now_ms -| window_ms` cutoff.
    const max_ms: i64 = std.math.maxInt(i64) / 2;
    const max_ms_float: f64 = @floatFromInt(max_ms);
    const scaled = seconds * 1000.0;
    if (!std.math.isFinite(scaled) or scaled >= max_ms_float) return max_ms;
    return @intFromFloat(scaled);
}

// ---------------------------------------------------------------------------
// Environment parsing (Python `_env_int` / `auth_rate_limit`)
// ---------------------------------------------------------------------------

/// `_env_int("AUTH_RATE_LIMIT", 30)`: trim, parse a base-10 integer, clamp
/// negatives to zero, and fall back to 30 when empty or invalid. Zero stays
/// zero, which disables the limiter.
pub fn envMaxRequests(raw: ?[]const u8) i64 {
    return envInt(raw, default_max_requests);
}

/// `float(_env_int("AUTH_RATE_WINDOW_SEC", 60) or 60)`: empty/invalid falls
/// back to 60; a parsed zero or negative also becomes 60 (Python's `or 60`).
pub fn envWindowSeconds(raw: ?[]const u8) i64 {
    const value = envInt(raw, default_window_seconds);
    return if (value <= 0) default_window_seconds else value;
}

fn envInt(raw: ?[]const u8, default: i64) i64 {
    const text = trimWhitespace(raw orelse "");
    if (text.len == 0) return default;
    const value = std.fmt.parseInt(i64, text, 10) catch return default;
    return @max(0, value);
}

// ---------------------------------------------------------------------------
// Client IP (Python `client_ip()`)
// ---------------------------------------------------------------------------

/// Best-effort client IP behind the bundled nginx proxy.
///
/// nginx appends the peer address to any client-supplied `X-Forwarded-For`
/// (`$proxy_add_x_forwarded_for`), so the first hop is attacker-controlled.
/// Prefer nginx's `X-Real-IP`, then the rightmost XFF hop, and only then the
/// socket peer. An empty value becomes `"unknown"`. A present but empty
/// rightmost XFF hop also becomes `"unknown"` and does not fall back to the
/// peer, exactly like the Python oracle.
pub fn clientIp(headers: []const Header, peer: ?[]const u8) []const u8 {
    if (findHeader(headers, "x-real-ip")) |raw| {
        const real = trimWhitespace(raw);
        if (real.len != 0) return real;
    }

    if (findHeader(headers, "x-forwarded-for")) |raw| {
        const forwarded = trimWhitespace(raw);
        if (forwarded.len != 0) {
            const last_comma = std.mem.lastIndexOfScalar(u8, forwarded, ',');
            const hop = if (last_comma) |index|
                trimWhitespace(forwarded[index + 1 ..])
            else
                forwarded;
            return if (hop.len != 0) hop else "unknown";
        }
    }

    const remote = trimWhitespace(peer orelse "");
    return if (remote.len != 0) remote else "unknown";
}

fn findHeader(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn trimWhitespace(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\n\r\x0b\x0c");
}

// ---------------------------------------------------------------------------
// Tests for the pure helpers live with the route/limiter suite in
// tests/backend_rate_limit_test.zig; this module keeps production code only.
// ---------------------------------------------------------------------------
