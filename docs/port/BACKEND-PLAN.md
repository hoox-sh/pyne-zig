# pyne-zig — Backend Port Plan (Python Pro API → Zig-backed service)

Status: **draft for owner review — planning only, no code written.**
Drafted 2026-12-04. Seat: oo-spec-2 (Engineering).
Inputs: the `pynescript/backend` tree at the workspace root (working tree,
2026-12-04), `docs/port/PLAN.md` §9 open question 1,
`docs/port/JIT-DECISION.md` (owner-signed 2026-12-04).

This is the plan of record for the backend phase. It does **not** authorize
code, source edits, new dependencies, or a deployment. It records the inventory,
the scope options, the recommended split, and the gates a later implementation
card must pass.

Sequencing: planning starts now (owner approval 2026-12-04). Implementation
starts **after the 0.1.0 engine bar** unless the owner explicitly reorders it —
the engine gate does not depend on the backend, and the backend must not delay
the engine release. The IR/VM is the execution engine; this plan assumes no JIT
tier (see `JIT-DECISION.md`).

## 0. Source correction (read this first)

The brief and `PLAN.md` call this a **FastAPI/uvicorn** backend. The current
tree is not. Verified 2026-12-04:

| Claim | Actual source | Evidence |
|---|---|---|
| FastAPI/uvicorn | **Flask 3.x + flask-cors + flask-sock/simple-websocket** (3.1.3 in the local venv; `requirements.txt` floor 3.0), served by **gunicorn** (`gthread` default; gevent optional) | `backend/app.py:165`, `backend/requirements.txt`, `docker/entrypoint-api.sh` |
| One service | **Two Flask apps**: the Pro API (`backend.app:app`) and a standalone datafeed gateway (`backend.datafeed_app:app`, same image, `GUNICORN_APP`) | `backend/datafeed_app.py:1-74`, `AGENTS.md` "Datafeed" |
| ASGI middleware | WSGI `before_request` / `after_request` hooks; no ASGI middleware stack | `backend/app.py:320-460` |
| HTTP + WS in one server | HTTP via gunicorn; WS via flask-sock hijacking the gunicorn socket; `/datafeed/watch` runs on the datafeed process | `backend/app.py:403-425`, `backend/api/datafeed.py:590-648` |

Consequences for the port: the contract is Flask/Werkzeug HTTP semantics
(status codes, JSON provider, CORS headers, 5 MB body cap), not FastAPI. The
WebSocket upgrade is server-level, not an ASGI route. `PLAN.md` §1/§9 still
carries the stale FastAPI/uvicorn label; this document is the correction and
`PLAN.md` should be updated in a one-line follow-up doc change (not part of
this card).

## 1. Inventory

### 1.1 Size and shape

| Metric | Value (2026-12-04) |
|---|---|
| Backend Python files | 42 |
| Backend Python lines | 15,474 |
| `app.py` | 2,600 lines |
| Main-app route rules | **49** = **46 HTTP + 3 WebSocket** |
| Distinct handlers | **47** (two alias pairs: `GET /`+`GET /health`; `POST /lsp/diagnostics`+`POST /lsp/preevaluate`) |
| Standalone datafeed app | 1 extra route: `GET /` (same payload as `GET /datafeed/health`) |
| Named request schemas | 19 (see §1.4) |
| Persistence | SQLite (series, session journal, API keys, runner) + optional Redis (keys, runner); JSON key store legacy |
| External I/O | CCXT REST/Pro, external CF feed, alert webhooks, GitHub/GitLab OAuth |

Count method: AST scan of every `@*.route/get/post/put/delete/websocket`
decorator in `backend/` (42 files), prefixes applied from the `Blueprint`
definitions (`/data`, `/datafeed`, `/preview`, `/backtest`; the rest are
unprefixed). The standalone datafeed root is excluded from the 49 because it is
a second process.

### 1.2 Route inventory — 49 main-app rules

Auth column: **public** = no key; **optional key** = key used when present;
**key** = valid API key; **admin** = `ADMIN_TOKEN`; **runner** = runner enabled
(writes also require admin when `ADMIN_TOKEN` is set).

#### Core, health, and execution — 8 rules (7 HTTP + 1 WS)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| GET | `/` | public | — | Health envelope: `status`, `service`, `version`, `api_version`, `git_sha`, `timestamp`, `websocket`, `features{}`, `compile{}`, `endpoints{}` |
| GET | `/health` | public | — | Alias of `/` (same handler) |
| GET | `/stats` | public | — | `status`, `service`, `version`, `api_version`, `git_sha`, `timestamp`, `debug`, `counters`, `latencies`, `gauges`, `compile_cache`, `sessions`, `gap_healer`, `notes` |
| POST | `/run` | public (free gates optional) | `RUN_SCHEMA` | Success: `status`, `plots[]`, `series{}`, `plot_meta{}`, `events[]`, `drawings[]`, `alerts[]`, `inputs[]`, `script_id`, `run_id`, `count`, `mode`, `data_source`, `overlay`, `script_name`, `logs[]`, `profile`, `meta{}`; optional `alert_conditions`, `timed_out`, `window`, `auto_backend`, `compile_*`, `alert_forward`. Error: `status:"error"`, `code`, `message`, optional `error_kind`/`error_type`/`error_bar`/`timed_out`/`logs`/`profile`/`meta` |
| POST | `/run/batch` | public (free gates optional) | `RUN_BATCH_SCHEMA` | `status:"success"|"partial"`, `results[]`, `count`, `ok`, `data_source`; max 8 scripts |
| POST | `/optimize` | public (free gates optional) | `OPTIMIZE_SCHEMA` | `StudyResult.to_dict()` + `code`/`message` on error; 400 for user-input codes (`NOT_A_STRATEGY`, `TOO_MANY_RUNS`, `GRID_TOO_LARGE`, `EMPTY_SPACE`, `NO_DATA`, `INVALID_*`), 500 `OPTIMIZE_ERROR` |
| POST | `/compile/prewarm` | public (free gates optional) | `{scripts?: [str|{script}], force?: bool}` (manual, not schema-validated; cap 16) | `status:"success"`, `prewarm_ms`, prewarm counters; 500 `PREWARM_ERROR` |
| WS | `/ws/run` | public | Frames `{type:"run", id?, script, data, ...RUN optional fields}`; `{type:"ping"}` | `{type:"result", id?, ...run success envelope}`; `{type:"error", id?, message, code?, status}`; `{type:"pong", id?}`. JSON text frames |

#### Live evaluation sessions — 8 rules (HTTP)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| POST | `/session` | public (free gates optional) | `SESSION_CREATE_SCHEMA`; `mode` must be `interpret` | Session envelope (§1.3) + `sessions` stats; 400 `NO_SCRIPT`/`NO_DATA`/`MODE_UNSUPPORTED`/`SESSION_CREATE_FAILED`; 503 `SESSIONS_FULL` |
| GET | `/session/<id>` | public | — | `status:"success"`, `session_id`, `bars`, `idle_seconds`, `ttl_seconds`; 404 `NO_SESSION` |
| GET | `/session/<id>/tail?since_count=N` | public | query `since_count` (default 0) | `status:"success"`, `count`, `closed_upto`, `tail[]` (max 5,000 bars); 404 |
| POST | `/session/<id>/tick` | public (free rate limit) | `SESSION_TICK_SCHEMA` | Session or delta envelope + `session_id`; 400 `NO_BAR`/`SESSION_TICK_FAILED`; 404 |
| POST | `/session/<id>/append` | public (free rate limit) | `SESSION_APPEND_SCHEMA` | Session or delta envelope + `session_id`, `appended`; 400 `NO_BARS`/`SESSION_APPEND_FAILED`; 404 |
| DELETE | `/session/<id>` | public | — | `status:"success"`, `session_id`, `released:true`; 404 |
| POST | `/data/session` | key | `DATA_SESSION_CREATE_SCHEMA` | Session envelope + `cache:"hit"`, `data{key,count,newest}`; 409 `DATA_MISS` `{status:"miss", code, key, have, need}`; 400/503 |
| POST | `/data/session/<id>/tick` | key | `DATA_SESSION_TICK_SCHEMA` | Session/delta envelope + `appended`, `forming`, `unchanged`, `stale`; 409 `SESSION_KEY_MISMATCH` |

#### Live subscription plane — 1 rule (WS)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| WS | `/ws/live` | key (handshake `Bearer`/`ApiKey`/`?api_key=` or first `auth` frame) | `{type:"auth", payload:{token}}`; `{type:"subscribe", id, payload:{kind:"series"|"script", meta{exchange,market,symbol,interval,history_bars?}, script?, inputs?, libraries?, mode?}}`; `{type:"resume"|"repair", id}`; `{type:"unsubscribe", id}`; `{type:"ping"}` | `auth.ok`; `status` (`datafeed-loading`, `idle`); `full`; `delta`; `close`; `pong`; `error` (`UNAUTHORIZED`, `RATE_LIMITED`, `BAD_JSON`, `BAD_SUBSCRIBE`, `SESSION_GONE`, …). One socket multiplexes N subscriptions; optional AXB1 binary encoding when `PYNE_AXB1_ENABLED=1` |

