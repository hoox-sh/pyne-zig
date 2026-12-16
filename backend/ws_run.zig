// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `WS /ws/run` — the JSON text-frame protocol over the phase-1
//! `backend/ws.zig` transport (backend phase 3e).
//!
//! Mirrors the oracle's `ws_run` route (`backend/app.py`): a pure frame
//! loop, no socket code. Every message is one JSON object frame:
//!
//!   * `{"type":"ping"}` → `{"type":"pong","id":<id>}` — the pong ALWAYS
//!     carries `id` (`null` when the request omitted it);
//!   * invalid JSON → `BAD_JSON` error frame WITHOUT `id`; a valid non-object
//!     JSON value → `BAD_FRAME` without `id`;
//!   * a frame without `"type"` defaults to `"run"` (Python
//!     `str(msg.get("type") or "run")`: falsy type values — `null`, `false`,
//!     `0`, `""`, `[]` — are `"run"` too);
//!   * any other type → `UNKNOWN_TYPE` error frame WITH `id`;
//!   * a run frame carries the run body (`script`, `data`) plus the
//!     `_WS_RUN_OPTIONAL_FIELDS` (symbol, mode, data_source, data_options,
//!     inputs, profiler, libraries, timeout_seconds, from_bar, to_bar,
//!     timeframe; nulls omitted) and flows through the full REST `/run`
//!     path (`run.parseRunRequest` + `run.executeRun`); success → the REST
//!     `/run` success envelope plus `type:"result"` and the echoed `id`,
//!     failure → `{type:"error", id, message, code, status:"error"}`.
//!
//! The echoed `id` is whatever JSON value the client sent — the oracle
//! forwards `msg.get("id")` untyped, so integers and `null` round-trip.
//!
//! WS-level control frames behave like the phase-1 echo loop: ping is
//! answered with pong, close is echoed and ends the session, and protocol
//! violations are reported with the matching close code before returning.
//!
//! Documented divergences (none is pinned by the frozen transcript):
//!
//!   * `json.loads` accepts the bare literals `NaN`/`Infinity`; Zig
//!     `std.json` rejects them, so such frames answer `BAD_JSON` instead of
//!     `BAD_FRAME`;
//!   * a non-scalar `type` value (list/object) renders its Python `str()`
//!     approximation in the `Unknown type: …` message (the corpus
//!     normalizes `message` to `<message>`, presence/type only);
//!   * a `GET /ws/run` without upgrade headers falls through to the pure
//!     handler's 404 (the oracle's flask-sock wrapper crashes into a Flask
//!     HTML 500); the free-tier run gates stay unported, matching 3a/3b;
//!   * the run-failure `code` is the REST code re-serialized from
//!     `executeRun`'s body (identical strings; the oracle reads the same
//!     field off its in-process dict).
//!
//! Lifetime: each frame's payload and the JSON parsed from it are freed
//! before the next `readFrame`, so nothing borrows across frames. The HTTP
//! adapter owns the per-connection allocator (an arena in `main.zig`).

const std = @import("std");
const ws = @import("backend_ws");
const run_routes = @import("backend_run");

const Allocator = std.mem.Allocator;

/// `ws.Error` (transport/protocol) plus the run module's allocation/writer
/// failures. `OutOfMemory` and `WriteFailed` overlap on both sides.
pub const Error = ws.Error || run_routes.Error;

/// `_WS_RUN_OPTIONAL_FIELDS` — the run-optional fields a WS run frame
/// forwards to the REST body (null values are omitted, matching
/// `_ws_envelope_to_payload`).
pub const run_optional_fields = [_][]const u8{
    "symbol",
    "mode",
    "data_source",
    "data_options",
    "inputs",
    "profiler",
    "libraries",
    "timeout_seconds",
    "from_bar",
    "to_bar",
    "timeframe",
};

/// `script` + `data` + the optional fields, in the oracle's
/// payload-construction order.
const run_frame_fields = [_][]const u8{ "script", "data" } ++ run_optional_fields;

/// Serve the `/ws/run` protocol until the peer disconnects or closes.
pub fn serveRun(
    allocator: Allocator,
    transport: ws.Transport,
    max_payload: usize,
    config: run_routes.Config,
) Error!void {
    while (true) {
        const frame = ws.readFrame(allocator, transport, max_payload) catch |err| {
            switch (err) {
                error.EndOfStream => return,
                error.MessageTooLarge => sendClose(transport, 1009, "message too big"),
                error.FragmentedMessageUnsupported => sendClose(transport, 1003, "fragmented messages unsupported"),
                error.UnmaskedFrame,
                error.ProtocolError,
                error.ControlFrameTooLarge,
                error.InvalidCloseFrame,
                => sendClose(transport, 1002, "protocol error"),
                else => {},
            }
            return err;
        };
        defer allocator.free(frame.payload);

        switch (frame.opcode) {
            // The oracle receives text frames as `str` and binary frames as
            // bytes, then both go through `json.loads` — the framing does not
            // change the JSON semantics.
            .text, .binary => try serveJsonFrame(allocator, transport, frame.payload, config),
            .ping => try ws.writeFrame(transport, .pong, frame.payload),
            .pong => {},
            .close => {
                try ws.writeFrame(transport, .close, frame.payload);
                return;
            },
            .continuation => unreachable,
        }
    }
}

