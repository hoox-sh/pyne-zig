// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E1b — builtin golden table, both surfaces.
//!
//! `tests/golden/eval/builtins.tsv` is copied byte-identically from
//! `pyne-rust/tests/golden/eval/builtins.tsv` and regenerated from PYNE by
//! `scripts/builtin_golden.py --check` (the gate). Each supported row is
//! parsed, evaluated through `eval.evalBarsWithOptions` **and** `ir.run` with
//! one synthetic bar and the production registry, then compared with the
//! PYNE-generated expected value.
//!
//! E1b implements the remaining scalar names (`str.*`, `color.*`, `input.*`,
//! bare `na`/`nz`, `plot.linestyle_*`, `array.from`), so every row that PYNE
//! can evaluate is now checked. Any future row whose root callee is not in
//! `builtins.registered_names` is still counted as out-of-scope; the pinned
//! count below is zero, so adding such a row fails loudly. Rows PYNE itself
//! cannot evaluate (`unsupported_by_pyne`) are pinned by the unit tests in
//! `src/builtins.zig` and re-checked here as an exact set.
//!
//! The row counts are asserted. A golden-table edit therefore forces a
//! deliberate update to this test instead of quietly changing coverage.

const std = @import("std");
const pyne = @import("pyne");

const ast = pyne.ast;
const eval = pyne.eval;
const ir = pyne.ir;
const Value = pyne.value.Value;
const testing = std.testing;

/// Embedded at comptime: the test does not depend on the process cwd.
const tsv = @embedFile("golden/eval/builtins.tsv");

const Expected = union(enum) {
    na,
    int: i64,
    float: f64,
    boolean: bool,
    string: []const u8,
    color: []const u8,
};

const Counts = struct {
    total: usize = 0,
    checked: usize = 0,
    out_of_scope: usize = 0,
    unsupported: usize = 0,
};

const one_bar = [_]eval.Bar{.{
    .open = 1.0,
    .high = 1.0,
    .low = 1.0,
    .close = 1.0,
    .volume = 1.0,
    .time = 1_700_000_000,
    .bar_index = 0,
}};

fn unescape(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '\\') {
            try out.append(alloc, raw[i]);
            continue;
        }
        i += 1;
        if (i >= raw.len) return error.BadEscape;
        try out.append(alloc, switch (raw[i]) {
            '\\' => '\\',
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => return error.BadEscape,
        });
    }
    return out.toOwnedSlice(alloc);
}

fn parseExpected(alloc: std.mem.Allocator, raw: []const u8) !Expected {
    if (std.mem.eql(u8, raw, "na")) return .na;
    if (std.mem.startsWith(u8, raw, "int:")) {
        return .{ .int = try std.fmt.parseInt(i64, raw["int:".len..], 10) };
    }
    if (std.mem.startsWith(u8, raw, "float:")) {
        return .{ .float = try std.fmt.parseFloat(f64, raw["float:".len..]) };
    }
    if (std.mem.startsWith(u8, raw, "bool:")) {
        const rest = raw["bool:".len..];
        if (std.mem.eql(u8, rest, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, rest, "false")) return .{ .boolean = false };
        return error.BadBool;
    }
    if (std.mem.startsWith(u8, raw, "str:")) {
        return .{ .string = try unescape(alloc, raw["str:".len..]) };
    }
    if (std.mem.startsWith(u8, raw, "color:")) {
        return .{ .color = raw["color:".len..] };
    }
    return error.BadExpected;
}

/// Canonical TSV color form: lowercase `#rrggbb`, or `#rrggbbaa` when the
/// alpha byte is not opaque. Returns a slice into `buf`.
fn canonicalColor(text: []const u8, buf: *[9]u8) ?[]const u8 {
    if (text.len < 7 or text[0] != '#') return null;
    const hex = text[1..];
    if (hex.len != 6 and hex.len != 8) return null;
    for (hex) |c| {
        if (!std.ascii.isHex(c)) return null;
    }
    buf[0] = '#';
    for (0..6) |i| buf[1 + i] = std.ascii.toLower(hex[i]);
    if (hex.len == 6) return buf[0..7];
    if (std.ascii.toLower(hex[6]) == 'f' and std.ascii.toLower(hex[7]) == 'f') return buf[0..7];
    buf[7] = std.ascii.toLower(hex[6]);
    buf[8] = std.ascii.toLower(hex[7]);
    return buf[0..9];
}