#### Auth — 3 rules (HTTP)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| POST | `/auth/create_key` | admin | `CREATE_KEY_SCHEMA` | `status:"success"`, `api_key` (shown once), `key_id`, `tier`, `message`; 403 `FORBIDDEN`; 400 `INVALID_TIER` |
| GET | `/auth/usage` | key | — | `status:"success"`, `key_id`, `tier`, `usage{calls_used, calls_limit, calls_remaining, last_used, created_at}` |
| POST | `/auth/validate` | public + auth rate limit | `VALIDATE_KEY_SCHEMA` | `status:"success"`, `key_id`, `tier`, `active`, `rate_limited`, `tier_info{tier,calls_used,calls_limit,calls_remaining,reset_at}`; 401 `INVALID_KEY`; 429 |

#### Engine-owned series data plane — 5 rules (HTTP)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| GET | `/data/series?exchange&market&symbol&interval` | key | query key fields | `status:"success"`, `key`, `count`, `oldest`, `newest`, `updated_at`; unknown series → count 0, null bounds |
| DELETE | `/data/series?...` | key | query key fields | `status:"success"`, `key`, `removed`, `sessions_dropped` |
| GET | `/data/series/bars?...&limit` | key | `limit` 1..100000 (default 10000) | `status:"success"`, `key`, `count`, `bars[]` ascending |
| POST | `/data/series/provide` | key | `DATA_SERIES_PROVIDE_SCHEMA` | `status:"success"`, `key`, `added`, `updated`, `count`, `newest`; 413 `BATCH_TOO_LARGE` (>5000) |
| POST | `/data/series/fetch` | key | `DATA_SERIES_FETCH_SCHEMA` | `status:"success"`, `key`, `fetched`, `count`, `oldest`, `newest`; 502/503 provider errors |

#### Datafeed gateway — 6 rules (5 HTTP + 1 WS)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| GET | `/datafeed/ohlcv?exchange&symbol&timeframe&since&limit&period&cred` | optional key | query | Array of bars `{time,open,high,low,close,volume}` (unix seconds); 400 missing exchange/symbol; 502 fetch failed; 503 CCXT missing |
| GET | `/datafeed/markets?exchange&cred` | optional key | query | Array `{symbol,base,quote,active}`; 400/502/503 |
| POST | `/datafeed/session` | key | `{exchange, credentialId?, apiKey?, secret?, password?, uid?}` | `204` empty; 400 missing exchange; 404 no credentials |
| DELETE | `/datafeed/session?exchange|cred` | key | query | `204` empty; 400 missing |
| GET | `/datafeed/health` | public | — | `status:"ok"`, `ccxt`, `exchanges[]`, `active_sessions[]`, optional `ccxt_exchanges[]` |
| WS | `/datafeed/watch?exchange&symbol&timeframe&cred` | none (anonymous; env credentials) | no client frames | Server pushes one JSON bar per message; REST poll fallback when CCXT Pro is unavailable. Bound credentials require the REST `POST /datafeed/session` with a key; this WS route does not apply `optional_api_key` |

#### Preview and quick backtest — 3 rules (HTTP)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| POST | `/preview/chart` | key + usage | `PREVIEW_CHART_SCHEMA` | `status:"success"`, `chart` (base64 PNG), `meta{type,bars,last_value,first_value,change,change_pct,rendered_at}`, `tier_info`; 400 `NO_DATA`/`NO_CLOSE_DATA`; 500 `RENDER_ERROR` |
| POST | `/preview/indicator` | key + usage | `PREVIEW_INDICATOR_SCHEMA` | `status:"success"`, `chart`, `meta{expression,…}`, `tier_info` |
| POST | `/backtest/quick` | key + usage | `BACKTEST_QUICK_SCHEMA` | `status:"success"`, `result{equity_curve,trades,summary,equity_chart}`, `tier_info`, `meta{bars,initial_capital,completed_at}`; 400 `NO_SCRIPT`/`NO_DATA`; 500 `BACKTEST_ERROR` |

#### LSP HTTP bridge — 5 rules (4 handlers)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| POST | `/lsp/completion` | public + LSP rate limit + 256 KiB cap | `{source|text, line, character}` | `status:"success"`, `items[{label,detail,documentation,insertText,insertTextFormat,kind}]` (max 120), `isIncomplete`, `source:"lsp"` |
| POST | `/lsp/hover` | same | `{source|text, line, character}` | `status:"success"`, `hover{contents,range?}|null`, `source:"lsp"` |
| POST | `/lsp/diagnostics` | same | `{source|text}` | `status:"success"`, `ok`, `diagnostics[{line,character,endLine,endCharacter,message,severity,code,source}]`, `source:"lsp"` |
| POST | `/lsp/preevaluate` | same | same as diagnostics | Alias of `/lsp/diagnostics` |
| POST | `/lsp/convert` | same | `{source|text}` | `status:"success"`, `source`, `from_version`, `to_version`, `changed` |

#### Git OAuth device flow — 2 rules (HTTP)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| POST | `/api/git/oauth/device/start` | public | `{provider?: "github"|"gitlab", clientId?, scope?}` | `status:"success"` + device-flow fields; 400 `NO_CLIENT_ID`; 502 `OAUTH_UPSTREAM` |
| POST | `/api/git/oauth/device/poll` | public | `{provider?, clientId?, device_code|deviceCode}` | Poll result (`status`, token/error fields); 400 `BAD_REQUEST`/`NO_CLIENT_ID`; 502 `OAUTH_UPSTREAM` |

#### Hosted runner — 8 rules (HTTP; off unless `PYNE_RUNNER`)

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| GET | `/scripts` | runner | — | `status:"success"`, `scripts[]`, `count`; `webhook_url` redacted unless admin |
| POST | `/scripts` | runner + admin if configured | `SCRIPT_PUT_SCHEMA` | `201`, `status:"success"`, `script`; 400 `INVALID_SCRIPT`/`WEBHOOK_URL_BLOCKED` |
| GET | `/scripts/<id>` | runner | — | `status:"success"`, `script{…,cron}`; 404 |
| DELETE | `/scripts/<id>` | runner + admin if configured | — | `status:"success"`, `deleted`; 404 |
| GET | `/cron/jobs` | runner | — | `status:"success"`, `jobs[{script, cron}]`, `count` |
| PUT | `/cron/jobs` | runner + admin if configured | `CRON_JOBS_SCHEMA` | `status:"success"`, `updated[{script_id,enabled}]`, `count` |
| POST | `/cron/run` | runner + admin if configured | `CRON_RUN_SCHEMA` | Tick result `{status, jobs[], ok, count}` or `{status:"skipped", reason:"lock_held", jobs:[]}` |
| GET | `/cron/history?script_id&limit` | runner | query | `status:"success"`, `runs[]`, `count`; 400 `INVALID_SCRIPT` |

### 1.3 Shared HTTP contract

- **JSON only.** `Content-Type: application/json`; request bodies parsed with
  `get_json(silent=True)`; a non-object body is rejected by the schema
  validator with `400 INVALID_BODY`.
- **Body cap:** 5 MB (`MAX_CONTENT_LENGTH`), JSON `413 PAYLOAD_TOO_LARGE`.
- **JSON provider:** Flask 3.x `DefaultJSONProvider` (3.1.3 locally),
  `sort_keys=True`.
  Non-finite floats are emitted as bare `NaN`/`Infinity` (not strict JSON).
  This is a parity trap — see §5.
- **Error envelope:** `{"status":"error","code":"…","message":"…"}` for
  validation, auth, 404, 413, 500. Success envelopes vary by route and always
  include `status:"success"` (or `"partial"`/`"miss"` where noted).
- **CORS:** `flask-cors` with an allowlist from `ALLOWED_ORIGINS`; free AXIS
  paths (`/`, `/health`, `/run`, `/session`, `/data`, `/optimize`, `/compile`,
  `/lsp/`, `/ws/`, `/datafeed`) echo any Origin; `OPTIONS` answers `204` with
  `Access-Control-Allow-*` headers. Headers include `X-Api-Key`,
  `X-Admin-Token`, `X-AXIS-Client`, `X-AXIS-Token`.
- **Status codes used:** 200, 201, 204, 400, 401, 403, 404, 409, 413, 429,
  500, 502, 503.
- **Session envelope** (`_session_envelope`): `status`, `session_id`, `plots`,
  `series`, `plot_meta`, `events`, `drawings`, `alerts`, `inputs`, `count`,
  `mode`, `overlay`, `script_name`, `logs`, `times`, `meta{…,inputs,plot_meta}`;
  optional `alert_conditions`, `window`, `delta{base_index,count,tail_len}`.
  Delta envelopes carry only the tail cells; unchanged ticks carry no
  plots/series.

### 1.4 Named request schemas

All are strict: unknown fields are rejected (`400 UNKNOWN_FIELDS`), optional
`null` is treated as the default, and types are checked (`400 INVALID_FIELD`).
`(type, required, default)` as declared in `backend/middleware/schemas.py` and
`backend/api/runner.py`.

