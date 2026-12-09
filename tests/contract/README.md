# Backend contract harness (phase 0d)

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

Phase 0d adds the offline sidecar contract, 13 routes and 40 cases:

- LSP HTTP bridge (5 routes): completion, hover, diagnostics, the
  `/lsp/preevaluate` alias, and convert, driven **in-process** with a temp app
  config. No pygls server, no bars, no workspace state.
- Git OAuth device proxy (2 routes): deterministic validation paths plus
  upstream paths against a strict fake HTTP client. No github.com or gitlab.com
  request is ever made.
- Datafeed gateway (5 routes) on the **standalone `backend.datafeed_app`**:
  health, OHLCV/markets validation and provider 502/503 paths, and session
  bind/unbind with a fake credential. No CCXT exchange is constructed.
- Datafeed root (1 route): `GET /` on the standalone app, same payload as
  `/datafeed/health`.

## No-network rule

- HTTP capture and replay use Flask's in-process `app.test_client()`. They never
  start a server and never open a socket.
- WS capture and replay call the inner flask-sock handler with a fake object
  exposing `receive`/`send`/`close`. They never construct `flask_sock.Server`
  and never open a socket. See **WebSocket transcripts** below for the exact
  coupling.
- Cases use fixed bars, a fixed strategy script, and local SQLite stores. No
  external feed, no CCXT, no Redis, no OAuth upstream, no alert webhook.
- Phase-0d LSP cases call the registered Flask handlers in-process with a temp
  app config. They never start `pynescript-lsp`, never construct a pygls
  server, and never feed bars to the handlers.
- Phase-0d OAuth cases replace `backend.api.git_oauth._post_form` with a strict
  fake (see **Phase 0d fake upstreams**). That function is the module's only
  `urllib.request.urlopen` call, so the real GitHub/GitLab endpoints are
  unreachable. `GITHUB_OAUTH_CLIENT_ID` and `GITLAB_OAUTH_CLIENT_ID` are pinned
  empty; the only client id is the fake body value.
- Phase-0d datafeed cases replace `backend.api.datafeed._make_provider` with a
  fake that returns `None`, raises, or returns fixed candles/markets. No CCXT
  exchange object is constructed and no venue is contacted. The datafeed group
  imports `backend.datafeed_app.create_app()`, not the main app.
- Every temp/cache path is under `/mnt/data/tmp` (`OO_CONTRACT_TMP`, default
  `/mnt/data/tmp/oo-p0d`). The harness pins `PYNE_DATA_DIR`, the SQLite key
  store, `PYNE_SESSION_DB`, `TMPDIR`, and the compile cache under that root so
  the oracle never touches `/data` or the user's home.
- `PYNE_RUNNER=0`, `PYNE_RUNNER_SCHEDULER=0`, `PYNE_AXB1_ENABLED=0`,
  `FREE_TIER_LIMITS=0`, and `PYNE_FEED_SOURCE=internal` keep the run
  deterministic and offline. `LSP_RATE_LIMIT=120` /
  `LSP_RATE_WINDOW_SEC=60` keep the 14 LSP calls below the always-on guard.
- The two 0c provider success paths use a subprocess-local provider fake that
  returns the fixed five candles. It supplies data only; no route, status,
  code, envelope, or session code is patched. The 0d datafeed group uses a
  separate provider fake and does not install the 0c `_resolve_session` shim.
- `ADMIN_TOKEN` is set explicitly per environment group and each group runs in
  its own subprocess, so admin success and admin fail-closed are both read
  fresh by the oracle:
  - `admin` group: `ADMIN_TOKEN=contract-admin-token`, mints the key.
  - `base` group: `ADMIN_TOKEN` unset, proves `403 FORBIDDEN`.
  - `datafeed` group: `ADMIN_TOKEN` unset, imports the standalone datafeed app
    and reuses the minted key for the session bind/unbind cases.
  - `ws` group: `ADMIN_TOKEN` unset, reads the key store the admin group wrote.
- The key store is SQLite (`STORE_BACKEND=sqlite`) under the temp root. The
  admin subprocess writes it; the base, datafeed and ws subprocesses read the
  same file.
- If a proposed case needs a live key, a feed, a clock, or a network call, it
  does not belong in the contract corpus.

## Layout

