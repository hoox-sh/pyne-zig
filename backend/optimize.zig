// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `POST /optimize` — strategy hyperparameter search (backend phase 3d).
//!
//! Full port of the oracle's `execute_optimize_payload` (`backend/app.py`)
//! over `pynescript.optimize.run_study` + friends:
//!
//!   * `OPTIMIZE_SCHEMA` validation (the phase-3a validator kernel,
//!     declaration-order precedence, optional-null defaults,
//!     `UNKNOWN_FIELDS` after every schema field passes);
//!   * oracle guard order: `NO_SCRIPT` → `NO_DATA` → space parsing
//!     (`400 INVALID_SPACE`) → validation-mode check → `ValidationSpec`
//!     coercion (`400 INVALID_VALIDATION`);
//!   * `run_study`: the `strategy()` declaration regex, trial caps
//!     (`MAX_TRIALS` 200, `MAX_ENGINE_RUNS` 400 with `estimated_runs`
//!     pre-checks), seeded sampling, holdout / walk-forward / in-sample
//!     windows with warmup, `_mean_stats` fold aggregation, best-trial
//!     selection (max, first-wins, OOS-primary except in-sample), and the
//!     `StudyResult.to_dict()` key order;
//!   * samplers `random` / `grid` / `tpe` with `auto` → random below 20
//!     trials, TPE otherwise (startup randoms, good/bad split at γ=0.25,
//!     24 EI candidates, Gaussian-KDE likelihoods) — all drawing from the
//!     bit-exact CPython MT19937 in `backend/optimize_rng.zig`;
//!   * objectives `net_pnl` / `profit_factor` / `calmar` / `composite`
//!     plus the Python alias table; `score_stats` with the `min_trades`
//!     floor and `REJECT = -inf`;
//!   * `events_score.build_strategy_stats` pairing over the engine's
//!     `StrategyEventRecord` stream (see below);
//!   * `_optimize_error_http`: the user-input 400 codes and the 500
//!     `OPTIMIZE_ERROR` fallback.
//!
//! Event pairing maps `events_score.py` onto the engine's records: `kind`
//! is the record's enum rendered in lowercase; `.entry`/`.close` records
//! carry the fill price and pair, `.order` (no comment ⇒ a placement, not
//! a fill), `.exit`, `.cancel` and `.risk` records are skipped exactly
//! like the oracle's non-fill/exit-placement/cancel kinds, and the event
//! time is `bar_times[bar_index]` from the evaluated window.
//!
//! Documented divergences (none is pinned by the frozen corpus):
//!
//!   * the engine's `input.*` records no declaration bindings, so trial
//!     params and `fixed_inputs` are accepted and reported in `params` but
//!     NOT applied to the evaluation — every trial runs the script's
//!     default inputs (the accepted phase-3a divergence; `post_optimize`
//!     is insensitive: its trials have no closed trades either way);
//!   * `data` bars are validated strictly like `/run` (the oracle's
//!     optimize path leaves bar cells loose), so a malformed bar answers
//!     `400 INVALID_FIELD` instead of coercing; two-bad-things requests
//!     can therefore surface the bar error before `NO_SCRIPT`;
//!   * per-trial `error` strings carry the Zig engine's diagnostic text
//!     ("Parse Error: …" / runtime messages), not PYNE exception reprs;
//!     un-representable Python `int()` coercions in the validation dict
//!     answer `400 INVALID_VALIDATION` instead of Flask's HTML 500;
//!   * `libraries` / `fixed_inputs` are schema-validated and then unused
//!     (the engine has no library imports; see above);
//!   * a `null` seed draws OS entropy via `backend_osal` — CPython seeds
//!     from its own urandom read; both streams are nondeterministic;
//!   * the free-tier gates (`check_free_rate_limit`, `acquire_free_slot`,
//!     `validate_free_run_bounds`) stay unported, matching 3a/3b/3e;
//!   * `EMPTY_SPACE` / run-study `NO_DATA` are unreachable through the
//!     endpoint (space parsing rejects empty spaces first and the route
//!     answers flat `NO_DATA`), but stay mapped for `_optimize_error_http`.
//!
//! Lifetime: `executeOptimize` runs the study in a private arena and
//! serializes into the caller's allocator, so only the response body
//! outlives the call. Borrowed strings (`script`, `symbol`, space names)
//! alias the parsed request body.

const std = @import("std");
const pyne = @import("pyne");
const run_routes = @import("backend_run");
const osal = @import("backend_osal");
const rng_mod = @import("backend_optimize_rng");

const parser = pyne.parser;
const ast = pyne.ast;
const eval = pyne.eval;
const builtins = pyne.builtins;
const Mt19937 = rng_mod.Mt19937;

const Allocator = std.mem.Allocator;

/// Allocation failures plus the allocating JSON writer's failure.
pub const Error = Allocator.Error || std.Io.Writer.Error;

/// `pynescript.optimize.types`: hard study caps.
pub const max_trials: usize = 200;
pub const max_engine_runs: usize = 400;

/// `objective.REJECT`.
pub const reject_score: f64 = -std.math.inf(f64);

// ---------------------------------------------------------------------------
// OPTIMIZE_SCHEMA validation
// ---------------------------------------------------------------------------

/// The `OPTIMIZE_SCHEMA` field names in the Python dict's declaration
/// order (the validator reports the first failing field).
pub const schema_fields = [_][]const u8{
    "script",
    "data",
    "space",
    "n_trials",
    "sampler",
    "objective",
    "validation",
    "min_trades",
    "seed",
    "symbol",
    "oos_every_trial",
    "libraries",
    "fixed_inputs",
};

/// Validated `POST /optimize` body. Strings and JSON values borrow from
/// the parsed request body; `data`/`libraries` are caller-owned slices
/// freed by `deinit`.
pub const OptimizeRequest = struct {
    script: []const u8,
    data: []const run_routes.BarIn,
    /// Raw validated `space` object (parsed after the guards).
    space: std.json.Value,
    n_trials: i64 = 30,
    sampler: []const u8 = "auto",
    objective: []const u8 = "composite",
    validation: std.json.Value = .{ .object = .empty },
    min_trades: i64 = 5,
    seed: ?i64 = null,
    symbol: []const u8 = "CHART",
    oos_every_trial: bool = true,
    libraries: []const run_routes.Library = &.{},
    fixed_inputs: std.json.Value = .{ .object = .empty },

    pub fn deinit(self: OptimizeRequest, allocator: Allocator) void {
        allocator.free(self.data);
        allocator.free(self.libraries);
    }
};

pub const OptimizeParseResult = union(enum) {
    ok: OptimizeRequest,
    err: run_routes.ValidationError,

    pub fn deinit(self: OptimizeParseResult, allocator: Allocator) void {
        switch (self) {
            .ok => |request| request.deinit(allocator),
            .err => |err| allocator.free(err.message),
        }
    }
};

fn invalidBody(allocator: Allocator) Error!run_routes.ValidationError {
    return .{
        .code = .invalid_body,
        .message = try allocator.dupe(u8, "Request body must be a JSON object."),
    };
}

fn requiredObject(
    allocator: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) Error!run_routes.FieldOutcome(std.json.Value) {
    const value = object.get(name) orelse
        return .{ .err = try run_routes.missingField(allocator, name) };
    return switch (value) {
        // Required fields do not fall back on null (the Python validator's
        // optional-null rule is `required=False` only).
        .object => |object_value| .{ .ok = .{ .object = object_value } },
        else => .{ .err = try run_routes.invalidField(allocator, name, "must be an object") },
    };
}

/// Validate `value` against `OPTIMIZE_SCHEMA` and convert the inline bars
/// with the `/run` bar shape. The caller keeps the parsed JSON alive.
pub fn parseOptimizeRequest(allocator: Allocator, value: std.json.Value) Error!OptimizeParseResult {
    const object = switch (value) {
        .object => |object| object,
        else => return .{ .err = try invalidBody(allocator) },
    };

    const script = switch (try run_routes.requiredString(allocator, object, "script")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const data_items = switch (try run_routes.requiredList(allocator, object, "data")) {
        .ok => |items| items,
        .err => |err| return .{ .err = err },
    };
    const space = switch (try requiredObject(allocator, object, "space")) {
        .ok => |parsed| parsed,
        .err => |err| return .{ .err = err },
    };
    const n_trials = switch (try run_routes.optionalInteger(allocator, object, "n_trials")) {
        .ok => |number| number orelse 30,
        .err => |err| return .{ .err = err },
    };
    const sampler = switch (try run_routes.optionalString(allocator, object, "sampler", "auto")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const objective = switch (try run_routes.optionalString(allocator, object, "objective", "composite")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const validation = switch (try run_routes.optionalObject(allocator, object, "validation")) {
        .ok => |parsed| parsed,
        .err => |err| return .{ .err = err },
    };
    const min_trades = switch (try run_routes.optionalInteger(allocator, object, "min_trades")) {
        .ok => |number| number orelse 5,
        .err => |err| return .{ .err = err },
    };
    const seed = switch (try run_routes.optionalInteger(allocator, object, "seed")) {
        .ok => |number| number,
        .err => |err| return .{ .err = err },
    };
    const symbol = switch (try run_routes.optionalString(allocator, object, "symbol", "CHART")) {
        .ok => |text| text,
        .err => |err| return .{ .err = err },
    };
    const oos_every_trial = switch (try run_routes.optionalBool(allocator, object, "oos_every_trial", true)) {
        .ok => |flag| flag,
        .err => |err| return .{ .err = err },
    };
    const library_items = switch (try run_routes.optionalList(allocator, object, "libraries")) {
        .ok => |items| items,
        .err => |err| return .{ .err = err },
    };
    const fixed_inputs = switch (try run_routes.optionalObject(allocator, object, "fixed_inputs")) {
        .ok => |parsed| parsed,
        .err => |err| return .{ .err = err },
    };

    if (try run_routes.unknownFields(allocator, object, &schema_fields)) |err| {
        return .{ .err = err };
    }

    const data = switch (try run_routes.parseBars(allocator, data_items)) {
        .ok => |bars| bars,
        .err => |err| return .{ .err = err },
    };
    errdefer allocator.free(data);

    const libraries = switch (try run_routes.parseLibraries(allocator, library_items)) {
        .ok => |parsed| parsed,
        .err => |err| {
            allocator.free(data);
            return .{ .err = err };
        },
    };

    return .{ .ok = .{
        .script = script,
        .data = data,
        .space = space,
        .n_trials = n_trials,
        .sampler = sampler,
        .objective = objective,
        .validation = validation,
        .min_trades = min_trades,
        .seed = seed,
        .symbol = symbol,
        .oos_every_trial = oos_every_trial,
        .libraries = libraries,
        .fixed_inputs = fixed_inputs,
    } };
}

// ---------------------------------------------------------------------------
// Python scalar semantics
// ---------------------------------------------------------------------------

/// Python `round(x)` for floats → banker's rounding on the exact binary
/// value. Values beyond ±2^63 saturate (CPython has bignums; spaces never
/// range that far). `pub` for the unit tests.
pub fn pyRound(v: f64) i64 {
    if (std.math.isNan(v)) return 0;
    if (v >= 9.2233720368547748e18) return std.math.maxInt(i64);
    if (v <= -9.2233720368547748e18) return std.math.minInt(i64);
    const floor_v = @floor(v);
    const frac = v - floor_v;
    var rounded: f64 = floor_v;
    if (frac > 0.5) {
        rounded = floor_v + 1.0;
    } else if (frac == 0.5) {
        // Exactly representable half: round to the even neighbour.
        rounded = if (@mod(floor_v, 2.0) == 0) floor_v else floor_v + 1.0;
    }
    return @intFromFloat(rounded);
}

/// Python `str()` of a JSON scalar for the validation-mode extraction
/// (containers render the same approximation `backend/ws_run.zig` uses).
pub fn pythonStr(allocator: Allocator, value: std.json.Value) Error![]const u8 {
    return switch (value) {
        .null => allocator.dupe(u8, "None"),
        .bool => |flag| allocator.dupe(u8, if (flag) "True" else "False"),
        .integer => |number| try std.fmt.allocPrint(allocator, "{d}", .{number}),
        .float => |number| try pythonFloatRepr(allocator, number),
        .number_string => |text| allocator.dupe(u8, text),
        .string => |text| allocator.dupe(u8, text),
        .array => |array| if (array.items.len == 0)
            allocator.dupe(u8, "[]")
        else
            allocator.dupe(u8, "[…]"),
        .object => allocator.dupe(u8, "{…}"),
    };
}

/// Python `str(float)`: shortest repr with at least one fractional digit.
fn pythonFloatRepr(allocator: Allocator, number: f64) Error![]const u8 {
    if (std.math.isNan(number)) return allocator.dupe(u8, "nan");
    if (std.math.isInf(number)) {
        return allocator.dupe(u8, if (number > 0) "inf" else "-inf");
    }
    var buffer: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch
        return allocator.dupe(u8, "float");
    if (std.mem.indexOfAny(u8, text, ".eE") != null) return allocator.dupe(u8, text);
    return std.fmt.allocPrint(allocator, "{s}.0", .{text});
}

/// CPython `repr()` of a short ASCII string for the oracle's `!r` message
/// fields (objective/sampler/mode errors).
pub fn pythonRepr(allocator: Allocator, text: []const u8) Error![]const u8 {
    const has_single = std.mem.indexOfScalar(u8, text, '\'') != null;
    const has_double = std.mem.indexOfScalar(u8, text, '"') != null;
    const quote: u8 = if (has_single and !has_double) '"' else '\'';
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, quote);
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (c == quote) {
                    try out.append(allocator, '\\');
                    try out.append(allocator, quote);
                } else if (c < 0x20 or c == 0x7f) {
                    try out.print(allocator, "\\x{x:0>2}", .{c});
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, quote);
    return out.toOwnedSlice(allocator);
}

/// Python `int(x)` on JSON values; `error.Coercion` mirrors the
/// `ValueError`/`TypeError` the endpoint maps to `INVALID_VALIDATION`.
const CoercionError = error{Coercion};

fn pythonIntValue(value: std.json.Value) CoercionError!i64 {
    return switch (value) {
        .integer => |number| number,
        .float => |number| floatToIntTrunc(number),
        .bool => |flag| @intFromBool(flag),
        .string => |text| blk: {
            const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
            break :blk std.fmt.parseInt(i64, trimmed, 10) catch return error.Coercion;
        },
        .number_string => |text| blk: {
            const number = std.fmt.parseFloat(f64, text) catch return error.Coercion;
            break :blk floatToIntTrunc(number);
        },
        else => return error.Coercion,
    };
}

fn floatToIntTrunc(number: f64) CoercionError!i64 {
    if (std.math.isNan(number)) return error.Coercion;
    if (number >= 9.2233720368547748e18 or number <= -9.2233720368547748e18) {
        // CPython raises OverflowError (a Flask 500); answered as a clean
        // coercion failure instead — documented divergence.
        return error.Coercion;
    }
    return @intFromFloat(@trunc(number));
}

fn pythonFloatValue(value: std.json.Value) CoercionError!f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .bool => |flag| if (flag) 1.0 else 0.0,
        .string => |text| blk: {
            const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
            break :blk std.fmt.parseFloat(f64, trimmed) catch return error.Coercion;
        },
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return error.Coercion,
        else => return error.Coercion,
    };
}

