// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Python `str()` / `repr()` text for runtime values.
//!
//! PYNE stringifies values in several builtins (`str.tostring`, `str.join`,
//! `array.join`, `input.string`, alert messages). The rules are Python's:
//! `None` renders via the caller's `na` text, bools are `True`/`False`,
//! floats use the shortest round-trip repr, strings render bare under `str`
//! and quoted under `repr`, containers use `repr` for their elements.
//!
//! This module lives below `builtins.zig` so both the registry and
//! `array.zig` can use one implementation (the array module must not import
//! the registry: the registry already imports the array module).

const std = @import("std");
const ast_dump = @import("ast_dump.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;

/// Python `str(value)`. `none_text` is how PYNE renders `None` in the caller's
/// context (`"None"` for `input.string`, `"NaN"` for `str.tostring`).
pub fn pythonStr(alloc: std.mem.Allocator, v: Value, none_text: []const u8) std.mem.Allocator.Error![]const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    try appendPythonStr(&buf, alloc, v, none_text);
    return buf.toOwnedSlice(alloc);
}

pub fn appendPythonStr(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    v: Value,
    none_text: []const u8,
) std.mem.Allocator.Error!void {
    switch (v) {
        .na => try buf.appendSlice(alloc, none_text),
        .int => |i| try buf.print(alloc, "{d}", .{i}),
        .float => |f| ast_dump.pyReprFloat(buf, alloc, f) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        },
        .bool => |b| try buf.appendSlice(alloc, if (b) "True" else "False"),
        .string => |s| try buf.appendSlice(alloc, s),
        .color => |s| try buf.appendSlice(alloc, s),
        .tuple => |items| try appendListRepr(buf, alloc, items),
        .array => |arr| try appendListRepr(buf, alloc, arr.itemsSlice()),
        .map => |m| try buf.print(alloc, "map({d})", .{m.len()}),
        .matrix => |m| try buf.print(alloc, "matrix({d}x{d})", .{ m.rows, m.cols }),
        .line, .label, .linefill, .chart_point, .box, .polyline, .table, .footprint, .volume_row => try buf.appendSlice(alloc, v.drawingText().?),
        .enum_value => |e| try appendEnumRepr(buf, alloc, e),
        .type_object => |t| try buf.print(alloc, "<type {s}>", .{t.name}),
        .udt_instance => |o| try appendUdtInstanceStr(buf, alloc, o),
    }
}

/// Python `repr(value)` for tuple/list elements. `str(list)` uses repr for
/// each element, so nested strings are quoted. A nested map renders via
/// `appendPythonStr` (`map(N)`), matching PYNE's `__repr__`.
pub fn appendPythonRepr(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    v: Value,
) std.mem.Allocator.Error!void {
    switch (v) {
        .string, .color => |s| try appendReprString(buf, alloc, s),
        .tuple => |items| try appendListRepr(buf, alloc, items),
        .array => |arr| try appendListRepr(buf, alloc, arr.itemsSlice()),
        .map => |m| try buf.print(alloc, "map({d})", .{m.len()}),
        else => try appendPythonStr(buf, alloc, v, "None"),
    }
}

/// Python `repr(dict)` for an enum member map: `{'a': 'E.a', 'b': 1}`.
/// PYNE binds enums as plain dicts, so `str(Enum)` is exactly this text.
pub fn appendEnumRepr(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    e: *const value_mod.EnumObject,
) std.mem.Allocator.Error!void {
    try buf.append(alloc, '{');
    for (e.members, 0..) |member, i| {
        if (i != 0) try buf.appendSlice(alloc, ", ");
        try appendReprString(buf, alloc, member.name);
        try buf.appendSlice(alloc, ": ");
        try appendPythonRepr(buf, alloc, member.value);
    }
    try buf.append(alloc, '}');
}

/// `str()` for a user-defined-type instance: `Point(x=2, y=3)` with field
/// values rendered by `str()`. PYNE's dataclass repr quotes strings; the
/// engine's compact form keeps values bare, matching the engine-wide
/// record placeholders (documented in PARITY.md).
pub fn appendUdtInstanceStr(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    o: *const value_mod.UdtInstance,
) std.mem.Allocator.Error!void {
    try buf.print(alloc, "{s}(", .{o.type_name});
    for (o.fields, 0..) |entry, i| {
        if (i != 0) try buf.appendSlice(alloc, ", ");
        try buf.print(alloc, "{s}=", .{entry.name});
        try appendPythonStr(buf, alloc, entry.value, "na");
    }
    try buf.append(alloc, ')');
}

/// Python `str(list)` body: `[repr(elem), …]` with `None` for `na`.
pub fn appendListRepr(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    items: []const Value,
) std.mem.Allocator.Error!void {
    try buf.append(alloc, '[');
    for (items, 0..) |item, i| {
        if (i != 0) try buf.appendSlice(alloc, ", ");
        try appendPythonRepr(buf, alloc, item);
    }
    try buf.append(alloc, ']');
}

pub fn listRepr(alloc: std.mem.Allocator, items: []const Value) std.mem.Allocator.Error![]const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    try appendListRepr(&buf, alloc, items);
    return buf.toOwnedSlice(alloc);
}

pub fn appendReprString(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    s: []const u8,
) std.mem.Allocator.Error!void {
    const has_single = std.mem.indexOfScalar(u8, s, '\'') != null;
    const has_double = std.mem.indexOfScalar(u8, s, '"') != null;
    const quote: u8 = if (has_single and !has_double) '"' else '\'';
    try buf.append(alloc, quote);
    for (s) |c| {
        if (c == '\\') {
            try buf.appendSlice(alloc, "\\\\");
        } else if (c == quote) {
            try buf.append(alloc, '\\');
            try buf.append(alloc, quote);
        } else if (c == '\n') {
            try buf.appendSlice(alloc, "\\n");
        } else if (c == '\r') {
            try buf.appendSlice(alloc, "\\r");
        } else if (c == '\t') {
            try buf.appendSlice(alloc, "\\t");
        } else if (c < 0x20 or c == 0x7F) {
            try buf.print(alloc, "\\x{x:0>2}", .{c});
        } else {
            try buf.append(alloc, c);
        }
    }
    try buf.append(alloc, quote);
}

const testing = std.testing;

test "stringify: pythonStr covers scalars and containers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualStrings("None", try pythonStr(alloc, .na, "None"));
    try testing.expectEqualStrings("NaN", try pythonStr(alloc, .na, "NaN"));
    try testing.expectEqualStrings("True", try pythonStr(alloc, .{ .bool = true }, "None"));
    try testing.expectEqualStrings("1.5", try pythonStr(alloc, .{ .float = 1.5 }, "None"));
    try testing.expectEqualStrings(
        "['a', 1]",
        try listRepr(alloc, &.{ .{ .string = "a" }, .{ .int = 1 } }),
    );
}
