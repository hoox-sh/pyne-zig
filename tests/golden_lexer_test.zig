// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Slice 1a — lexer contract tests: the 14 lexer fixtures vs their goldens.
//!
//! Lexes every fixture in `tests/fixtures/lexer/` with `src/lexer.zig` and
//! compares the rendered token stream byte-for-byte against the matching
//! `tests/golden/lexer_tsv/<name>.tsv`. The TSV is the gating format (as in
//! pyne-rust); the JSON goldens under `tests/golden/lexer/` stay the
//! canonical PYNE artifact and are verified by `scripts/lexer_golden.py`,
//! not by this test (Zig is stdlib-only and has no reason to re-parse JSON
//! when the TSV is derived from the same token stream).
//!
//! TSV line format (mirrors scripts/lexer_golden.py `render_tsv`):
//!
//!     type <TAB> channel <TAB> line <TAB> column <TAB> escaped_text
//!
//! where `escaped_text` escapes `\` as `\\`, and TAB, LF, CR as `\t`,
//! `\n`, `\r`. The file ends with a trailing newline.
//!
//! Two-tier gate (the point of slice 1a):
//!
//!   - A fixture NOT in `EXPECTED_FAIL` must match its golden byte-for-byte.
//!     Any mismatch fails this test (regression or under-scoped 1b).
//!   - A fixture IN `EXPECTED_FAIL` must NOT match its golden today. If it
//!     starts matching, the entry is stale and this test fails, forcing the
//!     registry to shrink as slice 1b lands (when it is deleted entirely).
//!
//! A registry entry that names no fixture also fails the test. The registry
//! is the honest list of "known wrong"; anything else is a gate failure.
//!
//! The colors.pine byte-exact assertion also lives on in
//! `tests/golden_colors_test.zig` (untouched); it is repeated here through
//! the same code path as every other fixture.

const std = @import("std");
const pyne = @import("pyne");

const Fixture = struct {
    /// File stem: fixture is `<name>.pine`, goldens are `<name>.json|.tsv`.
    name: []const u8,
    pine: []const u8,
    golden_tsv: []const u8,
};

/// Fixtures allowed to mismatch their golden. Slice 1b (the real lexer)
/// emptied this list: every lexer fixture now matches its golden
/// byte-for-byte. Keep it empty — a new entry here is a regression, not a
/// convenience.
const EXPECTED_FAIL = [_][]const u8{};

/// Must list every `*.pine` in tests/fixtures/lexer/, exactly once.
/// The directory-sync test below enforces this.
const fixtures = [_]Fixture{
    .{ .name = "colors", .pine = @embedFile("fixtures/lexer/colors.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/colors.tsv") },
    .{ .name = "comments", .pine = @embedFile("fixtures/lexer/comments.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/comments.tsv") },
    .{ .name = "indent_for", .pine = @embedFile("fixtures/lexer/indent_for.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/indent_for.tsv") },
    .{ .name = "indent_if", .pine = @embedFile("fixtures/lexer/indent_if.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/indent_if.tsv") },
    .{ .name = "keywords", .pine = @embedFile("fixtures/lexer/keywords.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/keywords.tsv") },
    .{ .name = "line_continuation", .pine = @embedFile("fixtures/lexer/line_continuation.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/line_continuation.tsv") },
    .{ .name = "numbers", .pine = @embedFile("fixtures/lexer/numbers.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/numbers.tsv") },
    .{ .name = "operators", .pine = @embedFile("fixtures/lexer/operators.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/operators.tsv") },
    .{ .name = "real_sma", .pine = @embedFile("fixtures/lexer/real_sma.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/real_sma.tsv") },
    .{ .name = "strings", .pine = @embedFile("fixtures/lexer/strings.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/strings.tsv") },
    .{ .name = "triple_strings", .pine = @embedFile("fixtures/lexer/triple_strings.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/triple_strings.tsv") },
    .{ .name = "unicode_names", .pine = @embedFile("fixtures/lexer/unicode_names.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/unicode_names.tsv") },
    .{ .name = "unicode_noise", .pine = @embedFile("fixtures/lexer/unicode_noise.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/unicode_noise.tsv") },
    .{ .name = "version_indicator", .pine = @embedFile("fixtures/lexer/version_indicator.pine"), .golden_tsv = @embedFile("golden/lexer_tsv/version_indicator.tsv") },
};

fn writeEscaped(out: *std.ArrayList(u8), gpa: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            else => try out.append(gpa, c),
        }
    }
}

fn renderTsv(gpa: std.mem.Allocator, tokens: []const pyne.lexer.Token) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (tokens) |tok| {
        var line: std.ArrayList(u8) = .empty;
        const kind = tok.kind.name();
        var prefix_buf: [64]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&prefix_buf, "{s}\t{d}\t{d}\t{d}\t", .{
            kind,
            @backingInt(tok.channel),
            tok.line,
            tok.column,
        });
        try line.appendSlice(gpa, prefix);
        try writeEscaped(&line, gpa, tok.text);
        try out.appendSlice(gpa, line.items);
        try out.append(gpa, '\n');
        line.deinit(gpa);
    }
    return out.toOwnedSlice(gpa);
}

