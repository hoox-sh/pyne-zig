// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `POST /run` — request validation (phase 3a-1) and interpret evaluation +
//! response serialization (phase 3a-2) — plus `POST /run/batch` (phase 3b):
//! the flat `RUN_BATCH_SCHEMA` validation, the oracle's guard order, jobs
//! normalization, and one `executeRun` per script over the shared bars,
//! projected to the frozen `run_batch.schema.json` envelope.
//!
//! Validation owns the wire contract: body decoding, `RUN_SCHEMA` validation,
//! and the inline-bar conversion to `eval.Bar`. The oracle's validator
//! semantics are:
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
//! Evaluation mirrors `run_pine_script` -> `_execute_run_payload_inner` ->
//! `Runtime.run(mode=interpret)`:
//!
//!   * guards in oracle order: inline API keys, `NO_SCRIPT`, `NO_DATA`,
//!     `WEBHOOK_URL_BLOCKED` (SSRF shape checks), `DATA_SOURCE_ERROR`
//!     (fail-closed: this build has no datafeed sidecar yet);
//!   * `mode` resolution: `interpret` runs; `compile` fails like the oracle
//!     without the compiler package (`EXECUTION_ERROR`, `error_kind=compile`);
//!     `auto` falls back to interpret with
//!     `auto_backend=interpret` + `compile_fallback_reason`; unknown modes
//!     answer `EXECUTION_ERROR` with `error_kind=mode`;
//!   * parse diagnostics map to the oracle's `Parse Error` 500; evaluation
//!     diagnostics (PYNE's raised exceptions) map to `EXECUTION_ERROR` with
//!     `error_kind=runtime`;
//!   * the success envelope is serialized against the frozen
//!     `response/run.schema.json` shape, with the plot-column packaging of
//!     PYNE's `_pack_interpret_plot_columns` (empty title -> `plot_<index>`,
//!     title dedupe, per-kind JSON cells, `plotcandle`/`plotbar` OHLC
//!     sub-columns, `hline` constant fill) and the response windowing of
//!     `backend/middleware/window.py`.
//!
//! Documented divergences (no frozen corpus case pins them):
//!
//!   * `drawings` is always `[]` — the engine's drawing records exist but the
//!     AXIS overlay export shape is a later phase;
//!   * `inputs` is always `[]` and `inputs` overrides are accepted but not
//!     applied — the engine records no `input.*` declarations yet;
//!   * `events` carries the engine's record fields (kind/id/direction/qty/
//!     price/bar_index + script_id/run_id), not the oracle's full
//!     `StrategyEvent.to_dict` set;
//!   * `script_name`/`script_type`/`overlay` keep the no-declaration defaults
//!     (`plot`/`indicator`/true) — the engine records no declaration metadata;
//!   * webhook URLs pass shape + literal-IP checks only (no DNS resolution:
//!     no network in tests; delivery belongs to the Python sidecar);
//!   * `alertcondition` evaluation records (the oracle's `alert_conditions`)
//!     are not exported.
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
const parser = pyne.parser;
const builtins = pyne.builtins;
const osal = @import("backend_osal");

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