fn expectGolden(expected: Expected, actual: Value) !void {
    switch (expected) {
        .na => {
            if (!actual.isStrictNa()) {
                std.debug.print("expected na, got {s}\n", .{actual.typeName()});
                return error.GoldenMismatch;
            }
        },
        .int => |e| {
            if (actual != .int or actual.int != e) {
                std.debug.print("expected int:{d}, got {s}\n", .{ e, actual.typeName() });
                return error.GoldenMismatch;
            }
        },
        .float => |e| {
            if (actual != .float or actual.float != e) {
                if (actual == .float) {
                    std.debug.print("expected float:{d} (0x{x}), got {d} (0x{x})\n", .{
                        e, @as(u64, @bitCast(e)), actual.float, @as(u64, @bitCast(actual.float)),
                    });
                } else {
                    std.debug.print("expected float:{d} (0x{x}), got {s}\n", .{ e, @as(u64, @bitCast(e)), actual.typeName() });
                }
                return error.GoldenMismatch;
            }
        },
        .boolean => |e| {
            try testing.expect(actual == .bool);
            try testing.expectEqual(e, actual.bool);
        },
        .string => |e| {
            try testing.expect(actual == .string);
            try testing.expectEqualStrings(e, actual.string);
        },
        .color => |e| {
            try testing.expect(actual == .color or actual == .string);
            const text = if (actual == .color) actual.color else actual.string;
            // PYNE `Color.__str__` is `#RRGGBBAA` uppercase; the TSV stores the
            // canonical lowercase form and drops an opaque `ff`. Canonicalise
            // the engine value before comparing, so both representations are
            // accepted without weakening the component check.
            var color_buf: [9]u8 = undefined;
            const canonical = canonicalColor(text, &color_buf) orelse {
                std.debug.print("expected color:{s}, got malformed color {s}\n", .{ e, text });
                return error.GoldenMismatch;
            };
            if (!std.mem.eql(u8, e, canonical)) {
                std.debug.print("expected color:{s}, got {s} (canonical {s})\n", .{ e, text, canonical });
                return error.GoldenMismatch;
            }
        },
    }
}

/// Append `expr`'s dotted path (`math.abs`, `str.tostring`, …) to `buf`.
/// Returns false for shapes that are not a name/attribute chain.
fn appendQualified(buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, expr: *const ast.Expr) !bool {
    switch (expr.*) {
        .Name => |n| {
            try buf.appendSlice(alloc, n.id);
            return true;
        },
        .Attribute => |a| {
            if (!try appendQualified(buf, alloc, a.value)) return false;
            try buf.append(alloc, '.');
            try buf.appendSlice(alloc, a.attr);
            return true;
        },
        .Specialize => |s| return appendQualified(buf, alloc, s.value),
        .Qualify => |q| return appendQualified(buf, alloc, q.value),
        else => return false,
    }
}

fn rootCallee(alloc: std.mem.Allocator, expr: *const ast.Expr) !?[]const u8 {
    const target: *const ast.Expr = switch (expr.*) {
        .Call => |c| c.func,
        .Attribute, .Name => expr,
        else => return null,
    };
    var buf = std.ArrayListUnmanaged(u8).empty;
    if (!try appendQualified(&buf, alloc, target)) {
        buf.deinit(alloc);
        return null;
    }
    return try buf.toOwnedSlice(alloc);
}

fn isSupportedName(name: []const u8) bool {
    for (pyne.builtins.registered_names) |registered| {
        if (std.mem.eql(u8, name, registered)) return true;
    }
    // Math constants are values, not registry names, but the golden table
    // covers them and they are in scope.
    return std.mem.eql(u8, name, "math.pi") or
        std.mem.eql(u8, name, "math.e") or
        std.mem.eql(u8, name, "math.phi") or
        std.mem.eql(u8, name, "math.rphi");
}