/// `_opt_int(d, key, default)`: missing/None keep the default.
fn optInt(object: std.json.ObjectMap, key: []const u8, default: i64) CoercionError!i64 {
    const value = object.get(key) orelse return default;
    if (value == .null) return default;
    return pythonIntValue(value);
}

fn optFloat(object: std.json.ObjectMap, key: []const u8, default: f64) CoercionError!f64 {
    const value = object.get(key) orelse return default;
    if (value == .null) return default;
    return pythonFloatValue(value);
}

// ---------------------------------------------------------------------------
// Search space (`pynescript/optimize/space.py`)
// ---------------------------------------------------------------------------

pub const ParamKind = enum { int, float, bool, categorical };

pub const ParamValue = union(enum) {
    int: i64,
    float: f64,
    boolean: bool,
    string: []const u8,
};

pub const ParamSpec = struct {
    name: []const u8,
    kind: ParamKind,
    min: ?f64 = null,
    max: ?f64 = null,
    step: ?f64 = null,
    choices: []const ParamValue = &.{},
};

pub const SearchSpace = struct {
    params: []const ParamSpec,
};

/// One clamped `name → value` pair in space declaration order (the Python
/// dicts are insertion-ordered the same way).
pub const ParamAssignment = struct {
    name: []const u8,
    value: ParamValue,
};

/// Python `==` across `int | float | bool | str`: the numeric types compare
/// numerically (`True == 1`), strings only equal strings.
pub fn valuesEqual(a: ParamValue, b: ParamValue) bool {
    return switch (a) {
        .int => |ai| switch (b) {
            .int => |bi| ai == bi,
            .float => |bf| @as(f64, @floatFromInt(ai)) == bf,
            .boolean => |bb| @as(f64, @floatFromInt(ai)) == @as(f64, if (bb) 1.0 else 0.0),
            .string => false,
        },
        .float => |af| switch (b) {
            .int => |bi| af == @as(f64, @floatFromInt(bi)),
            .float => |bf| af == bf,
            .boolean => |bb| af == @as(f64, if (bb) 1.0 else 0.0),
            .string => false,
        },
        .boolean => |ab| switch (b) {
            .int => |bi| @as(f64, if (ab) 1.0 else 0.0) == @as(f64, @floatFromInt(bi)),
            .float => |bf| @as(f64, if (ab) 1.0 else 0.0) == bf,
            .boolean => |bb| ab == bb,
            .string => false,
        },
        .string => |as_| switch (b) {
            .string => |bs| std.mem.eql(u8, as_, bs),
            else => false,
        },
    };
}

/// A hashable key mirroring `valuesEqual` (integral floats and bools share
/// the numeric tag, so `1`, `1.0` and `true` collide like Python's `==`).
fn appendValueKey(out: *std.ArrayList(u8), allocator: Allocator, value: ParamValue) Error!void {
    switch (value) {
        .int => |i| try out.print(allocator, "n{d}", .{i}),
        .float => |f| {
            if (std.math.isFinite(f) and @abs(f) < 9007199254740992.0 and @floor(f) == f) {
                try out.print(allocator, "n{d}", .{@as(i64, @intFromFloat(f))});
            } else {
                try out.print(allocator, "n{d}", .{f});
            }
        },
        .boolean => |b| try out.print(allocator, "n{d}", .{@as(i64, if (b) 1 else 0)}),
        .string => |s| try out.print(allocator, "s{s}", .{s}),
    }
}

/// `_as_float`: bool/None (and non-numeric strings) are `None`; int/float
/// pass; strings parse.
fn paramAsFloat(value: ParamValue) ?f64 {
    return switch (value) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .string => |text| std.fmt.parseFloat(f64, std.mem.trim(u8, text, " \t\r\n\x0b\x0c")) catch null,
        else => null,
    };
}

fn jsonScalarToParamValue(arena: Allocator, value: std.json.Value) Error!?ParamValue {
    _ = arena;
    return switch (value) {
        .integer => |number| .{ .int = number },
        .float => |number| .{ .float = number },
        .bool => |flag| .{ .boolean = flag },
        .string => |text| .{ .string = text },
        // `_as_choices` stringifies anything else (Python `str(item)`).
        .null => .{ .string = "None" },
        .number_string => |text| .{ .string = text },
        .array => |array| .{ .string = if (array.items.len == 0) "[]" else "[…]" },
        .object => .{ .string = "{…}" },
    };
}

/// `_as_choices`: non-list/empty → null; scalars keep their JSON identity,
/// containers stringify. Empty result → null.
fn parseChoices(arena: Allocator, raw: ?std.json.Value) Error!?[]const ParamValue {
    const value = raw orelse return null;
    if (value != .array) return null;
    const items = value.array.items;
    if (items.len == 0) return null;

    var choices: std.ArrayList(ParamValue) = .empty;
    errdefer choices.deinit(arena);
    for (items) |item| {
        // NaN floats are excluded (`item != item`); Zig's JSON parser
        // cannot produce a NaN float literal, so the guard is structural.
        if (item == .float and std.math.isNan(item.float)) continue;
        const converted = try jsonScalarToParamValue(arena, item);
        try choices.append(arena, converted orelse continue);
    }
    if (choices.items.len == 0) return null;
    return try choices.toOwnedSlice(arena);
}

/// The space payload items: a `{params|parameters: [...]}` object (Python
/// `or` skips empty lists) or a bare list; anything else is invalid.
fn spaceItems(raw: std.json.Value) ?[]const std.json.Value {
    return switch (raw) {
        .object => |object| blk: {
            // `raw.get("params") or raw.get("parameters") or []` — Python
            // `or` skips empty lists too.
            for ([_][]const u8{ "params", "parameters" }) |key| {
                if (object.get(key)) |value| {
                    if (value == .array and value.array.items.len > 0) {
                        break :blk value.array.items;
                    }
                }
            }
            break :blk &[_]std.json.Value{};
        },
        .array => |array| array.items,
        else => null,
    };
}

/// Python truthiness for JSON values (`or` chains skip falsy entries).
fn jsonTruthy(value: std.json.Value) bool {
    return switch (value) {
        .null => false,
        .bool => |flag| flag,
        .integer => |number| number != 0,
        .float => |number| number != 0.0,
        .number_string => |text| blk: {
            const number = std.fmt.parseFloat(f64, text) catch break :blk text.len != 0;
            break :blk number != 0;
        },
        .string => |text| text.len != 0,
        .array => |array| array.items.len != 0,
        .object => |object| object.count() != 0,
    };
}

fn paramNameOf(arena: Allocator, mapping: std.json.ObjectMap) Error!?[]const u8 {
    // `str(raw.get("name") or raw.get("title") or raw.get("id") or "").strip()`
    for ([_][]const u8{ "name", "title", "id" }) |key| {
        const value = mapping.get(key) orelse continue;
        if (!jsonTruthy(value)) continue;
        const text = try pythonStr(arena, value);
        const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
        if (trimmed.len == 0) continue;
        return trimmed;
    }
    return null;
}

fn kindOf(arena: Allocator, mapping: std.json.ObjectMap) Error!?ParamKind {
    // `str(raw.get("kind") or raw.get("type") or "float").strip().lower()`
    var kind_raw: []const u8 = "float";
    for ([_][]const u8{ "kind", "type" }) |key| {
        if (mapping.get(key)) |value| {
            if (jsonTruthy(value)) {
                kind_raw = try pythonStr(arena, value);
                break;
            }
        }
    }
    const trimmed = std.mem.trim(u8, kind_raw, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0 or trimmed.len > 64) return null;
    var buffer: [64]u8 = undefined;
    const lowered = std.ascii.lowerString(buffer[0..trimmed.len], trimmed);
    if (std.mem.eql(u8, lowered, "price")) return .float;
    if (std.mem.eql(u8, lowered, "int")) return .int;
    if (std.mem.eql(u8, lowered, "float")) return .float;
    if (std.mem.eql(u8, lowered, "bool")) return .bool;
    if (std.mem.eql(u8, lowered, "enum") or std.mem.eql(u8, lowered, "categorical") or
        std.mem.eql(u8, lowered, "select") or std.mem.eql(u8, lowered, "string"))
    {
        return .categorical;
    }
    return null;
}

fn boundOf(mapping: std.json.ObjectMap, primary: []const u8, fallback: []const u8) ?f64 {
    // `raw.get(p) if raw.get(p) is not None else raw.get(f)` then `_as_float`.
    for ([_][]const u8{ primary, fallback }) |key| {
        if (mapping.get(key)) |value| {
            if (value == .null) continue;
            return switch (value) {
                .integer => |number| @floatFromInt(number),
                .float => |number| number,
                .string => |text| std.fmt.parseFloat(
                    f64,
                    std.mem.trim(u8, text, " \t\r\n\x0b\x0c"),
                ) catch null,
                else => null,
            };
        }
    }
    return null;
}

