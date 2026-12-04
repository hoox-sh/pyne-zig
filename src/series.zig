// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Per-call-site series buffers, Pine history indexing, and `var`/`varip`
//! persistence hooks (E0).
//!
//! # Pine indexing
//!
//! `series[0]` is the current bar, `series[1]` one bar ago, and so on. An
//! out-of-range, negative, `na`, NaN or non-numeric offset yields `na` — it
//! never invents `0` and never raises. This mirrors PYNE's
//! `ChronologicalSeriesBuffer.lookback` and `PineSeries.__getitem__`.
//!
//! # Storage
//!
//! [`Series`] is a chronological ring with deterministic growth:
//!
//! - unbounded (`maxlen == null`): capacity starts at 8 and doubles; the
//!   oldest sample is always physical index 0 (`start == 0`);
//! - capped (`maxlen != null`): capacity is exactly `maxlen`; once full,
//!   appending overwrites the oldest slot and advances `start` (O(1)).
//!
//! Growth is deterministic (8, 16, 32, …), not allocator-defined. The buffer
//! is allocated from the run arena, so dropping the old buffer during growth
//! is a no-op in the arena and a real free for a GPA (unit tests).
//!
//! # Ownership
//!
//! `Series.append` / `setCurrent` clone the value into the buffer's allocator
//! ([`Value.clone`]); tuples are copied, scalars are free. The caller must
//! pass the **run** allocator, never the per-bar scratch allocator, because a
//! series outlives the bar.
//!
//! [`SeriesStore`] keys series by stable AST call-site identity (`usize`,
//! usually `@intFromPtr(call_node)`), so the same builtin call on every bar
//! reads and writes one buffer. [`Persist`] keys `var`/`varip` declarations by
//! their declaration-site identity and implements the start-of-bar carry that
//! keeps `x[1]` pointing at the prior bar's value.

const std = @import("std");
const Value = @import("value.zig").Value;

/// Default history depth. Matches PYNE `DEFAULT_PINESERIES_HISTORY`; the
/// plan's `max_bars_back` handling (E2) may raise it per run.
pub const DEFAULT_HISTORY_LENGTH: usize = 1000;

/// Default host-list cap (PYNE `DEFAULT_SERIES_MAX`), reserved for E1/E2.
pub const DEFAULT_SERIES_MAX: usize = 256;

/// Slack before an amortised trim (PYNE `SERIES_CAP_SLACK`), reserved for E2.
pub const SERIES_CAP_SLACK: usize = 64;

/// Initial capacity for an unbounded series. Growth doubles from here.
pub const MIN_GROWTH_CAPACITY: usize = 8;

