// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Runtime value model for the pyne evaluator (E0).
//!
//! Mirrors PYNE's runtime value union: `int`, `float`, `bool`, `str`,
//! `color`, `na`, `tuple`, (E6a) a mutable reference-counted-by-arena
//! `array`, (E6b) a mutable `map`, (E6c) a mutable `matrix`, and (E7a) the
//! `line` / `label` / `linefill` / `box` / `polyline` / `table` drawing
//! handles plus the immutable `chart.point` value, and (Phase 5b) the
//! user-declared `type Name` value and its mutable instances. User-defined
//! *functions* and methods remain out of scope; the union is the single
//! place new value kinds are added.
//!
//! # `na` semantics (PYNE is the source of truth)
//!
//! - PYNE's `na` is Python `None`. It is a **distinct tag** here, not a
//!   sentinel float: `Value.na` never compares equal to anything, including
//!   itself (`na == na` is `na`, which is false in a condition).
//! - A float NaN is *also* Pine `na` for the predicates that say so:
//!   [`isNa`] is true for both `.na` and NaN, matching PYNE's
//!   `_is_pine_na`, and [`truthy`] treats both as false.
//! - Arithmetic propagates `.na` (any strict-na operand yields `.na`).
//!   IEEE NaN inputs keep IEEE NaN behaviour where PYNE's fast path does
//!   (`nan + 1` stays a NaN float), except remainder, which PYNE maps to
//!   `na`.
//! - Division/remainder by zero yields `.na`, never an exception (PYNE's
//!   `_safe_truediv` / `_pine_mod`).
//! - Comparisons with a strict-na operand yield `null` ("no boolean"), and
//!   the evaluator turns that into `false` for a chain, exactly like PYNE's
//!   `visit_Compare`. NaN operands use IEEE comparison results.
//!
//! # Ownership
//!
//! A [`Value`] is a small copyable handle. Strings/colors are immutable
//! `[]const u8` slices owned by either the parse source (literals) or the
//! run arena (builtin-produced). Tuples are arena-allocated slices; use
//! [`clone`] to move one from the per-bar arena into the run arena. Arrays
//! are **mutable**, arena-allocated [`Array`] objects: copying a `Value`
//! copies the handle (Pine assignment aliases arrays), while `array.copy`
//! allocates a new object. Maps ([`Map`]) behave the same way: [`Map`] is a
//! mutable, arena-allocated object; copying a `Value` copies the handle
//! (Pine assignment aliases maps), while `map.copy` allocates a new object.
//! Matrices ([`Matrix`]) follow the same reference rule: a `Value` carries a
//! stable `*Matrix`, mutation is in place, and `matrix.copy` allocates a new
//! object. Nothing here frees memory: the owning arena does.
//!
//! # Matrix cells
//!
//! PYNE stores arbitrary Python objects in a matrix. This port stores a
//! row-major **f64** grid (the E6c design decision): `int`, `float` and
//! `bool` elements become `f64`, `na` becomes NaN. `matrix.get` therefore
//! returns a `float` (or `na` for a NaN cell) where PYNE can return the
//! original `int`; that narrowing is documented in `docs/port/PARITY.md`.

const std = @import("std");
const ast = @import("ast.zig");
const ast_dump = @import("ast_dump.zig");

