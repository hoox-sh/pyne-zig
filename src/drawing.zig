// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E7a + E7b — `chart.point.*`, `line.*`, `label.*`, `box.*`, `polyline.*`,
//! `linefill.*` and `table.*` drawing objects.
//!
//! PYNE (`pynescript/ast/evaluator/builtins/drawing.py`) is the source of
//! truth. The 133 registry names implemented here are the exact PYNE 0.7.6
//! spellings: five `chart.point.*` factories, the 23 `line.*` names
//! (including `line.set_xloc` and the `line.fill` alias of `linefill.new`),
//! the 28 `label.*` names, the 31 `box.*` names, the 14 `polyline.*` names,
//! the 6 `linefill.*` names and the 26 `table.*` names.
//!
//! # Model
//!
//! - `line` / `label` / `linefill` / `box` / `polyline` / `table` are
//!   mutable, arena-owned records ([`value.DrawingRecord`]) exposed as typed
//!   handles ([`value.Value`]`.line` / `.label` / `.linefill` / `.box` /
//!   `.polyline` / `.table`). Copying a handle aliases the record, exactly
//!   like Pine assignment; `line.copy` / `label.copy` / `box.copy` /
//!   `polyline.copy` allocate an independent record.
//! - `chart.point` is an immutable `(time, index, price)` value
//!   ([`value.ChartPoint`]); `chart.point.copy` allocates a distinct object.
//! - Records are appended to [`eval.Context.drawings`] in creation order and
//!   surfaced as `EvalOutput.drawings`; there is **no rendering** and no host
//!   export. `line.all` / `label.all` / `box.all` / `polyline.all` /
//!   `table.all` / `linefill.all` return fresh mutable arrays of live
//!   (non-deleted) handles in creation order.
//! - Both surfaces share [`eval.dispatch`], so the interpreter and the IR run
//!   the same kernels against the same record store.
//!
//! # PYNE quirks preserved
//!
//! - `line.new` positional order is PYNE's handler order
//!   `(x1, y1, x2, y2, xloc, color, width, style, extend, force_overlay)`,
//!   not the TradingView v6 order (`…, xloc, extend, color, style, width`).
//!   Named arguments bind by name and are unaffected. This is the same
//!   PYNE-vs-reference divergence pyne-rust records.
//! - `chart.point.new` is PYNE's `(time, price)` form: it sets `time` and
//!   `price` and leaves `index` absent. A third positional argument is
//!   ignored. (`chart.point.now` supplies the current bar's index and time.)
//! - `line.set_xloc` only stores the second argument, matching PYNE's handler
//!   (the reference 4-argument `(id, x1, x2, xloc)` form is not interpreted).
//! - `line.copy` does not carry `force_overlay` (PYNE's copy constructor omits
//!   it); `label.copy` does.
//! - `label.set_size` updates both `size` and `text_size` and returns `na`;
//!   `label.set_text_size` updates only `text_size` and returns the label.
//! - A deleted handle remains readable/mutable: PYNE's `isinstance` checks
//!   still succeed, and only `*.all` filters deleted objects. pyne-rust errors
//!   on deleted handles instead; this port follows PYNE.
//!
//! # Deliberate divergences (see docs/port/PARITY.md)
//!
//! - **Unknown handles are hard errors**: a value that is not a live handle
//!   of the expected kind records one diagnostic per call site and returns
//!   `na`. PYNE silently no-ops setters/deletes and soft-returns `na`/`0`/`""`
//!   from getters. `chart.point.copy` keeps PYNE's soft empty-point result
//!   because PYNE defines a value for it.
//! - **No GC cap**: PYNE marks the oldest lines/labels deleted past
//!   `max_lines_count` / `max_labels_count`; this engine keeps every record.
//! - **No rendering/export**: records are the whole observable surface.
//! - `str(line)` / `str(label)` / `str(chart.point)` are compact engine
//!   placeholders, not PYNE's dataclass reprs.
//! - Non-string `xloc`/`yloc`/`style` values are stringified with Python
//!   `str()` where PYNE does (`line.new` xloc, `linefill` colour); label
//!   `xloc`/`yloc`/`style` use PYNE's `or` default for `na`/empty input.
//!
//! # Error policy
//!
//! Runtime failures are [`eval.EvalDiagnostic`] records plus `na`, never Zig
//! errors. Allocation failure remains [`eval.EvalError`].

const std = @import("std");
const ast_dump = @import("ast_dump.zig");
const eval = @import("eval.zig");
const value_mod = @import("value.zig");

const Value = value_mod.Value;
const CallSite = eval.CallSite;
const Context = eval.Context;
const DrawingKind = value_mod.DrawingKind;
const DrawingRecord = value_mod.DrawingRecord;
const LineData = value_mod.LineData;
const LabelData = value_mod.LabelData;
const LineFillData = value_mod.LineFillData;
const BoxData = value_mod.BoxData;
const PolylineData = value_mod.PolylineData;
const TableData = value_mod.TableData;
const TableCellData = value_mod.TableCellData;
const ChartPoint = value_mod.ChartPoint;

/// Exact PYNE 0.7.6 registry spellings implemented by E7a + E7b. The
/// inventory test, `builtins.registerAll` and the manifest use this list as
/// the single in-code inventory.
pub const registered_names = [_][]const u8{
    // chart.point.* (5)
    "chart.point.new",
    "chart.point.now",
    "chart.point.from_index",
    "chart.point.from_time",
    "chart.point.copy",
    // line.* (23)
    "line.new",
    "line.delete",
    "line.copy",
    "line.all",
    "line.get_x1",
    "line.get_x2",
    "line.get_y1",
    "line.get_y2",
    "line.get_price",
    "line.set_x1",
    "line.set_x2",
    "line.set_y1",
    "line.set_y2",
    "line.set_xy1",
    "line.set_xy2",
    "line.set_first_point",
    "line.set_second_point",
    "line.set_color",
    "line.set_style",
    "line.set_width",
    "line.set_extend",
    "line.set_xloc",
    "line.fill",
    // label.* (28)
    "label.new",
    "label.delete",
    "label.copy",
    "label.all",
    "label.get_x",
    "label.get_y",
    "label.get_text",
    "label.set_x",
    "label.set_y",
    "label.set_xy",
    "label.set_text",
    "label.set_color",
    "label.set_textcolor",
    "label.set_style",
    "label.set_size",
    "label.set_tooltip",
    "label.set_point",
    "label.set_text_font_family",
    "label.set_text_halign",
    "label.set_text_valign",
    "label.set_text_size",
    "label.set_text_formatting",
    "label.set_border_color",
    "label.set_border_width",
    "label.set_border_style",
    "label.set_xloc",
    "label.set_yloc",
    "label.set_textalign",
    // box.* (31)
    "box.new",
    "box.delete",
    "box.copy",
    "box.all",
    "box.get_left",
    "box.get_right",
    "box.get_top",
    "box.get_bottom",
    "box.set_left",
    "box.set_right",
    "box.set_top",
    "box.set_bottom",
    "box.set_lefttop",
    "box.set_rightbottom",
    "box.set_top_left_point",
    "box.set_bottom_right_point",
    "box.set_xloc",
    "box.set_closed",
    "box.set_bgcolor",
    "box.set_border_color",
    "box.set_border_width",
    "box.set_border_style",
    "box.set_extend",
    "box.set_text",
    "box.set_text_color",
    "box.set_text_font_family",
    "box.set_text_halign",
    "box.set_text_valign",
    "box.set_text_size",
    "box.set_text_formatting",
    "box.set_text_wrap",
    // polyline.* (14)
    "polyline.new",
    "polyline.delete",
    "polyline.copy",
    "polyline.all",
    "polyline.get_points",
    "polyline.set_points",
    "polyline.set_closed",
    "polyline.set_curved",
    "polyline.set_fill_color",
    "polyline.set_force_overlay",
    "polyline.set_line_color",
    "polyline.set_line_style",
    "polyline.set_line_width",
    "polyline.set_xloc",
    // linefill.* (6)
    "linefill.new",
    "linefill.delete",
    "linefill.all",
    "linefill.set_color",
    "linefill.get_line1",
    "linefill.get_line2",
    // table.* (26)
    "table.new",
    "table.delete",
    "table.all",
    "table.cell",
    "table.cell_get_text",
    "table.cell_set_text",
    "table.cell_set_text_color",
    "table.cell_set_bgcolor",
    "table.cell_set_border_color",
    "table.cell_set_border_width",
    "table.cell_set_width",
    "table.cell_set_height",
    "table.cell_set_text_halign",
    "table.cell_set_text_valign",
    "table.cell_set_text_size",
    "table.cell_set_text_font_family",
    "table.cell_set_text_formatting",
    "table.cell_set_tooltip",
    "table.clear",
    "table.merge_cells",
    "table.set_position",
    "table.set_bgcolor",
    "table.set_border_color",
    "table.set_border_width",
    "table.set_frame_color",
    "table.set_frame_width",
};

const Handler = *const fn (*Context, *const CallSite) eval.EvalError!Value;

