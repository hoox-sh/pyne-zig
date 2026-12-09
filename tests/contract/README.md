# Backend contract harness (phase 0b)

Freeze the Python Pro API wire contract **before** any Zig endpoint exists. The
Python service in `../pynescript/backend` is the oracle; this directory holds
the route table, the frozen request/response schemas, and the corpus that every
later phase replays against the Zig service.

Phase 0b extends the phase-0a slice to every Zig-owned HTTP route: 23 routes,
51 cases, the admin fail-closed pair, a real `pyn_v2_` key minted through the
oracle, one legacy `pyn_` key, the live-session lifecycle, and the engine-owned
data-series lifecycle. WebSocket transcripts and the Python-sidecar routes stay
out of scope.

## No-network rule

- Capture and replay use Flask's in-process `app.test_client()`. They never
  start a server and never open a socket.
- Cases use fixed bars, a fixed strategy script, and local SQLite stores. No
  external feed, no CCXT, no Redis, no OAuth upstream, no alert webhook.
- Every temp/cache path is under `/mnt/data/tmp` (`OO_CONTRACT_TMP`, default
  `/mnt/data/tmp/oo-p0b`). The harness pins `PYNE_DATA_DIR`, the SQLite key
  store, `PYNE_SESSION_DB`, `TMPDIR`, and the compile cache under that root so
  the oracle never touches `/data` or the user's home.
- `PYNE_RUNNER=0`, `PYNE_RUNNER_SCHEDULER=0`, `PYNE_AXB1_ENABLED=0`,
  `FREE_TIER_LIMITS=0`, and `PYNE_FEED_SOURCE=internal` keep the run
  deterministic and offline.
- `ADMIN_TOKEN` is set explicitly per environment group and each group runs in
  its own subprocess, so admin success and admin fail-closed are both read
  fresh by the oracle:
  - `admin` group: `ADMIN_TOKEN=contract-admin-token`, mints the key.
  - `base` group: `ADMIN_TOKEN` unset, proves `403 FORBIDDEN`.
- The key store is SQLite (`STORE_BACKEND=sqlite`) under the temp root. The
  admin subprocess writes it; the base subprocess reads the same file.
- If a proposed case needs a live key, a feed, a clock, or a network call, it
  does not belong in phase 0b.

## Layout

| Path | What it is |
|---|---|
| `routes.json` | 49 main-app rules (46 HTTP + 3 WS) plus the standalone datafeed root. One object per rule: method, path, endpoint/handler, auth class, request/response schema refs, owner (`zig` or `python-sidecar`), phase. |
| `schemas/` | One JSON Schema (draft 2020-12) per named schema, self-contained. `manifest.json` lists all 62: 19 request, 37 response, 3 common, 3 WebSocket. |
| `cases/` | 51 captured cases: request + normalized response + route/group/order. `index.json` is the ordered case list. |
| `../../scripts/contract_capture.py` | Runs the oracle in per-environment subprocess groups, drives `test_client()`, validates each response against its schema, normalizes, and writes `cases/`. |
| `../../scripts/contract_check.py` | Cross-checks `routes.json` against the live `url_map`, validates the schema manifest, replays every case in the same groups, checks 23/23 route coverage, and semantically diffs. `--twice` proves determinism. |

## Regenerate

From the `pyne-zig` repo root:

```sh
TMPDIR=/mnt/data/tmp/oo-p0b python3 scripts/contract_capture.py
TMPDIR=/mnt/data/tmp/oo-p0b python3 scripts/contract_check.py --oracle --twice
```

The oracle root defaults to the sibling `../pynescript` checkout. Override it
with `--oracle-root /path/to/pynescript` or `PYNESCRIPT_ROOT`. Override the
temp root with `--tmp-root` or `OO_CONTRACT_TMP`; it must stay under
`/mnt/data/tmp`.

The capture script refuses to run if the oracle cannot be imported. It does
not install packages and does not use the network. `jsonschema` must be
available in the Python environment that runs the harness.

## Normalization rules (`rules-v2`)

Both capture and replay apply the same rules. Expected and actual are compared
after normalization; the raw response is validated against its schema first.

