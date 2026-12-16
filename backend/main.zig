// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `pyne-backend` entry point (phase 1 HTTP/WS skeleton, phase 2c auth store,
//! phase 2d auth rate limiter).
//!
//! Binds `PYNE_BACKEND_ADDR` (default `127.0.0.1:8080`), serves HTTP/1.1 with
//! no TLS, and stops accepting on SIGINT after the in-flight request finishes.
//! The SQLite key store opens from `API_KEY_STORE_SQLITE` (default
//! `/data/api_keys.db`); auth reads `ADMIN_TOKEN` and `ALLOW_API_KEY_QUERY`.
//! Phase 2d installs the per-IP limiter from `AUTH_RATE_LIMIT` (default 30,
//! `0` disables) and `AUTH_RATE_WINDOW_SEC` (default 60). The client IP is
//! resolved per request with `X-Real-IP`, then the rightmost
//! `X-Forwarded-For` hop, then the socket peer. Tests never start this server;
//! they call `app.handleRequest` and `ws` over an in-memory transport.
//! Phase 3e upgrades `GET /ws/run` in place via
//! `std.http.Server.Request.respondWebSocket` and runs the phase-3e
//! `backend/ws_run.zig` frame loop over the same connection.

const std = @import("std");
const builtin = @import("builtin");
const app = @import("app");
const db = @import("backend_db");
const key_store = @import("backend_key_store");
const rate_limit = @import("backend_rate_limit");
const ws = @import("backend_ws");
const ws_run = @import("backend_ws_run");

const default_addr = "127.0.0.1:8080";
const default_key_store_path = "/data/api_keys.db";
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

    // Phase 2c: the SQLite key store. `API_KEY_STORE_SQLITE` defaults to
    // `/data/api_keys.db`, matching the Python `_default_sqlite_path`.
    const store_path = init.environ_map.get("API_KEY_STORE_SQLITE") orelse default_key_store_path;
    try ensureParentDirectory(io, store_path);

    var database = db.Db.open(store_path) catch |err| {
        std.debug.print("pyne-backend: cannot open key store {s}: {s}\n", .{
            store_path,
            @errorName(err),
        });
        return err;
    };
    defer database.close();

    var store = key_store.KeyStore.init(gpa, &database) catch |err| {
        std.debug.print("pyne-backend: cannot initialize key store schema: {s}\n", .{
            @errorName(err),
        });
        return err;
    };
    defer store.deinit();

    config.key_store = &store;
    config.auth = .{
        .admin_token = init.environ_map.get("ADMIN_TOKEN"),
        .allow_api_key_query = envTruthy(init.environ_map.get("ALLOW_API_KEY_QUERY")),
    };

    // Phase 2d: always install the limiter. `AUTH_RATE_LIMIT=0` still installs
    // it; `allow` returns true immediately, matching the Python `max_req <= 0`
    // disabled path. Non-positive/invalid windows fall back to 60.
    const auth_max_requests = rate_limit.envMaxRequests(
        init.environ_map.get("AUTH_RATE_LIMIT"),
    );
    const auth_window_seconds = rate_limit.envWindowSeconds(
        init.environ_map.get("AUTH_RATE_WINDOW_SEC"),
    );
    var auth_limiter = rate_limit.RateLimiter.init(
        gpa,
        auth_max_requests,
        @floatFromInt(auth_window_seconds),
    );
    defer auth_limiter.deinit();
    config.auth_rate_limiter = &auth_limiter;

    // Phase 3a-2: `/run` env-shaped knobs (both default to the oracle's
    // env-unset behavior).
    config.run = .{
        .allow_inline_keys = envTruthy(init.environ_map.get("DATAFEED_ALLOW_INLINE_KEYS")),
        .allow_private_webhook = envTruthy(init.environ_map.get("ALERT_WEBHOOK_ALLOW_PRIVATE")),
        // Oracle `PYNE_RUN_TIMEOUT` (default 30 s) / `PYNE_RUN_TIMEOUT_MAX`
        // (default 120 s): the cooperative fuel budget every run gets when
        // the request sends no `timeout_seconds`, and its cap.
        .default_timeout_seconds = envFloat(
            init.environ_map.get("PYNE_RUN_TIMEOUT"),
            30.0,
        ),
        .max_timeout_seconds = envFloat(
            init.environ_map.get("PYNE_RUN_TIMEOUT_MAX"),
            120.0,
        ),
    };

    installSigint();

    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.debug.print("pyne-backend listening on {s}\n", .{addr_text});

    if (builtin.os.tag == .windows) {
        // `std.posix.poll` is not available on this Zig release's Windows
        // target and there is no SIGINT handler (see `installSigint`), so the
        // Windows loop blocks in `accept` until a peer connects; Ctrl-C uses
        // the default console handler and terminates the process.
        while (true) {
            const connection = listener.accept(io) catch |err| {
                std.debug.print("pyne-backend: accept failed: {s}\n", .{@errorName(err)});
                continue;
            };
            handleConnection(io, gpa, connection, config) catch |err| {
                std.debug.print("pyne-backend: connection failed: {s}\n", .{@errorName(err)});
            };
        }
    }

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