| Schema | Fields |
|---|---|
| `RUN_SCHEMA` | `script:str!`, `data:list!`, `symbol:str="CHART"`, `data_source:str=""`, `data_options:dict={}`, `mode:str="auto"`, `inputs:dict={}`, `profiler:bool=false`, `webhook_url:str=""`, `forward_alerts:bool=true`, `alert_last_bar:bool=true`, `alert_batch:bool=true`, `libraries:list=[]`, `timeout_seconds:float|null`, `from_bar:int|null`, `to_bar:int|null`, `timeframe:str=""` |
| `SESSION_CREATE_SCHEMA` | `script:str!`, `data:list!`, `symbol:str="CHART"`, `inputs:dict={}`, `profiler:bool=false`, `libraries:list=[]`, `mode:str="interpret"` |
| `SESSION_TICK_SCHEMA` | `bar:dict!`, `from_bar:int|null`, `to_bar:int|null`, `delta:bool=false` |
| `SESSION_APPEND_SCHEMA` | `bars:list!`, `realtime_ticks:int=1`, `from_bar:int|null`, `to_bar:int|null`, `delta:bool=false` |
| `DATA_SERIES_KEY_FIELDS` | `exchange:str!`, `market:str="spot"`, `symbol:str!`, `interval:str!` |
| `DATA_SERIES_PROVIDE_SCHEMA` | key fields + `bars:list!`, `source:str="axis-local"` |
| `DATA_SERIES_FETCH_SCHEMA` | key fields + `history_bars:int=5000` |
| `DATA_SESSION_CREATE_SCHEMA` | key fields + `history_bars:int=5000`, `script:str!`, `inputs:dict={}`, `libraries:list=[]`, `profiler:bool=false`, `mode:str="interpret"` |
| `DATA_SESSION_TICK_SCHEMA` | `exchange:str!`, `symbol:str!`, `delta:bool=false` |
| `RUN_BATCH_SCHEMA` | `scripts:list!`, `data:list!`, `symbol:str="CHART"`, `data_source:str=""`, `data_options:dict={}`, `mode:str="auto"`, `profiler:bool=false`, `webhook_url:str=""`, `forward_alerts:bool=true`, `alert_last_bar:bool=true`, `alert_batch:bool=true`, `libraries:list=[]`, `timeout_seconds:float|null`; max 8 scripts |
| `OPTIMIZE_SCHEMA` | `script:str!`, `data:list!`, `space:dict!`, `n_trials:int=30`, `sampler:str="auto"`, `objective:str="composite"`, `validation:dict={}`, `min_trades:int=5`, `seed:int|null`, `symbol:str="CHART"`, `oos_every_trial:bool=true`, `libraries:list=[]`, `fixed_inputs:dict={}` |
| `PREVIEW_CHART_SCHEMA` | `script:str=""`, `data:dict={}`, `options:dict={}` |
| `PREVIEW_INDICATOR_SCHEMA` | `expression:str=""`, `data:dict={}`, `options:dict={}` |
| `BACKTEST_QUICK_SCHEMA` | `script:str=""`, `data:dict={}`, `initial_capital:float=10000.0`, `mock_data:bool=false`, `mock_bars:int=252` |
| `CREATE_KEY_SCHEMA` | `tier:str="hobby"` |
| `VALIDATE_KEY_SCHEMA` | `api_key:str!` |
| `SCRIPT_PUT_SCHEMA` | `id:str!`, `script:str!`, `name:str=""`, `symbol:str="BTCUSDT"`, `timeframe:str="1d"`, `mode:str="auto"`, `enabled:bool=true`, `data_source:str="mock"`, `data_options:dict={}`, `period:str="6mo"`, `max_bars:int=5000`, `webhook_url:str=""`, `forward_alerts:bool=true`, `alert_last_bar:bool=true`, `alert_batch:bool=true`, `inputs:dict={}`, `libraries:list=[]` |
| `CRON_JOBS_SCHEMA` | `jobs:list!` |
| `CRON_RUN_SCHEMA` | `force:bool=false`, `script_id:str=""` |

Manual (not in the schema validator): datafeed session body, LSP bodies
(`source|text`, `line`, `character`), OAuth bodies, and `/compile/prewarm`.

### 1.5 Auth and session middleware

**API keys** (`backend/middleware/auth.py`):

- Extraction: `Authorization: Bearer <key>` or `ApiKey <key>`; query
  `?api_key=` only when `ALLOW_API_KEY_QUERY=1`.
- Hashing: PBKDF2-HMAC-SHA256, 100,000 iterations, static salt
  `b"pynescript-api-key-store"`; new keys use a `pyn_v2_` prefix and a SHA-256
  fingerprint for fast invalid-key rejection; raw keys are never stored.
- Tiers: `free` (0 = unlimited), `hobby` 5,000/month, `pro` 50,000,
  `team` 200,000, `enterprise` unlimited. `calls_limit=0` means unlimited.
- Backends via `STORE_BACKEND`: `json` (default), `sqlite` (WAL; prod default on
  `/data/api_keys.db`), `redis` (multi-replica).
- Decorators: `require_api_key` (401 `UNAUTHORIZED`, 429 `RATE_LIMITED`),
  `optional_api_key`, `track_usage` (increments after success),
  `require_admin_token` (fail-closed: unset `ADMIN_TOKEN` → 403; constant-time
  compare).
- Free-tier guards (`FREE_TIER_LIMITS=1`; off by default): 5,000 bars, 256 KiB
  script, 4 concurrent runs, 60 req/60 s per IP, chart/mock/none data sources
  only; advisory AXIS trusted-client bypass via `Origin`/`X-AXIS-Client`
  (optionally gated by `AXIS_TRUST_TOKEN`). Not authentication.
- LSP has its own rate limit; auth validation has its own rate limit.

**Sessions** (`backend/middleware/sessions.py`):

- In-process registry, **single gunicorn worker by design**; TTL 900 s, max 64,
  sweep every 30 s; 503 `SESSIONS_FULL` at capacity.
- Journal: best-effort SQLite (`PYNE_SESSION_DB`; else `/data/sessions.db` when
  `/data` exists; else memory-only) records create/tick/append/binding; a
  restart rebuilds by replaying the same bars. Rebuild is a **rebase**, not a
  byte-identical resume: stateful strategy fills may differ exactly as if the
  client recreated the session.
- Shared-session pooling by content fingerprint (tabs attach/detach); refcount
  per pooled id; idle TTL still applies.
- Data sessions bind a session to a stored `SeriesKey` and advance via
  `sync_session` (re-tick the tail in place, append closed bars, then the
  forming bar); `delta` responses carry only the changed tail.

### 1.6 Runner and scheduler

`backend/runner/`; off by default.

- Switches: `PYNE_RUNNER=1` enables the HTTP registry; `PYNE_RUNNER_SCHEDULER=1`
  enables the in-process poll loop. Poll default 60 s (floor 5 s); worker pool
  default 2 (1..16).
- Store: `PYNE_RUNNER_STORE_BACKEND=sqlite` (default, `PYNE_RUNNER_DB`, usually
  `/data/runner.db`) or `redis` (`REDIS_URL`). Tables: `scripts`, `cron_state`,
  `run_history`.
- Tick: one global lock (SQLite flock or Redis `SET NX`), so multi-worker/
  multi-replica ticks do not double-run. Per job: timeframe due gate
  (`last_bar_time + interval`), exponential backoff 60 s → 30 min on fetch/run
  failure, run history append, alert forwarding.
- Evaluation: `Runtime.run(..., timeout_seconds=25.0)`; fetch via
  `pynescript.util.data.get_provider` (`mock`, `ccxt`, `alphavantage`, …).
- API: 8 rules in §1.2; writes require admin when `ADMIN_TOKEN` is set;
  unauthenticated reads redact `webhook_url`.

### 1.7 Datastore

| Store | Path / backend | Schema / notes |
|---|---|---|
| Series | `PYNE_DATA_DIR` (default `data/`) + `ohlcv.sqlite3`; WAL, `synchronous=NORMAL` | `series(key PK, exchange, market, symbol, interval, count, oldest, newest, updated_at, source)`; `bars(key, time, open, high, low, close, volume, PK(key,time)) WITHOUT ROWID` |
| Series key | canonical `exchange|market|SYMBOL|interval` | market aliases: `linear/usdt-m/usdm/futures` → `swap`; `inverse/coin-m/coinm/delivery` → `future`; interval `^([1-9][0-9]{0,4})([smhdwM])$` |
| Series caps | — | provide ≤5,000/request; history ≤100,000; window ≤100,000 (default 10,000); retention ≤200,000/series |
| Session journal | `PYNE_SESSION_DB`; else `/data/sessions.db` when `/data` exists; else memory-only | `sessions(id PK, script, symbol, inputs, libraries, profiler, binding, bar_count, updated_at)`; `session_bars(session_id, seq, bar)` |
| API keys | `STORE_BACKEND=json|sqlite|redis` | hash-only; SQLite WAL; Redis hashes |
| Runner | SQLite or Redis | `scripts`, `cron_state`, `run_history` |
| Gap healer | in-process | sweeps recent series every 60 s, fills up to 1 page into the widest hole, max 4 series/sweep; env knobs `PYNE_GAP_HEAL`, `PYNE_GAP_SWEEP_S`, `PYNE_GAP_HEAL_MAX_SERIES`, `PYNE_GAP_HEAL_MAX_PAGES`, `PYNE_GAP_ACTIVE_S` |

### 1.8 Datafeed and external feed