/// Pine/PYNE scalar value. `na` is explicit; `float` may additionally carry
/// an IEEE NaN, which [`isNa`] treats as `na` (PYNE's `_is_pine_na`).
pub const Value = union(enum) {
    /// Pine `na` (PYNE `None`). Never equal to anything, including itself.
    na,
    int: i64,
    float: f64,
    bool: bool,
    /// Immutable UTF-8 bytes. Owned by the parse source or the run arena.
    string: []const u8,
    /// `#rrggbb` / `#rrggbbaa` literal text, kept unnormalised like PYNE.
    color: []const u8,
    /// Ordered tuple (`(a, b)`); arena-allocated, immutable in E0.
    tuple: []const Value,
    /// Mutable Pine array (PYNE Python `list`). The pointer is stable and
    /// owned by the run arena; copies of this `Value` alias the same array.
    array: *Array,
    /// Mutable Pine map (PYNE `Map`, a thin wrapper around a Python `dict`).
    /// The pointer is stable and owned by the run arena; copies of this
    /// `Value` alias the same map. See [`Map`].
    map: *Map,
    /// Mutable Pine matrix (PYNE `Matrix`): a row-major f64 grid with
    /// reference semantics. The pointer is stable and owned by the run
    /// arena; copies of this `Value` alias the same matrix. See [`Matrix`].
    matrix: *Matrix,
    /// Live `line` drawing handle (E7a). The record is arena-owned and
    /// mutable; copying the value aliases the same line, exactly like Pine
    /// assignment. `record.kind` is always `.line` for a well-formed handle.
    line: *DrawingRecord,
    /// Live `label` drawing handle (E7a). Same reference rule as `line`.
    label: *DrawingRecord,
    /// Live `linefill` drawing handle (E7a's `line.fill`; E7b adds the
    /// `linefill.*` accessors). Same reference rule as `line`.
    linefill: *DrawingRecord,
    /// Live `box` drawing handle (E7b). Same reference rule as `line`.
    box: *DrawingRecord,
    /// Live `polyline` drawing handle (E7b). Same reference rule as `line`.
    polyline: *DrawingRecord,
    /// Live `table` drawing handle (E7b). Same reference rule as `line`.
    table: *DrawingRecord,
    /// Immutable `chart.point` value (PYNE `ChartPoint` dataclass): an
    /// arena-owned time/index/price triple. No builtin mutates a point;
    /// `chart.point.copy` allocates a distinct object.
    chart_point: *ChartPoint,
    /// Immutable `footprint` value (PYNE `Footprint` dataclass): one
    /// bar's order-flow footprint. Arena-owned; copying the value
    /// aliases the record. `request.footprint` constructs it; the
    /// `footprint.*` builtins read it.
    footprint: *const Footprint,
    /// One price level of a footprint (PYNE `VolumeRow`). Arena-owned and
    /// immutable; `footprint.rows` hands out array elements pointing at
    /// the same records.
    volume_row: *const VolumeRow,
    /// User-declared `enum Name` value (PYNE binds a Python `dict` of
    /// ordered members). Immutable after the first bar; `Name.member`
    /// resolves through [`EnumObject.lookup`]. A member without an explicit
    /// value is the symbolic string `"Name.member"`.
    enum_value: *const EnumObject,
    /// User-declared `type Name` object (Phase 5b). Calling it (or its
    /// `.new` member) constructs a [`UdtInstance`]; the declaration binds
    /// this value under the type name.
    type_object: *const TypeObject,
    /// Live user-defined-type instance (`Point.new(2, 3)`). Arena-owned and
    /// mutable: copying the value aliases the same object, like Pine
    /// assignment, and field assignment mutates it in place.
    udt_instance: *UdtInstance,

    /// The canonical `na` value (alias for `.na` that reads naturally in
    /// call sites: `return Value.NA;`).
    pub const NA: Value = .na;

    /// True for Pine `na`: the explicit tag **or** an IEEE NaN float.
    /// Mirrors PYNE `_is_pine_na` (and `builtins.base._is_na_scalar`).
    pub fn isNa(self: Value) bool {
        return switch (self) {
            .na => true,
            .float => |f| std.math.isNan(f),
            else => false,
        };
    }

    /// True only for the explicit `na` tag. Used where PYNE's fast paths
    /// distinguish `None` from a NaN float (arithmetic/compare propagation).
    pub fn isStrictNa(self: Value) bool {
        return self == .na;
    }

    /// Pine condition semantics (PYNE `_pine_is_true`): `na` and NaN are
    /// false; numbers are true when non-zero; strings/tuples when non-empty.
    pub fn truthy(self: Value) bool {
        return switch (self) {
            .na => false,
            .bool => |b| b,
            .int => |i| i != 0,
            .float => |f| !std.math.isNan(f) and f != 0.0,
            .string => |s| s.len != 0,
            .color => |c| c.len != 0,
            .tuple => |t| t.len != 0,
            .array => |a| a.len() != 0,
            // PYNE's `Map` defines no `__bool__`/`__len__`, so
            // `bool(map)` is always True — even for an empty map.
            .map => true,
            // PYNE's `Matrix` defines no `__bool__`/`__len__` either.
            .matrix => true,
            // Drawing dataclasses define no `__bool__`: always truthy.
            .line, .label, .linefill, .box, .polyline, .table, .chart_point, .footprint, .volume_row => true,
            // PYNE binds an enum as a plain `dict`; `bool(dict)` is
            // non-empty. A well-formed declaration always has members.
            .enum_value => |e| e.members.len != 0,
            // A Python class and a dataclass instance are always truthy.
            .type_object, .udt_instance => true,
        };
    }

    /// Python `bool(value)` semantics, used by unary `not` to match PYNE's
    /// `_na_safe_unary(operator.not_)` (a NaN float is truthy in Python).
    pub fn pythonTruthy(self: Value) bool {
        return switch (self) {
            .na => false,
            .bool => |b| b,
            .int => |i| i != 0,
            .float => |f| f != 0.0,
            .string => |s| s.len != 0,
            .color => |c| c.len != 0,
            .tuple => |t| t.len != 0,
            .array => |a| a.len() != 0,
            // PYNE's `Map` defines no `__bool__`/`__len__`: always truthy.
            .map => true,
            // PYNE's `Matrix` defines no `__bool__`/`__len__`: always truthy.
            .matrix => true,
            // Drawing dataclasses define no `__bool__`: always truthy.
            .line, .label, .linefill, .box, .polyline, .table, .chart_point, .footprint, .volume_row => true,
            // PYNE binds an enum as a plain `dict`; `bool(dict)` is
            // non-empty. A well-formed declaration always has members.
            .enum_value => |e| e.members.len != 0,
            // A Python class and a dataclass instance are always truthy.
            .type_object, .udt_instance => true,
        };
    }

    /// Pine `==` (PYNE `operator.eq` wrapped by `_elementwise_binary`):
    /// strict `na` never equals anything, numerics cross-compare
    /// (`1 == 1.0`, `true == 1`), strings/colors compare by bytes, tuples
    /// compare structurally (with `na == na` inside a tuple, as Python does).
    pub fn equals(a: Value, b: Value) bool {
        if (a.isStrictNa() or b.isStrictNa()) return false;
        if (asNumber(a)) |x| {
            if (asNumber(b)) |y| return numberEquals(x, y);
        }
        return switch (a) {
            .string => |s| switch (b) {
                .string => |t| std.mem.eql(u8, s, t),
                .color => |t| std.mem.eql(u8, s, t),
                else => false,
            },
            .color => |s| switch (b) {
                .string => |t| std.mem.eql(u8, s, t),
                .color => |t| std.mem.eql(u8, s, t),
                else => false,
            },
            .tuple => |t| switch (b) {
                .tuple => |u| tupleEql(t, u),
                else => false,
            },
            .array => |a_arr| switch (b) {
                .array => |b_arr| listEql(a_arr.itemsSlice(), b_arr.itemsSlice()),
                else => false,
            },
            // PYNE's `Map` is not a `dict` subclass and defines no `__eq__`:
            // equality is object identity (`map.new() == map.new()` is False).
            .map => |m| switch (b) {
                .map => |n| m == n,
                else => false,
            },
            // PYNE's `Matrix` defines no `__eq__`: identity, like `Map`.
            .matrix => |m| switch (b) {
                .matrix => |n| m == n,
                else => false,
            },
            // Drawing dataclasses generate field-wise `__eq__` (Python
            // dataclass default): compare the PYNE-visible fields.
            .line => |m| switch (b) {
                .line => |n| drawingEquals(m, n, .line),
                else => false,
            },
            .label => |m| switch (b) {
                .label => |n| drawingEquals(m, n, .label),
                else => false,
            },
            .linefill => |m| switch (b) {
                .linefill => |n| drawingEquals(m, n, .linefill),
                else => false,
            },
            .box => |m| switch (b) {
                .box => |n| drawingEquals(m, n, .box),
                else => false,
            },
            .polyline => |m| switch (b) {
                .polyline => |n| drawingEquals(m, n, .polyline),
                else => false,
            },
            .table => |m| switch (b) {
                .table => |n| drawingEquals(m, n, .table),
                else => false,
            },
            .chart_point => |m| switch (b) {
                .chart_point => |n| chartPointEquals(m, n),
                else => false,
            },
            .volume_row => |m| switch (b) {
                .volume_row => |n| volumeRowEquals(m, n),
                else => false,
            },
            .footprint => |m| switch (b) {
                .footprint => |n| footprintEquals(m, n),
                else => false,
            },
            // PYNE binds an enum as a plain `dict`; Python dict equality is
            // member-name + value equality (`na == na` inside).
            .enum_value => |m| switch (b) {
                .enum_value => |n| enumEquals(m, n),
                else => false,
            },
            // Python classes and instances use identity equality (no
            // `__eq__` on the generated type/dataclass).
            .type_object => |m| switch (b) {
                .type_object => |n| m == n,
                else => false,
            },
            .udt_instance => |m| switch (b) {
                .udt_instance => |n| m == n,
                else => false,
            },
            else => false,
        };
    }

    /// Structural equality for tests and diagnostics: `na == na` is true and
    /// NaN equals NaN. This is **not** Pine `==`; use [`equals`] for that.
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .na => true,
            .int => |x| x == b.int,
            .float => |x| (std.math.isNan(x) and std.math.isNan(b.float)) or x == b.float,
            .bool => |x| x == b.bool,
            .string => |x| std.mem.eql(u8, x, b.string),
            .color => |x| std.mem.eql(u8, x, b.color),
            .tuple => |x| tupleEql(x, b.tuple),
            .array => |x| arrayEql(x.itemsSlice(), b.array.itemsSlice()),
            // Test-side structural equality: two maps are equal when they
            // hold the same keys and (structurally) equal values, matching
            // Python `dict == dict`. (`equals` keeps PYNE's identity rule.)
            .map => |x| mapEql(x, b.map),
            // Test-side structural equality: same shape and same cells,
            // with NaN == NaN (`equals` keeps PYNE's identity rule).
            .matrix => |x| matrixEql(x, b.matrix),
            // Test-side structural equality for drawing records and points:
            // `na == na`, NaN == NaN, tags must match.
            .line => |x| switch (b) {
                .line => |y| drawingEql(x, y, .line),
                else => false,
            },
            .label => |x| switch (b) {
                .label => |y| drawingEql(x, y, .label),
                else => false,
            },
            .linefill => |x| switch (b) {
                .linefill => |y| drawingEql(x, y, .linefill),
                else => false,
            },
            .box => |x| switch (b) {
                .box => |y| drawingEql(x, y, .box),
                else => false,
            },
            .polyline => |x| switch (b) {
                .polyline => |y| drawingEql(x, y, .polyline),
                else => false,
            },
            .table => |x| switch (b) {
                .table => |y| drawingEql(x, y, .table),
                else => false,
            },
            .chart_point => |x| switch (b) {
                .chart_point => |y| x.eql(y.*),
                else => false,
            },
            .volume_row => |x| switch (b) {
                .volume_row => |y| volumeRowEql(x, y),
                else => false,
            },
            .footprint => |x| switch (b) {
                .footprint => |y| footprintEql(x, y),
                else => false,
            },
            // Test-side structural equality for enum dicts: same member
            // names in the same order, values compared with `Value.eql`.
            .enum_value => |x| switch (b) {
                .enum_value => |y| enumEql(x, y),
                else => false,
            },
            // Test-side structural equality for user types/instances, so
            // two runs of the same script compare equal across surfaces.
            .type_object => |x| switch (b) {
                .type_object => |y| typeObjectEql(x, y),
                else => false,
            },
            .udt_instance => |x| switch (b) {
                .udt_instance => |y| udtInstanceEql(x, y),
                else => false,
            },
        };
    }

    /// Compact `str()` placeholder for the record-like values (E7a/E7b
    /// drawings, chart points, E8b footprints). PYNE renders dataclass
    /// reprs; this engine deliberately reports the record kind only (see
    /// `drawing.zig` and `docs/port/PARITY.md`). Returns null for every
    /// other value.
    pub fn drawingText(self: Value) ?[]const u8 {
        return switch (self) {
            .line => "<line>",
            .label => "<label>",
            .linefill => "<linefill>",
            .box => "<box>",
            .polyline => "<polyline>",
            .table => "<table>",
            .chart_point => "<chart.point>",
            .footprint => "<footprint>",
            .volume_row => "<volume_row>",
            else => null,
        };
    }

    /// Short type name for diagnostics (`int`, `float`, `na`, …).
    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .na => "na",
            .int => "int",
            .float => "float",
            .bool => "bool",
            .string => "string",
            .color => "color",
            .tuple => "tuple",
            .array => "array",
            .map => "map",
            .matrix => "matrix",
            .line => "line",
            .label => "label",
            .linefill => "linefill",
            .box => "box",
            .polyline => "polyline",
            .table => "table",
            .chart_point => "chart.point",
            .footprint => "footprint",
            .volume_row => "volume_row",
            .enum_value => "enum",
            .type_object => "type",
            .udt_instance => |o| o.type_name,
        };
    }

    /// Deep-copy a value into `alloc` so it outlives the per-bar arena.
    /// Scalars are returned unchanged; tuples are re-allocated element-wise.
    /// Arrays, maps and matrices are **aliased** (the handle is copied),
    /// matching Pine's reference semantics; use `array.copy` / `map.copy` /
    /// `matrix.copy` for a new object.
    /// Strings/colors are treated as immutable and are **not** copied: their
    /// owner must be the parse source or the run arena (see module docs).
    pub fn clone(self: Value, alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
        return switch (self) {
            .tuple => |items| blk: {
                const copy = try alloc.alloc(Value, items.len);
                for (items, 0..) |item, i| copy[i] = try item.clone(alloc);
                break :blk .{ .tuple = copy };
            },
            else => self,
        };
    }
};

// ---------------------------------------------------------------------------
// Enum values
// ---------------------------------------------------------------------------

/// One `enum Name` member, in declaration order. `name` is owned by the run
/// arena; `value` is the declaration-time value (an evaluated expression, or
/// the symbolic string `"Name.member"` when the member has no `= value`).
pub const EnumMember = struct {
    name: []const u8,
    value: Value,
};

/// PYNE `visit_EnumDef` binds a plain Python `dict` under the enum name, so
/// `Enum.member` is a dict lookup. This port keeps the same ordered member
/// map as an immutable arena-owned record; the declaration is evaluated on
/// the first bar and reused on later bars, mirroring PYNE's
/// `_pine_defs_locked` host behaviour.
pub const EnumObject = struct {
    /// Declaration name (`"CalcType"`), owned by the run arena.
    name: []const u8,
    /// Members in declaration order (duplicate names update in place, like a
    /// Python dict assignment).
    members: []const EnumMember,

    /// `Enum.member` lookup; null when the member is not declared.
    pub fn lookup(self: *const EnumObject, member: []const u8) ?Value {
        for (self.members) |entry| {
            if (std.mem.eql(u8, entry.name, member)) return entry.value;
        }
        return null;
    }
};

/// Python `dict == dict` for enum member maps: same names and values, order
/// insensitive (Python dicts compare by mapping, not insertion order).
pub fn enumEquals(a: *const EnumObject, b: *const EnumObject) bool {
    if (a.members.len != b.members.len) return false;
    for (a.members) |entry| {
        const other = b.lookup(entry.name) orelse return false;
        if (!pythonEquals(entry.value, other)) return false;
    }
    return true;
}