/// Create the key-store parent directory when the path is a filesystem path.
/// `:memory:` and bare filenames have no parent.
fn ensureParentDirectory(io: std.Io, path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return;
    if (parent.len == 0) return;
    try std.Io.Dir.cwd().createDirPath(io, parent);
}

/// Python `_env_truthy`: "0", "false", "no", "off", and empty are false;
/// everything else (case-insensitive, whitespace-trimmed) is true.
fn envTruthy(raw: ?[]const u8) bool {
    const value = std.mem.trim(u8, raw orelse "0", " \t\n\r\x0b\x0c");
    if (value.len == 0) return false;
    return !std.ascii.eqlIgnoreCase(value, "0") and
        !std.ascii.eqlIgnoreCase(value, "false") and
        !std.ascii.eqlIgnoreCase(value, "no") and
        !std.ascii.eqlIgnoreCase(value, "off");
}

/// Seconds-typed env override with the oracle's default (e.g.
/// `PYNE_RUN_TIMEOUT=60`). Unparseable values fall back to the default, like
/// Python's `float(...)` behind a try/except in `_default_run_timeout`.
fn envFloat(raw: ?[]const u8, default: f64) f64 {
    const value = raw orelse return default;
    return std.fmt.parseFloat(f64, std.mem.trim(u8, value, " \t\n\r\x0b\x0c")) catch default;
}

fn installSigint() void {
    // Windows has no `sigaction` in this Zig release's std; the default
    // console Ctrl-C handler terminates the process, which is acceptable for
    // a server whose key store is WAL-journalled SQLite.
    if (builtin.os.tag == .windows) return;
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

    // The peer address is fixed for the life of the connection; resolve it
    // once and reuse it across keep-alive requests.
    var peer_buffer: [64]u8 = undefined;
    const peer_ip = peerIpText(connection, &peer_buffer);

    var server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
    while (true) {
        var request = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing, error.HttpRequestTruncated, error.ReadFailed => return,
            else => return err,
        };
        const keep_alive = try respond(gpa, &request, config, peer_ip);
        try stream_writer.interface.flush();
        if (!keep_alive) return;
    }
}