- **Gateway** (`backend/api/datafeed.py`, `backend/datafeed_app.py`): a separate
  Flask process (`GUNICORN_APP=backend.datafeed_app:app`, host port 5004 →
  container 8080). RAM-only credential sessions keyed by `(api_key owner,
  exchange|credentialId)`; anonymous reads may use operator env credentials but
  never another caller's bound session. CCXT REST (`fetch_ohlcv`,
  `fetch_markets`) and CCXT Pro WS (`watch_ohlcv`) with a REST poll fallback
  every 1 s. Health reports whether `ccxt` is importable.
- **External feed** (`backend/data/external_feed.py`): when
  `PYNE_FEED_SOURCE=external`, the engine is fed by the AXIS CF Worker
  (`PYNE_FEED_URL`, optional `PYNE_FEED_API_KEY`, poll `PYNE_FEED_POLL_S=1.0`).
  Wire: `GET /api/feed?feed=<key>` snapshot and
  `GET /api/feed/delta?feed=<key>&after=<seq>`; `delta_gone`/410 → resync.
  Bars land in the same `SeriesStore`; `swap`/`future` map to `linear`,
  `inverse` passes through. A broken feed falls back to CCXT for fetches, never
  silently mixes sources.

### 1.9 Non-engine surfaces

- **Preview/backtest** (`backend/services/`): matplotlib `Agg` renders PNG →
  base64; quick backtest parses the script and runs a simplified engine over
  supplied or mock OHLCV. No Zig equivalent for matplotlib.
- **LSP bridge** (`backend/api/lsp_http.py`): wraps `pygls`/`lsprotocol`
  completion, hover, lint diagnostics, and v6 conversion; 256 KiB source cap.
- **Git OAuth** (`backend/api/git_oauth.py`): GitHub/GitLab device flow proxy;
  outbound HTTPS; no local state.
- **Alerts** (`backend/alert_forwarder.py`): outbound webhook POSTs with SSRF
  policy (http/https only; loopback/private/link-local/metadata blocked unless
  `ALERT_WEBHOOK_ALLOW_PRIVATE=1`); per-request or `ALERT_WEBHOOK_URL`.
- **Stats/health**: in-process counters/latencies/gauges; reset on worker
  restart; `/stats` is explicitly non-durable.

## 2. Scope options

| Option | What it means | Pros | Cons | Verdict |
|---|---|---|---|---|
| **A. Full port** | All 49 rules + gateway root + runner + datafeed + preview/backtest + LSP + OAuth in Zig | One runtime, one deploy, no Python in serving path | matplotlib, pygls, CCXT have no Zig equivalents; large dependency/port surface; delays the execution plane; LSP is explicitly out of scope in `PLAN.md`; high parity risk | Not first |
| **B. Thin Zig engine service** | Zig owns the execution plane and preserves the Python API contract; Python keeps non-engine surfaces as sidecars behind one origin | Contract preserved (AXIS unchanged); smallest dependency surface; Python remains oracle and rollback; engine gets Zig's runtime; can grow into A | Two runtimes during transition; reverse-proxy path split; shared key/series DB; runner stays Python until phase 6 | **Recommended** |
| **C. Zig engine behind Python** | Python remains the only HTTP service; Zig engine is linked (C ABI) or spawned per run | Lowest contract risk; fastest to first value; no HTTP/WS port | Python stays in the serving path; FFI/ownership and process overhead; does not satisfy "Zig-backed service" fully | Fallback if B's HTTP parity stalls |
| **D. Zig core only** | Port core + sessions; drop preview/backtest/LSP/OAuth/datafeed/runner or move them elsewhere | Smallest scope | Breaks AXIS features; needs product/owner sign-off; not a port | Only with explicit product decision |

**Recommended split (Option B):**

- **Zig service — 25 rules:** core/health/run 8, sessions 8, `/ws/live` 1,
  auth 3, data series 5.
- **Python sidecars — 24 rules:** datafeed 6 (already a separate process),
  preview/backtest 3, LSP 5, Git OAuth 2, runner 8.
- **One public origin:** reverse proxy routes `/datafeed/*` to the datafeed
  process, `/preview/*`, `/backtest/*`, `/lsp/*`, `/api/git/*`, `/scripts`,
  `/cron/*` to the Python API, everything else to the Zig service. The public
  paths and payloads do not change.
- **Shared stores:** API keys and series data are shared SQLite files with the
  same schema and PBKDF2 parameters, so existing keys and series survive the
  cutover. The session journal stays Zig-owned after phase 4.
- **Runner:** stays on the Python engine until phase 6; it can call the Zig
  `/run` over loopback (or keep the Python `Runtime`) while both are live. This
  is a documented transition state, not a silent divergence.

## 3. Recommended approach

**Contract-first, engine-second, sidecars-last.**

1. Freeze the wire contract as data before writing a server: one golden corpus
   per route, captured from the Python app via Flask's in-process test client
   (no sockets). Normalize only volatile fields (timestamps, ids, latencies,
   `git_sha`, idle seconds).
2. Build the Zig service as a deep module: a small `handleRequest`/`handleFrame`
   interface with the HTTP/WS socket loop as a thin adapter. This lets the
   parity harness call the service in-process, with no network in tests.
3. Port the execution plane first (auth → run → sessions → data), because that
   is where the Zig engine already has value and where the Python service is
   most constrained (single worker, in-process sessions).
4. Keep the Python service running as the oracle and rollback. Cut over by
   reverse-proxy path split, then shadow traffic, then flip.
5. Port a sidecar only when its Zig replacement is cheaper than keeping Python:
   runner is a candidate; matplotlib, pygls, and CCXT are not near-term.

## 4. Phases and gates

Every phase ends with the repo gate (`./scripts/verify.sh`, `zig fmt --check .`,
`zig build test`, ReleaseSafe test where the phase adds Zig code) and the
contract gate below. **No phase may add a dependency without an owner decision.**
Tests never open a network socket: the Python oracle uses Flask's
`app.test_client()`; the Zig service exposes an in-process `handleRequest`
entry point; WS tests use an in-memory frame pipe; external feeds/CCXT/Redis/
clocks are injected fakes. A socket-level smoke test, if needed, uses
`socketpair` (local IPC), not a network address.

### Phase 0 — Contract freeze and parity harness (no Zig endpoints)

**Status: Complete (2026-12-09).** Phase 0a–0e are Done; HEAD is `efa4cf0`
(signed). Phases 1–7 remain pending owner go.

No Zig endpoints. One card: capture and freeze the contract, then wire the
harness every later phase reuses.

**Evidence:**

- **Contract corpus:** 126 cases; 50/50 route rules (49 main-app + datafeed
  root); 3/3 WebSocket routes with 40 frames.
- **Coverage:** 23/23 Zig-owned HTTP, 13/13 phase-0d sidecar, 11/11 phase-0e
  (8 runner + 3 preview/backtest).
- **Determinism:** capture twice byte-identical; `contract_check.py --oracle
  --twice` exit 0, replay 126/126, twice identical.
- **Zig gate:** `./scripts/verify.sh` exit 0 (4 passed, 2 skipped); no `src/`
  or build changes.
- **Fake upstreams:** in-process WS transport (no sockets), Git OAuth
  `_post_form`, datafeed `_make_provider`, provider resolver shim; documented
  in `tests/contract/README.md`.
- **Normalization:** rules-v5 (counts, PNG, timestamps, ids); `message`
  best-effort; `status`/`code` exact.
- **Optional deps:** matplotlib 3.11.0 for preview; runner uses temp SQLite,
  scheduler off.
- **Commit:** `efa4cf0` (signed).

#### Phase 0 — kickoff deliverables

1. **Contract corpus** — capture the Python oracle through Flask's in-process
   `app.test_client()` for all 49 main-app rules (46 HTTP + 3 WS) plus the
   standalone datafeed root. Deterministic fixtures only: fixed bars, fixed
   scripts, fixed clock, fixed keys; normalize only the volatile fields listed
   in §3. Capture WS transcripts for `/ws/run`, `/ws/live`, `/datafeed/watch`
   (subscribe → status → full → delta → close; auth failure; ping/pong;
   malformed frame).