/// Chronological ring of bar samples with O(1) Pine lookback.
pub const Series = struct {
    /// Physical storage. `slots.len` is the capacity; zero until first append.
    slots: []Value = &.{},
    /// Physical index of the oldest sample when `len > 0` (ring mode).
    start: usize = 0,
    /// Number of live samples (≤ `slots.len`).
    len: usize = 0,
    /// Hard capacity; `null` grows without bound. Always > 0 when set.
    maxlen: ?usize = null,

    /// Create an empty series. `maxlen == 0` is normalised to `null`
    /// (unbounded), mirroring the "falsy → default" constructor policy;
    /// negative caps are unrepresentable.
    pub fn init(maxlen: ?usize) Series {
        const cap: ?usize = if (maxlen) |m| (if (m == 0) null else m) else null;
        return .{ .maxlen = cap };
    }

    /// Push a new sample (newest). In capped mode the oldest sample is
    /// dropped once full. Allocates from `alloc` (the run arena) and clones
    /// the value so the buffer never aliases per-bar scratch memory.
    pub fn append(self: *Series, alloc: std.mem.Allocator, value: Value) std.mem.Allocator.Error!void {
        if (self.maxlen) |cap| {
            if (self.slots.len == 0) {
                self.slots = try alloc.alloc(Value, cap);
                self.start = 0;
            }
            if (self.len < cap) {
                const idx = (self.start + self.len) % cap;
                self.slots[idx] = try value.clone(alloc);
                self.len += 1;
            } else {
                self.slots[self.start] = try value.clone(alloc);
                self.start = (self.start + 1) % cap;
            }
            return;
        }
        if (self.len == self.slots.len) try self.grow(alloc);
        const cap = self.slots.len;
        const idx = (self.start + self.len) % cap;
        self.slots[idx] = try value.clone(alloc);
        self.len += 1;
    }

    /// Alias for [`append`] (PineSeries API symmetry).
    pub fn update(self: *Series, alloc: std.mem.Allocator, value: Value) std.mem.Allocator.Error!void {
        try self.append(alloc, value);
    }

    /// Overwrite the newest sample without pushing a new history slot.
    ///
    /// Used for same-bar `x = …` / `x := …` sequences so `x[1]` remains the
    /// previous bar's final value (PYNE `PineSeries.set_current`). An empty
    /// series appends the value (there is nothing to overwrite).
    pub fn setCurrent(self: *Series, alloc: std.mem.Allocator, value: Value) std.mem.Allocator.Error!void {
        if (self.len == 0 or self.slots.len == 0) {
            try self.append(alloc, value);
            return;
        }
        const cap = self.slots.len;
        const idx = (self.start + self.len - 1) % cap;
        self.slots[idx] = try value.clone(alloc);
    }

    /// Sample at Pine offset `offset` (0 = current), or `null` past history.
    pub fn get(self: *const Series, offset: usize) ?Value {
        if (offset >= self.len or self.slots.len == 0) return null;
        const cap = self.slots.len;
        const idx = (self.start + self.len - 1 - offset) % cap;
        return self.slots[idx];
    }

    /// Sample at a runtime Pine offset, or `na` for OOB/negative/NaN/invalid.
    pub fn at(self: *const Series, offset: Value) Value {
        const off = coerceOffset(offset) orelse return .na;
        return self.get(off) orelse .na;
    }

    /// Current sample, or `na` when empty.
    pub fn current(self: *const Series) Value {
        return self.get(0) orelse .na;
    }

    /// Drop all samples but keep allocated capacity.
    pub fn clear(self: *Series) void {
        self.start = 0;
        self.len = 0;
    }

    /// Materialise oldest → newest into `alloc` (a copy, used by TA windows).
    pub fn chronological(self: *const Series, alloc: std.mem.Allocator) std.mem.Allocator.Error![]const Value {
        const out = try alloc.alloc(Value, self.len);
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            out[i] = self.get(self.len - 1 - i) orelse .na;
        }
        return out;
    }

    /// Free physical storage. Safe with an arena allocator (free is a no-op
    /// for arena-owned memory) and required for GPA-backed unit tests.
    pub fn deinit(self: *Series, alloc: std.mem.Allocator) void {
        if (self.slots.len != 0) alloc.free(self.slots);
        self.slots = &.{};
        self.start = 0;
        self.len = 0;
    }

    fn grow(self: *Series, alloc: std.mem.Allocator) std.mem.Allocator.Error!void {
        const old = self.slots;
        const new_cap = if (old.len == 0) MIN_GROWTH_CAPACITY else old.len * 2;
        const fresh = try alloc.alloc(Value, new_cap);
        // Unbounded mode always has start == 0; copy chronological order.
        @memcpy(fresh[0..self.len], old[0..self.len]);
        if (old.len != 0) alloc.free(old);
        self.slots = fresh;
        self.start = 0;
    }
};

/// Coerce a Pine history offset: int, bool (0/1), or float truncated toward
/// zero. `na`, NaN, negatives and out-of-range values are `null` (→ `na`).
pub fn coerceOffset(offset: Value) ?usize {
    return switch (offset) {
        .int => |i| if (i < 0) null else @intCast(i),
        .bool => |b| @as(usize, if (b) 1 else 0),
        .float => |f| blk: {
            if (std.math.isNan(f)) break :blk null;
            const t = @trunc(f);
            if (t < 0) break :blk null;
            // Guard the float→int cast: `@intFromFloat` traps out of range.
            if (t >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) break :blk null;
            break :blk @as(usize, @intFromFloat(t));
        },
        else => null,
    };
}

/// Per-call-site series store. The key is a stable AST node identity (the
/// address of the call node inside the parse arena), so a builtin invoked on
/// every bar reads the same buffer.
pub const SeriesStore = struct {
    map: std.AutoHashMapUnmanaged(usize, *Series) = .empty,

    /// Return the series for `site`, creating it (run-arena allocated) on
    /// first use. `maxlen` only applies at creation.
    pub fn getOrCreate(
        self: *SeriesStore,
        alloc: std.mem.Allocator,
        site: usize,
        maxlen: ?usize,
    ) std.mem.Allocator.Error!*Series {
        if (self.map.get(site)) |s| return s;
        const s = try alloc.create(Series);
        s.* = Series.init(maxlen);
        try self.map.put(alloc, site, s);
        return s;
    }

    /// Existing series for `site`, or `null`.
    pub fn get(self: *const SeriesStore, site: usize) ?*Series {
        return self.map.get(site);
    }

    /// Free the index only; the series buffers are owned by their allocator
    /// (the run arena, normally). Call before dropping a GPA.
    pub fn deinit(self: *SeriesStore, alloc: std.mem.Allocator) void {
        self.map.deinit(alloc);
    }
};