fn serveJsonFrame(
    allocator: Allocator,
    transport: ws.Transport,
    payload: []const u8,
    config: run_routes.Config,
) Error!void {
    // Invalid JSON → BAD_JSON (no id key).
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, payload, .{}) catch
        return sendFrameError(allocator, transport, "Invalid JSON frame", "BAD_JSON");

    // A valid non-object frame → BAD_FRAME (no id key).
    const object = switch (value) {
        .object => |object| object,
        else => return sendFrameError(allocator, transport, "Frame must be a JSON object", "BAD_FRAME"),
    };

    const id = object.get("id");
    const message_type = try pythonTypeName(allocator, object.get("type"));
    defer allocator.free(message_type);

    if (std.mem.eql(u8, message_type, "ping")) {
        return sendPong(allocator, transport, id);
    }
    if (!std.mem.eql(u8, message_type, "run")) {
        const message = try std.fmt.allocPrint(
            allocator,
            "Unknown type: {s}",
            .{message_type},
        );
        defer allocator.free(message);
        return sendIdError(allocator, transport, id, message, "UNKNOWN_TYPE", false);
    }

    // `_ws_envelope_to_payload`: script/data forward verbatim when present,
    // optional fields forward when present and non-null. Everything else
    // the frame carries (e.g. `webhook_url`, `id`, `type`) is dropped
    // before the REST schema ever sees it.
    var body: std.json.ObjectMap = .empty;
    defer body.deinit(allocator);
    inline for (run_frame_fields) |field| {
        if (object.get(field)) |field_value| {
            const optional = comptime is_optional_field(field);
            if (!optional or field_value != .null) {
                try body.put(allocator, field, field_value);
            }
        }
    }

    const parsed = try run_routes.parseRunRequest(allocator, .{ .object = body });
    defer parsed.deinit(allocator);
    const request = switch (parsed) {
        .ok => |request| request,
        .err => |validation| return sendIdError(
            allocator,
            transport,
            id,
            validation.message,
            validation.code.text(),
            true,
        ),
    };

    const response = try run_routes.executeRun(allocator, request, config);

    // The response body is the REST envelope. `status:"error"` collapses to
    // the 5-key WS error frame; success appends `type` + `id` to the whole
    // envelope (the oracle does `out = dict(body); out["type"]=…`).
    const body_value = std.json.parseFromSliceLeaky(std.json.Value, allocator, response.body, .{}) catch {
        return sendIdError(allocator, transport, id, "Run failed", null, true);
    };
    const body_object = switch (body_value) {
        .object => |envelope| envelope,
        else => return sendIdError(allocator, transport, id, "Run failed", null, true),
    };
    const status = body_object.get("status");
    if (status != null and status.? == .string and std.mem.eql(u8, status.?.string, "error")) {
        return sendIdError(
            allocator,
            transport,
            id,
            messageOf(body_object),
            codeOf(body_object),
            true,
        );
    }
    return sendResultFrame(allocator, transport, response.body, id);
}

fn is_optional_field(comptime field: []const u8) bool {
    inline for (run_optional_fields) |optional| {
        if (comptime std.mem.eql(u8, optional, field)) return true;
    }
    return false;
}

fn messageOf(object: std.json.ObjectMap) []const u8 {
    const message = object.get("message") orelse return "Run failed";
    if (message != .string or message.string.len == 0) return "Run failed";
    return message.string;
}

fn codeOf(object: std.json.ObjectMap) ?[]const u8 {
    const code = object.get("code") orelse return null;
    if (code != .string or code.string.len == 0) return null;
    return code.string;
}

// ---------------------------------------------------------------------------
// Server frames
// ---------------------------------------------------------------------------

fn sendPong(allocator: Allocator, transport: ws.Transport, id: ?std.json.Value) Error!void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("type");
    try js.write("pong");
    try js.objectField("id");
    try writeId(&js, id);
    try js.endObject();
    try ws.writeFrame(transport, .text, aw.written());
}

/// A frame-shape error (`BAD_JSON`/`BAD_FRAME`): `{type, message, code}` —
/// the oracle constructs these without an `id` key.
fn sendFrameError(
    allocator: Allocator,
    transport: ws.Transport,
    message: []const u8,
    code: []const u8,
) Error!void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("type");
    try js.write("error");
    try js.objectField("message");
    try js.write(message);
    try js.objectField("code");
    try js.write(code);
    try js.endObject();
    try ws.writeFrame(transport, .text, aw.written());
}