/// Test-side structural equality: same declaration name, same member order
/// and structurally equal values (`na == na`, NaN == NaN).
fn enumEql(a: *const EnumObject, b: *const EnumObject) bool {
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    if (a.members.len != b.members.len) return false;
    for (a.members, b.members) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name)) return false;
        if (!Value.eql(x.value, y.value)) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// User-defined types (Phase 5b)
// ---------------------------------------------------------------------------

/// One field of a `type Name` declaration. `default` is the declaration's
/// AST expression (validated to a literal or builtin variable); it is
/// evaluated at construction time, not at declaration time, matching
/// pyne-rust's UDT constructor.
pub const TypeField = struct {
    name: []const u8,
    default: ?*ast.Expr = null,
};

/// The value a `type Name` declaration binds: an ordered field list plus the
/// name. Calling the value (or `Name.new`) constructs a [`UdtInstance`].
/// Arena-owned and immutable; the declaration re-executes each bar, exactly
/// like any other statement.
pub const TypeObject = struct {
    name: []const u8,
    fields: []const TypeField,

    /// Field index by name, or null when the type does not declare it.
    pub fn fieldIndex(self: *const TypeObject, name: []const u8) ?usize {
        for (self.fields, 0..) |field, i| {
            if (std.mem.eql(u8, field.name, name)) return i;
        }
        return null;
    }
};

/// One instance field, in declaration order.
pub const UdtField = struct {
    name: []const u8,
    value: Value,
};

/// A live user-defined-type instance (`Point.new(2, 3)`). Reference
/// semantics: copying a `Value` aliases the same object, and field
/// assignment mutates it in place. Field order is declaration order.
pub const UdtInstance = struct {
    type_name: []const u8,
    fields: []UdtField,

    /// Field value by name, or null when the field is absent.
    pub fn field(self: *const UdtInstance, name: []const u8) ?Value {
        for (self.fields) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }

    /// Assign an existing field. Returns false when the field is absent (no
    /// autovivification, like pyne-rust's `UdtInstance::set_field`).
    pub fn setField(self: *UdtInstance, name: []const u8, value: Value) bool {
        for (self.fields) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                entry.value = value;
                return true;
            }
        }
        return false;
    }
};

/// Test-side structural equality for type declarations: same name and same
/// field names in declaration order. Defaults are AST nodes owned by the
/// parse arena and are not compared (two runs of one parsed script share
/// them anyway).
fn typeObjectEql(a: *const TypeObject, b: *const TypeObject) bool {
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    if (a.fields.len != b.fields.len) return false;
    for (a.fields, b.fields) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name)) return false;
    }
    return true;
}

/// Test-side structural equality for instances: same type name, same field
/// names in order, structurally equal values.
fn udtInstanceEql(a: *const UdtInstance, b: *const UdtInstance) bool {
    if (!std.mem.eql(u8, a.type_name, b.type_name)) return false;
    if (a.fields.len != b.fields.len) return false;
    for (a.fields, b.fields) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name)) return false;
        if (!Value.eql(x.value, y.value)) return false;
    }
    return true;
}

/// Drawing object kinds. E7a implemented `line`, `label` and (for the
/// `line.fill` alias) `linefill`; E7b implements `box`, `table` and
/// `polyline`.
pub const DrawingKind = enum { line, label, box, table, polyline, linefill };

/// PYNE `Line` dataclass fields (without the envelope's `deleted`/bookkeeping).
/// Field order mirrors PYNE's constructor order for `line.new` positional
/// binding: `x1, y1, x2, y2, xloc, color, width, style, extend`.
pub const LineData = struct {
    x1: Value = .na,
    y1: Value = .na,
    x2: Value = .na,
    y2: Value = .na,
    xloc: Value = .{ .string = "bar_index" },
    color: Value = .{ .color = "#000000" },
    width: Value = .{ .int = 1 },
    style: Value = .{ .string = "solid" },
    extend: Value = .{ .string = "none" },
    force_overlay: bool = false,
};

/// PYNE `Label` dataclass fields (without the envelope's `deleted`).
/// `text_size` and `size` are both stored because PYNE keeps the two in sync
/// on `label.new` / `label.set_size` but `label.set_text_size` only updates
/// `text_size`.
pub const LabelData = struct {
    x: Value = .na,
    y: Value = .na,
    text: Value = .{ .string = "" },
    xloc: Value = .{ .string = "bar_index" },
    yloc: Value = .{ .string = "price" },
    color: Value = .{ .color = "#000000" },
    textcolor: Value = .{ .color = "#000000" },
    text_font_family: Value = .{ .string = "default" },
    text_halign: Value = .{ .string = "center" },
    text_valign: Value = .{ .string = "center" },
    text_size: Value = .{ .string = "auto" },
    text_formatting: Value = .{ .string = "" },
    size: Value = .{ .string = "auto" },
    tooltip: Value = .{ .string = "" },
    style: Value = .{ .string = "label_center" },
    border_color: Value = .{ .string = "rgba(0,0,0,0)" },
    border_width: Value = .{ .int = 0 },
    border_style: Value = .{ .string = "solid" },
    force_overlay: bool = false,
};

/// PYNE `LineFill` payload: the two referenced line records (null when PYNE
/// would store `None`) and the verbatim colour.
pub const LineFillData = struct {
    line1: ?*DrawingRecord = null,
    line2: ?*DrawingRecord = null,
    color: Value = .{ .string = "rgba(0,0,0,0)" },
};

/// PYNE `Box` dataclass fields (without the envelope's `deleted`).
/// Field order mirrors PYNE's constructor order for `box.new` positional
/// binding: `left, top, right, bottom, xloc, closed, bgcolor, border_color,
/// border_width, border_style, extend`, then the keyword-only text fields.
/// PYNE keeps `text_size` verbatim (int points or a size string) and
/// `closed` verbatim on the setter but `bool(closed)` on construction.
pub const BoxData = struct {
    left: Value = .{ .int = 0 },
    top: Value = .{ .float = 0.0 },
    right: Value = .{ .int = 0 },
    bottom: Value = .{ .float = 0.0 },
    xloc: Value = .{ .string = "bar_index" },
    closed: Value = .{ .bool = true },
    bgcolor: Value = .{ .string = "rgba(0,0,0,0)" },
    border_color: Value = .{ .string = "#000000" },
    border_width: Value = .{ .int = 1 },
    border_style: Value = .{ .string = "solid" },
    extend: Value = .{ .string = "none" },
    text: Value = .{ .string = "" },
    text_color: Value = .{ .string = "#000000" },
    text_font_family: Value = .{ .string = "default" },
    text_halign: Value = .{ .string = "center" },
    text_valign: Value = .{ .string = "center" },
    text_size: Value = .{ .string = "auto" },
    text_formatting: Value = .{ .string = "" },
    text_wrap: Value = .{ .string = "none" },
    force_overlay: bool = false,
};

/// PYNE `Polyline` dataclass fields (without the envelope's `deleted`).
/// `points` holds the verbatim point values (chart.point handles in
/// well-formed scripts; anything but `na` survives, exactly like PYNE's
/// `None` filtering). `fill_color` is `null` when PYNE's `fill_color` is
/// `None` (unset or cleared); a stored string otherwise.
pub const PolylineData = struct {
    points: std.ArrayListUnmanaged(Value) = .empty,
    closed: Value = .{ .bool = false },
    xloc: Value = .{ .string = "bar_index" },
    color: Value = .{ .string = "#000000" },
    width: Value = .{ .int = 1 },
    style: Value = .{ .string = "solid" },
    force_overlay: bool = false,
    curved: Value = .{ .bool = false },
    fill_color: ?Value = null,
};

/// One cell of a PYNE `Table`. `row`/`col` are the int-coerced cell key
/// (see [`TableData`]). `width`/`height` are `na` when unset (PYNE stores
/// Python `None`); every other field carries PYNE's dataclass default.
pub const TableCellData = struct {
    row: i64 = 0,
    col: i64 = 0,
    text: Value = .{ .string = "" },
    text_color: Value = .{ .string = "#000000" },
    bgcolor: Value = .{ .string = "rgba(255,255,255,255)" },
    border_color: Value = .{ .string = "#000000" },
    border_width: Value = .{ .int = 1 },
    width: Value = .na,
    height: Value = .na,
    text_halign: Value = .{ .string = "left" },
    text_valign: Value = .{ .string = "top" },
    text_size: Value = .{ .string = "auto" },
    text_font_family: Value = .{ .string = "default" },
    text_formatting: Value = .{ .string = "" },
    tooltip: Value = .{ .string = "" },
};

/// One merged cell range recorded by `table.merge_cells`
/// (`start_row, start_col, end_row, end_col`, inclusive).
pub const TableMergeRange = struct {
    start_row: i64,
    start_col: i64,
    end_row: i64,
    end_col: i64,
};

/// PYNE `Table` dataclass fields (without the envelope's `deleted`) plus the
/// cell map. PYNE keys cells by `(row, col)` ints; this engine keeps the
/// same key discipline — see `docs/port/PARITY.md` for the exact
/// argument-order semantics of the `table.cell*` family, which PYNE does not
/// apply uniformly. Cells are stored in insertion order; `merged` keeps the
/// order ranges were merged in.
pub const TableData = struct {
    position: Value = .{ .string = "top_left" },
    rows: Value = .{ .int = 0 },
    columns: Value = .{ .int = 0 },
    frame_color: Value = .{ .string = "#000000" },
    frame_width: Value = .{ .int = 1 },
    border_color: Value = .{ .string = "#000000" },
    border_width: Value = .{ .int = 1 },
    bgcolor: Value = .{ .string = "rgba(255,255,255,255)" },
    force_overlay: bool = false,
    cells: std.ArrayListUnmanaged(TableCellData) = .empty,
    merged: std.ArrayListUnmanaged(TableMergeRange) = .empty,

    /// Index of the cell at (row, col), or null when absent.
    pub fn cellIndex(self: *const TableData, row: i64, col: i64) ?usize {
        for (self.cells.items, 0..) |cell, i| {
            if (cell.row == row and cell.col == col) return i;
        }
        return null;
    }

    /// Find or create the cell at (row, col) in `alloc` (insertion order).
    pub fn cellAt(self: *TableData, alloc: std.mem.Allocator, row: i64, col: i64) std.mem.Allocator.Error!*TableCellData {
        if (self.cellIndex(row, col)) |i| return &self.cells.items[i];
        try self.cells.append(alloc, .{ .row = row, .col = col });
        return &self.cells.items[self.cells.items.len - 1];
    }
};

