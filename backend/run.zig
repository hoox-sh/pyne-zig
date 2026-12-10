// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `POST /run` request validation (backend phase 3a-1).
//!
//! This module owns the wire contract only: body decoding, `RUN_SCHEMA`
//! validation, and the inline-bar conversion to `eval.Bar`. Evaluation and
//! response serialization land in phase 3a-2; the HTTP adapter answers a
//! valid request with the temporary `501 NOT_IMPLEMENTED` placeholder.
//!
//! Oracle: `pynescript/backend/app.py::run_pine_script` ->
//! `_execute_run_payload_inner` -> `backend/middleware/schemas.py::validate`
//! with `RUN_SCHEMA`. The validator semantics are:
//!
//!   1. a non-object body is `400 INVALID_BODY`;
//!   2. schema fields are checked in declaration order — a missing required
//!      field is `400 MISSING_FIELD`, a present wrong-typed field is
//!      `400 INVALID_FIELD`;
//!   3. optional `null` uses the declared default;
//!   4. unknown fields are rejected only after every schema field passes
//!      (`400 UNKNOWN_FIELDS`).
//!
//! `status`/`code` are exact (owner decision 5); `message` follows the Python
//! text where practical. `data` items are validated against the frozen
//! `run.schema.json` bar shape (`time` + OHLC required, `volume` optional).
//! The oracle's validator leaves bars loose and the runtime coerces bad cells;
//! this boundary is deliberately stricter so a malformed bar is a clean 400
//! instead of a later engine surprise.
//!
//! Lifetime: every string and the `inputs`/`data_options` values borrow from
//! the `std.json.Value` passed to `parseRunRequest`. The HTTP handler parses
//! the body into the per-request arena and keeps it alive for the whole
//! request, so no copy is needed. `data` and `libraries` are allocated from
//! the supplied allocator; use an arena or call `RunRequest.deinit`.

const std = @import("std");
const pyne = @import("pyne");

const Allocator = std.mem.Allocator;

pub const eval = pyne.eval;

/// Allocation failures plus the allocating JSON writer's failure. The HTTP
/// adapter maps both to its shared 500 envelope.
pub const Error = Allocator.Error || std.Io.Writer.Error;

/// The `RUN_SCHEMA` field names, in the Python dict's declaration order. The
/// order is observable: the validator returns the first missing/typed field
/// error, and only checks unknown fields after all of them pass.
pub const schema_fields = [_][]const u8{
    "script",
    "data",
    "symbol",
    "data_source",
    "data_options",
    "mode",
    "inputs",
    "profiler",
    "webhook_url",
    "forward_alerts",
    "alert_last_bar",
    "alert_batch",
    "libraries",
    "timeout_seconds",
    "from_bar",
    "to_bar",
    "timeframe",
};

/// One inline OHLCV bar. `time` is Unix seconds (frozen request schema).
/// Missing `volume` follows the PYNE host packer default (`1.0`), not `0.0`.
pub const BarIn = struct {
    time: i64,
    open: f64,
    high: f64,
    low: f64,
    close: f64,
    volume: f64 = 1.0,
};

/// One normalized AXIS git-publish library record. `_parse_run_libraries`
/// keeps only entries with a non-empty namespace, name, and source, and
/// coerces `version` with Python `int(... or 1)`. Non-object list items are
/// skipped, exactly like the oracle's best-effort route parser.
pub const Library = struct {
    namespace: []const u8 = "",
    name: []const u8 = "",
    version: i64 = 1,
    source: []const u8 = "",
};