| Path | What it is |
|---|---|
| `routes.json` | 49 main-app rules (46 HTTP + 3 WS) plus the standalone datafeed root. One object per rule: method, path, endpoint/handler, auth class, request/response schema refs, owner (`zig` or `python-sidecar`), phase. |
| `schemas/` | One JSON Schema (draft 2020-12) per named schema, self-contained. `manifest.json` lists all 62: 19 request, 37 response, 3 common, 3 WebSocket. |
| `cases/` | 93 captured HTTP cases: request + normalized response + route/group/order/app. `index.json` is the ordered case list. |
| `ws/` | Three WebSocket transcripts (`run.json`, `live.json`, `datafeed_watch.json`) plus `index.json`. Each file is an ordered list of sessions; each session is an ordered list of `{dir, type, frame}` events. |
| `../../scripts/contract_capture.py` | Runs the oracle in per-environment subprocess groups, drives HTTP `test_client()` and the WS fake transports, validates responses/frames against their schemas, normalizes, and writes `cases/` and `ws/`. The `datafeed` group imports the standalone datafeed app. |
| `../../scripts/contract_ws.py` | Shared WS driver: fixed fixtures, fake transports, rules-v3-ws normalization, transcript writing, and the replay subprocess. |
| `../../scripts/contract_check.py` | Cross-checks `routes.json` against the live `url_map`, validates the schema manifest, replays every HTTP case and WS transcript in the same groups, checks 23/23 HTTP + 3/3 WS + 13/13 phase-0d sidecar coverage, and semantically diffs. `--twice` proves determinism. |

## Regenerate

From the `pyne-zig` repo root:

```sh
python3 scripts/contract_capture.py
python3 scripts/contract_check.py --oracle --twice
```

Run the capture twice and compare: the two corpora must be byte-identical. The
oracle root defaults to the sibling `../pynescript` checkout. Override it with
`--oracle-root /path/to/pynescript` or `PYNESCRIPT_ROOT`. Override the temp root
with `--tmp-root` or `OO_CONTRACT_TMP`; it must stay under `/mnt/data/tmp`
(default `/mnt/data/tmp/oo-p0d`).

The capture script refuses to run if the oracle cannot be imported. It does
not install packages and does not use the network. `jsonschema` must be
available in the Python environment that runs the harness.

## Normalization rules (`rules-v4` HTTP, `rules-v3-ws` WS)

HTTP cases use `rules-v4`: `rules-v2` from 0b plus the secret-shaped OAuth
fields introduced in 0d. WS transcripts use `rules-v3-ws`: `rules-v2`
underneath, plus four keys that are volatile only in the WS plane. Expected and
actual are compared after normalization; the raw response/frame is validated
against its schema first.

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
| OAuth device code | `device_code` | `<device_code>` (`null` stays `null`) |
| OAuth user code | `user_code` | `<user_code>` (`null` stays `null`) |
| OAuth token | `access_token` | `<access_token>` (`null` stays `null`) |
| OAuth refresh token | `refresh_token` | `<refresh_token>` (`null` stays `null`) |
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

The 0d health payload is captured with `ccxt: false` because this host has no
CCXT package; `ccxt_exchanges` is therefore absent. That is a property of the
oracle environment, not a normalization rule. If CCXT is installed later,
`ccxt` flips to `true` and the health case must be recaptured; `ccxt_exchanges`
is version-dependent and would then need a normalization decision. The datafeed
fake never constructs a CCXT object, so installing CCXT cannot turn a replay
into a venue call.

The OAuth fake values are fixed strings, but they are normalized anyway so no
device code, user code, or token-like value is ever persisted. The start
response omits `verification_uri_complete`, so the fake user code cannot leak
through a URI query string.

Owner decision 5 (`docs/port/BACKEND-PLAN.md` §7) is why `message` is
best-effort and non-finite floats are normalized at the boundary. `status` and
`code` stay exact.

### Secret hygiene

Raw key material, session ids, OAuth device codes and tokens are never written
to the corpus:

- HTTP requests use `$API_KEY`, `$LEGACY_API_KEY`, `$KEY_ID`, `$SESSION_ID`,
  `$DATA_SESSION_ID`, `$OAUTH_CLIENT_ID`, `$OAUTH_DEVICE_CODE`,
  `$DATAFEED_API_KEY`, `$DATAFEED_SECRET`, and `$OVERSIZE_SOURCE`
  placeholders. Capture resolves them in memory and stores only the
  placeholder.
