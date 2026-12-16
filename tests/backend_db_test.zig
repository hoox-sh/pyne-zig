// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 2a DB-layer tests.
//!
//! Covers the in-memory schema round-trip, blob binding, WAL on a file-backed
//! database with close/reopen persistence, `PRAGMA table_info` parity with the
//! Python `SQLiteKeyStore` schema, index parity, and the no-panic error path.

const std = @import("std");
const backend_db = @import("backend_db");

const Db = backend_db.Db;
const initKeyStoreSchema = backend_db.initKeyStoreSchema;

/// The file-backed test path, inside a unique `std.testing.tmpDir` under
/// `.zig-cache/tmp/` (created relative to the test binary's cwd, so it is
/// writable wherever `zig build test` runs — local, Linux/macOS/Windows
/// runners). The phase-2a original hardcoded a dev-box path
/// (`/mnt/data/tmp/oo-p2a`), which is not creatable on CI runners and
/// failed the suite there; `tmp.cleanup()` removes the whole tree.
fn fileTestDbPath(buf: []u8, sub_path: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        ".zig-cache" ++ std.fs.path.sep_str ++ "tmp" ++ std.fs.path.sep_str ++ "{s}" ++ std.fs.path.sep_str ++ "phase2a_wal_roundtrip.db",
        .{sub_path},
    ) catch unreachable; // 128-byte buf vs a fixed ~55-byte path
}

fn insertFullRow(db: *Db, key_id: []const u8, calls_used: i64) !void {
    var stmt = try db.prepare(
        "INSERT INTO api_keys" ++
            " (key_hash, key_fingerprint, key_id, tier, calls_used, calls_limit, created_at, last_used)" ++
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    );
    defer stmt.finalize();
    try stmt.bindText(1, "v2:pbkdf2-hash");
    try stmt.bindText(2, "sha256-fingerprint");
    try stmt.bindText(3, key_id);
    try stmt.bindText(4, "pro");
    try stmt.bindInt(5, calls_used);
    try stmt.bindInt(6, 1000);
    try stmt.bindDouble(7, 1700000000.5);
    try stmt.bindInt(8, 0);
    try std.testing.expect(!try stmt.step());
}

test "in-memory: schema init, full-row insert, select, calls_used update" {
    var db = try Db.open(":memory:");
    defer db.close();
    try initKeyStoreSchema(&db);

    try insertFullRow(&db, "kid-memory", 0);

    {
        var stmt = try db.prepare(
            "SELECT key_hash, key_fingerprint, key_id, tier, calls_used, calls_limit, created_at, last_used" ++
                " FROM api_keys WHERE key_id = ?",
        );
        defer stmt.finalize();
        try stmt.bindText(1, "kid-memory");
        try std.testing.expect(try stmt.step());

        try std.testing.expectEqualStrings("v2:pbkdf2-hash", (try stmt.columnText(0)).?);
        try std.testing.expectEqualStrings("sha256-fingerprint", (try stmt.columnText(1)).?);
        try std.testing.expectEqualStrings("kid-memory", (try stmt.columnText(2)).?);
        try std.testing.expectEqualStrings("pro", (try stmt.columnText(3)).?);
        try std.testing.expectEqual(@as(i64, 0), try stmt.columnInt(4));
        try std.testing.expectEqual(@as(i64, 1000), try stmt.columnInt(5));
        try std.testing.expectApproxEqAbs(@as(f64, 1700000000.5), try stmt.columnDouble(6), 1e-9);
        try std.testing.expectEqual(@as(i64, 0), try stmt.columnInt(7));
        try std.testing.expect(!try stmt.step());
    }

    {
        var stmt = try db.prepare(
            "UPDATE api_keys SET calls_used = calls_used + 1, last_used = ? WHERE key_id = ?",
        );
        defer stmt.finalize();
        try stmt.bindDouble(1, 1700000001.25);
        try stmt.bindText(2, "kid-memory");
        try std.testing.expect(!try stmt.step());
    }

    {
        var stmt = try db.prepare("SELECT calls_used, last_used FROM api_keys WHERE key_id = ?");
        defer stmt.finalize();
        try stmt.bindText(1, "kid-memory");
        try std.testing.expect(try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), try stmt.columnInt(0));
        try std.testing.expectApproxEqAbs(@as(f64, 1700000001.25), try stmt.columnDouble(1), 1e-9);
    }
}

