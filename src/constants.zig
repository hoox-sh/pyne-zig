// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Pine/PYNE builtin constants (E1a + E1b).
//!
//! PYNE keeps its math constants in `BaseEvaluator._MATH_CONSTANTS` and its
//! named colors as `Color` values in the dispatch map. Both are values, not
//! zero-argument calls, so `evalAttribute` resolves them here before it
//! diagnoses an unknown attribute. The same names are also registered as
//! zero-argument builtins in `builtins.zig` because PYNE's dispatch returns
//! tag-0 values even when written as a call (`color.red()`).
//!
//! Named-color text is PYNE `Color.__str__`: `#RRGGBBAA`, uppercase, opaque
//! alpha `FF`. `color.*` accessors parse both this form and `#rrggbb`
//! literals.
//!
//! The module imports `value.zig` only. `eval.zig` and `builtins.zig` both use
//! it, so keeping the table here avoids an evaluator ↔ registry import cycle.
//!
//! # Bit-exactness
//!
//! The values are written as the exact IEEE-754 bit patterns PYNE produces.
//! Computing `2 / (1 + sqrt(5))` at Zig comptime can differ by one ulp from
//! CPython's runtime libm result (`0x3FE3C6EF372FE94F`), and a constant is
//! supposed to be a constant: the golden table is the source of truth.

const std = @import("std");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;

/// PYNE `math.pi` (`math.pi`).
const PI_BITS: u64 = 0x400921FB54442D18;
/// PYNE `math.e` (`math.e`).
const E_BITS: u64 = 0x4005BF0A8B145769;
/// PYNE `math.phi` = `(1 + math.sqrt(5)) / 2`.
const PHI_BITS: u64 = 0x3FF9E3779B97F4A8;
/// PYNE `math.rphi` = `2 / (1 + math.sqrt(5))`.
const RPHI_BITS: u64 = 0x3FE3C6EF372FE94F;

/// PYNE 0.7.6 named colors (`color.py::_NAMED_COLORS`) as `Color.__str__`
/// text. `builtins.zig` reuses the table for the zero-argument handlers
/// (PYNE's dispatch-map form: a `Color` object, `#RRGGBBAA`).
pub const NamedColor = struct { name: []const u8, hex: []const u8 };

/// Ten named colors that PYNE also seeds as evaluator **context constants**
/// (`base.py`), as six-digit strings. `visit_Attribute` checks the context
/// before the dispatch map, so `color.red` is the string `"#F23645"` while
/// the call form `color.red()` returns the dispatch-map `Color`
/// `"#F23645FF"`. `lookup` reproduces that precedence.
pub const ContextColor = struct { name: []const u8, hex: []const u8 };

pub const context_colors = [_]ContextColor{
    .{ .name = "red", .hex = "#F23645" },
    .{ .name = "green", .hex = "#22AB94" },
    .{ .name = "blue", .hex = "#2962FF" },
    .{ .name = "yellow", .hex = "#FDD835" },
    .{ .name = "orange", .hex = "#FF6D00" },
    .{ .name = "purple", .hex = "#7B1FA2" },
    .{ .name = "teal", .hex = "#089981" },
    .{ .name = "white", .hex = "#FFFFFF" },
    .{ .name = "black", .hex = "#000000" },
    .{ .name = "gray", .hex = "#787B86" },
};

pub const named_colors = [_]NamedColor{
    .{ .name = "red", .hex = "#F23645FF" },
    .{ .name = "green", .hex = "#22AB94FF" },
    .{ .name = "blue", .hex = "#2962FFFF" },
    .{ .name = "black", .hex = "#000000FF" },
    .{ .name = "white", .hex = "#FFFFFFFF" },
    .{ .name = "gray", .hex = "#787B86FF" },
    .{ .name = "grey", .hex = "#787B86FF" },
    .{ .name = "orange", .hex = "#FF6D00FF" },
    .{ .name = "purple", .hex = "#7B1FA2FF" },
    .{ .name = "yellow", .hex = "#FDD835FF" },
    .{ .name = "aqua", .hex = "#00BCD4FF" },
    .{ .name = "fuchsia", .hex = "#E040FBFF" },
    .{ .name = "lime", .hex = "#00E676FF" },
    .{ .name = "maroon", .hex = "#880E4FFF" },
    .{ .name = "navy", .hex = "#311B92FF" },
    .{ .name = "olive", .hex = "#808000FF" },
    .{ .name = "silver", .hex = "#B2B5BEFF" },
    .{ .name = "teal", .hex = "#089981FF" },
};

/// Exact spelling → value, or `null` for a non-constant path.
pub fn lookup(name: []const u8) ?Value {
    if (std.mem.eql(u8, name, "math.pi")) return .{ .float = @bitCast(PI_BITS) };
    if (std.mem.eql(u8, name, "math.e")) return .{ .float = @bitCast(E_BITS) };
    if (std.mem.eql(u8, name, "math.phi")) return .{ .float = @bitCast(PHI_BITS) };
    if (std.mem.eql(u8, name, "math.rphi")) return .{ .float = @bitCast(RPHI_BITS) };
    if (std.mem.startsWith(u8, name, "color.")) {
        const suffix = name["color.".len..];
        // Context constants win over the dispatch map in PYNE.
        for (context_colors) |entry| {
            if (std.mem.eql(u8, suffix, entry.name)) return .{ .string = entry.hex };
        }
        for (named_colors) |entry| {
            if (std.mem.eql(u8, suffix, entry.name)) return .{ .color = entry.hex };
        }
    }
    return null;
}

const testing = std.testing;

test "constants: math.pi/e/phi/rphi match PYNE" {
    const pi = lookup("math.pi").?;
    try testing.expect(pi == .float);
    try testing.expectEqual(@as(f64, @bitCast(PI_BITS)), pi.float);
    const e = lookup("math.e").?;
    try testing.expect(e == .float);
    try testing.expectEqual(@as(f64, @bitCast(E_BITS)), e.float);
    const p = lookup("math.phi").?;
    try testing.expect(p == .float);
    try testing.expectEqual(@as(f64, 1.618033988749895), p.float);
    const r = lookup("math.rphi").?;
    try testing.expect(r == .float);
    try testing.expectEqual(@as(f64, 0.6180339887498948), r.float);
}

test "constants: unknown names are not constants" {
    try testing.expect(lookup("math") == null);
    try testing.expect(lookup("math.bogus") == null);
    try testing.expect(lookup("pi") == null);
}