/// A protocol error frame (`UNKNOWN_TYPE`, run failures): the oracle's key
/// order `{type, id, message, code}` plus `status:"error"` on run failures.
/// `id` is always written (null when the frame omitted it); `code` may be
/// null (the oracle's `body.get("code")`).
fn sendIdError(
    allocator: Allocator,
    transport: ws.Transport,
    id: ?std.json.Value,
    message: []const u8,
    code: ?[]const u8,
    with_status: bool,
) Error!void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    try js.beginObject();
    try js.objectField("type");
    try js.write("error");
    try js.objectField("id");
    try writeId(&js, id);
    try js.objectField("message");
    try js.write(message);
    try js.objectField("code");
    if (code) |text| {
        try js.write(text);
    } else {
        try js.write(null);
    }
    if (with_status) {
        try js.objectField("status");
        try js.write("error");
    }
    try js.endObject();
    try ws.writeFrame(transport, .text, aw.written());
}

/// `out = dict(body); out["type"] = "result"; out["id"] = req_id` — append
/// `type` and `id` after the REST envelope's keys, splicing the serialized
/// body so no value round-trips through a second parse.
fn sendResultFrame(
    allocator: Allocator,
    transport: ws.Transport,
    body: []const u8,
    id: ?std.json.Value,
) Error!void {
    std.debug.assert(body.len >= 2 and body[0] == '{' and body[body.len - 1] == '}');

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const writer = &aw.writer;
    var js: std.json.Stringify = .{ .writer = writer };
    try writer.writeAll(body[0 .. body.len - 1]);
    try writer.writeAll(",\"type\":\"result\",\"id\":");
    try writeId(&js, id);
    try writer.writeAll("}");
    try ws.writeFrame(transport, .text, aw.written());
}

/// The id echoes verbatim; `null` when the frame omitted it.
fn writeId(js: *std.json.Stringify, id: ?std.json.Value) Error!void {
    const value = id orelse return js.write(null);
    try js.write(value);
}

/// Mirror the phase-1 echo loop's close-on-protocol-error behavior.
fn sendClose(transport: ws.Transport, code: u16, reason: []const u8) void {
    var payload: [125]u8 = undefined;
    const reason_len = @min(reason.len, payload.len - 2);
    std.mem.writeInt(u16, payload[0..2], code, .big);
    @memcpy(payload[2 .. 2 + reason_len], reason[0..reason_len]);
    ws.writeFrame(transport, .close, payload[0 .. 2 + reason_len]) catch {};
}

// ---------------------------------------------------------------------------
// Python semantics
// ---------------------------------------------------------------------------

/// `str(msg.get("type") or "run")`: a missing/null/`false`/`0`/`""`/empty
/// type defaults to `"run"` (Python truthiness); strings pass through; other
/// scalars render their Python `str()` form; containers render a Python-repr
/// approximation (the corpus normalizes `message` text, presence/type
/// only). The result is always caller-owned.
fn pythonTypeName(allocator: Allocator, value: ?std.json.Value) Error![]const u8 {
    const raw = value orelse return allocator.dupe(u8, "run");
    switch (raw) {
        .null => return allocator.dupe(u8, "run"),
        .bool => |flag| return allocator.dupe(u8, if (flag) "True" else "run"),
        .integer => |number| {
            if (number == 0) return allocator.dupe(u8, "run");
            return std.fmt.allocPrint(allocator, "{d}", .{number});
        },
        .float => |number| return pythonFloatName(allocator, number),
        .number_string => |text| {
            const number = std.fmt.parseFloat(f64, text) catch return allocator.dupe(u8, text);
            if (number == 0) return allocator.dupe(u8, "run");
            return pythonFloatName(allocator, number);
        },
        .string => |text| {
            if (text.len == 0) return allocator.dupe(u8, "run");
            return allocator.dupe(u8, text);
        },
        .array => |array| {
            if (array.items.len == 0) return allocator.dupe(u8, "run");
            return allocator.dupe(u8, "[…]");
        },
        .object => return allocator.dupe(u8, "{…}"),
    }
}

/// Python `str(float)`: shortest decimal repr with at least one fractional
/// digit (`4.0`, not `4`); `inf`/`-inf`/`nan` keep their Python names
/// (`bool(nan)` is false, so NaN never reaches here).
fn pythonFloatName(allocator: Allocator, number: f64) Error![]const u8 {
    if (std.math.isNan(number)) return allocator.dupe(u8, "run");
    if (std.math.isInf(number)) {
        return allocator.dupe(u8, if (number > 0) "inf" else "-inf");
    }
    var buffer: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch
        return allocator.dupe(u8, "float");
    if (std.mem.indexOfAny(u8, text, ".eE") != null) return allocator.dupe(u8, text);
    return std.fmt.allocPrint(allocator, "{s}.0", .{text});
}