/// `var` vs `varip`. Historical bars treat them identically; on a realtime
/// forming bar `varip` re-runs its initializer (PYNE's documented behaviour).
pub const PersistMode = enum { var_decl, varip };

/// One persisted declaration. `name` points at the AST source (stable);
/// `value` is a run-arena copy of the current bar's value; `series` is the
/// optional history buffer when the name is used with `name[n]`.
pub const PersistEntry = struct {
    name: []const u8,
    value: Value,
    series: ?*Series = null,
    mode: PersistMode,
    /// Bar index of the last sample pushed/marked for this declaration.
    last_written_bar: i64 = -1,
};

/// `var`/`varip` persistence map keyed by declaration-site identity.
pub const Persist = struct {
    map: std.AutoHashMapUnmanaged(usize, PersistEntry) = .empty,

    /// True when the declaration must evaluate its initializer this
    /// execution: first-ever execution, or a `varip` on a realtime tick.
    pub fn needsInit(self: *const Persist, site: usize, mode: PersistMode, is_realtime: bool) bool {
        if (mode == .varip and is_realtime) return true;
        return !self.map.contains(site);
    }

    /// Existing entry for `site`, or `null`.
    pub fn get(self: *Persist, site: usize) ?*PersistEntry {
        return self.map.getPtr(site);
    }

    /// Store/overwrite an entry, cloning `value` into `alloc` (run arena).
    /// `entry.last_written_bar` is the caller's bar index.
    pub fn put(self: *Persist, alloc: std.mem.Allocator, site: usize, entry: PersistEntry) std.mem.Allocator.Error!void {
        var stored = entry;
        stored.value = try entry.value.clone(alloc);
        try self.map.put(alloc, site, stored);
    }

    /// Mark a declaration as written on `bar_index` (no extra carry next bar).
    pub fn markWritten(self: *Persist, site: usize, bar_index: i64) void {
        if (self.map.getPtr(site)) |e| e.last_written_bar = bar_index;
    }

    /// Start-of-bar carry: for every persisted series not yet written this
    /// bar, push the stored value as this bar's sample so `x[1]` sees the
    /// prior bar's final value (PYNE `_commit_unwritten_history`).
    ///
    /// A realtime forming bar skips the carry: PYNE keeps the incoming tick's
    /// value at `history[0]` and does not duplicate it into `history[1]`.
    pub fn beginBar(
        self: *Persist,
        alloc: std.mem.Allocator,
        bar_index: i64,
        is_realtime: bool,
    ) std.mem.Allocator.Error!void {
        if (is_realtime) return;
        var it = self.map.iterator();
        while (it.next()) |kv| {
            const e = kv.value_ptr;
            if (e.series) |s| {
                if (e.last_written_bar != bar_index) {
                    try s.update(alloc, e.value);
                    e.last_written_bar = bar_index;
                }
            }
        }
    }

    /// Free the index. Series buffers remain owned by the run arena.
    pub fn deinit(self: *Persist, alloc: std.mem.Allocator) void {
        self.map.deinit(alloc);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "series: append, lookback, OOB and offset coercion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = Series.init(null);
    try s.append(a, .{ .int = 10 });
    try s.append(a, .{ .int = 20 });
    try s.append(a, .{ .int = 30 });

    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expect(Value.eql(s.current(), .{ .int = 30 }));
    try testing.expect(Value.eql(s.get(1).?, .{ .int = 20 }));
    try testing.expect(Value.eql(s.get(2).?, .{ .int = 10 }));
    try testing.expectEqual(@as(?Value, null), s.get(3));
    try testing.expect(Value.eql(s.at(.{ .int = 1 }), .{ .int = 20 }));
    try testing.expect(Value.eql(s.at(.{ .float = 1.9 }), .{ .int = 20 }));
    try testing.expect(Value.eql(s.at(.{ .bool = true }), .{ .int = 20 }));
    try testing.expect(Value.eql(s.at(.{ .int = -1 }), .na));
    try testing.expect(Value.eql(s.at(.{ .float = std.math.nan(f64) }), .na));
    try testing.expect(Value.eql(s.at(.{ .int = 99 }), .na));
    try testing.expect(Value.eql(s.at(.na), .na));
}

test "series: deterministic growth keeps chronological order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = Series.init(null);
    var i: i64 = 0;
    while (i < 40) : (i += 1) try s.append(a, .{ .int = i });

    try testing.expectEqual(@as(usize, 40), s.len);
    try testing.expect(Value.eql(s.get(0).?, .{ .int = 39 }));
    try testing.expect(Value.eql(s.get(39).?, .{ .int = 0 }));
    try testing.expectEqual(@as(?Value, null), s.get(40));

    const chrono = try s.chronological(a);
    try testing.expectEqual(@as(usize, 40), chrono.len);
    try testing.expect(Value.eql(chrono[0], .{ .int = 0 }));
    try testing.expect(Value.eql(chrono[39], .{ .int = 39 }));
}