/// One drawing object record, shared by every kind (E0 envelope plus the
/// E7a line/label/linefill and E7b box/polyline/table payloads). Records
/// are arena-owned and mutable; a [`Value`] handle aliases one record
/// exactly like Pine assignment.
///
/// `id` is the per-run creation index (stable across both surfaces and used
/// by `line.all`/`label.all` ordering); `bar_index` is the creation bar and
/// `updated_bar` the most recent `set_*`/`delete` bar. PYNE has no such
/// bookkeeping fields, so [`drawingEquals`] ignores them.
pub const DrawingRecord = struct {
    kind: DrawingKind,
    id: usize = 0,
    bar_index: i64 = 0,
    updated_bar: i64 = 0,
    deleted: bool = false,
    line: LineData = .{},
    label: LabelData = .{},
    linefill: LineFillData = .{},
    box: BoxData = .{},
    polyline: PolylineData = .{},
    table: TableData = .{},
};

/// PYNE `ChartPoint` dataclass: an immutable `(time, index, price)` triple.
/// `time` may be int, float or `na`; `index` is an integer or absent; `price`
/// is a float (NaN is Pine `na`). Points are arena-owned and copied by
/// handle; nothing mutates one, and `chart.point.copy` allocates a distinct
/// object.
pub const ChartPoint = struct {
    time: Value = .na,
    index: ?i64 = null,
    price: f64 = 0.0,

    /// Test-side structural equality: `na == na`, NaN == NaN.
    pub fn eql(a: ChartPoint, b: ChartPoint) bool {
        return Value.eql(a.time, b.time) and a.index == b.index and
            ((std.math.isNan(a.price) and std.math.isNan(b.price)) or a.price == b.price);
    }
};

/// PYNE `VolumeRow` dataclass: one price level of a footprint. Rows are
/// arena-owned and immutable; `footprint.rows` hands out array elements
/// pointing at these records. `Buy`/`sell` are the aggressive volumes at
/// the level; the delta and totals are derived, never stored.
pub const VolumeRow = struct {
    up_price: f64,
    down_price: f64,
    buy_volume: f64,
    sell_volume: f64,

    /// PYNE `VolumeRow.delta`: aggressive buy minus aggressive sell.
    pub fn delta(self: *const VolumeRow) f64 {
        return self.buy_volume - self.sell_volume;
    }

    /// PYNE `VolumeRow.total_volume`: buy plus sell.
    pub fn totalVolume(self: *const VolumeRow) f64 {
        return self.buy_volume + self.sell_volume;
    }

    /// Engine-derived imbalance: PYNE's `is_imbalance` flag is feed-side and
    /// not carried by the `FootprintFn` seam, so a row is buy-imbalanced
    /// exactly when buy volume strictly exceeds sell volume (and
    /// sell-imbalanced vice versa). NaN comparisons are false.
    pub fn hasBuyImbalance(self: *const VolumeRow) bool {
        return self.buy_volume > self.sell_volume;
    }

    /// The mirror of [`VolumeRow.hasBuyImbalance`].
    pub fn hasSellImbalance(self: *const VolumeRow) bool {
        return self.sell_volume > self.buy_volume;
    }
};

/// PYNE `Footprint` dataclass: one bar's order-flow footprint. Rows keep the
/// provider's order (the `FootprintFn` seam promises ascending prices, but
/// this type does not re-sort). The aggregates and the `poc`/`vah`/`val`
/// row indices are computed once at construction — see
/// [`footprint.build`](footprint.zig) — never by the provider. Arena-owned
/// and immutable; `request.footprint` allocates it, the `footprint.*`
/// accessors read it.
pub const Footprint = struct {
    num_ticks: i64,
    va_percentage: f64,
    rows: []const VolumeRow,
    buy_volume: f64,
    sell_volume: f64,
    delta: f64,
    total_volume: f64,
    /// Index into `rows` of the point of control (highest total volume;
    /// ties break to the lower-priced row), the value-area high and the
    /// value-area low. `null` only when `rows` is empty (the engine never
    /// builds an empty footprint — `request.footprint` is `na` then).
    poc: ?usize,
    vah: ?usize,
    val: ?usize,

    pub fn pocRow(self: *const Footprint) ?*const VolumeRow {
        const index = self.poc orelse return null;
        return &self.rows[index];
    }

    pub fn vahRow(self: *const Footprint) ?*const VolumeRow {
        const index = self.vah orelse return null;
        return &self.rows[index];
    }

    pub fn valRow(self: *const Footprint) ?*const VolumeRow {
        const index = self.val orelse return null;
        return &self.rows[index];
    }
};

/// Test-side structural equality: `NaN == NaN`.
fn volumeRowEql(a: *const VolumeRow, b: *const VolumeRow) bool {
    return floatEqNan(a.up_price, b.up_price) and floatEqNan(a.down_price, b.down_price) and
        floatEqNan(a.buy_volume, b.buy_volume) and floatEqNan(a.sell_volume, b.sell_volume);
}

fn footprintEql(a: *const Footprint, b: *const Footprint) bool {
    if (a.num_ticks != b.num_ticks) return false;
    if (!floatEqNan(a.va_percentage, b.va_percentage)) return false;
    if (a.rows.len != b.rows.len) return false;
    for (a.rows, b.rows) |x, y| {
        if (!volumeRowEql(&x, &y)) return false;
    }
    return true;
}

fn floatEqNan(a: f64, b: f64) bool {
    return (std.math.isNan(a) and std.math.isNan(b)) or a == b;
}

fn lineEquals(a: LineData, b: LineData, comptime eq: fn (Value, Value) bool) bool {
    return eq(a.x1, b.x1) and eq(a.y1, b.y1) and
        eq(a.x2, b.x2) and eq(a.y2, b.y2) and
        eq(a.xloc, b.xloc) and eq(a.color, b.color) and
        eq(a.width, b.width) and eq(a.style, b.style) and
        eq(a.extend, b.extend) and a.force_overlay == b.force_overlay;
}

fn labelEquals(a: LabelData, b: LabelData, comptime eq: fn (Value, Value) bool) bool {
    return eq(a.x, b.x) and eq(a.y, b.y) and eq(a.text, b.text) and
        eq(a.xloc, b.xloc) and eq(a.yloc, b.yloc) and
        eq(a.color, b.color) and eq(a.textcolor, b.textcolor) and
        eq(a.text_font_family, b.text_font_family) and
        eq(a.text_halign, b.text_halign) and eq(a.text_valign, b.text_valign) and
        eq(a.text_size, b.text_size) and eq(a.text_formatting, b.text_formatting) and
        eq(a.size, b.size) and eq(a.tooltip, b.tooltip) and eq(a.style, b.style) and
        eq(a.border_color, b.border_color) and eq(a.border_width, b.border_width) and
        eq(a.border_style, b.border_style) and a.force_overlay == b.force_overlay;
}

fn lineFillEquals(a: LineFillData, b: LineFillData, comptime eq: fn (Value, Value) bool) bool {
    if (a.line1 == null or b.line1 == null) {
        if (a.line1 != null or b.line1 != null) return false;
    } else if (!drawingEqualsWith(a.line1.?, b.line1.?, .line, eq)) {
        return false;
    }
    if (a.line2 == null or b.line2 == null) {
        if (a.line2 != null or b.line2 != null) return false;
    } else if (!drawingEqualsWith(a.line2.?, b.line2.?, .line, eq)) {
        return false;
    }
    return eq(a.color, b.color);
}

fn boxEquals(a: BoxData, b: BoxData, comptime eq: fn (Value, Value) bool) bool {
    return eq(a.left, b.left) and eq(a.top, b.top) and
        eq(a.right, b.right) and eq(a.bottom, b.bottom) and
        eq(a.xloc, b.xloc) and eq(a.closed, b.closed) and
        eq(a.bgcolor, b.bgcolor) and eq(a.border_color, b.border_color) and
        eq(a.border_width, b.border_width) and eq(a.border_style, b.border_style) and
        eq(a.extend, b.extend) and
        eq(a.text, b.text) and eq(a.text_color, b.text_color) and
        eq(a.text_font_family, b.text_font_family) and
        eq(a.text_halign, b.text_halign) and eq(a.text_valign, b.text_valign) and
        eq(a.text_size, b.text_size) and eq(a.text_formatting, b.text_formatting) and
        eq(a.text_wrap, b.text_wrap) and a.force_overlay == b.force_overlay;
}

fn polylineEquals(a: PolylineData, b: PolylineData, comptime eq: fn (Value, Value) bool) bool {
    if (a.points.items.len != b.points.items.len) return false;
    for (a.points.items, b.points.items) |x, y| {
        if (!eq(x, y)) return false;
    }
    if ((a.fill_color == null) != (b.fill_color == null)) return false;
    if (a.fill_color) |af| {
        if (!eq(af, b.fill_color.?)) return false;
    }
    return eq(a.closed, b.closed) and eq(a.xloc, b.xloc) and
        eq(a.color, b.color) and eq(a.width, b.width) and eq(a.style, b.style) and
        eq(a.curved, b.curved) and a.force_overlay == b.force_overlay;
}

fn tableCellEquals(a: TableCellData, b: TableCellData, comptime eq: fn (Value, Value) bool) bool {
    return a.row == b.row and a.col == b.col and
        eq(a.text, b.text) and eq(a.text_color, b.text_color) and
        eq(a.bgcolor, b.bgcolor) and eq(a.border_color, b.border_color) and
        eq(a.border_width, b.border_width) and
        eq(a.width, b.width) and eq(a.height, b.height) and
        eq(a.text_halign, b.text_halign) and eq(a.text_valign, b.text_valign) and
        eq(a.text_size, b.text_size) and eq(a.text_font_family, b.text_font_family) and
        eq(a.text_formatting, b.text_formatting) and eq(a.tooltip, b.tooltip);
}

