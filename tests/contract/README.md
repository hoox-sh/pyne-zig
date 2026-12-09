# Backend contract harness (phase 0c)

Freeze the Python Pro API wire contract **before** any Zig endpoint exists. The
Python service in `../pynescript/backend` is the oracle; this directory holds
the route table, the frozen request/response schemas, the HTTP corpus, and the
WebSocket transcripts that every later phase replays against the Zig service.

Phase 0b covered every Zig-owned HTTP route: 23 routes, 51 cases, the admin
fail-closed pair, a real `pyn_v2_` key minted through the oracle, one legacy
`pyn_` key, the live-session lifecycle, and the engine-owned data-series
lifecycle. Phase 0c adds:

- WebSocket transcripts for the three WS rules in `routes.json`, captured by
  driving each handler with an **in-process fake transport** (no socket, no
  server): `/ws/run`, `/ws/live`, `/datafeed/watch`.
- Provider-fake success paths for the two routes phase 0b could only capture
  as errors: `POST /data/series/fetch` and `POST /data/session/<id>/tick`.

## No-network rule

- HTTP capture and replay use Flask's in-process `app.test_client()`. They never
  start a server and never open a socket.
- WS capture and replay call the inner flask-sock handler with a fake object
  exposing `receive`/`send`/`close`. They never construct `flask_sock.Server`
  and never open a socket. See **WebSocket transcripts** below for the exact
  coupling.
- Cases use fixed bars, a fixed strategy script, and local SQLite stores. No
  external feed, no CCXT, no Redis, no OAuth upstream, no alert webhook.
- Every temp/cache path is under `/mnt/data/tmp` (`OO_CONTRACT_TMP`, default
  `/mnt/data/tmp/oo-p0b`). The harness pins `PYNE_DATA_DIR`, the SQLite key
  store, `PYNE_SESSION_DB`, `TMPDIR`, and the compile cache under that root so
  the oracle never touches `/data` or the user's home.
- `PYNE_RUNNER=0`, `PYNE_RUNNER_SCHEDULER=0`, `PYNE_AXB1_ENABLED=0`,
  `FREE_TIER_LIMITS=0`, and `PYNE_FEED_SOURCE=internal` keep the run
  deterministic and offline.
- The two provider success paths use a subprocess-local provider fake that
  returns the fixed five candles. It supplies data only; no route, status,
  code, envelope, or session code is patched.
- `ADMIN_TOKEN` is set explicitly per environment group and each group runs in
  its own subprocess, so admin success and admin fail-closed are both read
  fresh by the oracle:
  - `admin` group: `ADMIN_TOKEN=contract-admin-token`, mints the key.
  - `base` group: `ADMIN_TOKEN` unset, proves `403 FORBIDDEN`.
  - `ws` group: `ADMIN_TOKEN` unset, reads the key store the admin group wrote.
- The key store is SQLite (`STORE_BACKEND=sqlite`) under the temp root. The
  admin subprocess writes it; the base and ws subprocesses read the same file.
- If a proposed case needs a live key, a feed, a clock, or a network call, it
  does not belong in the contract corpus.

## Layout

| Path | What it is |
|---|---|
| `routes.json` | 49 main-app rules (46 HTTP + 3 WS) plus the standalone datafeed root. One object per rule: method, path, endpoint/handler, auth class, request/response schema refs, owner (`zig` or `python-sidecar`), phase. |
| `schemas/` | One JSON Schema (draft 2020-12) per named schema, self-contained. `manifest.json` lists all 62: 19 request, 37 response, 3 common, 3 WebSocket. |
| `cases/` | 53 captured HTTP cases: request + normalized response + route/group/order. `index.json` is the ordered case list. |
| `ws/` | Three WebSocket transcripts (`run.json`, `live.json`, `datafeed_watch.json`) plus `index.json`. Each file is an ordered list of sessions; each session is an ordered list of `{dir, type, frame}` events. |
| `../../scripts/contract_capture.py` | Runs the oracle in per-environment subprocess groups, drives HTTP `test_client()` and the WS fake transports, validates responses/frames against their schemas, normalizes, and writes `cases/` and `ws/`. |
| `../../scripts/contract_ws.py` | Shared WS driver: fixed fixtures, fake transports, rules-v3-ws normalization, transcript writing, and the replay subprocess. |
| `../../scripts/contract_check.py` | Cross-checks `routes.json` against the live `url_map`, validates the schema manifest, replays every HTTP case and WS transcript in the same groups, checks 23/23 HTTP + 3/3 WS coverage, and semantically diffs. `--twice` proves determinism. |

## Regenerate

From the `pyne-zig` repo root:

```sh
python3 scripts/contract_capture.py
python3 scripts/contract_check.py --oracle --twice
```

