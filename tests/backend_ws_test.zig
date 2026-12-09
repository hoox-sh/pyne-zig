// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Phase 1 WebSocket tests over an in-memory transport. No sockets.

const std = @import("std");
const ws = @import("backend_ws");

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
    fin: bool,
    rsv1: bool,
    masked: bool,
) !void {
    var first: u8 = @backingInt(opcode);
    if (fin) first |= 0x80;
    if (rsv1) first |= 0x40;
    try out.append(allocator, first);

    const mask_bit: u8 = if (masked) 0x80 else 0;
    if (payload.len <= 125) {
        try out.append(allocator, mask_bit | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 0xffff) {
        try out.append(allocator, mask_bit | 126);
        var extended: [2]u8 = undefined;
        std.mem.writeInt(u16, &extended, @intCast(payload.len), .big);
        try out.appendSlice(allocator, &extended);
    } else {
        try out.append(allocator, mask_bit | 127);
        var extended: [8]u8 = undefined;
        std.mem.writeInt(u64, &extended, @intCast(payload.len), .big);
        try out.appendSlice(allocator, &extended);
    }

    if (masked) try out.appendSlice(allocator, &mask_key);
    for (payload, 0..) |byte, index| {
        try out.append(allocator, if (masked) byte ^ mask_key[index % 4] else byte);
    }
}

fn clientFrame(
    allocator: std.mem.Allocator,
    opcode: ws.Opcode,
    payload: []const u8,
    fin: bool,
    rsv1: bool,
    masked: bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendClientFrame(&out, allocator, opcode, payload, fin, rsv1, masked);
    return out.toOwnedSlice(allocator);
}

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
        0 => .continuation,
        1 => .text,
        2 => .binary,
        8 => .close,
        9 => .ping,
        10 => .pong,
        else => return error.BadOpcode,
    };
    const payload = try allocator.dupe(u8, bytes[position.*..][0..payload_len]);
    position.* += payload_len;
    return .{
        .fin = first & 0x80 != 0,
        .opcode = opcode,
        .payload = payload,
    };
}

fn closeCode(payload: []const u8) !u16 {
    if (payload.len < 2) return error.NoCloseCode;
    return std.mem.readInt(u16, payload[0..2], .big);
}