/// Validated `POST /run` body. Optional fields carry the `RUN_SCHEMA`
/// defaults. `inputs`/`data_options` are kept as borrowed JSON values until
/// phase 3a-2 maps them into evaluator options.
pub const RunRequest = struct {
    script: []const u8,
    data: []const BarIn = &.{},
    symbol: []const u8 = "CHART",
    data_source: []const u8 = "",
    /// `RUN_SCHEMA` default is `{}`; optional `null` also resolves to `{}`.
    data_options: std.json.Value = .{ .object = .empty },
    mode: []const u8 = "auto",
    /// `RUN_SCHEMA` default is `{}`; optional `null` also resolves to `{}`.
    inputs: std.json.Value = .{ .object = .empty },
    profiler: bool = false,
    webhook_url: []const u8 = "",
    forward_alerts: bool = true,
    alert_last_bar: bool = true,
    alert_batch: bool = true,
    libraries: []const Library = &.{},
    timeout_seconds: ?f64 = null,
    from_bar: ?i64 = null,
    to_bar: ?i64 = null,
    timeframe: []const u8 = "",

    /// Free the slices this request allocated. Borrowed strings and JSON
    /// values are owned by the caller's parsed body and are not freed here.
    pub fn deinit(self: RunRequest, allocator: Allocator) void {
        allocator.free(self.data);
        allocator.free(self.libraries);
    }

    /// Convert every inline bar to the engine representation. `bar_index` is
    /// the array index, matching the oracle's host column packer.
    pub fn toEvalBars(self: RunRequest, allocator: Allocator) Allocator.Error![]eval.Bar {
        const bars = try allocator.alloc(eval.Bar, self.data.len);
        for (self.data, 0..) |bar, index| {
            bars[index] = barToEval(bar, index);
        }
        return bars;
    }
};

/// Convert one inline bar to `eval.Bar`; `index` becomes Pine `bar_index`.
pub fn barToEval(bar: BarIn, index: usize) eval.Bar {
    return .{
        .open = bar.open,
        .high = bar.high,
        .low = bar.low,
        .close = bar.close,
        .volume = bar.volume,
        .time = bar.time,
        .bar_index = @intCast(index),
    };
}

/// The four validator error codes, exact strings.
pub const Code = enum {
    invalid_body,
    missing_field,
    invalid_field,
    unknown_fields,

    pub fn text(self: Code) []const u8 {
        return switch (self) {
            .invalid_body => "INVALID_BODY",
            .missing_field => "MISSING_FIELD",
            .invalid_field => "INVALID_FIELD",
            .unknown_fields => "UNKNOWN_FIELDS",
        };
    }
};

pub const ValidationError = struct {
    code: Code,
    /// Allocated from the parse allocator; `ParseResult.deinit` frees it.
    message: []u8,
};

/// Zig error unions cannot carry the oracle's `{code, message}` payload, so
/// validation returns a result union. Allocation failures remain Zig errors.
pub const ParseResult = union(enum) {
    ok: RunRequest,
    err: ValidationError,

    pub fn deinit(self: ParseResult, allocator: Allocator) void {
        switch (self) {
            .ok => |request| request.deinit(allocator),
            .err => |err| allocator.free(err.message),
        }
    }
};

/// Decoded request body, mirroring Flask `request.get_json(silent=True) or {}`
/// (the same convention as `backend/auth.zig`):
///   * no JSON content type, empty body, invalid JSON, or a falsy JSON value
///     (`null`, `false`, `0`, `""`, `[]`) decodes as an empty object;
///   * a truthy non-object decodes as `.invalid` and is `400 INVALID_BODY`.
pub const Body = union(enum) {
    empty,
    object: std.json.ObjectMap,
    invalid,
};

pub fn parseBody(allocator: Allocator, body: []const u8, content_type: ?[]const u8) Error!Body {
    const raw = content_type orelse return .empty;
    if (!isJsonContentType(raw)) return .empty;
    if (body.len == 0) return .empty;

    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .empty,
    };
    return bodyFromValue(value);
}

fn bodyFromValue(value: std.json.Value) Body {
    return switch (value) {
        .object => |object| .{ .object = object },
        .null => .empty,
        .bool => |flag| if (flag) .invalid else .empty,
        .integer => |number| if (number == 0) .empty else .invalid,
        .float => |number| if (number == 0) .empty else .invalid,
        .number_string => |text| if (isZeroLiteral(text)) .empty else .invalid,
        .string => |text| if (text.len == 0) .empty else .invalid,
        .array => |array| if (array.items.len == 0) .empty else .invalid,
    };
}