fn checkSupportedRow(
    alloc: std.mem.Allocator,
    registry: *const eval.BuiltinRegistry,
    id: []const u8,
    expr: []const u8,
    expected: Expected,
) !void {
    const source = try std.fmt.allocPrint(alloc, "{s}\n", .{expr});
    defer alloc.free(source);

    var parsed = try pyne.parser.parse(alloc, source);
    defer parsed.deinit();
    if (parsed.diagnostics.len != 0) {
        std.debug.print("{s}: parse diagnostics for {s}:\n", .{ id, expr });
        for (parsed.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
    }
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    // Interpreter surface.
    var interp = try eval.evalBarsWithOptions(alloc, parsed.script, &one_bar, registry, .{});
    defer interp.deinit();
    try testing.expectEqual(@as(usize, 1), interp.output.values.len);
    if (interp.output.diagnostics.len != 0) {
        std.debug.print("{s}: interpreter diagnostics for {s}:\n", .{ id, expr });
        for (interp.output.diagnostics) |diag| std.debug.print("  {s}\n", .{diag.message});
    }
    try testing.expectEqual(@as(usize, 0), interp.output.diagnostics.len);
    expectGolden(expected, interp.output.values[0]) catch |err| {
        std.debug.print("{s}: interpreter mismatch for {s} (got {s})\n", .{ id, expr, interp.output.values[0].typeName() });
        return err;
    };

    // IR surface: the same registry through the shared CallDyn dispatch seam.
    var ir_run = try ir.run(alloc, parsed.script, &one_bar, registry, .{});
    defer ir_run.deinit();
    try testing.expectEqual(@as(usize, 1), ir_run.eval.output.values.len);
    try testing.expectEqual(@as(usize, 0), ir_run.eval.output.diagnostics.len);
    expectGolden(expected, ir_run.eval.output.values[0]) catch |err| {
        std.debug.print("{s}: IR mismatch for {s} (got {s})\n", .{ id, expr, ir_run.eval.output.values[0].typeName() });
        return err;
    };
    try testing.expect(Value.eql(interp.output.values[0], ir_run.eval.output.values[0]));
}

test "E1b builtin golden: supported rows match PYNE on both surfaces" {
    const alloc = testing.allocator;
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(alloc);
    try pyne.builtins.registerAll(&registry, alloc);

    var counts = Counts{};
    var failures: usize = 0;
    var lines = std.mem.splitScalar(u8, tsv, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        counts.total += 1;

        var fields = std.mem.splitScalar(u8, line, '\t');
        const id = fields.next() orelse return error.BadRow;
        const expr = fields.next() orelse return error.BadRow;
        const expected_raw = fields.next() orelse return error.BadRow;
        if (fields.next() != null) {
            std.debug.print("line {d}: too many TSV fields\n", .{line_no});
            return error.BadRow;
        }

        if (std.mem.eql(u8, expected_raw, "unsupported_by_pyne")) {
            counts.unsupported += 1;
            continue;
        }

        const source = try std.fmt.allocPrint(alloc, "{s}\n", .{expr});
        defer alloc.free(source);
        var parsed = try pyne.parser.parse(alloc, source);
        defer parsed.deinit();
        if (parsed.diagnostics.len != 0) {
            std.debug.print("{s}: parse diagnostics for out-of-scope probe {s}\n", .{ id, expr });
            return error.ParseFailed;
        }
        const root = parsed.script.body[0];
        const expr_node: *const ast.Expr = switch (root) {
            .Expr => |e| e.value,
            else => return error.BadRow,
        };
        const name = (try rootCallee(alloc, expr_node)) orelse {
            std.debug.print("{s}: no dotted callee for {s}\n", .{ id, expr });
            return error.BadRow;
        };
        defer alloc.free(name);

        if (!isSupportedName(name)) {
            counts.out_of_scope += 1;
            continue;
        }

        const expected = try parseExpected(alloc, expected_raw);
        defer {
            switch (expected) {
                .string => |s| alloc.free(s),
                else => {},
            }
        }
        checkSupportedRow(alloc, &registry, id, expr, expected) catch |err| {
            failures += 1;
            std.debug.print("FAIL {s}: {s} [{s}]\n", .{ id, @errorName(err), expr });
            continue;
        };
        counts.checked += 1;
    }

    std.debug.print(
        "builtins golden: {d} checked, {d} out-of-scope, {d} unsupported-by-pyne skipped (of {d} rows)\n",
        .{ counts.checked, counts.out_of_scope, counts.unsupported, counts.total },
    );

    if (failures != 0) {
        std.debug.print("builtins golden: {d} mismatch(es)\n", .{failures});
        return error.GoldenMismatches;
    }

    // Pinned coverage: a golden-table edit must update this test deliberately.
    try testing.expectEqual(@as(usize, 244), counts.total);
    try testing.expectEqual(@as(usize, 240), counts.checked);
    try testing.expectEqual(@as(usize, 0), counts.out_of_scope);
    try testing.expectEqual(@as(usize, 4), counts.unsupported);
}

test "E1b builtin golden: unsupported_by_pyne rows are the exact PYNE set" {
    const want = [_][]const u8{
        "avg_empty",
        "sum_variadic",
        "sum_variadic_mixed",
        "pow_neg_half",
    };
    var seen: usize = 0;
    var lines = std.mem.splitScalar(u8, tsv, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const id = fields.next() orelse return error.BadRow;
        _ = fields.next() orelse return error.BadRow;
        const expected_raw = fields.next() orelse return error.BadRow;
        if (!std.mem.eql(u8, expected_raw, "unsupported_by_pyne")) continue;
        var found = false;
        for (want) |w| {
            if (std.mem.eql(u8, id, w)) found = true;
        }
        if (!found) {
            std.debug.print("unexpected unsupported_by_pyne row: {s}\n", .{id});
            return error.UnexpectedUnsupportedRow;
        }
        seen += 1;
    }
    try testing.expectEqual(want.len, seen);
}

test "E1b builtin golden: registry inventory is exactly the landed-wave scope" {
    // The registry is the production inventory; the manifest flips exactly
    // these rows. E1a 28 + E1b 64 + E2 16 + E3a 3 + E3b 8 + E4a 27 +
    // E4b 20 + E4c 33 + E5a 47 + E5b 37 + E5c 9 + E6a 44 + E6b 18 +
    // E6c 40 + E6d 34 + E7a 56 + E7b 77 + E8a 17 + E8b 17 + E9a 40 +
    // E9b 45 + E9c1 190 + E9c2 first batch 10 + E9c2 second batch 8 +
    // E9c2 third batch 8 + E9c2 tail 49 + Phase 5a 1 = 942.
    // E6a = 44 array core names; E6b = 7 array object constructors +
    // 11 map.* kernels; E7a = 5 chart.point.* + 23 line.* + 28 label.*;
    // E7b = 31 box.* + 14 polyline.* + 6 linefill.* + 26 table.*;
    // E8a = 9 ticker.* + alert + 3 alert.freq_* + log + 3 log.*;
    // E8b = 9 footprint.* + 8 volume_row.*;
    // E9c1 = 190 bare aliases (see src/aliases.zig); E9c2 first batch =
    // 7 declarations.zig names (bool, float, int, label, line, table, time)
    // + legacy.zig names (box, fixnan, tickerid). E9c2 second batch =
    // 8 declarations.zig names (alertcondition, barcolor, bgcolor, fill,
    // hline, plot, plotchar, plotshape). E9c2 third batch =
    // 8 declarations.zig names (indicator, library, plotarrow, plotbar,
    // plotcandle, strategy, study, timestamp). E9c2 tail = 4 array core
    // (covariance, join, shift, unshift) + 16 typed/camelCase constructors
    // + 11 plot.style_* constants + 15 timeframe.* + 2 syminfo.* +
    // strategy.opentrades.capital_held. Phase 5a = input.enum (the evaluator
    // now binds `enum` declarations).
    try testing.expectEqual(@as(usize, 942), pyne.builtins.registered_names.len);
    for (pyne.builtins.registered_names) |name| {
        try testing.expect(isSupportedName(name));
        const in_scope = std.mem.startsWith(u8, name, "math.") or
            std.mem.startsWith(u8, name, "str.") or
            std.mem.startsWith(u8, name, "color") or
            std.mem.startsWith(u8, name, "input") or
            std.mem.startsWith(u8, name, "plot.linestyle_") or
            std.mem.startsWith(u8, name, "plot.style_") or
            std.mem.startsWith(u8, name, "timeframe.") or
            std.mem.startsWith(u8, name, "syminfo.") or
            std.mem.startsWith(u8, name, "request.") or
            std.mem.startsWith(u8, name, "ta.") or
            std.mem.startsWith(u8, name, "strategy.") or
            std.mem.startsWith(u8, name, "array.") or
            std.mem.startsWith(u8, name, "map.") or
            std.mem.startsWith(u8, name, "matrix.") or
            std.mem.startsWith(u8, name, "chart.point.") or
            std.mem.startsWith(u8, name, "line.") or
            std.mem.startsWith(u8, name, "label.") or
            std.mem.startsWith(u8, name, "box.") or
            std.mem.startsWith(u8, name, "polyline.") or
            std.mem.startsWith(u8, name, "linefill.") or
            std.mem.startsWith(u8, name, "table.") or
            std.mem.startsWith(u8, name, "ticker.") or
            std.mem.startsWith(u8, name, "footprint.") or
            std.mem.startsWith(u8, name, "volume_row.") or
            std.mem.startsWith(u8, name, "log.") or
            isE9c2BareName(name) or
            std.mem.eql(u8, name, "log") or
            std.mem.eql(u8, name, "alert") or
            std.mem.startsWith(u8, name, "alert.freq_") or
            std.mem.eql(u8, name, "runtime.error") or
            std.mem.eql(u8, name, "iff") or
            std.mem.eql(u8, name, "string") or
            std.mem.eql(u8, name, "na") or
            std.mem.eql(u8, name, "nz") or
            std.mem.eql(u8, name, "array.from") or
            isTimeName(name) or
            isAliasName(name);
        try testing.expect(in_scope);
    }
    // Names outside the landed waves must stay out of the registry.
    // ("abs", "max", "sqrt" landed with E9c1 as aliases of math.*; "time"
    // landed in the E9c2 first batch; the remaining declarations.zig names
    // landed in the E9c2 third batch; `input.enum` landed in Phase 5a.)
    for ([_][]const u8{
        "math.pi",
    }) |name| {
        for (pyne.builtins.registered_names) |registered| {
            try testing.expect(!std.mem.eql(u8, name, registered));
        }
    }
}

fn isAliasName(name: []const u8) bool {
    for (pyne.aliases.table) |row| {
        if (std.mem.eql(u8, name, row.bare)) return true;
    }
    return false;
}

fn isE9c2BareName(name: []const u8) bool {
    const names = [_][]const u8{
        "bool", "float", "int", "label", "line", "table", "time", // declarations.zig first batch
        "alertcondition", "barcolor", "bgcolor",   "fill", "hline", // declarations.zig second batch
        "plot",           "plotchar", "plotshape",
        "indicator",  "library",  "plotarrow", "plotbar", // declarations.zig third batch
        "plotcandle", "strategy", "study",     "timestamp",
        "box", "fixnan", "tickerid", // legacy.zig
    };
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn isTimeName(name: []const u8) bool {
    const names = [_][]const u8{
        "timenow",        "time_close",    "time_tradingday", "year",
        "month",          "weekofyear",    "dayofyear",       "dayofmonth",
        "dayofweek",      "hour",          "minute",          "second",
        "last_bar_index", "last_bar_time", "offset",          "max_bars_back",
    };
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}