- WS handshakes use `Bearer $API_KEY` or `?api_key=$API_KEY`; the auth frame
  uses `"token": "$API_KEY"`. The resolved key is never written.
- Expected JSON normalizes `api_key`, `key_id`, `session_id`, `sessionId`,
  `run_id`, `id`, `device_code`, `user_code`, `access_token`, and
  `refresh_token` to their placeholders.
- Error `message` text is replaced with `<message>`, so a 404 message that
  quotes a session id cannot leak it. The datafeed gateway's legacy
  `{"error": ...}` strings are exact; none of them echo credentials.
- The capture script asserts that no fixture secret appears anywhere in a
  written HTTP case or WS transcript.
- The only `pyn_v2_` literal in a request body or WS frame is
  `pyn_v2_contract_invalid_key`, an intentionally invalid fixture used to
  exercise the 401 / WS `UNAUTHORIZED` fast path. It is not a minted key and
  has no store row.
- The 256 KiB oversize case stores `$OVERSIZE_SOURCE`, not the expanded
  string; only the in-memory request carries 256 KiB + 1 bytes.

## Cases

93 cases cover 23/23 Zig-owned HTTP routes and 13/13 phase-0d sidecar routes.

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

### Phase-0d sidecar cases

All 0d cases run after the 0b/0c cases in their groups. LSP and OAuth cases use
the main app (`app: "main"`); the five datafeed routes and the datafeed root
use the standalone app (`app: "datafeed"`). The datafeed root case is the only
`GET /` case with `app: "datafeed"`; the main-app health case keeps
`app: "main"`.

| Route | Cases (HTTP status) |
|---|---|
| `POST /lsp/completion` | `post_lsp_completion_success` (200; `ta.sm` at line 3, char 5 → 3 items), `post_lsp_completion_missing_source` (400), `post_lsp_completion_oversize` (413 `SOURCE_TOO_LARGE`) |
| `POST /lsp/hover` | `post_lsp_hover_success` (200; `close`), `post_lsp_hover_missing_source` (400) |
| `POST /lsp/diagnostics` | `post_lsp_diagnostics_success` (200; `ok: true`, no diagnostics), `post_lsp_diagnostics_lint_error` (200; `ok: false`, E001 + W001), `post_lsp_diagnostics_missing_source` (400), `post_lsp_diagnostics_oversize` (413) |
| `POST /lsp/preevaluate` | `post_lsp_preevaluate_success` (200; same handler), `post_lsp_preevaluate_missing_source` (400) |
| `POST /lsp/convert` | `post_lsp_convert_v4` (200; `changed: true`, `from_version: 4`), `post_lsp_convert_v6` (200; `changed: false`), `post_lsp_convert_missing_source` (400) |
| `POST /api/git/oauth/device/start` | `post_git_oauth_start_missing_client` (400 `NO_CLIENT_ID`), `post_git_oauth_start_success` (200; fake device code), `post_git_oauth_start_upstream_error` (502 `OAUTH_UPSTREAM`) |
| `POST /api/git/oauth/device/poll` | `post_git_oauth_poll_missing_client` (400 `NO_CLIENT_ID`), `post_git_oauth_poll_missing_device_code` (400 `BAD_REQUEST`), `post_git_oauth_poll_pending` (200; `status: pending`), `post_git_oauth_poll_success` (200; fake token), `post_git_oauth_poll_upstream_error` (502 `OAUTH_UPSTREAM`) |
| `GET /datafeed/ohlcv` | `get_datafeed_ohlcv_missing_exchange` (400), `get_datafeed_ohlcv_missing_symbol` (400), `get_datafeed_ohlcv_provider_unavailable` (503; provider `none`), `get_datafeed_ohlcv_provider_failure` (502; provider raises), `get_datafeed_ohlcv_success` (200; five fixed bars) |
| `GET /datafeed/markets` | `get_datafeed_markets_missing_exchange` (400), `get_datafeed_markets_provider_failure` (502), `get_datafeed_markets_success` (200; two fixed markets) |
| `POST /datafeed/session` | `post_datafeed_session_bind` (204 empty; fake inline credential), `post_datafeed_session_no_credentials` (404), `post_datafeed_session_missing_exchange` (400), `post_datafeed_session_unauthorized` (401) |
| `DELETE /datafeed/session` | `delete_datafeed_session` (204 empty), `delete_datafeed_session_missing_exchange` (400) |
| `GET /datafeed/health` | `get_datafeed_health` (200; empty `active_sessions`), `get_datafeed_health_after_bind` (200; `["contractex"]`), `get_datafeed_health_after_unbind` (200; empty) |
| `GET /` (datafeed app) | `get_datafeed_root` (200; same payload as `/datafeed/health`) |