/// `param_from_mapping` — any failure is the caller's `INVALID_SPACE`.
fn paramFromMapping(arena: Allocator, mapping: std.json.ObjectMap) Error!?ParamSpec {
    const name = (try paramNameOf(arena, mapping)) orelse return null;

    const kind = (try kindOf(arena, mapping)) orelse return null;

    const raw_choices = mapping.get("choices") orelse mapping.get("options");
    const choices = try parseChoices(arena, raw_choices);

    if (kind == .bool) {
        var bool_choices = try arena.alloc(ParamValue, 2);
        bool_choices[0] = .{ .boolean = false };
        bool_choices[1] = .{ .boolean = true };
        return .{ .name = name, .kind = .bool, .choices = bool_choices };
    }
    if (kind == .categorical) {
        const list = choices orelse return null;
        return .{ .name = name, .kind = .categorical, .choices = list };
    }

    var lo = boundOf(mapping, "min", "minval");
    var hi = boundOf(mapping, "max", "maxval");
    const step: ?f64 = if (mapping.get("step")) |value| switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .string => |text| std.fmt.parseFloat(
            f64,
            std.mem.trim(u8, text, " \t\r\n\x0b\x0c"),
        ) catch null,
        else => null,
    } else null;

    if (lo == null or hi == null) return null;
    if (hi.? < lo.?) {
        const swap = lo.?;
        lo = hi.?;
        hi = swap;
    }
    if (lo.? == hi.?) return null;
    return .{ .name = name, .kind = kind, .min = lo, .max = hi, .step = step };
}

/// The space outcome for a parsed payload.
pub const ParsedSpace = union(enum) {
    ok: SearchSpace,
    err: void,
};

pub fn parseSpace(arena: Allocator, raw: std.json.Value) Error!ParsedSpace {
    const items = spaceItems(raw) orelse return .{ .err = {} };
    if (items.len == 0) return .{ .err = {} };

    var params: std.ArrayList(ParamSpec) = .empty;
    errdefer params.deinit(arena);
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(arena);

    for (items) |item| {
        if (item != .object) return .{ .err = {} };
        const spec = (try paramFromMapping(arena, item.object)) orelse return .{ .err = {} };
        for (seen.items) |existing| {
            if (std.mem.eql(u8, existing, spec.name)) return .{ .err = {} };
        }
        try seen.append(arena, spec.name);
        try params.append(arena, spec);
    }

    return .{ .ok = .{ .params = try params.toOwnedSlice(arena) } };
}

/// `clamp_value` — project `value` onto the spec (bounds, step, choices).
pub fn clampValue(spec: ParamSpec, value: ParamValue) ParamValue {
    switch (spec.kind) {
        .bool => {
            switch (value) {
                .string => |text| {
                    var buffer: [16]u8 = undefined;
                    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
                    if (trimmed.len > buffer.len) return .{ .boolean = false };
                    const lowered = std.ascii.lowerString(buffer[0..trimmed.len], trimmed);
                    return .{ .boolean = std.mem.eql(u8, lowered, "1") or
                        std.mem.eql(u8, lowered, "true") or
                        std.mem.eql(u8, lowered, "yes") or
                        std.mem.eql(u8, lowered, "on") };
                },
                .int => |i| return .{ .boolean = i != 0 },
                .float => |f| return .{ .boolean = f != 0.0 },
                .boolean => |b| return .{ .boolean = b },
            }
        },
        .categorical => {
            const choices = spec.choices;
            for (choices) |choice| {
                if (valuesEqual(choice, value)) return value;
            }
            if (choices.len > 0) return choices[0];
            return value;
        },
        .int, .float => {},
    }

    var num = paramAsFloat(value) orelse spec.min orelse 0.0;
    const lo = spec.min orelse num;
    const hi = spec.max orelse num;
    num = @min(hi, @max(lo, num));
    if (spec.step) |step| {
        if (step > 0) {
            const steps = pyRound((num - lo) / step);
            num = lo + @as(f64, @floatFromInt(steps)) * step;
            if (num > hi) {
                const floors = @floor((hi - lo) / step);
                num = lo + floors * step;
            }
        }
    }
    if (spec.kind == .int) return .{ .int = pyRound(num) };
    return .{ .float = num };
}

/// `clamp_params` — clamp a full assignment in space order. The caller
/// owns the returned slice.
pub fn clampParams(arena: Allocator, space: SearchSpace, values: []const ParamAssignment) Error![]ParamAssignment {
    const out = try arena.alloc(ParamAssignment, space.params.len);
    for (space.params, 0..) |spec, index| {
        var raw: ?ParamValue = null;
        for (values) |assignment| {
            if (std.mem.eql(u8, assignment.name, spec.name)) {
                raw = assignment.value;
                break;
            }
        }
        const value = clampValue(spec, raw orelse .{ .int = 0 });
        out[index] = .{ .name = spec.name, .value = value };
    }
    return out;
}

/// `_axis_cardinality` with `max_points` (grid uses 16, `grid_size` 32).
pub fn axisCardinality(spec: ParamSpec, max_points: usize) usize {
    switch (spec.kind) {
        .bool => return 2,
        .categorical => return @max(1, spec.choices.len),
        .int, .float => {},
    }
    const lo = spec.min orelse 0.0;
    const hi = spec.max orelse lo;
    if (spec.step) |step| {
        if (step > 0) {
            const n = @as(usize, @intCast(@max(1, pyRound((hi - lo) / step)))) + 1;
            return @max(1, @min(n, max_points));
        }
    }
    if (spec.kind == .int) {
        // `max(1, round(hi) - round(lo) + 1)` — the max applies to the
        // whole span (round(0.5) is 0 under banker's rounding).
        const span = @as(i64, pyRound(hi)) -% @as(i64, pyRound(lo)) +% 1;
        const n: usize = @intCast(@max(1, span));
        return @max(1, @min(n, max_points));
    }
    return @max(2, @min(max_points, 8));
}

// ---------------------------------------------------------------------------
// Objectives (`pynescript/optimize/objective.py`)
// ---------------------------------------------------------------------------

pub const ObjectiveId = enum { net_pnl, profit_factor, calmar, composite };

pub const ObjectiveOutcome = union(enum) {
    ok: ObjectiveId,
    err: []const u8,
};

/// `parse_objective` — aliases then the fixed set; the error text keeps
/// the Python `repr` of the raw name.
pub fn parseObjective(arena: Allocator, raw: []const u8) Error!ObjectiveOutcome {
    const base = if (raw.len == 0) "composite" else raw;
    const trimmed = std.mem.trim(u8, base, " \t\r\n\x0b\x0c");
    if (trimmed.len > 128) {
        const message = try std.fmt.allocPrint(
            arena,
            "unknown objective: {s}",
            .{try pythonRepr(arena, raw)},
        );
        return .{ .err = message };
    }
    // lower + replace(" ", "_")
    var normalized: [128]u8 = undefined;
    var length: usize = 0;
    for (std.ascii.lowerString(normalized[0..trimmed.len], trimmed)) |c| {
        normalized[length] = if (c == ' ') '_' else c;
        length += 1;
    }
    const s = normalized[0..length];

    const aliases = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "pnl", .to = "net_pnl" },
        .{ .from = "net", .to = "net_pnl" },
        .{ .from = "profit", .to = "net_pnl" },
        .{ .from = "pf", .to = "profit_factor" },
        .{ .from = "profitfactor", .to = "profit_factor" },
        .{ .from = "dd", .to = "calmar" },
        .{ .from = "calmar_like", .to = "calmar" },
    };
    for (aliases) |alias| {
        if (std.mem.eql(u8, s, alias.from)) {
            return .{ .ok = std.meta.stringToEnum(ObjectiveId, alias.to).? };
        }
    }
    if (std.meta.stringToEnum(ObjectiveId, s)) |objective| return .{ .ok = objective };
    const message = try std.fmt.allocPrint(
        arena,
        "unknown objective: {s}",
        .{try pythonRepr(arena, raw)},
    );
    return .{ .err = message };
}

/// `score_stats` — higher is better; `REJECT` (`-inf`) when the trial is
/// invalid.
pub fn scoreStats(stats: ?StrategyStats, objective: ObjectiveId, min_trades: i64) f64 {
    const s = stats orelse return reject_score;
    if (s.trades < @max(0, min_trades)) return reject_score;
    switch (objective) {
        .net_pnl => return s.total_pnl,
        .profit_factor => {
            const pf = s.profit_factor;
            if (!std.math.isFinite(pf)) {
                return if (pf > 0) 1.0e6 else reject_score;
            }
            return pf;
        },
        .calmar => {
            const dd = @max(s.max_dd, 1e-9);
            return s.total_pnl / dd;
        },
        .composite => {
            const pnl = s.total_pnl;
            const trades = @max(s.trades, 1);
            const dd = @max(s.max_dd, 0.0);
            const sign: f64 = if (pnl >= 0) 1.0 else -1.0;
            return sign * @abs(pnl) * @sqrt(@as(f64, @floatFromInt(trades))) / (1.0 + dd);
        },
    }
}

// ---------------------------------------------------------------------------
// Validation windows (`pynescript/optimize/walk_forward.py`)
// ---------------------------------------------------------------------------

pub const ValidationSpec = struct {
    mode: []const u8 = "holdout",
    holdout_frac: f64 = 0.3,
    train_bars: i64 = 200,
    test_bars: i64 = 50,
    step_bars: i64 = 50,
    warmup_bars: i64 = 0,
};

pub fn isValidationMode(mode: []const u8) bool {
    return std.mem.eql(u8, mode, "holdout") or
        std.mem.eql(u8, mode, "walk-forward") or
        std.mem.eql(u8, mode, "in-sample");
}

pub const Window = struct { from: usize, to: usize };

pub const Split = struct {
    train: Window,
    @"test": Window,
};

/// `holdout_split`: `(slice(0, split), slice(split, n_bars))` or null.
pub fn holdoutSplit(n_bars: usize, spec: ValidationSpec) ?Split {
    if (n_bars < 4) return null;
    var frac = spec.holdout_frac;
    // `if not (0.05 <= frac <= 0.8)` — NaN falls through to the default.
    if (!(frac >= 0.05 and frac <= 0.8)) frac = 0.3;
    const rounded = pyRound(@as(f64, @floatFromInt(n_bars)) * frac);
    const test_n: usize = @intCast(@max(1, rounded));
    if (test_n >= n_bars) return null;
    const split = n_bars - test_n;
    if (split < 2) return null;
    return .{
        .train = .{ .from = 0, .to = split },
        .@"test" = .{ .from = split, .to = n_bars },
    };
}

/// `rolling_windows`: anchored train `[0, start)` growing by `step`, test
/// the next `test_bars` bars.
pub fn rollingWindows(arena: Allocator, n_bars: usize, spec: ValidationSpec) Allocator.Error![]Split {
    var out: std.ArrayList(Split) = .empty;
    errdefer out.deinit(arena);

    const train: usize = @intCast(@max(2, spec.train_bars));
    const test_len: usize = @intCast(@max(1, spec.test_bars));
    const step: usize = @intCast(@max(1, spec.step_bars));

    var start: usize = train;
    while (start <= n_bars and test_len <= n_bars - start) : (start += step) {
        try out.append(arena, .{
            .train = .{ .from = 0, .to = start },
            .@"test" = .{ .from = start, .to = start + test_len },
        });
        if (step > n_bars) break; // unreachable in practice; prevents spin
    }
    return out.toOwnedSlice(arena);
}