Run the capture twice and compare: the two corpora must be byte-identical. The
oracle root defaults to the sibling `../pynescript` checkout. Override it with
`--oracle-root /path/to/pynescript` or `PYNESCRIPT_ROOT`. Override the temp root
with `--tmp-root` or `OO_CONTRACT_TMP`; it must stay under `/mnt/data/tmp`.

The capture script refuses to run if the oracle cannot be imported. It does
not install packages and does not use the network. `jsonschema` must be
available in the Python environment that runs the harness.

## Normalization rules (`rules-v2` HTTP, `rules-v3-ws` WS)

HTTP cases use `rules-v2` unchanged from 0b. WS transcripts use `rules-v3-ws`:
`rules-v2` underneath, plus four keys that are volatile only in the WS plane.
Expected and actual are compared after normalization; the raw response/frame is
validated against its schema first.

| Rule | Fields / values | Replacement |
|---|---|---|
| Timestamps | `timestamp`, `rendered_at`, `completed_at`, `created_at`, `last_used`, `updated_at`, `reset_at`, `expires_at`, `ts` (WS) | `<timestamp>` (`null` stays `null`) |
| Version | `version` (not `api_version`) | `<version>` |
| Build id | `git_sha` | `<git_sha>` |
| Process id | `pid` | `<pid>` |
| Run id | `run_id` | `<run_id>` |
| Session id | `session_id`, `sessionId` (WS) | `<session_id>` (`null` stays `null`) |
| Key id | `key_id` | `<key_id>` (`null` stays `null`) |
| Secret | `api_key` | `<api_key>` (`null` stays `null`) |
| Message | any `message` key | `<message>` (`null` stays `null`); presence and string type must match, text is never stored or compared |
| Durations | any key ending `_ms`, plus `ms`, `total_ms`, `prewarm_ms`, `idle_seconds` | `<duration>` (`null` stays `null`) |
| Paths | `disk_cache_dir`; any string under the capture temp root | `<path>`; temp prefix becomes `<tmp>` |
| Counts | `source_entries`, `ir_entries`, `persisted`, `shared`, `sessions` | `<count>` (`null` stays `null`) |
| WS frame id | `id` (client and server WS frames) | `<id>` (`null` stays `null`) |
| WS sequence | `seq` | `<seq>` (`null` stays `null`) |
| Non-finite floats | `NaN`, `Infinity`, `-Infinity` | `"<nan>"`, `"<inf>"`, `"<-inf>"` |
| Status / code | `status`, `code` | exact |
| Bar data | `time`, `open`, `high`, `low`, `close`, `volume`, `closed_upto`, `oldest`, `newest`, `count`, `fetched` | exact |
| Everything else | | semantic JSON equality: key order irrelevant, list order preserved |

WS `id` normalization does not hide the echo contract: the driver asserts, on
the **raw** frames before normalization, that every server frame carrying an
`id` echoes an id previously sent by the client in the same session. The corpus
stores `<id>`; the echo relation is proven during capture and replay.

Bar data stays exact because the source is fixed. The provider-fake responses
(`fetched`, `count`, `oldest`, `newest`) are therefore exact too; no new
provider field is volatile.

Owner decision 5 (`docs/port/BACKEND-PLAN.md` §7) is why `message` is
best-effort and non-finite floats are normalized at the boundary. `status` and
`code` stay exact.

### Secret hygiene

Raw key material and session ids are never written to the corpus:

- HTTP requests use `$API_KEY`, `$LEGACY_API_KEY`, `$KEY_ID`, `$SESSION_ID`, and
  `$DATA_SESSION_ID` placeholders. Capture resolves them in memory and stores
  only the placeholder.
- WS handshakes use `Bearer $API_KEY` or `?api_key=$API_KEY`; the auth frame
  uses `"token": "$API_KEY"`. The resolved key is never written.
- Expected JSON normalizes `api_key`, `key_id`, `session_id`, `sessionId`,
  `run_id`, and `id` to their placeholders.
- Error `message` text is replaced with `<message>`, so a 404 message that
  quotes a session id cannot leak it.
- The capture script asserts that no fixture secret appears anywhere in a
  written HTTP case or WS transcript.
- The only `pyn_v2_` literal in a request body or WS frame is
  `pyn_v2_contract_invalid_key`, an intentionally invalid fixture used to
  exercise the 401 / WS `UNAUTHORIZED` fast path. It is not a minted key and
  has no store row.

## Cases

