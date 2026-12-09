#!/usr/bin/env python3
"""Regenerate `api_keys_python.sqlite` with the Python oracle's own functions.

This fixture proves that a row written by `pynescript/backend/middleware`
(PBKDF2 verifier + SHA-256 fingerprint, exact schema) validates in the Zig
key store. It is a TEST fixture: neither raw key is a real secret.

Run from the pyne-zig repository root:

    python3 tests/fixtures/generate_api_keys_python.py

The oracle is located at `$PYNESCRIPT_ROOT`, defaulting to the sibling
`pynescript` checkout (`../../pynescript` from this file).
"""

from __future__ import annotations

import os
import pathlib
import sqlite3
import sys

FIXTURE = pathlib.Path(__file__).resolve().parent / "api_keys_python.sqlite"
REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
ORACLE_ROOT = pathlib.Path(
    os.environ.get("PYNESCRIPT_ROOT", REPO_ROOT.parent / "pynescript")
).resolve()

# Fixed, documented TEST keys. The v2 suffix is URL-safe base64 (no padding)
# of bytes(range(32)); the legacy key is deliberately not a real secret.
RAW_V2 = "pyn_v2_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
RAW_LEGACY = "pyn_TESTONLY_legacy_contract_fixture_0123456789"

KEY_ID_V2 = "a1b2c3d4e5f6"
KEY_ID_LEGACY = "0f1e2d3c4b5a"

CREATED_AT = 1_700_000_000.0
V2_LAST_USED = 1_700_000_100.0
LEGACY_LAST_USED = 1_700_000_200.0


def main() -> None:
    sys.path.insert(0, str(ORACLE_ROOT))
    from backend.middleware.auth import APIKeyStore, _TIER_LIMITS, _limit_for_backend
    from backend.middleware.key_store_sqlite import SQLiteKeyStore

    for suffix in ("", "-wal", "-shm"):
        pathlib.Path(str(FIXTURE) + suffix).unlink(missing_ok=True)

    store = SQLiteKeyStore(str(FIXTURE))
    try:
        store.create(
            key_id=KEY_ID_V2,
            key_hash=APIKeyStore._hash_key(RAW_V2),
            key_fingerprint=APIKeyStore._fingerprint_key(RAW_V2),
            tier="pro",
            calls_limit=_limit_for_backend(_TIER_LIMITS["pro"]),
        )
        store.create(
            key_id=KEY_ID_LEGACY,
            key_hash=APIKeyStore._hash_key(RAW_LEGACY),
            key_fingerprint="",  # legacy: no fingerprint, PBKDF2-only lookup
            tier="hobby",
            calls_limit=_limit_for_backend(_TIER_LIMITS["hobby"]),
        )
        # Deterministic counters/timestamps for the fixture assertions.
        with store._lock:
            store._conn.execute(
                "UPDATE api_keys SET calls_used = ?, created_at = ?, last_used = ?"
                " WHERE key_id = ?",
                (7, CREATED_AT, V2_LAST_USED, KEY_ID_V2),
            )
            store._conn.execute(
                "UPDATE api_keys SET calls_used = ?, created_at = ?, last_used = ?"
                " WHERE key_id = ?",
                (3, CREATED_AT, LEGACY_LAST_USED, KEY_ID_LEGACY),
            )
    finally:
        store.close()

    # Checkpoint and verify the single committed file contains both rows.
    conn = sqlite3.connect(str(FIXTURE))
    try:
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        rows = conn.execute(
            "SELECT key_id, key_fingerprint, tier, calls_used, calls_limit,"
            " created_at, last_used FROM api_keys ORDER BY key_id"
        ).fetchall()
    finally:
        conn.close()

    print(f"oracle root: {ORACLE_ROOT}")
    print(f"fixture: {FIXTURE} ({FIXTURE.stat().st_size} bytes)")
    print(f"raw_v2:     {RAW_V2}")
    print(f"hash_v2:    {APIKeyStore._hash_key(RAW_V2)}")
    print(f"fp_v2:      {APIKeyStore._fingerprint_key(RAW_V2)}")
    print(f"raw_legacy: {RAW_LEGACY}")
    print(f"hash_legacy:{APIKeyStore._hash_key(RAW_LEGACY)}")
    print(f"fp_legacy:  {APIKeyStore._fingerprint_key(RAW_LEGACY)}")
    for row in rows:
        print(f"row: {row}")


if __name__ == "__main__":
    main()
