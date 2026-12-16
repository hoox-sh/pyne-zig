// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 3e: `WS /ws/run`.
//!
//! Replays the frozen 8-frame transcript `tests/contract/ws/run.json` over
//! the in-memory transport (ping/pong, interpret run/result, unknown-type and
//! invalid-JSON errors) and pins the frame protocol around it: the pong and
//! the id-carrying error frames always echo `id` (`null` when omitted),
//! BAD_JSON/BAD_FRAME omit it, a frame without `type` defaults to `run`,
//! null optionals are dropped by the WS→REST envelope mapping, and the
//! result frame equals the REST `/run` success envelope.
//!
//! `zig build test` does NOT collect inline tests from named modules
//! (root-module files only), so this file owns the ws_run unit tests; the
//! module reference below only forces its top-level analysis.

const std = @import("std");
const ws = @import("backend_ws");
const ws_run = @import("backend_ws_run");
const app = @import("backend_app");

const transcript_json = @embedFile("contract/ws/run.json");

// Referencing the module forces its top-level analysis (naming every pub
// decl); the unit tests live in this file.
test "ws run: module analysed" {
    _ = ws_run;
}

// ---------------------------------------------------------------------------
// Fake transport (the phase-1 `tests/backend_ws_test.zig` style)
// ---------------------------------------------------------------------------

const MemTransport = struct {
    input: []const u8,
    input_pos: usize = 0,
    output: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    fn read(ctx: *anyopaque, buffer: []u8) anyerror!usize {
        const self: *MemTransport = @ptrCast(@alignCast(ctx));
        if (self.input_pos >= self.input.len) return error.EndOfStream;
        const count = @min(buffer.len, self.input.len - self.input_pos);
        @memcpy(buffer[0..count], self.input[self.input_pos..][0..count]);
        self.input_pos += count;
        return count;
    }

    fn writeAll(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *MemTransport = @ptrCast(@alignCast(ctx));
        try self.output.appendSlice(self.allocator, bytes);
    }

    fn transport(self: *MemTransport) ws.Transport {
        return .{
            .ctx = self,
            .vtable = &.{
                .read = read,
                .writeAll = writeAll,
            },
        };
    }
};

const mask_key = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };

fn appendClientFrame(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    opcode: ws.Opcode,
    payload: []const u8,
) !void {
    try out.append(allocator, 0x80 | @as(u8, @backingInt(opcode)));
    if (payload.len < 126) {
        try out.append(allocator, 0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 0xffff) {
        // Extended 16-bit length (RFC 6455 §5.2).
        try out.append(allocator, 0x80 | 126);
        var len_bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &len_bytes, @intCast(payload.len), .big);
        try out.appendSlice(allocator, &len_bytes);
    } else {
        try out.append(allocator, 0x80 | 127);
        var len_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_bytes, payload.len, .big);
        try out.appendSlice(allocator, &len_bytes);
    }
    try out.appendSlice(allocator, &mask_key);
    for (payload, 0..) |byte, index| {
        try out.append(allocator, byte ^ mask_key[index % 4]);
    }
}

/// Parse the next unmasked server frame at `position`.
fn parseServerFrame(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    position: *usize,
) !ws.Frame {
    if (position.* + 2 > bytes.len) return error.ShortFrame;
    const first = bytes[position.*];
    const second = bytes[position.* + 1];
    position.* += 2;

    if (second & 0x80 != 0) return error.ServerFrameMasked;
    var payload_len: usize = second & 0x7f;
    if (payload_len == 126) {
        if (position.* + 2 > bytes.len) return error.ShortFrame;
        payload_len = std.mem.readInt(u16, bytes[position.*..][0..2], .big);
        position.* += 2;
    } else if (payload_len == 127) {
        if (position.* + 8 > bytes.len) return error.ShortFrame;
        payload_len = @intCast(std.mem.readInt(u64, bytes[position.*..][0..8], .big));
        position.* += 8;
    }
    if (position.* + payload_len > bytes.len) return error.ShortFrame;

    const opcode: ws.Opcode = switch (first & 0x0f) {
        1 => .text,
        2 => .binary,
        8 => .close,
        9 => .ping,
        10 => .pong,
        else => return error.BadOpcode,
    };
    const payload = try allocator.dupe(u8, bytes[position.*..][0..payload_len]);
    position.* += payload_len;
    return .{ .fin = first & 0x80 != 0, .opcode = opcode, .payload = payload };
}

