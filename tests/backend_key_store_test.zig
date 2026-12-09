// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Backend phase 2b: SQLite-backed API key store tests.
//!
//! Covers the PBKDF2-HMAC-SHA256 primitive against RFC 7914 and the exact
//! pynescript salt/iteration vector, key minting/lookup/usage, tier rejection,
//! the legacy `pyn_` PBKDF2 fallback, a Python-created SQLite fixture, and the
//! no-panic DB error path.

const std = @import("std");
const backend_db = @import("backend_db");
const key_store = @import("backend_key_store");

const Db = backend_db.Db;
const KeyStore = key_store.KeyStore;

// Fixed TEST keys. The v2 suffix is URL-safe base64 (no padding) of
// bytes(range(32)); neither key is a real secret.
const fixture_raw_v2 = "pyn_v2_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
const fixture_raw_legacy = "pyn_TESTONLY_legacy_contract_fixture_0123456789";

const fixture_src = "tests/fixtures/api_keys_python.sqlite";
const fixture_scratch_dir = ".zig-cache/oo-p2b";
const fixture_copy = fixture_scratch_dir ++ "/api_keys_python.sqlite";

fn removeFixtureCopy() void {
    const io = std.testing.io;
    std.Io.Dir.cwd().deleteFile(io, fixture_copy) catch {};
    std.Io.Dir.cwd().deleteFile(io, fixture_copy ++ "-wal") catch {};
    std.Io.Dir.cwd().deleteFile(io, fixture_copy ++ "-shm") catch {};
}

fn openMemoryStore(database: *Db) !KeyStore {
    return KeyStore.init(std.testing.allocator, database);
}

test "PBKDF2-HMAC-SHA256: RFC 7914 section 11 vectors" {
    // PBKDF2-HMAC-SHA256 (P="passwd", S="salt", c=1, dkLen=64)
    var out_c1: [64]u8 = undefined;
    try std.crypto.pwhash.pbkdf2(
        &out_c1,
        "passwd",
        "salt",
        1,
        std.crypto.auth.hmac.sha2.HmacSha256,
    );
    const hex_c1 = std.fmt.bytesToHex(out_c1, .lower);
    try std.testing.expectEqualStrings(
        "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc" ++
            "49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783",
        &hex_c1,
    );

    // PBKDF2-HMAC-SHA256 (P="Password", S="NaCl", c=80000, dkLen=64)
    var out_c80000: [64]u8 = undefined;
    try std.crypto.pwhash.pbkdf2(
        &out_c80000,
        "Password",
        "NaCl",
        80_000,
        std.crypto.auth.hmac.sha2.HmacSha256,
    );
    const hex_c80000 = std.fmt.bytesToHex(out_c80000, .lower);
    try std.testing.expectEqualStrings(
        "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56" ++
            "a1d425a1225833549adb841b51c9b3176a272bdebba1d078478f62b397f33c8d",
        &hex_c80000,
    );
}

test "hashKey/fingerprintKey: exact pynescript salt and iteration vector" {
    // Generated once with the Python oracle (and reproducible with hashlib):
    //
    //   python3 - <<'PY'
    //   import hashlib
    //   for raw in (
    //       b"pyn_v2_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
    //       b"pyn_TESTONLY_legacy_contract_fixture_0123456789",
    //   ):
    //       print("v2:" + hashlib.pbkdf2_hmac(
    //           "sha256", raw, b"pynescript-api-key-store", 100_000).hex())
    //       print(hashlib.sha256(raw).hexdigest())
    //   PY
    const expected_hash_v2 = "v2:41fc15d34d68ce30435ba619c75822bde908588de55512b8abe4ca8ed05d33c5";
    const expected_fp_v2 = "12e91b5dc030fc2037b373b7925c19c07606b51343a1f71c48ef5b619637d28c";
    const expected_hash_legacy = "v2:d10374240418110f1d7030751027e8b700c7b4ab6d51ee399720225f8efd5599";
    const expected_fp_legacy = "d3a8f379073c202e276ef73ee20d22e6480285701bda0a6f6047dda4ce1125d4";

    const got_hash_v2 = key_store.hashKey(fixture_raw_v2);
    try std.testing.expectEqualStrings(expected_hash_v2, &got_hash_v2);
    const got_fp_v2 = key_store.fingerprintKey(fixture_raw_v2);
    try std.testing.expectEqualStrings(expected_fp_v2, &got_fp_v2);

    const got_hash_legacy = key_store.hashKey(fixture_raw_legacy);
    try std.testing.expectEqualStrings(expected_hash_legacy, &got_hash_legacy);
    const got_fp_legacy = key_store.fingerprintKey(fixture_raw_legacy);
    try std.testing.expectEqualStrings(expected_fp_legacy, &got_fp_legacy);
}