/// `rolling_windows` without materializing the list (for `estimated_runs`).
pub fn countRollingWindows(n_bars: usize, spec: ValidationSpec) usize {
    const train: usize = @intCast(@max(2, spec.train_bars));
    const test_len: usize = @intCast(@max(1, spec.test_bars));
    const step: usize = @intCast(@max(1, spec.step_bars));
    var count: usize = 0;
    var start: usize = train;
    while (start <= n_bars and test_len <= n_bars - start) : (start += step) {
        count += 1;
        if (step > n_bars) break;
    }
    return count;
}

/// `apply_warmup`: prepend train history onto the test run window.
pub fn applyWarmup(train_from: usize, test_window: Window, warmup: i64) Window {
    if (warmup <= 0) return test_window;
    const back: usize = @intCast(warmup);
    const start = @max(train_from, test_window.from -| back);
    return .{ .from = start, .to = test_window.to };
}

/// `estimated_runs` — the engine-run count a study will perform.
pub fn estimatedRuns(n_trials: usize, spec: ValidationSpec, n_bars: usize, oos_every_trial: bool) usize {
    if (std.mem.eql(u8, spec.mode, "in-sample")) return n_trials;
    if (std.mem.eql(u8, spec.mode, "holdout")) {
        return n_trials * @as(usize, if (oos_every_trial) 2 else 1);
    }
    const folds = countRollingWindows(n_bars, spec);
    if (folds < 1) return 0;
    return n_trials * folds * 2;
}

// ---------------------------------------------------------------------------
// Samplers (`pynescript/optimize/samplers.py`)
// ---------------------------------------------------------------------------

pub const GridSampler = struct {
    max_cells: usize,
    /// Cached materialized grid (`build`); null until first suggest.
    points: ?[]const []const ParamAssignment = null,
};

pub const TpeSampler = struct {
    gamma: f64 = 0.25,
    n_startup: usize,
    n_ei_candidates: usize = 24,
};

pub const Sampler = union(enum) {
    random,
    grid: GridSampler,
    tpe: TpeSampler,
};

pub const SamplerOutcome = union(enum) {
    ok: []const u8,
    err: []const u8,
};

/// `parse_sampler`: `auto` → random below 20 trials, TPE otherwise.
pub fn parseSampler(raw: []const u8, n_trials: usize, arena: Allocator) Error!SamplerOutcome {
    const base = if (raw.len == 0) "auto" else raw;
    const trimmed = std.mem.trim(u8, base, " \t\r\n\x0b\x0c");
    var buffer: [64]u8 = undefined;
    if (trimmed.len > buffer.len) {
        const message = try std.fmt.allocPrint(arena, "unknown sampler: {s}", .{try pythonRepr(arena, raw)});
        return .{ .err = message };
    }
    const lowered = std.ascii.lowerString(buffer[0..trimmed.len], trimmed);
    if (std.mem.eql(u8, lowered, "auto")) {
        return .{ .ok = if (n_trials < 20) "random" else "tpe" };
    }
    if (std.mem.eql(u8, lowered, "random") or std.mem.eql(u8, lowered, "tpe") or
        std.mem.eql(u8, lowered, "grid"))
    {
        return .{ .ok = lowered };
    }
    const message = try std.fmt.allocPrint(arena, "unknown sampler: {s}", .{try pythonRepr(arena, raw)});
    return .{ .err = message };
}

/// `make_sampler` by resolved name.
pub fn makeSampler(name: []const u8, n_trials: usize) Sampler {
    if (std.mem.eql(u8, name, "tpe")) {
        const startup = @max(3, @min(10, n_trials / 3));
        return .{ .tpe = .{ .n_startup = startup } };
    }
    if (std.mem.eql(u8, name, "grid")) {
        return .{ .grid = .{ .max_cells = @max(n_trials, 1) } };
    }
    return .random;
}

/// `_sample_axis` — one raw draw for a spec.
fn sampleAxis(rng: *Mt19937, spec: ParamSpec) ParamValue {
    switch (spec.kind) {
        .bool => return .{ .boolean = rng.randrange(2) != 0 },
        .categorical => {
            const choices = if (spec.choices.len > 0) spec.choices else &[_]ParamValue{.{ .int = 0 }};
            const index = rng.randrange(@intCast(choices.len));
            return choices[index];
        },
        .int, .float => {},
    }
    const lo = spec.min orelse 0.0;
    const hi = spec.max orelse lo + 1.0;
    if (spec.kind == .int and (spec.step == null or spec.step.? == 1)) {
        return .{ .int = rng.randint(pyRound(lo), pyRound(hi)) };
    }
    if (spec.step) |step| {
        if (step > 0) {
            const n: usize = @intCast(@max(1, pyRound((hi - lo) / step) + 1));
            const raw = lo + @as(f64, @floatFromInt(rng.randrange(@intCast(@min(n, std.math.maxInt(u32)))))) * step;
            return clampValue(spec, .{ .float = raw });
        }
    }
    return .{ .float = rng.uniform(lo, hi) };
}

/// `_axis_grid(spec, max_points=16)` — the per-axis grid points, deduped
/// in order.
fn axisGrid(arena: Allocator, spec: ParamSpec) Error![]const ParamValue {
    switch (spec.kind) {
        .bool => {
            const out = try arena.alloc(ParamValue, 2);
            out[0] = .{ .boolean = false };
            out[1] = .{ .boolean = true };
            return out;
        },
        .categorical => return spec.choices,
        .int, .float => {},
    }
    const lo = spec.min orelse 0.0;
    const hi = spec.max orelse lo;
    var n = axisCardinality(spec, 16);
    n = @max(1, @min(n, 16));
    if (n == 1) {
        const out = try arena.alloc(ParamValue, 1);
        out[0] = clampValue(spec, .{ .float = lo });
        return out;
    }
    var vals: std.ArrayList(ParamValue) = .empty;
    errdefer vals.deinit(arena);
    var seen: std.ArrayList([]const u8) = .empty;
    defer {
        for (seen.items) |key| arena.free(key);
        seen.deinit(arena);
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1));
        const value = clampValue(spec, .{ .float = lo + t * (hi - lo) });
        var key: std.ArrayList(u8) = .empty;
        defer key.deinit(arena);
        try appendValueKey(&key, arena, value);
        var duplicate = false;
        for (seen.items) |existing| {
            if (std.mem.eql(u8, existing, key.items)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        try seen.append(arena, try arena.dupe(u8, key.items));
        try vals.append(arena, value);
    }
    if (vals.items.len == 0) {
        const out = try arena.alloc(ParamValue, 1);
        out[0] = clampValue(spec, .{ .float = lo });
        return out;
    }
    return vals.toOwnedSlice(arena);
}

/// The Python `tuple(sorted(t.params.items()))` used-key, reduced to one
/// comparable string (assignments are already in space order, and the key
/// sets are identical across trials of one space).
fn assignmentSetKey(arena: Allocator, assignments: []const ParamAssignment) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    for (assignments, 0..) |assignment, index| {
        if (index != 0) try out.appendSlice(arena, "\x1e");
        try out.appendSlice(arena, assignment.name);
        try out.appendSlice(arena, "\x1f");
        try appendValueKey(&out, arena, assignment.value);
    }
    return out.toOwnedSlice(arena);
}

fn assignmentsEqual(a: []const ParamAssignment, b: []const ParamAssignment) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name)) return false;
        if (!valuesEqual(left.value, right.value)) return false;
    }
    return true;
}

const GridBuildError = error{GridTooLarge};

/// `GridSampler.build` — the cached Cartesian product; the size error
/// surfaces as the study's `GRID_TOO_LARGE` message.
fn gridBuild(arena: Allocator, grid: *GridSampler, space: SearchSpace) (Error || GridBuildError)![]const []const ParamAssignment {
    if (grid.points) |points| return points;

    var axes: std.ArrayList([]const ParamValue) = .empty;
    defer axes.deinit(arena);
    for (space.params) |spec| {
        const axis = try axisGrid(arena, spec);
        if (axis.len == 0) return error.GridTooLarge;
        try axes.append(arena, axis);
    }

    var size: usize = 1;
    for (axes.items) |axis| {
        size *= axis.len;
    }
    if (size < 1 or (size > grid.max_cells and space.params.len > 1)) {
        return error.GridTooLarge;
    }

    var points: std.ArrayList([]const ParamAssignment) = .empty;
    errdefer points.deinit(arena);
    var current: std.ArrayList([]const ParamAssignment) = .empty;
    defer current.deinit(arena);
    try current.append(arena, &.{});
    for (space.params, axes.items) |spec, axis| {
        var next: std.ArrayList([]const ParamAssignment) = .empty;
        errdefer next.deinit(arena);
        for (current.items) |base| {
            for (axis) |value| {
                const row = try arena.alloc(ParamAssignment, base.len + 1);
                @memcpy(row[0..base.len], base);
                row[base.len] = .{ .name = spec.name, .value = value };
                try next.append(arena, row);
            }
        }
        current.clearAndFree(arena);
        current = next;
    }
    points = current;
    grid.points = try points.toOwnedSlice(arena);
    return grid.points.?;
}

/// `_axis_sigma` for the TPE KDE.
fn axisSigma(spec: ParamSpec, numeric: []const f64) f64 {
    const lo = spec.min orelse std.mem.min(f64, numeric);
    const hi = spec.max orelse std.mem.max(f64, numeric);
    const span = @max(hi - lo, 1e-9);
    if (numeric.len < 2) return span / 6.0;
    var mean: f64 = 0.0;
    for (numeric) |v| mean += v;
    mean /= @floatFromInt(numeric.len);
    var variance: f64 = 0.0;
    for (numeric) |v| {
        const d = v - mean;
        variance += d * d;
    }
    variance /= @floatFromInt(numeric.len);
    return @max(@sqrt(variance), span / 8.0, 1e-9);
}

fn asNumeric(value: ParamValue) ?f64 {
    // `isinstance(v, (int, float))` — Python bools are ints.
    return switch (value) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .boolean => |b| if (b) 1.0 else 0.0,
        .string => null,
    };
}

/// `_density(spec, x, samples)` — smoothed categorical counts or the 1-D
/// Gaussian KDE. Allocation-free: the numeric pass reuses a stack window
/// (the good/bad splits are bounded by the trial history, ≤ 200).
fn density(spec: ParamSpec, x: ParamValue, samples: []const ParamValue) f64 {
    switch (spec.kind) {
        .bool, .categorical => {
            const choices = if (spec.choices.len > 0)
                spec.choices
            else
                &[_]ParamValue{ .{ .boolean = false }, .{ .boolean = true } };
            const k = @max(1, choices.len);
            var hits: f64 = 0;
            for (samples) |sample| {
                if (valuesEqual(sample, x)) hits += 1;
            }
            return (hits + 1.0) / (@as(f64, @floatFromInt(samples.len)) +
                @as(f64, @floatFromInt(k)));
        },
        .int, .float => {},
    }
    const x_num = asNumeric(x) orelse return 1e-12;

    var buf: [256]f64 = undefined;
    var n: usize = 0;
    for (samples) |sample| {
        if (asNumeric(sample)) |v| {
            if (n < buf.len) {
                buf[n] = v;
                n += 1;
            }
        }
    }
    if (n == 0) return 1e-12;
    const sigma = axisSigma(spec, buf[0..n]);

    var acc: f64 = 0.0;
    const inv = 1.0 / (sigma * @sqrt(2.0 * std.math.pi));
    for (buf[0..n]) |v| {
        const z = (x_num - v) / sigma;
        acc += inv * @exp(-0.5 * z * z);
    }
    return acc / @as(f64, @floatFromInt(n));
}

// ---------------------------------------------------------------------------
// Study (`pynescript/optimize/study.py`)
// ---------------------------------------------------------------------------

pub const StrategyStats = struct {
    total_pnl: f64 = 0.0,
    win_rate: f64 = 0.0,
    profit_factor: f64 = 0.0,
    avg_trade: f64 = 0.0,
    max_dd: f64 = 0.0,
    wins: i64 = 0,
    losses: i64 = 0,
    trades: i64 = 0,
};

pub const ScoreWindow = struct { t0: f64, t1: f64 };

