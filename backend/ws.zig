// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! RFC 6455 WebSocket handshake and text-frame loop for the pyne backend.
//!
//! The transport is a tiny vtable (`read` + `writeAll`) so the loop can be
//! exercised over an in-memory pipe in tests. There is no socket code here and
//! no live WS route in phase 1.
//!
//! Deliberate scope:
//!   * no permessage-deflate (RSV1..3 must be zero);
//!   * client frames must be masked, server frames are unmasked;
//!   * fragmented messages are rejected with close 1003 (phase 1 has no
//!     streaming consumer yet);
//!   * oversized messages are rejected with close 1009;
//!   * ping is answered with pong; close is echoed and ends the loop.
//!
//! `std.http.Server.respondWebSocket` exists in Zig 0.17.1 and computes the
//! same accept key, but its `WebSocket.readSmallMessage` is buffer-bound,
//! skips pongs, and cannot be constructed over an arbitrary transport. This
//! module implements the RFC directly so the frame loop is testable without a
//! socket.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_message_bytes: usize = 1024 * 1024;

pub const websocket_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
};

pub const Transport = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (ctx: *anyopaque, buf: []u8) anyerror!usize,
        writeAll: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,
    };

    pub fn read(self: Transport, buf: []u8) anyerror!usize {
        return self.vtable.read(self.ctx, buf);
    }

    pub fn writeAll(self: Transport, bytes: []const u8) anyerror!void {
        return self.vtable.writeAll(self.ctx, bytes);
    }
};

pub const Error = error{
    EndOfStream,
    ReadFailed,
    WriteFailed,
    ProtocolError,
    UnmaskedFrame,
    FragmentedMessageUnsupported,
    ControlFrameTooLarge,
    MessageTooLarge,
    InvalidCloseFrame,
    OutOfMemory,
};

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    payload: []u8,
};

/// RFC 6455 §1.3 accept value: base64(SHA-1(key || GUID)).
pub fn computeAccept(key: []const u8) [28]u8 {
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(key);
    sha1.update(websocket_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha1.final(&digest);
    var accept: [28]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&accept, &digest);
    std.debug.assert(encoded.len == accept.len);
    return accept;
}

pub const HandshakeError = error{
    NotUpgrade,
    MissingKey,
    UnsupportedVersion,
    BadMethod,
};

/// Validate an HTTP upgrade request and return the `Sec-WebSocket-Key`.
pub fn validateUpgrade(
    method: std.http.Method,
    headers: []const std.http.Header,
) HandshakeError![]const u8 {
    if (method != .GET) return error.BadMethod;
    const upgrade = findHeader(headers, "upgrade") orelse return error.NotUpgrade;
    if (!std.ascii.eqlIgnoreCase(upgrade, "websocket")) return error.NotUpgrade;
    const key = findHeader(headers, "sec-websocket-key") orelse return error.MissingKey;
    if (key.len == 0) return error.MissingKey;
    const version = findHeader(headers, "sec-websocket-version") orelse
        return error.UnsupportedVersion;
    if (!std.mem.eql(u8, version, "13")) return error.UnsupportedVersion;
    return key;
}

pub fn writeHandshakeResponse(
    transport: Transport,
    accept: []const u8,
    extra_headers: []const std.http.Header,
) Error!void {
    var buffer: [192]u8 = undefined;
    const head = std.fmt.bufPrint(
        &buffer,
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "upgrade: websocket\r\n" ++
            "connection: Upgrade\r\n" ++
            "sec-websocket-accept: {s}\r\n",
        .{accept},
    ) catch return error.WriteFailed;
    transport.writeAll(head) catch return error.WriteFailed;
    for (extra_headers) |header| {
        std.debug.assert(std.mem.indexOfAny(u8, header.name, "\r\n") == null);
        std.debug.assert(std.mem.indexOfAny(u8, header.value, "\r\n") == null);
        transport.writeAll(header.name) catch return error.WriteFailed;
        transport.writeAll(": ") catch return error.WriteFailed;
        transport.writeAll(header.value) catch return error.WriteFailed;
        transport.writeAll("\r\n") catch return error.WriteFailed;
    }
    transport.writeAll("\r\n") catch return error.WriteFailed;
}