const handlers = std.StaticStringMap(Handler).initComptime(.{
    .{ "chart.point.new", chartPointNew },
    .{ "chart.point.now", chartPointNow },
    .{ "chart.point.from_index", chartPointFromIndex },
    .{ "chart.point.from_time", chartPointFromTime },
    .{ "chart.point.copy", chartPointCopy },

    .{ "line.new", lineNew },
    .{ "line.delete", lineDelete },
    .{ "line.copy", lineCopy },
    .{ "line.all", lineAll },
    .{ "line.get_x1", lineGetX1 },
    .{ "line.get_x2", lineGetX2 },
    .{ "line.get_y1", lineGetY1 },
    .{ "line.get_y2", lineGetY2 },
    .{ "line.get_price", lineGetPrice },
    .{ "line.set_x1", lineSetX1 },
    .{ "line.set_x2", lineSetX2 },
    .{ "line.set_y1", lineSetY1 },
    .{ "line.set_y2", lineSetY2 },
    .{ "line.set_xy1", lineSetXy1 },
    .{ "line.set_xy2", lineSetXy2 },
    .{ "line.set_first_point", lineSetFirstPoint },
    .{ "line.set_second_point", lineSetSecondPoint },
    .{ "line.set_color", lineSetColor },
    .{ "line.set_style", lineSetStyle },
    .{ "line.set_width", lineSetWidth },
    .{ "line.set_extend", lineSetExtend },
    .{ "line.set_xloc", lineSetXloc },
    .{ "line.fill", lineFill },

    .{ "label.new", labelNew },
    .{ "label.delete", labelDelete },
    .{ "label.copy", labelCopy },
    .{ "label.all", labelAll },
    .{ "label.get_x", labelGetX },
    .{ "label.get_y", labelGetY },
    .{ "label.get_text", labelGetText },
    .{ "label.set_x", labelSetX },
    .{ "label.set_y", labelSetY },
    .{ "label.set_xy", labelSetXy },
    .{ "label.set_text", labelSetText },
    .{ "label.set_color", labelSetColor },
    .{ "label.set_textcolor", labelSetTextcolor },
    .{ "label.set_style", labelSetStyle },
    .{ "label.set_size", labelSetSize },
    .{ "label.set_tooltip", labelSetTooltip },
    .{ "label.set_point", labelSetPoint },
    .{ "label.set_text_font_family", labelSetTextFontFamily },
    .{ "label.set_text_halign", labelSetTextHalign },
    .{ "label.set_text_valign", labelSetTextValign },
    .{ "label.set_text_size", labelSetTextSize },
    .{ "label.set_text_formatting", labelSetTextFormatting },
    .{ "label.set_border_color", labelSetBorderColor },
    .{ "label.set_border_width", labelSetBorderWidth },
    .{ "label.set_border_style", labelSetBorderStyle },
    .{ "label.set_xloc", labelSetXloc },
    .{ "label.set_yloc", labelSetYloc },
    .{ "label.set_textalign", labelSetTextalign },

    .{ "box.new", boxNew },
    .{ "box.delete", boxDelete },
    .{ "box.copy", boxCopy },
    .{ "box.all", boxAll },
    .{ "box.get_left", boxGetLeft },
    .{ "box.get_right", boxGetRight },
    .{ "box.get_top", boxGetTop },
    .{ "box.get_bottom", boxGetBottom },
    .{ "box.set_left", boxSetLeft },
    .{ "box.set_right", boxSetRight },
    .{ "box.set_top", boxSetTop },
    .{ "box.set_bottom", boxSetBottom },
    .{ "box.set_lefttop", boxSetLefttop },
    .{ "box.set_rightbottom", boxSetRightbottom },
    .{ "box.set_top_left_point", boxSetTopLeftPoint },
    .{ "box.set_bottom_right_point", boxSetBottomRightPoint },
    .{ "box.set_xloc", boxSetXloc },
    .{ "box.set_closed", boxSetClosed },
    .{ "box.set_bgcolor", boxSetBgcolor },
    .{ "box.set_border_color", boxSetBorderColor },
    .{ "box.set_border_width", boxSetBorderWidth },
    .{ "box.set_border_style", boxSetBorderStyle },
    .{ "box.set_extend", boxSetExtend },
    .{ "box.set_text", boxSetText },
    .{ "box.set_text_color", boxSetTextColor },
    .{ "box.set_text_font_family", boxSetTextFontFamily },
    .{ "box.set_text_halign", boxSetTextHalign },
    .{ "box.set_text_valign", boxSetTextValign },
    .{ "box.set_text_size", boxSetTextSize },
    .{ "box.set_text_formatting", boxSetTextFormatting },
    .{ "box.set_text_wrap", boxSetTextWrap },

    .{ "polyline.new", polylineNew },
    .{ "polyline.delete", polylineDelete },
    .{ "polyline.copy", polylineCopy },
    .{ "polyline.all", polylineAll },
    .{ "polyline.get_points", polylineGetPoints },
    .{ "polyline.set_points", polylineSetPoints },
    .{ "polyline.set_closed", polylineSetClosed },
    .{ "polyline.set_curved", polylineSetCurved },
    .{ "polyline.set_fill_color", polylineSetFillColor },
    .{ "polyline.set_force_overlay", polylineSetForceOverlay },
    .{ "polyline.set_line_color", polylineSetLineColor },
    .{ "polyline.set_line_style", polylineSetLineStyle },
    .{ "polyline.set_line_width", polylineSetLineWidth },
    .{ "polyline.set_xloc", polylineSetXloc },

    .{ "linefill.new", lineFill },
    .{ "linefill.delete", linefillDelete },
    .{ "linefill.all", linefillAll },
    .{ "linefill.set_color", linefillSetColor },
    .{ "linefill.get_line1", linefillGetLine1 },
    .{ "linefill.get_line2", linefillGetLine2 },

    .{ "table.new", tableNew },
    .{ "table.delete", tableDelete },
    .{ "table.all", tableAll },
    .{ "table.cell", tableCell },
    .{ "table.cell_get_text", tableCellGetText },
    .{ "table.cell_set_text", tableCellSetText },
    .{ "table.cell_set_text_color", tableCellSetTextColor },
    .{ "table.cell_set_bgcolor", tableCellSetBgcolor },
    .{ "table.cell_set_border_color", tableCellSetBorderColor },
    .{ "table.cell_set_border_width", tableCellSetBorderWidth },
    .{ "table.cell_set_width", tableCellSetWidth },
    .{ "table.cell_set_height", tableCellSetHeight },
    .{ "table.cell_set_text_halign", tableCellSetTextHalign },
    .{ "table.cell_set_text_valign", tableCellSetTextValign },
    .{ "table.cell_set_text_size", tableCellSetTextSize },
    .{ "table.cell_set_text_font_family", tableCellSetTextFontFamily },
    .{ "table.cell_set_text_formatting", tableCellSetTextFormatting },
    .{ "table.cell_set_tooltip", tableCellSetTooltip },
    .{ "table.clear", tableClear },
    .{ "table.merge_cells", tableMergeCells },
    .{ "table.set_position", tableSetPosition },
    .{ "table.set_bgcolor", tableSetBgcolor },
    .{ "table.set_border_color", tableSetBorderColor },
    .{ "table.set_border_width", tableSetBorderWidth },
    .{ "table.set_frame_color", tableSetFrameColor },
    .{ "table.set_frame_width", tableSetFrameWidth },
});

/// Registry adapter: switch on the exact Pine name.
pub fn call(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const handler = handlers.get(call_site.name) orelse return .na;
    return handler(ctx, call_site);
}

// ---------------------------------------------------------------------------
// Argument helpers (PYNE's kw.get(name, args[index] if present else default))
// ---------------------------------------------------------------------------

fn namedArgOr(call_site: *const CallSite, name: []const u8, default: Value) Value {
    for (call_site.named) |n| {
        if (std.mem.eql(u8, n.name, name)) return n.value;
    }
    return default;
}

/// Named argument first, then positional slot, then `default`. This is
/// PYNE's `kw.get(name, args[index] if len(args) > index else default)`.
fn argOr(call_site: *const CallSite, index: usize, name: []const u8, default: Value) Value {
    if (name.len != 0) {
        for (call_site.named) |n| {
            if (std.mem.eql(u8, n.name, name)) return n.value;
        }
    }
    if (index < call_site.positional.len) return call_site.positional[index];
    return default;
}

fn stringLike(v: Value) ?[]const u8 {
    return switch (v) {
        .string, .color => |s| s,
        else => null,
    };
}

/// PYNE `str(x or default)` for enum-ish strings: string/color bytes,
/// otherwise (including `na` and the empty string) the default.
fn stringArgOr(v: Value, default: []const u8) []const u8 {
    if (stringLike(v)) |s| {
        if (s.len != 0) return s;
    }
    return default;
}

/// Python `str(v)` as a `.string` value, owned by the run arena.
fn pyStrValue(ctx: *Context, v: Value) eval.EvalError!Value {
    const alloc = ctx.runAlloc();
    return switch (v) {
        .na => .{ .string = "None" },
        .string, .color => |s| .{ .string = try alloc.dupe(u8, s) },
        .int => |i| .{ .string = try std.fmt.allocPrint(alloc, "{d}", .{i}) },
        .float => |f| .{ .string = try pyReprFloat(alloc, f) },
        .bool => |b| .{ .string = if (b) "True" else "False" },
        else => .{ .string = v.typeName() },
    };
}

