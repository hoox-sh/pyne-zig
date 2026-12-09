# API key store fixtures

`api_keys_python.sqlite` is a **test-only** SQLite database written by the
Python oracle (`pynescript/backend/middleware/key_store_sqlite.py` +
`auth.py`). The Zig test `tests/backend_key_store_test.zig` copies it to a
scratch path, opens it through `backend/db.zig`, and validates the raw keys
below. It proves a Python-created row is accepted by the Zig store with the
same tier and usage counters.

Neither raw key is a real secret. They are fixed strings committed on purpose.

## Raw test keys

| Purpose | Raw key | key_id | tier | calls_used | calls_limit |
| --- | --- | --- | --- | ---: | ---: |
| v2 + fingerprint | `pyn_v2_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8` | `a1b2c3d4e5f6` | `pro` | 7 | 50000 |
| legacy, no fingerprint | `pyn_TESTONLY_legacy_contract_fixture_0123456789` | `0f1e2d3c4b5a` | `hobby` | 3 | 5000 |

The v2 suffix is URL-safe base64 without padding of `bytes(range(32))`
(43 characters). The legacy row stores `key_fingerprint = ''`, so it exercises
the PBKDF2-only fallback.

## Oracle values

Computed by `APIKeyStore._hash_key` / `APIKeyStore._fingerprint_key`:

```text
v2 hash:      v2:41fc15d34d68ce30435ba619c75822bde908588de55512b8abe4ca8ed05d33c5
v2 fingerprint: 12e91b5dc030fc2037b373b7925c19c07606b51343a1f71c48ef5b619637d28c
legacy hash:  v2:d10374240418110f1d7030751027e8b700c7b4ab6d51ee399720225f8efd5599
legacy fingerprint: d3a8f379073c202e276ef73ee20d22e6480285701bda0a6f6047dda4ce1125d4
```

`hash = "v2:" + lowercase_hex(PBKDF2-HMAC-SHA256(raw, salt=b"pynescript-api-key-store", iterations=100_000, dkLen=32))`

`fingerprint = lowercase_hex(SHA-256(raw))`

## Regenerate

From the `pyne-zig` repository root:

```sh
python3 tests/fixtures/generate_api_keys_python.py
```

The generator imports the oracle's own `APIKeyStore._hash_key`,
`APIKeyStore._fingerprint_key`, `_TIER_LIMITS`, `_limit_for_backend`, and
`SQLiteKeyStore`. It reads the oracle from `$PYNESCRIPT_ROOT`, defaulting to the
sibling checkout `../../pynescript`. The fixture was generated against oracle
commit `960bc206` with Python 3.14.10 / SQLite 3.54.1; the Zig backend vendors
SQLite 3.55.0.

The generator uses the oracle schema verbatim:

```sql
CREATE TABLE IF NOT EXISTS api_keys (
    key_hash        TEXT PRIMARY KEY,
    key_fingerprint TEXT,
    key_id          TEXT NOT NULL UNIQUE,
    tier            TEXT NOT NULL,
    calls_used      INTEGER NOT NULL DEFAULT 0,
    calls_limit     INTEGER NOT NULL DEFAULT 0,
    created_at      REAL NOT NULL,
    last_used       REAL NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_api_keys_key_id ON api_keys(key_id);
CREATE INDEX IF NOT EXISTS idx_api_keys_fingerprint ON api_keys(key_fingerprint);
```

The database is in WAL mode, like `SQLiteKeyStore` on a file path. The
generator checkpoints and closes it, so only the main `.sqlite` file is
committed (no `-wal`/`-shm` sidecars).

## Verify

```sh
TMPDIR=/mnt/data/tmp/oo-p2b zig build test --summary all
```

The test named `Python fixture: v2 and legacy rows validate with tier and
counters` is the cross-language assertion.