test "tier limits and unknown tier -> INVALID_TIER" {
    try std.testing.expectEqual(@as(i64, 0), try key_store.callsLimitForTier("free"));
    try std.testing.expectEqual(@as(i64, 5_000), try key_store.callsLimitForTier("hobby"));
    try std.testing.expectEqual(@as(i64, 50_000), try key_store.callsLimitForTier("pro"));
    try std.testing.expectEqual(@as(i64, 200_000), try key_store.callsLimitForTier("team"));
    try std.testing.expectEqual(@as(i64, 0), try key_store.callsLimitForTier("enterprise"));
    try std.testing.expectError(error.INVALID_TIER, key_store.callsLimitForTier("platinum"));

    var database = try Db.open(":memory:");
    defer database.close();
    var store = try openMemoryStore(&database);
    defer store.deinit();

    try std.testing.expectError(error.INVALID_TIER, store.createKey("platinum"));

    // Rejection happens before minting: no row was written.
    var stmt = try database.prepare("SELECT COUNT(*) FROM api_keys;");
    defer stmt.finalize();
    try std.testing.expect(try stmt.step());
    try std.testing.expectEqual(@as(i64, 0), try stmt.columnInt(0));
}

test "createKey -> validate -> usage counters -> increment" {
    var database = try Db.open(":memory:");
    defer database.close();
    var store = try openMemoryStore(&database);
    defer store.deinit();

    const created = try store.createKey("hobby");
    try std.testing.expectEqual(key_store.raw_key_len, created.raw_key.len);
    try std.testing.expectEqualStrings(
        key_store.key_prefix,
        created.raw_key[0..key_store.key_prefix.len],
    );
    for (created.raw_key[key_store.key_prefix.len..]) |ch| {
        try std.testing.expect(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_');
    }
    for (created.key_id) |ch| {
        try std.testing.expect(std.ascii.isHex(ch));
        try std.testing.expect(!std.ascii.isUpper(ch));
    }

    var record = (try store.validate(&created.raw_key)).?;
    defer record.deinit();
    try std.testing.expectEqualStrings(created.key_id[0..], record.key_id);
    try std.testing.expectEqualStrings("hobby", record.tier);
    try std.testing.expectEqual(@as(i64, 0), record.calls_used);
    try std.testing.expectEqual(@as(i64, 5_000), record.calls_limit);
    try std.testing.expect(record.last_used > 0);

    try store.recordUsage(record.key_id, 1);
    var after_usage = (try store.getById(record.key_id)).?;
    defer after_usage.deinit();
    try std.testing.expectEqual(@as(i64, 1), after_usage.calls_used);
    try std.testing.expect(after_usage.last_used >= record.last_used);

    try store.incrementCalls(record.key_id, 4, 1_700_000_000.0);
    var after_increment = (try store.getById(record.key_id)).?;
    defer after_increment.deinit();
    try std.testing.expectEqual(@as(i64, 5), after_increment.calls_used);
    try std.testing.expectApproxEqAbs(
        @as(f64, 1_700_000_000.0),
        after_increment.last_used,
        1e-9,
    );

    // Randomness: two mints differ in both the secret and the public id.
    const created2 = try store.createKey("free");
    try std.testing.expect(!std.mem.eql(u8, &created.raw_key, &created2.raw_key));
    try std.testing.expect(!std.mem.eql(u8, &created.key_id, &created2.key_id));
}

test "invalid keys return null" {
    var database = try Db.open(":memory:");
    defer database.close();
    var store = try openMemoryStore(&database);
    defer store.deinit();

    try std.testing.expect((try store.validate("")) == null);
    try std.testing.expect((try store.validate("not-a-pyn-key")) == null);
    try std.testing.expect((try store.validate("pyn_")) == null);
    try std.testing.expect((try store.getById("missing")) == null);

    // A well-formed v2 key that was never minted: fingerprint miss, fast null.
    var wrong_v2: [key_store.raw_key_len]u8 = undefined;
    @memcpy(wrong_v2[0..key_store.key_prefix.len], key_store.key_prefix);
    @memset(wrong_v2[key_store.key_prefix.len..], 'A');
    try std.testing.expect((try store.validate(&wrong_v2)) == null);

    // One-character tamper of a real key: fingerprint miss, fast null.
    const created = try store.createKey("free");
    var valid = (try store.validate(&created.raw_key)).?;
    valid.deinit();
    var tampered = created.raw_key;
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == 'A') 'B' else 'A';
    try std.testing.expect((try store.validate(&tampered)) == null);
}