/// Collect the server's text frames (the JSON protocol messages) in order.
fn serverTextFrames(
    allocator: std.mem.Allocator,
    output: []const u8,
) ![]ws.Frame {
    var frames: std.ArrayList(ws.Frame) = .empty;
    errdefer frames.deinit(allocator);
    var position: usize = 0;
    while (position < output.len) {
        const frame = try parseServerFrame(allocator, output, &position);
        if (frame.opcode == .text) try frames.append(allocator, frame);
    }
    return frames.toOwnedSlice(allocator);
}

/// Drive `serveRun` over one client input and return the server's JSON text
/// frames. The transport closes at the end of the scripted input.
fn serveOnce(allocator: std.mem.Allocator, client_bytes: []const u8) ![]ws.Frame {
    var transport: MemTransport = .{ .input = client_bytes, .allocator = allocator };
    defer transport.output.deinit(allocator);
    try ws_run.serveRun(allocator, transport.transport(), ws.max_message_bytes, .{});
    return serverTextFrames(allocator, transport.output.items);
}

// ---------------------------------------------------------------------------
// Frozen-transcript comparator (rules-v3-ws placeholders)
// ---------------------------------------------------------------------------

/// Semantic JSON comparison against a frozen transcript frame: `<id>` accepts
/// any echoed value (non-null), `<run_id>`/`<message>` any string, `<duration>`
/// any number or null, `<count>` any integer or null. Objects compare
/// unordered with equal key counts (so an extra `id` key on a BAD_JSON frame
/// fails); numbers compare numerically across the int/float tag boundary.
fn expectJsonMatches(expected: std.json.Value, actual: std.json.Value) !void {
    switch (expected) {
        .null => try std.testing.expect(actual == .null),
        .bool => |flag| {
            try std.testing.expect(actual == .bool);
            try std.testing.expectEqual(flag, actual.bool);
        },
        .integer => |n| try expectNumberMatches(@floatFromInt(n), actual),
        .float => |n| try expectNumberMatches(n, actual),
        .number_string => |text| {
            const n = std.fmt.parseFloat(f64, text) catch return error.TestExpectedEqual;
            try expectNumberMatches(n, actual);
        },
        .string => |text| {
            if (std.mem.eql(u8, text, "<id>")) {
                try std.testing.expect(actual != .null);
                return;
            }
            if (std.mem.eql(u8, text, "<run_id>") or std.mem.eql(u8, text, "<message>")) {
                try std.testing.expect(actual == .string);
                return;
            }
            if (std.mem.eql(u8, text, "<count>")) {
                try std.testing.expect(actual == .integer or actual == .null);
                return;
            }
            if (std.mem.eql(u8, text, "<duration>")) {
                try std.testing.expect(actual == .integer or actual == .float or actual == .null);
                return;
            }
            try std.testing.expect(actual == .string);
            try std.testing.expectEqualStrings(text, actual.string);
        },
        .array => |items| {
            try std.testing.expect(actual == .array);
            try std.testing.expectEqual(items.items.len, actual.array.items.len);
            for (items.items, actual.array.items) |want, got| {
                try expectJsonMatches(want, got);
            }
        },
        .object => |obj| {
            try std.testing.expect(actual == .object);
            try std.testing.expectEqual(obj.count(), actual.object.count());
            var iterator = obj.iterator();
            while (iterator.next()) |entry| {
                const got = actual.object.get(entry.key_ptr.*) orelse {
                    std.debug.print("missing key: {s}\n", .{entry.key_ptr.*});
                    return error.TestExpectedEqual;
                };
                try expectJsonMatches(entry.value_ptr.*, got);
            }
        },
    }
}

fn expectNumberMatches(expected: f64, actual: std.json.Value) !void {
    const got: f64 = switch (actual) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => {
            std.debug.print("expected a number, found {s}\n", .{@tagName(actual)});
            return error.TestExpectedEqual;
        },
    };
    if (expected != got) {
        std.debug.print("expected {d}, found {d}\n", .{ expected, got });
        return error.TestExpectedEqual;
    }
}

fn parseLeakyValue(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
}