fn tableEquals(a: TableData, b: TableData, comptime eq: fn (Value, Value) bool) bool {
    if (!eq(a.position, b.position)) return false;
    if (!eq(a.rows, b.rows)) return false;
    if (!eq(a.columns, b.columns)) return false;
    if (!eq(a.frame_color, b.frame_color)) return false;
    if (!eq(a.frame_width, b.frame_width)) return false;
    if (!eq(a.border_color, b.border_color)) return false;
    if (!eq(a.border_width, b.border_width)) return false;
    if (!eq(a.bgcolor, b.bgcolor)) return false;
    if (a.force_overlay != b.force_overlay) return false;
    if (a.cells.items.len != b.cells.items.len) return false;
    // (row, col) keys are unique within a table, so a keyed match is exact.
    for (a.cells.items) |ca| {
        var found = false;
        for (b.cells.items) |cb| {
            if (ca.row == cb.row and ca.col == cb.col and tableCellEquals(ca, cb, eq)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    if (a.merged.items.len != b.merged.items.len) return false;
    for (a.merged.items, b.merged.items) |ma, mb| {
        if (ma.start_row != mb.start_row or ma.start_col != mb.start_col or
            ma.end_row != mb.end_row or ma.end_col != mb.end_col) return false;
    }
    return true;
}

fn drawingEqualsWith(
    a: *DrawingRecord,
    b: *DrawingRecord,
    kind: DrawingKind,
    comptime eq: fn (Value, Value) bool,
) bool {
    if (a.kind != kind or b.kind != kind) return false;
    if (a.deleted != b.deleted) return false;
    return switch (kind) {
        .line => lineEquals(a.line, b.line, eq),
        .label => labelEquals(a.label, b.label, eq),
        .linefill => lineFillEquals(a.linefill, b.linefill, eq),
        .box => boxEquals(a.box, b.box, eq),
        .polyline => polylineEquals(a.polyline, b.polyline, eq),
        .table => tableEquals(a.table, b.table, eq),
    };
}

/// Pine `==` for drawing handles: PYNE's dataclasses generate field-wise
/// `__eq__`, so two distinct lines with equal fields are equal.
pub fn drawingEquals(a: *DrawingRecord, b: *DrawingRecord, kind: DrawingKind) bool {
    return drawingEqualsWith(a, b, kind, pythonEquals);
}

/// Test-side structural equality (`na == na`, NaN == NaN).
pub fn drawingEql(a: *DrawingRecord, b: *DrawingRecord, kind: DrawingKind) bool {
    return drawingEqualsWith(a, b, kind, Value.eql);
}

/// PYNE dataclass `__eq__` for rows: field-wise, NaN is never equal.
pub fn volumeRowEquals(a: *const VolumeRow, b: *const VolumeRow) bool {
    return a.up_price == b.up_price and a.down_price == b.down_price and
        a.buy_volume == b.buy_volume and a.sell_volume == b.sell_volume;
}

/// PYNE dataclass `__eq__` for footprints: `num_ticks`, `va_percentage` and
/// every row. The aggregates and POC/VA indices are derived, so row equality
/// plus `va_percentage` implies theirs.
pub fn footprintEquals(a: *const Footprint, b: *const Footprint) bool {
    if (a.num_ticks != b.num_ticks) return false;
    if (a.va_percentage != b.va_percentage) return false;
    if (a.rows.len != b.rows.len) return false;
    for (a.rows, b.rows) |x, y| {
        if (!volumeRowEquals(&x, &y)) return false;
    }
    return true;
}

fn chartPointEquals(a: *const ChartPoint, b: *const ChartPoint) bool {
    return pythonEquals(a.time, b.time) and a.index == b.index and
        ((std.math.isNan(a.price) and std.math.isNan(b.price)) or a.price == b.price);
}

fn tupleEql(a: []const Value, b: []const Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!Value.eql(x, y)) return false;
    }
    return true;
}
/// Pine `==` inside a list (PYNE `list == list`): Python equality, where
/// `None == None` is true and numeric tags cross-compare (`1 == 1.0`).
fn listEql(a: []const Value, b: []const Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!pythonEquals(x, y)) return false;
    }
    return true;
}

/// Structural equality for tests: `na == na`, NaN == NaN, tags must match.
fn arrayEql(a: []const Value, b: []const Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!Value.eql(x, y)) return false;
    }
    return true;
}

/// Python `==` for values that may be list elements (PYNE `list.__eq__`,
/// `list.count`, `in`, `Counter`): explicit `na` equals `na`, numerics
/// cross-compare, strings/colors compare by bytes, and arrays/tuples compare
/// element-wise. NaN never equals itself (IEEE/Python), unlike [`Value.isNa`].
pub fn pythonEquals(a: Value, b: Value) bool {
    if (a == .na or b == .na) return a == .na and b == .na;
    if (asNumber(a)) |x| {
        if (asNumber(b)) |y| return numberEquals(x, y);
    }
    return switch (a) {
        .string => |s| switch (b) {
            .string => |t| std.mem.eql(u8, s, t),
            .color => |t| std.mem.eql(u8, s, t),
            else => false,
        },
        .color => |s| switch (b) {
            .string => |t| std.mem.eql(u8, s, t),
            .color => |t| std.mem.eql(u8, s, t),
            else => false,
        },
        .tuple => |t| switch (b) {
            .tuple => |u| listEql(t, u),
            else => false,
        },
        .array => |arr| switch (b) {
            .array => |brr| listEql(arr.itemsSlice(), brr.itemsSlice()),
            else => false,
        },
        // PYNE's `Map` is not a `dict`: no content `__eq__`, so Python
        // falls back to identity — two maps with equal entries are unequal.
        .map => |m| switch (b) {
            .map => |other| m == other,
            else => false,
        },
        // Drawing dataclasses generate field-wise `__eq__`.
        .line => |m| switch (b) {
            .line => |other| drawingEquals(m, other, .line),
            else => false,
        },
        .label => |m| switch (b) {
            .label => |other| drawingEquals(m, other, .label),
            else => false,
        },
        .linefill => |m| switch (b) {
            .linefill => |other| drawingEquals(m, other, .linefill),
            else => false,
        },
        .box => |m| switch (b) {
            .box => |other| drawingEquals(m, other, .box),
            else => false,
        },
        .polyline => |m| switch (b) {
            .polyline => |other| drawingEquals(m, other, .polyline),
            else => false,
        },
        .table => |m| switch (b) {
            .table => |other| drawingEquals(m, other, .table),
            else => false,
        },
        .chart_point => |m| switch (b) {
            .chart_point => |other| chartPointEquals(m, other),
            else => false,
        },
        .volume_row => |m| switch (b) {
            .volume_row => |other| volumeRowEquals(m, other),
            else => false,
        },
        .footprint => |m| switch (b) {
            .footprint => |other| footprintEquals(m, other),
            else => false,
        },
        // PYNE binds an enum as a plain `dict`; Python dict equality is
        // member-name + value equality (`None == None` inside).
        .enum_value => |m| switch (b) {
            .enum_value => |other| enumEquals(m, other),
            else => false,
        },
        else => false,
    };
}

/// Mutable Pine array (PYNE Python `list`).
///
/// # Ownership
///
/// Arrays are allocated from the evaluator's **run** arena by `array.zig`
/// handlers and never freed individually; the arena owns them. A [`Value`]
/// holds a stable `*Array`, so copying the value aliases the list (Pine
/// assignment semantics). `array.copy` / `array.concat` / `array.slice`
/// allocate a new `Array` and copy element handles (shallow, like Python
/// `list.copy`). Nested arrays therefore alias their inner lists.
pub const Array = struct {
    alloc: std.mem.Allocator,
    items: std.ArrayListUnmanaged(Value) = .empty,

    pub fn init(alloc: std.mem.Allocator) Array {
        return .{ .alloc = alloc };
    }

    /// Allocate an empty array object in `alloc` (normally the run arena).
    pub fn create(alloc: std.mem.Allocator) std.mem.Allocator.Error!*Array {
        const arr = try alloc.create(Array);
        arr.* = init(alloc);
        return arr;
    }

    /// Allocate an array object holding a copy of `values` (element handles
    /// are copied, not deep-cloned).
    pub fn fromSlice(alloc: std.mem.Allocator, values: []const Value) std.mem.Allocator.Error!*Array {
        const arr = try create(alloc);
        try arr.items.appendSlice(alloc, values);
        return arr;
    }

    pub fn len(self: *const Array) usize {
        return self.items.items.len;
    }

    pub fn itemsSlice(self: *const Array) []const Value {
        return self.items.items;
    }

    pub fn append(self: *Array, value: Value) std.mem.Allocator.Error!void {
        try self.items.append(self.alloc, value);
    }

    pub fn appendSlice(self: *Array, values: []const Value) std.mem.Allocator.Error!void {
        try self.items.appendSlice(self.alloc, values);
    }

    pub fn pop(self: *Array) ?Value {
        return self.items.pop();
    }

    pub fn clear(self: *Array) void {
        self.items.clearRetainingCapacity();
    }

    pub fn insert(self: *Array, index: usize, value: Value) std.mem.Allocator.Error!void {
        try self.items.insert(self.alloc, index, value);
    }

    pub fn orderedRemove(self: *Array, index: usize) Value {
        return self.items.orderedRemove(index);
    }

    pub fn reverse(self: *Array) void {
        std.mem.reverse(Value, self.items.items);
    }
};

/// Hard ceiling on matrix cells. PYNE allocates Python lists and has no
/// limit; the engine refuses dimensions beyond this cap with one diagnostic
/// (documented divergence) so a hostile `matrix.new` cannot exhaust memory.
pub const MAX_MATRIX_CELLS: usize = 1_000_000;

