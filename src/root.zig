// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! pyne — Zig port of the PYNE Pine Script v6 engine.
//!
//! Slice 1b: the hand-written lexer (`lexer.zig`) is in place — full scan,
//! INDENT/DEDENT protocol, strings, numbers, Unicode identifiers.
//! Slice 2b: the AST (`ast.zig`), a byte-exact `ast.dump` port
//! (`ast_dump.zig`), and the recursive-descent + Pratt parser (`parser.zig`);
//! all 30 parser fixtures match their PYNE AST goldens.
//! Slice 3: the AST → Pine source unparser (`unparse.zig`), byte-identical to
//! PYNE's `unparse()` on all 36 fixtures.
//! E9c2 (first batch): the bare casts (`bool`/`int`/`float`), the drawing
//! identity casts (`line`/`label`/`table`/`box`), `fixnan`, `tickerid` and
//! `time` — `declarations.zig` and `legacy.zig`, registered by name.
//! E0: the evaluation substrate — `value.zig` (explicit `na` value model),
//! `series.zig` (per-call-site history buffers, var/varip persistence),
//! `eval.zig` (bar loop, record-only EvalOutput, empty builtin registry), and
//! `ir.zig` (thin IR with the shared `CallDyn` dispatch seam). No builtin
//! semantics are implemented in E0.
//! See each module's doc comment.

const std = @import("std");

pub const lexer = @import("lexer.zig");
pub const aliases = @import("aliases.zig");
pub const ast = @import("ast.zig");
pub const ast_dump = @import("ast_dump.zig");
pub const parser = @import("parser.zig");
pub const unparse = @import("unparse.zig");
pub const value = @import("value.zig");
pub const series = @import("series.zig");
pub const array = @import("array.zig");
pub const map = @import("map.zig");
pub const matrix = @import("matrix.zig");
pub const drawing = @import("drawing.zig");
pub const time_intrinsics = @import("time_intrinsics.zig");
pub const timeframe = @import("timeframe.zig");
pub const declarations = @import("declarations.zig");
pub const legacy = @import("legacy.zig");
pub const ta = @import("ta.zig");
pub const strategy = @import("strategy.zig");
pub const eval = @import("eval.zig");
pub const request = @import("request.zig");
pub const ir = @import("ir.zig");
pub const constants = @import("constants.zig");
pub const unicode_case = @import("unicode_case.zig");
pub const stringify = @import("stringify.zig");
pub const builtins = @import("builtins.zig");

test "pyne: module compiles and exposes the lexer" {
    try std.testing.expectEqual(@as(u8, 0), @backingInt(lexer.Channel.default));
}

test "pyne: module exposes the AST and dump entry point" {
    var script = ast.Script{ .body = &.{} };
    const out = try ast_dump.dump(std.testing.allocator, &script);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("Script(body=[], annotations=[])", out);
}

test "pyne: E0 modules are analysed with their unit tests" {
    // Zig only collects tests from files the test root actually analyses.
    // Referencing the modules here keeps their `test` blocks in `zig build
    // test` without inventing behaviour in root.
    _ = @import("value.zig");
    _ = @import("series.zig");
    _ = @import("array.zig");
    _ = @import("map.zig");
    _ = @import("matrix.zig");
    _ = @import("time_intrinsics.zig");
    _ = @import("timeframe.zig");
    _ = @import("declarations.zig");
    _ = @import("legacy.zig");
    _ = @import("ta.zig");
    _ = @import("strategy.zig");
    _ = @import("eval.zig");
    _ = @import("request.zig");
    _ = @import("ir.zig");
    _ = @import("constants.zig");
    _ = @import("unicode_case.zig");
    _ = @import("builtins.zig");
}