// ---------------------------------------------------------------------------
// Frozen-transcript replay
// ---------------------------------------------------------------------------

/// The original client ids of the phase-0c capture (`contract_ws.py`
/// RUN_SESSIONS), substituted for the transcript's normalized `<id>` — the
/// server frames must echo them back.
const transcript_ids = [_][]const u8{ "p1", "r1", "e1" };

test "ws run replays the frozen 8-frame transcript" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const transcript = try parseLeakyValue(allocator, transcript_json);
    const session = transcript.object.get("sessions").?.array.items[0];
    const frames = session.object.get("frames").?.array.items;
    try std.testing.expectEqual(@as(usize, 8), frames.len);

    // Build the masked client input: c2s frames re-serialized with the
    // original ids; raw frames sent as their raw text.
    var client: std.ArrayList(u8) = .empty;
    var next_id: usize = 0;
    for (frames) |record| {
        // The transcript interleaves directions: c2s records are the client
        // input built here; s2c records are the expected server output,
        // compared after the session runs.
        if (std.mem.eql(u8, "s2c", record.object.get("dir").?.string)) continue;
        const frame = record.object.get("frame").?;
        if (frame == .object and frame.object.get("raw") != null) {
            try appendClientFrame(&client, allocator, .text, frame.object.get("raw").?.string);
            continue;
        }
        var frame_object = frame.object;
        if (frame_object.get("id")) |id| {
            try std.testing.expectEqualStrings("<id>", id.string);
            try frame_object.put(allocator, "id", .{ .string = transcript_ids[next_id] });
            next_id += 1;
        }
        var aw: std.Io.Writer.Allocating = .init(allocator);
        var js: std.json.Stringify = .{ .writer = &aw.writer };
        try js.write(@as(std.json.Value, .{ .object = frame_object }));
        try appendClientFrame(&client, allocator, .text, aw.written());
    }
    try std.testing.expectEqual(transcript_ids.len, next_id);

    const server_frames = try serveOnce(allocator, client.items);
    defer {
        for (server_frames) |frame| allocator.free(frame.payload);
        allocator.free(server_frames);
    }

    // The server frames must match the transcript's s2c records in order.
    var server_index: usize = 0;
    for (frames) |record| {
        if (std.mem.eql(u8, record.object.get("dir").?.string, "c2s")) continue;
        const expected = record.object.get("frame").?;
        try std.testing.expect(server_index < server_frames.len);
        const actual = try parseLeakyValue(allocator, server_frames[server_index].payload);
        server_index += 1;
        try expectJsonMatches(expected, actual);
    }
    try std.testing.expectEqual(
        countServerRecords(frames),
        server_index,
    );
    try std.testing.expectEqual(countServerRecords(frames), server_frames.len);
}

fn countServerRecords(frames: []std.json.Value) usize {
    var count: usize = 0;
    for (frames) |record| {
        if (std.mem.eql(u8, record.object.get("dir").?.string, "s2c")) count += 1;
    }
    return count;
}

// ---------------------------------------------------------------------------
// The result frame equals the REST /run envelope
// ---------------------------------------------------------------------------

const bars_json =
    \\[{"time":1700000000,"open":100.0,"high":101.0,"low":99.0,"close":100.5,"volume":1000.0},
    \\ {"time":1700086400,"open":101.0,"high":102.0,"low":100.0,"close":101.5,"volume":1001.0},
    \\ {"time":1700172800,"open":102.0,"high":103.0,"low":101.0,"close":102.5,"volume":1002.0},
    \\ {"time":1700259200,"open":103.0,"high":104.0,"low":102.0,"close":103.5,"volume":1003.0},
    \\ {"time":1700345600,"open":104.0,"high":105.0,"low":103.0,"close":104.5,"volume":1004.0}]
;