test "legacy pyn_ row without fingerprint validates via PBKDF2 fallback" {
    var database = try Db.open(":memory:");
    defer database.close();
    var store = try openMemoryStore(&database);
    defer store.deinit();

    const raw = "pyn_TESTONLY_legacy_in_memory_key";
    const hash = key_store.hashKey(raw);
    var insert = try database.prepare(
        "INSERT INTO api_keys" ++
            " (key_hash, key_fingerprint, key_id, tier, calls_used, calls_limit, created_at, last_used)" ++
            " VALUES (?, '', '0f1e2d3c4b5a', 'hobby', 4, 5000, 1700000000.0, 0)",
    );
    defer insert.finalize();
    try insert.bindText(1, &hash);
    try std.testing.expect(!try insert.step());

    var record = (try store.validate(raw)).?;
    defer record.deinit();
    try std.testing.expectEqualStrings("0f1e2d3c4b5a", record.key_id);
    try std.testing.expectEqualStrings("hobby", record.tier);
    try std.testing.expectEqual(@as(i64, 4), record.calls_used);
    try std.testing.expectEqual(@as(i64, 5_000), record.calls_limit);
    try std.testing.expectEqualStrings("", record.key_fingerprint);
}

test "v2 key without a fingerprint row is rejected, not PBKDF2-fallback" {
    var database = try Db.open(":memory:");
    defer database.close();
    var store = try openMemoryStore(&database);
    defer store.deinit();

    // Python `get_key`: fingerprint miss + `pyn_v2_` -> None, even when a
    // PBKDF2-only row with the same hash exists.
    const hash = key_store.hashKey(fixture_raw_v2);
    var insert = try database.prepare(
        "INSERT INTO api_keys" ++
            " (key_hash, key_fingerprint, key_id, tier, calls_used, calls_limit, created_at, last_used)" ++
            " VALUES (?, '', 'v2nofp000001', 'pro', 0, 50000, 1700000000.0, 0)",
    );
    defer insert.finalize();
    try insert.bindText(1, &hash);
    try std.testing.expect(!try insert.step());

    try std.testing.expect((try store.validate(fixture_raw_v2)) == null);
}

test "Python fixture: v2 and legacy rows validate with tier and counters" {
    const io = std.testing.io;
    try std.Io.Dir.cwd().createDirPath(io, fixture_scratch_dir);
    removeFixtureCopy();
    defer removeFixtureCopy();
    try std.Io.Dir.cwd().copyFile(
        fixture_src,
        std.Io.Dir.cwd(),
        fixture_copy,
        io,
        .{},
    );

    var database = try Db.open(fixture_copy);
    defer database.close();
    var store = try openMemoryStore(&database);
    defer store.deinit();

    // Row created by Python with the oracle's PBKDF2 and fingerprint.
    var v2 = (try store.validate(fixture_raw_v2)).?;
    defer v2.deinit();
    try std.testing.expectEqualStrings("a1b2c3d4e5f6", v2.key_id);
    try std.testing.expectEqualStrings("pro", v2.tier);
    try std.testing.expectEqual(@as(i64, 7), v2.calls_used);
    try std.testing.expectEqual(@as(i64, 50_000), v2.calls_limit);
    try std.testing.expectApproxEqAbs(@as(f64, 1_700_000_000.0), v2.created_at, 1e-9);
    try std.testing.expect(v2.last_used > 1_700_000_100.0);

    try store.recordUsage(v2.key_id, 2);
    var v2_after = (try store.getById("a1b2c3d4e5f6")).?;
    defer v2_after.deinit();
    try std.testing.expectEqual(@as(i64, 9), v2_after.calls_used);

    // Legacy row: empty fingerprint, PBKDF2-only lookup.
    var legacy = (try store.validate(fixture_raw_legacy)).?;
    defer legacy.deinit();
    try std.testing.expectEqualStrings("0f1e2d3c4b5a", legacy.key_id);
    try std.testing.expectEqualStrings("hobby", legacy.tier);
    try std.testing.expectEqual(@as(i64, 3), legacy.calls_used);
    try std.testing.expectEqual(@as(i64, 5_000), legacy.calls_limit);
    try std.testing.expectEqualStrings("", legacy.key_fingerprint);
}

test "DB error path returns an error, no panic" {
    // Closed connection: every operation fails with DatabaseClosed.
    var database = try Db.open(":memory:");
    var store = try openMemoryStore(&database);
    database.close();
    try std.testing.expectError(error.DatabaseClosed, store.validate(fixture_raw_v2));
    try std.testing.expectError(error.DatabaseClosed, store.getById("a1b2c3d4e5f6"));
    try std.testing.expectError(error.DatabaseClosed, store.incrementCalls("id", 1, 0));
    try std.testing.expectError(error.DatabaseClosed, store.recordUsage("id", 1));
    try std.testing.expectError(error.DatabaseClosed, store.createKey("hobby"));
    store.deinit();

    // Missing table: the same path returns PrepareFailed and records the
    // SQLite diagnostic instead of panicking.
    var database2 = try Db.open(":memory:");
    defer database2.close();
    var store2 = try openMemoryStore(&database2);
    defer store2.deinit();
    try database2.exec("DROP TABLE api_keys;");
    try std.testing.expectError(error.PrepareFailed, store2.validate(fixture_raw_v2));
    try std.testing.expect(database2.lastError().code != 0);
    try std.testing.expect(database2.lastError().message().len != 0);
}
