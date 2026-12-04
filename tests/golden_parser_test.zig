// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Slice 2a — parser contract tests: the 30 parser fixtures vs their goldens.
//!
//! Parses every fixture in `tests/fixtures/parser/` and compares the
//! `ast_dump` output byte-for-byte against `tests/golden/ast/<name>.txt`
//! (the PYNE `ast.dump` goldens copied from pyne-rust; `scripts/ast_dump.py
//! --check` is the source of truth that they match pynescript).
//!
//! Slice 2b: the parser is in place. All 30 fixtures match their goldens;
//! the expected-fail registry below is kept (empty) so a regression fails
//! loudly instead of silently.
//!
//! Two-tier gate (same shape as the slice-1a lexer harness):
//!
//!   - A fixture NOT in `EXPECTED_FAIL` must match its golden byte-for-byte.
//!     Any mismatch fails this test.
//!   - A fixture IN `EXPECTED_FAIL` must NOT match its golden today. If it
//!     starts matching (slice 2b lands the parser), the entry is stale and
//!     this test fails, forcing the registry to shrink honestly.
//!
//! A registry entry that names no fixture also fails the test.

const std = @import("std");
const pyne = @import("pyne");

const Fixture = struct {
    /// File stem: fixture is `<name>.pine`, golden is `<name>.txt`.
    name: []const u8,
    pine: []const u8,
    golden: []const u8,
};

/// Slice 2b: the parser is in place and all 30 fixtures match their
/// goldens. The registry stays (empty) so future regressions fail loudly.
/// Keep this exact — an entry that stops matching reality (fixture passes,
/// or entry renamed) fails the test on purpose.
const EXPECTED_FAIL = [_][]const u8{};

/// Must list every `*.pine` in tests/fixtures/parser/, exactly once.
/// The directory-sync test below enforces this.
const fixtures = [_]Fixture{
    .{ .name = "annotations", .pine = @embedFile("fixtures/parser/annotations.pine"), .golden = @embedFile("golden/ast/annotations.txt") },
    .{ .name = "atr", .pine = @embedFile("fixtures/parser/atr.pine"), .golden = @embedFile("golden/ast/atr.txt") },
    .{ .name = "ema", .pine = @embedFile("fixtures/parser/ema.pine"), .golden = @embedFile("golden/ast/ema.txt") },
    .{ .name = "enums", .pine = @embedFile("fixtures/parser/enums.pine"), .golden = @embedFile("golden/ast/enums.txt") },
    .{ .name = "export_assign", .pine = @embedFile("fixtures/parser/export_assign.pine"), .golden = @embedFile("golden/ast/export_assign.txt") },
    .{ .name = "export_decls", .pine = @embedFile("fixtures/parser/export_decls.pine"), .golden = @embedFile("golden/ast/export_decls.txt") },
    .{ .name = "function_annotations", .pine = @embedFile("fixtures/parser/function_annotations.pine"), .golden = @embedFile("golden/ast/function_annotations.txt") },
    .{ .name = "functions", .pine = @embedFile("fixtures/parser/functions.pine"), .golden = @embedFile("golden/ast/functions.txt") },
    .{ .name = "functions_block", .pine = @embedFile("fixtures/parser/functions_block.pine"), .golden = @embedFile("golden/ast/functions_block.txt") },
    .{ .name = "functions_defaults", .pine = @embedFile("fixtures/parser/functions_defaults.pine"), .golden = @embedFile("golden/ast/functions_defaults.txt") },
    .{ .name = "functions_nested", .pine = @embedFile("fixtures/parser/functions_nested.pine"), .golden = @embedFile("golden/ast/functions_nested.txt") },
    .{ .name = "harness_control", .pine = @embedFile("fixtures/parser/harness_control.pine"), .golden = @embedFile("golden/ast/harness_control.txt") },
    .{ .name = "harness_loops", .pine = @embedFile("fixtures/parser/harness_loops.pine"), .golden = @embedFile("golden/ast/harness_loops.txt") },
    .{ .name = "import_alias", .pine = @embedFile("fixtures/parser/import_alias.pine"), .golden = @embedFile("golden/ast/import_alias.txt") },
    .{ .name = "import_versions", .pine = @embedFile("fixtures/parser/import_versions.pine"), .golden = @embedFile("golden/ast/import_versions.txt") },
    .{ .name = "imports", .pine = @embedFile("fixtures/parser/imports.pine"), .golden = @embedFile("golden/ast/imports.txt") },
    .{ .name = "keltner", .pine = @embedFile("fixtures/parser/keltner.pine"), .golden = @embedFile("golden/ast/keltner.txt") },
    .{ .name = "method_return_types", .pine = @embedFile("fixtures/parser/method_return_types.pine"), .golden = @embedFile("golden/ast/method_return_types.txt") },
    .{ .name = "methods", .pine = @embedFile("fixtures/parser/methods.pine"), .golden = @embedFile("golden/ast/methods.txt") },
    .{ .name = "nested_types", .pine = @embedFile("fixtures/parser/nested_types.pine"), .golden = @embedFile("golden/ast/nested_types.txt") },
    .{ .name = "plot_close", .pine = @embedFile("fixtures/parser/plot_close.pine"), .golden = @embedFile("golden/ast/plot_close.txt") },
    .{ .name = "rsi", .pine = @embedFile("fixtures/parser/rsi.pine"), .golden = @embedFile("golden/ast/rsi.txt") },
    .{ .name = "sma", .pine = @embedFile("fixtures/parser/sma.pine"), .golden = @embedFile("golden/ast/sma.txt") },
    .{ .name = "strategy_09_var_count", .pine = @embedFile("fixtures/parser/strategy_09_var_count.pine"), .golden = @embedFile("golden/ast/strategy_09_var_count.txt") },
    .{ .name = "strategy_entry", .pine = @embedFile("fixtures/parser/strategy_entry.pine"), .golden = @embedFile("golden/ast/strategy_entry.txt") },
    .{ .name = "supertrend", .pine = @embedFile("fixtures/parser/supertrend.pine"), .golden = @embedFile("golden/ast/supertrend.txt") },
    .{ .name = "type_annotations", .pine = @embedFile("fixtures/parser/type_annotations.pine"), .golden = @embedFile("golden/ast/type_annotations.txt") },
    .{ .name = "type_specs", .pine = @embedFile("fixtures/parser/type_specs.pine"), .golden = @embedFile("golden/ast/type_specs.txt") },
    .{ .name = "typed_decls", .pine = @embedFile("fixtures/parser/typed_decls.pine"), .golden = @embedFile("golden/ast/typed_decls.txt") },
    .{ .name = "types", .pine = @embedFile("fixtures/parser/types.pine"), .golden = @embedFile("golden/ast/types.txt") },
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

/// Format a one-line diff summary, truncating both sides so a 17 KB single-line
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

test "fixture table is in sync with tests/fixtures/parser/ on disk" {
    const io = std.testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/parser", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot open tests/fixtures/parser (run from the repo root): {s}\n", .{@errorName(err)});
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
            std.debug.print("fixture on disk missing from the test table: {s}\n", .{entry.name});
            return error.FixtureTableOutOfSync;
        }
    }
    if (on_disk != fixtures.len) {
        std.debug.print("fixture count mismatch: {d} .pine files on disk, {d} in test table\n", .{ on_disk, fixtures.len });
        return error.FixtureTableOutOfSync;
    }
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

