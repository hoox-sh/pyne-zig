// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `pyne-backend` phase 1 entry point.
//!
//! Binds `PYNE_BACKEND_ADDR` (default `127.0.0.1:8080`), serves HTTP/1.1 with
//! no TLS, and stops accepting on SIGINT after the in-flight request finishes.
//! Tests never start this server; they call `app.handleRequest` and `ws` over
//! an in-memory transport.

const std = @import("std");
const app = @import("app");

const default_addr = "127.0.0.1:8080";
const max_head_bytes = 16 * 1024;

var shutdown_requested = std.atomic.Value(bool).init(false);

fn onSigint(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .monotonic);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const addr_text = init.environ_map.get("PYNE_BACKEND_ADDR") orelse default_addr;
    const address = std.Io.net.IpAddress.parseLiteral(addr_text) catch {
        std.debug.print("pyne-backend: invalid PYNE_BACKEND_ADDR {s}\n", .{addr_text});
        return error.InvalidAddress;
    };

    var config: app.Config = .{ .io = io };
    var origins: std.ArrayList([]const u8) = .empty;
    defer origins.deinit(gpa);
    if (init.environ_map.get("ALLOWED_ORIGINS")) |raw| {
        var it = std.mem.splitScalar(u8, raw, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len != 0) try origins.append(gpa, trimmed);
        }
    }
    config.allowed_origins = origins.items;

    installSigint();

    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.debug.print("pyne-backend listening on {s}\n", .{addr_text});

    var poll_fds = [_]std.posix.pollfd{
        .{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 },
    };

    while (!shutdown_requested.load(.monotonic)) {
        const ready = std.posix.poll(&poll_fds, 200) catch |err| {
            std.debug.print("pyne-backend: poll failed: {s}\n", .{@errorName(err)});
            continue;
        };
        if (ready == 0) continue;
        if (poll_fds[0].revents & std.posix.POLL.IN == 0) continue;

        const connection = listener.accept(io) catch |err| {
            std.debug.print("pyne-backend: accept failed: {s}\n", .{@errorName(err)});
            continue;
        };
        handleConnection(io, gpa, connection, config) catch |err| {
            std.debug.print("pyne-backend: connection failed: {s}\n", .{@errorName(err)});
        };
    }

    std.debug.print("pyne-backend: SIGINT received, shutting down\n", .{});
}

fn installSigint() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSigint },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
}

fn handleConnection(
    io: std.Io,
    gpa: std.mem.Allocator,
    connection: std.Io.net.Stream,
    config: app.Config,
) !void {
    defer connection.close(io);

    var input_buffer: [max_head_bytes]u8 = undefined;
    var output_buffer: [max_head_bytes]u8 = undefined;
    var stream_reader = connection.reader(io, &input_buffer);
    var stream_writer = connection.writer(io, &output_buffer);

    var server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
    while (true) {
        var request = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing, error.HttpRequestTruncated, error.ReadFailed => return,
            else => return err,
        };
        const keep_alive = try respond(gpa, &request, config);
        try stream_writer.interface.flush();
        if (!keep_alive) return;
    }
}

fn respond(
    gpa: std.mem.Allocator,
    request: *std.http.Server.Request,
    config: app.Config,
) !bool {
    const request_keep_alive = request.head.keep_alive;
    const method = request.head.method;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    // `readerExpectContinue` invalidates the strings in `head`, so snapshot
    // everything the pure handler needs first.
    const target = try allocator.dupe(u8, request.head.target);
    var headers: std.ArrayList(std.http.Header) = .empty;
    var header_it = request.iterateHeaders();
    while (header_it.next()) |header| {
        try headers.append(allocator, .{
            .name = try allocator.dupe(u8, header.name),
            .value = try allocator.dupe(u8, header.value),
        });
    }

    var body: []const u8 = &.{};
    if ((request.head.content_length orelse 0) > 0 or request.head.transfer_encoding != .none) {
        var body_buffer: [4 * 1024]u8 = undefined;
        const body_reader = try request.readerExpectContinue(&body_buffer);
        body = body_reader.allocRemaining(allocator, .limited(config.max_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => {
                const envelope =
                    "{\"status\":\"error\",\"code\":\"BODY_TOO_LARGE\"," ++
                    "\"message\":\"request body exceeds the 5 MB limit\"}";
                try request.respond(envelope, .{
                    .status = .payload_too_large,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                    },
                });
                return false;
            },
            else => return err,
        };
    }

    const pure_request: app.Request = .{
        .method = method,
        .target = target,
        .headers = headers.items,
        .body = body,
    };

    const response = app.handleRequestWithConfig(allocator, pure_request, config) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => {
            const envelope =
                "{\"status\":\"error\",\"code\":\"INTERNAL\"," ++
                "\"message\":\"internal server error\"}";
            try request.respond(envelope, .{
                .status = .internal_server_error,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                },
            });
            return false;
        },
    };

    const keep_alive = request_keep_alive and response.status != .payload_too_large;
    try request.respond(response.body, .{
        .status = response.status,
        .keep_alive = keep_alive,
        .extra_headers = response.headers,
    });
    return keep_alive;
}