// The same run through `POST /run` and through a WS run frame: the result
// frame must equal the REST envelope plus `type:"result"` and the echoed id.
// `run_id` (fresh randomness per run) and the `*_ms` timings are the only
// volatile keys — both must be present on both sides.
test "ws run result frame equals the REST /run envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const run_body = "{\"script\":\"plot(close)\",\"data\":" ++ bars_json ++
        ",\"mode\":\"interpret\"}";

    // REST side.
    const json_headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json" },
    };
    const rest_response = try app.handleRequest(allocator, .{
        .method = .POST,
        .target = "/run",
        .headers = &json_headers,
        .body = run_body,
    });
    try std.testing.expectEqual(.ok, rest_response.status);
    const rest_body = try parseLeakyValue(allocator, rest_response.body);

    // WS side.
    const frame_json = "{\"type\":\"run\",\"id\":\"r1\",\"script\":\"plot(close)\"," ++
        "\"data\":" ++ bars_json ++ ",\"mode\":\"interpret\"}";
    var client: std.ArrayList(u8) = .empty;
    try appendClientFrame(&client, allocator, .text, frame_json);
    const server_frames = try serveOnce(allocator, client.items);
    defer {
        for (server_frames) |frame| allocator.free(frame.payload);
        allocator.free(server_frames);
    }
    try std.testing.expectEqual(@as(usize, 1), server_frames.len);
    var result = try parseLeakyValue(allocator, server_frames[0].payload);

    // The result frame carries the whole envelope plus type + id.
    try std.testing.expect(result == .object);
    try std.testing.expectEqual(rest_body.object.count() + 2, result.object.count());
    try std.testing.expectEqualStrings("result", result.object.get("type").?.string);
    try std.testing.expectEqualStrings("r1", result.object.get("id").?.string);

    // Deep-compare the envelope only: drop the two frame keys the WS layer
    // splices in (their presence and values are asserted above).
    _ = result.object.orderedRemove("type");
    _ = result.object.orderedRemove("id");
    try expectEnvelopeEquals(rest_body, result);
}

/// Deep equality over the envelope except the per-run volatile keys: `run_id`
/// (CSPRNG per run) and the `*_ms` timings. Both sides must still carry the
/// keys — only the values are excused.
fn expectEnvelopeEquals(expected: std.json.Value, actual: std.json.Value) !void {
    switch (expected) {
        .null => try std.testing.expect(actual == .null),
        .bool => |flag| {
            try std.testing.expect(actual == .bool);
            try std.testing.expectEqual(flag, actual.bool);
        },
        .integer => |n| try expectNumberMatches(@floatFromInt(n), actual),
        .float => |n| try expectNumberMatches(n, actual),
        .number_string => |text| {
            const n = std.fmt.parseFloat(f64, text) catch return error.TestExpectedEqual;
            try expectNumberMatches(n, actual);
        },
        .string => |text| {
            try std.testing.expect(actual == .string);
            try std.testing.expectEqualStrings(text, actual.string);
        },
        .array => |items| {
            try std.testing.expect(actual == .array);
            try std.testing.expectEqual(items.items.len, actual.array.items.len);
            for (items.items, actual.array.items) |want, got| {
                try expectEnvelopeEquals(want, got);
            }
        },
        .object => |obj| {
            try std.testing.expect(actual == .object);
            try std.testing.expectEqual(obj.count(), actual.object.count());
            var iterator = obj.iterator();
            while (iterator.next()) |entry| {
                const key = entry.key_ptr.*;
                const got = actual.object.get(key) orelse {
                    std.debug.print("missing key: {s}\n", .{key});
                    return error.TestExpectedEqual;
                };
                if (isVolatileEnvelopeKey(key)) continue;
                try expectEnvelopeEquals(entry.value_ptr.*, got);
            }
        },
    }
}

fn isVolatileEnvelopeKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "run_id") or
        std.mem.eql(u8, key, "total_ms") or
        std.mem.eql(u8, key, "parse_ms") or
        std.mem.eql(u8, key, "eval_ms") or
        std.mem.eql(u8, key, "prewarm_ms");
}

// ---------------------------------------------------------------------------
// Protocol pinning (unit tests owned by this file)
// ---------------------------------------------------------------------------

fn serveSingleJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    var client: std.ArrayList(u8) = .empty;
    try appendClientFrame(&client, allocator, .text, text);
    const server_frames = try serveOnce(allocator, client.items);
    defer {
        for (server_frames) |frame| allocator.free(frame.payload);
        allocator.free(server_frames);
    }
    try std.testing.expectEqual(@as(usize, 1), server_frames.len);
    return parseLeakyValue(allocator, server_frames[0].payload);
}

test "ws run pong carries id null when omitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const pong = try serveSingleJson(allocator, "{\"type\":\"ping\"}");
    try std.testing.expectEqual(@as(usize, 2), pong.object.count());
    try std.testing.expectEqualStrings("pong", pong.object.get("type").?.string);
    try std.testing.expect(pong.object.get("id").? == .null);
}

