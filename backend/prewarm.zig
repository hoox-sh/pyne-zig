// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `POST /compile/prewarm` — free readiness hook (backend phase 3c).
//!
//! Mirrors the oracle's `compile_prewarm` route (`backend/app.py`) +
//! `prewarm_scripts` (`pynescript/compiler/engine.py`): a manual, unvalidated
//! body `{scripts?: [str | {script}], force?: bool}` with a hard 16-script
//! cap. The route is not schema-validated; per-script failures land in
//! `scripts_failed` / `errors[]` and never fail the request. The route adds
//! `status: "success"` + `prewarm_ms` on top of the `prewarm_scripts` result
//! keys (`has_numba`, `parser_warmed`, `builtins_warmed`,
//! `disk_cache_enabled`, `disk_cache_dir`, `source_entries`, `ir_entries`,
//! `scripts_ok`, `scripts_failed`, `errors`).
//!
//! Documented divergences (none is pinned by the frozen corpus):
//!
//!   * this build has no Numba and no compiler tier, so prewarm exercises the
//!     parse path only — the parser canary + one builtin registration, then
//!     one parse per requested source. The warm-cache flags mirror the
//!     oracle's warm deployment view the frozen contract was captured
//!     against (`has_numba`/`parser_warmed`/`builtins_warmed` true,
//!     `disk_cache_enabled` true with the `/health` shim cache dir);
//!   * counters are per-call (`source_entries`/`ir_entries` count the
//!     sources this request parsed) — the oracle reports process-lifetime
//!     compile-cache sizes, which the corpus normalizes to `<count>`;
//!   * `500 PREWARM_ERROR` is unreachable: the Zig parse path returns
//!     diagnostics instead of raising, so a script that does not parse
//!     becomes `scripts_failed` + an `errors[]` entry
//!     (`scripts[i]: Parse Error: …`, truncated to 240 bytes like the
//!     oracle), and an allocation failure surfaces as the shared INTERNAL
//!     envelope;
//!   * a truthy non-object JSON body is the shared 500 INTERNAL envelope —
//!     the oracle's `dict(request.get_json(silent=True) or {})` raises
//!     `TypeError` and Flask answers its HTML 500.

const std = @import("std");
const pyne = @import("pyne");

const parser = pyne.parser;
const eval = pyne.eval;
const builtins = pyne.builtins;
const osal = @import("backend_osal");

const Allocator = std.mem.Allocator;

/// Allocation failures plus the allocating JSON writer's failure.
pub const Error = Allocator.Error || std.Io.Writer.Error;

/// Hard cap on prewarmed sources — the oracle slices `scripts_raw[:16]`.
pub const max_scripts: usize = 16;

/// Compile cache dir reported by this build (the `/health` shim path, which
/// the corpus normalizes to `<path>`).
pub const disk_cache_dir: []const u8 = "/tmp/pyne-zig/compile-cache";

/// Error-message cap from the oracle (`len(msg) > 240` → 237 bytes + "…").
const max_error_len: usize = 240;

/// Canary source proving the parser is warm (the oracle's `prewarm_parser`
/// parses a small script; this is the same v6 indicator probe `/health`
/// reports on).
const parser_canary =
    \\//@version=6
    \\indicator("prewarm")
    \\plot(close)
;

/// Route status plus the fully serialized response body.
pub const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,
};

/// One entry of the manual `scripts` body list, already normalized to the
/// source text. The oracle drops blank strings, non-string scalars, objects
/// without a string `script`, and blank `script` strings silently.
pub const SourceOutcome = struct {
    source: []const u8,
    ok: bool,
};

/// Collect the prewarmed sources from the manual body (cap 16). The caller
/// owns the returned slice; the strings borrow from `payload`.
pub fn collectSources(
    allocator: Allocator,
    payload: std.json.Value,
) Allocator.Error![]const []const u8 {
    var sources: std.ArrayList([]const u8) = .empty;
    errdefer sources.deinit(allocator);

    const scripts_value = payload.object.get("scripts") orelse
        return sources.toOwnedSlice(allocator);
    if (scripts_value != .array) return sources.toOwnedSlice(allocator);

    const items = scripts_value.array.items;
    const bounded = items[0..@min(items.len, max_scripts)];
    for (bounded) |item| {
        switch (item) {
            .string => |text| {
                if (isBlank(text)) continue;
                try sources.append(allocator, text);
            },
            .object => |entry| {
                const raw = entry.get("script") orelse continue;
                if (raw != .string) continue;
                if (isBlank(raw.string)) continue;
                try sources.append(allocator, raw.string);
            },
            else => {},
        }
    }
    return sources.toOwnedSlice(allocator);
}

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n\x0b\x0c").len == 0;
}