const Dir = enum { long, short };

const OpenPos = struct {
    id: []const u8,
    entry: f64,
    time: f64,
    dir: Dir,
    qty: f64,
};

fn kindText(kind: eval.StrategyEventKind) []const u8 {
    return switch (kind) {
        .entry => "entry",
        .exit => "exit",
        .close => "close",
        .cancel => "cancel",
        .order => "order",
        .risk => "risk",
    };
}

fn kindContains(kind: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, kind, needle) != null;
}

/// `_event_time` — the window's `bar_times[bar_index]`.
fn eventTime(event: eval.StrategyEventRecord, bar_times: []const i64) ?f64 {
    if (event.bar_index < 0) return null;
    const index: usize = @intCast(event.bar_index);
    if (index >= bar_times.len) return null;
    return @floatFromInt(bar_times[index]);
}

/// `_event_price` for engine records: the fill price the record carries
/// (NaN excluded, matching `_finite_num`; there is no comment/limit/stop
/// or OHLC fallback — the engine bakes the fill into `price`).
fn eventPrice(event: eval.StrategyEventRecord) ?f64 {
    return switch (event.price) {
        .float => |number| if (std.math.isNan(number)) null else number,
        .int => |number| @floatFromInt(number),
        else => null,
    };
}

/// `_event_qty` with the fallback rule (missing/NaN/zero → fallback, abs).
fn eventQty(event: eval.StrategyEventRecord, fallback: f64) f64 {
    const raw: f64 = switch (event.qty) {
        .float => |number| number,
        .int => |number| @floatFromInt(number),
        .string => |text| std.fmt.parseFloat(f64, text) catch return fallback,
        else => return fallback,
    };
    if (std.math.isNan(raw) or raw == 0) return fallback;
    return @abs(raw);
}

fn qtyIsZero(event: eval.StrategyEventRecord) bool {
    return switch (event.qty) {
        .float => |number| number == 0,
        .int => |number| number == 0,
        .bool => |flag| !flag,
        else => false,
    };
}

/// `_event_dir` — the record's direction, else the kind's.
fn eventDir(event: eval.StrategyEventRecord, kind: []const u8) Dir {
    var buffer: [32]u8 = undefined;
    const raw = event.direction;
    if (raw.len > 0 and raw.len <= buffer.len) {
        const lowered = std.ascii.lowerString(buffer[0..raw.len], raw);
        if (!std.mem.eql(u8, lowered, "null") and
            !std.mem.eql(u8, lowered, "none") and
            !std.mem.eql(u8, lowered, "undefined"))
        {
            return if (kindContains(lowered, "short")) .short else .long;
        }
    }
    return if (kindContains(kind, "short")) .short else .long;
}

/// `_score_window` — `(t0, t1)` of the first/last valid bar open times.
pub fn scoreWindowOf(bars: []const run_routes.BarIn) ?ScoreWindow {
    if (bars.len == 0) return null;
    var t0: ?f64 = null;
    var t1: ?f64 = null;
    for (bars) |bar| {
        const t: f64 = @floatFromInt(bar.time);
        if (t0 == null) t0 = t;
        t1 = t;
    }
    if (t0 == null) return null;
    return .{ .t0 = t0.?, .t1 = t1.? };
}

fn appendPnl(
    arena: Allocator,
    pnls: *std.ArrayList(f64),
    entry: f64,
    dir: Dir,
    qty: f64,
    exit_price: f64,
    close_time: ?f64,
    window: ?ScoreWindow,
) Allocator.Error!void {
    if (window) |w| {
        const t = close_time orelse return;
        if (t < w.t0 or t > w.t1) return;
    }
    const sign: f64 = if (dir == .short) -1.0 else 1.0;
    try pnls.append(arena, (exit_price - entry) * sign * qty);
}

/// `events_score.build_strategy_stats` over the engine's event records.
/// Pairing mirrors the oracle: entries open the book, fill closes pair by
/// id (falling back to the single open position), close-alls sweep, and
/// the score window only filters which closes count toward PnL — the book
/// itself still tracks every event.
pub fn buildStrategyStats(
    arena: Allocator,
    events: []const eval.StrategyEventRecord,
    bar_times: []const i64,
    score_window: ?ScoreWindow,
) Allocator.Error!StrategyStats {
    var pnls: std.ArrayList(f64) = .empty;
    defer pnls.deinit(arena);
    var open: std.ArrayList(OpenPos) = .empty;
    defer open.deinit(arena);

    for (events) |event| {
        const t = eventTime(event, bar_times) orelse continue;
        const p = eventPrice(event) orelse continue;

        const kind = kindText(event.kind);
        // Engine kinds are never empty; `cancel`/`cancel_all` skip.
        if (std.mem.eql(u8, kind, "cancel")) continue;
        // Engine `order` records carry no comment, so they are placements
        // (`_is_fill_order` false) and skip.
        if (std.mem.eql(u8, kind, "order")) continue;
        // `strategy.exit` emits are intents (`_is_exit_placement`).
        if (kindContains(kind, "exit")) continue;

        const eid: []const u8 = if (event.id.len > 0) event.id else "_default";

        if (kindContains(kind, "entry") or
            std.mem.eql(u8, kind, "long") or std.mem.eql(u8, kind, "short"))
        {
            try openOne(arena, &open, eid, event, p, t, kind);
            continue;
        }

        if (!(kindContains(kind, "close") or kindContains(kind, "exit") or
            std.mem.eql(u8, kind, "closelong") or std.mem.eql(u8, kind, "closeshort")))
        {
            continue;
        }
        if (qtyIsZero(event)) continue;

        const is_all = std.mem.eql(u8, kind, "close_all") or
            std.mem.eql(u8, kind, "closeall") or kindContains(kind, "close_all");
        if (is_all) {
            const snapshot = try arena.dupe(OpenPos, open.items);
            for (snapshot) |pos| {
                // `close_one(oid, o, p, float(o["qty"]), t)` — the book is
                // cleared afterwards either way.
                const qty = @min(pos.qty, pos.qty);
                if (qty <= 0) continue;
                try appendPnl(arena, &pnls, pos.entry, pos.dir, qty, p, t, score_window);
            }
            open.clearRetainingCapacity();
            continue;
        }

        const target = resolveOpen(open.items, eid) orelse continue;
        const close_qty = eventQty(event, open.items[target].qty);
        try closeOneAt(arena, &open, target, p, close_qty, t, score_window, &pnls);
    }

    if (pnls.items.len == 0) return .{};

    var wins: i64 = 0;
    var losses: i64 = 0;
    var total: f64 = 0.0;
    var gross_profit: f64 = 0.0;
    var gross_loss: f64 = 0.0;
    for (pnls.items) |pnl| {
        total += pnl;
        if (pnl > 0) {
            wins += 1;
            gross_profit += pnl;
        } else if (pnl < 0) {
            losses += 1;
            gross_loss += pnl;
        }
    }
    const gl = @abs(gross_loss);
    const pf: f64 = if (gl > 0)
        gross_profit / gl
    else if (gross_profit > 0)
        std.math.inf(f64)
    else
        0.0;

    var equity: f64 = 0.0;
    var peak: f64 = 0.0;
    var max_dd: f64 = 0.0;
    for (pnls.items) |pnl| {
        equity += pnl;
        peak = @max(peak, equity);
        const dd = (peak - equity) / @max(1.0, @abs(peak) + 1.0);
        max_dd = @max(max_dd, dd);
    }

    const n = pnls.items.len;
    return .{
        .total_pnl = total,
        .win_rate = (@as(f64, @floatFromInt(wins)) / @as(f64, @floatFromInt(n))) * 100.0,
        .profit_factor = pf,
        .avg_trade = total / @as(f64, @floatFromInt(n)),
        .max_dd = max_dd,
        .wins = wins,
        .losses = losses,
        .trades = @intCast(n),
    };
}

fn openOne(
    arena: Allocator,
    open: *std.ArrayList(OpenPos),
    id: []const u8,
    event: eval.StrategyEventRecord,
    price: f64,
    time: f64,
    kind: []const u8,
) Allocator.Error!void {
    // Re-opening an id overwrites in place (dict assignment keeps position).
    for (open.items) |*pos| {
        if (std.mem.eql(u8, pos.id, id)) {
            pos.* = .{
                .id = id,
                .entry = price,
                .time = time,
                .dir = eventDir(event, kind),
                .qty = eventQty(event, 1.0),
            };
            return;
        }
    }
    try open.append(arena, .{
        .id = id,
        .entry = price,
        .time = time,
        .dir = eventDir(event, kind),
        .qty = eventQty(event, 1.0),
    });
}

/// `resolve_open` — id match, else the single open position.
fn resolveOpen(open: []const OpenPos, eid: []const u8) ?usize {
    for (open, 0..) |pos, index| {
        if (std.mem.eql(u8, pos.id, eid)) return index;
    }
    if (open.len == 1) return 0;
    return null;
}

fn closeOneAt(
    arena: Allocator,
    open: *std.ArrayList(OpenPos),
    index: usize,
    exit_price: f64,
    close_qty: f64,
    close_time: ?f64,
    window: ?ScoreWindow,
    pnls: *std.ArrayList(f64),
) Allocator.Error!void {
    const pos = open.items[index];
    const open_qty = pos.qty;
    var qty = if (close_qty > 0) close_qty else open_qty;
    qty = @min(qty, open_qty);
    if (qty <= 0) return;

    const leftover = open_qty - qty;
    if (@abs(leftover) < 1e-12) {
        _ = open.orderedRemove(index);
    } else {
        open.items[index].qty = leftover;
    }

    // The bookkeeping above happens before the window check, exactly like
    // the oracle's `close_one`.
    try appendPnl(arena, pnls, pos.entry, pos.dir, qty, exit_price, close_time, window);
}

/// `_mean_stats` — fold aggregation for walk-forward.
fn meanStats(rows: []const StrategyStats) ?StrategyStats {
    if (rows.len == 0) return null;
    var trades: i64 = 0;
    var wins: i64 = 0;
    var losses: i64 = 0;
    var total_pnl: f64 = 0.0;
    var max_dd: f64 = 0.0;
    for (rows) |row| {
        trades += row.trades;
        wins += row.wins;
        losses += row.losses;
        total_pnl += row.total_pnl;
        max_dd = @max(max_dd, row.max_dd);
    }
    var win_rate: f64 = 0.0;
    var profit_factor: f64 = 0.0;
    var traded: usize = 0;
    var finite_pf_sum: f64 = 0.0;
    var finite_pf_count: usize = 0;
    var any_positive_inf = false;
    for (rows) |row| {
        if (row.trades > 0) {
            traded += 1;
            win_rate += row.win_rate;
            if (std.math.isFinite(row.profit_factor)) {
                finite_pf_sum += row.profit_factor;
                finite_pf_count += 1;
            } else if (row.profit_factor > 0) {
                any_positive_inf = true;
            }
        }
    }
    if (traded > 0) {
        win_rate /= @floatFromInt(traded);
        if (finite_pf_count > 0) {
            profit_factor = finite_pf_sum / @as(f64, @floatFromInt(finite_pf_count));
        } else if (any_positive_inf) {
            profit_factor = 1.0e6;
        }
    }
    return .{
        .total_pnl = total_pnl,
        .win_rate = win_rate,
        .profit_factor = profit_factor,
        .avg_trade = if (trades != 0) total_pnl / @as(f64, @floatFromInt(trades)) else 0.0,
        .max_dd = max_dd,
        .wins = wins,
        .losses = losses,
        .trades = trades,
    };
}

// ---------------------------------------------------------------------------
// Study execution
// ---------------------------------------------------------------------------

pub const TrialResult = struct {
    index: usize,
    params: []const ParamAssignment,
    is_stats: ?StrategyStats = null,
    oos_stats: ?StrategyStats = null,
    is_score: ?f64 = null,
    oos_score: ?f64 = null,
    @"error": ?[]const u8 = null,
    engine_runs: usize = 0,
    ms: f64 = 0.0,
};

