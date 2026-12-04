// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Slice 3 — unparser contract tests: all 36 fixtures (30 parser fixtures +
//! 6 `tests/fixtures/unparse/expr/` fixtures) vs PYNE's own `unparse()`.
//!
//! Each fixture must satisfy two checks:
//!
//!   1. `unparse(parse(src))` is byte-identical to
//!      `tests/golden/unparse/<name>.txt`, the output generated from
//!      `pynescript.ast.helper.unparse` by `scripts/unparse_golden.py`.
//!   2. The round trip is a fixed point:
//!      `dump(parse(unparse(parse(src)))) == dump(parse(src))`.
//!
//! Two-tier gate (same shape as the slice-1a lexer and slice-2a parser
//! harnesses):
//!
//!   - A fixture NOT in `EXPECTED_FAIL` must pass both checks. Any failure
//!     fails this test.
//!   - A fixture IN `EXPECTED_FAIL` must fail at least one check today. If it
//!     starts passing, the entry is stale and this test fails, forcing the
//!     registry to shrink honestly.
//!
//! A registry entry that names no fixture also fails the test.
//!
//! Slice 3 end state: all 36 fixtures pass; the registry stays (empty) so a
//! regression fails loudly instead of silently.

const std = @import("std");
const pyne = @import("pyne");

const Fixture = struct {
    /// File stem: fixture is `<name>.pine`, golden is `<name>.txt`.
    name: []const u8,
    pine: []const u8,
    golden: []const u8,
};

/// Slice 3: the unparser is in place and all 36 fixtures match PYNE's
/// `unparse()` output. Keep this exact — an entry that stops matching reality
/// (fixture passes, or entry renamed) fails the test on purpose.
const EXPECTED_FAIL = [_][]const u8{};

/// Must list every `*.pine` in `tests/fixtures/parser/` and
/// `tests/fixtures/unparse/expr/`, exactly once. The directory-sync test below
/// enforces this.
const fixtures = [_]Fixture{
    .{ .name = "annotations", .pine = @embedFile("fixtures/parser/annotations.pine"), .golden = @embedFile("golden/unparse/annotations.txt") },
    .{ .name = "atr", .pine = @embedFile("fixtures/parser/atr.pine"), .golden = @embedFile("golden/unparse/atr.txt") },
    .{ .name = "ema", .pine = @embedFile("fixtures/parser/ema.pine"), .golden = @embedFile("golden/unparse/ema.txt") },
    .{ .name = "enums", .pine = @embedFile("fixtures/parser/enums.pine"), .golden = @embedFile("golden/unparse/enums.txt") },
    .{ .name = "export_assign", .pine = @embedFile("fixtures/parser/export_assign.pine"), .golden = @embedFile("golden/unparse/export_assign.txt") },
    .{ .name = "export_decls", .pine = @embedFile("fixtures/parser/export_decls.pine"), .golden = @embedFile("golden/unparse/export_decls.txt") },
    .{ .name = "function_annotations", .pine = @embedFile("fixtures/parser/function_annotations.pine"), .golden = @embedFile("golden/unparse/function_annotations.txt") },
    .{ .name = "functions", .pine = @embedFile("fixtures/parser/functions.pine"), .golden = @embedFile("golden/unparse/functions.txt") },
    .{ .name = "functions_block", .pine = @embedFile("fixtures/parser/functions_block.pine"), .golden = @embedFile("golden/unparse/functions_block.txt") },
    .{ .name = "functions_defaults", .pine = @embedFile("fixtures/parser/functions_defaults.pine"), .golden = @embedFile("golden/unparse/functions_defaults.txt") },
    .{ .name = "functions_nested", .pine = @embedFile("fixtures/parser/functions_nested.pine"), .golden = @embedFile("golden/unparse/functions_nested.txt") },
    .{ .name = "harness_control", .pine = @embedFile("fixtures/parser/harness_control.pine"), .golden = @embedFile("golden/unparse/harness_control.txt") },
    .{ .name = "harness_loops", .pine = @embedFile("fixtures/parser/harness_loops.pine"), .golden = @embedFile("golden/unparse/harness_loops.txt") },
    .{ .name = "import_alias", .pine = @embedFile("fixtures/parser/import_alias.pine"), .golden = @embedFile("golden/unparse/import_alias.txt") },
    .{ .name = "import_versions", .pine = @embedFile("fixtures/parser/import_versions.pine"), .golden = @embedFile("golden/unparse/import_versions.txt") },
    .{ .name = "imports", .pine = @embedFile("fixtures/parser/imports.pine"), .golden = @embedFile("golden/unparse/imports.txt") },
    .{ .name = "keltner", .pine = @embedFile("fixtures/parser/keltner.pine"), .golden = @embedFile("golden/unparse/keltner.txt") },
    .{ .name = "method_return_types", .pine = @embedFile("fixtures/parser/method_return_types.pine"), .golden = @embedFile("golden/unparse/method_return_types.txt") },
    .{ .name = "methods", .pine = @embedFile("fixtures/parser/methods.pine"), .golden = @embedFile("golden/unparse/methods.txt") },
    .{ .name = "nested_types", .pine = @embedFile("fixtures/parser/nested_types.pine"), .golden = @embedFile("golden/unparse/nested_types.txt") },
    .{ .name = "plot_close", .pine = @embedFile("fixtures/parser/plot_close.pine"), .golden = @embedFile("golden/unparse/plot_close.txt") },
    .{ .name = "rsi", .pine = @embedFile("fixtures/parser/rsi.pine"), .golden = @embedFile("golden/unparse/rsi.txt") },
    .{ .name = "sma", .pine = @embedFile("fixtures/parser/sma.pine"), .golden = @embedFile("golden/unparse/sma.txt") },
    .{ .name = "strategy_09_var_count", .pine = @embedFile("fixtures/parser/strategy_09_var_count.pine"), .golden = @embedFile("golden/unparse/strategy_09_var_count.txt") },
    .{ .name = "strategy_entry", .pine = @embedFile("fixtures/parser/strategy_entry.pine"), .golden = @embedFile("golden/unparse/strategy_entry.txt") },
    .{ .name = "supertrend", .pine = @embedFile("fixtures/parser/supertrend.pine"), .golden = @embedFile("golden/unparse/supertrend.txt") },
    .{ .name = "type_annotations", .pine = @embedFile("fixtures/parser/type_annotations.pine"), .golden = @embedFile("golden/unparse/type_annotations.txt") },
    .{ .name = "type_specs", .pine = @embedFile("fixtures/parser/type_specs.pine"), .golden = @embedFile("golden/unparse/type_specs.txt") },
    .{ .name = "typed_decls", .pine = @embedFile("fixtures/parser/typed_decls.pine"), .golden = @embedFile("golden/unparse/typed_decls.txt") },
    .{ .name = "types", .pine = @embedFile("fixtures/parser/types.pine"), .golden = @embedFile("golden/unparse/types.txt") },
    .{ .name = "calls_named", .pine = @embedFile("fixtures/unparse/expr/calls_named.pine"), .golden = @embedFile("golden/unparse/calls_named.txt") },
    .{ .name = "parentheses", .pine = @embedFile("fixtures/unparse/expr/parentheses.pine"), .golden = @embedFile("golden/unparse/parentheses.txt") },
    .{ .name = "precedence", .pine = @embedFile("fixtures/unparse/expr/precedence.pine"), .golden = @embedFile("golden/unparse/precedence.txt") },
    .{ .name = "subscripts", .pine = @embedFile("fixtures/unparse/expr/subscripts.pine"), .golden = @embedFile("golden/unparse/subscripts.txt") },
    .{ .name = "templates", .pine = @embedFile("fixtures/unparse/expr/templates.pine"), .golden = @embedFile("golden/unparse/templates.txt") },
    .{ .name = "ternary", .pine = @embedFile("fixtures/unparse/expr/ternary.pine"), .golden = @embedFile("golden/unparse/ternary.txt") },
};

