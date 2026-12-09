// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! SQLite-backed API key store, byte-compatible with the Python oracle
//! (`pynescript/backend/middleware/auth.py` + `key_store_sqlite.py`).
//!
//! A stored key is `v2:` + lowercase hex of
//! `PBKDF2-HMAC-SHA256(raw_key, salt="pynescript-api-key-store",
//! iterations=100_000, dkLen=32)`. The SHA-256 fingerprint is the invalid-key
//! fast path: a `pyn_v2_` key is looked up by fingerprint first and the PBKDF2
//! digest is then compared in constant time. Legacy `pyn_` keys without a
//! fingerprint fall back to a PBKDF2-only lookup, exactly like Python.
//!
//! Raw keys are `pyn_v2_` + 43 URL-safe base64 characters (32 random bytes,
//! no padding). Key ids are 12 lowercase hex characters (6 random bytes).
//! Tier limits mirror `_TIER_LIMITS`; unknown tiers are rejected with
//! `error.INVALID_TIER` (a deliberate tightening of Python's silent
//! `.get(tier, 0)` fallback).
//!
//! Every SQL statement is a bound-parameter prepared statement. SQLite
//! failures are returned as errors, never panics; the underlying code/message
//! stays in `Db.lastError()`.

const std = @import("std");
const db = @import("backend_db");

pub const hash_salt = "pynescript-api-key-store";
pub const hash_iterations: u32 = 100_000;

pub const key_prefix = "pyn_v2_";
pub const key_suffix_len = 43;
pub const raw_key_len = key_prefix.len + key_suffix_len;
pub const key_id_len = 12;
pub const key_hash_len = "v2:".len + 64;
pub const fingerprint_len = 64;

/// Every failure surface of the key store. Database failures use `db.Error`;
/// the diagnostic is in `Db.lastError()`.
pub const Error = db.Error || error{
    /// `createKey` was called with a tier outside `free/hobby/pro/team/enterprise`.
    INVALID_TIER,
    /// The OS entropy source failed while minting a key.
    EntropyUnavailable,
    /// The realtime clock failed while stamping `created_at`/`last_used`.
    ClockUnavailable,
    /// A row did not have the shape the schema promises (for example a NULL
    /// `key_id`). This is a corrupt-store error, not an authentication result.
    InvalidRecord,
};

pub const Tier = enum { free, hobby, pro, team, enterprise };

/// Python `_TIER_LIMITS` mapped to the backend representation: `0` means
/// unlimited (free and enterprise). `team` exists in the oracle even though
/// the phase-2b brief only names the other four.
pub fn callsLimitForTier(tier: []const u8) Error!i64 {
    const parsed = std.meta.stringToEnum(Tier, tier) orelse return error.INVALID_TIER;
    return switch (parsed) {
        .free, .enterprise => 0,
        .hobby => 5_000,
        .pro => 50_000,
        .team => 200_000,
    };
}

/// A minted key. The raw secret is returned exactly once; only its hash and
/// fingerprint are persisted.
pub const CreatedKey = struct {
    raw_key: [raw_key_len]u8,
    key_id: [key_id_len]u8,
};

/// A row from `api_keys`. All string fields are allocator-owned; call
/// `deinit` exactly once when finished.
pub const KeyRecord = struct {
    allocator: std.mem.Allocator,
    key_id: []u8,
    key_hash: []u8,
    key_fingerprint: []u8,
    tier: []u8,
    calls_used: i64,
    calls_limit: i64,
    created_at: f64,
    last_used: f64,

    pub fn deinit(self: *KeyRecord) void {
        self.allocator.free(self.key_id);
        self.allocator.free(self.key_hash);
        self.allocator.free(self.key_fingerprint);
        self.allocator.free(self.tier);
    }
};

