# Vendored SQLite amalgamation

SQLite is compiled into the `pyne-backend` binary and the backend DB tests.
There is no system `libsqlite3` dependency and no third-party Zig package.
The engine library (`pyne`) never links libc or SQLite; only the backend
targets do (see `build.zig`).

## Version

| Field           | Value                                                                 |
| --------------- | --------------------------------------------------------------------- |
| Version         | 3.55.0 (2026-12-07)                                                    |
| Source ID       | `2026-12-07 14:18:39 c63252be05c68d554991a6c822b67595ea358916c16f2c27d1c611000e56a985` |
| Product         | `sqlite-amalgamation-3550000.zip`                                     |
| Source URL      | <https://sqlite.org/2026/sqlite-amalgamation-3550000.zip>             |
| Download page   | <https://sqlite.org/download.html>                                    |
| Extracted       | 2026-12-09                                                            |
| License         | Public domain (SQLite is dedicated to the public domain)              |

Only `sqlite3.c`, `sqlite3.h`, and `sqlite3ext.h` are extracted from the zip.
`shell.c` and the zip itself are not committed.

## Checksums

Published SHA3-256 from the sqlite.org download page (verified before
extraction; the file was discarded if it had differed):

```text
d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214  sqlite-amalgamation-3550000.zip
```

Computed SHA-256 of the downloaded zip:

```text
c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782  sqlite-amalgamation-3550000.zip
```

Computed SHA-256 of the extracted files:

```text
d16663a4682aed21b2e595c68d94758b94c1efba655636093cf18f12b4c1df5a  sqlite3.c
40f64c4288bb9ec835d5f8926bfcbb610e715af625d4041a4d82beaaa3945ed6  sqlite3.h
48963abfefb41ac329ef9d706acb5eadba952a99a748285c9ded6b5e0942721b  sqlite3ext.h
```

## Compile flags

These are the exact flags passed by `build.zig`:

```text
-DSQLITE_THREADSAFE=1
-DSQLITE_OMIT_LOAD_EXTENSION
-DSQLITE_DQS=0
-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1
```

`SQLITE_THREADSAFE=1` keeps SQLite in serialized mode for the backend's
worker threads. `SQLITE_OMIT_LOAD_EXTENSION` removes `load_extension()`.
`SQLITE_DQS=0` disables double-quoted string literals. The WAL synchronous
default is set to `NORMAL`; `backend/db.zig` also applies
`PRAGMA journal_mode=WAL` and `PRAGMA synchronous=NORMAL` explicitly for
file-backed databases. `journal_mode` is stored in the database file;
`synchronous` is per-connection, so a fresh connection that does not run the
pragma (for example Python's `sqlite3.connect`) reports its own default
(`FULL`, code 2).

## Updating

1. Pick the current stable amalgamation on <https://sqlite.org/download.html>.
2. Verify the published SHA3-256 before extracting anything.
3. Replace the three files above, update this README (version, source ID,
   URL, hashes, date), and run `./scripts/verify.sh`.