fn isZeroLiteral(text: []const u8) bool {
    const value = std.fmt.parseFloat(f64, text) catch return false;
    return value == 0;
}

fn isJsonContentType(raw: []const u8) bool {
    const semicolon = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    const mime = std.mem.trim(u8, raw[0..semicolon], &std.ascii.whitespace);
    return std.ascii.eqlIgnoreCase(mime, "application/json") or
        std.ascii.endsWithIgnoreCase(mime, "+json");
}

// ---------------------------------------------------------------------------
// RUN_SCHEMA validation
// ---------------------------------------------------------------------------

fn FieldOutcome(comptime T: type) type {
    return union(enum) { ok: T, err: ValidationError };
}

/// Validate `value` against `RUN_SCHEMA` and convert inline bars. The caller
/// keeps the parsed JSON alive for the lifetime of the returned request.
pub fn parseRunRequest(allocator: Allocator, value: std.json.Value) Error!ParseResult {
    const object = switch (value) {
        .object => |object| object,
        else => return .{ .err = try invalidBody(allocator) },
    };

    // Keep this sequence in RUN_SCHEMA declaration order. The Python
    // validator returns the first missing/typed field error it sees.
    const script = switch (try requiredString(allocator, object, "script")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const data_items = switch (try requiredList(allocator, object, "data")) {
        .ok => |items| items,
        .err => |err| return .{ .err = err },
    };
    const symbol = switch (try optionalString(allocator, object, "symbol", "CHART")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const data_source = switch (try optionalString(allocator, object, "data_source", "")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const data_options = switch (try optionalObject(allocator, object, "data_options")) {
        .ok => |parsed| parsed,
        .err => |err| return .{ .err = err },
    };
    const mode = switch (try optionalString(allocator, object, "mode", "auto")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const inputs = switch (try optionalObject(allocator, object, "inputs")) {
        .ok => |parsed| parsed,
        .err => |err| return .{ .err = err },
    };
    const profiler = switch (try optionalBool(allocator, object, "profiler", false)) {
        .ok => |flag| flag,
        .err => |err| return .{ .err = err },
    };
    const webhook_url = switch (try optionalString(allocator, object, "webhook_url", "")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const forward_alerts = switch (try optionalBool(allocator, object, "forward_alerts", true)) {
        .ok => |flag| flag,
        .err => |err| return .{ .err = err },
    };
    const alert_last_bar = switch (try optionalBool(allocator, object, "alert_last_bar", true)) {
        .ok => |flag| flag,
        .err => |err| return .{ .err = err },
    };
    const alert_batch = switch (try optionalBool(allocator, object, "alert_batch", true)) {
        .ok => |flag| flag,
        .err => |err| return .{ .err = err },
    };
    const library_items = switch (try optionalList(allocator, object, "libraries")) {
        .ok => |items| items,
        .err => |err| return .{ .err = err },
    };
    const timeout_seconds = switch (try optionalNumber(allocator, object, "timeout_seconds")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const from_bar = switch (try optionalInteger(allocator, object, "from_bar")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const to_bar = switch (try optionalInteger(allocator, object, "to_bar")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const timeframe = switch (try optionalString(allocator, object, "timeframe", "")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };

    // The oracle rejects unexpected keys only after every schema field has
    // passed, so MISSING_FIELD/INVALID_FIELD win over UNKNOWN_FIELDS.
    if (try unknownFields(allocator, object)) |err| return .{ .err = err };

    const data = switch (try parseBars(allocator, data_items)) {
        .ok => |bars| bars,
        .err => |err| return .{ .err = err },
    };
    errdefer allocator.free(data);

    const libraries = switch (try parseLibraries(allocator, library_items)) {
        .ok => |parsed| parsed,
        .err => |err| {
            allocator.free(data);
            return .{ .err = err };
        },
    };

    return .{ .ok = .{
        .script = script,
        .data = data,
        .symbol = symbol,
        .data_source = data_source,
        .data_options = data_options,
        .mode = mode,
        .inputs = inputs,
        .profiler = profiler,
        .webhook_url = webhook_url,
        .forward_alerts = forward_alerts,
        .alert_last_bar = alert_last_bar,
        .alert_batch = alert_batch,
        .libraries = libraries,
        .timeout_seconds = timeout_seconds,
        .from_bar = from_bar,
        .to_bar = to_bar,
        .timeframe = timeframe,
    } };
}

fn requiredString(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) Error!FieldOutcome([]const u8) {
    const value = object.get(name) orelse return .{ .err = try missingField(allocator, name) };
    return switch (value) {
        .string => |text| .{ .ok = text },
        else => .{ .err = try invalidField(allocator, name, "must be a string") },
    };
}

fn optionalString(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
    default: []const u8,
) Error!FieldOutcome([]const u8) {
    const value = object.get(name) orelse return .{ .ok = default };
    return switch (value) {
        .null => .{ .ok = default },
        .string => |text| .{ .ok = text },
        else => .{ .err = try invalidField(allocator, name, "must be a string") },
    };
}

fn optionalBool(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
    default: bool,
) Error!FieldOutcome(bool) {
    const value = object.get(name) orelse return .{ .ok = default };
    return switch (value) {
        .null => .{ .ok = default },
        .bool => |flag| .{ .ok = flag },
        else => .{ .err = try invalidField(allocator, name, "must be a boolean") },
    };
}

/// `RUN_SCHEMA`'s `timeout_seconds` is a Python float: int and float are both
/// accepted (bool is not), and the result is coerced to `f64`.
fn optionalNumber(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) Error!FieldOutcome(?f64) {
    const value = object.get(name) orelse return .{ .ok = null };
    return switch (value) {
        .null => .{ .ok = null },
        .integer => |number| .{ .ok = @floatFromInt(number) },
        .float => |number| .{ .ok = number },
        else => .{ .err = try invalidField(allocator, name, "must be a number") },
    };
}

/// `from_bar`/`to_bar` are Python ints: JSON integers only, never booleans or
/// integral floats (`_coerce` rejects both).
fn optionalInteger(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) Error!FieldOutcome(?i64) {
    const value = object.get(name) orelse return .{ .ok = null };
    return switch (value) {
        .null => .{ .ok = null },
        .integer => |number| .{ .ok = number },
        else => .{ .err = try invalidField(allocator, name, "must be an integer") },
    };
}

fn optionalObject(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) Error!FieldOutcome(std.json.Value) {
    // The Python validator materializes the `{}` default for a missing key or
    // an explicit null before the route reads it.
    const value = object.get(name) orelse return .{ .ok = .{ .object = .empty } };
    return switch (value) {
        .null => .{ .ok = .{ .object = .empty } },
        .object => .{ .ok = value },
        else => .{ .err = try invalidField(allocator, name, "must be an object") },
    };
}

fn requiredList(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) Error!FieldOutcome([]const std.json.Value) {
    const value = object.get(name) orelse return .{ .err = try missingField(allocator, name) };
    return switch (value) {
        .array => |array| .{ .ok = array.items },
        else => .{ .err = try invalidField(allocator, name, "must be a list") },
    };
}

fn optionalList(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) Error!FieldOutcome([]const std.json.Value) {
    const value = object.get(name) orelse return .{ .ok = &.{} };
    return switch (value) {
        .null => .{ .ok = &.{} },
        .array => |array| .{ .ok = array.items },
        else => .{ .err = try invalidField(allocator, name, "must be a list") },
    };
}

fn invalidBody(allocator: Allocator) Error!ValidationError {
    return .{
        .code = .invalid_body,
        .message = try allocator.dupe(u8, "Request body must be a JSON object."),
    };
}

fn missingField(allocator: Allocator, name: []const u8) Error!ValidationError {
    return .{
        .code = .missing_field,
        .message = try std.fmt.allocPrint(allocator, "Missing required field: '{s}'.", .{name}),
    };
}

fn invalidField(allocator: Allocator, name: []const u8, detail: []const u8) Error!ValidationError {
    return .{
        .code = .invalid_field,
        .message = try std.fmt.allocPrint(allocator, "Field '{s}' {s}.", .{ name, detail }),
    };
}

fn unknownFields(allocator: Allocator, object: std.json.ObjectMap) Error!?ValidationError {
    var extras: std.ArrayList([]const u8) = .empty;
    defer extras.deinit(allocator);

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        if (!isSchemaField(entry.key_ptr.*)) {
            try extras.append(allocator, entry.key_ptr.*);
        }
    }
    if (extras.items.len == 0) return null;

    std.mem.sort([]const u8, extras.items, {}, lessThanString);

    var message_writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer message_writer.deinit();
    try message_writer.writer.writeAll("Unexpected field(s): [");
    for (extras.items, 0..) |name, index| {
        if (index != 0) try message_writer.writer.writeAll(", ");
        try message_writer.writer.print("'{s}'", .{name});
    }
    try message_writer.writer.writeAll("].");

    return .{ .code = .unknown_fields, .message = try message_writer.toOwnedSlice() };
}

fn isSchemaField(name: []const u8) bool {
    for (schema_fields) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ---------------------------------------------------------------------------
// Inline bars
// ---------------------------------------------------------------------------

fn parseBars(allocator: Allocator, items: []const std.json.Value) Error!FieldOutcome([]BarIn) {
    const bars = try allocator.alloc(BarIn, items.len);
    errdefer allocator.free(bars);

    for (items, 0..) |item, index| {
        bars[index] = switch (try parseBar(allocator, item, index)) {
            .ok => |bar| bar,
            .err => |err| {
                allocator.free(bars);
                return .{ .err = err };
            },
        };
    }
    return .{ .ok = bars };
}

fn parseBar(
    allocator: Allocator,
    item: std.json.Value,
    index: usize,
) Error!FieldOutcome(BarIn) {
    const object = switch (item) {
        .object => |object| object,
        else => {
            const name = try std.fmt.allocPrint(allocator, "data[{d}]", .{index});
            defer allocator.free(name);
            return .{ .err = try invalidField(allocator, name, "must be an object") };
        },
    };

    const time = switch (try requiredBarInteger(allocator, object, index, "time")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const open = switch (try requiredBarNumber(allocator, object, index, "open")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const high = switch (try requiredBarNumber(allocator, object, index, "high")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const low = switch (try requiredBarNumber(allocator, object, index, "low")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const close = switch (try requiredBarNumber(allocator, object, index, "close")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const volume = switch (try optionalBarNumber(allocator, object, index, "volume", 1.0)) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };

    return .{ .ok = .{
        .time = time,
        .open = open,
        .high = high,
        .low = low,
        .close = close,
        .volume = volume,
    } };
}

fn requiredBarInteger(
    allocator: Allocator,
    object: std.json.ObjectMap,
    index: usize,
    field: []const u8,
) Error!FieldOutcome(i64) {
    const value = object.get(field) orelse {
        const name = try barFieldName(allocator, index, field);
        defer allocator.free(name);
        return .{ .err = try missingField(allocator, name) };
    };
    return switch (value) {
        .integer => |number| .{ .ok = number },
        else => {
            const name = try barFieldName(allocator, index, field);
            defer allocator.free(name);
            return .{ .err = try invalidField(allocator, name, "must be an integer") };
        },
    };
}

fn requiredBarNumber(
    allocator: Allocator,
    object: std.json.ObjectMap,
    index: usize,
    field: []const u8,
) Error!FieldOutcome(f64) {
    const value = object.get(field) orelse {
        const name = try barFieldName(allocator, index, field);
        defer allocator.free(name);
        return .{ .err = try missingField(allocator, name) };
    };
    return switch (value) {
        .integer => |number| .{ .ok = @floatFromInt(number) },
        .float => |number| .{ .ok = number },
        else => {
            const name = try barFieldName(allocator, index, field);
            defer allocator.free(name);
            return .{ .err = try invalidField(allocator, name, "must be a number") };
        },
    };
}

fn optionalBarNumber(
    allocator: Allocator,
    object: std.json.ObjectMap,
    index: usize,
    field: []const u8,
    default: f64,
) Error!FieldOutcome(f64) {
    const value = object.get(field) orelse return .{ .ok = default };
    return switch (value) {
        .null => .{ .ok = default },
        .integer => |number| .{ .ok = @floatFromInt(number) },
        .float => |number| .{ .ok = number },
        else => {
            const name = try barFieldName(allocator, index, field);
            defer allocator.free(name);
            return .{ .err = try invalidField(allocator, name, "must be a number") };
        },
    };
}

fn barFieldName(allocator: Allocator, index: usize, field: []const u8) Error![]u8 {
    return std.fmt.allocPrint(allocator, "data[{d}].{s}", .{ index, field });
}

// ---------------------------------------------------------------------------
// Libraries (best-effort, matching `_parse_run_libraries`)
// ---------------------------------------------------------------------------

fn parseLibraries(allocator: Allocator, items: []const std.json.Value) Error!FieldOutcome([]Library) {
    var libraries: std.ArrayList(Library) = .empty;
    errdefer libraries.deinit(allocator);

    // `_parse_run_libraries` slices to the first 32 entries.
    const bounded = items[0..@min(items.len, 32)];
    for (bounded) |item| {
        const object = switch (item) {
            .object => |object| object,
            else => continue,
        };

        const namespace = trimmedString(object.get("namespace"));
        const name = trimmedString(object.get("name"));
        const source = plainString(object.get("source"));
        if (namespace.len == 0 or name.len == 0 or source.len == 0) continue;

        try libraries.append(allocator, .{
            .namespace = namespace,
            .name = name,
            .version = pythonInt(object.get("version")),
            .source = source,
        });
    }

    return .{ .ok = try libraries.toOwnedSlice(allocator) };
}

fn trimmedString(value: ?std.json.Value) []const u8 {
    const text = plainString(value);
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

fn plainString(value: ?std.json.Value) []const u8 {
    const raw = value orelse return "";
    return switch (raw) {
        .string => |text| text,
        else => "",
    };
}

/// Python `int(value or 1)` for the library version: `0`, `null`, `false`,
/// and `""` are falsy and become 1; numeric strings parse; bad input falls
/// back to 1. Non-string/number JSON values are not part of the frozen shape.
fn pythonInt(value: ?std.json.Value) i64 {
    const raw = value orelse return 1;
    return switch (raw) {
        .null => 1,
        .bool => 1, // True -> 1, and `False or 1` -> 1
        .integer => |number| if (number == 0) 1 else number,
        .float => |number| if (number == 0) 1 else floatToInt(number),
        .string => |text| if (text.len == 0)
            1
        else
            std.fmt.parseInt(i64, std.mem.trim(u8, text, &std.ascii.whitespace), 10) catch 1,
        else => 1,
    };
}

fn floatToInt(number: f64) i64 {
    if (!std.math.isFinite(number)) return 1;
    // `@floatFromInt(maxInt(i64))` rounds to 2^63, which is one past the
    // representable range; use `>=` so `@intFromFloat` cannot trap.
    if (number < @as(f64, @floatFromInt(std.math.minInt(i64))) or
        number >= @as(f64, @floatFromInt(std.math.maxInt(i64))))
    {
        return 1;
    }
    return @intFromFloat(number);
}