/// Prewarm counters for one request. `source_entries`/`ir_entries` are
/// per-call (the sources that parsed); the warm flags mirror the oracle's
/// warm-cache deployment view.
pub const PrewarmStats = struct {
    has_numba: bool = true,
    parser_warmed: bool = false,
    builtins_warmed: bool = false,
    disk_cache_enabled: bool = true,
    disk_cache_dir: []const u8 = disk_cache_dir,
    source_entries: usize = 0,
    ir_entries: usize = 0,
    scripts_ok: usize = 0,
    scripts_failed: usize = 0,
};

/// Run the prewarm work for `sources`: parser canary, one builtin
/// registration, then one parse per source. `errors` strings are allocated
/// from `allocator` and owned by the caller.
pub fn prewarm(
    allocator: Allocator,
    sources: []const []const u8,
    stats: *PrewarmStats,
    errors: *std.ArrayList([]const u8),
) Error!void {
    // Parser canary.
    {
        var canary = try parser.parse(allocator, parser_canary);
        defer canary.deinit();
        stats.parser_warmed = canary.diagnostics.len == 0;
    }

    // Builtin registration (the warm-cache mirror; `force` has no compiler
    // tier to re-run, so it is accepted and ignored).
    {
        var registry = eval.BuiltinRegistry.init();
        defer registry.deinit(allocator);
        try builtins.registerAll(&registry, allocator);
        stats.builtins_warmed = true;
    }

    for (sources, 0..) |source, index| {
        var result = try parser.parse(allocator, source);
        defer result.deinit();
        if (result.diagnostics.len > 0) {
            stats.scripts_failed += 1;
            const raw = try std.fmt.allocPrint(
                allocator,
                "scripts[{d}]: Parse Error: {s}",
                .{ index, result.diagnostics[0].message },
            );
            defer allocator.free(raw);
            try errors.append(allocator, try truncateError(allocator, raw));
        } else {
            stats.scripts_ok += 1;
        }
    }

    stats.source_entries = stats.scripts_ok;
    stats.ir_entries = stats.scripts_ok;
}

/// The oracle truncates per-script error strings at 240 chars
/// (`msg[:237] + "..."`).
fn truncateError(allocator: Allocator, raw: []const u8) Error![]const u8 {
    if (raw.len <= max_error_len) return allocator.dupe(u8, raw);
    const out = try allocator.alloc(u8, max_error_len);
    @memcpy(out[0 .. max_error_len - 3], raw[0 .. max_error_len - 3]);
    @memcpy(out[max_error_len - 3 ..], "...");
    return out;
}

/// `POST /compile/prewarm` after the manual body decode. `payload` must be a
/// JSON object (`.empty` for an absent body); the HTTP adapter owns that
/// check.
pub fn executePrewarm(allocator: Allocator, payload: std.json.Value) Error!HttpResponse {
    const start_ms = monotonicMs();

    const sources = try collectSources(allocator, payload);
    defer allocator.free(sources);

    var stats = PrewarmStats{};
    var errors: std.ArrayList([]const u8) = .empty;
    defer {
        for (errors.items) |message| allocator.free(message);
        errors.deinit(allocator);
    }
    try prewarm(allocator, sources, &stats, &errors);

    const elapsed_ms = msSince(start_ms);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };

    // Key order mirrors the oracle: `{"status", "prewarm_ms", **result}`.
    try js.beginObject();
    try js.objectField("status");
    try js.write("success");
    try js.objectField("prewarm_ms");
    try js.write(pyRound2(elapsed_ms));
    try js.objectField("has_numba");
    try js.write(stats.has_numba);
    try js.objectField("parser_warmed");
    try js.write(stats.parser_warmed);
    try js.objectField("builtins_warmed");
    try js.write(stats.builtins_warmed);
    try js.objectField("disk_cache_enabled");
    try js.write(stats.disk_cache_enabled);
    try js.objectField("disk_cache_dir");
    try js.write(stats.disk_cache_dir);
    try js.objectField("source_entries");
    try js.write(@as(u64, stats.source_entries));
    try js.objectField("ir_entries");
    try js.write(@as(u64, stats.ir_entries));
    try js.objectField("scripts_ok");
    try js.write(@as(u64, stats.scripts_ok));
    try js.objectField("scripts_failed");
    try js.write(@as(u64, stats.scripts_failed));
    try js.objectField("errors");
    try js.beginArray();
    for (errors.items) |message| try js.write(message);
    try js.endArray();
    try js.endObject();

    return .{ .status = .ok, .body = try aw.toOwnedSlice() };
}