2. **Frozen request/response schemas** — every schema in §1.4 plus the shared
   envelope and error codes, encoded machine-readably (JSON Schema or the
   repo's fixture format).
3. **Route/method table** — the §1.2 inventory as data: method, path, auth
   class, request schema, response shape, and owning service (Zig or Python
   sidecar).
4. **Auth/session fixtures** — Python-created keys (`pyn_v2_` and legacy), the
   SQLite key store, session create/tick/append/tail transcripts, and the admin
   fail-closed cases.
5. **No-network harness skeleton** — the corpus runner: no sockets, injected
   clock/keys/bars, semantic JSON diff and WS frame-sequence diff; a
   socket-level smoke test, if any, uses `socketpair` only.
6. **Gate** — the corpus runs green against the Python oracle (two consecutive
   runs match after normalization) and is checked in under `tests/contract/`;
   `./scripts/verify.sh` is green; no Zig endpoints and no source/build edits.

### Phase 1 — Zig HTTP/WS skeleton and shared middleware

- **Endpoints:** `GET /`, `GET /health`, `GET /stats` (shape only),
  `404`/`413`/`500` handlers, `OPTIONS`/CORS, and a WS upgrade handshake smoke.
- **Schemas:** health/stats/error envelopes; CORS header matrix.
- **Parity tests:** status, headers, and semantic JSON equality against the
  Python oracle; 5 MB body cap; unknown path → JSON 404; unsupported method;
  CORS allowlist and free-path echo.
- **Gate:** parity green for the above; WS handshake accepted/rejected with the
  same status/headers; no network; no new dependencies.

### Phase 2 — Auth and key store

**Status: Complete (2026-12-10).** Phase 2a–2d are Done; HEAD is `2ec454b`
(signed). Phases 3–7 remain pending owner go.

- **Endpoints:** `POST /auth/create_key`, `GET /auth/usage`,
  `POST /auth/validate`; auth guards on every protected route (401/403/429).
- **Schemas:** `CREATE_KEY_SCHEMA`, `VALIDATE_KEY_SCHEMA`, `tier_info`; error
  envelopes for `UNAUTHORIZED`, `FORBIDDEN`, `RATE_LIMITED`, `INVALID_KEY`,
  `INVALID_TIER`.
- **Parity tests:** validate existing Python-created keys from the same SQLite
  store; PBKDF2 vectors (100k, static salt, `pyn_v2_`/legacy paths); create →
  validate → usage round-trip; admin fail-closed (unset token, wrong token,
  constant-time path); monthly quota; auth rate limit; key redaction in logs.
- **Gate:** existing keys keep working; new keys are readable by the Python
  sidecars; no secret appears in a response or log; no network.

**Evidence:**

- **SQLite:** 3.55.0 vendored (`backend/vendor/sqlite/`); the published
  SHA3-256 and the computed SHA-256 are recorded in
  `backend/vendor/sqlite/README.md`; compiled into `pyne-backend` and the DB
  tests only; the engine stays libc-free.
- **DB layer:** `backend/db.zig` wraps open/exec/prepare/bind/step/column/
  finalize with WAL + `synchronous=NORMAL` and code+message diagnostics; the
  `api_keys` schema is Python-exact.
- **Key store:** `backend/key_store.zig` uses PBKDF2-HMAC-SHA256 (salt
  `pynescript-api-key-store`, 100k iterations, `v2:` hex), a SHA-256
  fingerprint fast path, `pyn_v2_` keys (URL-safe base64 of 32 bytes), a
  12-hex `key_id`, tiers free 0 / hobby 5,000 / pro 50,000 / team 200,000 /
  enterprise 0, and a legacy `pyn_` fallback; a Python-created SQLite fixture
  validates in Zig.
- **Auth routes:** `backend/auth.zig` serves `POST /auth/create_key`
  (constant-time admin, 403 fail-closed, `INVALID_TIER`), `GET /auth/usage`
  (Bearer/ApiKey, 401, 429 + `tier_info`), and `POST /auth/validate`
  (401 `INVALID_KEY`, `active`/`rate_limited`/`tier_info`); 11 auth corpus
  cases replayed.
- **Rate limiter:** `backend/rate_limit.zig` is a per-IP sliding window on
  `/auth/validate` only — 30/60 s default, env overrides, `<= 0` disables,
  `X-Real-IP` > rightmost `X-Forwarded-For` > peer, exact 429 before body
  parsing, 10k bound, fail-open on OOM.
- **Gates:** 370/370 tests in debug and ReleaseSafe; `./scripts/verify.sh`
  exit 0; commits `6796d339`, `bb62aa4`, `5697da6`, `2ec454b` (all signed).
- **Deliberate divergences:** unlimited `calls_remaining` is JSON `null`
  (owner decision 5 boundary normalization; the corpus maps it to `<inf>`);
  auth routes return `503 SERVICE_UNAVAILABLE` when the key store is absent
  (fail-closed; Zig-only).
- **Not in phase 2:** per-IP limiter on `create_key` (matches the oracle:
  admin-gated only); Redis key store (Python sidecar decision).

### Phase 3 — Core run plane

**Status: phase 3 complete — 3a (2026-12-12); 3c + 3b + 3e + 3d + closeout (2026-12-16).**
`POST /run` interpret is fully wired: schema validation (3a-1) plus guard
ordering, mode dispatch, engine evaluation, plot packaging and the frozen
`run.schema.json` envelope (3a-2). Both frozen `/run` corpus cases replay
(`post_run_unknown_fields` as the exact 400, `post_run_interpret`
end-to-end against the frozen expected JSON with the rules-v5 volatile
placeholders).

- **Endpoints:** `POST /run`, `POST /run/batch`, `POST /optimize`,
  `POST /compile/prewarm`, `WS /ws/run`.
- **Schemas:** `RUN_SCHEMA`, `RUN_BATCH_SCHEMA`, `OPTIMIZE_SCHEMA`; windowing
  (`from_bar`/`to_bar`); error-code mapping (`NO_SCRIPT`, `NO_DATA`,
  `INVALID_BODY`, `UNKNOWN_FIELDS`, `EXECUTION_ERROR`, `INLINE_KEYS_NOT_ALLOWED`,
  `WEBHOOK_URL_BLOCKED`, `DATA_SOURCE_ERROR`, `OPTIMIZE_ERROR`).
- **Parity tests:** the golden corpus across modes (`interpret`, `compile`,
  `auto`), script sizes, bar counts, inputs, libraries, profiler on/off,
  windows, and error scripts; compare status, code, and every stable field.
  Engine values are already pinned by the 942/942 engine parity; this phase
  pins the envelope and validation behavior. WS `run` frames must equal the
  REST result envelope.
- **Gate:** all ported routes parity green; the cooperative fuel/check budget is
  enforced in the bar loop and IR VM, and an exhausted budget returns `504`
  (the 504 parity test); `/run` p95 within an agreed factor of Python on the
  fixed corpus; no network (mock data only); no alert delivery in tests.

**3a evidence (2026-12-12):**

- **Engine seam:** `src/eval.zig` `PlotRecord` gains the capture fields the
  packer needs (`kind`, `color`, `linewidth`, `style`, via
  `Context.addPlotValueMeta`), and `src/declarations.zig` aligns the `plot`
  title default with PYNE's `_builtin_plot` capture — an omitted `title=`
  records the empty string (the packer turns it into `plot_<index>`), so an
  explicit `title="plot"` is distinguishable again.
- **Run route:** `backend/run.zig::executeRun` — guards in oracle order
  (inline keys → `NO_SCRIPT` → `NO_DATA` → webhook SSRF → data source);
  mode dispatch (`interpret` runs; `compile` answers the oracle's
  no-compiler `EXECUTION_ERROR` with `error_kind=compile`; `auto` falls back
  to interpret with `auto_backend` + `compile_fallback_reason`, inputs short-circuit
  like the oracle); parse diagnostics → `Parse Error` 500 and evaluation
  diagnostics → `EXECUTION_ERROR` `error_kind=runtime` (the engine's
  record-only diagnostics are PYNE's raised exceptions); plot packaging with
  title dedupe, per-kind JSON cells, `plotcandle`/`plotbar` four-slot columns,
  `hline` constant fill and `fill` plot1/plot2 resolution; response windowing
  (`window` meta, windowed `meta.profile`, unsliced `count`); logs/alerts in
  the oracle export shapes; `script_id` = sha256 prefix (pinned by the corpus),
  crypto-random `run_id`; `main.zig` reads `DATAFEED_ALLOW_INLINE_KEYS` /
  `ALERT_WEBHOOK_ALLOW_PRIVATE` into the run config.
- **Deliberate divergences (no frozen case pins them):** `drawings` is always
  `[]` (AXIS overlay export is a later phase); `inputs` is always `[]` and
  overrides are accepted but not applied (the engine records no `input.*`
  declarations); `events` carries the engine's record fields, not the oracle's
  full `StrategyEvent.to_dict` set; `script_name`/`script_type`/`overlay`
  keep the no-declaration defaults; webhook URLs pass shape + literal-IP checks
  only (no DNS: no network in tests, delivery is the sidecar's job);
  `alertcondition` evaluation records (`alert_conditions`) are not exported;
  non-empty `data_source` fails closed with `DATA_SOURCE_ERROR` until the
  datafeed sidecar (phase 6).
- **Gates:** `zig build test` green (68/68 steps; the `/run` test binary alone
  is 33 cases), ReleaseSafe green, `./scripts/verify.sh` exit 0, manifest
  942/942.

**3c evidence (2026-12-16):**

- **Prewarm route:** `backend/prewarm.zig` — manual unvalidated body per the oracle (`scripts` list of strings or `{script}` objects, hard cap 16, silent drops of blank/malformed entries); warm path = parser canary (`//@version=6` indicator probe) + one builtin registration + per-script parse; result keys in oracle order (`has_numba`/`parser_warmed`/`builtins_warmed` true, `disk_cache_enabled` true, `disk_cache_dir` the `/health` shim path, per-call `source_entries`/`ir_entries`, `scripts_ok`/`scripts_failed`/`errors[]` with 240-byte message truncation) plus `status:"success"` + `prewarm_ms` (banker's rounding). Wired in `backend/app.zig` (`handlePrewarm`) and `build.zig` (`backend_prewarm` module + `backend_prewarm_test` target, 72/72 steps).
- **Deliberate divergences (none pinned by the corpus):** no Numba / no compiler tier — prewarm exercises the parse path only, mirroring the oracle's warm deployment view; counters are per-call (the oracle reports process-lifetime cache sizes, normalized to `<count>`); `500 PREWARM_ERROR` is unreachable (parse diagnostics → `scripts_failed`, allocation failure → shared INTERNAL); a truthy non-object body answers the shared 500 INTERNAL (the oracle's Flask answers an HTML 500).
- **Gates:** the frozen `post_compile_prewarm.json` case replays end-to-end with the rules-v5 placeholders; method/preflight matrix, cap/drop semantics, and parse-failure isolation pinned in `tests/backend_prewarm_test.zig` (6 route tests + the module's 7 unit tests, which live in the test file because `zig build test` does not collect inline tests from named modules — root-module files only); `zig build test` green, ReleaseSafe green, `./scripts/verify.sh` exit 0.

**3b evidence (2026-12-16):**

- **Batch route:** `backend/run.zig::executeBatch` — flat `RUN_BATCH_SCHEMA` validation (`parseBatchRequest`, declaration-order precedence, unknown-field rejection of `inputs`/`from_bar`/etc. at the batch level), then the oracle's guard order: `NO_SCRIPTS` ("Provide a non-empty 'scripts' array.") → `TOO_MANY_SCRIPTS` (cap 8) → `NO_DATA` → webhook SSRF → jobs normalization (`normalizeBatchJobs`: string → id `script_{i}`, object requires non-blank `script` else `INVALID_SCRIPT`, id defaults `script_{i}`) → `data_source` fail-closed. There is **no inline-keys guard in batch** (matches the oracle). Each job reuses `executeRun` and the success item is projected to exactly the 12 oracle keys (`id`, `status`, `plots`, `series`, `plot_meta`, `events`, `drawings`, `alerts`, `script_id`, `run_id`, `count`, `mode`); every per-script failure is a sanitized 4-key `EXECUTION_ERROR` item — batch never leaks the single-run codes. Envelope: `status` success|partial, `results[]`, `count`, `ok`, `data_source`. Wired in `backend/app.zig` (`handleBatch`) and `build.zig` (`backend_run_batch_test` target).
- **Deliberate divergences (unpinned by the corpus):** per-script `data_options={}` (batch has no inline-keys path); strict shared-bar validation happens at the batch level only; the free-run bounds env gate (`validate_free_run_bounds`) is unported, matching 3a; a generic `EXECUTION_ERROR` covers only an unparseable per-script run body; no `timed_out`/`alert_forward` keys (no budget, no alert delivery yet).
- **Gates:** both frozen cases replay end-to-end (`post_run_batch.json`, `post_run_batch_no_scripts.json`, rules-v5 placeholders); normalization matrix (string/object/blank/missing-script) and failure-sanitization units pinned in `tests/backend_run_batch_test.zig`; `zig build test` green, ReleaseSafe green, `./scripts/verify.sh` exit 0.

**3e evidence (2026-12-16):**

- **WS run route:** `backend/ws_run.zig::serveRun` — a pure loop over the existing `ws.Transport`: `{type:"ping"}` → pong always carrying `id` (null when omitted); invalid JSON → `BAD_JSON` without `id`; non-object JSON → `BAD_FRAME` without `id`; unknown type → `UNKNOWN_TYPE` with `id`; a missing/falsy type defaults to `run` (Python `str(msg.get("type") or "run")` truthiness, including `str()` rendering for int/float/bool types). A run frame maps through `_ws_envelope_to_payload` (script/data verbatim, the 11 optional fields forwarded only when present and non-null, everything else — `webhook_url`, `id`, `type` — dropped) into `run.parseRunRequest` + `run.executeRun`; the result frame is the REST envelope string-spliced with `type:"result"` + the echoed `id` (no re-serialization); run failures answer the 5-key `{type,id,message,code,status:"error"}` frame. Live wiring: `backend/main.zig` intercepts `GET /ws/run` before the body read, upgrades via `respondWebSocket`, and adapts the returned `*Reader`/`*Writer` to `ws.Transport` (per-frame flush, `HttpWsTransport` vtable). Wired in `build.zig` (`backend_ws_run` module + `backend_ws_run_test` target).
- **Deliberate divergences (unpinned by the corpus):** NaN literal rejection (Zig's JSON parser rejects non-finite number literals the oracle's `json.loads` accepts via Python's `NaN` extension); container-type frames render an approximated Python repr; free-tier gates are unported (matching the REST path); a non-upgrade GET answers 404 where the oracle's Flask answers an HTML 500.
- **Gates:** the frozen 8-frame `ws/run.json` transcript replays over the fake transport (original ids `p1`/`r1`/`e1` substituted for `<id>`, s2c frames compared with rules-v3-ws placeholders); the result frame is proven equal to the REST `/run` envelope + `type`/`id` (volatile `run_id`/`*_ms` present-but-excused); ~12 protocol-pinning tests (id echo incl. integers, key-count assertions, falsy-type defaults, null-optional drop, envelope field filtering) — 15/15 in `tests/backend_ws_run_test.zig`; `zig build test` green, ReleaseSafe green, `./scripts/verify.sh` exit 0.

**3d evidence (2026-12-16):**

- **Optimize route:** `backend/optimize.zig::executeOptimize` — the full `run_study` port: `is_strategy_script` declaration check; search-space parsing (`param_from_mapping` with Python falsy/or-chain semantics, choices, bounds, step) and `clamp_value`/`clamp_params` with banker's rounding; objectives (`net_pnl`/`profit_factor`/`calmar`/`composite` + aliases) with Python-`repr` error text; `ValidationSpec` coercion (`_opt_int`/`_opt_float`) with holdout `.3/200/50/50/0` defaults and the in-sample overfit warning; all three samplers (random; grid with used-key dedupe and the `GRID_TOO_LARGE` cap; TPE with the stable descending rank sort, γ split, 24 EI candidates and KDE density); `events_score.build_strategy_stats` pairing over the engine's `StrategyEventRecord` (order/cancel/risk/exit skipped, entry/close paired with fill prices, close_all snapshots, score-window-after-bookkeeping); the trial loop with the engine-run cap aborting as `TOO_MANY_RUNS`; best selection (max, first-wins, OOS-primary except in-sample); `_optimize_error_http` mapping (400 user codes, 500 `OPTIMIZE_ERROR`); `StudyResult.to_dict()` in the oracle's key order with the `code`/`message` error splice (a fresh `Stringify` per spliced string — one `.write()` of a bare string completes a JSON document). `n_trials` above `MAX_TRIALS` is capped with a warning, matching the oracle (study.py), not rejected. `backend/optimize_rng.zig` is the bit-exact CPython 3.14 MT19937 (`init_by_array` over `abs(seed)` LE words, tempering, `random()` res53, `getrandbits`, `_randbelow` rejection, `randint`/`uniform`/`gauss` with the cached sin half, weighted `choices` via bisect) — seed 7 reproduces the frozen case's params Period 3 then 2. Wired in `backend/app.zig` (`handleOptimize`, with `OptimizeParseResult.deinit` freeing the validation message and parsed bars/libraries) and `build.zig` (`backend_optimize` + `backend_optimize_rng` modules, `backend_optimize_test` target).
- **Deliberate divergences (unpinned by the corpus):** `input.int` returns the default only (no override mechanism — same class as 3a's "inputs accepted but not applied"), so trials evaluate default inputs; the frozen case is insensitive. `randint` spans must fit u32 (CPython is arbitrary-precision; no realistic endpoint space is wider).
- **Gates:** both frozen cases replay end-to-end (`post_optimize.json` 200 with the pinned seed-7 params, `post_optimize_invalid_objective.json` 400 `INVALID_OBJECTIVE`); MT19937 pinned against CPython 3.14.10 (seed 7 across `random`/`randint`/`randrange`/`getrandbits`/`uniform`/`gauss`/`choices` + interleaved, seeds 0/−7/2³⁵+7); route matrix (missing script/data → flat `MISSING_FIELD` schema-first like `/run`, empty data → study `NO_DATA`, `UNKNOWN_FIELDS`, garbage space → `INVALID_SPACE`, unknown sampler → `INVALID_SAMPLER`, indicator script → `NOT_A_STRATEGY`, n_trials cap warning, walk-forward `TOO_MANY_RUNS` at est 1200 > 400); units (`pyRound` banker's, Python `repr`, the declaration check) — 20/20 in `tests/backend_optimize_test.zig`; `zig build test` green, ReleaseSafe green, `./scripts/verify.sh` exit 0.

**3 closeout evidence (2026-12-16):**

- **Cooperative fuel/check budget (§7 decision 6):** `eval.Options.fuel` is the combined bar-iteration + builtin-dispatch budget; the checks sit at the two cooperative points both surfaces share — the `Context` bar loop (`eval.zig::run`) and `dispatch()` — so the interpreter and the IR VM are covered by one hook (`ir.run` delegates to `evalBarsWithOptions`). `EvalError` gains `error.BudgetExhausted`; fuelless call sites (registration, parsing) carry the union member with `unreachable` arms documented as invariants. `null` fuel = unlimited — the entire 942/942 parity suite runs in that mode and is unchanged.
- **HTTP mapping:** `backend/run.zig` derives the budget from `timeout_seconds` (request value, else `PYNE_RUN_TIMEOUT`, default 30 s; capped at `PYNE_RUN_TIMEOUT_MAX`, default 120 s; both envs read in `backend/main.zig` via `envFloat`) at `fuel_per_second` = 10M cooperative checks/second — the documented deterministic proxy for the oracle's wall-clock timeout. Exhaustion answers **504** with `timed_out: true` + `error_kind: "timeout"` (the oracle's timed-out runs are 500 `EXECUTION_ERROR` + `timed_out`; the 504 is the owner-decided Zig divergence). `/run/batch`, `/ws/run` inherit the budget through `executeRun`; optimize trials run unbudgeted (its schema carries no `timeout_seconds`), recorded as future work with the timeout schema.
- **Gates (the 504 parity test):** `tests/backend_run_budget_test.zig` — a run with `timeout_seconds: 1e-9` answers 504 with the full timeout envelope; the same run without `timeout_seconds` succeeds (the 30 s default is inert on the corpus bars); a one-check budget trips `error.BudgetExhausted` identically on both surfaces; null fuel keeps both surfaces at full bar count. `zig build test` green, ReleaseSafe green, `./scripts/verify.sh` exit 0 (the 942/942 parity suite proves the hook's inertness).

**Cross-target portability (2026-12-14):** the backend now builds on every
release target — `x86_64-linux-gnu`, `x86_64-linux-musl` (fully static),
`aarch64-linux-gnu`, `aarch64-linux-musl`, `x86_64-macos`, `aarch64-macos`
and `x86_64-windows-gnu`, all ReleaseSafe. Three std gaps forced one seam
(`backend/osal.zig`) plus two local fixes: `std.c.getrandom` is Linux-only
(macOS gets `arc4random_buf`, Windows `RtlGenRandom`) and
`std.c.clock_gettime` does not compile on Windows (`clockid_t` is void
there; the monotonic clock reads the query performance counter and realtime
reads `GetSystemTimeAsFileTime`). `SQLITE_TRANSIENT` is materialized by
copying its all-ones bit pattern into a typed slot — ARM targets reject
`@ptrFromInt` to misaligned function pointers. On Windows the accept loop
blocks in `accept` (no `poll`/`sigaction` in this Zig release) and the
per-IP auth limiter buckets peers as `"unknown"` until a ws2_32
getpeername shim lands. The engine itself stays libc-free and untouched;
the 942/942 parity gates are unchanged.

### Phase 4 — Sessions and live subscription plane

- **Endpoints:** `POST /session`, `GET /session/<id>`, `GET /session/<id>/tail`,
  `POST /session/<id>/tick`, `POST /session/<id>/append`,
  `DELETE /session/<id>`, `POST /data/session`,
  `POST /data/session/<id>/tick`, `WS /ws/live`.
- **Schemas:** `SESSION_*`, `DATA_SESSION_*`; full vs delta envelopes;
  `SESSION_GONE`, `NO_SESSION`, `SESSIONS_FULL`, `MODE_UNSUPPORTED`,
  `SESSION_KEY_MISMATCH`.
- **Parity tests:** scripted state machines (create → tick ×N → append ×N →
  tail → delete) compared frame-for-frame and envelope-for-envelope; TTL and
  capacity; journal/rebuild after restart (same bars → same plots, documented
  rebase caveat for strategy fills); shared-session pooling; WS multiplexing,
  unsubscribe, resume/repair, auth failure, ping/pong, AXB1 on/off (if in
  scope). No network: fake feed and injected clock.
- **Gate:** state parity green; no session leaks (create/delete loop under
  `std.testing.allocator`); tick remains O(1) on a fixed 20k-bar series;
  rebuild test green.

### Phase 5 — Engine-owned data plane

- **Endpoints:** `GET/DELETE /data/series`, `GET /data/series/bars`,
  `POST /data/series/provide`, `POST /data/series/fetch`; series store, gap
  healer, external feed.
- **Schemas:** `DATA_SERIES_*`; the SQLite schema in §1.7; key
  canonicalization and caps.
- **Parity tests:** feed the same bar fixtures into the Python and Zig stores;
  compare status/bars/provide/fetch/purge and bounds; upsert/duplicate/out-of-
  order/NaN/oversize cases; retention trim; gap healer with a fake clock and
  provider; external-feed snapshot/delta/resync with a fake HTTP client.
- **Gate:** store parity green; the vendored SQLite amalgamation is compiled
  into the Zig binary (no system `libsqlite3`, no third-party package); an
  existing Python-written SQLite file opens with WAL intact and round-trips
  under the same schema; caps enforced; no network; no unbounded growth.

### Phase 6 — Sidecars and cutover

- **Endpoints:** decide and document each remaining route: runner 8, datafeed 6,
  preview/backtest 3, LSP 5, OAuth 2. Default: keep Python; port only the runner
  if it pays.
- **Schemas:** runner schemas and datafeed/LSP/OAuth bodies; sidecar contract
  fixtures.
- **Parity tests:** proxy-level smoke for every public path; sidecar ↔ Zig auth
  and series sharing; runner tick against the Zig `/run`; shadow traffic
  comparison on a recorded corpus.
- **Gate:** every route classified (Zig / Python sidecar / deferred); reverse
  proxy routes correctly; rollback drill (flip back to Python) passes; load/soak
  with sessions and WS; runbook and dashboards updated.

### Phase 7 — Decommission Python (optional, owner decision)

- **Endpoints:** all 49 rules in Zig, including preview/backtest, LSP, OAuth,
  datafeed, runner; the gateway root.
- **Schemas:** the full contract, no sidecar exceptions.
- **Parity tests:** the entire corpus against the final Zig service; no Python
  oracle in the serving path.
- **Gate:** full contract suite green; Python removed from the deploy; owner
  sign-off; release notes.

## 5. Dependencies and blockers

| Area | Need | Zig 0.17.1 status (verified 2026-12-04) | Decision / blocker |
|---|---|---|---|
| HTTP server | HTTP/1.1 request parsing, keep-alive, chunked bodies, 5 MB cap | `std.http.Server` exists (`lib/std/http/Server.zig`); no TLS **server** in std (`std.crypto.tls` has `Client` only) | Terminate TLS at the reverse proxy (nginx/caddy), as today. No blocker for HTTP/1.1. |
| WebSocket | Upgrade handshake, text frames, ping/pong, close, backpressure | `std.http.Server.respondWebSocket` + `writeMessage` exist; no permessage-deflate | Implement the frame loop and close/ping handling; clients must accept no compression. Test with an in-memory pipe. |
| JSON | Parse/serialize, strict unknown-field rejection, Python-compatible numbers | `std.json` exists | **Resolved — semantic JSON parity** (owner decision 2026-12-04): compare parsed JSON, keep `status`/`code` exact, treat `message` as best-effort, and reject/normalize non-finite `NaN`/`Infinity` at the boundary. Add float formatting fixtures (`1.0`, `-0.0`, `1e+20`, large ints). |
| SQLite | Series, session journal, API keys, runner | No SQLite in std | **Resolved — vendored amalgamation** (owner decision 2026-12-04): compile the public-domain SQLite amalgamation (`sqlite3.c`) into the Zig binary; std-only for everything else, libc allowed. Keep WAL and the existing §1.7 schemas for a compatible cutover. |
| Redis | Optional key store and runner store | No Redis in std | Defer; implement a minimal RESP client (GET/SET/HSET/HGETALL/INCR/LPUSH/LTRIM/EXPIRE/SET NX) only if multi-replica is required. |
| Auth crypto | PBKDF2-HMAC-SHA256, HMAC, SHA-256, constant-time compare | `std.crypto.pbkdf2`, `std.crypto.hmac`, `std.crypto.hash.sha2` exist | No blocker. **Must preserve** the static salt `b"pynescript-api-key-store"`, 100k iterations, `pyn_v2_` prefix, and fingerprint lookup, or existing keys break. |
| Time / clock | TTL, idle, backoff, `next_due_at`, timestamps | `std.time` | Inject a clock interface so tests are deterministic; no wall-clock sleeps in tests. |
| Concurrency | One process, many sessions, CPU-bound runs, WS fan-out | `std.Thread`, `std.Thread.Mutex`, `std.Thread.Condition` | **Resolved — cooperative fuel/check hook; process isolation deferred** (owner decision 2026-12-04): the bar loop and IR VM check a fuel budget; the HTTP layer returns `504` when it is exhausted. Single Zig process with a thread pool, single writer; no watchdog or process kill. |
| Memory | Per-run arena, 5 MB bodies, 200k-bar series, N sessions | `std.heap.ArenaAllocator` | Cap concurrent runs and bars (same free-tier caps); leak-check every test. |
| matplotlib | PNG preview/backtest charts | No Zig equivalent | **Blocker for preview/backtest in Zig.** Keep the Python renderer sidecar, or replace it with a Zig rasterizer (large, separate project), or drop the endpoints with product sign-off. |
| LSP | completion/hover/diagnostics/convert | pyne-zig LSP is out of scope (`PLAN.md` §1) | Keep the Python LSP bridge; do not port in this plan. |
| CCXT | REST/Pro exchange datafeed | No Zig CCXT | Keep the existing Python datafeed sidecar (already a separate process); Zig consumes the series store/external feed. Porting per-exchange clients is a separate project. |
| OAuth | GitHub/GitLab device flow | `std.http.Client` exists | Keep Python initially; port later behind an injectable HTTP client (no network in tests). |
| Alerts | Outbound webhook + SSRF policy | `std.http.Client` exists | Keep Python initially or port with the same SSRF rules; tests use a fake poster. |
| Deployment | Image, proxy, health, graceful shutdown, logs | Zig binary; no gunicorn | One Zig process (or a small process group) behind the proxy; single-writer session model; define restart/rollback. |
| Contract quirks | Flask JSON key order, non-finite floats, error text | — | **Resolved — semantic parity** (owner decision 2026-12-04): freeze with fixtures; compare parsed JSON; keep `status`/`code` exact and treat `message` text as best-effort. Non-finite values are rejected/normalized at the boundary. |
| Multi-replica | Sessions are in-process | — | Keep the single-writer constraint or add sticky routing/shared session state; do not silently run multiple Zig replicas with local sessions. |

## 6. Definition of done

The backend phase is done only when **all** of these hold:

1. Every one of the 49 main-app rules (46 HTTP + 3 WS) plus the standalone
   datafeed root is **classified**: ported to Zig, kept as a Python sidecar, or
   explicitly deferred with owner sign-off. No unclassified route.
2. For every ported route, the contract corpus passes against the Python oracle
   with no network: status, headers, stable JSON fields, error codes, and WS
   frame sequences.
3. Existing API keys validate against the Zig service with the same PBKDF2
   parameters and store; create/validate/usage/admin paths are parity-tested.
4. Session parity: create/tick/append/tail/delete, delta envelopes, TTL,
   capacity, journal/rebuild, and data-session binding all pass the scripted
   scenarios; the single-writer constraint is documented and enforced.
5. Data parity: series status/bars/provide/fetch/purge, key canonicalization,
   caps, retention, and gap healer pass; the existing SQLite file either opens
   directly or has a tested migration.
6. Performance: `/run` p95 on the fixed corpus is within the agreed factor of
   Python; session tick remains O(1) on a 20k-bar series; no memory growth over
   a soak run.
7. Ops: `/health` and `/stats` are truthful; graceful shutdown; structured logs
   with no secrets; the reverse proxy path split is documented; a rollback to
   the Python service is rehearsed.
8. `./scripts/verify.sh` is green; `zig fmt --check .`; `zig build test`;
   ReleaseSafe test; no new dependency without an owner decision.
9. Docs updated in the same change: this plan's status, the API contract, a
   runbook, `okf/` per repo rules, and a `GLOSSARY.md` entry for any new term.
10. No public claim of "backend ported" until the owner signs the release.

## 7. Owner decisions (2026-12-04)

The owner approved this plan for implementation on 2026-12-04. Phase 0 may
start on the owner's go; phases 1–7 remain gated by the phase gates below.
These twelve decisions are binding for the backend phase; changing one needs a
new recorded owner decision.

| # | Question | Owner decision | Effect on the plan |
|---|---|---|---|
| 1 | Scope | **Option B — thin Zig engine service + Python sidecars.** Zig owns 25 route rules (core/health/run 8, sessions 8, `/ws/live` 1, auth 3, series 5); Python keeps 24 (datafeed 6, preview/backtest 3, LSP 5, Git OAuth 2, runner 8); one origin via reverse-proxy path split. | §2 is the plan of record. No full port (A), engine-behind-Python (C), or core-only (D). |
| 2 | Sidecar lifetime | **All five Python sidecars initially** — datafeed (CCXT), preview/backtest (matplotlib), LSP (pygls), Git OAuth, runner. Revisit the runner after phase 5. | Phase 6 keeps all five; only the runner is a port candidate, and only after phase 5 data is in. |
| 3 | Dependency policy | **Vendor the SQLite amalgamation** (public-domain `sqlite3.c`) and compile it into the Zig binary; std-only for everything else; libc allowed. Keep WAL and the existing schemas. | No system `libsqlite3`, no third-party Zig SQLite/Redis package. Phase 5 vendors the amalgamation and keeps the §1.7 schemas. |
| 4 | Key compatibility | **Yes** — preserve the PBKDF2 salt `b"pynescript-api-key-store"`, 100,000 iterations, the `pyn_v2_` prefix, and the SQLite schemas, so existing keys and series files keep working. | Phase 2 is a compatibility gate, not a migration. Legacy and `pyn_v2_` keys both validate. |
| 5 | Contract strictness | **Semantic JSON parity.** Keep `status`/`code` exact; `message` is best-effort; reject/normalize non-finite `NaN`/`Infinity` at the boundary. | The corpus compares parsed JSON, not bytes or key order. Non-finite values never cross the Zig boundary. |
| 6 | Timeout | **Cooperative fuel/check hook** in the bar loop and IR VM; the HTTP layer returns `504` when the budget is exhausted; process isolation deferred. | Phase 3 adds the budget hook and the `504` parity test; no watchdog or process-kill design. |
| 7 | Process model | **Single Zig process with a thread pool**, single writer, matching today's gunicorn constraint. | Sessions stay in-process; no multi-replica or sticky-routing work. The single-writer rule is documented and enforced. |
| 8 | TLS | **Terminates at the reverse proxy**; the Zig service speaks HTTP/1.1 on a private port. | No TLS server in Zig; the proxy owns certificates. |
| 9 | Cutover | **Reverse-proxy path split + shadow traffic**, with a rehearsed rollback. | Phase 6 flips paths, not DNS; the rollback drill is a gate. |
| 10 | Runner | **Stays Python until phase 6.** | No runner port in phases 0–5; the runner may call the Zig `/run` over loopback. |
| 11 | Versioning | **Keep** the existing `api_version`/`version` fields and `/health` shape. | Phase 1 health/stats parity includes those fields; no separate backend version. |
| 12 | Release vehicle | **Separate `pyne-backend` binary/image.** | Packaging and release notes target a distinct artifact; `hoox-pyne` keeps the engine image. |

## 8. References

- `pynescript/backend/app.py` — Flask app, route table, health/stats, run,
  sessions, data sessions, optimize, prewarm, batch, auth, WS `/ws/run`.
- `pynescript/backend/api/` — `data_series.py`, `datafeed.py`, `preview.py`,
  `runner.py`, `lsp_http.py`, `git_oauth.py`, `live_ws.py`, `live_push.py`,
  `live_ensure.py`, `feed_manager.py`, `gap_healer.py`.
- `pynescript/backend/middleware/` — `auth.py`, `schemas.py`, `sessions.py`,
  `free_limits.py`, `window.py`, `key_store_sqlite.py`, `key_store_redis.py`.
- `pynescript/backend/runner/` — `scheduler.py`, `store.py`, `store_redis.py`.
- `pynescript/backend/datastore/` — `series.py`, `live.py`, `session_log.py`.
- `pynescript/backend/data/external_feed.py`, `backend/alert_forwarder.py`,
  `backend/services/backtest.py`, `backend/services/chart_renderer.py`,
  `backend/datafeed_app.py`, `backend/runtime.py`.
- `docs/port/PLAN.md` §9 open question 1 (backend deferred after Phase 6);
  `docs/port/JIT-DECISION.md` (IR/VM is the execution engine);
  `docs/port/PARITY.md` (engine parity is the oracle for the run plane).
- `GLOSSARY.md` — **IR/VM**, **Slice**, **Parity manifest**, **Host provider**.

## Changelog

- **2026-12-10** — **phase 2 complete.** Auth and key store done at
  `2ec454b` (signed): SQLite 3.55.0 vendored and compiled into the backend
  only, `backend/db.zig` with the Python-exact `api_keys` schema, the PBKDF2
  key store with legacy fallback, the three auth routes with 11 corpus cases,
  and the per-IP sliding-window limiter on `/auth/validate`; 370/370 tests in
  debug and ReleaseSafe, `./scripts/verify.sh` exit 0. Deliberate divergences:
  unlimited quota is JSON `null` (corpus `<inf>`) and auth routes return 503
  when the key store is absent. Phases 3–7 pending owner go.
- **2026-12-09** — **phase 0 complete.** Contract freeze and parity harness
  done at `efa4cf0` (signed): 126 cases, 50/50 route rules (49 main-app +
  datafeed root), 3/3 WebSocket routes with 40 frames; coverage 23/23
  Zig-owned HTTP + 13/13 phase-0d sidecar + 11/11 phase-0e (8 runner + 3
  preview/backtest); capture twice byte-identical and `contract_check.py
  --oracle --twice` exit 0 (replay 126/126, twice identical); rules-v5
  normalization (`message` best-effort, `status`/`code` exact); fake upstreams
  only (no sockets); `./scripts/verify.sh` exit 0 (4 passed, 2 skipped); no
  `src/` or build edits. Phases 1–7 pending owner go; phase 1 is the Zig
  HTTP/WS skeleton.
- **2026-12-09** — phase 0a landed: `tests/contract/routes.json` (49 main-app
  rules + datafeed root), 62 frozen schemas with a manifest, five offline
  `test_client()` cases, and the no-network capture/check harness
  (`--oracle --twice` identical). No Zig endpoints; no `src/` or `build.zig`
  edits. WebSocket transcripts, auth/session fixtures, and the full route
  corpus remain phase 0b/0c.
- **2026-12-04** — drafted from the working tree: 49 main-app rules (46 HTTP +
  3 WS), 47 distinct handlers, 19 named schemas, Flask/gunicorn correction,
  Option B recommendation, phases 0–7 with no-network parity gates, dependency
  blockers, DoD, and open questions. No code or source edits.