pub fn readFrame(
    allocator: Allocator,
    transport: Transport,
    max_payload: usize,
) Error!Frame {
    var header: [2]u8 = undefined;
    try readExact(transport, &header);

    const fin = header[0] & 0x80 != 0;
    const rsv = header[0] & 0x70;
    if (rsv != 0) return error.ProtocolError;

    const opcode: Opcode = switch (header[0] & 0x0f) {
        0 => .continuation,
        1 => .text,
        2 => .binary,
        8 => .close,
        9 => .ping,
        10 => .pong,
        else => return error.ProtocolError,
    };

    const masked = header[1] & 0x80 != 0;
    if (!masked) return error.UnmaskedFrame;

    const len7 = header[1] & 0x7f;
    var payload_len: u64 = len7;
    if (len7 == 126) {
        var extended: [2]u8 = undefined;
        try readExact(transport, &extended);
        payload_len = std.mem.readInt(u16, &extended, .big);
    } else if (len7 == 127) {
        var extended: [8]u8 = undefined;
        try readExact(transport, &extended);
        if (extended[0] & 0x80 != 0) return error.ProtocolError;
        payload_len = std.mem.readInt(u64, &extended, .big);
    }

    const is_control = switch (opcode) {
        .close, .ping, .pong => true,
        else => false,
    };
    if (is_control) {
        if (!fin) return error.ProtocolError;
        if (payload_len > 125) return error.ControlFrameTooLarge;
    }

    if (payload_len > max_payload) return error.MessageTooLarge;
    if (!fin) return error.FragmentedMessageUnsupported;
    if (opcode == .continuation) return error.FragmentedMessageUnsupported;

    var mask: [4]u8 = undefined;
    try readExact(transport, &mask);

    const len: usize = std.math.cast(usize, payload_len) orelse return error.MessageTooLarge;
    const payload = try allocator.alloc(u8, len);
    errdefer allocator.free(payload);
    try readExact(transport, payload);
    for (payload, 0..) |*byte, index| {
        byte.* ^= mask[index % 4];
    }

    if (opcode == .close) {
        if (payload.len == 1) return error.InvalidCloseFrame;
        if (payload.len >= 2) {
            const code = std.mem.readInt(u16, payload[0..2], .big);
            if (!isValidCloseCode(code)) return error.InvalidCloseFrame;
        }
    }

    return .{ .fin = fin, .opcode = opcode, .payload = payload };
}

pub fn writeFrame(transport: Transport, opcode: Opcode, payload: []const u8) Error!void {
    var header: [10]u8 = undefined;
    header[0] = 0x80 | @as(u8, @backingInt(opcode));

    var header_len: usize = 2;
    if (payload.len <= 125) {
        header[1] = @intCast(payload.len);
    } else if (payload.len <= 0xffff) {
        header[1] = 126;
        var extended: [2]u8 = undefined;
        std.mem.writeInt(u16, &extended, @intCast(payload.len), .big);
        @memcpy(header[2..4], &extended);
        header_len = 4;
    } else {
        header[1] = 127;
        var extended: [8]u8 = undefined;
        std.mem.writeInt(u64, &extended, @intCast(payload.len), .big);
        @memcpy(header[2..10], &extended);
        header_len = 10;
    }

    transport.writeAll(header[0..header_len]) catch return error.WriteFailed;
    if (payload.len != 0) {
        transport.writeAll(payload) catch return error.WriteFailed;
    }
}

/// Echo text/binary frames, answer ping with pong, and echo close.
/// Any protocol rejection is reported with a close frame before returning.
pub fn serveEcho(
    allocator: Allocator,
    transport: Transport,
    max_payload: usize,
) Error!void {
    while (true) {
        const frame = readFrame(allocator, transport, max_payload) catch |err| {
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
            .text, .binary => try writeFrame(transport, frame.opcode, frame.payload),
            .ping => try writeFrame(transport, .pong, frame.payload),
            .pong => {},
            .close => {
                try writeFrame(transport, .close, frame.payload);
                return;
            },
            .continuation => unreachable,
        }
    }
}

fn sendClose(transport: Transport, code: u16, reason: []const u8) void {
    var payload: [125]u8 = undefined;
    const reason_len = @min(reason.len, payload.len - 2);
    std.mem.writeInt(u16, payload[0..2], code, .big);
    @memcpy(payload[2 .. 2 + reason_len], reason[0..reason_len]);
    writeFrame(transport, .close, payload[0 .. 2 + reason_len]) catch {};
}

fn readExact(transport: Transport, buffer: []u8) Error!void {
    var offset: usize = 0;
    while (offset < buffer.len) {
        const count = transport.read(buffer[offset..]) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => return error.ReadFailed,
        };
        if (count == 0) return error.EndOfStream;
        offset += count;
    }
}

fn findHeader(headers: []const std.http.Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn isValidCloseCode(code: u16) bool {
    if (code < 1000 or code > 4999) return false;
    return switch (code) {
        1004, 1005, 1006, 1015 => false,
        1016...2999 => false,
        else => true,
    };
}