pub const KeyStore = struct {
    allocator: std.mem.Allocator,
    database: *db.Db,

    /// Ensure the Python-exact schema exists. The connection is borrowed and
    /// must outlive the store; `deinit` does not close it.
    pub fn init(allocator: std.mem.Allocator, database: *db.Db) Error!KeyStore {
        try db.initKeyStoreSchema(database);
        return .{ .allocator = allocator, .database = database };
    }

    pub fn deinit(self: *KeyStore) void {
        _ = self;
    }

    /// Mint a key for `tier`. Validates the tier before consuming entropy or
    /// touching SQLite, so `error.INVALID_TIER` is deterministic.
    pub fn createKey(self: *KeyStore, tier: []const u8) Error!CreatedKey {
        const calls_limit = try callsLimitForTier(tier);

        var created: CreatedKey = undefined;
        var entropy: [32]u8 = undefined;
        try fillSecureRandom(&entropy);
        @memcpy(created.raw_key[0..key_prefix.len], key_prefix);
        const suffix = std.base64.url_safe_no_pad.Encoder.encode(
            created.raw_key[key_prefix.len..],
            &entropy,
        );
        std.debug.assert(suffix.len == key_suffix_len);

        var id_bytes: [6]u8 = undefined;
        try fillSecureRandom(&id_bytes);
        const id_hex = std.fmt.bytesToHex(id_bytes, .lower);
        @memcpy(created.key_id[0..], id_hex[0..]);

        const key_hash = hashKey(&created.raw_key);
        const fingerprint = fingerprintKey(&created.raw_key);
        const created_at = try nowSeconds();

        var stmt = try self.database.prepare(
            "INSERT INTO api_keys" ++
                " (key_hash, key_fingerprint, key_id, tier, calls_used, calls_limit, created_at, last_used)" ++
                " VALUES (?, ?, ?, ?, 0, ?, ?, 0)",
        );
        defer stmt.finalize();
        try stmt.bindText(1, &key_hash);
        try stmt.bindText(2, &fingerprint);
        try stmt.bindText(3, &created.key_id);
        try stmt.bindText(4, tier);
        try stmt.bindInt(5, calls_limit);
        try stmt.bindDouble(6, created_at);
        if (try stmt.step()) return error.InvalidRecord;

        return created;
    }

    /// Look up a raw key. Returns `null` for an unknown/invalid key. On success
    /// `last_used` is set to the current time (the Python `track_usage`
    /// behavior); `recordUsage` performs the optional call increment.
    pub fn validate(self: *KeyStore, raw_key: []const u8) Error!?KeyRecord {
        if (raw_key.len == 0) return null;
        if (!std.mem.startsWith(u8, raw_key, "pyn_")) return null;

        const fingerprint = fingerprintKey(raw_key);
        const is_v2 = std.mem.startsWith(u8, raw_key, "pyn_v2_");

        // Fast path: a fingerprint hit still verifies the PBKDF2 verifier.
        if (try self.getByFingerprint(&fingerprint)) |record_value| {
            var record = record_value;
            errdefer record.deinit();
            if (!hashMatches(raw_key, record.key_hash)) {
                record.deinit();
                return null;
            }
            const now = try nowSeconds();
            try self.touch(record.key_id, now);
            record.last_used = now;
            return record;
        }

        // A v2 key that missed the fingerprint index is invalid by definition.
        if (is_v2) return null;

        // Legacy `pyn_` key without a fingerprint: PBKDF2-only lookup.
        const key_hash = hashKey(raw_key);
        if (try self.getByHash(&key_hash)) |record_value| {
            var record = record_value;
            errdefer record.deinit();
            const now = try nowSeconds();
            try self.touch(record.key_id, now);
            record.last_used = now;
            return record;
        }
        return null;
    }

    /// Public metadata lookup by `key_id`. Does not touch `last_used`.
    pub fn getById(self: *KeyStore, key_id: []const u8) Error!?KeyRecord {
        var stmt = try self.database.prepare(select_columns ++ "WHERE key_id = ?");
        defer stmt.finalize();
        try stmt.bindText(1, key_id);
        if (!try stmt.step()) return null;
        return try readRecord(&stmt, self.allocator);
    }

    /// Atomic `calls_used = calls_used + delta` plus an explicit `last_used`.
    /// Mirrors `SQLiteKeyStore.increment_calls`.
    pub fn incrementCalls(
        self: *KeyStore,
        key_id: []const u8,
        delta: i64,
        last_used: f64,
    ) Error!void {
        var stmt = try self.database.prepare(
            "UPDATE api_keys SET calls_used = calls_used + ?, last_used = ? WHERE key_id = ?",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, delta);
        try stmt.bindDouble(2, last_used);
        try stmt.bindText(3, key_id);
        if (try stmt.step()) return error.InvalidRecord;
    }

    /// `incrementCalls` with `last_used = now`. This is the optional usage
    /// write a successful request performs after `validate`.
    pub fn recordUsage(self: *KeyStore, key_id: []const u8, delta: i64) Error!void {
        try self.incrementCalls(key_id, delta, try nowSeconds());
    }

    fn getByFingerprint(self: *KeyStore, fingerprint: []const u8) Error!?KeyRecord {
        if (fingerprint.len == 0) return null;
        var stmt = try self.database.prepare(select_columns ++ "WHERE key_fingerprint = ?");
        defer stmt.finalize();
        try stmt.bindText(1, fingerprint);
        if (!try stmt.step()) return null;
        return try readRecord(&stmt, self.allocator);
    }

    fn getByHash(self: *KeyStore, key_hash: []const u8) Error!?KeyRecord {
        var stmt = try self.database.prepare(select_columns ++ "WHERE key_hash = ?");
        defer stmt.finalize();
        try stmt.bindText(1, key_hash);
        if (!try stmt.step()) return null;
        return try readRecord(&stmt, self.allocator);
    }

    fn touch(self: *KeyStore, key_id: []const u8, last_used: f64) Error!void {
        var stmt = try self.database.prepare("UPDATE api_keys SET last_used = ? WHERE key_id = ?");
        defer stmt.finalize();
        try stmt.bindDouble(1, last_used);
        try stmt.bindText(2, key_id);
        if (try stmt.step()) return error.InvalidRecord;
    }
};