53 cases cover 23/23 Zig-owned HTTP routes.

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
| `POST /data/session/<session_id>/tick` | `post_data_session_tick_success` (200, provider fake), `post_data_session_tick_mismatch` (409), `post_data_session_tick_unauthorized` (401) |
| `POST /auth/create_key` | `post_auth_create_key_success` (200, admin), `post_auth_create_key_forbidden_unset` (403), `post_auth_create_key_wrong_token` (403), `post_auth_create_key_invalid_tier` (400), `post_auth_create_key_unknown_fields` (400) |
| `GET /auth/usage` | `get_auth_usage` (200, minted `pyn_v2_` key), `get_auth_usage_unauthorized` (401) |
| `POST /auth/validate` | `post_auth_validate` (200, `pyn_v2_`), `post_auth_validate_legacy` (200, legacy `pyn_`), `post_auth_validate_invalid` (401), `post_auth_validate_missing` (400) |
| `GET /data/series` | `get_data_series_status` (200), `get_data_series_status_after_purge` (200, count 0), `get_data_series_missing_symbol` (400), `get_data_series_unauthorized` (401) |
| `DELETE /data/series` | `delete_data_series` (200; drops the bound session) |
| `GET /data/series/bars` | `get_data_series_bars` (200), `get_data_series_bars_missing_symbol` (400) |
| `POST /data/series/provide` | `post_data_series_provide` (200), `post_data_series_provide_unknown_fields` (400) |
| `POST /data/series/fetch` | `post_data_series_fetch_success` (200, provider fake), `post_data_series_fetch_missing_interval` (400), `post_data_series_fetch_invalid_history` (400) |

Session lifecycle order: create → status → tick → append → tail → negative
tick/append → delete → 404. Data-series order: provide → fetch success →
status → bars → data-session create → tick mismatch/unauthorized/success →
miss/no-script → purge → 404/count 0 → validation negatives. Auth order: admin
mints `pyn_v2_` and seeds one legacy `pyn_` row → base proves admin
fail-closed → usage/validate.

## WebSocket transcripts (phase 0c)

| Route | Owner | Sessions | Frames | What is covered |
|---|---|---|---|---|
| `WS /ws/run` | zig | 1 | 8 | `ping` → `pong`; `run` (interpret, inline bars) → `result`; unknown type → `error UNKNOWN_TYPE`; invalid JSON → `error BAD_JSON` |
| `WS /ws/live` | zig | 3 | 29 | Bearer handshake + two subscriptions on one socket; `?api_key=` handshake + ping; auth-frame path (unauthorized subscribe, bad token, good token, subscribe, unsubscribe) |
| `WS /datafeed/watch` | python-sidecar | 1 | 3 | server-push only: three fixed bars, no client frames |

Frame counts include both directions. The transcript is chronological: a
client frame is recorded when the fake `receive` releases it, a server frame
when the handler calls `send`.

### Coupling and fake transport

`flask-sock` registers a wrapper that constructs `Server(request.environ)` and
performs a real WebSocket handshake. That wrapper is the only socket-bound
layer. It is decorated with `functools.wraps`, so the inner handler is
available as `app.view_functions["<endpoint>"].__wrapped__`; the inner handler
only calls `ws.receive`, `ws.send`, and `ws.close`. The harness calls that inner
handler with a fake object. For `/ws/live`, `serve_live_ws` is the socket-free
protocol loop and is called directly with a fresh `LiveRegistry`; the
registered `ws_live` wrapper is a one-line call to it.

The `/ws/live` fakes are limited to data supply:

- `backend.api.live_ensure.ensure_live_session` returns
  `{"outcome": "ready", "session_id": None, "count": 5}`.
- `LiveConnection._store_window` returns the five fixed bars.
- `LiveConnection._attach` is a no-op (no feed subscription).

Auth is real: the `ws` subprocess reads the temp SQLite key store the admin
group wrote, so `validate_ws_key` exercises the actual key middleware. The
subscribe frame asks for `history_bars: 5`; the oracle clamps it to
`MIN_HISTORY_BARS=50`, which is why the early `status` frame carries
`need: 50`. `PYNE_AXB1_ENABLED=0`, so every frame is JSON; AXB1 binary is not
captured.

`/datafeed/watch` is registered by both the main app and
`backend/datafeed_app.py`. The harness calls the main app's inner handler with
`run_watch_producer` patched to put three fixed bars on the queue and return.
No CCXT Pro feed, REST poll, or venue is touched.

### WS contract correction

`schemas/ws/run_frames.schema.json` previously required `status: "error"` on
every error frame. The oracle's frame-shape errors (`BAD_JSON`, `BAD_FRAME`,
`UNKNOWN_TYPE`) omit `status`; only run failures include it. The error branch
now requires `type` and `message` and keeps `status` optional with
`const: "error"`. This mirrors the 0b session-envelope correction.

## Provider-fake success paths (phase 0c)

At this oracle commit, `backend/api/data_series.py` calls
`datafeed._resolve_session(exchange, "")` with two arguments in
`provider_for` (line 221) and `_fetch_lock_for_exchange` (line 261), while
`backend/api/datafeed.py` defines `_resolve_session(owner, exchange, cred)`
with three. Both routes raise `TypeError` before any provider call, which is
why 0b could only capture their validation/authorization/binding errors.