fn respond(
    gpa: std.mem.Allocator,
    request: *std.http.Server.Request,
    config: app.Config,
    peer_ip: []const u8,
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

    // Phase 3e live wiring: `WS /ws/run` upgrades in place over the same
    // connection (`std.http.Server.Request.respondWebSocket` computes the
    // RFC 6455 accept and hands back the raw reader/writer, which the
    // `ws.Transport` vtable adapts). A non-upgrade `GET /ws/run` falls
    // through to the pure handler (the oracle's flask-sock wrapper crashes
    // into a Flask HTML 500 there; the 404 is a documented divergence).
    if (method == .GET and std.mem.eql(u8, requestPath(target), "/ws/run")) {
        if (ws.validateUpgrade(method, headers.items) catch null) |upgrade_key| {
            var websocket = request.respondWebSocket(.{ .key = upgrade_key }) catch
                return false;
            try websocket.output.flush();
            var transport = HttpWsTransport{
                .input = websocket.input,
                .output = websocket.output,
            };
            try ws_run.serveRun(
                allocator,
                transport.transport(),
                ws.max_message_bytes,
                config.run,
            );
            return false;
        }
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

    var effective_config = config;
    effective_config.client_ip = rate_limit.clientIp(headers.items, peer_ip);

    const pure_request: app.Request = .{
        .method = method,
        .target = target,
        .headers = headers.items,
        .body = body,
    };

    const response = app.handleRequestWithConfig(allocator, pure_request, effective_config) catch |err| switch (err) {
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

/// Adapts the upgraded connection's `std.Io.Reader`/`std.Io.Writer` (the
/// `respondWebSocket` result) to the phase-1 `ws.Transport` vtable, so the
/// pure `serveRun` loop drives the live socket. Writes flush per call —
/// each WS frame must reach the peer before the next frame is read.
const HttpWsTransport = struct {
    input: *std.Io.Reader,
    output: *std.Io.Writer,

    fn read(ctx: *anyopaque, buffer: []u8) anyerror!usize {
        const self: *HttpWsTransport = @ptrCast(@alignCast(ctx));
        return self.input.readSliceShort(buffer);
    }

    fn writeAll(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *HttpWsTransport = @ptrCast(@alignCast(ctx));
        try self.output.writeAll(bytes);
        try self.output.flush();
    }

    fn transport(self: *HttpWsTransport) ws.Transport {
        return .{
            .ctx = self,
            .vtable = &.{
                .read = read,
                .writeAll = writeAll,
            },
        };
    }
};

/// Request target without the query string (the same split `app.zig` uses).
fn requestPath(target: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    return target[0..end];
}

/// Socket peer as an IP literal (no port), or `"unknown"` when the address
/// family is unsupported or `getpeername` fails. Python uses
/// `request.remote_addr`, which is the same peer address.
fn peerIpText(connection: std.Io.net.Stream, buffer: []u8) []const u8 {
    // `std.posix.getpeername` is compile-blocked on the Windows target of
    // this Zig release ("use std.Io instead") and `std.Io.net` carries no
    // peer address, so the per-IP auth limiter buckets every Windows peer
    // as "unknown" until a ws2_32 shim lands.
    if (builtin.os.tag == .windows) return "unknown";

    var storage: std.posix.sockaddr.storage = undefined;
    var length: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    std.posix.getpeername(connection.socket.handle, @ptrCast(&storage), &length) catch
        return "unknown";

    const family = @as(*const std.posix.sockaddr, @ptrCast(&storage)).family;
    const address: std.Io.net.IpAddress = switch (family) {
        std.posix.AF.INET => blk: {
            const in: *const std.posix.sockaddr.in = @ptrCast(@alignCast(&storage));
            const bytes: *const [4]u8 = @ptrCast(&in.addr);
            break :blk .{ .ip4 = .{
                .bytes = bytes.*,
                .port = std.mem.bigToNative(u16, in.port),
            } };
        },
        std.posix.AF.INET6 => blk: {
            const in6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(&storage));
            break :blk .{ .ip6 = .{
                .bytes = in6.addr,
                .port = std.mem.bigToNative(u16, in6.port),
                .flow = in6.flowinfo,
                .interface = .{ .index = in6.scope_id },
            } };
        },
        else => return "unknown",
    };

    return formatPeerIp(address, buffer);
}

fn formatPeerIp(address: std.Io.net.IpAddress, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    switch (address) {
        .ip4 => |ip4| writer.print("{d}.{d}.{d}.{d}", .{
            ip4.bytes[0],
            ip4.bytes[1],
            ip4.bytes[2],
            ip4.bytes[3],
        }) catch return "unknown",
        .ip6 => |ip6| {
            const unresolved: std.Io.net.Ip6Address.Unresolved = .{
                .bytes = ip6.bytes,
                .interface_name = null,
            };
            writer.print("{f}", .{unresolved}) catch return "unknown";
        },
    }
    return writer.buffered();
}