test "ws run pong echoes integer ids verbatim" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const pong = try serveSingleJson(allocator, "{\"type\":\"ping\",\"id\":42}");
    try std.testing.expectEqualStrings("pong", pong.object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 42), pong.object.get("id").?.integer);
}

test "ws run invalid JSON answers BAD_JSON without id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const frame = try serveSingleJson(allocator, "not json");
    try std.testing.expectEqual(@as(usize, 3), frame.object.count());
    try std.testing.expectEqualStrings("error", frame.object.get("type").?.string);
    try std.testing.expectEqualStrings("Invalid JSON frame", frame.object.get("message").?.string);
    try std.testing.expectEqualStrings("BAD_JSON", frame.object.get("code").?.string);
    try std.testing.expect(frame.object.get("id") == null);
}

test "ws run non-object JSON answers BAD_FRAME without id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const frame = try serveSingleJson(allocator, "[1,2]");
    try std.testing.expectEqual(@as(usize, 3), frame.object.count());
    try std.testing.expectEqualStrings("error", frame.object.get("type").?.string);
    try std.testing.expectEqualStrings("Frame must be a JSON object", frame.object.get("message").?.string);
    try std.testing.expectEqualStrings("BAD_FRAME", frame.object.get("code").?.string);
    try std.testing.expect(frame.object.get("id") == null);
}

test "ws run unknown type carries id even when omitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const frame = try serveSingleJson(allocator, "{\"type\":\"bogus\"}");
    try std.testing.expectEqual(@as(usize, 4), frame.object.count());
    try std.testing.expectEqualStrings("error", frame.object.get("type").?.string);
    try std.testing.expect(frame.object.get("id").? == .null);
    try std.testing.expectEqualStrings("Unknown type: bogus", frame.object.get("message").?.string);
    try std.testing.expectEqualStrings("UNKNOWN_TYPE", frame.object.get("code").?.string);
    // Frame-shape errors never carry `status`; UNKNOWN_TYPE does not either.
    try std.testing.expect(frame.object.get("status") == null);
}

test "ws run non-string types render their Python str() form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        const frame = try serveSingleJson(allocator, "{\"type\":true,\"id\":9}");
        try std.testing.expectEqualStrings("Unknown type: True", frame.object.get("message").?.string);
        try std.testing.expectEqual(@as(i64, 9), frame.object.get("id").?.integer);
    }
    {
        const frame = try serveSingleJson(allocator, "{\"type\":4.5,\"id\":9}");
        try std.testing.expectEqualStrings("Unknown type: 4.5", frame.object.get("message").?.string);
    }
    {
        const frame = try serveSingleJson(allocator, "{\"type\":42,\"id\":9}");
        try std.testing.expectEqualStrings("Unknown type: 42", frame.object.get("message").?.string);
    }
}

test "ws run frames without type default to run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Falsy type values are Python `or` defaults: null/false/0/"" all run.
    const falsy = [_][]const u8{
        "{\"script\":\"plot(close)\",\"data\":" ++ bars_json ++ "}",
        "{\"type\":null,\"script\":\"plot(close)\",\"data\":" ++ bars_json ++ "}",
        "{\"type\":\"\",\"script\":\"plot(close)\",\"data\":" ++ bars_json ++ "}",
        "{\"type\":0,\"script\":\"plot(close)\",\"data\":" ++ bars_json ++ "}",
        "{\"type\":false,\"script\":\"plot(close)\",\"data\":" ++ bars_json ++ "}",
    };
    for (falsy) |text| {
        const result = try serveSingleJson(allocator, text);
        try std.testing.expectEqualStrings("result", result.object.get("type").?.string);
        try std.testing.expect(result.object.get("id").? == .null);
    }
}