The capture and replay subprocesses install two patches after importing
`backend.app`:

```python
real = datafeed._resolve_session

def resolve_shim(*args):
    if len(args) == 2:
        return real("anonymous", args[0], args[1])
    return real(*args)

datafeed._resolve_session = resolve_shim
datafeed._make_provider = lambda exchange, credentials=None, market="spot": FixedProvider()
```

`FixedProvider.fetch_ohlcv` returns the five fixed candles in CCXT shape
(`[ms, open, high, low, close, volume]`). The shim supplies the missing owner
for the two-argument calls and passes three-argument calls through unchanged.
It does not alter status, code, envelope, session, or auth semantics.

- `POST /data/series/fetch` uses `history_bars: 100000` (the schema maximum).
  That puts `since` before the 2023 fixture, so the fixed candles survive the
  walk's time filter and the route returns `fetched: 5`, `count: 5`,
  `oldest: 1700000000`, `newest: 1700345600`. A smaller history would place
  `since` after the fixed bars and return `fetched: 0`.
- `POST /data/session/<id>/tick` is the closest deterministic success path.
  The tick clamps its walk to the last `TICK_MAX_BARS` (2500) bars ending at
  wall-clock now because the stored 2023 anchor is stale. A fixed 2023 provider
  source is outside that window, so the route returns HTTP 200 with
  `unchanged: true`, `stale: true`, `appended: 0`, `forming: false`, and the
  unchanged five-bar session envelope. Patching the clock
  (`series_store.now_seconds`) would change forming-bar semantics, which this
  phase forbids; wall-clock-relative bars would put run-varying times in the
  corpus. The unchanged/stale 200 is therefore the deterministic success
  contract, and the transcript records why.

## Phase-0c gate

Phase 0c is green only when all of these hold:

1. `python3 scripts/contract_capture.py` exits 0; two consecutive captures are
   byte-identical.
2. `python3 scripts/contract_check.py --oracle --twice` exits 0, reports
   `twice: identical`, covers 23/23 Zig-owned HTTP routes and 3/3 WS routes,
   and proves both provider success cases return HTTP 200 with
   `status: "success"`.
3. All 53 HTTP cases and all 40 WS frames pass status, schema, and semantic
   checks; the 51 phase-0b cases (including the five phase-0a cases) still
   pass.
4. Admin fail-closed (`ADMIN_TOKEN` unset → 403) and admin success
   (`ADMIN_TOKEN` set → 200) run in separate subprocesses.
5. No raw key material or session id appears in `cases/` or `ws/`.
6. `TMPDIR=/mnt/data/tmp/oo-p0c ./scripts/verify.sh` stays green; no Zig
   endpoints and no `src/` or `build.zig` edits.

The checker exits non-zero on any route, schema, status, header, JSON, WS
direction/type/frame, or coverage mismatch and prints a readable diff.

## Adding a case

1. Add a spec to `CASE_SPECS` in `scripts/contract_capture.py` with `group`,
   `order`, `route`, request, and response schema. Use a placeholder for any
   key or session id.
2. Run the capture command; it writes `cases/<id>.json`, validates the raw
   response against the schema, and asserts no fixture secret leaked.
3. Run `contract_check.py --oracle --twice`. A case that is not deterministic
   twice is not a contract case.

For a WS route, add a session spec in `scripts/contract_ws.py` (client frames,
optional `wait` predicates, `done` predicate, and the exact expected server
type sequence), then run the capture and check. The driver asserts the
sequence, schema, and raw id echo before writing the transcript.

## Out of scope in 0c

- `/ws/live` feed push (`delta`/`close`/`full` after a real feed tick), script
  subscriptions, resume/repair against a live engine session, and AXB1 binary
  encoding.
- The real `/datafeed/watch` CCXT Pro producer and REST-poll fallback; only the
  fixed-bar stream shape is captured.
- The datafeed gateway REST routes (`/datafeed/ohlcv`, `/datafeed/markets`,
  `/datafeed/session`, `/datafeed/health`) and the other Python-sidecar routes
  (runner, cron, LSP, preview, backtest, OAuth).
- `413 BATCH_TOO_LARGE` on `/data/series/provide`: the request schema caps
  `bars` at 5000, so a 5001-bar request is rejected as 400 `INVALID_FIELD`
  before the route's 413 guard. Not reachable through the wire contract.
- `429` and `503`: free-tier rate/concurrency gates are off
  (`FREE_TIER_LIMITS=0`), and `SESSIONS_FULL` needs 64 live sessions. Neither is
  a deterministic offline case.
- `500`/`502` upstream failures: no provider or network is allowed.

Those are later phases; the schemas, route table, HTTP cases, and WS
transcripts here are the frozen target they build against.