/// Python `round(v, 2)`: nearest hundredth, ties to even, computed on the
/// exact binary value the way CPython's `round(x, ndigits)` does for the
/// values a perf counter produces. Volatile (the corpus normalizes the
/// field to `<duration>`), so only the shape is contractual.
fn pyRound2(v: f64) f64 {
    if (!std.math.isFinite(v)) return v;
    const scaled = v * 100.0;
    const floor_value = @floor(scaled);
    const diff = scaled - floor_value;
    var rounded: f64 = floor_value;
    if (diff > 0.5) {
        rounded = floor_value + 1.0;
    } else if (diff == 0.5) {
        // Exactly representable half: round to the even hundredth.
        rounded = if (@mod(floor_value, 2.0) == 0) floor_value else floor_value + 1.0;
    }
    return rounded / 100.0;
}

// ---------------------------------------------------------------------------
// Host helpers (the same seams `backend/run.zig` uses)
// ---------------------------------------------------------------------------

fn monotonicMs() i64 {
    return osal.monotonicMs();
}

fn msSince(start_ms: i64) f64 {
    const now = monotonicMs();
    if (now < start_ms) return 0.0;
    return @as(f64, @floatFromInt(now - start_ms));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn jsonArray(allocator: Allocator, values: []const std.json.Value) Allocator.Error!std.json.Value {
    return .{ .array = .{ .items = try allocator.dupe(std.json.Value, values) } };
}

test "collectSources caps the source list at 16" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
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

    const sources = try collectSources(allocator, .{ .object = body });
    try testing.expectEqual(@as(usize, 16), sources.len);
    try testing.expectEqualStrings("plot(0)", sources[0]);
    try testing.expectEqualStrings("plot(15)", sources[15]);
}

fn objectWith(allocator: Allocator, key: []const u8, value: std.json.Value) Allocator.Error!std.json.ObjectMap {
    var map = std.json.ObjectMap.init(allocator);
    try map.put(key, value);
    return map;
}

test "collectSources drops blank and malformed entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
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

    const sources = try collectSources(allocator, .{ .object = body });
    try testing.expectEqual(@as(usize, 2), sources.len);
    try testing.expectEqualStrings("plot(close)", sources[0]);
    try testing.expectEqualStrings("//@version=6\nindicator(\"x\")", sources[1]);
}

test "collectSources ignores a non-list scripts field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try objectWith(allocator, "scripts", .{ .string = "plot(close)" });
    const sources = try collectSources(allocator, .{ .object = body });
    try testing.expectEqual(@as(usize, 0), sources.len);
}

test "prewarm counts parse failures without failing the request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var stats = PrewarmStats{};
    var errors: std.ArrayList([]const u8) = .empty;
    defer {
        for (errors.items) |message| allocator.free(message);
        errors.deinit(allocator);
    }

    try prewarm(allocator, &.{ "plot(close)", "indicator(" }, &stats, &errors);

    try testing.expect(stats.parser_warmed);
    try testing.expect(stats.builtins_warmed);
    try testing.expectEqual(@as(usize, 1), stats.scripts_ok);
    try testing.expectEqual(@as(usize, 1), stats.scripts_failed);
    try testing.expectEqual(@as(usize, 1), errors.items.len);
    try testing.expect(std.mem.startsWith(u8, errors.items[0], "scripts[1]: Parse Error: "));
    try testing.expectEqual(@as(usize, 1), stats.source_entries);
    try testing.expectEqual(@as(usize, 1), stats.ir_entries);
}

test "prewarm counters are per-call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const sources = [_][]const u8{"plot(close)"};

    var first = PrewarmStats{};
    var errors: std.ArrayList([]const u8) = .empty;
    defer errors.deinit(allocator);
    try prewarm(allocator, &sources, &first, &errors);
    try testing.expectEqual(@as(usize, 1), first.source_entries);

    var second = PrewarmStats{};
    var more: std.ArrayList([]const u8) = .empty;
    defer more.deinit(allocator);
    try prewarm(allocator, &.{}, &second, &more);
    try testing.expectEqual(@as(usize, 0), second.source_entries);
    try testing.expectEqual(@as(usize, 0), second.scripts_failed);
    try testing.expect(second.parser_warmed);
}

test "truncateError mirrors the 240-byte oracle cap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const short = try truncateError(allocator, "scripts[0]: Parse Error: x");
    try testing.expectEqualStrings("scripts[0]: Parse Error: x", short);

    var long_raw: [300]u8 = undefined;
    @memset(&long_raw, 'a');
    const long = try truncateError(allocator, &long_raw);
    try testing.expectEqual(@as(usize, 240), long.len);
    try testing.expectEqualStrings("...", long[237..]);
}

test "pyRound2 is banker's rounding to the hundredth" {
    try testing.expectEqual(@as(f64, 0.12), pyRound2(0.125));
    try testing.expectEqual(@as(f64, 0.13), pyRound2(0.126));
    try testing.expectEqual(@as(f64, 1.0), pyRound2(1.0));
    try testing.expectEqual(@as(f64, 0.0), pyRound2(0.004));
}