fn isExpectedFail(name: []const u8) bool {
    for (EXPECTED_FAIL) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

/// Compare rendered TSV to the golden. Returns null on byte-equality,
/// otherwise a human-readable first-difference report (allocated with gpa).
fn firstMismatch(gpa: std.mem.Allocator, actual: []const u8, expected_tsv: []const u8) !?[]u8 {
    if (std.mem.eql(u8, actual, expected_tsv)) return null;

    var actual_lines = std.mem.splitScalar(u8, actual, '\n');
    var expected_lines = std.mem.splitScalar(u8, expected_tsv, '\n');
    var line_no: usize = 1;
    while (true) {
        const a = actual_lines.next();
        const e = expected_lines.next();
        if (a == null and e == null) {
            return try std.fmt.allocPrint(
                gpa,
                "common lines identical, trailing bytes differ (expected {d} bytes, actual {d})",
                .{ expected_tsv.len, actual.len },
            );
        }
        const a_line = a orelse "<missing line>";
        const e_line = e orelse "<missing line>";
        if (!std.mem.eql(u8, a_line, e_line)) {
            return try std.fmt.allocPrint(
                gpa,
                "first difference at output line {d}\n  expected: {s}\n  actual:   {s}",
                .{ line_no, e_line, a_line },
            );
        }
        line_no += 1;
    }
}

test "fixture table is in sync with tests/fixtures/lexer/ on disk" {
    const io = std.testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "tests/fixtures/lexer", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot open tests/fixtures/lexer (run from the repo root): {s}\n", .{@errorName(err)});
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

test "lexer matches goldens byte-for-byte (or is a registered expected-fail)" {
    const gpa = std.testing.allocator;

    var unexpected_pass: usize = 0;
    var unexpected_fail: usize = 0;
    var passed: usize = 0;
    var expected_fail: usize = 0;

    for (fixtures) |fx| {
        const expect_fail = isExpectedFail(fx.name);

        var result = pyne.lexer.tokenize(gpa, fx.pine) catch |err| {
            std.debug.print("ERROR         {s} (lexer failed: {s})\n", .{ fx.name, @errorName(err) });
            if (expect_fail) expected_fail += 1 else unexpected_fail += 1;
            continue;
        };
        defer result.deinit();

        const rendered = renderTsv(gpa, result.tokens) catch |err| {
            std.debug.print("ERROR         {s} (render failed: {s})\n", .{ fx.name, @errorName(err) });
            if (expect_fail) expected_fail += 1 else unexpected_fail += 1;
            continue;
        };
        defer gpa.free(rendered);

        const report = try firstMismatch(gpa, rendered, fx.golden_tsv);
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
            std.debug.print("expected-fail {s}: {d} diagnostic(s); first diff: {s}\n", .{ fx.name, result.diagnostics.len, firstLine(report.?) });
        } else {
            unexpected_fail += 1;
            std.debug.print("FAIL          {s}\n  {s}\n", .{ fx.name, report.? });
            for (result.diagnostics) |d| {
                std.debug.print("  diagnostic: line {d}:{d} [{s}] {s}\n", .{ d.line, d.column, @tagName(d.kind), d.message });
            }
        }
    }

    std.debug.print(
        "lexer goldens: {d} pass, {d} expected-fail, {d} unexpected-pass, {d} unexpected-fail (of {d} fixtures)\n",
        .{ passed, expected_fail, unexpected_pass, unexpected_fail, fixtures.len },
    );

    if (unexpected_pass != 0 or unexpected_fail != 0) {
        std.debug.print(
            "registry dishonest: shrink EXPECTED_FAIL for fixtures that now pass, and treat failing fixtures as regressions (slice 1b shrinks the registry to empty)\n",
            .{},
        );
        return error.ExpectedFailRegistryViolated;
    }
}

fn firstLine(s: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    return s[0..end];
}

test "adversarial fixtures lex without panicking and terminate in EOF" {
    const adversarial = [_][]const u8{
        "bad_dedent",
        "deep_nesting",
        "form_feed",
        "hash_edge",
        "lone_backslashes",
        "lone_cr",
        "misaligned_block_header",
        "nul_byte",
        "truncated_after_block_header",
        "unterminated_block_comment",
        "unterminated_string",
    };
    const gpa = std.testing.allocator;
    inline for (adversarial) |name| {
        const path = comptime std.fmt.comptimePrint("fixtures/adversarial/{s}.pine", .{name});
        const src = @embedFile(path);
        var result = try pyne.lexer.tokenize(gpa, src);
        defer result.deinit();
        try std.testing.expect(result.tokens.len > 0);
        const last = result.tokens[result.tokens.len - 1];
        try std.testing.expectEqual(pyne.lexer.TokenKind.EOF, last.kind);
    }
}
