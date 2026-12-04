// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Golden (byte-equality) test for the slice-0 POC lexer.
//!
//! Lexes `tests/fixtures/lexer/colors.pine` and asserts the token stream,
//! rendered in the `tests/golden/lexer_tsv/colors.tsv` format, is
//! byte-identical to the checked-in golden (which is itself byte-identical
//! to the pyne-rust fixture and to PYNE's own output).
//!
//! TSV line format (mirrors scripts/lexer_golden.py `render_tsv`):
//!
//!     type <TAB> channel <TAB> line <TAB> column <TAB> escaped_text
//!
//! where `escaped_text` escapes `\` as `\\`, and TAB, LF, CR as `\t`,
//! `\n`, `\r`. The file ends with a trailing newline.
//!
//! Slice 0 scope: this test exercises ONLY what the POC lexer supports. It
//! fails loudly — naming the first mismatching token and any lexer
//! diagnostics — rather than passing vacuously. Slice 1b owns full lexer
//! parity; if this test fails, the POC is wrong, the golden is not.

const std = @import("std");
const pyne = @import("pyne");

const fixture = @embedFile("fixtures/lexer/colors.pine");
const expected_tsv = @embedFile("golden/lexer_tsv/colors.tsv");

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

test "colors.pine lexes byte-identical to tests/golden/lexer_tsv/colors.tsv" {
    const gpa = std.testing.allocator;

    var result = try pyne.lexer.tokenize(gpa, fixture);
    defer result.deinit();

    // Diagnostics first: a POC that hit an unsupported construct must fail
    // here with a readable message, not via a confusing byte diff.
    if (result.diagnostics.len != 0) {
        std.debug.print("lexer produced {d} diagnostic(s) (POC supports only a subset):\n", .{result.diagnostics.len});
        for (result.diagnostics) |d| {
            std.debug.print("  line {d}:{d} [{s}] {s}\n", .{ d.line, d.column, @tagName(d.kind), d.message });
        }
        return error.LexerDiagnostics;
    }

    const actual = try renderTsv(gpa, result.tokens);
    defer gpa.free(actual);

    if (std.mem.eql(u8, actual, expected_tsv)) return; // byte-identical: pass.

    // Failure: locate the first differing line and report it precisely.
    var actual_lines = std.mem.splitScalar(u8, actual, '\n');
    var expected_lines = std.mem.splitScalar(u8, expected_tsv, '\n');
    var line_no: usize = 1;
    while (true) {
        const a = actual_lines.next();
        const e = expected_lines.next();
        if (a == null and e == null) break; // only a trailing-newline difference
        const a_line = a orelse "<missing line>";
        const e_line = e orelse "<missing line>";
        if (!std.mem.eql(u8, a_line, e_line)) {
            std.debug.print(
                "colors.tsv mismatch at output line {d}\n" ++
                    "  expected: {s}\n" ++
                    "  actual:   {s}\n",
                .{ line_no, e_line, a_line },
            );
            std.debug.print("--- full actual output ---\n{s}\n--------------------------\n", .{actual});
            return error.GoldenMismatch;
        }
        line_no += 1;
    }

    // Same lines, different trailing bytes — say so explicitly.
    std.debug.print("colors.tsv mismatch: common lines identical, trailing bytes differ\n", .{});
    std.debug.print("  expected trailing: {d} bytes, actual: {d} bytes\n", .{ expected_tsv.len, actual.len });
    return error.GoldenMismatch;
}