pub const StudyResult = struct {
    status: []const u8,
    sampler: []const u8,
    objective: []const u8,
    validation: ValidationSpec,
    n_trials: usize,
    trials: []const TrialResult = &.{},
    best_index: ?usize = null,
    best_params: ?[]const ParamAssignment = null,
    best_is_score: ?f64 = null,
    best_oos_score: ?f64 = null,
    engine_runs: usize = 0,
    ms: f64 = 0.0,
    warning: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

pub const StudyOptions = struct {
    n_trials: i64 = 30,
    sampler: []const u8 = "auto",
    objective: []const u8 = "composite",
    validation: ValidationSpec = .{},
    min_trades: i64 = 5,
    seed: ?i64 = null,
    symbol: []const u8 = "CHART",
    oos_every_trial: bool = true,
};

/// `_SCRIPT_DECL` — the first `indicator|strategy|library|study`
/// declaration decides; `is_strategy_script` is true only for `strategy`.
pub fn isStrategyScript(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        var rest = std.mem.trimStart(u8, line, " \t\r\x0b\x0c");
        // Python `\s*` also crosses newlines; a keyword and its paren
        // split across lines diverge here (unreachable for parseable Pine).
        for ([_][]const u8{ "indicator", "strategy", "library", "study" }) |keyword| {
            if (!std.mem.startsWith(u8, rest, keyword)) continue;
            var tail = rest[keyword.len..];
            tail = std.mem.trimStart(u8, tail, " \t\r\x0b\x0c");
            if (tail.len == 0 or tail[0] != '(') break;
            return std.mem.eql(u8, keyword, "strategy");
        }
        _ = &rest;
    }
    return false;
}

const StudyStepError = error{TooManyRuns};

const EngineRun = struct {
    stats: ?StrategyStats = null,
    err: ?[]const u8 = null,
};

const StudyState = struct {
    arena: Allocator,
    options: StudyOptions,
    bars: []const run_routes.BarIn,
    script_ast: ?*const ast.Script,
    parse_error: ?[]const u8,
    registry: *eval.BuiltinRegistry,
    engine_runs: usize = 0,

    fn evalBars(self: *StudyState, from: usize, to: usize) Error![]eval.Bar {
        const bars = try self.arena.alloc(eval.Bar, to - from);
        for (self.bars[from..to], 0..) |bar, index| {
            bars[index] = run_routes.barToEval(bar, @intCast(index));
        }
        return bars;
    }

    fn runOnce(
        self: *StudyState,
        from: usize,
        to: usize,
        score_window: ?ScoreWindow,
    ) Error!EngineRun {
        if (self.parse_error) |message| return .{ .err = message };

        const bars = try self.evalBars(from, to);
        const ast_script = self.script_ast.?;
        // Optimize trials run unbudgeted (the schema carries no
        // timeout_seconds), so the cooperative hook cannot fire — the union
        // member only rides along with the widened EvalError.
        var result = eval.evalBarsWithOptions(
            self.arena,
            ast_script,
            bars,
            self.registry,
            .{ .chart_symbol = self.options.symbol },
        ) catch |err| switch (err) {
            error.BudgetExhausted => unreachable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer result.deinit();
        const output = result.output;
        if (output.diagnostics.len > 0) {
            return .{ .err = try self.arena.dupe(u8, output.diagnostics[0].message) };
        }
        const stats = try buildStrategyStats(
            self.arena,
            output.strategy_events,
            output.bar_times,
            score_window,
        );
        return .{ .stats = stats };
    }

    /// `eval_window` — the run cap plus one engine run over `bars[from..to]`.
    fn evalWindow(
        self: *StudyState,
        from: usize,
        to: usize,
        score_window: ?ScoreWindow,
    ) Error!?EngineRun {
        // Budget exhaustion is an abort signal, not an error: null tells the
        // study loop to stop and answer TOO_MANY_RUNS.
        if (self.engine_runs >= max_engine_runs) return null;
        self.engine_runs += 1;
        return try self.runOnce(from, to, score_window);
    }
};

fn errStudy(
    arena: Allocator,
    status_ms_start: i64,
    sampler: []const u8,
    objective: []const u8,
    validation: ValidationSpec,
    n_trials: usize,
    warning: ?[]const u8,
    error_text: []const u8,
) Error!StudyResult {
    return .{
        .status = "error",
        .sampler = sampler,
        .objective = objective,
        .validation = validation,
        .n_trials = n_trials,
        .trials = &.{},
        .engine_runs = 0,
        .ms = elapsedMsF(status_ms_start),
        .warning = warning,
        .@"error" = try arena.dupe(u8, error_text),
    };
}

/// `run_study` — the full ported trial loop.
pub fn runStudy(
    arena: Allocator,
    script: []const u8,
    bars: []const run_routes.BarIn,
    space: SearchSpace,
    options: StudyOptions,
) Error!StudyResult {
    const start = osal.monotonicMs();
    const val = options.validation;
    var warning: ?[]const u8 = null;

    if (!isStrategyScript(script)) {
        return errStudy(arena, start, options.sampler, options.objective, val, 0, null, "NOT_A_STRATEGY: hyperparameter search is only for strategy() scripts");
    }
    if (bars.len == 0) {
        return errStudy(arena, start, options.sampler, options.objective, val, 0, null, "NO_DATA");
    }
    if (space.params.len == 0) {
        return errStudy(arena, start, options.sampler, options.objective, val, 0, null, "EMPTY_SPACE");
    }

    var n: usize = @intCast(@max(options.n_trials, 1));
    if (n > max_trials) {
        warning = try std.fmt.allocPrint(arena, "n_trials capped at {d}", .{max_trials});
        n = max_trials;
    }

    const objective = switch (try parseObjective(arena, options.objective)) {
        .ok => |id| id,
        .err => |message| return errStudy(arena, start, options.sampler, options.objective, val, n, warning, message),
    };
    const sampler_name = switch (try parseSampler(options.sampler, n, arena)) {
        .ok => |name| name,
        .err => |message| return errStudy(arena, start, options.sampler, options.objective, val, n, warning, message),
    };
    var sampler = makeSampler(sampler_name, n);
    if (sampler == .grid) {
        // `build(space)` raises inside the same `try` block — the grid
        // size error carries the raw `sampler` echo.
        const points = gridBuild(arena, &sampler.grid, space) catch |err| switch (err) {
            error.GridTooLarge => {
                const message = try std.fmt.allocPrint(
                    arena,
                    "grid has {d} cells (cap {d}); use random or TPE",
                    .{ gridCellCount(arena, space) catch 0, sampler.grid.max_cells },
                );
                return errStudy(arena, start, options.sampler, options.objective, val, n, warning, message);
            },
            else => |other| return other,
        };
        sampler.grid.points = points;
    }

    if (std.mem.eql(u8, val.mode, "in-sample")) {
        warning = try appendWarning(arena, warning, "In-sample only overfits. Prefer holdout.");
    }

    const n_bars = bars.len;
    const est = estimatedRuns(n, val, n_bars, options.oos_every_trial);
    if (est > max_engine_runs) {
        const message = try std.fmt.allocPrint(
            arena,
            "TOO_MANY_RUNS: estimated {d} engine runs (cap {d})",
            .{ est, max_engine_runs },
        );
        return errStudy(arena, start, sampler_name, @tagName(objective), val, n, warning, message);
    }

    // Engine: one parse and one registry per study (the oracle keeps a
    // warm `Runtime` parse cache; a failed parse errors every trial).
    var parse_result = try parser.parse(arena, script);
    defer parse_result.deinit();
    var parse_error: ?[]const u8 = null;
    if (parse_result.diagnostics.len > 0) {
        parse_error = try std.fmt.allocPrint(
            arena,
            "Parse Error: {s}",
            .{parse_result.diagnostics[0].message},
        );
    }
    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(arena);
    builtins.registerAll(&registry, arena) catch |err| switch (err) {
        // Registration only allocates; no fuel check can fire here. Optimize
        // trials run unbudgeted (the schema carries no timeout_seconds).
        error.BudgetExhausted => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };

    var rng: Mt19937 = blk: {
        const seed = options.seed orelse break :blk Mt19937.init(entropySeed());
        break :blk Mt19937.init(seed);
    };

    var history: std.ArrayList(TrialResult) = .empty;
    var status: []const u8 = "success";
    var study_error: ?[]const u8 = null;
    const runs_per_trial = estimatedRuns(1, val, n_bars, options.oos_every_trial);

    var state = StudyState{
        .arena = arena,
        .options = options,
        .bars = bars,
        .script_ast = parse_result.script,
        .parse_error = parse_error,
        .registry = &registry,
        .engine_runs = 0,
    };

    // The Python loop raises `TooManyRuns` at three points (the per-trial
    // pre-check, `eval_window`, and the fold loop); every raise aborts the
    // whole study with the partial history kept.
    var too_many = false;
    study_loop: {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (runs_per_trial > 0 and state.engine_runs + runs_per_trial > max_engine_runs) {
                too_many = true;
                break :study_loop;
            }
            const t_trial = osal.monotonicMs();
            const runs_before = state.engine_runs;

            const suggested = try suggest(arena, &sampler, space, history.items, &rng);
            const params = try clampParams(arena, space, suggested);

            var is_stats: ?StrategyStats = null;
            var oos_stats: ?StrategyStats = null;
            var trial_error: ?[]const u8 = null;

            if (std.mem.eql(u8, val.mode, "in-sample")) {
                const outcome = (try state.evalWindow(0, n_bars, null)) orelse {
                    too_many = true;
                    break :study_loop;
                };
                is_stats = outcome.stats;
                trial_error = outcome.err;
            } else if (std.mem.eql(u8, val.mode, "holdout")) {
                const split = holdoutSplit(n_bars, val);
                if (split == null) {
                    trial_error = "holdout split needs more bars";
                } else {
                    const real_split = split.?;
                    const is_run = (try state.evalWindow(real_split.train.from, real_split.train.to, null)) orelse {
                        too_many = true;
                        break :study_loop;
                    };
                    is_stats = is_run.stats;
                    trial_error = is_run.err;
                    if (trial_error == null and options.oos_every_trial) {
                        const score_window = scoreWindowOf(bars[real_split.@"test".from..real_split.@"test".to]);
                        const run_window = applyWarmup(real_split.train.from, real_split.@"test", val.warmup_bars);
                        const oos_run = (try state.evalWindow(run_window.from, run_window.to, score_window)) orelse {
                            too_many = true;
                            break :study_loop;
                        };
                        oos_stats = oos_run.stats;
                        if (oos_run.err) |message| trial_error = message;
                    }
                }
            } else {
                const folds = try rollingWindows(arena, n_bars, val);
                defer arena.free(folds);
                if (folds.len == 0) {
                    trial_error = "walk-forward produced no windows (check train/test/step)";
                } else {
                    var is_rows: std.ArrayList(StrategyStats) = .empty;
                    defer is_rows.deinit(arena);
                    var oos_rows: std.ArrayList(StrategyStats) = .empty;
                    defer oos_rows.deinit(arena);
                    for (folds) |fold| {
                        if (state.engine_runs >= max_engine_runs) {
                            too_many = true;
                            break :study_loop;
                        }
                        const is_run = (try state.evalWindow(fold.train.from, fold.train.to, null)) orelse {
                            too_many = true;
                            break :study_loop;
                        };
                        if (is_run.err) |message| {
                            trial_error = message;
                            break;
                        }
                        if (is_run.stats) |stats| try is_rows.append(arena, stats);

                        const score_window = scoreWindowOf(bars[fold.@"test".from..fold.@"test".to]);
                        const run_window = applyWarmup(fold.train.from, fold.@"test", val.warmup_bars);
                        const oos_run = (try state.evalWindow(run_window.from, run_window.to, score_window)) orelse {
                            too_many = true;
                            break :study_loop;
                        };
                        if (oos_run.err) |message| {
                            trial_error = message;
                            break;
                        }
                        if (oos_run.stats) |stats| try oos_rows.append(arena, stats);
                    }
                    if (trial_error == null) {
                        is_stats = meanStats(is_rows.items);
                        oos_stats = meanStats(oos_rows.items);
                    }
                }
            }

            const is_score: ?f64 = if (trial_error == null)
                scoreStats(is_stats, objective, options.min_trades)
            else
                null;
            const oos_score: ?f64 = if (trial_error == null and oos_stats != null)
                scoreStats(oos_stats, objective, options.min_trades)
            else
                null;

            try history.append(arena, .{
                .index = i,
                .params = params,
                .is_stats = is_stats,
                .oos_stats = oos_stats,
                .is_score = is_score,
                .oos_score = oos_score,
                .@"error" = trial_error,
                .engine_runs = state.engine_runs - runs_before,
                .ms = elapsedMsF(t_trial),
            });
        }
    }

    const engine_runs = state.engine_runs;
    if (too_many) {
        status = "error";
        study_error = try std.fmt.allocPrint(
            arena,
            "TOO_MANY_RUNS: {d} engine runs (cap {d})",
            .{ engine_runs, max_engine_runs },
        );
    }

    // Best selection: rankable trials, max by (primary, is) with the
    // primary being OOS except in-sample; first wins ties.
    var best_index: ?usize = null;
    var best_params: ?[]const ParamAssignment = null;
    var best_is: ?f64 = null;
    var best_oos: ?f64 = null;
    var best_key: [2]f64 = .{ reject_score, reject_score };
    var has_best = false;
    for (history.items) |trial| {
        if (trial.@"error" != null) continue;
        const oos = trial.oos_score orelse reject_score;
        const inn = trial.is_score orelse reject_score;
        const key: [2]f64 = if (std.mem.eql(u8, val.mode, "in-sample"))
            .{ inn, inn }
        else
            .{ oos, inn };
        if (!has_best or keyGreater(key, best_key)) {
            has_best = true;
            best_key = key;
        }
    }
    if (has_best and best_key[0] > reject_score) {
        for (history.items) |trial| {
            if (trial.@"error" != null) continue;
            const oos = trial.oos_score orelse reject_score;
            const inn = trial.is_score orelse reject_score;
            const key: [2]f64 = if (std.mem.eql(u8, val.mode, "in-sample"))
                .{ inn, inn }
            else
                .{ oos, inn };
            if (keyEqual(key, best_key)) {
                best_index = trial.index;
                best_params = trial.params;
                best_is = trial.is_score;
                best_oos = trial.oos_score;
                break;
            }
        }
    }

    return .{
        .status = status,
        .sampler = sampler_name,
        .objective = @tagName(objective),
        .validation = val,
        .n_trials = n,
        .trials = history.items,
        .best_index = best_index,
        .best_params = best_params,
        .best_is_score = best_is,
        .best_oos_score = best_oos,
        .engine_runs = engine_runs,
        .ms = elapsedMsF(start),
        .warning = warning,
        .@"error" = study_error,
    };
}