Datafeed order: health → OHLCV validation/provider modes → markets
validation/provider modes → bind → health (bound) → unbind → health (empty) →
404/400/401 negatives → root. The provider mode is selected per case; the
session table lives only in the datafeed subprocess.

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

## Phase 0d fake upstreams

The sidecar contract is proven with two narrow fakes. Both are installed after
the oracle app import, in the same subprocess that drives the cases, and both
are selected per case. No route, status, code, envelope, session, or auth code
is patched.

### LSP

No patch is needed. The five LSP rules are ordinary Flask handlers. The capture
and replay subprocesses call them through `app.test_client()` with the same
temp app config as the rest of the `base` group. The handlers import
`lsprotocol` and the `pynescript.langserver.features` helpers in-process; no
`pynescript-lsp` process, pygls server, workspace, document store, or bars are
involved. The 256 KiB guard is the handler's own `_lsp_guard`, exercised by a
`$OVERSIZE_SOURCE` placeholder.

### Git OAuth

`backend/api/git_oauth.py` performs its only HTTP call in `_post_form` via
`urllib.request.urlopen`. The harness replaces that function:

```python
from backend.api import git_oauth

def _fake_post_form(url, params):
    mode = OAUTH_FAKE_MODE["mode"]
    if "device/code" in url:
        # start_success -> fixed device_code/user_code envelope
        # start_error   -> 400 {"error": "invalid_client"}
        ...
    if "access_token" in url:
        # poll_pending -> 200 {"error": "authorization_pending"}
        # poll_success -> 200 {"access_token": ..., "token_type": "bearer"}
        # poll_error   -> 200 {}  (no access_token -> route raises -> 502)
        ...
    raise AssertionError(f"unexpected oauth upstream url: {url}")

git_oauth._post_form = _fake_post_form
```

The fake asserts that the route forwards `client_id` (start) and `device_code`
(poll), so the proxy parameters are part of the contract. `GITHUB_OAUTH_CLIENT_ID`
and `GITLAB_OAUTH_CLIENT_ID` are pinned empty, which is why the no-body cases
reach `400 NO_CLIENT_ID` without any upstream call. The start response omits
`verification_uri_complete` (the schema allows `null`), so the fake user code
cannot leak through a URI query string.

### Datafeed

`backend/api/datafeed.py` constructs its provider through `_make_provider`.
The datafeed group replaces that seam:

```python
from backend.api import datafeed

def _fake_make_provider(exchange, credentials=None, market="spot"):
    mode = DATAFEED_PROVIDER_MODE["mode"]
    if mode == "none":
        return None                 # route -> 503
    if mode == "failing":
        return FailingFeedProvider()  # fetch_ohlcv/_get_exchange raise -> 502
    if mode == "fixed":
        return FixedFeedProvider()    # five candles / two markets -> 200
    raise AssertionError(f"unknown datafeed provider mode: {mode}")

datafeed._make_provider = _fake_make_provider
```

The datafeed routes call `_resolve_session(owner, exchange, cred)` with the
real three-argument signature, so the 0c two-argument shim is **not** installed
in this group. `FixedFeedProvider` returns the same five CCXT-shaped candles
used by 0c; the route maps milliseconds to unix seconds, so the corpus bars are
the fixed `BARS` fixture. `FailingFeedProvider` raises before any venue object
is constructed. `mode="none"` proves the 503 "CCXT not installed" branch without
depending on whether the host has CCXT.

The datafeed app is imported as `backend.datafeed_app.create_app()` in its own
subprocess. It registers the datafeed blueprint and `GET /`; the main app is not
used for these cases. The minted `pyn_v2_` key from the admin group is read from
the shared temp SQLite store for the session bind/unbind cases.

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

## Phase-0d gate

Phase 0d is green only when all of these hold:

1. `python3 scripts/contract_capture.py` exits 0; two consecutive captures are
   byte-identical.