/// Mutable Pine matrix (PYNE `Matrix`): a row-major f64 grid.
///
/// # Cells
///
/// `int`, `float` and `bool` elements are stored as `f64`; `na` is NaN (see
/// the module docs). NaN cells are skipped by the numeric aggregates and
/// count as `na` in the predicates, mirroring PYNE's `None` cells.
///
/// # Ownership
///
/// Matrices are allocated from the evaluator's **run** arena by `matrix.zig`
/// and never freed individually. A [`Value`] holds a stable `*Matrix`, so
/// copying the value aliases the matrix (Pine assignment semantics).
/// `matrix.copy` allocates a new object; no handler frees a matrix.
pub const Matrix = struct {
    alloc: std.mem.Allocator,
    rows: usize = 0,
    cols: usize = 0,
    /// Row-major cells; invariant `cells.len == rows * cols`.
    cells: std.ArrayListUnmanaged(f64) = .empty,

    pub fn init(alloc: std.mem.Allocator) Matrix {
        return .{ .alloc = alloc };
    }

    /// Allocate an empty 0x0 matrix object in `alloc`.
    pub fn create(alloc: std.mem.Allocator) std.mem.Allocator.Error!*Matrix {
        const m = try alloc.create(Matrix);
        m.* = init(alloc);
        return m;
    }

    /// Allocate a `rows x cols` matrix filled with `default`. The caller must
    /// have checked [`cellCount`].
    pub fn createSized(
        alloc: std.mem.Allocator,
        rows: usize,
        cols: usize,
        default: f64,
    ) std.mem.Allocator.Error!*Matrix {
        const m = try create(alloc);
        m.rows = rows;
        m.cols = cols;
        try m.cells.appendNTimes(alloc, default, rows * cols);
        return m;
    }

    /// Checked `rows * cols`, or `null` when the product overflows `usize`
    /// or exceeds [`MAX_MATRIX_CELLS`].
    pub fn cellCount(rows: usize, cols: usize) ?usize {
        const n = std.math.mul(usize, rows, cols) catch return null;
        if (n > MAX_MATRIX_CELLS) return null;
        return n;
    }

    pub fn len(self: *const Matrix) usize {
        return self.cells.items.len;
    }

    pub fn get(self: *const Matrix, row: usize, col: usize) f64 {
        return self.cells.items[row * self.cols + col];
    }

    pub fn set(self: *Matrix, row: usize, col: usize, value: f64) void {
        self.cells.items[row * self.cols + col] = value;
    }

    /// Deep copy into `alloc` (PYNE `Matrix.copy`).
    pub fn copy(self: *const Matrix, alloc: std.mem.Allocator) std.mem.Allocator.Error!*Matrix {
        const m = try create(alloc);
        m.rows = self.rows;
        m.cols = self.cols;
        try m.cells.appendSlice(alloc, self.cells.items);
        return m;
    }
};

/// Structural equality for tests (`Value.eql`): same shape and same cells,
/// with NaN == NaN. PYNE's `Matrix` has no `__eq__`, so `equals` and
/// `pythonEquals` use identity; this is the test-side comparator.
fn matrixEql(a: *const Matrix, b: *const Matrix) bool {
    if (a.rows != b.rows or a.cols != b.cols) return false;
    for (a.cells.items, b.cells.items) |x, y| {
        if (std.math.isNan(x) and std.math.isNan(y)) continue;
        if (x != y) return false;
    }
    return true;
}

/// Structural equality for tests (`Value.eql`): Python `dict == dict`
/// semantics — order-insensitive, values compared with `pythonEquals`.
/// PYNE's `Map` itself has no `__eq__` (identity only), so `equals` and
/// `pythonEquals` both use identity; this is the test-side comparator.
fn mapEql(a: *const Map, b: *const Map) bool {
    if (a.entries.items.len != b.entries.items.len) return false;
    for (a.entries.items) |entry| {
        const other = b.get(entry.key) orelse return false;
        if (!pythonEquals(entry.value, other)) return false;
    }
    return true;
}

/// Pine map key. PYNE keys are Python dict keys; the engine supports the
/// Pine-typed subset plus `na`:
///
/// - `int` (and `bool`, folded to `0`/`1` as Python folds `bool` into `int`)
/// - integral `float`s in `i64` range fold into `.int`, so `1`, `1.0` and
///   `true` are the same key (Python dict behaviour)
/// - non-integral or out-of-range finite floats stay `.float`
/// - `string` (and `color`, whose bytes are the literal) compare by bytes
/// - `na` is a valid key of its own kind (`None` in PYNE)
///
/// Keys outside this set (tuples, arrays, maps, NaN floats) are rejected by
/// the `map.*` kernels with a diagnostic — PYNE raises `TypeError` for
/// unhashable keys; NaN keys in PYNE are reachable only by identity and are
/// rejected here instead.
pub const MapKey = union(enum) {
    none,
    int: i64,
    float: f64,
    string: []const u8,

    pub fn eql(a: MapKey, b: MapKey) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) {
            // Cross-tag is only legal between .int and integral .float.
            return switch (a) {
                .int => |i| switch (b) {
                    .float => |f| intEqlFloat(i, f),
                    else => false,
                },
                .float => |f| switch (b) {
                    .int => |i| intEqlFloat(i, f),
                    else => false,
                },
                else => false,
            };
        }
        return switch (a) {
            .none => true,
            .int => |i| i == b.int,
            .float => |f| f == b.float,
            .string => |s| std.mem.eql(u8, s, b.string),
        };
    }
};

fn intEqlFloat(i: i64, f: f64) bool {
    if (std.math.isNan(f) or std.math.isInf(f)) return false;
    const t = @trunc(f);
    if (t != f) return false;
    const lo: f64 = -9223372036854775808.0; // -2^63 exactly representable
    const hi: f64 = 9223372036854775808.0; // 2^63, exclusive
    if (f < lo or f >= hi) return false;
    return @as(i64, @intFromFloat(t)) == i;
}

/// Canonicalize a runtime value into a map key, or return `null` when the
/// value cannot key a map (tuple/array/map, NaN). Callers diagnose.
pub fn mapKeyFromValue(v: Value) ?MapKey {
    return switch (v) {
        .na => .none,
        .bool => |b| .{ .int = @intFromBool(b) },
        .int => |i| .{ .int = i },
        .float => |f| blk: {
            if (std.math.isNan(f)) return null;
            const lo: f64 = -9223372036854775808.0;
            const hi: f64 = 9223372036854775808.0;
            if (!std.math.isInf(f) and f >= lo and f < hi) {
                const t = @trunc(f);
                if (t == f) break :blk .{ .int = @intFromFloat(t) };
            }
            break :blk .{ .float = f };
        },
        .string => |s| .{ .string = s },
        .color => |s| .{ .string = s },
        else => null,
    };
}

/// Render a stored key back as a plain `Value` (for `map.keys`).
pub fn valueFromMapKey(key: MapKey) Value {
    return switch (key) {
        .none => .na,
        .int => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
    };
}

/// Mutable Pine map (PYNE `Map`, wrapping a Python `dict`).
///
/// Insertion-ordered: `put` on an existing key overwrites in place and keeps
/// the original position; `remove` shifts later entries down; a re-added
/// key moves to the back. `copy` is shallow (values are shared handles).
/// Lookup is a linear scan — Pine maps are small; PYNE's dict is O(1) but
/// order-identical.
///
/// # Ownership
///
/// Maps are allocated from the evaluator's **run** arena by `map.zig` and
/// never freed individually. String keys are duplicated into the map's own
/// allocator on insertion, so a key never dangles when its source value
/// lived in a shorter-lived arena. Copying a `Value` copies the handle.
pub const Map = struct {
    alloc: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(MapEntry) = .empty,

    pub fn init(alloc: std.mem.Allocator) Map {
        return .{ .alloc = alloc };
    }

    /// Allocate an empty map object in `alloc` (normally the run arena).
    pub fn create(alloc: std.mem.Allocator) std.mem.Allocator.Error!*Map {
        const m = try alloc.create(Map);
        m.* = init(alloc);
        return m;
    }

    /// Allocate a shallow copy of `self` in `alloc` (keys duplicated, value
    /// handles shared).
    pub fn cloneShallow(self: *const Map, alloc: std.mem.Allocator) std.mem.Allocator.Error!*Map {
        const m = try create(alloc);
        try m.entries.ensureTotalCapacity(alloc, self.entries.items.len);
        for (self.entries.items) |entry| {
            const key = switch (entry.key) {
                .string => |s| MapKey{ .string = try alloc.dupe(u8, s) },
                else => entry.key,
            };
            m.entries.appendAssumeCapacity(.{ .key = key, .value = entry.value });
        }
        return m;
    }

    pub fn len(self: *const Map) usize {
        return self.entries.items.len;
    }

    fn findIndex(self: *const Map, key: MapKey) ?usize {
        for (self.entries.items, 0..) |entry, i| {
            if (MapKey.eql(entry.key, key)) return i;
        }
        return null;
    }

    pub fn get(self: *const Map, key: MapKey) ?Value {
        const i = self.findIndex(key) orelse return null;
        return self.entries.items[i].value;
    }

    pub fn containsKey(self: *const Map, key: MapKey) bool {
        return self.findIndex(key) != null;
    }

    /// Insert or overwrite. Existing keys keep their position; new keys
    /// append. String keys are duplicated into the map's allocator.
    pub fn put(self: *Map, key: MapKey, value: Value) std.mem.Allocator.Error!void {
        if (self.findIndex(key)) |i| {
            self.entries.items[i].value = value;
            return;
        }
        const stored: MapKey = switch (key) {
            .string => |s| .{ .string = try self.alloc.dupe(u8, s) },
            else => key,
        };
        try self.entries.append(self.alloc, .{ .key = stored, .value = value });
    }

    /// Remove `key`, returning the prior value (or `null` when absent).
    pub fn remove(self: *Map, key: MapKey) ?Value {
        const i = self.findIndex(key) orelse return null;
        return self.entries.orderedRemove(i).value;
    }

    pub fn clear(self: *Map) void {
        self.entries.clearRetainingCapacity();
    }
};