test "parser output matches goldens byte-for-byte (or is a registered expected-fail)" {
    const gpa = std.testing.allocator;

    var unexpected_pass: usize = 0;
    var unexpected_fail: usize = 0;
    var passed: usize = 0;
    var expected_fail: usize = 0;

    for (fixtures) |fx| {
        const expect_fail = isExpectedFail(fx.name);

        var result = pyne.parser.parse(gpa, fx.pine) catch |err| {
            std.debug.print("FAIL          {s} (parser failed: {s})\n", .{ fx.name, @errorName(err) });
            if (expect_fail) expected_fail += 1 else unexpected_fail += 1;
            continue;
        };
        defer result.deinit();

        const dumped = pyne.ast_dump.dump(gpa, result.script) catch |err| {
            std.debug.print("FAIL          {s} (dump failed: {s})\n", .{ fx.name, @errorName(err) });
            if (expect_fail) expected_fail += 1 else unexpected_fail += 1;
            continue;
        };
        defer gpa.free(dumped);

        const report = try firstMismatch(gpa, dumped, fx.golden);
        defer if (report) |r| gpa.free(r);

        if (report == null) {
            if (expect_fail) {
                unexpected_pass += 1;
                std.debug.print("XPASS         {s} (matches its golden but EXPECTED_FAIL lists it — stale registry entry)\n", .{fx.name});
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
        "parser goldens: {d} pass, {d} expected-fail, {d} unexpected-pass, {d} unexpected-fail (of {d} fixtures)\n",
        .{ passed, expected_fail, unexpected_pass, unexpected_fail, fixtures.len },
    );

    if (unexpected_pass != 0 or unexpected_fail != 0) {
        std.debug.print(
            "registry dishonest: shrink EXPECTED_FAIL for fixtures that now pass, and treat failing fixtures as regressions (slice 2b empties the registry)\n",
            .{},
        );
        return error.ExpectedFailRegistryViolated;
    }
}