2. `python3 scripts/contract_check.py --oracle --twice` exits 0, reports
   `twice: identical`, covers 23/23 Zig-owned HTTP routes, 3/3 WS routes, and
   13/13 phase-0d sidecar routes, and keeps the two 0c provider success cases
   green.
3. All 93 HTTP cases and all 40 WS frames pass status, schema, and semantic
   checks; the 53 phase-0b/0c cases still pass.
4. The 0d cases cover at least one success and one error for every LSP route,
   the deterministic OAuth validation/upstream branches, the datafeed
   validation/502/503 branches, a 204 bind and a 204 unbind, and the standalone
   datafeed root.
5. No raw key material, session id, OAuth device code, user code, or token
   appears in `cases/` or `ws/`.
6. `TMPDIR=/mnt/data/tmp/oo-p0d ./scripts/verify.sh` stays green; no Zig
   endpoints and no `src/` or `build.zig` edits.

The checker's sidecar coverage is computed from the case `route` plus the
`app` field: the 12 non-root sidecar routes are unique `(method, path)` keys,
and the datafeed root is the only `GET /` case with `app: "datafeed"`.

## Adding a case

1. Add a spec to `CASE_SPECS` in `scripts/contract_capture.py` with `group`,
   `order`, `route`, `app` (`main` or `datafeed`), request, and response
   schema. Use a placeholder for any key, session id, OAuth code, or token.
2. If the case needs an upstream, add a named mode to `fake` and implement it
   in the OAuth fake or the datafeed provider fake. Do not call a real service.
3. Run the capture command; it writes `cases/<id>.json`, validates the raw
   response against the schema, and asserts no fixture secret leaked.
4. Run `contract_check.py --oracle --twice`. A case that is not deterministic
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
- The datafeed gateway REST routes and the other Python-sidecar routes (runner,
  cron, LSP, preview, backtest, OAuth) — these were later phases in 0c and are
  covered by 0d where listed below.
- `413 BATCH_TOO_LARGE` on `/data/series/provide`: the request schema caps
  `bars` at 5000, so a 5001-bar request is rejected as 400 `INVALID_FIELD`
  before the route's 413 guard. Not reachable through the wire contract.
- `429` and `503`: free-tier rate/concurrency gates are off
  (`FREE_TIER_LIMITS=0`), and `SESSIONS_FULL` needs 64 live sessions. Neither is
  a deterministic offline case.
- `500`/`502` upstream failures: no provider or network is allowed in 0c.

## Out of scope in 0d

- Real GitHub/GitLab device flow: no `github.com` or `gitlab.com` request, no
  real client id, no token exchange, no provider-specific scope or refresh
  semantics. The fake proves the proxy envelope, parameter forwarding, and the
  `NO_CLIENT_ID` / `BAD_REQUEST` / `OAUTH_UPSTREAM` mapping only.
- `verification_uri_complete` and the open-redirect fallback: the fake start
  response omits the complete URI, so the response field is `null`. The
  `_safe_oauth_https_uri` fallback on a hostile URI is not exercised.
- GitLab provider branches: the captured OAuth cases use `provider: "github"`
  (the default). The GitLab URL/scope/refresh-token branches are not captured.
- LSP full server behavior: `pynescript-lsp`, pygls lifecycle, workspace
  folders, incremental document sync, completion item resolution, code
  actions, formatting, signature help, and multi-document state. Only the five
  HTTP bridge handlers are driven.
- LSP `503 LSP dependencies not installed` and `500` handler failures: the
  dependencies are installed and the fixed sources do not raise. The
  always-on `429 RATE_LIMITED` branch is not captured; the harness pins
  `LSP_RATE_LIMIT=120` and makes 14 LSP calls.
- Real CCXT exchanges, authenticated venue credentials, `/datafeed/watch` Pro
  streaming, and the REST-poll fallback. The 0d datafeed cases stop at the
  gateway envelope and provider seam; 0c owns the watch transcript.
- Datafeed `period` (wall-clock-derived `since`), real market data, and
  exchange-specific symbol validation. The fixed provider ignores `limit` and
  `since`; the contract is the mapping and the error branches.
- Runner, cron, preview, and backtest sidecars remain later phases.

Those are later phases; the schemas, route table, HTTP cases, and WS
transcripts here are the frozen target they build against.