test "in-memory: bindBlob round-trips bytes" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE blobs (id INTEGER PRIMARY KEY, payload BLOB);");

    const payload = [_]u8{ 0x00, 0x01, 0x7f, 0xfe, 0xff };
    {
        var stmt = try db.prepare("INSERT INTO blobs (payload) VALUES (?);");
        defer stmt.finalize();
        try stmt.bindBlob(1, &payload);
        try std.testing.expect(!try stmt.step());
    }

    {
        var stmt = try db.prepare("SELECT payload FROM blobs;");
        defer stmt.finalize();
        try std.testing.expect(try stmt.step());
        const got = (try stmt.columnBlob(0)).?;
        try std.testing.expectEqualSlices(u8, &payload, got);
    }
}

test "file DB: WAL active and round-trip survives close/reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const test_db_path = fileTestDbPath(&path_buf, &tmp.sub_path);

    {
        var db = try Db.open(test_db_path);
        defer db.close();
        try initKeyStoreSchema(&db);

        {
            var stmt = try db.prepare("PRAGMA journal_mode;");
            defer stmt.finalize();
            try std.testing.expect(try stmt.step());
            try std.testing.expectEqualStrings("wal", (try stmt.columnText(0)).?);
        }
        {
            var stmt = try db.prepare("PRAGMA synchronous;");
            defer stmt.finalize();
            try std.testing.expect(try stmt.step());
            try std.testing.expectEqual(@as(i64, 1), try stmt.columnInt(0)); // NORMAL
        }

        try insertFullRow(&db, "kid-file", 0);
    }

    {
        var db = try Db.open(test_db_path);
        defer db.close();

        // WAL is a property of the database file, not just the first open.
        {
            var stmt = try db.prepare("PRAGMA journal_mode;");
            defer stmt.finalize();
            try std.testing.expect(try stmt.step());
            try std.testing.expectEqualStrings("wal", (try stmt.columnText(0)).?);
        }

        // `synchronous` is per-connection; reopening through Db must set
        // NORMAL again (a fresh Python sqlite3 connection would report FULL).
        {
            var stmt = try db.prepare("PRAGMA synchronous;");
            defer stmt.finalize();
            try std.testing.expect(try stmt.step());
            try std.testing.expectEqual(@as(i64, 1), try stmt.columnInt(0));
        }

        {
            var stmt = try db.prepare("SELECT key_id, tier, calls_used FROM api_keys;");
            defer stmt.finalize();
            try std.testing.expect(try stmt.step());
            try std.testing.expectEqualStrings("kid-file", (try stmt.columnText(0)).?);
            try std.testing.expectEqualStrings("pro", (try stmt.columnText(1)).?);
            try std.testing.expectEqual(@as(i64, 0), try stmt.columnInt(2));
        }

        {
            var stmt = try db.prepare("UPDATE api_keys SET calls_used = 3 WHERE key_id = ?");
            defer stmt.finalize();
            try stmt.bindText(1, "kid-file");
            try std.testing.expect(!try stmt.step());
        }
    }

    {
        var db = try Db.open(test_db_path);
        defer db.close();
        var stmt = try db.prepare("SELECT calls_used FROM api_keys WHERE key_id = ?");
        defer stmt.finalize();
        try stmt.bindText(1, "kid-file");
        try std.testing.expect(try stmt.step());
        try std.testing.expectEqual(@as(i64, 3), try stmt.columnInt(0));
    }
}

const ExpectedColumn = struct {
    name: []const u8,
    typ: []const u8,
    notnull: i64,
    dflt: ?[]const u8,
    pk: i64,
};

