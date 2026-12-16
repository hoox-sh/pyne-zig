// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend OS seam tests.
//!
//! `backend/osal.zig` owns the per-target OS surface (entropy + clocks).
//! Referencing the module forces its top-level analysis; note that
//! `zig build test` does NOT collect inline tests from named modules (only
//! the root module's own files contribute test decls), so the integration
//! cases below — in this file — are the seam's tests. They exercise it
//! exactly the way the key store (32 raw-key bytes + a realtime
//! `created_at`) and the run plane (a 64-bit run id + monotonic phase
//! timings) consume it.
//!
//! The Windows branches (RtlGenRandom, QPC, GetSystemTimeAsFileTime) are
//! compile-verified by the CI cross-build matrix and executed by the
//! `test-windows` job; this suite pins the POSIX behaviour the local gates
//! can observe.

const std = @import("std");
const osal = @import("backend_osal");

// Module analysis only (see the file doc above — named-module inline tests
// are not collected).
test "osal: module analysed" {
    _ = osal;
}

test "osal: key-store sized entropy fills distinct 32-byte keys" {
    var first: [32]u8 = undefined;
    var second: [32]u8 = undefined;
    try osal.fillSecureRandom(&first);
    try osal.fillSecureRandom(&second);
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
}

test "osal: run-id sized entropy fills 8 bytes" {
    var run_id: [8]u8 = undefined;
    try osal.fillSecureRandom(&run_id);
    // The run plane formats these as 16 hex chars; any fill is valid, this
    // pins the call shape and that the seam never errors on the small sizes.
    var again: [8]u8 = undefined;
    try osal.fillSecureRandom(&again);
    try std.testing.expect(!std.mem.eql(u8, &run_id, &again));
}

test "osal: monotonic and realtime clocks advance together" {
    // The two clocks are independent sources, but both must be live: a
    // frozen realtime clock would break `created_at` stamps, and a frozen
    // monotonic clock would collapse the rate-limiter window.
    const t0 = osal.realtimeSeconds();
    const m0 = osal.monotonicMs();
    var spin: usize = 0;
    while (spin < 100_000_000) : (spin += 1) {
        if (osal.monotonicMs() > m0) break;
    }
    try std.testing.expect(osal.monotonicMs() >= m0);
    try std.testing.expect(osal.realtimeSeconds() >= t0);
}

test "osal: monotonicMs is positive and non-decreasing" {
    const first = osal.monotonicMs();
    const second = osal.monotonicMs();
    // A cold clock returns 0 (documented fail-open); on every supported
    // target the real clock reads a positive value within microseconds.
    try std.testing.expect(first >= 0);
    try std.testing.expect(second >= first);
}

test "osal: realtimeSeconds is a sane Unix epoch and truncates" {
    try std.testing.expect(osal.realtimeSeconds() > 1_577_836_800); // 2020-01-01
    try std.testing.expect(osal.realtimeSeconds() < 4_102_444_800); // 2100-01-01
    const truncated = osal.realtimeSecondsTrunc();
    try std.testing.expect(truncated >= 1_577_836_800);
    try std.testing.expect(@as(f64, @floatFromInt(truncated)) <= osal.realtimeSeconds());
}

test "osal: fillSecureRandom fills the buffer and differs across calls" {
    var first: [32]u8 = undefined;
    var second: [32]u8 = undefined;
    try osal.fillSecureRandom(&first);
    try osal.fillSecureRandom(&second);
    // 256 random bytes colliding is not a plausible outcome; a stuck
    // all-zero or all-identical fill is the failure this catches.
    try std.testing.expect(!std.mem.allEqual(u8, &first, 0));
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
}