| Rule | Fields / values | Replacement |
|---|---|---|
| Timestamps | `timestamp`, `rendered_at`, `completed_at`, `created_at`, `last_used`, `updated_at`, `reset_at`, `expires_at` | `<timestamp>` (`null` stays `null`) |
| Version | `version` (not `api_version`) | `<version>` |
| Build id | `git_sha` | `<git_sha>` |
| Process id | `pid` | `<pid>` |
| Run id | `run_id` | `<run_id>` |
| Session id | `session_id` | `<session_id>` (`null` stays `null`) |
| Key id | `key_id` | `<key_id>` (`null` stays `null`) |
| Secret | `api_key` | `<api_key>` (`null` stays `null`) |
| Message | any `message` key | `<message>` (`null` stays `null`); presence and string type must match, text is never stored or compared |
| Durations | any key ending `_ms`, plus `ms`, `total_ms`, `prewarm_ms`, `idle_seconds` | `<duration>` (`null` stays `null`) |
| Paths | `disk_cache_dir`; any string under the capture temp root | `<path>`; temp prefix becomes `<tmp>` |
| Counts | `source_entries`, `ir_entries`, `persisted`, `shared`, `sessions` | `<count>` (`null` stays `null`) |
| Non-finite floats | `NaN`, `Infinity`, `-Infinity` | `"<nan>"`, `"<inf>"`, `"<-inf>"` |
| Status / code | `status`, `code` | exact |
| Everything else | | semantic JSON equality: key order irrelevant, list order preserved |

Owner decision 5 (`docs/port/BACKEND-PLAN.md` §7) is why `message` is
best-effort and non-finite floats are normalized at the boundary. `status` and
`code` stay exact.

### Secret hygiene

Raw key material and session ids are never written to the corpus:

- Requests use `$API_KEY`, `$LEGACY_API_KEY`, `$KEY_ID`, `$SESSION_ID`, and
  `$DATA_SESSION_ID` placeholders. Capture resolves them in memory and stores
  only the placeholder.
- Expected JSON normalizes `api_key`, `key_id`, and `session_id` to
  `<api_key>`, `<key_id>`, `<session_id>`.
- Error `message` text is replaced with `<message>`, so a 404 message that
  quotes a session id cannot leak it.
- The capture script asserts that no fixture secret appears anywhere in a
  written case record.
- The only `pyn_v2_` literal in a request body is
  `pyn_v2_contract_invalid_key`, an intentionally invalid fixture used to
  exercise the 401 fast path. It is not a minted key and has no store row.

## Cases

51 cases cover 23/23 Zig-owned HTTP routes.

| Route | Cases (HTTP status) |
|---|---|
| `GET /` | `get_health` (200) |
| `GET /health` | `get_health_alias` (200) |
| `GET /stats` | `get_stats` (200; first request in the base process, so counters/latencies are empty) |
| `POST /run` | `post_run_interpret` (200), `post_run_unknown_fields` (400) |
| `POST /run/batch` | `post_run_batch` (200), `post_run_batch_no_scripts` (400) |
| `POST /optimize` | `post_optimize` (200; seeded, in-sample, two trials), `post_optimize_invalid_objective` (400) |
| `POST /compile/prewarm` | `post_compile_prewarm` (200) |
| `POST /session` | `post_session_create` (200), `post_session_create_unknown_fields` (400) |
| `GET /session/<session_id>` | `get_session_status` (200), `get_session_missing` (404), `get_session_after_delete` (404), `get_session_after_purge` (404) |
| `GET /session/<session_id>/tail` | `get_session_tail` (200; `since_count=4`), `get_session_tail_missing` (404) |
| `POST /session/<session_id>/tick` | `post_session_tick` (200), `post_session_tick_no_bar` (400) |
| `POST /session/<session_id>/append` | `post_session_append` (200; count 5 → 6), `post_session_append_no_bars` (400) |
| `DELETE /session/<session_id>` | `delete_session` (200), `delete_session_missing` (404) |
| `POST /data/session` | `post_data_session_create` (200), `post_data_session_miss` (409), `post_data_session_no_script` (400) |
| `POST /data/session/<session_id>/tick` | `post_data_session_tick_mismatch` (409), `post_data_session_tick_unauthorized` (401) |
| `POST /auth/create_key` | `post_auth_create_key_success` (200, admin), `post_auth_create_key_forbidden_unset` (403), `post_auth_create_key_wrong_token` (403), `post_auth_create_key_invalid_tier` (400), `post_auth_create_key_unknown_fields` (400) |
| `GET /auth/usage` | `get_auth_usage` (200, minted `pyn_v2_` key), `get_auth_usage_unauthorized` (401) |
| `POST /auth/validate` | `post_auth_validate` (200, `pyn_v2_`), `post_auth_validate_legacy` (200, legacy `pyn_`), `post_auth_validate_invalid` (401), `post_auth_validate_missing` (400) |
| `GET /data/series` | `get_data_series_status` (200), `get_data_series_status_after_purge` (200, count 0), `get_data_series_missing_symbol` (400), `get_data_series_unauthorized` (401) |
| `DELETE /data/series` | `delete_data_series` (200; drops the bound session) |
| `GET /data/series/bars` | `get_data_series_bars` (200), `get_data_series_bars_missing_symbol` (400) |
| `POST /data/series/provide` | `post_data_series_provide` (200), `post_data_series_provide_unknown_fields` (400) |
| `POST /data/series/fetch` | `post_data_series_fetch_missing_interval` (400), `post_data_series_fetch_invalid_history` (400) |