test "accept key matches the RFC 6455 vector" {
    const accept = ws.computeAccept("dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
}

test "handshake response carries the accept key" {
    const allocator = std.testing.allocator;
    var transport: MemTransport = .{ .input = "", .allocator = allocator };
    defer transport.output.deinit(allocator);

    const accept = ws.computeAccept("dGhlIHNhbXBsZSBub25jZQ==");
    try ws.writeHandshakeResponse(transport.transport(), &accept, &.{});
    try std.testing.expect(std.mem.startsWith(u8, transport.output.items, "HTTP/1.1 101 "));
    try std.testing.expect(std.mem.indexOf(
        u8,
        transport.output.items,
        "sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n",
    ) != null);
}

test "upgrade validation rejects missing key and wrong version" {
    const good = [_]std.http.Header{
        .{ .name = "Upgrade", .value = "websocket" },
        .{ .name = "Sec-WebSocket-Key", .value = "dGhlIHNhbXBsZSBub25jZQ==" },
        .{ .name = "Sec-WebSocket-Version", .value = "13" },
    };
    const key = try ws.validateUpgrade(.GET, &good);
    try std.testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", key);

    const missing_key = [_]std.http.Header{
        .{ .name = "Upgrade", .value = "websocket" },
        .{ .name = "Sec-WebSocket-Version", .value = "13" },
    };
    try std.testing.expectError(error.MissingKey, ws.validateUpgrade(.GET, &missing_key));

    const wrong_version = [_]std.http.Header{
        .{ .name = "Upgrade", .value = "websocket" },
        .{ .name = "Sec-WebSocket-Key", .value = "abc" },
        .{ .name = "Sec-WebSocket-Version", .value = "12" },
    };
    try std.testing.expectError(error.UnsupportedVersion, ws.validateUpgrade(.GET, &wrong_version));
}

test "text frame round-trip" {
    const allocator = std.testing.allocator;
    const frame = try clientFrame(allocator, .text, "hello", true, false, true);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try ws.serveEcho(allocator, transport.transport(), ws.max_message_bytes);

    var position: usize = 0;
    const echoed = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(echoed.payload);
    try std.testing.expectEqual(.text, echoed.opcode);
    try std.testing.expectEqualStrings("hello", echoed.payload);
}

test "ping is answered with pong" {
    const allocator = std.testing.allocator;
    const frame = try clientFrame(allocator, .ping, "hi", true, false, true);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try ws.serveEcho(allocator, transport.transport(), ws.max_message_bytes);

    var position: usize = 0;
    const pong = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(pong.payload);
    try std.testing.expectEqual(.pong, pong.opcode);
    try std.testing.expectEqualStrings("hi", pong.payload);
}

test "close is echoed with the same code" {
    const allocator = std.testing.allocator;
    const close_payload = [_]u8{ 0x03, 0xe8 }; // 1000
    const frame = try clientFrame(allocator, .close, &close_payload, true, false, true);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try ws.serveEcho(allocator, transport.transport(), ws.max_message_bytes);

    var position: usize = 0;
    const close = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(close.payload);
    try std.testing.expectEqual(.close, close.opcode);
    try std.testing.expectEqual(@as(u16, 1000), try closeCode(close.payload));
}

test "fragmented message is rejected with close 1003" {
    const allocator = std.testing.allocator;
    const frame = try clientFrame(allocator, .text, "part", false, false, true);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try std.testing.expectError(
        error.FragmentedMessageUnsupported,
        ws.serveEcho(allocator, transport.transport(), ws.max_message_bytes),
    );

    var position: usize = 0;
    const close = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(close.payload);
    try std.testing.expectEqual(.close, close.opcode);
    try std.testing.expectEqual(@as(u16, 1003), try closeCode(close.payload));
}

test "oversize message is rejected with close 1009" {
    const allocator = std.testing.allocator;
    const frame = try clientFrame(allocator, .text, "0123456789", true, false, true);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try std.testing.expectError(
        error.MessageTooLarge,
        ws.serveEcho(allocator, transport.transport(), 4),
    );

    var position: usize = 0;
    const close = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(close.payload);
    try std.testing.expectEqual(.close, close.opcode);
    try std.testing.expectEqual(@as(u16, 1009), try closeCode(close.payload));
}

test "unmasked client frame is rejected with close 1002" {
    const allocator = std.testing.allocator;
    const frame = try clientFrame(allocator, .text, "hello", true, false, false);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try std.testing.expectError(
        error.UnmaskedFrame,
        ws.serveEcho(allocator, transport.transport(), ws.max_message_bytes),
    );

    var position: usize = 0;
    const close = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(close.payload);
    try std.testing.expectEqual(@as(u16, 1002), try closeCode(close.payload));
}

test "reserved bits are rejected with close 1002" {
    const allocator = std.testing.allocator;
    const frame = try clientFrame(allocator, .text, "hello", true, true, true);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try std.testing.expectError(
        error.ProtocolError,
        ws.serveEcho(allocator, transport.transport(), ws.max_message_bytes),
    );

    var position: usize = 0;
    const close = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(close.payload);
    try std.testing.expectEqual(@as(u16, 1002), try closeCode(close.payload));
}

test "16-bit payload length round-trips" {
    const allocator = std.testing.allocator;
    const payload = try allocator.alloc(u8, 300);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, index| byte.* = @intCast(index % 251);

    const frame = try clientFrame(allocator, .text, payload, true, false, true);
    defer allocator.free(frame);

    var transport: MemTransport = .{ .input = frame, .allocator = allocator };
    defer transport.output.deinit(allocator);

    try ws.serveEcho(allocator, transport.transport(), ws.max_message_bytes);

    var position: usize = 0;
    const echoed = try parseServerFrame(allocator, transport.output.items, &position);
    defer allocator.free(echoed.payload);
    try std.testing.expectEqualSlices(u8, payload, echoed.payload);
}