pub const MapEntry = struct {
    key: MapKey,
    value: Value,
};

/// Numeric view of a value: bool participates as Python's int subclass,
/// but is tracked so remainder can reproduce PYNE's `math.fmod` branch.
pub const Number = union(enum) {
    int: i64,
    float: f64,
    bool: bool,

    fn asF64(self: Number) f64 {
        return switch (self) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            .bool => |b| if (b) 1.0 else 0.0,
        };
    }
};

/// Numeric view, or `null` for non-numeric values. Strict `na` and NaN are
/// numeric floats for arithmetic purposes (NaN is returned as `.float`).
pub fn asNumber(v: Value) ?Number {
    return switch (v) {
        .int => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .bool => |b| .{ .bool = b },
        else => null,
    };
}

fn numberEquals(a: Number, b: Number) bool {
    return switch (a) {
        .int => |x| switch (b) {
            .int => |y| x == y,
            .float => |y| @as(f64, @floatFromInt(x)) == y,
            .bool => |y| x == @as(i64, if (y) 1 else 0),
        },
        .float => |x| x == b.asF64(),
        .bool => |x| numberEquals(.{ .int = if (x) 1 else 0 }, b),
    };
}

/// Pine comparison result, or `null` when the comparison has no boolean
/// value (a strict-`na` operand or incompatible types). The evaluator maps
/// `null` to `false` for a chain, matching PYNE's `visit_Compare`.
pub fn compare(op: ast.CmpOp, a: Value, b: Value) ?bool {
    if (a.isStrictNa() or b.isStrictNa()) return null;
    if (asNumber(a)) |x| {
        if (asNumber(b)) |y| return numberCompare(op, x, y);
    }
    switch (a) {
        .string => |s| return stringCompare(op, s, b),
        .color => |s| return stringCompare(op, s, b),
        .tuple => |t| {
            const u = switch (b) {
                .tuple => |u| u,
                else => return null,
            };
            return switch (op) {
                .Eq => tupleEql(t, u),
                .NotEq => !tupleEql(t, u),
                else => null,
            };
        },
        .array => |arr| {
            const brr = switch (b) {
                .array => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => listEql(arr.itemsSlice(), brr.itemsSlice()),
                .NotEq => !listEql(arr.itemsSlice(), brr.itemsSlice()),
                else => null,
            };
        },
        .map => |m| {
            const other = switch (b) {
                .map => |x| x,
                else => return null,
            };
            // PYNE's `Map` defines no `__eq__`: equality is identity.
            return switch (op) {
                .Eq => m == other,
                .NotEq => m != other,
                else => null,
            };
        },
        .matrix => |m| {
            const other = switch (b) {
                .matrix => |x| x,
                else => return null,
            };
            // PYNE's `Matrix` defines no `__eq__`: equality is identity.
            return switch (op) {
                .Eq => m == other,
                .NotEq => m != other,
                else => null,
            };
        },
        .line => |m| {
            const other = switch (b) {
                .line => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => drawingEquals(m, other, .line),
                .NotEq => !drawingEquals(m, other, .line),
                else => null,
            };
        },
        .label => |m| {
            const other = switch (b) {
                .label => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => drawingEquals(m, other, .label),
                .NotEq => !drawingEquals(m, other, .label),
                else => null,
            };
        },
        .linefill => |m| {
            const other = switch (b) {
                .linefill => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => drawingEquals(m, other, .linefill),
                .NotEq => !drawingEquals(m, other, .linefill),
                else => null,
            };
        },
        .box => |m| {
            const other = switch (b) {
                .box => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => drawingEquals(m, other, .box),
                .NotEq => !drawingEquals(m, other, .box),
                else => null,
            };
        },
        .polyline => |m| {
            const other = switch (b) {
                .polyline => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => drawingEquals(m, other, .polyline),
                .NotEq => !drawingEquals(m, other, .polyline),
                else => null,
            };
        },
        .table => |m| {
            const other = switch (b) {
                .table => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => drawingEquals(m, other, .table),
                .NotEq => !drawingEquals(m, other, .table),
                else => null,
            };
        },
        .chart_point => |m| {
            const other = switch (b) {
                .chart_point => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => chartPointEquals(m, other),
                .NotEq => !chartPointEquals(m, other),
                else => null,
            };
        },
        .volume_row => |m| {
            const other = switch (b) {
                .volume_row => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => volumeRowEquals(m, other),
                .NotEq => !volumeRowEquals(m, other),
                else => null,
            };
        },
        .footprint => |m| {
            const other = switch (b) {
                .footprint => |x| x,
                else => return null,
            };
            return switch (op) {
                .Eq => footprintEquals(m, other),
                .NotEq => !footprintEquals(m, other),
                else => null,
            };
        },
        else => return null,
    }
}

fn stringCompare(op: ast.CmpOp, a: []const u8, b: Value) ?bool {
    const rhs = switch (b) {
        .string => |s| s,
        .color => |s| s,
        else => return null,
    };
    return switch (op) {
        .Eq => std.mem.eql(u8, a, rhs),
        .NotEq => !std.mem.eql(u8, a, rhs),
        .Lt => std.mem.order(u8, a, rhs) == .lt,
        .LtE => std.mem.order(u8, a, rhs) != .gt,
        .Gt => std.mem.order(u8, a, rhs) == .gt,
        .GtE => std.mem.order(u8, a, rhs) != .lt,
    };
}

fn numberCompare(op: ast.CmpOp, a: Number, b: Number) bool {
    // IEEE comparison for any float pair (NaN: all ordered compares false,
    // Eq false, NotEq true — Python's behaviour).
    if (a == .float or b == .float) {
        const x = a.asF64();
        const y = b.asF64();
        return switch (op) {
            .Eq => x == y,
            .NotEq => x != y,
            .Lt => x < y,
            .LtE => x <= y,
            .Gt => x > y,
            .GtE => x >= y,
        };
    }
    const x = switch (a) {
        .int => |i| i,
        .bool => |v| @as(i64, if (v) 1 else 0),
        else => unreachable,
    };
    const y = switch (b) {
        .int => |i| i,
        .bool => |v| @as(i64, if (v) 1 else 0),
        else => unreachable,
    };
    return switch (op) {
        .Eq => x == y,
        .NotEq => x != y,
        .Lt => x < y,
        .LtE => x <= y,
        .Gt => x > y,
        .GtE => x >= y,
    };
}

/// Arithmetic failure that must surface as a diagnostic, never a panic.
/// Python integers do not overflow; Zig `i64` does. The evaluator converts
/// this into `na` plus a span diagnostic (mirroring pyne-rust's `EvalError`).
pub const ArithError = error{Overflow};

/// Pine arithmetic (`+ - * / % & | ^ << >>`) with PYNE `na` rules.
///
/// - strict `na` operand → `.na`
/// - int/int stays int except `/` (always float, Python 3)
/// - int/float widens to float
/// - `/` or `%` by zero → `.na`; `%` with a NaN operand → `.na`
/// - `%` sign follows the dividend (C `fmod`, PYNE `_pine_mod`)
/// - integer overflow → [`ArithError.Overflow`] (caller diagnoses)
/// - bitwise/shift require int-ish operands; otherwise `.na`
/// - non-numeric `+` yields `.na`; soft string concat needs an allocator and
///   lives in [`binaryOpAlloc`].
pub fn binaryOp(op: ast.BinOpKind, a: Value, b: Value) ArithError!Value {
    if (a.isStrictNa() or b.isStrictNa()) return .na;
    const na = asNumber(a);
    const nb = asNumber(b);
    if (na != null and nb != null) {
        return numericOp(op, na.?, nb.?);
    }
    // No allocator here, so string concat / repetition cannot be built.
    return .na;
}

/// Pine binary op with PYNE's soft string coercion. This is the evaluator's
/// entry point; [`binaryOp`] remains the allocation-free numeric core.
///
/// PYNE (and `pyne-rust/src/eval/mod.rs` `soft_str` / `binop`):
/// - `+` concatenates when either side is a string or color; the other side
///   is stringified (int decimal, float Python repr, bool lowercase
///   `true`/`false`, color bytes). `na` propagates first.
/// - `*` repeats a string/color by an int or bool (either order); a negative
///   or zero count is empty, a float count is `na`.
/// - Any other non-numeric pairing stays `na` (PYNE maps `TypeError` to
///   `None`), so non-scalar operands such as tuples never concatenate.
pub fn binaryOpAlloc(
    alloc: std.mem.Allocator,
    op: ast.BinOpKind,
    a: Value,
    b: Value,
) (ArithError || std.mem.Allocator.Error)!Value {
    if (a.isStrictNa() or b.isStrictNa()) return .na;
    switch (op) {
        .Add => {
            if (isStringLike(a) or isStringLike(b)) {
                if (!isSoftScalar(a) or !isSoftScalar(b)) return .na;
                return .{ .string = try softConcat(alloc, a, b) };
            }
        },
        .Mult => {
            if (isStringLike(a) or isStringLike(b)) {
                if (try softRepeat(alloc, a, b)) |repeated| return repeated;
                return .na;
            }
        },
        else => {},
    }
    return binaryOp(op, a, b);
}

fn isStringLike(v: Value) bool {
    return switch (v) {
        .string, .color => true,
        else => false,
    };
}

/// Operand shapes PYNE can stringify for `+`: Python scalars plus colors.
/// Containers raise `TypeError` in PYNE, which surfaces as `na`.
fn isSoftScalar(v: Value) bool {
    return switch (v) {
        .int, .float, .bool, .string, .color => true,
        else => false,
    };
}