test "series: capped ring overwrites oldest and keeps O(1) lookback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = Series.init(3);
    var i: i64 = 0;
    while (i < 5) : (i += 1) try s.append(a, .{ .int = i });

    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expect(Value.eql(s.get(0).?, .{ .int = 4 }));
    try testing.expect(Value.eql(s.get(1).?, .{ .int = 3 }));
    try testing.expect(Value.eql(s.get(2).?, .{ .int = 2 }));
    try testing.expectEqual(@as(?Value, null), s.get(3));

    const chrono = try s.chronological(a);
    try testing.expectEqual(@as(usize, 3), chrono.len);
    try testing.expect(Value.eql(chrono[0], .{ .int = 2 }));
    try testing.expect(Value.eql(chrono[2], .{ .int = 4 }));
}

test "series: setCurrent overwrites without pushing history" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = Series.init(null);
    try s.append(a, .{ .int = 1 });
    try s.append(a, .{ .int = 2 });
    try s.setCurrent(a, .{ .int = 9 });

    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expect(Value.eql(s.get(0).?, .{ .int = 9 }));
    try testing.expect(Value.eql(s.get(1).?, .{ .int = 1 }));
}

test "series: store keys by call site" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var store = SeriesStore{};
    const s1 = try store.getOrCreate(a, 0x1234, null);
    try s1.append(a, .{ .int = 7 });
    const s2 = try store.getOrCreate(a, 0x1234, null);
    try testing.expect(s1 == s2);
    try testing.expect(Value.eql(s2.current(), .{ .int = 7 }));

    const other = try store.getOrCreate(a, 0x5678, 2);
    try testing.expect(other != s1);
    try testing.expectEqual(@as(?*Series, null), store.get(0x9999));
}

test "persist: var initialises once and carries its series across bars" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var p = Persist{};
    const site: usize = 42;

    // Bar 0: first execution evaluates the initializer.
    try testing.expect(p.needsInit(site, .var_decl, false));
    var s = Series.init(null);
    try s.append(a, .{ .int = 7 });
    try p.put(a, site, .{ .name = "x", .value = .{ .int = 7 }, .series = &s, .mode = .var_decl, .last_written_bar = 0 });
    try testing.expect(!p.needsInit(site, .var_decl, false));

    // Bar 1: no declaration write, so beginBar carries the value.
    try p.beginBar(a, 1, false);
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expect(Value.eql(s.get(0).?, .{ .int = 7 }));
    try testing.expect(Value.eql(s.get(1).?, .{ .int = 7 }));

    // A same-bar reassignment updates the stored value; the next bar carries it.
    p.get(site).?.value = .{ .int = 8 };
    try s.setCurrent(a, .{ .int = 8 });
    try p.beginBar(a, 2, false);
    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expect(Value.eql(s.get(0).?, .{ .int = 8 }));
    try testing.expect(Value.eql(s.get(1).?, .{ .int = 8 }));
    try testing.expect(Value.eql(s.get(2).?, .{ .int = 7 }));
}

test "persist: varip re-initialises only on realtime ticks" {
    var p = Persist{};
    const site: usize = 7;
    try testing.expect(p.needsInit(site, .varip, false));
    try p.put(testing.allocator, site, .{ .name = "v", .value = .{ .int = 1 }, .mode = .varip, .last_written_bar = 0 });
    defer p.deinit(testing.allocator);

    try testing.expect(!p.needsInit(site, .varip, false));
    try testing.expect(p.needsInit(site, .varip, true));
}