/// Exactly what Python's `PRAGMA table_info(api_keys)` reports for the
/// `SQLiteKeyStore` schema (verified against CPython 3.14 / SQLite 3.55.0).
const expected_columns = [_]ExpectedColumn{
    .{ .name = "key_hash", .typ = "TEXT", .notnull = 0, .dflt = null, .pk = 1 },
    .{ .name = "key_fingerprint", .typ = "TEXT", .notnull = 0, .dflt = null, .pk = 0 },
    .{ .name = "key_id", .typ = "TEXT", .notnull = 1, .dflt = null, .pk = 0 },
    .{ .name = "tier", .typ = "TEXT", .notnull = 1, .dflt = null, .pk = 0 },
    .{ .name = "calls_used", .typ = "INTEGER", .notnull = 1, .dflt = "0", .pk = 0 },
    .{ .name = "calls_limit", .typ = "INTEGER", .notnull = 1, .dflt = "0", .pk = 0 },
    .{ .name = "created_at", .typ = "REAL", .notnull = 1, .dflt = null, .pk = 0 },
    .{ .name = "last_used", .typ = "REAL", .notnull = 1, .dflt = "0", .pk = 0 },
};

test "schema: PRAGMA table_info matches the Python definition" {
    var db = try Db.open(":memory:");
    defer db.close();
    try initKeyStoreSchema(&db);

    var stmt = try db.prepare("PRAGMA table_info(api_keys);");
    defer stmt.finalize();

    var row: usize = 0;
    while (try stmt.step()) : (row += 1) {
        try std.testing.expect(row < expected_columns.len);
        const expected = expected_columns[row];

        try std.testing.expectEqual(@as(i64, @intCast(row)), try stmt.columnInt(0));
        try std.testing.expectEqualStrings(expected.name, (try stmt.columnText(1)).?);
        try std.testing.expectEqualStrings(expected.typ, (try stmt.columnText(2)).?);
        try std.testing.expectEqual(expected.notnull, try stmt.columnInt(3));

        const dflt = try stmt.columnText(4);
        if (expected.dflt) |value| {
            try std.testing.expectEqualStrings(value, dflt.?);
        } else {
            try std.testing.expect(dflt == null);
        }

        try std.testing.expectEqual(expected.pk, try stmt.columnInt(5));
    }
    try std.testing.expectEqual(expected_columns.len, row);
}

test "schema: Python index set is present" {
    var db = try Db.open(":memory:");
    defer db.close();
    try initKeyStoreSchema(&db);

    const expected_indexes = [_][]const u8{
        "idx_api_keys_fingerprint",
        "idx_api_keys_key_id",
        "sqlite_autoindex_api_keys_1",
        "sqlite_autoindex_api_keys_2",
    };

    var stmt = try db.prepare(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'api_keys' ORDER BY name;",
    );
    defer stmt.finalize();

    var row: usize = 0;
    while (try stmt.step()) : (row += 1) {
        try std.testing.expect(row < expected_indexes.len);
        try std.testing.expectEqualStrings(expected_indexes[row], (try stmt.columnText(0)).?);
    }
    try std.testing.expectEqual(expected_indexes.len, row);
}

test "error path: bad SQL returns an error, records code/message, no panic" {
    var db = try Db.open(":memory:");
    defer db.close();

    try std.testing.expectError(error.ExecFailed, db.exec("THIS IS NOT SQL;"));
    try std.testing.expect(db.lastError().code != 0);
    try std.testing.expect(db.lastError().message().len != 0);

    try std.testing.expectError(error.PrepareFailed, db.prepare("SELECT * FROM no_such_table;"));
    try std.testing.expect(db.lastError().code != 0);
    try std.testing.expect(db.lastError().message().len != 0);

    // The connection remains usable after a failed statement.
    var stmt = try db.prepare("SELECT 1;");
    defer stmt.finalize();
    try std.testing.expect(try stmt.step());
    try std.testing.expectEqual(@as(i64, 1), try stmt.columnInt(0));
}

test "db: SQLITE_TRANSIENT is the exact all-ones sentinel" {
    // SQLite compares the destructor pointer against `((void (*)(void*))-1)`
    // by value, so the bit pattern — not the Zig representation — is the
    // contract. ARM targets reject @ptrFromInt to misaligned function
    // pointers, which is why the slot is filled by copying the bits.
    const transient = backend_db.transientDestructor();
    try std.testing.expect(transient != null);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), @intFromPtr(transient.?));
}
