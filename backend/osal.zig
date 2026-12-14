// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Cross-platform OS services for the backend targets.
//!
//! `std.c.getrandom` is Linux-only and `std.posix.poll`/`sigaction` are not
//! available on the Windows target of this Zig release, so the backend keeps
//! one seam for the OS surface that differs per target:
//!
//!   * **Linux** (glibc >= 2.25 / musl / Android >= 28): `getrandom(2)` via
//!     `std.c.getrandom` — the same source as the key store's raw keys.
//!   * **macOS / BSD family**: `arc4random_buf(3)` via `std.c`.
//!   * **Windows**: `RtlGenRandom` (`advapi32!SystemFunction036`), the CSPRNG
//!     behind `CryptGenRandom`; the extern library string makes Zig link
//!     `advapi32` automatically.
//!
//! Monotonic and realtime clocks stay on `std.c.clock_gettime` everywhere —
//! mingw provides it on Windows and it is the same source the Python oracle
//! reads through `time.perf_counter()` / `time.time()`.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{EntropyUnavailable};

// ---------------------------------------------------------------------------
// Clocks
// ---------------------------------------------------------------------------

/// Monotonic milliseconds — `CLOCK_MONOTONIC` on POSIX, the query performance
/// counter on Windows. The same source the Python limiter and timers read
/// through `time.perf_counter()`. A clock failure returns 0, which collapses
/// the limiter window to simultaneous hits and still enforces the cap.
pub fn monotonicMs() i64 {
    if (builtin.os.tag == .windows) {
        const ntdll = std.os.windows.ntdll;
        var counter: std.os.windows.LARGE_INTEGER = undefined;
        if (ntdll.RtlQueryPerformanceCounter(&counter) == .FALSE) return 0;
        var frequency: std.os.windows.LARGE_INTEGER = undefined;
        if (ntdll.RtlQueryPerformanceFrequency(&frequency) == .FALSE or frequency <= 0) return 0;
        // QPC ticks → whole milliseconds; the division order keeps the
        // product inside i64 for any realistic uptime and QPC frequency.
        return @intCast(@divFloor(counter * 1000, frequency));
    }
    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &timestamp) != 0) return 0;
    return @as(i64, @intCast(timestamp.sec)) * 1000 +
        @divTrunc(@as(i64, @intCast(timestamp.nsec)), std.time.ns_per_ms);
}

/// Realtime seconds with sub-second precision — `CLOCK_REALTIME` on POSIX,
/// `GetSystemTimeAsFileTime` on Windows (Windows epoch 1601, 100 ns units).
pub fn realtimeSeconds() f64 {
    if (builtin.os.tag == .windows) {
        var file_time: FileTime = undefined;
        GetSystemTimeAsFileTime(&file_time);
        const ticks: i64 = (@as(i64, file_time.high) << 32) | @as(i64, file_time.low);
        // 116444736000000000 = the 1601→1970 epoch offset in 100 ns units.
        const unix_100ns = ticks - 116_444_736_000_000_000;
        return @as(f64, @floatFromInt(unix_100ns)) / 1e7;
    }
    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &timestamp) != 0) return 0;
    return @as(f64, @floatFromInt(timestamp.sec)) +
        @as(f64, @floatFromInt(timestamp.nsec)) / std.time.ns_per_s;
}

/// Realtime whole seconds (usage timestamps, health clocks).
pub fn realtimeSecondsTrunc() i64 {
    const seconds = realtimeSeconds();
    if (!(seconds > 0)) return 0;
    if (seconds >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) {
        return std.math.maxInt(i64);
    }
    return @intFromFloat(seconds);
}

const FileTime = extern struct {
    low: u32,
    high: u32,
};

extern "kernel32" fn GetSystemTimeAsFileTime(lp_file_time: *FileTime) callconv(.c) void;

// ---------------------------------------------------------------------------
// Entropy
// ---------------------------------------------------------------------------

/// Fill `buffer` with OS CSPRNG bytes.
pub fn fillSecureRandom(buffer: []u8) Error!void {
    if (builtin.os.tag == .windows) {
        return fillWindows(buffer);
    }
    if (comptime @TypeOf(std.c.getrandom) != void) {
        var offset: usize = 0;
        while (offset < buffer.len) {
            const rc = std.c.getrandom(buffer.ptr + offset, buffer.len - offset, 0);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    const written: usize = @intCast(rc);
                    if (written == 0) return error.EntropyUnavailable;
                    offset += written;
                },
                .INTR => continue,
                else => return error.EntropyUnavailable,
            }
        }
        return;
    }
    if (comptime @TypeOf(std.c.arc4random_buf) != void) {
        std.c.arc4random_buf(buffer.ptr, buffer.len);
        return;
    }
    @compileError("no OS entropy source for this target");
}

fn fillWindows(buffer: []u8) Error!void {
    const RtlGenRandom = struct {
        extern "advapi32" fn SystemFunction036(
            random_buffer: *anyopaque,
            random_buffer_length: u32,
        ) callconv(.c) u8;
    };
    var offset: usize = 0;
    while (offset < buffer.len) {
        const chunk: u32 = @intCast(@min(buffer.len - offset, std.math.maxInt(u32)));
        if (RtlGenRandom.SystemFunction036(buffer.ptr + offset, chunk) == 0) {
            return error.EntropyUnavailable;
        }
        offset += chunk;
    }
}