fn keyGreater(a: [2]f64, b: [2]f64) bool {
    return a[0] > b[0] or (a[0] == b[0] and a[1] > b[1]);
}

fn keyEqual(a: [2]f64, b: [2]f64) bool {
    return a[0] == b[0] and a[1] == b[1];
}

fn appendWarning(arena: Allocator, current: ?[]const u8, text: []const u8) Error![]const u8 {
    if (current) |existing| {
        return std.fmt.allocPrint(arena, "{s}; {s}", .{ existing, text });
    }
    return arena.dupe(u8, text);
}

fn gridCellCount(arena: Allocator, space: SearchSpace) Error!usize {
    var size: usize = 1;
    for (space.params) |spec| {
        const axis = try axisGrid(arena, spec);
        if (axis.len == 0) return 0;
        size *= axis.len;
    }
    return size;
}

fn elapsedMsF(start_ms: i64) f64 {
    const now = osal.monotonicMs();
    if (now < start_ms) return 0.0;
    return @floatFromInt(now - start_ms);
}

fn entropySeed() i64 {
    var bytes: [8]u8 = undefined;
    osal.fillSecureRandom(&bytes) catch {
        @memset(&bytes, 0);
    };
    return @bitCast(std.mem.readInt(u64, &bytes, .little));
}

// ---------------------------------------------------------------------------
// Sampler suggest (`RandomSampler`, `GridSampler`, `TPESampler`)
// ---------------------------------------------------------------------------

fn suggest(
    arena: Allocator,
    sampler: *Sampler,
    space: SearchSpace,
    history: []const TrialResult,
    rng: *Mt19937,
) Error![]ParamAssignment {
    switch (sampler.*) {
        .random => return randomSuggest(arena, space, rng),
        .grid => return gridSuggest(arena, &sampler.grid, space, history, rng),
        .tpe => return tpeSuggest(arena, &sampler.tpe, space, history, rng),
    }
}

fn randomSuggest(arena: Allocator, space: SearchSpace, rng: *Mt19937) Error![]ParamAssignment {
    const out = try arena.alloc(ParamAssignment, space.params.len);
    for (space.params, 0..) |spec, index| {
        out[index] = .{ .name = spec.name, .value = sampleAxis(rng, spec) };
    }
    return out;
}

fn gridSuggest(
    arena: Allocator,
    grid: *GridSampler,
    space: SearchSpace,
    history: []const TrialResult,
    rng: *Mt19937,
) Error![]ParamAssignment {
    const points = gridBuild(arena, grid, space) catch |err| switch (err) {
        error.GridTooLarge => {
            // `suggest` calls `build`, which re-raises; the study already
            // mapped it. Fall back to the first point defensively.
            return randomSuggest(arena, space, rng);
        },
        else => |other| return other,
    };
    for (points) |point| {
        var used = false;
        for (history) |trial| {
            if (assignmentsEqual(trial.params, point)) {
                used = true;
                break;
            }
        }
        if (!used) {
            const out = try arena.alloc(ParamAssignment, point.len);
            @memcpy(out, point);
            return out;
        }
    }
    const index = rng.randrange(@intCast(points.len));
    const out = try arena.alloc(ParamAssignment, points[index].len);
    @memcpy(out, points[index]);
    return out;
}

/// `_guide_score` — OOS when present, else IS; errored/NaN trials are not
/// finished.
fn guideScore(trial: TrialResult) ?f64 {
    if (trial.@"error" != null) return null;
    const raw = trial.oos_score orelse trial.is_score orelse return null;
    if (std.math.isNan(raw)) return null;
    return raw;
}

fn tpeSuggest(
    arena: Allocator,
    tpe: *TpeSampler,
    space: SearchSpace,
    history: []const TrialResult,
    rng: *Mt19937,
) Error![]ParamAssignment {
    // `_finished`
    var finished: std.ArrayList(TrialResult) = .empty;
    defer finished.deinit(arena);
    for (history) |trial| {
        if (guideScore(trial) != null) try finished.append(arena, trial);
    }
    if (finished.items.len < @max(2, tpe.n_startup)) {
        return randomSuggest(arena, space, rng);
    }

    // Stable descending sort by `_rank_key` (equal scores keep order).
    const ranked = try arena.dupe(TrialResult, finished.items);
    insertionSortRanked(ranked);

    const n_good: usize = @intFromFloat(@max(1, @ceil(tpe.gamma * @as(f64, @floatFromInt(ranked.len)))));
    const good = ranked[0..@min(n_good, ranked.len)];
    const bad = if (n_good < ranked.len) ranked[n_good..] else ranked[ranked.len - 1 ..];

    var best: ?[]ParamAssignment = null;
    var best_ei: f64 = -std.math.inf(f64);
    var candidate_index: usize = 0;
    while (candidate_index < tpe.n_ei_candidates) : (candidate_index += 1) {
        const candidate = try sampleGood(arena, space, good, rng);
        const ei = try expectedImprovement(arena, space, candidate, good, bad);
        if (ei > best_ei) {
            best_ei = ei;
            best = candidate;
        }
    }
    return best orelse randomSuggest(arena, space, rng);
}

fn rankKeyOf(trial: TrialResult) f64 {
    return guideScore(trial) orelse -std.math.inf(f64);
}

fn insertionSortRanked(ranked: []TrialResult) void {
    // Insertion sort keeps equal-score runs in original order (Python's
    // stable `sorted(..., reverse=True)`).
    var i: usize = 1;
    while (i < ranked.len) : (i += 1) {
        const item = ranked[i];
        const key = rankKeyOf(item);
        var j: usize = i;
        while (j > 0 and rankKeyOf(ranked[j - 1]) < key) : (j -= 1) {
            ranked[j] = ranked[j - 1];
        }
        ranked[j] = item;
    }
}

fn specValue(trial: TrialResult, spec_index: usize, name: []const u8) ?ParamValue {
    // Assignments follow the space order; fall back to a name scan.
    const index = spec_index;
    if (index < trial.params.len and std.mem.eql(u8, trial.params[index].name, name)) {
        return trial.params[index].value;
    }
    for (trial.params) |assignment| {
        if (std.mem.eql(u8, assignment.name, name)) return assignment.value;
    }
    return null;
}

fn sampleGood(
    arena: Allocator,
    space: SearchSpace,
    good: []const TrialResult,
    rng: *Mt19937,
) Error![]ParamAssignment {
    const out = try arena.alloc(ParamAssignment, space.params.len);
    for (space.params, 0..) |spec, spec_index| {
        switch (spec.kind) {
            .bool, .categorical => {
                const choices = if (spec.choices.len > 0)
                    spec.choices
                else
                    &[_]ParamValue{ .{ .boolean = false }, .{ .boolean = true } };
                const weights = try arena.alloc(f64, choices.len);
                for (weights) |*weight| weight.* = 1.0;
                for (good) |trial| {
                    if (specValue(trial, spec_index, spec.name)) |value| {
                        for (choices, 0..) |choice, choice_index| {
                            if (valuesEqual(choice, value)) {
                                weights[choice_index] += 1.0;
                                break;
                            }
                        }
                    }
                }
                const index = rng.choice(choices.len, weights);
                out[spec_index] = .{ .name = spec.name, .value = choices[index] };
            },
            .int, .float => {
                var numeric: std.ArrayList(f64) = .empty;
                defer numeric.deinit(arena);
                for (good) |trial| {
                    if (specValue(trial, spec_index, spec.name)) |value| {
                        if (asNumeric(value)) |number| {
                            try numeric.append(arena, number);
                        }
                    }
                }
                if (numeric.items.len == 0) {
                    out[spec_index] = .{ .name = spec.name, .value = sampleAxis(rng, spec) };
                    continue;
                }
                const center = numeric.items[rng.randrange(@intCast(numeric.items.len))];
                const sigma = axisSigma(spec, numeric.items);
                const raw = rng.gauss(center, sigma);
                out[spec_index] = .{ .name = spec.name, .value = clampValue(spec, .{ .float = raw }) };
            },
        }
    }
    return out;
}

fn expectedImprovement(
    arena: Allocator,
    space: SearchSpace,
    candidate: []const ParamAssignment,
    good: []const TrialResult,
    bad: []const TrialResult,
) Error!f64 {
    var log_l: f64 = 0.0;
    var log_g: f64 = 0.0;
    for (space.params, 0..) |spec, spec_index| {
        var x: ?ParamValue = null;
        for (candidate) |assignment| {
            if (std.mem.eql(u8, assignment.name, spec.name)) {
                x = assignment.value;
                break;
            }
        }
        const x_value: ParamValue = x orelse .{ .int = 0 };

        var good_values: std.ArrayList(ParamValue) = .empty;
        defer good_values.deinit(arena);
        for (good) |trial| {
            try good_values.append(arena, specValue(trial, spec_index, spec.name) orelse @as(ParamValue, .{ .int = 0 }));
        }
        var bad_values: std.ArrayList(ParamValue) = .empty;
        defer bad_values.deinit(arena);
        for (bad) |trial| {
            try bad_values.append(arena, specValue(trial, spec_index, spec.name) orelse @as(ParamValue, .{ .int = 0 }));
        }
        log_l += @log(density(spec, x_value, good_values.items) + 1e-12);
        log_g += @log(density(spec, x_value, bad_values.items) + 1e-12);
    }
    return log_l - log_g;
}