test "ws run null optionals are dropped by the envelope mapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Null symbol/mode resolve to the REST defaults; a null data_source would
    // be a datafeed source and fail closed, so it is omitted here and the
    // mode/symbol defaults are the observable.
    const text = "{\"type\":\"run\",\"id\":\"n1\",\"script\":\"plot(close)\"," ++
        "\"data\":" ++ bars_json ++ ",\"symbol\":null,\"mode\":null}";
    const result = try serveSingleJson(allocator, text);
    try std.testing.expectEqualStrings("result", result.object.get("type").?.string);
    // The REST path defaults `data_source` to "chart" when the request sets
    // none (run.zig:1270) — the WS result frame flows through the same path.
    try std.testing.expectEqualStrings("chart", result.object.get("data_source").?.string);
    try std.testing.expectEqualStrings("interpret", result.object.get("mode").?.string);
}

test "ws run envelope mapping drops fields outside the optional set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // `webhook_url`/`forward_alerts` are NOT in `_WS_RUN_OPTIONAL_FIELDS`:
    // the frame drops them before the REST schema sees them, so a webhook
    // URL the REST route would block never triggers here.
    const text = "{\"type\":\"run\",\"id\":\"w1\",\"script\":\"plot(close)\"," ++
        "\"data\":" ++ bars_json ++ ",\"webhook_url\":\"http://localhost/hook\"," ++
        "\"forward_alerts\":false}";
    const result = try serveSingleJson(allocator, text);
    try std.testing.expectEqualStrings("result", result.object.get("type").?.string);
}

test "ws run missing script answers the validation error frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const frame = try serveSingleJson(
        allocator,
        "{\"type\":\"run\",\"id\":\"m1\",\"data\":" ++ bars_json ++ "}",
    );
    try std.testing.expectEqual(@as(usize, 5), frame.object.count());
    try std.testing.expectEqualStrings("error", frame.object.get("type").?.string);
    try std.testing.expectEqualStrings("m1", frame.object.get("id").?.string);
    try std.testing.expectEqualStrings("MISSING_FIELD", frame.object.get("code").?.string);
    try std.testing.expectEqualStrings(
        "Missing required field: 'script'.",
        frame.object.get("message").?.string,
    );
    try std.testing.expectEqualStrings("error", frame.object.get("status").?.string);
}

test "ws run parse failure answers EXECUTION_ERROR with status" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const text = "{\"type\":\"run\",\"id\":\"p1\",\"script\":\"indicator(\"," ++
        "\"data\":" ++ bars_json ++ "}";
    const frame = try serveSingleJson(allocator, text);
    try std.testing.expectEqual(@as(usize, 5), frame.object.count());
    try std.testing.expectEqualStrings("error", frame.object.get("type").?.string);
    try std.testing.expectEqualStrings("p1", frame.object.get("id").?.string);
    try std.testing.expectEqualStrings("EXECUTION_ERROR", frame.object.get("code").?.string);
    const message = frame.object.get("message").?.string;
    try std.testing.expect(std.mem.startsWith(u8, message, "Parse Error: "));
    try std.testing.expectEqualStrings("error", frame.object.get("status").?.string);
}

test "ws run WS-level control frames behave like the echo loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // WS-level ping → pong (control frame, not the JSON protocol).
    var client: std.ArrayList(u8) = .empty;
    try appendClientFrame(&client, allocator, .ping, "hi");
    // JSON-level ping → pong frame, for contrast.
    try appendClientFrame(&client, allocator, .text, "{\"type\":\"ping\",\"id\":\"j1\"}");
    // Close is echoed and ends the session.
    try appendClientFrame(&client, allocator, .close, &[_]u8{ 0x03, 0xe8 });

    var transport: MemTransport = .{ .input = client.items, .allocator = allocator };
    defer transport.output.deinit(allocator);
    try ws_run.serveRun(allocator, transport.transport(), ws.max_message_bytes, .{});

    var position: usize = 0;
    const pong_control = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(pong_control.payload);
    try std.testing.expectEqual(.pong, pong_control.opcode);
    try std.testing.expectEqualStrings("hi", pong_control.payload);

    const pong_json = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(pong_json.payload);
    try std.testing.expectEqual(.text, pong_json.opcode);
    const parsed = try parseLeakyValue(allocator, pong_json.payload);
    try std.testing.expectEqualStrings("pong", parsed.object.get("type").?.string);
    try std.testing.expectEqualStrings("j1", parsed.object.get("id").?.string);

    const close = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(close.payload);
    try std.testing.expectEqual(.close, close.opcode);
    try std.testing.expectEqual(@as(u16, 1000), std.mem.readInt(u16, close.payload[0..2], .big));
}