/// PYNE `str(text or "")` for label text/tooltip: `na`, `0`, `false` and the
/// empty string become `""`; other scalars use Python `str`.
fn labelTextValue(ctx: *Context, v: Value) eval.EvalError!Value {
    const alloc = ctx.runAlloc();
    return switch (v) {
        .na => .{ .string = "" },
        .string, .color => |s| .{ .string = try alloc.dupe(u8, s) },
        .int => |i| .{ .string = if (i == 0) "" else try std.fmt.allocPrint(alloc, "{d}", .{i}) },
        .float => |f| .{ .string = if (f == 0.0) "" else try pyReprFloat(alloc, f) },
        .bool => |b| .{ .string = if (b) "True" else "" },
        else => .{ .string = "" },
    };
}

fn pyReprFloat(alloc: std.mem.Allocator, f: f64) eval.EvalError![]const u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    ast_dump.pyReprFloat(&buf, alloc, f) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.OutOfMemory,
    };
    return buf.toOwnedSlice(alloc);
}

/// Python `float(v)` for drawing coordinates, or `null` for `na`/non-numeric.
/// NaN and infinities pass through (PYNE's `_export_num` only rejects `None`
/// and failed conversions).
fn exportNum(v: Value) ?f64 {
    return switch (v) {
        .na => null,
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .bool => |b| if (b) 1.0 else 0.0,
        .string, .color => |s| parsePythonFloat(s),
        else => null,
    };
}

/// PYNE `_export_num` as a value: `na` stays `na`, bools become ints, numeric
/// strings become floats, and everything else is `na`.
fn exportNumValue(v: Value) Value {
    return switch (v) {
        .na => .na,
        .int => v,
        .float => v,
        .bool => |b| .{ .int = if (b) 1 else 0 },
        .string, .color => |s| if (parsePythonFloat(s)) |f| .{ .float = f } else .na,
        else => .na,
    };
}

fn parsePythonFloat(raw: []const u8) ?f64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(s, "inf") or std.ascii.eqlIgnoreCase(s, "+inf") or
        std.ascii.eqlIgnoreCase(s, "infinity") or std.ascii.eqlIgnoreCase(s, "+infinity"))
        return std.math.inf(f64);
    if (std.ascii.eqlIgnoreCase(s, "-inf") or std.ascii.eqlIgnoreCase(s, "-infinity"))
        return -std.math.inf(f64);
    if (std.ascii.eqlIgnoreCase(s, "nan") or std.ascii.eqlIgnoreCase(s, "+nan") or
        std.ascii.eqlIgnoreCase(s, "-nan"))
        return std.math.nan(f64);
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == '_') continue;
        if (n == buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    return std.fmt.parseFloat(f64, buf[0..n]) catch null;
}

/// Python `int(v)` for `chart.point.from_index`: ints/bools/floats truncate,
/// integer strings parse (whitespace, sign and underscores accepted), and
/// `na`/NaN/non-integer strings fail.
fn toIndex(v: Value) ?i64 {
    return switch (v) {
        .na => null,
        .int => |i| i,
        .bool => |b| if (b) 1 else 0,
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) break :blk null;
            const t = @trunc(f);
            const lo: f64 = -9223372036854775808.0;
            const hi: f64 = 9223372036854775808.0;
            if (t < lo or t >= hi) break :blk null;
            break :blk @as(i64, @intFromFloat(t));
        },
        .string, .color => |s| parsePythonInt(s),
        else => null,
    };
}

fn parsePythonInt(raw: []const u8) ?i64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    var i: usize = 0;
    var negative = false;
    if (s[i] == '+' or s[i] == '-') {
        negative = s[i] == '-';
        i += 1;
        if (i == s.len) return null;
    }
    var value: i64 = 0;
    var saw_digit = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_') continue;
        if (c < '0' or c > '9') return null;
        saw_digit = true;
        const digit: i64 = c - '0';
        value = std.math.mul(i64, value, 10) catch return null;
        value = std.math.add(i64, value, digit) catch return null;
    }
    if (!saw_digit) return null;
    if (negative) {
        if (value == std.math.minInt(i64)) return null;
        value = -value;
    }
    return value;
}

// ---------------------------------------------------------------------------
// Record construction / lookup
// ---------------------------------------------------------------------------

fn touch(ctx: *Context, rec: *DrawingRecord) void {
    rec.updated_bar = ctx.bar_index;
}

fn newPoint(
    ctx: *Context,
    time: Value,
    index: ?i64,
    price: f64,
) eval.EvalError!Value {
    const p = try ctx.runAlloc().create(ChartPoint);
    p.* = .{
        .time = try ctx.ownValue(time),
        .index = index,
        .price = price,
    };
    return .{ .chart_point = p };
}

fn coordFromPoint(p: *const ChartPoint) struct { x: Value, y: Value } {
    const x: Value = if (p.index) |i|
        .{ .int = i }
    else if (!p.time.isStrictNa())
        p.time
    else
        .{ .int = 0 };
    return .{ .x = x, .y = .{ .float = p.price } };
}