const select_columns =
    "SELECT key_id, key_hash, key_fingerprint, tier, calls_used, calls_limit, created_at, last_used" ++
    " FROM api_keys ";

/// PBKDF2-HMAC-SHA256 verifier, exactly the Python `_hash_key` output:
/// `"v2:" + lowercase hex(dk[0..32])`.
pub fn hashKey(raw_key: []const u8) [key_hash_len]u8 {
    var derived: [32]u8 = undefined;
    std.crypto.pwhash.pbkdf2(
        &derived,
        raw_key,
        hash_salt,
        hash_iterations,
        std.crypto.auth.hmac.sha2.HmacSha256,
    ) catch unreachable; // constant, valid PBKDF2 parameters

    var out: [key_hash_len]u8 = undefined;
    @memcpy(out[0..3], "v2:");
    const hex = std.fmt.bytesToHex(derived, .lower);
    @memcpy(out[3..], hex[0..]);
    return out;
}

/// SHA-256 fingerprint of the raw key, lowercase hex. Python `_fingerprint_key`.
pub fn fingerprintKey(raw_key: []const u8) [fingerprint_len]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_key, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Constant-time comparison of the recomputed PBKDF2 verifier with the stored
/// one. A malformed stored value is simply a mismatch.
fn hashMatches(raw_key: []const u8, stored: []const u8) bool {
    if (stored.len != key_hash_len) return false;
    const expected = hashKey(raw_key);
    var stored_copy: [key_hash_len]u8 = undefined;
    @memcpy(stored_copy[0..], stored);
    return std.crypto.timing_safe.eql([key_hash_len]u8, expected, stored_copy);
}

fn readRecord(stmt: *db.Stmt, allocator: std.mem.Allocator) Error!KeyRecord {
    const key_id_src = (try stmt.columnText(0)) orelse return error.InvalidRecord;
    const key_id = try allocator.dupe(u8, key_id_src);
    errdefer allocator.free(key_id);

    const key_hash_src = (try stmt.columnText(1)) orelse return error.InvalidRecord;
    const key_hash = try allocator.dupe(u8, key_hash_src);
    errdefer allocator.free(key_hash);

    // Python `_row_to_record` maps a NULL fingerprint to "".
    const fingerprint_src = (try stmt.columnText(2)) orelse "";
    const key_fingerprint = try allocator.dupe(u8, fingerprint_src);
    errdefer allocator.free(key_fingerprint);

    const tier_src = (try stmt.columnText(3)) orelse return error.InvalidRecord;
    const tier = try allocator.dupe(u8, tier_src);
    errdefer allocator.free(tier);

    return .{
        .allocator = allocator,
        .key_id = key_id,
        .key_hash = key_hash,
        .key_fingerprint = key_fingerprint,
        .tier = tier,
        .calls_used = try stmt.columnInt(4),
        .calls_limit = try stmt.columnInt(5),
        .created_at = try stmt.columnDouble(6),
        .last_used = try stmt.columnDouble(7),
    };
}

/// 32 bytes from the OS CSPRNG (`getrandom(2)` through libc). The backend
/// links libc for the vendored SQLite amalgamation, so this needs no `std.Io`
/// plumbing in the `init(allocator, *Db)` contract.
fn fillSecureRandom(buffer: []u8) Error!void {
    var offset: usize = 0;
    while (offset < buffer.len) {
        const rc = std.c.getrandom(buffer.ptr + offset, buffer.len - offset, 0);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const written: usize = @intCast(rc);
                if (written == 0) return error.EntropyUnavailable;
                offset += written;
            },
            .INTR => continue,
            else => return error.EntropyUnavailable,
        }
    }
}

/// `time.time()` equivalent: realtime seconds with sub-second precision.
fn nowSeconds() Error!f64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) {
        return error.ClockUnavailable;
    }
    return @as(f64, @floatFromInt(ts.sec)) +
        @as(f64, @floatFromInt(ts.nsec)) / std.time.ns_per_s;
}