fn isExpectedFail(name: []const u8) bool {
    for (EXPECTED_FAIL) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

fn firstMismatch(gpa: std.mem.Allocator, actual: []const u8, expected_golden: []const u8) !?[]u8 {
    if (std.mem.eql(u8, actual, expected_golden)) return null;

    var actual_lines = std.mem.splitScalar(u8, actual, '\n');
    var expected_lines = std.mem.splitScalar(u8, expected_golden, '\n');
    var line_no: usize = 1;
    while (true) {
        const a = actual_lines.next();
        const e = expected_lines.next();
        if (a == null and e == null) {
            return try formatDiffLine(gpa, line_no, "", "");
        }
        const a_line = a orelse "<missing line>";
        const e_line = e orelse "<missing line>";
        if (!std.mem.eql(u8, a_line, e_line)) {
            return try formatDiffLine(gpa, line_no, e_line, a_line);
        }
        line_no += 1;
    }
}

/// Format a one-line diff summary, truncating both sides so a large single-line
/// golden does not flood the log.
fn formatDiffLine(gpa: std.mem.Allocator, line_no: usize, expected_line: []const u8, actual_line: []const u8) ![]u8 {
    const max_len = 160;
    const e = truncate(expected_line, max_len);
    const a = truncate(actual_line, max_len);
    return std.fmt.allocPrint(
        gpa,
        "first difference at output line {d}\n  expected: {s}{s}\n  actual:   {s}{s}",
        .{ line_no, e.bytes, e.suffix, a.bytes, a.suffix },
    );
}

const Trunc = struct { bytes: []const u8, suffix: []const u8 };

fn truncate(s: []const u8, max_len: usize) Trunc {
    if (s.len <= max_len) return .{ .bytes = s, .suffix = "" };
    return .{ .bytes = s[0..max_len], .suffix = " … <truncated>" };
}

fn countDir(io: std.Io, path: []const u8, expected_count: usize) !void {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        std.debug.print("cannot open {s} (run from the repo root): {s}\n", .{ path, @errorName(err) });
        return err;
    };
    defer dir.close(io);

    var iter = dir.iterate();
    var on_disk: usize = 0;
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".pine")) continue;
        on_disk += 1;
        const stem = entry.name[0 .. entry.name.len - ".pine".len];
        var found = false;
        for (fixtures) |fx| {
            if (std.mem.eql(u8, fx.name, stem)) found = true;
        }
        if (!found) {
            std.debug.print("fixture on disk missing from the test table: {s}/{s}\n", .{ path, entry.name });
            return error.FixtureTableOutOfSync;
        }
    }
    if (on_disk != expected_count) {
        std.debug.print("fixture count mismatch in {s}: {d} .pine files on disk, {d} expected\n", .{ path, on_disk, expected_count });
        return error.FixtureTableOutOfSync;
    }
}