Session lifecycle order: create → status → tick → append → tail → negative
tick/append → delete → 404. Data-series order: provide → status → bars →
data-session create → tick mismatch/unauthorized → miss/no-script → purge →
404/count 0 → validation negatives. Auth order: admin mints `pyn_v2_` and seeds
one legacy `pyn_` row → base proves admin fail-closed → usage/validate.

## Contract corrections in 0b

Two frozen schemas were corrected to match the oracle's actual wire shapes:

1. `common/session_envelope.schema.json` error branch now requires
   `status`, `code`, `message` and leaves `session_id` optional. Request-shape
   errors (`NO_BAR`, `NO_BARS`, `UNKNOWN_FIELDS`) do not carry a session id.
2. `response/optimize.schema.json` success branch pins `status` to `success`.
   The error body also carries the full study envelope, so without the const
   both `oneOf` branches matched and validation was ambiguous.

## Phase-0b gate

Phase 0b is green only when all of these hold:

1. `python3 scripts/contract_capture.py` exits 0; two consecutive captures are
   byte-identical.
2. `python3 scripts/contract_check.py --oracle --twice` exits 0, reports
   `twice: identical`, and covers 23/23 Zig-owned HTTP routes.
3. All 51 cases pass status, schema, and semantic JSON checks; the five phase-0a
   cases still pass.
4. Admin fail-closed (`ADMIN_TOKEN` unset → 403) and admin success
   (`ADMIN_TOKEN` set → 200) run in separate subprocesses.
5. No raw key material or session id appears in `cases/`.
6. `TMPDIR=/mnt/data/tmp/oo-p0b ./scripts/verify.sh` stays green; no Zig
   endpoints and no `src/` or `build.zig` edits.

The checker exits non-zero on any route, schema, status, header, JSON, or
coverage mismatch and prints a readable diff.

## Adding a case

1. Add a spec to `CASE_SPECS` in `scripts/contract_capture.py` with `group`,
   `order`, `route`, request, and response schema. Use a placeholder for any
   key or session id.
2. Run the capture command; it writes `cases/<id>.json`, validates the raw
   response against the schema, and asserts no fixture secret leaked.
3. Run `contract_check.py --oracle --twice`. A case that is not deterministic
   twice is not a contract case.

## Out of scope in 0b

- WebSocket transcripts (`/ws/run`, `/ws/live`, `/datafeed/watch`).
- Python-sidecar routes (runner, cron, LSP, preview, backtest, OAuth,
  datafeed, `/auth/validate` is Zig-owned and covered).
- `POST /data/series/fetch` success and `POST /data/session/<id>/tick`
  success: the oracle's provider path calls `datafeed._resolve_session` with
  the wrong arity at this commit, so the CCXT branch raises before any provider
  call. Both need an oracle fix plus a provider fake in 0c. Phase 0b captures
  only their deterministic validation/authorization/binding errors.
- `413 BATCH_TOO_LARGE` on `/data/series/provide`: the request schema caps
  `bars` at 5000, so a 5001-bar request is rejected as 400 `INVALID_FIELD`
  before the route's 413 guard. Not reachable through the wire contract.
- `429` and `503`: free-tier rate/concurrency gates are off
  (`FREE_TIER_LIMITS=0`), and `SESSIONS_FULL` needs 64 live sessions. Neither is
  a deterministic offline case.
- `500`/`502` upstream failures: no provider or network is allowed.

Those are phase 0c and phases 2–6; the schemas and route table here are the
frozen target they build against.