/// Field-validation outcome shared with phase 3d (`backend/optimize.zig`
/// reuses the same validator kernel against `OPTIMIZE_SCHEMA`).
pub fn FieldOutcome(comptime T: type) type {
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
    if (try unknownFields(allocator, object, &schema_fields)) |err| return .{ .err = err };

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

pub fn requiredString(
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

pub fn optionalString(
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

pub fn optionalBool(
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
pub fn optionalInteger(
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

pub fn optionalObject(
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

pub fn requiredList(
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

pub fn optionalList(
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

pub fn missingField(allocator: Allocator, name: []const u8) Error!ValidationError {
    return .{
        .code = .missing_field,
        .message = try std.fmt.allocPrint(allocator, "Missing required field: '{s}'.", .{name}),
    };
}

pub fn invalidField(allocator: Allocator, name: []const u8, detail: []const u8) Error!ValidationError {
    return .{
        .code = .invalid_field,
        .message = try std.fmt.allocPrint(allocator, "Field '{s}' {s}.", .{ name, detail }),
    };
}

pub fn unknownFields(
    allocator: Allocator,
    object: std.json.ObjectMap,
    schema: []const []const u8,
) Error!?ValidationError {
    var extras: std.ArrayList([]const u8) = .empty;
    defer extras.deinit(allocator);

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        if (!isSchemaField(schema, entry.key_ptr.*)) {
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

fn isSchemaField(schema: []const []const u8, name: []const u8) bool {
    for (schema) |field| {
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

/// Validate/convert the inline `data` bar list (also reused by phase 3d
/// `backend/optimize.zig`, whose `data` items follow the same frozen bar
/// shape).
pub fn parseBars(allocator: Allocator, items: []const std.json.Value) Error!FieldOutcome([]BarIn) {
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

/// `_parse_run_libraries` — shared with phase 3d `backend/optimize.zig`.
pub fn parseLibraries(allocator: Allocator, items: []const std.json.Value) Error!FieldOutcome([]Library) {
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

// ---------------------------------------------------------------------------
// Interpret evaluation + response envelope (phase 3a-2)
// ---------------------------------------------------------------------------

/// Environment-shaped knobs for `executeRun`, mirroring the per-request env
/// reads of the oracle (`DATAFEED_ALLOW_INLINE_KEYS`,
/// `ALERT_WEBHOOK_ALLOW_PRIVATE`). Defaults are the oracle's env-unset
/// behavior; `main.zig` reads the environment into this once per process.
pub const Config = struct {
    allow_inline_keys: bool = false,
    allow_private_webhook: bool = false,
    /// Server-side default run timeout in seconds (oracle `PYNE_RUN_TIMEOUT`,
    /// default 30): the cooperative fuel budget every run gets when the
    /// request does not send `timeout_seconds`.
    default_timeout_seconds: f64 = 30.0,
    /// Cap for client-supplied `timeout_seconds` (oracle `PYNE_RUN_TIMEOUT_MAX`,
    /// default 120).
    max_timeout_seconds: f64 = 120.0,
};

/// Cooperative fuel per second of `timeout_seconds` (BACKEND-PLAN §7
/// decision 6): the budget counts bar iterations + builtin dispatches, so a
/// second of wall-clock buys this many cooperative checks. A conservative
/// instruction rate; documented as the deterministic proxy for the oracle's
/// wall-clock timeout (cooperative, no watchdog).
pub const fuel_per_second: f64 = 10_000_000.0;

/// Route status plus the fully serialized response body; `app.zig` attaches
/// the shared headers and error mapping is already baked into the body.
pub const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,
};

/// One JSON-safe packed series cell. Mirrors the oracle's capture-side cell
/// conversions (`_plot_numeric_cell`, `_coerce_plot_shape`, `_serialize_color`)
/// which the pack-ready kinds reuse verbatim.
const Cell = union(enum) {
    null_,
    true_,
    int: i64,
    float: f64,
    string: []const u8,

    fn write(self: Cell, js: *std.json.Stringify) Error!void {
        switch (self) {
            .null_ => try js.write(null),
            .true_ => try js.write(true),
            .int => |v| try js.write(v),
            .float => |v| try js.write(v),
            .string => |v| try js.write(v),
        }
    }
};

/// `_plot_numeric_cell` / `_coerce_plot_numeric`: floats and ints keep their
/// identity (NaN becomes null), bools widen to 0.0/1.0, strings and colors
/// pass through as text, anything else is null.
fn numericCell(v: eval.Value) Cell {
    return switch (v) {
        .na => .null_,
        .int => |i| .{ .int = i },
        .float => |f| if (std.math.isNan(f)) .null_ else .{ .float = f },
        .bool => |b| .{ .float = if (b) 1.0 else 0.0 },
        .string => |s| .{ .string = s },
        .color => |s| .{ .string = s },
        else => .null_,
    };
}

/// `_coerce_plot_shape`: shown cells are `true`, hidden cells are null.
fn shapeCell(v: eval.Value) Cell {
    return switch (v) {
        .na => .null_,
        .bool => |b| if (b) .true_ else .null_,
        .int => |i| if (i != 0) .true_ else .null_,
        .float => |f| if (!std.math.isNan(f) and f != 0.0) .true_ else .null_,
        .string => |s| if (s.len != 0) .true_ else .null_,
        .color => .true_,
        else => .null_,
    };
}

/// `_serialize_color`: text colors pass through, an int becomes a `#RRGGBB`
/// string, anything else is null.
fn colorCell(v: eval.Value, allocator: Allocator) Error!Cell {
    return switch (v) {
        .string => |s| if (s.len == 0) .null_ else .{ .string = s },
        .color => |s| .{ .string = s },
        .int => |i| blk: {
            if (i < 0 or i > 0xFFFFFF) break :blk .null_;
            const text = try std.fmt.allocPrint(allocator, "#{X:0>6}", .{@as(u32, @intCast(i))});
            break :blk .{ .string = text };
        },
        else => .null_,
    };
}

fn cellsFor(
    kind: []const u8,
    values: []const eval.Value,
    allocator: Allocator,
) Error![]Cell {
    const cells = try allocator.alloc(Cell, values.len);
    for (values, 0..) |v, i| {
        cells[i] = if (std.mem.eql(u8, kind, "bgcolor") or std.mem.eql(u8, kind, "barcolor"))
            try colorCell(v, allocator)
        else if (std.mem.eql(u8, kind, "plotshape") or std.mem.eql(u8, kind, "plotchar"))
            shapeCell(v)
        else
            numericCell(v);
    }
    return cells;
}

/// One packed series column (or a `plotcandle`/`plotbar` OHLC sub-column).
const SeriesEntry = struct {
    key: []const u8,
    cells: []const Cell,
};

/// One `plot_meta` entry, in the oracle's insertion order.
const MetaEntry = struct {
    key: []const u8,
    title: []const u8,
    color: ?[]const u8,
    linewidth: i64,
    index: usize,
    kind: []const u8,
    style: ?[]const u8 = null,
    orig_title: ?[]const u8 = null,
    close: ?[]const u8 = null,
    open: ?[]const u8 = null,
    high: ?[]const u8 = null,
    low: ?[]const u8 = null,
    plot1: ?[]const u8 = null,
    plot2: ?[]const u8 = null,
    price: ?f64 = null,
};

const Packed = struct {
    series: []SeriesEntry,
    meta: []MetaEntry,
    first: ?[]const Cell,
};

/// `pyne-zig` plot-column packaging, mirroring the oracle's
/// `_pack_interpret_plot_columns` + `_register_ohlc_site` column indexing:
/// an empty captured title becomes `plot_<index>`, titles dedupe as
/// `title_2`/`title_3`, and a `plotcandle`/`plotbar` site occupies four
/// column slots (parent close column + open/high/low sub-columns).
fn packPlots(allocator: Allocator, output: eval.EvalOutput) Error!Packed {
    var series: std.ArrayList(SeriesEntry) = .empty;
    errdefer series.deinit(allocator);
    var meta: std.ArrayList(MetaEntry) = .empty;
    errdefer meta.deinit(allocator);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(allocator);

    var pi: usize = 0;
    for (output.plots) |record| {
        const kind = record.kind;
        const is_ohlc = std.mem.eql(u8, kind, "plotcandle") or std.mem.eql(u8, kind, "plotbar");
        const key = try uniqueKey(allocator, &used, if (record.name.len == 0)
            try std.fmt.allocPrint(allocator, "plot_{d}", .{pi})
        else
            record.name);

        var parent_cells: []Cell = undefined;
        var open_cells: []Cell = undefined;
        var high_cells: []Cell = undefined;
        var low_cells: []Cell = undefined;
        if (is_ohlc) {
            parent_cells = try allocator.alloc(Cell, record.values.len);
            open_cells = try allocator.alloc(Cell, record.values.len);
            high_cells = try allocator.alloc(Cell, record.values.len);
            low_cells = try allocator.alloc(Cell, record.values.len);
            for (record.values, 0..) |v, i| {
                // The engine records the OHLC 4-tuple; the oracle keeps four
                // slots with close first (`_capture_ohlc_plot`).
                if (v == .tuple and v.tuple.len == 4) {
                    parent_cells[i] = numericCell(v.tuple[3]);
                    open_cells[i] = numericCell(v.tuple[0]);
                    high_cells[i] = numericCell(v.tuple[1]);
                    low_cells[i] = numericCell(v.tuple[2]);
                } else {
                    parent_cells[i] = .null_;
                    open_cells[i] = .null_;
                    high_cells[i] = .null_;
                    low_cells[i] = .null_;
                }
            }
        } else {
            parent_cells = try cellsFor(kind, record.values, allocator);
        }

        // `hline` fills null gaps with the first known price.
        if (std.mem.eql(u8, kind, "hline")) hlineFillConstant(parent_cells);

        var entry = MetaEntry{
            .key = key,
            .title = key,
            .color = metaColor(record.color),
            .linewidth = record.linewidth,
            .index = pi,
            .kind = kind,
        };
        if (record.style.len != 0) entry.style = record.style;
        if (record.name.len != 0 and !std.mem.eql(u8, record.name, key)) {
            entry.orig_title = record.name;
        }
        if (is_ohlc) {
            entry.open = try subColumnKey(allocator, key, "open");
            entry.high = try subColumnKey(allocator, key, "high");
            entry.low = try subColumnKey(allocator, key, "low");
            entry.close = key;
        }
        if (std.mem.eql(u8, kind, "hline")) {
            for (parent_cells) |cell| {
                if (cell == .float) {
                    entry.price = cell.float;
                    break;
                }
                if (cell == .int) {
                    entry.price = @floatFromInt(cell.int);
                    break;
                }
            }
        }

        try series.append(allocator, .{ .key = key, .cells = parent_cells });
        if (is_ohlc) {
            try series.append(allocator, .{ .key = entry.open.?, .cells = open_cells });
            try series.append(allocator, .{ .key = entry.high.?, .cells = high_cells });
            try series.append(allocator, .{ .key = entry.low.?, .cells = low_cells });
        }
        try meta.append(allocator, entry);

        // Four column slots for the OHLC families, one otherwise.
        pi += if (is_ohlc) 4 else 1;
    }

    // `fill()` records are all-null columns after the plot columns (the
    // engine keeps them separate from `plots`; the oracle interleaves by
    // creation — documented divergence).
    for (output.fills) |fill| {
        const key = try uniqueKey(allocator, &used, if (fill.title.len == 0)
            try std.fmt.allocPrint(allocator, "plot_{d}", .{pi})
        else
            fill.title);
        const cells = try allocator.alloc(Cell, output.bar_count);
        @memset(cells, .null_);

        const plot1 = try fillEdgeKey(&series, fill.plot1);
        const plot2 = try fillEdgeKey(&series, fill.plot2);
        const color_text = metaColor(fill.color);
        try series.append(allocator, .{ .key = key, .cells = cells });
        try meta.append(allocator, .{
            .key = key,
            .title = key,
            .color = color_text,
            .linewidth = 1,
            .index = pi,
            .kind = "fill",
            .plot1 = plot1,
            .plot2 = plot2,
        });
        pi += 1;
    }

    // `toOwnedSlice` resets the list, so capture the first column first.
    const first: ?[]const Cell = if (series.items.len == 0) null else series.items[0].cells;
    return .{
        .series = try series.toOwnedSlice(allocator),
        .meta = try meta.toOwnedSlice(allocator),
        .first = first,
    };
}

/// `_fill_edge_series_key`: the engine records plot handles as text; resolve
/// a handle to the packed series key of that column index. The packed list
/// includes `plotcandle`/`plotbar` sub-columns, so only parent columns count.
fn fillEdgeKey(series: *std.ArrayList(SeriesEntry), ref: []const u8) Error!?[]const u8 {
    const index = std.fmt.parseInt(usize, std.mem.trim(u8, ref, " \t\r\n"), 10) catch return null;
    var seen: usize = 0;
    for (series.items) |entry| {
        if (std.mem.indexOfScalar(u8, entry.key, '.') != null) continue;
        if (seen == index) return entry.key;
        seen += 1;
    }
    return null;
}

fn subColumnKey(allocator: Allocator, key: []const u8, part: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ key, part });
}

/// Title dedupe: `title`, `title_2`, `title_3`, … against the used-key set.
fn uniqueKey(allocator: Allocator, used: *std.StringHashMapUnmanaged(void), base: []const u8) Error![]const u8 {
    if (!used.contains(base)) {
        try used.put(allocator, base, {});
        return base;
    }
    var suffix: usize = 2;
    while (true) : (suffix += 1) {
        const candidate = try std.fmt.allocPrint(allocator, "{s}_{d}", .{ base, suffix });
        if (!used.contains(candidate)) {
            try used.put(allocator, candidate, {});
            return candidate;
        }
    }
}

/// `_hline_fill_constant`: every null gap becomes the first known price.
fn hlineFillConstant(cells: []Cell) void {
    var fill: ?Cell = null;
    var has_null = false;
    for (cells) |cell| {
        if (cell == .null_) {
            has_null = true;
        } else if (fill == null) {
            fill = cell;
        }
    }
    const value = fill orelse return;
    if (!has_null) return;
    for (cells) |*cell| {
        if (cell.* == .null_) cell.* = value;
    }
}

/// `_serialize_color` for the `plot_meta` color: text colors pass through,
/// everything else is null.
fn metaColor(v: eval.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| if (s.len == 0) null else s,
        .color => |s| s,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// /run execution
// ---------------------------------------------------------------------------

const Profile = struct {
    total_ms: f64,
    parse_ms: f64,
    eval_ms: f64,
    bars: usize,
    mode: []const u8,
};

/// The engine's diagnostic → oracle error mapping.
const ExecutionFailure = struct {
    kind: []const u8,
    message: []const u8,
};

/// `POST /run` after schema validation: oracle-ordered guards, interpret
/// evaluation, and the frozen `run.schema.json` response envelope.
pub fn executeRun(
    allocator: Allocator,
    request: RunRequest,
    config: Config,
) Error!HttpResponse {
    // Guards in `_execute_run_payload_inner` order.
    if (!config.allow_inline_keys and hasInlineKey(request.data_options)) {
        return plainError(allocator, .bad_request, "INLINE_KEYS_NOT_ALLOWED", "Inline API keys are not allowed. Use /datafeed/session instead.", null);
    }
    if (request.script.len == 0) {
        return plainError(allocator, .bad_request, "NO_SCRIPT", "No 'script' provided.", null);
    }
    if (request.data.len == 0) {
        return plainError(allocator, .bad_request, "NO_DATA", "No 'data' provided.", null);
    }
    if (webhookBlocked(request.webhook_url, config)) {
        return plainError(allocator, .bad_request, "WEBHOOK_URL_BLOCKED", "webhook_url is invalid or blocked (private/loopback/metadata hosts are not allowed). Use a public https URL or set ALERT_WEBHOOK_ALLOW_PRIVATE=1 for private demos.", null);
    }
    if (std.mem.trim(u8, request.data_source, " \t\r\n").len != 0) {
        // Fail-closed Zig-only guard: this build has no datafeed sidecar yet
        // (phase 6), so no data source can be configured.
        return plainError(allocator, .bad_request, "DATA_SOURCE_ERROR", "Failed to configure data source", null);
    }

    // Mode resolution (Runtime.run's dispatch).
    const mode = std.mem.trim(u8, request.mode, " \t\r\n");
    const auto_backend: []const u8 = "interpret";
    var compile_fallback_reason: ?[]const u8 = null;
    var resolved: []const u8 = request.mode;
    if (std.ascii.eqlIgnoreCase(mode, "interpret")) {
        resolved = "interpret";
    } else if (mode.len == 0 or std.ascii.eqlIgnoreCase(mode, "auto")) {
        resolved = "interpret";
        compile_fallback_reason = if (request.inputs == .object and request.inputs.object.count() > 0)
            "input.* overrides require interpret path"
        else
            "compiler package unavailable";
    } else if (std.ascii.eqlIgnoreCase(mode, "compile")) {
        const profile = Profile{
            .total_ms = 0.0,
            .parse_ms = 0.0,
            .eval_ms = 0.0,
            .bars = request.data.len,
            .mode = "compile",
        };
        return executionError(allocator, .{
            .kind = "compile",
            .message = "Compile mode unavailable: compiler package unavailable",
        }, &.{}, profile);
    } else {
        const message = try std.fmt.allocPrint(
            allocator,
            "Unknown mode: '{s}' (use interpret|compile|auto)",
            .{request.mode},
        );
        return plainError(allocator, .internal_server_error, "EXECUTION_ERROR", message, "mode");
    }

    // Parse. The Zig parser never fails on bad syntax — diagnostics are the
    // oracle's Parse Error.
    const total_start = monotonicMs();
    var parse_result = parser.parse(allocator, request.script) catch |err| return err;
    defer parse_result.deinit();
    const parse_ms = msSince(total_start);
    if (parse_result.diagnostics.len > 0) {
        const message = try std.fmt.allocPrint(
            allocator,
            "Parse Error: {s}",
            .{parse_result.diagnostics[0].message},
        );
        const profile = Profile{
            .total_ms = msSince(total_start),
            .parse_ms = parse_ms,
            .eval_ms = 0.0,
            .bars = request.data.len,
            .mode = "interpret",
        };
        return executionError(allocator, .{
            .kind = "parse",
            .message = message,
        }, &.{}, profile);
    }

    // Evaluate.
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(allocator);
    builtins.registerAll(&registry, allocator) catch |err| switch (err) {
        // Registration only allocates; the fuel checks live in dispatch and
        // the bar loop, neither of which registration reaches.
        error.BudgetExhausted => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };

    const bars = try request.toEvalBars(allocator);
    defer allocator.free(bars);

    // Cooperative fuel budget (owner decision 6): the request's
    // `timeout_seconds` — or the server default — becomes the combined
    // bar-iteration + dispatch budget. Exhaustion answers 504 (the
    // oracle's timed-out runs are 500 EXECUTION_ERROR + `timed_out`; the
    // owner chose 504 for the Zig port — recorded divergence).
    const timeout_seconds = @min(
        request.timeout_seconds orelse config.default_timeout_seconds,
        config.max_timeout_seconds,
    );
    const fuel: i64 = @intFromFloat(@max(0, timeout_seconds * fuel_per_second));

    const eval_start = monotonicMs();
    var run = eval.evalBarsWithOptions(allocator, parse_result.script, bars, &registry, .{
        .chart_symbol = request.symbol,
        .chart_timeframe = request.timeframe,
        .fuel = fuel,
    }) catch |err| switch (err) {
        error.BudgetExhausted => return timeoutResponse(allocator, parse_ms, total_start),
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer run.deinit();
    const eval_ms = msSince(eval_start);

    const output = run.output;
    if (output.diagnostics.len > 0) {
        const profile = Profile{
            .total_ms = msSince(total_start),
            .parse_ms = parse_ms,
            .eval_ms = eval_ms,
            .bars = output.bar_count,
            .mode = "interpret",
        };
        return executionError(
            allocator,
            .{ .kind = "runtime", .message = output.diagnostics[0].message },
            output.logs,
            profile,
        );
    }

    // Windowing (backend/middleware/window.py).
    const window = normalizeWindow(request.from_bar, request.to_bar, output.bar_count);

    const script_id = try sha256Prefix16(allocator, request.script);
    var run_id_bytes: [8]u8 = undefined;
    fillSecureRandom(&run_id_bytes) catch {
        // The run id is volatile (the contract harness normalizes it); a
        // clock-less zero keeps the response shape when the CSPRNG refuses.
        @memset(&run_id_bytes, 0);
    };
    const run_id = try std.fmt.allocPrint(allocator, "{x:0>16}", .{@as(u128, std.mem.readInt(u64, &run_id_bytes, .big))});

    const packed_plots = try packPlots(allocator, output);
    const profile = Profile{
        .total_ms = msSince(total_start),
        .parse_ms = parse_ms,
        .eval_ms = eval_ms,
        .bars = output.bar_count,
        .mode = "interpret",
    };

    return serializeSuccess(allocator, .{
        .output = output,
        .packed_plots = packed_plots,
        .script_id = script_id,
        .run_id = run_id,
        .mode = resolved,
        .data_source = if (std.mem.trim(u8, request.data_source, " \t\r\n").len != 0) request.data_source else "chart",
        .profile = profile,
        .auto_backend = auto_backend,
        .compile_fallback_reason = compile_fallback_reason,
        .window = window,
    });
}

const SuccessContext = struct {
    output: eval.EvalOutput,
    packed_plots: Packed,
    script_id: []const u8,
    run_id: []const u8,
    mode: []const u8,
    data_source: []const u8,
    profile: Profile,
    auto_backend: []const u8,
    compile_fallback_reason: ?[]const u8,
    window: ?Window,
};

const Window = struct {
    from_bar: usize,
    to_bar: usize,
    bars: usize,
};

/// `normalize_window`: null when the request is absent, degenerate, or the
/// whole dataset.
fn normalizeWindow(from_bar: ?i64, to_bar: ?i64, n_bars: usize) ?Window {
    if (n_bars == 0) return null;
    if (from_bar == null and to_bar == null) return null;

    var lo = clampIndex(from_bar, 0, n_bars);
    var hi = clampIndex(to_bar, n_bars - 1, n_bars);
    if (hi < lo) {
        const swap = lo;
        lo = hi;
        hi = swap;
    }
    if (lo == 0 and hi == n_bars - 1) return null;
    return .{
        .from_bar = lo,
        .to_bar = hi,
        .bars = hi - lo + 1,
    };
}

fn clampIndex(value: ?i64, fallback: usize, n_bars: usize) usize {
    const raw = value orelse return fallback;
    var index: i64 = raw;
    if (index < 0) index += @intCast(n_bars);
    if (index < 0) return 0;
    const bound: i64 = @intCast(n_bars - 1);
    if (index > bound) return n_bars - 1;
    return @intCast(index);
}

fn serializeSuccess(allocator: Allocator, ctx: SuccessContext) Error!HttpResponse {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };

    try js.beginObject();
    try js.objectField("status");
    try js.write("success");

    // plots — the first series column (windowed), or [].
    try js.objectField("plots");
    if (ctx.packed_plots.first) |cells| {
        try js.beginArray();
        for (windowSlice(Cell, cells, ctx.window)) |cell| try cell.write(&js);
        try js.endArray();
    } else {
        try js.beginArray();
        try js.endArray();
    }

    // series — every packed column, sliced to the window.
    try js.objectField("series");
    try js.beginObject();
    for (ctx.packed_plots.series) |entry| {
        try js.objectField(entry.key);
        try js.beginArray();
        for (windowSlice(Cell, entry.cells, ctx.window)) |cell| try cell.write(&js);
        try js.endArray();
    }
    try js.endObject();

    // plot_meta
    try js.objectField("plot_meta");
    try writePlotMeta(&js, ctx.packed_plots.meta);

    // events — the engine's record fields plus script/run ids.
    try js.objectField("events");
    try js.beginArray();
    for (ctx.output.strategy_events) |event| {
        if (ctx.window) |w| {
            const index: usize = @intCast(@max(event.bar_index, 0));
            if (index < w.from_bar or index > w.to_bar) continue;
        }
        try js.beginObject();
        try js.objectField("kind");
        try js.write(switch (event.kind) {
            .entry => "entry",
            .exit => "exit",
            .close => "close",
            .cancel => "cancel",
            .order => "order",
            .risk => "risk",
        });
        try js.objectField("id");
        try js.write(event.id);
        try js.objectField("direction");
        try js.write(event.direction);
        try js.objectField("qty");
        try writeValueCell(&js, event.qty);
        try js.objectField("price");
        try writeValueCell(&js, event.price);
        try js.objectField("bar_index");
        try js.write(event.bar_index);
        try js.objectField("script_id");
        try js.write(ctx.script_id);
        try js.objectField("run_id");
        try js.write(ctx.run_id);
        try js.endObject();
    }
    try js.endArray();

    // drawings — the AXIS overlay export is a later phase.
    try js.objectField("drawings");
    try js.beginArray();
    try js.endArray();

    // alerts — the engine's record fields in the oracle's AlertEvent shape.
    try js.objectField("alerts");
    try js.beginArray();
    for (ctx.output.alerts) |alert| {
        try js.beginObject();
        try js.objectField("message");
        try js.write(alert.message);
        try js.objectField("freq");
        try js.write(alert.freq);
        try js.objectField("bar_index");
        try js.write(alert.bar_index);
        try js.objectField("time");
        const index: usize = @intCast(@max(alert.bar_index, 0));
        if (index < ctx.output.bar_times.len) {
            try js.write(ctx.output.bar_times[index]);
        } else {
            try js.write(null);
        }
        if (alert.title.len != 0) {
            try js.objectField("title");
            try js.write(alert.title);
        }
        try js.objectField("source");
        try js.write(switch (alert.kind) {
            .alertcondition => "alertcondition",
            .alert => "alert",
        });
        try js.objectField("script_id");
        try js.write(ctx.script_id);
        try js.objectField("run_id");
        try js.write(ctx.run_id);
        try js.endObject();
    }
    try js.endArray();

    // inputs — the engine records no input.* declarations yet.
    try js.objectField("inputs");
    try js.beginArray();
    try js.endArray();

    try js.objectField("script_id");
    try js.write(ctx.script_id);
    try js.objectField("run_id");
    try js.write(ctx.run_id);
    try js.objectField("count");
    try js.write(@as(u64, ctx.output.bar_count));
    try js.objectField("mode");
    try js.write(ctx.mode);
    try js.objectField("data_source");
    try js.write(ctx.data_source);
    try js.objectField("overlay");
    try js.write(true);
    try js.objectField("script_name");
    try js.write("plot");

    try js.objectField("logs");
    try writeLogs(&js, ctx.output.logs);

    try js.objectField("profile");
    try writeProfile(&js, ctx.profile, ctx.window, false);

    // meta — the interpret result meta plus logs/profile, then the route's
    // plot_meta merge.
    try js.objectField("meta");
    try js.beginObject();
    try js.objectField("overlay");
    try js.write(true);
    try js.objectField("script_name");
    try js.write("plot");
    try js.objectField("script_type");
    try js.write("indicator");
    try js.objectField("inputs");
    try js.beginArray();
    try js.endArray();
    try js.objectField("max_boxes_count");
    try js.write(@as(i64, 50));
    try js.objectField("max_labels_count");
    try js.write(@as(i64, 50));
    try js.objectField("max_lines_count");
    try js.write(@as(i64, 50));
    try js.objectField("max_polylines_count");
    try js.write(@as(i64, 50));
    try js.objectField("logs");
    try writeLogs(&js, ctx.output.logs);
    try js.objectField("profile");
    try writeProfile(&js, ctx.profile, ctx.window, true);
    try js.objectField("plot_meta");
    try writePlotMeta(&js, ctx.packed_plots.meta);
    try js.endObject();

    // Auto-route diagnostics: the interpret mode never sets them; the auto
    // path always resolves to the interpret fallback in this build.
    if (ctx.compile_fallback_reason) |reason| {
        try js.objectField("auto_backend");
        try js.write(ctx.auto_backend);
        try js.objectField("compile_fallback_reason");
        try js.write(reason);
    }

    if (ctx.window) |w| {
        try js.objectField("window");
        try js.beginObject();
        try js.objectField("from_bar");
        try js.write(@as(u64, w.from_bar));
        try js.objectField("to_bar");
        try js.write(@as(u64, w.to_bar));
        try js.objectField("bars");
        try js.write(@as(u64, w.bars));
        try js.objectField("total_bars");
        try js.write(@as(u64, ctx.output.bar_count));
        try js.endObject();
    }

    try js.endObject();
    return .{ .status = .ok, .body = try aw.toOwnedSlice() };
}

fn windowSlice(comptime T: type, cells: []const T, window: ?Window) []const T {
    if (window) |w| {
        const end = @min(w.to_bar + 1, cells.len);
        if (w.from_bar >= end) return &.{};
        return cells[w.from_bar..end];
    }
    return cells;
}

fn writePlotMeta(js: *std.json.Stringify, entries: []const MetaEntry) Error!void {
    try js.beginObject();
    for (entries) |entry| {
        try js.objectField(entry.key);
        try js.beginObject();
        try js.objectField("title");
        try js.write(entry.title);
        try js.objectField("color");
        if (entry.color) |text| try js.write(text) else try js.write(null);
        try js.objectField("linewidth");
        try js.write(entry.linewidth);
        try js.objectField("index");
        try js.write(@as(u64, entry.index));
        try js.objectField("kind");
        try js.write(entry.kind);
        if (entry.style) |style| {
            try js.objectField("style");
            try js.write(style);
        }
        if (entry.orig_title) |orig| {
            try js.objectField("orig_title");
            try js.write(orig);
        }
        if (entry.plot1) |key| {
            try js.objectField("plot1");
            try js.write(key);
        }
        if (entry.plot2) |key| {
            try js.objectField("plot2");
            try js.write(key);
        }
        if (entry.close) |key| {
            try js.objectField("close");
            try js.write(key);
            try js.objectField("open");
            try js.write(entry.open.?);
            try js.objectField("high");
            try js.write(entry.high.?);
            try js.objectField("low");
            try js.write(entry.low.?);
        }
        if (entry.price) |price| {
            try js.objectField("price");
            try js.write(price);
        }
        try js.endObject();
    }
    try js.endObject();
}

fn writeLogs(js: *std.json.Stringify, logs: []const eval.LogRecord) Error!void {
    try js.beginArray();
    for (logs) |log| {
        try js.beginObject();
        try js.objectField("level");
        try js.write(switch (log.level) {
            .info => "info",
            .warning => "warning",
            .@"error" => "error",
        });
        try js.objectField("message");
        try js.write(log.message);
        try js.endObject();
    }
    try js.endArray();
}

fn writeProfile(
    js: *std.json.Stringify,
    profile: Profile,
    window: ?Window,
    in_meta: bool,
) Error!void {
    try js.beginObject();
    try js.objectField("total_ms");
    try js.write(round3(profile.total_ms));
    try js.objectField("bars");
    // `_mark_profile_windowed`: only the meta copy of the profile is rewritten
    // to the window length and flagged; the top-level profile keeps the full
    // evaluated bar count.
    const bars = if (in_meta) (if (window) |w| w.bars else profile.bars) else profile.bars;
    try js.write(@as(u64, bars));
    try js.objectField("mode");
    try js.write(profile.mode);
    try js.objectField("phases");
    try js.beginObject();
    try js.objectField("parse_ms");
    try js.write(round3(profile.parse_ms));
    try js.objectField("eval_ms");
    try js.write(round3(profile.eval_ms));
    try js.endObject();
    try js.objectField("lines");
    try js.beginArray();
    try js.endArray();
    if (in_meta and window != null) {
        try js.objectField("windowed");
        try js.write(true);
    }
    try js.endObject();
}

fn writeValueCell(js: *std.json.Stringify, v: eval.Value) Error!void {
    return switch (v) {
        .na => js.write(null),
        .int => |i| js.write(i),
        .float => |f| if (std.math.isNan(f)) js.write(null) else js.write(f),
        .bool => |b| js.write(b),
        .string => |s| js.write(s),
        else => js.write(null),
    };
}

/// The shared error envelope (oracle `_err_to_dict` shape), with an optional
/// `error_kind` passthrough (the unknown-mode body carries `error_kind=mode`
/// but no logs/profile/meta).
fn plainError(
    allocator: Allocator,
    status: std.http.Status,
    code: []const u8,
    message: []const u8,
    error_kind: ?[]const u8,
) Error!HttpResponse {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("status");
    try js.write("error");
    try js.objectField("code");
    try js.write(code);
    try js.objectField("message");
    try js.write(message);
    if (error_kind) |kind| {
        try js.objectField("error_kind");
        try js.write(kind);
    }
    try js.endObject();
    return .{ .status = status, .body = try aw.toOwnedSlice() };
}

/// `EXECUTION_ERROR` — the oracle's classified Runtime error body with the
/// attached logs/profile/meta (`_attach_logs_profile`).
/// The cooperative-budget timeout answer (owner decision 6): the oracle's
/// timed-out runs are 500 `EXECUTION_ERROR` + `timed_out: true`; the Zig
/// port answers 504 with the same body shape plus the `timed_out` flag —
/// the recorded divergence. `error_kind` is the runtime's timeout class.
fn timeoutResponse(allocator: Allocator, parse_ms: f64, total_start: i64) Error!HttpResponse {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("status");
    try js.write("error");
    try js.objectField("code");
    try js.write("EXECUTION_ERROR");
    try js.objectField("message");
    try js.write("Run timed out: the cooperative fuel budget was exhausted before the script finished evaluating");
    try js.objectField("error_kind");
    try js.write("timeout");
    try js.objectField("timed_out");
    try js.write(true);
    try js.objectField("logs");
    try js.beginArray();
    try js.endArray();
    try js.objectField("profile");
    try js.beginObject();
    try js.objectField("total_ms");
    try js.write(round3(msSince(total_start)));
    try js.objectField("parse_ms");
    try js.write(round3(parse_ms));
    try js.objectField("eval_ms");
    try js.write(round3(msSince(total_start)));
    try js.objectField("bars");
    try js.write(0);
    try js.objectField("mode");
    try js.write("interpret");
    try js.endObject();
    try js.objectField("meta");
    try js.beginObject();
    try js.objectField("timed_out");
    try js.write(true);
    try js.endObject();
    try js.endObject();
    return .{ .status = .gateway_timeout, .body = try aw.toOwnedSlice() };
}

fn executionError(
    allocator: Allocator,
    failure: ExecutionFailure,
    logs: []const eval.LogRecord,
    profile: Profile,
) Error!HttpResponse {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("status");
    try js.write("error");
    try js.objectField("code");
    try js.write("EXECUTION_ERROR");
    try js.objectField("message");
    try js.write(failure.message);
    try js.objectField("error_kind");
    try js.write(failure.kind);
    try js.objectField("logs");
    try writeLogs(&js, logs);
    try js.objectField("profile");
    try writeProfile(&js, profile, null, false);
    try js.objectField("meta");
    try js.beginObject();
    try js.objectField("logs");
    try writeLogs(&js, logs);
    try js.objectField("profile");
    try writeProfile(&js, profile, null, true);
    try js.endObject();
    try js.endObject();
    return .{ .status = .internal_server_error, .body = try aw.toOwnedSlice() };
}

// ---------------------------------------------------------------------------
// Guards
// ---------------------------------------------------------------------------

/// `DATAFEED_ALLOW_INLINE_KEYS` unset: reject `api_key`/`secret` inside
/// `data_options` (datafeed credentials flow through /datafeed/session).
fn hasInlineKey(data_options: std.json.Value) bool {
    if (data_options != .object) return false;
    return data_options.object.contains("api_key") or data_options.object.contains("secret");
}

/// `normalize_webhook_url` + `is_webhook_url_safe` with the documented
/// no-DNS divergence: http(s) scheme, host present, no userinfo, no blocked
/// hostname, no private/loopback/metadata literal IP.
fn webhookBlocked(raw: []const u8, config: Config) bool {
    const url = std.mem.trim(u8, raw, " \t\r\n");
    if (url.len == 0) return false;

    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return true;
    const scheme = url[0..scheme_end];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) {
        return true;
    }
    const rest = url[scheme_end + 3 ..];

    // Authority ends at the first path/query/fragment separator.
    var authority = rest;
    if (std.mem.indexOfAny(u8, rest, "/?#")) |end| authority = rest[0..end];
    if (authority.len == 0) return true;

    // Userinfo (user:pass@host) is rejected.
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return true;

    var host = authority;
    // Strip the port, keeping IPv6 brackets intact.
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return true;
        host = authority[1..close];
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
    }
    const hostname = std.mem.trim(u8, host, " \t\r\n");
    if (hostname.len == 0) return true;
    if (config.allow_private_webhook) return false;

    var lowered: [64]u8 = undefined;
    if (hostname.len > lowered.len) return false;
    const name = std.ascii.lowerString(lowered[0..hostname.len], hostname);
    const trailing = std.mem.trimEnd(u8, name, ".");

    const blocked_hosts = [_][]const u8{
        "localhost",
        "localhost.localdomain",
        "metadata",
        "metadata.google.internal",
        "metadata.gce.internal",
    };
    for (blocked_hosts) |blocked| {
        if (std.mem.eql(u8, trailing, blocked)) return true;
    }
    if (parseIpv4(trailing)) |ip| return ipv4Blocked(ip);
    if (trailing.len >= 2 and trailing[0] == '[' and trailing[trailing.len - 1] == ']') {
        // Bracketed IPv6 literal (uncommon in webhooks; treat conservatively).
        return true;
    }
    // Hostnames pass without DNS resolution (documented divergence); delivery
    // belongs to the Python sidecar.
    return false;
}

fn parseIpv4(text: []const u8) ?u32 {
    // Decimal IPv4 (`ipaddress.IPv4Address(int(host))`).
    if (std.mem.indexOfScalar(u8, text, '.') == null) {
        if (text.len == 0) return null;
        for (text) |c| {
            if (!std.ascii.isDigit(c)) return null;
        }
        const value = std.fmt.parseInt(u64, text, 10) catch return null;
        if (value > 0xFFFF_FFFF) return null;
        return @intCast(value);
    }
    var parts: [4]u8 = undefined;
    var count: usize = 0;
    var iterator = std.mem.splitScalar(u8, text, '.');
    while (iterator.next()) |part| {
        if (count == 4) return null;
        if (part.len == 0 or part.len > 3) return null;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return null;
        }
        const value = std.fmt.parseInt(u16, part, 10) catch return null;
        if (value > 255) return null;
        parts[count] = @intCast(value);
        count += 1;
    }
    if (count != 4) return null;
    return std.mem.readInt(u32, &parts, .big);
}

/// `_ip_is_blocked` for IPv4: loopback, private, link-local, reserved,
/// multicast, and unspecified networks never receive forwarded alerts.
fn ipv4Blocked(ip: u32) bool {
    const a = ip >> 24;
    const b = (ip >> 16) & 0xFF;
    const c = (ip >> 8) & 0xFF;
    return switch (a) {
        0 => true, // 0.0.0.0/8 — unspecified + "this" network
        10 => true, // private
        100 => b >= 64 and b <= 127, // 100.64.0.0/10 — CGNAT (reserved)
        127 => true, // loopback
        169 => b == 254, // link-local
        172 => b >= 16 and b <= 31, // private
        192 => b == 168 or (b == 0 and c == 0) or (b == 0 and c == 2), // private + 192.0.0.0/24 + TEST-NET-1
        198 => (b == 18 or b == 19) or (b == 51 and c == 100), // benchmarking + TEST-NET-2
        203 => b == 0 and c == 113, // TEST-NET-3 (203.0.113.0/24)
        224...255 => true, // multicast + reserved
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Host helpers
// ---------------------------------------------------------------------------

/// `hashlib.sha256(source).hexdigest()[:16]` — the oracle's stable script id.
fn sha256Prefix16(allocator: Allocator, source: []const u8) Error![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const digits = "0123456789abcdef";
    const out = try allocator.alloc(u8, 16);
    for (digest[0..8], 0..) |byte, i| {
        out[i * 2] = digits[byte >> 4];
        out[i * 2 + 1] = digits[byte & 0xF];
    }
    return out;
}

/// Monotonic milliseconds through the `backend_osal` seam — the same source
/// the Python timers read through `time.perf_counter()`.
fn monotonicMs() i64 {
    return osal.monotonicMs();
}

fn msSince(start_ms: i64) f64 {
    const now = monotonicMs();
    if (now < start_ms) return 0.0;
    return @as(f64, @floatFromInt(now - start_ms));
}

/// Python `round(x, 3)`.
fn round3(v: f64) f64 {
    return @round(v * 1000.0) / 1000.0;
}

/// OS CSPRNG bytes (`getrandom(2)` on Linux, `arc4random_buf` on macOS,
/// `RtlGenRandom` on Windows) through the `backend_osal` seam. The run id is
/// volatile and normalized by the contract harness.
fn fillSecureRandom(buffer: []u8) Error!void {
    osal.fillSecureRandom(buffer) catch return error.WriteFailed;
}

// ---------------------------------------------------------------------------
// POST /run/batch (phase 3b)
// ---------------------------------------------------------------------------

/// `RUN_BATCH_MAX_SCRIPTS` — the hard cap from the oracle.
pub const batch_max_scripts: usize = 8;

/// The `RUN_BATCH_SCHEMA` field names, in the Python dict's declaration order
/// (same first-error-wins precedence as `RUN_SCHEMA`). The batch schema is
/// flat: no `inputs`/`from_bar`/`to_bar`/`timeframe` — those stay per-script
/// defaults, so sending them is `400 UNKNOWN_FIELDS`.
pub const batch_schema_fields = [_][]const u8{
    "scripts",
    "data",
    "symbol",
    "data_source",
    "data_options",
    "mode",
    "profiler",
    "webhook_url",
    "forward_alerts",
    "alert_last_bar",
    "alert_batch",
    "libraries",
    "timeout_seconds",
};

/// Python `str.strip()` whitespace set.
const python_whitespace = " \t\r\n\x0b\x0c";

/// Validated `POST /run/batch` body — the flat schema only. Script entries
/// and bar cells normalize later, mirroring the oracle's route-level steps
/// (the schema helper is flat only). Everything borrows from the parsed
/// body, so the request arena owns the lifetime.
pub const BatchRequest = struct {
    scripts: []const std.json.Value,
    data: []const std.json.Value,
    symbol: []const u8 = "CHART",
    data_source: []const u8 = "",
    data_options: std.json.Value = .{ .object = .empty },
    mode: []const u8 = "auto",
    profiler: bool = false,
    webhook_url: []const u8 = "",
    forward_alerts: bool = true,
    alert_last_bar: bool = true,
    alert_batch: bool = true,
    libraries: []const std.json.Value = &.{},
    timeout_seconds: ?f64 = null,
};

pub const BatchParseResult = union(enum) {
    ok: BatchRequest,
    err: ValidationError,
};

/// Flat-schema validation for the batch body — the same `validate()`
/// semantics as `parseRunRequest`, against `RUN_BATCH_SCHEMA`.
pub fn parseBatchRequest(allocator: Allocator, value: std.json.Value) Error!BatchParseResult {
    const object = switch (value) {
        .object => |object| object,
        else => return .{ .err = try invalidBody(allocator) },
    };

    // Keep this sequence in RUN_BATCH_SCHEMA declaration order. The Python
    // validator returns the first missing/typed field error it sees.
    const scripts = switch (try requiredList(allocator, object, "scripts")) {
        .ok => |items| items,
        .err => |err| return .{ .err = err },
    };
    const data = switch (try requiredList(allocator, object, "data")) {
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
    const libraries = switch (try optionalList(allocator, object, "libraries")) {
        .ok => |items| items,
        .err => |err| return .{ .err = err },
    };
    const timeout_seconds = switch (try optionalNumber(allocator, object, "timeout_seconds")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };

    if (try unknownFields(allocator, object, &batch_schema_fields)) |err| return .{ .err = err };

    return .{ .ok = .{
        .scripts = scripts,
        .data = data,
        .symbol = symbol,
        .data_source = data_source,
        .data_options = data_options,
        .mode = mode,
        .profiler = profiler,
        .webhook_url = webhook_url,
        .forward_alerts = forward_alerts,
        .alert_last_bar = alert_last_bar,
        .alert_batch = alert_batch,
        .libraries = libraries,
        .timeout_seconds = timeout_seconds,
    } };
}

/// One normalized batch job — the oracle's `(sid, src)` pair.
pub const BatchJob = struct {
    id: []const u8,
    script: []const u8,
};

/// A batch-level guard failure — route codes beyond the shared validator's
/// four. `app.zig` renders these through the shared error envelope.
pub const BatchError = struct {
    code: []const u8,
    message: []const u8,
};

pub const BatchResult = union(enum) {
    err: BatchError,
    ok: HttpResponse,
};

const JobsOutcome = union(enum) { ok: []const BatchJob, err: BatchError };

/// Jobs normalization: a string entry runs as `script_{i}` (the oracle does
/// not blank-check string entries); an object entry needs a non-blank string
/// `script` and defaults its `id` to `script_{i}` when the `id` is missing,
/// blank, or not a string; anything else is `INVALID_SCRIPT`. `pub` for the
/// unit tests in `tests/backend_run_batch_test.zig` (named-module inline
/// tests are not collected by `zig build test`).
pub fn normalizeBatchJobs(allocator: Allocator, scripts: []const std.json.Value) Error!JobsOutcome {
    var jobs: std.ArrayList(BatchJob) = .empty;
    errdefer jobs.deinit(allocator);

    for (scripts, 0..) |item, index| {
        const default_id = try std.fmt.allocPrint(allocator, "script_{d}", .{index});
        switch (item) {
            .string => |text| {
                try jobs.append(allocator, .{ .id = default_id, .script = text });
            },
            .object => |entry| {
                const src = entry.get("script") orelse
                    return invalidBatchScript(allocator, index, "scripts[{d}].script must be a non-empty string.");
                if (src != .string or isPythonBlank(src.string))
                    return invalidBatchScript(allocator, index, "scripts[{d}].script must be a non-empty string.");
                var id: []const u8 = default_id;
                if (entry.get("id")) |raw_id| {
                    if (raw_id == .string and !isPythonBlank(raw_id.string)) id = raw_id.string;
                }
                try jobs.append(allocator, .{ .id = id, .script = src.string });
            },
            else => return invalidBatchScript(
                allocator,
                index,
                "scripts[{d}] must be a string or object with 'script'.",
            ),
        }
    }
    return .{ .ok = try jobs.toOwnedSlice(allocator) };
}

fn invalidBatchScript(
    allocator: Allocator,
    index: usize,
    comptime format: []const u8,
) Error!JobsOutcome {
    return .{ .err = .{
        .code = "INVALID_SCRIPT",
        .message = try std.fmt.allocPrint(allocator, format, .{index}),
    } };
}

fn isPythonBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, python_whitespace).len == 0;
}

/// One projected per-script result: the oracle's 12 success keys or the
/// sanitized `EXECUTION_ERROR` failure item.
const BatchItem = union(enum) {
    success: BatchSuccess,
    failure: BatchFailure,
};

const BatchSuccess = struct {
    id: []const u8,
    plots: std.json.Value,
    series: std.json.Value,
    plot_meta: std.json.Value,
    events: std.json.Value,
    drawings: std.json.Value,
    alerts: std.json.Value,
    script_id: std.json.Value,
    run_id: std.json.Value,
    count: std.json.Value,
    mode: std.json.Value,
};

const BatchFailure = struct {
    id: []const u8,
    message: []const u8,
};

/// `POST /run/batch` after the flat-schema validation. Guards in
/// `_run_pine_script_batch_inner` order, then one `executeRun` per job over
/// the shared bars; each response is parsed and projected to the frozen
/// `run_batch.schema.json` shapes. Batch-level divergences from the oracle
/// (none pinned by the frozen corpus):
///
///   * there is no inline-keys guard in the oracle's batch route, so the
///     per-script request carries `data_options = {}` — the batch options
///     would only feed the (absent) feed-config step, and passing them
///     through would leak `/run`'s `INLINE_KEYS_NOT_ALLOWED`;
///   * the shared bars are validated once against the strict frozen
///     `run.schema.json` bar shape (the recorded `/run` boundary,
///     generalized: a malformed bar is a clean 400, not eight identical
///     per-script failures; the oracle's flat schema only checks the list);
///   * `validate_free_run_bounds` is env-gated off in the oracle's frozen
///     feature view (`free_tier_limits: false`) and stays unported, matching
///     phase 3a;
///   * the per-script runtime never raises in this build, so the oracle's
///     generic `Script execution failed` branch only fires on an internally
///     unparseable run body; `timed_out`/`alert_conditions`/`alert_forward`
///     stay absent (no timeout budget and no delivery in this build).
pub fn executeBatch(allocator: Allocator, request: BatchRequest, config: Config) Error!BatchResult {
    if (request.scripts.len == 0) {
        return .{ .err = .{
            .code = "NO_SCRIPTS",
            .message = "Provide a non-empty 'scripts' array.",
        } };
    }
    if (request.scripts.len > batch_max_scripts) {
        return .{ .err = .{
            .code = "TOO_MANY_SCRIPTS",
            .message = try std.fmt.allocPrint(
                allocator,
                "At most {d} scripts per batch.",
                .{batch_max_scripts},
            ),
        } };
    }
    if (request.data.len == 0) {
        return .{ .err = .{ .code = "NO_DATA", .message = "No 'data' provided." } };
    }
    if (webhookBlocked(request.webhook_url, config)) {
        return .{ .err = .{
            .code = "WEBHOOK_URL_BLOCKED",
            .message = "webhook_url is invalid or blocked (private/loopback/metadata hosts are not allowed). Use a public https URL or set ALERT_WEBHOOK_ALLOW_PRIVATE=1 for private demos.",
        } };
    }
    const jobs = switch (try normalizeBatchJobs(allocator, request.scripts)) {
        .ok => |jobs| jobs,
        .err => |failure| return .{ .err = failure },
    };
    if (!isPythonBlank(request.data_source)) {
        // Fail-closed Zig-only guard: no datafeed sidecar exists yet
        // (phase 6), so no data source can be configured.
        return .{ .err = .{
            .code = "DATA_SOURCE_ERROR",
            .message = "Failed to configure data source",
        } };
    }

    // `symbol = data.get("symbol") or "CHART"` / `mode = data.get("mode") or
    // "auto"` — empty strings resolve to the defaults, like the oracle.
    const symbol = if (request.symbol.len == 0) "CHART" else request.symbol;
    const mode = if (request.mode.len == 0) "auto" else request.mode;
    const source_label = if (!isPythonBlank(request.data_source)) request.data_source else "chart";

    // The shared bars resolve once (the oracle's `resolve_request_sources`
    // step) and every job reuses them.
    const bars = switch (try parseBars(allocator, request.data)) {
        .ok => |bars| bars,
        .err => |err| return .{ .err = .{ .code = err.code.text(), .message = err.message } },
    };
    const libraries = switch (try parseLibraries(allocator, request.libraries)) {
        .ok => |parsed| parsed,
        .err => |err| return .{ .err = .{ .code = err.code.text(), .message = err.message } },
    };

    var results: std.ArrayList(BatchItem) = .empty;
    errdefer results.deinit(allocator);
    var ok: usize = 0;
    for (jobs) |job| {
        const item = try runBatchJob(allocator, job, bars, libraries, request, symbol, mode, config);
        if (item == .success) ok += 1;
        try results.append(allocator, item);
    }

    const total = results.items.len;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };

    // Key order mirrors the oracle: status, results, count, ok, data_source.
    try js.beginObject();
    try js.objectField("status");
    try js.write(if (ok == total) "success" else "partial");
    try js.objectField("results");
    try js.beginArray();
    for (results.items) |item| try writeBatchItem(&js, item);
    try js.endArray();
    try js.objectField("count");
    try js.write(@as(u64, total));
    try js.objectField("ok");
    try js.write(@as(u64, ok));
    try js.objectField("data_source");
    try js.write(source_label);
    try js.endObject();

    return .{ .ok = .{ .status = .ok, .body = try aw.toOwnedSlice() } };
}

fn runBatchJob(
    allocator: Allocator,
    job: BatchJob,
    bars: []BarIn,
    libraries: []Library,
    request: BatchRequest,
    symbol: []const u8,
    mode: []const u8,
    config: Config,
) Error!BatchItem {
    const per_script = RunRequest{
        .script = job.script,
        .data = bars,
        .symbol = symbol,
        .data_source = request.data_source,
        .data_options = .{ .object = .empty },
        .mode = mode,
        .inputs = .{ .object = .empty },
        .profiler = request.profiler,
        .webhook_url = request.webhook_url,
        .forward_alerts = request.forward_alerts,
        .alert_last_bar = request.alert_last_bar,
        .alert_batch = request.alert_batch,
        .libraries = libraries,
        .timeout_seconds = request.timeout_seconds,
    };
    const response = try executeRun(allocator, per_script, config);

    // Parse-and-project — the oracle keeps 12 keys of the runtime result
    // (`result.get(key, default)`), never the full REST envelope.
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, response.body, .{}) catch
        return .{ .failure = .{ .id = job.id, .message = "Script execution failed" } };
    const object = switch (value) {
        .object => |object| object,
        else => return .{ .failure = .{ .id = job.id, .message = "Script execution failed" } },
    };
    const status = object.get("status");
    if (status != null and status.? == .string and std.mem.eql(u8, status.?.string, "success")) {
        return .{ .success = .{
            .id = job.id,
            .plots = object.get("plots") orelse try emptyJsonArray(allocator),
            .series = object.get("series") orelse .{ .object = .empty },
            .plot_meta = object.get("plot_meta") orelse .{ .object = .empty },
            .events = object.get("events") orelse try emptyJsonArray(allocator),
            .drawings = object.get("drawings") orelse try emptyJsonArray(allocator),
            .alerts = object.get("alerts") orelse try emptyJsonArray(allocator),
            .script_id = object.get("script_id") orelse .{ .string = "" },
            .run_id = object.get("run_id") orelse .{ .string = "" },
            .count = object.get("count") orelse .{ .integer = 0 },
            .mode = object.get("mode") orelse .{ .string = mode },
        } };
    }

    // Per-script isolation: any failure collapses to `EXECUTION_ERROR` with
    // a sanitized message — the batch never leaks per-script codes like
    // `NO_SCRIPT`/`NO_DATA`/`INVALID_*`.
    const message = try sanitizeBatchError(allocator, plainString(object.get("message")));
    return .{ .failure = .{ .id = job.id, .message = message } };
}

fn writeBatchItem(js: *std.json.Stringify, item: BatchItem) Error!void {
    try js.beginObject();
    switch (item) {
        .success => |success| {
            // The oracle's insertion order: id, status, plots, series,
            // plot_meta, events, drawings, alerts, script_id, run_id,
            // count, mode — exactly these 12 keys.
            try js.objectField("id");
            try js.write(success.id);
            try js.objectField("status");
            try js.write("success");
            try js.objectField("plots");
            try js.write(success.plots);
            try js.objectField("series");
            try js.write(success.series);
            try js.objectField("plot_meta");
            try js.write(success.plot_meta);
            try js.objectField("events");
            try js.write(success.events);
            try js.objectField("drawings");
            try js.write(success.drawings);
            try js.objectField("alerts");
            try js.write(success.alerts);
            try js.objectField("script_id");
            try js.write(success.script_id);
            try js.objectField("run_id");
            try js.write(success.run_id);
            try js.objectField("count");
            try js.write(success.count);
            try js.objectField("mode");
            try js.write(success.mode);
        },
        .failure => |failure| {
            try js.objectField("id");
            try js.write(failure.id);
            try js.objectField("status");
            try js.write("error");
            try js.objectField("code");
            try js.write("EXECUTION_ERROR");
            try js.objectField("message");
            try js.write(failure.message);
        },
    }
    try js.endObject();
}

fn emptyJsonArray(allocator: Allocator) Allocator.Error!std.json.Value {
    return .{ .array = std.json.Array.init(allocator) };
}

/// `_MAX_ERROR_MSG_LEN` from the oracle.
const max_batch_error_len: usize = 500;

/// `_sanitize_error_for_response`: one-line client error — drop traceback
/// frames and internal `.py`-path lines (keeping the last survivor), cap at
/// 500 bytes + "...", and fall back to the oracle's generic text. `pub` for
/// the unit tests in `tests/backend_run_batch_test.zig`.
pub fn sanitizeBatchError(allocator: Allocator, raw: []const u8) Error![]const u8 {
    var last: []const u8 = "";
    var iterator = std.mem.splitScalar(u8, raw, '\n');
    while (iterator.next()) |line| {
        const s = std.mem.trim(u8, line, python_whitespace);
        if (s.len == 0) continue;
        if (isTracePrefix(s) or isInternalPathLine(s)) continue;
        last = s;
    }
    if (last.len == 0) return allocator.dupe(u8, "An error occurred");
    if (last.len <= max_batch_error_len) return allocator.dupe(u8, last);
    const out = try allocator.alloc(u8, max_batch_error_len + 3);
    @memcpy(out[0..max_batch_error_len], last[0..max_batch_error_len]);
    @memcpy(out[max_batch_error_len..], "...");
    return out;
}

fn isTracePrefix(line: []const u8) bool {
    const prefixes = [_][]const u8{
        "Traceback ",
        "File ",
        "During handling of",
        "The above exception",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, line, prefix)) return true;
    }
    return false;
}

/// `_INTERNAL_PATH_RE` approximation: a `.py` filename preceded by a path
/// separator with only filename characters in between (e.g. `/x/y.py` or
/// `File "/x/y.py", line 3`). The engine's own diagnostics never carry
/// source paths, so in practice the filter passes them through.
fn isInternalPathLine(line: []const u8) bool {
    var rest = line;
    if (std.mem.startsWith(u8, rest, "File \"")) rest = rest[6..];
    var index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rest, index, '/')) |separator| {
        if (pathRunEndsPy(rest[separator + 1 ..])) return true;
        index = separator + 1;
    }
    index = 0;
    while (std.mem.indexOfScalarPos(u8, rest, index, '\\')) |separator| {
        if (pathRunEndsPy(rest[separator + 1 ..])) return true;
        index = separator + 1;
    }
    return false;
}

fn pathRunEndsPy(after: []const u8) bool {
    var end: usize = 0;
    while (end < after.len and isPathWordChar(after[end])) end += 1;
    return end >= 3 and std.mem.eql(u8, after[end - 3 .. end], ".py");
}

fn isPathWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-';
}