fn softConcat(alloc: std.mem.Allocator, a: Value, b: Value) std.mem.Allocator.Error![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try appendSoftText(&buf, alloc, a);
    try appendSoftText(&buf, alloc, b);
    return buf.toOwnedSlice(alloc);
}

fn appendSoftText(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    v: Value,
) std.mem.Allocator.Error!void {
    switch (v) {
        // Strict `na` is rejected before concat; NaN keeps Python's `nan`.
        .na => unreachable,
        .int => |i| try buf.print(alloc, "{d}", .{i}),
        .float => |f| ast_dump.pyReprFloat(buf, alloc, f) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        },
        .bool => |b| try buf.appendSlice(alloc, if (b) "true" else "false"),
        .string, .color => |s| try buf.appendSlice(alloc, s),
        else => unreachable,
    }
}

/// `'ab' * 3` / `3 * 'ab'`; null means the pairing is not a repeat (PYNE
/// `TypeError` → `na`), including a float count.
fn softRepeat(
    alloc: std.mem.Allocator,
    a: Value,
    b: Value,
) std.mem.Allocator.Error!?Value {
    if (repeatCount(b)) |count| {
        if (stringBytes(a)) |text| return .{ .string = try repeatText(alloc, text, count) };
    }
    if (repeatCount(a)) |count| {
        if (stringBytes(b)) |text| return .{ .string = try repeatText(alloc, text, count) };
    }
    return null;
}

fn stringBytes(v: Value) ?[]const u8 {
    return switch (v) {
        .string, .color => |s| s,
        else => null,
    };
}

fn repeatCount(v: Value) ?i64 {
    return switch (v) {
        .int => |i| i,
        .bool => |b| @intFromBool(b),
        else => null,
    };
}

fn repeatText(
    alloc: std.mem.Allocator,
    text: []const u8,
    count: i64,
) std.mem.Allocator.Error![]const u8 {
    if (count <= 0 or text.len == 0) return "";
    const n: usize = @intCast(count);
    const total = std.math.mul(usize, text.len, n) catch return error.OutOfMemory;
    const out = try alloc.alloc(u8, total);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        @memcpy(out[i * text.len ..][0..text.len], text);
    }
    return out;
}

fn numericOp(op: ast.BinOpKind, a: Number, b: Number) ArithError!Value {
    switch (op) {
        .Add, .Sub, .Mult => {
            if (a == .float or b == .float) {
                const x = a.asF64();
                const y = b.asF64();
                return .{ .float = switch (op) {
                    .Add => x + y,
                    .Sub => x - y,
                    .Mult => x * y,
                    else => unreachable,
                } };
            }
            const x = intOf(a);
            const y = intOf(b);
            const r = switch (op) {
                .Add => std.math.add(i64, x, y) catch return error.Overflow,
                .Sub => std.math.sub(i64, x, y) catch return error.Overflow,
                .Mult => std.math.mul(i64, x, y) catch return error.Overflow,
                else => unreachable,
            };
            return .{ .int = r };
        },
        .Div => {
            const y = b.asF64();
            if (y == 0.0) return .na;
            return .{ .float = a.asF64() / y };
        },
        .Mod => {
            // PYNE `_pine_mod`: zero or NaN → na; int pairs stay exact;
            // bool pairs fall through to math.fmod (float result).
            if (a == .float or b == .float) {
                const x = a.asF64();
                const y = b.asF64();
                if (y == 0.0 or std.math.isNan(x) or std.math.isNan(y)) return .na;
                const r = @rem(x, y);
                if (std.math.isNan(r)) return .na;
                return .{ .float = r };
            }
            if (a == .bool or b == .bool) {
                const x = a.asF64();
                const y = b.asF64();
                if (y == 0.0) return .na;
                return .{ .float = @rem(x, y) };
            }
            const x = intOf(a);
            const y = intOf(b);
            if (y == 0) return .na;
            // `minInt % -1` overflows in Zig; Python/Pine yield 0.
            if (y == -1) return .{ .int = 0 };
            return .{ .int = @rem(x, y) };
        },
        .BitAnd, .BitOr, .BitXor, .LShift, .RShift => {
            if (a == .float or b == .float) return .na;
            const x = intOf(a);
            const y = intOf(b);
            return switch (op) {
                .BitAnd => .{ .int = x & y },
                .BitOr => .{ .int = x | y },
                .BitXor => .{ .int = x ^ y },
                .LShift => if (y < 0) .na else .{ .int = std.math.shl(i64, x, y) },
                .RShift => if (y < 0) .na else .{ .int = std.math.shr(i64, x, y) },
                else => unreachable,
            };
        },
    }
}

fn intOf(n: Number) i64 {
    return switch (n) {
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => unreachable,
    };
}

/// Pine unary operators. `not na` is `na` (PYNE), not Python's `not None`.
/// `+`/`-` on `na` propagate; bool widens to int like Python.
pub fn unaryOp(op: ast.UnaryOpKind, a: Value) Value {
    if (a.isStrictNa()) return .na;
    switch (op) {
        .Not => return .{ .bool = !a.pythonTruthy() },
        .UAdd => return switch (a) {
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            .bool => |b| .{ .int = if (b) 1 else 0 },
            else => .na,
        },
        .USub => return switch (a) {
            .int => |i| if (i == std.math.minInt(i64)) .na else .{ .int = -i },
            .float => |f| .{ .float = -f },
            .bool => |b| .{ .int = if (b) -1 else 0 },
            else => .na,
        },
        .Invert => return switch (a) {
            .int => |i| .{ .int = ~i },
            .bool => |b| .{ .int = if (b) -2 else -1 },
            else => .na,
        },
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "value: strict na propagates through arithmetic; na != na" {
    try testing.expect(!Value.NA.equals(Value.NA));
    try testing.expect(!Value.NA.truthy());
    try testing.expect(Value.NA.isNa());
    try testing.expectEqual(Value.na, try binaryOp(.Add, .na, .{ .int = 1 }));
    try testing.expectEqual(Value.na, try binaryOp(.Mult, .{ .float = 2.0 }, .na));
}

test "value: division and remainder by zero are na, not exceptions" {
    try testing.expectEqual(Value.na, try binaryOp(.Div, .{ .int = 1 }, .{ .int = 0 }));
    try testing.expectEqual(Value.na, try binaryOp(.Mod, .{ .int = 1 }, .{ .int = 0 }));
    try testing.expectEqual(Value.na, try binaryOp(.Mod, .{ .float = std.math.nan(f64) }, .{ .int = 3 }));
    try testing.expectEqual(Value.na, try binaryOp(.Div, .{ .int = 0 }, .{ .int = 0 }));
}

test "value: int/float widening and Python-style division" {
    const add = try binaryOp(.Add, .{ .int = 2 }, .{ .int = 3 });
    try testing.expect(add == .int and add.int == 5);
    const mixed = try binaryOp(.Add, .{ .int = 2 }, .{ .float = 0.5 });
    try testing.expect(mixed == .float and mixed.float == 2.5);
    const div = try binaryOp(.Div, .{ .int = 7 }, .{ .int = 2 });
    try testing.expect(div == .float and div.float == 3.5);
}

test "value: remainder sign follows the dividend" {
    const a = try binaryOp(.Mod, .{ .int = -7 }, .{ .int = 3 });
    try testing.expect(a == .int and a.int == -1);
    const b = try binaryOp(.Mod, .{ .int = 7 }, .{ .int = -3 });
    try testing.expect(b == .int and b.int == 1);
}

test "value: NaN is na for predicates but IEEE for comparisons" {
    const nan: Value = .{ .float = std.math.nan(f64) };
    try testing.expect(nan.isNa());
    try testing.expect(!nan.truthy());
    try testing.expect(nan == .float and std.math.isNan(nan.float));
    // Strict na comparison has no boolean; NaN uses IEEE.
    try testing.expectEqual(@as(?bool, null), compare(.Eq, .na, .{ .int = 1 }));
    try testing.expectEqual(@as(?bool, false), compare(.Eq, nan, nan));
    try testing.expectEqual(@as(?bool, true), compare(.NotEq, nan, nan));
    try testing.expectEqual(@as(?bool, false), compare(.Lt, nan, .{ .int = 1 }));
}

test "value: equality cross-compares numerics and never equates na" {
    try testing.expect(Value.equals(.{ .int = 1 }, .{ .float = 1.0 }));
    try testing.expect(Value.equals(.{ .bool = true }, .{ .int = 1 }));
    try testing.expect(!Value.equals(.{ .int = 1 }, .{ .int = 2 }));
    try testing.expect(!Value.equals(.na, .na));
    try testing.expect(Value.equals(.{ .string = "a" }, .{ .color = "a" }));
}

test "value: integer overflow surfaces as an error, not a panic" {
    try testing.expectError(error.Overflow, binaryOp(.Add, .{ .int = std.math.maxInt(i64) }, .{ .int = 1 }));
    try testing.expectError(error.Overflow, binaryOp(.Mult, .{ .int = std.math.maxInt(i64) }, .{ .int = 2 }));
}

test "value: unary not follows Python truthiness but propagates strict na" {
    try testing.expectEqual(Value.na, unaryOp(.Not, .na));
    try testing.expectEqual(Value{ .bool = false }, unaryOp(.Not, .{ .bool = true }));
    try testing.expectEqual(Value{ .bool = false }, unaryOp(.Not, .{ .int = 1 }));
    // Python bool(nan) is true, so `not nan` is false.
    try testing.expectEqual(Value{ .bool = false }, unaryOp(.Not, .{ .float = std.math.nan(f64) }));
}

test "value: clone copies tuples into the destination allocator" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const items = try arena.allocator().alloc(Value, 2);
    items[0] = .{ .int = 1 };
    items[1] = .{ .string = "x" };
    const v: Value = .{ .tuple = items };
    const copy = try v.clone(arena.allocator());
    try testing.expect(copy == .tuple);
    try testing.expect(copy.tuple.ptr != v.tuple.ptr);
    try testing.expect(Value.eql(v, copy));
}