test "fixture table is in sync with tests/fixtures/{parser,unparse/expr} on disk" {
    try countDir(std.testing.io, "tests/fixtures/parser", 30);
    try countDir(std.testing.io, "tests/fixtures/unparse/expr", 6);
}

test "EXPECTED_FAIL registry names only known fixtures" {
    for (EXPECTED_FAIL) |name| {
        var found = false;
        for (fixtures) |fx| {
            if (std.mem.eql(u8, fx.name, name)) found = true;
        }
        if (!found) {
            std.debug.print("EXPECTED_FAIL names unknown fixture: {s}\n", .{name});
            return error.StaleExpectedFailEntry;
        }
    }
}

test "unparse matches PYNE goldens byte-for-byte and is a fixed point (or is a registered expected-fail)" {
    const gpa = std.testing.allocator;

    var unexpected_pass: usize = 0;
    var unexpected_fail: usize = 0;
    var passed: usize = 0;
    var expected_fail: usize = 0;

    for (fixtures) |fx| {
        const expect_fail = isExpectedFail(fx.name);

        var report: ?[]u8 = null;
        defer if (report) |r| gpa.free(r);

        run: {
            var parsed = pyne.parser.parse(gpa, fx.pine) catch |err| {
                report = try std.fmt.allocPrint(gpa, "parser failed: {s}", .{@errorName(err)});
                break :run;
            };
            defer parsed.deinit();

            const rendered = pyne.unparse.unparse(gpa, parsed.script) catch |err| {
                report = try std.fmt.allocPrint(gpa, "unparse failed: {s}", .{@errorName(err)});
                break :run;
            };
            defer gpa.free(rendered);

            if (try firstMismatch(gpa, rendered, fx.golden)) |mismatch| {
                report = mismatch;
                break :run;
            }

            var reparsed = pyne.parser.parse(gpa, rendered) catch |err| {
                report = try std.fmt.allocPrint(gpa, "reparse failed: {s}", .{@errorName(err)});
                break :run;
            };
            defer reparsed.deinit();

            const before = pyne.ast_dump.dump(gpa, parsed.script) catch |err| {
                report = try std.fmt.allocPrint(gpa, "dump failed: {s}", .{@errorName(err)});
                break :run;
            };
            defer gpa.free(before);

            const after = pyne.ast_dump.dump(gpa, reparsed.script) catch |err| {
                report = try std.fmt.allocPrint(gpa, "dump failed: {s}", .{@errorName(err)});
                break :run;
            };
            defer gpa.free(after);

            if (!std.mem.eql(u8, before, after)) {
                report = try firstMismatch(gpa, after, before);
            }
        }

        if (report == null) {
            if (expect_fail) {
                unexpected_pass += 1;
                std.debug.print("XPASS         {s} (passes both checks but EXPECTED_FAIL lists it — stale registry entry)\n", .{fx.name});
            } else {
                passed += 1;
                std.debug.print("PASS          {s}\n", .{fx.name});
            }
            continue;
        }

        if (expect_fail) {
            expected_fail += 1;
            std.debug.print("EXPECTED-FAIL {s}: {s}\n", .{ fx.name, report.? });
        } else {
            unexpected_fail += 1;
            std.debug.print("FAIL          {s}\n  {s}\n", .{ fx.name, report.? });
        }
    }

    std.debug.print(
        "unparse goldens: {d} pass, {d} expected-fail, {d} unexpected-pass, {d} unexpected-fail (of {d} fixtures)\n",
        .{ passed, expected_fail, unexpected_pass, unexpected_fail, fixtures.len },
    );

    if (unexpected_pass != 0 or unexpected_fail != 0) {
        std.debug.print(
            "registry dishonest: shrink EXPECTED_FAIL for fixtures that now pass, and treat failing fixtures as regressions (slice 3 ends with an empty registry)\n",
            .{},
        );
        return error.ExpectedFailRegistryViolated;
    }
}