// ---------------------------------------------------------------------------
// Endpoint (`execute_optimize_payload` + `_optimize_error_http`)
// ---------------------------------------------------------------------------

pub const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,
};

pub const HttpMapping = struct {
    code: []const u8,
    status: std.http.Status,
};

/// `_optimize_error_http` — recognized user-input failures are 400, the
/// rest 500 `OPTIMIZE_ERROR`.
pub fn optimizeErrorHttp(err: []const u8) HttpMapping {
    const s = std.mem.trim(u8, err, " \t\r\n\x0b\x0c");
    if (std.mem.startsWith(u8, s, "NOT_A_STRATEGY")) return .{ .code = "NOT_A_STRATEGY", .status = .bad_request };
    if (std.mem.startsWith(u8, s, "TOO_MANY_RUNS")) return .{ .code = "TOO_MANY_RUNS", .status = .bad_request };
    if (std.mem.startsWith(u8, s, "GRID_TOO_LARGE") or
        std.ascii.startsWithIgnoreCase(s, "grid has"))
    {
        return .{ .code = "GRID_TOO_LARGE", .status = .bad_request };
    }
    if (std.mem.startsWith(u8, s, "EMPTY_SPACE")) return .{ .code = "EMPTY_SPACE", .status = .bad_request };
    if (std.mem.startsWith(u8, s, "NO_DATA")) return .{ .code = "NO_DATA", .status = .bad_request };
    if (std.mem.startsWith(u8, s, "INVALID_VALIDATION")) return .{ .code = "INVALID_VALIDATION", .status = .bad_request };
    if (std.mem.startsWith(u8, s, "INVALID_OBJECTIVE") or
        containsIgnoreCase(s, "unknown objective"))
    {
        return .{ .code = "INVALID_OBJECTIVE", .status = .bad_request };
    }
    if (std.mem.startsWith(u8, s, "INVALID_SAMPLER") or
        containsIgnoreCase(s, "unknown sampler"))
    {
        return .{ .code = "INVALID_SAMPLER", .status = .bad_request };
    }
    if (std.mem.startsWith(u8, s, "INVALID_SPACE")) return .{ .code = "INVALID_SPACE", .status = .bad_request };
    if (std.mem.startsWith(u8, s, "INVALID_")) {
        // `s.split(":", 1)[0].split()[0]`
        var head = s;
        if (std.mem.indexOfScalar(u8, head, ':')) |colon| head = head[0..colon];
        if (std.mem.indexOfAny(u8, head, " \t\r\n\x0b\x0c")) |space| head = head[0..space];
        return .{ .code = head, .status = .bad_request };
    }
    return .{ .code = "OPTIMIZE_ERROR", .status = .internal_server_error };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn flatError(allocator: Allocator, code: []const u8, message: []const u8) Error!HttpResponse {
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
    try js.endObject();
    return .{ .status = .bad_request, .body = try aw.toOwnedSlice() };
}

/// `POST /optimize` after schema validation: the oracle's guard order and
/// the full `run_study` + `to_dict()` body.
pub fn executeOptimize(allocator: Allocator, request: OptimizeRequest) Error!HttpResponse {
    var study_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer study_arena_state.deinit();
    const arena = study_arena_state.allocator();

    if (request.script.len == 0) {
        return flatError(allocator, "NO_SCRIPT", "No 'script' provided.");
    }
    if (request.data.len == 0) {
        return flatError(allocator, "NO_DATA", "No 'data' provided.");
    }

    const space = switch (try parseSpace(arena, request.space)) {
        .ok => |parsed| parsed,
        .err => return flatError(allocator, "INVALID_SPACE", "Invalid space parameter"),
    };

    // validation.mode — `str(raw.get("mode") or "holdout").strip().lower()`
    const raw_val: std.json.ObjectMap = if (request.validation == .object)
        request.validation.object
    else
        .empty;
    var mode: []const u8 = "holdout";
    if (raw_val.get("mode")) |raw_mode| {
        if (jsonTruthy(raw_mode)) {
            const text = try pythonStr(arena, raw_mode);
            const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
            const buffer = try arena.alloc(u8, trimmed.len);
            mode = std.ascii.lowerString(buffer, trimmed);
        }
    }
    if (!isValidationMode(mode)) {
        const message = try std.fmt.allocPrint(
            arena,
            "validation.mode must be holdout|walk-forward|in-sample, got {s}",
            .{try pythonRepr(arena, mode)},
        );
        return flatError(allocator, "INVALID_VALIDATION", message);
    }

    const validation = ValidationSpec{
        .mode = mode,
        .holdout_frac = optFloat(raw_val, "holdout_frac", 0.3) catch
            return flatError(allocator, "INVALID_VALIDATION", "Invalid optimization parameters"),
        .train_bars = optInt(raw_val, "train_bars", 200) catch
            return flatError(allocator, "INVALID_VALIDATION", "Invalid optimization parameters"),
        .test_bars = optInt(raw_val, "test_bars", 50) catch
            return flatError(allocator, "INVALID_VALIDATION", "Invalid optimization parameters"),
        .step_bars = optInt(raw_val, "step_bars", 50) catch
            return flatError(allocator, "INVALID_VALIDATION", "Invalid optimization parameters"),
        .warmup_bars = optInt(raw_val, "warmup_bars", 0) catch
            return flatError(allocator, "INVALID_VALIDATION", "Invalid optimization parameters"),
    };

    const study = try runStudy(arena, request.script, request.data, space, .{
        .n_trials = request.n_trials,
        .sampler = request.sampler,
        .objective = request.objective,
        .validation = validation,
        .min_trades = request.min_trades,
        .seed = request.seed,
        .symbol = request.symbol,
        .oos_every_trial = request.oos_every_trial,
    });

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try writeStudy(&js, study);
    const body = try aw.toOwnedSlice();

    if (std.mem.eql(u8, study.status, "error")) {
        const error_text = study.@"error" orelse "";
        const mapping = optimizeErrorHttp(error_text);
        var error_aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer error_aw.deinit();
        // Splice `code`/`message` after the serialized body (the comma is
        // manual, like the ws_run result-frame splice). A fresh Stringify
        // per string keeps the state machine consistent — one .write() of a
        // bare string completes a JSON document, so each escaped value gets
        // its own instance over the same writer.
        try error_aw.writer.writeAll(body[0 .. body.len - 1]);
        try error_aw.writer.writeAll(",\"code\":");
        var code_stringifier: std.json.Stringify = .{ .writer = &error_aw.writer };
        try code_stringifier.write(mapping.code);
        try error_aw.writer.writeAll(",\"message\":");
        var message_stringifier: std.json.Stringify = .{ .writer = &error_aw.writer };
        try message_stringifier.write(error_text);
        try error_aw.writer.writeAll("}");
        allocator.free(body);
        return .{ .status = mapping.status, .body = try error_aw.toOwnedSlice() };
    }
    return .{ .status = .ok, .body = body };
}

fn writeFiniteOrNone(js: *std.json.Stringify, value: f64) Error!void {
    if (!std.math.isFinite(value)) {
        try js.write(null);
    } else {
        try js.write(value);
    }
}

fn writeStats(js: *std.json.Stringify, stats: StrategyStats) Error!void {
    try js.beginObject();
    try js.objectField("total_pnl");
    try writeFiniteOrNone(js, stats.total_pnl);
    try js.objectField("win_rate");
    try writeFiniteOrNone(js, stats.win_rate);
    try js.objectField("profit_factor");
    try writeFiniteOrNone(js, stats.profit_factor);
    try js.objectField("avg_trade");
    try writeFiniteOrNone(js, stats.avg_trade);
    try js.objectField("max_dd");
    try writeFiniteOrNone(js, stats.max_dd);
    try js.objectField("wins");
    try js.write(@as(i64, stats.wins));
    try js.objectField("losses");
    try js.write(@as(i64, stats.losses));
    try js.objectField("trades");
    try js.write(@as(i64, stats.trades));
    try js.endObject();
}

fn writeAssignments(js: *std.json.Stringify, assignments: []const ParamAssignment) Error!void {
    try js.beginObject();
    for (assignments) |assignment| {
        try js.objectField(assignment.name);
        switch (assignment.value) {
            .int => |number| try js.write(number),
            .float => |number| try writeFiniteOrNone(js, number),
            .boolean => |flag| try js.write(flag),
            .string => |text| try js.write(text),
        }
    }
    try js.endObject();
}

/// `StudyResult.to_dict()` — the exact Python key order.
fn writeStudy(js: *std.json.Stringify, study: StudyResult) Error!void {
    try js.beginObject();
    try js.objectField("status");
    try js.write(study.status);
    try js.objectField("sampler");
    try js.write(study.sampler);
    try js.objectField("objective");
    try js.write(study.objective);
    try js.objectField("validation");
    try js.beginObject();
    try js.objectField("mode");
    try js.write(study.validation.mode);
    try js.objectField("holdout_frac");
    try js.write(study.validation.holdout_frac);
    try js.objectField("train_bars");
    try js.write(@as(i64, study.validation.train_bars));
    try js.objectField("test_bars");
    try js.write(@as(i64, study.validation.test_bars));
    try js.objectField("step_bars");
    try js.write(@as(i64, study.validation.step_bars));
    try js.objectField("warmup_bars");
    try js.write(@as(i64, study.validation.warmup_bars));
    try js.endObject();
    try js.objectField("n_trials");
    try js.write(@as(u64, study.n_trials));
    try js.objectField("trials");
    try js.beginArray();
    for (study.trials) |trial| {
        try js.beginObject();
        try js.objectField("index");
        try js.write(@as(u64, trial.index));
        try js.objectField("params");
        try writeAssignments(js, trial.params);
        try js.objectField("is_stats");
        if (trial.is_stats) |stats| {
            try writeStats(js, stats);
        } else {
            try js.write(null);
        }
        try js.objectField("oos_stats");
        if (trial.oos_stats) |stats| {
            try writeStats(js, stats);
        } else {
            try js.write(null);
        }
        try js.objectField("is_score");
        if (trial.is_score) |score| {
            try writeFiniteOrNone(js, score);
        } else {
            try js.write(null);
        }
        try js.objectField("oos_score");
        if (trial.oos_score) |score| {
            try writeFiniteOrNone(js, score);
        } else {
            try js.write(null);
        }
        try js.objectField("error");
        if (trial.@"error") |message| {
            try js.write(message);
        } else {
            try js.write(null);
        }
        try js.objectField("engine_runs");
        try js.write(@as(u64, trial.engine_runs));
        try js.objectField("ms");
        try writeFiniteOrNone(js, trial.ms);
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("best_index");
    if (study.best_index) |index| {
        try js.write(@as(u64, index));
    } else {
        try js.write(null);
    }
    try js.objectField("best_params");
    if (study.best_params) |params| {
        try writeAssignments(js, params);
    } else {
        try js.write(null);
    }
    try js.objectField("best_is_score");
    if (study.best_is_score) |score| {
        try writeFiniteOrNone(js, score);
    } else {
        try js.write(null);
    }
    try js.objectField("best_oos_score");
    if (study.best_oos_score) |score| {
        try writeFiniteOrNone(js, score);
    } else {
        try js.write(null);
    }
    try js.objectField("engine_runs");
    try js.write(@as(u64, study.engine_runs));
    try js.objectField("ms");
    try writeFiniteOrNone(js, study.ms);
    try js.objectField("warning");
    if (study.warning) |warning| {
        try js.write(warning);
    } else {
        try js.write(null);
    }
    try js.objectField("error");
    if (study.@"error") |message| {
        try js.write(message);
    } else {
        try js.write(null);
    }
    try js.endObject();
}