fn expectLine(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*DrawingRecord {
    switch (v) {
        .line => |rec| {
            if (rec.kind == .line) return rec;
        },
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a line handle, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

fn expectLabel(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*DrawingRecord {
    switch (v) {
        .label => |rec| {
            if (rec.kind == .label) return rec;
        },
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a label handle, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

fn expectPoint(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*ChartPoint {
    return switch (v) {
        .chart_point => |p| p,
        else => blk: {
            try ctx.addCallDiagnostic(
                call_site,
                "`{s}` expects a chart.point, got {s}",
                .{ call_site.name, v.typeName() },
            );
            break :blk null;
        },
    };
}

fn newLine(ctx: *Context, data: LineData) eval.EvalError!Value {
    const rec = try ctx.addDrawingRecord(.{ .kind = .line, .line = data });
    return .{ .line = rec };
}

fn newLabel(ctx: *Context, data: LabelData) eval.EvalError!Value {
    const rec = try ctx.addDrawingRecord(.{ .kind = .label, .label = data });
    return .{ .label = rec };
}

fn newLineFill(ctx: *Context, data: LineFillData) eval.EvalError!Value {
    const rec = try ctx.addDrawingRecord(.{ .kind = .linefill, .linefill = data });
    return .{ .linefill = rec };
}

fn newBox(ctx: *Context, data: BoxData) eval.EvalError!Value {
    const rec = try ctx.addDrawingRecord(.{ .kind = .box, .box = data });
    return .{ .box = rec };
}

fn newPolyline(ctx: *Context, data: PolylineData) eval.EvalError!Value {
    const rec = try ctx.addDrawingRecord(.{ .kind = .polyline, .polyline = data });
    return .{ .polyline = rec };
}

fn newTable(ctx: *Context, data: TableData) eval.EvalError!Value {
    const rec = try ctx.addDrawingRecord(.{ .kind = .table, .table = data });
    return .{ .table = rec };
}

fn expectBox(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*DrawingRecord {
    switch (v) {
        .box => |rec| {
            if (rec.kind == .box) return rec;
        },
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a box handle, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

fn expectPolyline(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*DrawingRecord {
    switch (v) {
        .polyline => |rec| {
            if (rec.kind == .polyline) return rec;
        },
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a polyline handle, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

fn expectTable(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*DrawingRecord {
    switch (v) {
        .table => |rec| {
            if (rec.kind == .table) return rec;
        },
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a table handle, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

fn expectLineFill(ctx: *Context, call_site: *const CallSite, v: Value) eval.EvalError!?*DrawingRecord {
    switch (v) {
        .linefill => |rec| {
            if (rec.kind == .linefill) return rec;
        },
        else => {},
    }
    try ctx.addCallDiagnostic(
        call_site,
        "`{s}` expects a linefill handle, got {s}",
        .{ call_site.name, v.typeName() },
    );
    return null;
}

/// PYNE `str(v) if v is not None else default` for constructor string
/// fields: `na` (Python's `None`) maps to `default`, everything else uses
/// Python `str`.
fn pyStrOr(ctx: *Context, v: Value, default: []const u8) eval.EvalError!Value {
    if (v.isStrictNa()) return .{ .string = default };
    return pyStrValue(ctx, v);
}

/// Python `str.replace(old, "")` everywhere — PYNE's `replace` is global,
/// not a prefix strip.
fn stripAllAlloc(alloc: std.mem.Allocator, s: []const u8, needle: []const u8) std.mem.Allocator.Error![]const u8 {
    if (needle.len == 0 or std.mem.indexOf(u8, s, needle) == null) return alloc.dupe(u8, s);
    var out = std.ArrayListUnmanaged(u8).empty;
    var i: usize = 0;
    while (i < s.len) {
        if (i + needle.len <= s.len and std.mem.eql(u8, s[i .. i + needle.len], needle)) {
            i += needle.len;
            continue;
        }
        try out.append(alloc, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// PYNE `xloc or default`: falsy values (`na`, `0`, `0.0`, `false`, `""`)
/// fall back to the default, everything else keeps its `str` form.
fn xlocValue(ctx: *Context, v: Value, default: []const u8, strip: []const u8) eval.EvalError!Value {
    if (!v.pythonTruthy()) return .{ .string = default };
    const s = try pyStrValue(ctx, v);
    return .{ .string = try stripAllAlloc(ctx.runAlloc(), s.string, strip) };
}

/// Python `bool(v)` for constructor/setter booleans.
fn boolArg(v: Value) Value {
    return .{ .bool = v.pythonTruthy() };
}

/// Int coercion for table coordinates: `na`/non-numeric -> null (caller
/// decides the fallback); floats truncate toward zero like Python `int()`.
const CellCoord = i64;

fn cellCoord(v: Value) ?CellCoord {
    return toIndex(v);
}

/// Coerce with the `table.cell` fallback: bad coordinates become `0`,
/// exactly like PYNE's `except (TypeError, ValueError): col_i, row_i = 0, 0`.
fn cellCoordOrZero(v: Value) CellCoord {
    return toIndex(v) orelse 0;
}

/// PYNE `point.index if point.index is not None else (point.time or 0)`.
fn pointXValue(p: *const ChartPoint) Value {
    if (p.index) |i| return .{ .int = i };
    if (p.time.pythonTruthy()) return p.time;
    return .{ .int = 0 };
}

/// Shallow-copy an existing points slice (polyline.copy): the handle values
/// are copied by value, the backing store is fresh.
fn copyPointsSlice(ctx: *Context, items: []const Value) eval.EvalError![]Value {
    const out = try ctx.runAlloc().alloc(Value, items.len);
    @memcpy(out, items);
    return out;
}

/// Copy the (non-`na`) point values out of an array value. PYNE does
/// `list(points)` (a shallow copy) and drops `None` entries.
fn pointsSlice(ctx: *Context, v: Value) eval.EvalError![]Value {
    const arr = switch (v) {
        .array => |a| a,
        else => return ctx.runAlloc().alloc(Value, 0),
    };
    var out = std.ArrayListUnmanaged(Value).empty;
    for (arr.itemsSlice()) |item| {
        if (item.isStrictNa()) continue;
        try out.append(ctx.runAlloc(), item);
    }
    return out.toOwnedSlice(ctx.runAlloc());
}

/// Live handles of one kind in creation order, as a fresh mutable array.
fn liveArray(ctx: *Context, kind: DrawingKind) eval.EvalError!Value {
    const arr = try value_mod.Array.create(ctx.runAlloc());
    for (ctx.drawings.items) |rec| {
        if (rec.kind != kind or rec.deleted) continue;
        try arr.append(switch (kind) {
            .line => .{ .line = rec },
            .label => .{ .label = rec },
            .linefill => .{ .linefill = rec },
            .box => .{ .box = rec },
            .polyline => .{ .polyline = rec },
            .table => .{ .table = rec },
        });
    }
    return .{ .array = arr };
}

// ---------------------------------------------------------------------------
// chart.point.*
// ---------------------------------------------------------------------------

fn chartPointNew(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const time = argOr(call_site, 0, "time", .na);
    const price = exportNum(argOr(call_site, 1, "price", .{ .float = 0.0 })) orelse return .na;
    return newPoint(ctx, time, null, price);
}

fn chartPointNow(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const price = exportNum(argOr(call_site, 0, "price", .{ .float = 0.0 })) orelse return .na;
    return newPoint(ctx, .{ .int = ctx.bar.time }, ctx.bar_index, price);
}

fn chartPointFromIndex(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const index_value = argOr(call_site, 0, "index", .{ .int = 0 });
    const price = exportNum(argOr(call_site, 1, "price", .{ .float = 0.0 })) orelse return .na;
    if (index_value.isStrictNa()) return .na;
    const index = toIndex(index_value) orelse return .na;
    return newPoint(ctx, .na, index, price);
}

fn chartPointFromTime(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const time = argOr(call_site, 0, "time", .na);
    const price = exportNum(argOr(call_site, 1, "price", .{ .float = 0.0 })) orelse return .na;
    return newPoint(ctx, time, null, price);
}

fn chartPointCopy(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const v = tableArg(call_site);
    return switch (v) {
        // PYNE returns a fresh ChartPoint with the same fields.
        .chart_point => |p| newPoint(ctx, p.time, p.index, p.price),
        // PYNE returns `ChartPoint()` (all fields unset, price 0.0) for a
        // non-point. This is a defined value, not a handle operation, so the
        // hard-error rule does not apply.
        else => newPoint(ctx, .na, null, 0.0),
    };
}

// ---------------------------------------------------------------------------
// line.*
// ---------------------------------------------------------------------------

fn lineNew(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const x1 = argOr(call_site, 0, "x1", .{ .int = 0 });
    const y1 = argOr(call_site, 1, "y1", .{ .float = 0.0 });
    const x2 = argOr(call_site, 2, "x2", .{ .int = 0 });
    const y2 = argOr(call_site, 3, "y2", .{ .float = 0.0 });
    var xloc = argOr(call_site, 4, "xloc", .{ .string = "bar_index" });
    var color = argOr(call_site, 5, "color", .{ .color = "#000000" });
    const width = argOr(call_site, 6, "width", .{ .int = 1 });
    const style = argOr(call_site, 7, "style", .{ .string = "solid" });
    const extend = argOr(call_site, 8, "extend", .{ .string = "none" });
    const force_overlay = argOr(call_site, 9, "force_overlay", .{ .bool = false });

    // PYNE's defensive path: a colour that landed in xloc is moved to colour.
    if (stringLike(xloc)) |s| {
        if (s.len != 0 and (s[0] == '#' or std.mem.startsWith(u8, s, "rgb"))) {
            color = xloc;
            xloc = .{ .string = "bar_index" };
        }
    }

    return newLine(ctx, .{
        .x1 = x1,
        .y1 = y1,
        .x2 = x2,
        .y2 = y2,
        .xloc = try pyStrValue(ctx, xloc),
        .color = color,
        .width = width,
        .style = style,
        .extend = extend,
        .force_overlay = force_overlay.pythonTruthy(),
    });
}

fn lineDelete(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    rec.deleted = true;
    touch(ctx, rec);
    return .na;
}

fn lineCopy(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const src = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    var data = src.line;
    // PYNE's copy constructor omits force_overlay (defaults to false).
    data.force_overlay = false;
    return newLine(ctx, data);
}

fn lineAll(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    _ = call_site;
    return liveArray(ctx, .line);
}

fn lineGetX1(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    return exportNumValue(rec.line.x1);
}

fn lineGetX2(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    return exportNumValue(rec.line.x2);
}

fn lineGetY1(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    return exportNumValue(rec.line.y1);
}

fn lineGetY2(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    return exportNumValue(rec.line.y2);
}

fn lineGetPrice(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    const xv = exportNum(argOr(call_site, 1, "x", .na)) orelse return .na;
    const x1 = exportNum(rec.line.x1) orelse return .na;
    const x2 = exportNum(rec.line.x2) orelse return .na;
    const y1 = exportNum(rec.line.y1) orelse return .na;
    const y2 = exportNum(rec.line.y2) orelse return .na;
    if (x1 == x2) return .{ .float = y1 };
    const t = (xv - x1) / (x2 - x1);
    return .{ .float = y1 + t * (y2 - y1) };
}

fn lineSetX1(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "x1")) rec.line.x1 = try ctx.ownValue(call_site.arg(1, "x1"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetX2(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "x2")) rec.line.x2 = try ctx.ownValue(call_site.arg(1, "x2"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetY1(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "y1")) rec.line.y1 = try ctx.ownValue(call_site.arg(1, "y1"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetY2(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "y2")) rec.line.y2 = try ctx.ownValue(call_site.arg(1, "y2"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetXy1(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "x") and call_site.hasArg(2, "y")) {
        rec.line.x1 = try ctx.ownValue(call_site.arg(1, "x"));
        rec.line.y1 = try ctx.ownValue(call_site.arg(2, "y"));
        touch(ctx, rec);
    }
    return .na;
}

fn lineSetXy2(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "x") and call_site.hasArg(2, "y")) {
        rec.line.x2 = try ctx.ownValue(call_site.arg(1, "x"));
        rec.line.y2 = try ctx.ownValue(call_site.arg(2, "y"));
        touch(ctx, rec);
    }
    return .na;
}

fn lineSetFirstPoint(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    const point = try expectPoint(ctx, call_site, argOr(call_site, 1, "point", .na)) orelse return .na;
    const coord = coordFromPoint(point);
    rec.line.x1 = try ctx.ownValue(coord.x);
    rec.line.y1 = coord.y;
    touch(ctx, rec);
    return .na;
}

fn lineSetSecondPoint(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    const point = try expectPoint(ctx, call_site, argOr(call_site, 1, "point", .na)) orelse return .na;
    const coord = coordFromPoint(point);
    rec.line.x2 = try ctx.ownValue(coord.x);
    rec.line.y2 = coord.y;
    touch(ctx, rec);
    return .na;
}

fn lineSetColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "color")) rec.line.color = try ctx.ownValue(call_site.arg(1, "color"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetStyle(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "style")) rec.line.style = try ctx.ownValue(call_site.arg(1, "style"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "width")) rec.line.width = try ctx.ownValue(call_site.arg(1, "width"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetExtend(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "extend")) rec.line.extend = try ctx.ownValue(call_site.arg(1, "extend"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineSetXloc(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLine(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE only stores the second argument (its `line.set_xloc` handler).
    if (call_site.hasArg(1, "xloc")) rec.line.xloc = try ctx.ownValue(call_site.arg(1, "xloc"));
    touch(ctx, rec);
    return .{ .line = rec };
}

fn lineFill(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const line1 = try expectLine(ctx, call_site, argOr(call_site, 0, "line1", .na)) orelse return .na;
    const line2 = try expectLine(ctx, call_site, argOr(call_site, 1, "line2", .na)) orelse return .na;
    const color = try pyStrValue(ctx, argOr(call_site, 2, "color", .{ .string = "rgba(0,0,0,0)" }));
    return newLineFill(ctx, .{ .line1 = line1, .line2 = line2, .color = color });
}

// ---------------------------------------------------------------------------
// label.*
// ---------------------------------------------------------------------------

fn labelNew(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const point_kw = namedArgOr(call_site, "point", .na);
    const pos_point: ?*ChartPoint = if (call_site.positional.len > 0 and call_site.positional[0] == .chart_point)
        call_site.positional[0].chart_point
    else
        null;

    var data = LabelData{};

    if (point_kw == .chart_point) {
        // Keyword point form: label.new(point=..., text=..., ...)
        const coord = coordFromPoint(point_kw.chart_point);
        data.x = coord.x;
        data.y = coord.y;
        data.text = try labelTextValue(ctx, argOr(call_site, 0, "text", .{ .string = "" }));
        data.xloc = .{ .string = stringArgOr(namedArgOr(call_site, "xloc", .{ .string = "bar_index" }), "bar_index") };
        data.yloc = .{ .string = stringArgOr(namedArgOr(call_site, "yloc", .{ .string = "price" }), "price") };
        data.color = namedArgOr(call_site, "color", .{ .color = "#000000" });
        data.textcolor = namedArgOr(call_site, "textcolor", .{ .color = "#000000" });
        data.text_font_family = namedArgOr(call_site, "text_font_family", .{ .string = "default" });
        data.text_halign = namedArgOr(
            call_site,
            "textalign",
            namedArgOr(call_site, "text_halign", .{ .string = "center" }),
        );
        data.text_valign = namedArgOr(call_site, "text_valign", .{ .string = "center" });
        data.text_size = namedArgOr(
            call_site,
            "size",
            namedArgOr(call_site, "text_size", .{ .string = "auto" }),
        );
        data.size = data.text_size;
        data.text_formatting = namedArgOr(call_site, "text_formatting", .{ .string = "" });
        data.tooltip = try labelTextValue(ctx, namedArgOr(call_site, "tooltip", .{ .string = "" }));
        data.style = .{ .string = stringArgOr(namedArgOr(call_site, "style", .{ .string = "label_center" }), "label_center") };
        data.force_overlay = namedArgOr(call_site, "force_overlay", .{ .bool = false }).pythonTruthy();
    } else if (pos_point) |p| {
        // Positional point form: label.new(point, text, xloc, yloc, color,
        // style, textcolor, size, textalign, tooltip, force_overlay, font).
        const coord = coordFromPoint(p);
        data.x = coord.x;
        data.y = coord.y;
        data.text = try labelTextValue(ctx, argOr(call_site, 1, "text", .{ .string = "" }));
        data.xloc = .{ .string = stringArgOr(argOr(call_site, 2, "xloc", .{ .string = "bar_index" }), "bar_index") };
        data.yloc = .{ .string = stringArgOr(argOr(call_site, 3, "yloc", .{ .string = "price" }), "price") };
        data.color = argOr(call_site, 4, "color", .{ .color = "#000000" });
        data.style = .{ .string = stringArgOr(argOr(call_site, 5, "style", .{ .string = "label_center" }), "label_center") };
        data.textcolor = argOr(call_site, 6, "textcolor", .{ .color = "#000000" });
        data.text_size = argOr(
            call_site,
            7,
            "size",
            argOr(call_site, 7, "text_size", .{ .string = "auto" }),
        );
        data.size = data.text_size;
        data.text_halign = argOr(
            call_site,
            8,
            "textalign",
            argOr(call_site, 8, "text_halign", .{ .string = "center" }),
        );
        data.tooltip = try labelTextValue(ctx, argOr(call_site, 9, "tooltip", .{ .string = "" }));
        data.force_overlay = argOr(call_site, 10, "force_overlay", .{ .bool = false }).pythonTruthy();
        data.text_font_family = argOr(call_site, 11, "text_font_family", .{ .string = "default" });
        data.text_valign = .{ .string = "center" };
        data.text_formatting = .{ .string = "" };
    } else {
        // Classic form: label.new(x, y, text, xloc, yloc, color, textcolor,
        // text_font_family, text_halign, text_valign, text_size,
        // text_formatting, tooltip, style, force_overlay).
        data.x = argOr(call_site, 0, "x", .{ .int = 0 });
        data.y = argOr(call_site, 1, "y", .{ .float = 0.0 });
        data.text = try labelTextValue(ctx, argOr(call_site, 2, "text", .{ .string = "" }));
        data.xloc = .{ .string = stringArgOr(argOr(call_site, 3, "xloc", .{ .string = "bar_index" }), "bar_index") };
        data.yloc = .{ .string = stringArgOr(argOr(call_site, 4, "yloc", .{ .string = "price" }), "price") };
        data.color = argOr(call_site, 5, "color", .{ .color = "#000000" });
        data.textcolor = argOr(call_site, 6, "textcolor", .{ .color = "#000000" });
        data.text_font_family = argOr(call_site, 7, "text_font_family", .{ .string = "default" });
        data.text_halign = argOr(call_site, 8, "text_halign", .{ .string = "center" });
        data.text_valign = argOr(call_site, 9, "text_valign", .{ .string = "center" });
        data.text_size = argOr(
            call_site,
            10,
            "text_size",
            argOr(call_site, 10, "size", .{ .string = "auto" }),
        );
        data.size = data.text_size;
        data.text_formatting = argOr(call_site, 11, "text_formatting", .{ .string = "" });
        data.tooltip = try labelTextValue(ctx, argOr(call_site, 12, "tooltip", .{ .string = "" }));
        data.style = .{ .string = stringArgOr(argOr(call_site, 13, "style", .{ .string = "label_center" }), "label_center") };
        data.force_overlay = argOr(call_site, 14, "force_overlay", .{ .bool = false }).pythonTruthy();
    }

    return newLabel(ctx, data);
}

fn labelDelete(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    rec.deleted = true;
    touch(ctx, rec);
    return .na;
}

fn labelCopy(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const src = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    return newLabel(ctx, src.label);
}

fn labelAll(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    _ = call_site;
    return liveArray(ctx, .label);
}

fn labelGetX(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    const x = rec.label.x;
    if (x == .chart_point) {
        const p = x.chart_point;
        if (p.index) |i| return .{ .int = i };
        if (!p.time.isStrictNa()) return p.time;
        return .{ .int = 0 };
    }
    return x;
}

fn labelGetY(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    const y = rec.label.y;
    if (y == .chart_point) return .{ .float = y.chart_point.price };
    return y;
}

fn labelGetText(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    return rec.label.text;
}

fn labelSetX(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "x")) rec.label.x = try ctx.ownValue(call_site.arg(1, "x"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetY(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "y")) rec.label.y = try ctx.ownValue(call_site.arg(1, "y"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetXy(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "x")) rec.label.x = try ctx.ownValue(call_site.arg(1, "x"));
    if (call_site.hasArg(2, "y")) rec.label.y = try ctx.ownValue(call_site.arg(2, "y"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetText(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text")) rec.label.text = try ctx.ownValue(call_site.arg(1, "text"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "color")) rec.label.color = try ctx.ownValue(call_site.arg(1, "color"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetTextcolor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "color")) rec.label.textcolor = try ctx.ownValue(call_site.arg(1, "color"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetStyle(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "style")) rec.label.style = try ctx.ownValue(call_site.arg(1, "style"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetSize(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "size")) {
        const size = try ctx.ownValue(call_site.arg(1, "size"));
        rec.label.size = size;
        rec.label.text_size = size;
        touch(ctx, rec);
    }
    return .na;
}

fn labelSetTooltip(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "tooltip")) rec.label.tooltip = try ctx.ownValue(call_site.arg(1, "tooltip"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetPoint(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    const point = try expectPoint(ctx, call_site, argOr(call_site, 1, "point", .na)) orelse return .na;
    const coord = coordFromPoint(point);
    rec.label.x = try ctx.ownValue(coord.x);
    rec.label.y = coord.y;
    touch(ctx, rec);
    return .na;
}

fn labelSetTextFontFamily(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "font_family"))
        rec.label.text_font_family = try ctx.ownValue(call_site.arg(1, "font_family"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetTextHalign(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "halign"))
        rec.label.text_halign = try ctx.ownValue(call_site.arg(1, "halign"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetTextValign(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "valign"))
        rec.label.text_valign = try ctx.ownValue(call_site.arg(1, "valign"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetTextSize(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "size")) rec.label.text_size = try ctx.ownValue(call_site.arg(1, "size"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetTextFormatting(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "formatting"))
        rec.label.text_formatting = try ctx.ownValue(call_site.arg(1, "formatting"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetBorderColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "color"))
        rec.label.border_color = try ctx.ownValue(call_site.arg(1, "color"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetBorderWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "width"))
        rec.label.border_width = try ctx.ownValue(call_site.arg(1, "width"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetBorderStyle(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "style"))
        rec.label.border_style = try ctx.ownValue(call_site.arg(1, "style"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetXloc(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "xloc")) rec.label.xloc = try ctx.ownValue(call_site.arg(1, "xloc"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetYloc(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "yloc")) rec.label.yloc = try ctx.ownValue(call_site.arg(1, "yloc"));
    touch(ctx, rec);
    return .{ .label = rec };
}

fn labelSetTextalign(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLabel(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "textalign"))
        rec.label.text_halign = try pyStrValue(ctx, call_site.arg(1, "textalign"));
    touch(ctx, rec);
    return .na;
}

// ---------------------------------------------------------------------------
// box.*
// ---------------------------------------------------------------------------

fn boxNew(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const left = argOr(call_site, 0, "left", .{ .int = 0 });
    const top = argOr(call_site, 1, "top", .{ .float = 0.0 });
    const right = argOr(call_site, 2, "right", .{ .int = 0 });
    const bottom = argOr(call_site, 3, "bottom", .{ .float = 0.0 });
    const xloc = try pyStrValue(ctx, argOr(call_site, 4, "xloc", .{ .string = "bar_index" }));
    const closed = argOr(call_site, 5, "closed", .{ .bool = true });
    const bgcolor = argOr(call_site, 6, "bgcolor", .{ .string = "rgba(0,0,0,0)" });
    const border_color = argOr(call_site, 7, "border_color", .{ .string = "#000000" });
    const border_width = argOr(call_site, 8, "border_width", .{ .int = 1 });
    const border_style = argOr(call_site, 9, "border_style", .{ .string = "solid" });
    const extend = argOr(call_site, 10, "extend", .{ .string = "none" });
    const force_overlay = argOr(call_site, 11, "force_overlay", .{ .bool = false });

    // PYNE's text fields ride on kwargs only; missing values take the
    // dataclass default and an explicit `na` (Python `None`) also yields the
    // default (`str(x) if x is not None else default`).
    const text = try pyStrOr(ctx, namedArgOr(call_site, "text", .na), "");
    const text_color = try pyStrOr(ctx, namedArgOr(call_site, "text_color", .na), "#000000");
    const text_font_family = try pyStrOr(ctx, namedArgOr(call_site, "text_font_family", .na), "default");
    const text_halign = try pyStrOr(ctx, namedArgOr(call_site, "text_halign", .na), "center");
    const text_valign = try pyStrOr(ctx, namedArgOr(call_site, "text_valign", .na), "center");
    const text_wrap = try pyStrOr(ctx, namedArgOr(call_site, "text_wrap", .na), "none");
    // `text_size` keeps numbers verbatim (int points), strings go through
    // `str()`, and an explicit `na` falls back to `auto`.
    const text_size_raw = namedArgOr(call_site, "text_size", .na);
    const text_size = switch (text_size_raw) {
        .na => Value{ .string = "auto" },
        .int, .float, .bool => text_size_raw,
        else => try pyStrValue(ctx, text_size_raw),
    };

    return newBox(ctx, .{
        .left = left,
        .top = top,
        .right = right,
        .bottom = bottom,
        .xloc = xloc,
        .closed = boolArg(closed),
        .bgcolor = bgcolor,
        .border_color = border_color,
        .border_width = border_width,
        .border_style = border_style,
        .extend = extend,
        .text = text,
        .text_color = text_color,
        .text_font_family = text_font_family,
        .text_halign = text_halign,
        .text_valign = text_valign,
        .text_size = text_size,
        .text_formatting = .{ .string = "" }, // not accepted by box.new; default
        .text_wrap = text_wrap,
        .force_overlay = force_overlay.pythonTruthy(),
    });
}

fn boxDelete(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    rec.deleted = true;
    touch(ctx, rec);
    return .na;
}

fn boxCopy(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const src = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE's copy constructor copies only the eleven geometry/border fields;
    // the text styling resets to dataclass defaults and force_overlay drops.
    return newBox(ctx, .{
        .left = src.box.left,
        .top = src.box.top,
        .right = src.box.right,
        .bottom = src.box.bottom,
        .xloc = src.box.xloc,
        .closed = src.box.closed,
        .bgcolor = src.box.bgcolor,
        .border_color = src.box.border_color,
        .border_width = src.box.border_width,
        .border_style = src.box.border_style,
        .extend = src.box.extend,
        .force_overlay = false,
    });
}

fn boxAll(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    _ = call_site;
    return liveArray(ctx, .box);
}

fn boxGetLeft(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    return rec.box.left;
}

fn boxGetRight(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    return rec.box.right;
}

fn boxGetTop(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    return rec.box.top;
}

fn boxGetBottom(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    return rec.box.bottom;
}

fn boxSetLeft(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "left")) rec.box.left = try ctx.ownValue(call_site.arg(1, "left"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetRight(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "right")) rec.box.right = try ctx.ownValue(call_site.arg(1, "right"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetTop(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "top")) rec.box.top = try ctx.ownValue(call_site.arg(1, "top"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetBottom(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "bottom")) rec.box.bottom = try ctx.ownValue(call_site.arg(1, "bottom"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetLefttop(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE requires both coordinates (`len(args) >= 3`) or neither is stored.
    if (call_site.hasArg(1, "left") and call_site.hasArg(2, "top")) {
        rec.box.left = try ctx.ownValue(call_site.arg(1, "left"));
        rec.box.top = try ctx.ownValue(call_site.arg(2, "top"));
        touch(ctx, rec);
    }
    return .na;
}

fn boxSetRightbottom(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "right") and call_site.hasArg(2, "bottom")) {
        rec.box.right = try ctx.ownValue(call_site.arg(1, "right"));
        rec.box.bottom = try ctx.ownValue(call_site.arg(2, "bottom"));
        touch(ctx, rec);
    }
    return .na;
}

fn boxSetTopLeftPoint(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    const point = try expectPoint(ctx, call_site, argOr(call_site, 1, "point", .na)) orelse return .na;
    rec.box.left = pointXValue(point);
    rec.box.top = .{ .float = point.price };
    touch(ctx, rec);
    return .na;
}

fn boxSetBottomRightPoint(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    const point = try expectPoint(ctx, call_site, argOr(call_site, 1, "point", .na)) orelse return .na;
    rec.box.right = pointXValue(point);
    rec.box.bottom = .{ .float = point.price };
    touch(ctx, rec);
    return .na;
}

fn boxSetXloc(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE stores left/right/xloc verbatim (no string coercion).
    if (call_site.hasArg(1, "left")) rec.box.left = try ctx.ownValue(call_site.arg(1, "left"));
    if (call_site.hasArg(2, "right")) rec.box.right = try ctx.ownValue(call_site.arg(2, "right"));
    if (call_site.hasArg(3, "xloc")) rec.box.xloc = try ctx.ownValue(call_site.arg(3, "xloc"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetClosed(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE stores the raw argument (no `bool()` coercion on the setter).
    if (call_site.hasArg(1, "closed")) rec.box.closed = try ctx.ownValue(call_site.arg(1, "closed"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetBgcolor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "bgcolor")) rec.box.bgcolor = try ctx.ownValue(call_site.arg(1, "bgcolor"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetBorderColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "border_color")) rec.box.border_color = try ctx.ownValue(call_site.arg(1, "border_color"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetBorderWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "border_width")) rec.box.border_width = try ctx.ownValue(call_site.arg(1, "border_width"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetBorderStyle(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "border_style")) rec.box.border_style = try ctx.ownValue(call_site.arg(1, "border_style"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetExtend(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "extend")) rec.box.extend = try ctx.ownValue(call_site.arg(1, "extend"));
    touch(ctx, rec);
    return .{ .box = rec };
}

fn boxSetText(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text")) rec.box.text = try pyStrValue(ctx, call_site.arg(1, "text"));
    touch(ctx, rec);
    return .na;
}

fn boxSetTextColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text_color")) rec.box.text_color = try ctx.ownValue(call_site.arg(1, "text_color"));
    touch(ctx, rec);
    return .na;
}

fn boxSetTextFontFamily(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text_font_family")) rec.box.text_font_family = try pyStrValue(ctx, call_site.arg(1, "text_font_family"));
    touch(ctx, rec);
    return .na;
}

fn boxSetTextHalign(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text_halign")) rec.box.text_halign = try pyStrValue(ctx, call_site.arg(1, "text_halign"));
    touch(ctx, rec);
    return .na;
}

fn boxSetTextValign(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text_valign")) rec.box.text_valign = try pyStrValue(ctx, call_site.arg(1, "text_valign"));
    touch(ctx, rec);
    return .na;
}

fn boxSetTextSize(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text_size")) rec.box.text_size = try ctx.ownValue(call_site.arg(1, "text_size"));
    touch(ctx, rec);
    return .na;
}

fn boxSetTextFormatting(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text_formatting")) rec.box.text_formatting = try pyStrValue(ctx, call_site.arg(1, "text_formatting"));
    touch(ctx, rec);
    return .na;
}

fn boxSetTextWrap(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectBox(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "text_wrap")) rec.box.text_wrap = try pyStrValue(ctx, call_site.arg(1, "text_wrap"));
    touch(ctx, rec);
    return .na;
}

// ---------------------------------------------------------------------------
// polyline.*
// ---------------------------------------------------------------------------

fn polylineNew(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const points_arg = argOr(call_site, 0, "points", .na);
    const closed = argOr(call_site, 1, "closed", .{ .bool = false });
    const xloc = try xlocValue(ctx, argOr(call_site, 2, "xloc", .{ .string = "bar_index" }), "bar_index", "xloc.");
    const color = try pyStrValue(ctx, argOr(call_site, 3, "color", .{ .string = "#000000" }));
    const width_arg = argOr(call_site, 4, "width", .{ .int = 1 });
    const style_raw = argOr(call_site, 5, "style", .{ .string = "solid" });
    const force_overlay = argOr(call_site, 6, "force_overlay", .{ .bool = false });
    const curved = namedArgOr(call_site, "curved", .{ .bool = false });
    const fill_color_arg = namedArgOr(call_site, "fill_color", .na);

    // PYNE: `int(width) if width is not None else 1`; `na` maps to 1.
    const width: Value = if (width_arg.isStrictNa())
        .{ .int = 1 }
    else if (toIndex(width_arg)) |w|
        .{ .int = w }
    else {
        try ctx.addCallDiagnostic(call_site, "`polyline.new` width {s} is not an integer", .{width_arg.typeName()});
        return .na;
    };
    // PYNE: `str(style or "solid")`.
    const style = if (style_raw.pythonTruthy()) try pyStrValue(ctx, style_raw) else Value{ .string = "solid" };
    const fill_color: ?Value = if (fill_color_arg.isStrictNa())
        null
    else
        try pyStrValue(ctx, fill_color_arg);

    const points = try pointsSlice(ctx, points_arg);
    return newPolyline(ctx, .{
        .points = std.ArrayListUnmanaged(Value).fromOwnedSlice(points),
        .closed = boolArg(closed),
        .xloc = xloc,
        .color = color,
        .width = width,
        .style = style,
        .force_overlay = force_overlay.pythonTruthy(),
        .curved = boolArg(curved),
        .fill_color = fill_color,
    });
}

fn polylineDelete(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    rec.deleted = true;
    touch(ctx, rec);
    return .na;
}

fn polylineCopy(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const src = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    var data = src.polyline;
    const points = try copyPointsSlice(ctx, src.polyline.points.items);
    data.points = std.ArrayListUnmanaged(Value).fromOwnedSlice(points);
    return newPolyline(ctx, data);
}

fn polylineAll(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    _ = call_site;
    return liveArray(ctx, .polyline);
}

fn polylineGetPoints(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE returns an empty list for a deleted polyline (not an error).
    const arr = try value_mod.Array.create(ctx.runAlloc());
    if (!rec.deleted) {
        for (rec.polyline.points.items) |point| try arr.append(point);
    }
    return .{ .array = arr };
}

fn polylineSetPoints(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    const points_arg = argOr(call_site, 1, "points", .na);
    const points = try pointsSlice(ctx, points_arg);
    rec.polyline.points = std.ArrayListUnmanaged(Value).fromOwnedSlice(points);
    touch(ctx, rec);
    return .na;
}

fn polylineSetClosed(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    const v = argOr(call_site, 1, "closed", .{ .bool = true });
    rec.polyline.closed = boolArg(v);
    touch(ctx, rec);
    return .na;
}

fn polylineSetCurved(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    const v = argOr(call_site, 1, "curved", .{ .bool = true });
    rec.polyline.curved = boolArg(v);
    touch(ctx, rec);
    return .na;
}

fn polylineSetForceOverlay(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    const v = argOr(call_site, 1, "force_overlay", .{ .bool = true });
    rec.polyline.force_overlay = v.pythonTruthy();
    touch(ctx, rec);
    return .na;
}

fn polylineSetLineColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE: a missing or `na` argument leaves the colour unchanged.
    const v = argOr(call_site, 1, "color", .na);
    if (!v.isStrictNa()) rec.polyline.color = try pyStrValue(ctx, v);
    touch(ctx, rec);
    return .na;
}

fn polylineSetLineWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    const v = argOr(call_site, 1, "width", .na);
    if (v.isStrictNa()) return .na;
    const w = toIndex(v) orelse {
        try ctx.addCallDiagnostic(call_site, "`polyline.set_line_width` width is not an integer", .{});
        return .na;
    };
    rec.polyline.width = .{ .int = w };
    touch(ctx, rec);
    return .na;
}

fn polylineSetLineStyle(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    const v = argOr(call_site, 1, "style", .na);
    if (v.isStrictNa()) return .na;
    const s = try pyStrValue(ctx, v);
    rec.polyline.style = .{ .string = try stripAllAlloc(ctx.runAlloc(), s.string, "line.style_") };
    touch(ctx, rec);
    return .na;
}

fn polylineSetFillColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE: missing argument clears the fill colour; `na` clears it too;
    // anything else is stored as `str()`.
    const positional = if (call_site.positional.len > 1) call_site.positional[1] else null;
    const v = if (positional) |p| p else namedArgOr(call_site, "fill_color", namedArgOr(call_site, "color", .na));
    if (v.isStrictNa()) {
        rec.polyline.fill_color = null;
    } else {
        rec.polyline.fill_color = try pyStrValue(ctx, v);
    }
    touch(ctx, rec);
    return .na;
}

fn polylineSetXloc(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectPolyline(ctx, call_site, tableArg(call_site)) orelse return .na;
    const v = argOr(call_site, 1, "xloc", .na);
    if (v.isStrictNa()) return .na;
    const s = try pyStrValue(ctx, v);
    rec.polyline.xloc = .{ .string = try stripAllAlloc(ctx.runAlloc(), s.string, "xloc.") };
    touch(ctx, rec);
    return .na;
}

// ---------------------------------------------------------------------------
// linefill.*
// ---------------------------------------------------------------------------

fn linefillDelete(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLineFill(ctx, call_site, tableArg(call_site)) orelse return .na;
    rec.deleted = true;
    touch(ctx, rec);
    return .na;
}

fn linefillAll(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    _ = call_site;
    return liveArray(ctx, .linefill);
}

fn linefillSetColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLineFill(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "color")) rec.linefill.color = try pyStrValue(ctx, call_site.arg(1, "color"));
    touch(ctx, rec);
    return .na;
}

fn linefillGetLine1(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLineFill(ctx, call_site, tableArg(call_site)) orelse return .na;
    const line = rec.linefill.line1 orelse return .na;
    return .{ .line = line };
}

fn linefillGetLine2(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectLineFill(ctx, call_site, tableArg(call_site)) orelse return .na;
    const line = rec.linefill.line2 orelse return .na;
    return .{ .line = line };
}

// ---------------------------------------------------------------------------
// table.*
//
// PYNE's cell handlers are internally inconsistent about the (column, row)
// argument order and the storage key of the cell map. This port uses one
// rule everywhere: every `table.cell*` function takes the Pine argument
// order `(column, row)`, and cells are keyed `(row, col)` as ints. PYNE
// instead reads the `cell_set_*` family as `(row, column)` and transposes
// `table.cell`'s key, which makes `table.cell` and `table.cell_set_*`
// address different cells for the same numeric arguments. See
// `docs/port/PARITY.md` ("table cell coordinate order").
// ---------------------------------------------------------------------------

fn cellText(ctx: *Context, v: Value) eval.EvalError!Value {
    return switch (v) {
        .na => .{ .string = "" },
        else => pyStrValue(ctx, v),
    };
}

fn tableNew(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const position = argOr(call_site, 0, "position", .{ .string = "top_left" });
    const columns = argOr(call_site, 1, "columns", .{ .int = 0 });
    const rows = argOr(call_site, 2, "rows", .{ .int = 0 });
    const bgcolor = argOr(call_site, 3, "bgcolor", .{ .string = "rgba(255,255,255,255)" });
    const frame_color = argOr(call_site, 4, "frame_color", .{ .string = "#000000" });
    const frame_width = argOr(call_site, 5, "frame_width", .{ .int = 1 });
    const border_color = argOr(call_site, 6, "border_color", .{ .string = "#000000" });
    const border_width = argOr(call_site, 7, "border_width", .{ .int = 1 });
    const force_overlay = argOr(call_site, 8, "force_overlay", .{ .bool = false });

    return newTable(ctx, .{
        .position = position,
        .rows = rows,
        .columns = columns,
        .frame_color = frame_color,
        .frame_width = frame_width,
        .border_color = border_color,
        .border_width = border_width,
        .bgcolor = bgcolor,
        .force_overlay = force_overlay.pythonTruthy(),
    });
}

fn tableDelete(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    rec.deleted = true;
    touch(ctx, rec);
    return .na;
}

fn tableAll(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    _ = call_site;
    return liveArray(ctx, .table);
}

/// Table handle from the call site: Pine passes it positionally; the engine
/// also accepts `table_id` / `table` as named arguments.
fn tableArg(call_site: *const CallSite) Value {
    return argOr(call_site, 0, "table_id", argOr(call_site, 0, "table", .na));
}

/// Shared front end for the cell handlers: resolves the table handle and
/// the `(column, row)` key, get-or-creating as requested.
fn tableCellArg(
    ctx: *Context,
    call_site: *const CallSite,
    create: bool,
) eval.EvalError!?struct { rec: *DrawingRecord, row: i64, col: i64, cell: ?*value_mod.TableCellData } {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return null;
    const col = cellCoordOrZero(argOr(call_site, 1, "column", .{ .int = 0 }));
    const row = cellCoordOrZero(argOr(call_site, 2, "row", .{ .int = 0 }));
    if (!create) {
        const idx = rec.table.cellIndex(row, col);
        return .{ .rec = rec, .row = row, .col = col, .cell = if (idx) |i| &rec.table.cells.items[i] else null };
    }
    const cell = try rec.table.cellAt(ctx.runAlloc(), row, col);
    return .{ .rec = rec, .row = row, .col = col, .cell = cell };
}

fn tableCell(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    const cell = args.cell.?;

    // PYNE `table.cell`: only non-`None` arguments are applied.
    const text = argOr(call_site, 3, "text", .na);
    if (!text.isStrictNa()) cell.text = try cellText(ctx, text);
    const width = argOr(call_site, 4, "width", .na);
    if (!width.isStrictNa()) cell.width = try ctx.ownValue(width);
    const height = argOr(call_site, 5, "height", .na);
    if (!height.isStrictNa()) cell.height = try ctx.ownValue(height);
    const text_color = argOr(call_site, 6, "text_color", .na);
    if (!text_color.isStrictNa()) cell.text_color = try pyStrValue(ctx, text_color);
    const text_halign = argOr(call_site, 7, "text_halign", .na);
    if (!text_halign.isStrictNa()) cell.text_halign = try pyStrValue(ctx, text_halign);
    const text_valign = argOr(call_site, 8, "text_valign", .na);
    if (!text_valign.isStrictNa()) cell.text_valign = try pyStrValue(ctx, text_valign);
    const text_size = argOr(call_site, 9, "text_size", .na);
    if (!text_size.isStrictNa()) cell.text_size = switch (text_size) {
        .int, .float, .bool => try ctx.ownValue(text_size),
        else => try pyStrValue(ctx, text_size),
    };
    const bgcolor = argOr(call_site, 10, "bgcolor", .na);
    if (!bgcolor.isStrictNa()) cell.bgcolor = try pyStrValue(ctx, bgcolor);
    const tooltip = argOr(call_site, 11, "tooltip", .na);
    if (!tooltip.isStrictNa()) cell.tooltip = try pyStrValue(ctx, tooltip);
    const text_font_family = argOr(call_site, 12, "text_font_family", .na);
    if (!text_font_family.isStrictNa()) cell.text_font_family = try pyStrValue(ctx, text_font_family);
    const text_formatting = argOr(call_site, 13, "text_formatting", .na);
    if (!text_formatting.isStrictNa()) cell.text_formatting = try pyStrValue(ctx, text_formatting);
    touch(ctx, args.rec);
    // PYNE returns the cell object; there is no cell value in this engine,
    // so the call yields `na` (the cell is reachable via the table record).
    return .na;
}

fn tableCellGetText(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, false)) orelse return .na;
    const cell = args.cell orelse return .{ .string = "" };
    return cell.text;
}

fn tableCellSetText(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    // PYNE stores the raw value verbatim; a missing argument defaults to "".
    args.cell.?.text = try ctx.ownValue(argOr(call_site, 3, "text", .{ .string = "" }));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetTextColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.text_color = try ctx.ownValue(argOr(call_site, 3, "color", .{ .string = "#000000" }));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetBgcolor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.bgcolor = try ctx.ownValue(argOr(call_site, 3, "color", .{ .string = "rgba(255,255,255,255)" }));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetBorderColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.border_color = try ctx.ownValue(argOr(call_site, 3, "color", .{ .string = "#000000" }));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetBorderWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.border_width = try ctx.ownValue(argOr(call_site, 3, "width", .{ .int = 1 }));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    // PYNE stores the raw value; a missing argument stores None (`na`).
    args.cell.?.width = try ctx.ownValue(argOr(call_site, 3, "width", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetHeight(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.height = try ctx.ownValue(argOr(call_site, 3, "height", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetTextHalign(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    // PYNE applies `str()`, so a missing argument stores the string "None".
    args.cell.?.text_halign = try pyStrValue(ctx, argOr(call_site, 3, "text_halign", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetTextValign(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.text_valign = try pyStrValue(ctx, argOr(call_site, 3, "text_valign", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetTextSize(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    // PYNE stores the raw value; a missing argument stores None (`na`).
    args.cell.?.text_size = try ctx.ownValue(argOr(call_site, 3, "text_size", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetTextFontFamily(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.text_font_family = try pyStrValue(ctx, argOr(call_site, 3, "text_font_family", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetTextFormatting(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.text_formatting = try pyStrValue(ctx, argOr(call_site, 3, "text_formatting", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableCellSetTooltip(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const args = (try tableCellArg(ctx, call_site, true)) orelse return .na;
    args.cell.?.tooltip = try pyStrValue(ctx, argOr(call_site, 3, "tooltip", .na));
    touch(ctx, args.rec);
    return .na;
}

fn tableClear(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    // PYNE clears every cell when fewer than four coordinates are passed
    // (it looks at positional arguments only); otherwise the covered
    // rectangle is cleared. Non-numeric coordinates are ignored silently.
    if (call_site.positional.len < 5) {
        rec.table.cells.clearRetainingCapacity();
        touch(ctx, rec);
        return .na;
    }
    const r0 = cellCoord(argOr(call_site, 1, "start_row", .na));
    const c0 = cellCoord(argOr(call_site, 2, "start_col", .na));
    const r1 = cellCoord(argOr(call_site, 3, "end_row", .na));
    const c1 = cellCoord(argOr(call_site, 4, "end_col", .na));
    if (r0 == null or c0 == null or r1 == null or c1 == null) return .na;
    var i: usize = 0;
    while (i < rec.table.cells.items.len) {
        const cell = rec.table.cells.items[i];
        if (cell.row >= r0.? and cell.row <= r1.? and cell.col >= c0.? and cell.col <= c1.?) {
            _ = rec.table.cells.orderedRemove(i);
            continue;
        }
        i += 1;
    }
    touch(ctx, rec);
    return .na;
}

fn tableMergeCells(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    const r0 = cellCoord(argOr(call_site, 1, "start_row", .na)) orelse return .na;
    const c0 = cellCoord(argOr(call_site, 2, "start_col", .na)) orelse return .na;
    const r1 = cellCoord(argOr(call_site, 3, "end_row", .na)) orelse return .na;
    const c1 = cellCoord(argOr(call_site, 4, "end_col", .na)) orelse return .na;
    if (r1 < r0 or c1 < c0) return .na;
    for (rec.table.merged.items) |m| {
        // Overlapping merge ranges are dropped silently (PYNE: "Pine errors; we drop silently").
        if (!(r1 < m.start_row or m.end_row < r0 or c1 < m.start_col or m.end_col < c0)) return .na;
    }
    try rec.table.merged.append(ctx.runAlloc(), .{ .start_row = r0, .start_col = c0, .end_row = r1, .end_col = c1 });
    touch(ctx, rec);
    return .na;
}

fn tableSetPosition(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "position")) rec.table.position = try pyStrValue(ctx, call_site.arg(1, "position"));
    touch(ctx, rec);
    return .na;
}

fn tableSetBgcolor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "bgcolor")) rec.table.bgcolor = try ctx.ownValue(call_site.arg(1, "bgcolor"));
    touch(ctx, rec);
    return .na;
}

fn tableSetBorderColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "border_color")) rec.table.border_color = try ctx.ownValue(call_site.arg(1, "border_color"));
    touch(ctx, rec);
    return .na;
}

fn tableSetBorderWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "border_width")) {
        const w = call_site.arg(1, "border_width");
        if (toIndex(w)) |i| {
            rec.table.border_width = .{ .int = i };
            touch(ctx, rec);
        } else {
            try ctx.addCallDiagnostic(call_site, "`table.set_border_width` width is not an integer", .{});
        }
    }
    return .na;
}

fn tableSetFrameColor(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "frame_color")) rec.table.frame_color = try ctx.ownValue(call_site.arg(1, "frame_color"));
    touch(ctx, rec);
    return .na;
}

fn tableSetFrameWidth(ctx: *Context, call_site: *const CallSite) eval.EvalError!Value {
    const rec = try expectTable(ctx, call_site, tableArg(call_site)) orelse return .na;
    if (call_site.hasArg(1, "frame_width")) {
        const w = call_site.arg(1, "frame_width");
        if (toIndex(w)) |i| {
            rec.table.frame_width = .{ .int = i };
            touch(ctx, rec);
        } else {
            try ctx.addCallDiagnostic(call_site, "`table.set_frame_width` width is not an integer", .{});
        }
    }
    return .na;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "E7a+E7b drawing: registry inventory is exactly the 133 PYNE names" {
    try testing.expectEqual(@as(usize, 133), registered_names.len);
    for (registered_names) |name| {
        try testing.expect(handlers.get(name) != null);
    }
    // No name outside the E7a+E7b registry list is registered.
    try testing.expect(handlers.get("line.set_force_overlay") == null);
    try testing.expect(handlers.get("label.get_color") == null);
    try testing.expect(handlers.get("chart.point.tostring") == null);
}

test "E7a drawing: point equality is structural and NaN-aware" {
    const a = ChartPoint{ .time = .{ .int = 1 }, .index = 2, .price = 1.5 };
    const b = ChartPoint{ .time = .{ .int = 1 }, .index = 2, .price = 1.5 };
    try testing.expect(a.eql(b));
    const c = ChartPoint{ .time = .{ .int = 1 }, .index = 2, .price = std.math.nan(f64) };
    const d = ChartPoint{ .time = .{ .int = 1 }, .index = 2, .price = std.math.nan(f64) };
    try testing.expect(c.eql(d));
    try testing.expect(!a.eql(c));
}

test "E7a drawing: line records compare field-wise, not by id" {
    var a = DrawingRecord{ .kind = .line, .id = 1, .line = .{ .x1 = .{ .int = 1 } } };
    var b = DrawingRecord{ .kind = .line, .id = 2, .line = .{ .x1 = .{ .int = 1 } } };
    try testing.expect(value_mod.drawingEql(&a, &b, .line));
    b.line.x1 = .{ .int = 2 };
    try testing.expect(!value_mod.drawingEql(&a, &b, .line));
    a.deleted = true;
    try testing.expect(!value_mod.drawingEql(&a, &b, .line));
}
