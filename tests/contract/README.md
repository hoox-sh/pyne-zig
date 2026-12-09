# Backend contract harness (phase 0a)

Freeze the Python Pro API wire contract **before** any Zig endpoint exists. The
Python service in `../pynescript/backend` is the oracle; this directory holds
the route table, the frozen request/response schemas, and a small corpus of
safe cases that every later phase replays against the Zig service.

Phase 0a is the first slice of `docs/port/BACKEND-PLAN.md` phase 0. It covers
the route inventory, the named schemas, five offline cases, and the capture /
check harness. WebSocket transcripts, auth/session fixtures, and the full
49-route corpus are phase 0b/0c work.

## No-network rule

- Capture and replay use Flask's in-process `app.test_client()`. They never
  start a server and never open a socket.
- Cases use fixed bars, a fixed script, and public routes only. No external
  feed, no CCXT, no Redis, no OAuth upstream, no alert webhook.
- Every temp/cache path is under `/mnt/data/tmp` (`OO_CONTRACT_TMP`, default
  `/mnt/data/tmp/oo-contract`). The harness also pins `PYNE_DATA_DIR`,
  `API_KEY_STORE`, `PYNE_SESSION_DB`, `TMPDIR`, and the compile cache under
  that root so the oracle never touches `/data` or the user's home.
- `PYNE_RUNNER=0`, `PYNE_RUNNER_SCHEDULER=0`, `ADMIN_TOKEN=""`, and
  `PYNE_AXB1_ENABLED=0` keep the run deterministic and fail-closed.
- If a proposed case needs a key, a feed, a clock, or a network call, it does
  not belong in phase 0a.

## Layout

| Path | What it is |
|---|---|
| `routes.json` | 49 main-app rules (46 HTTP + 3 WS) plus the standalone datafeed root. One object per rule: method, path, endpoint/handler, auth class, request/response schema refs, owner (`zig` or `python-sidecar`), phase. |
| `schemas/` | One JSON Schema (draft 2020-12) per named schema, self-contained. `manifest.json` lists all 62: 19 request, 37 response, 3 common, 3 WebSocket. |
| `cases/` | Captured safe cases: request + normalized response. `index.json` is the case list. |
| `../../scripts/contract_capture.py` | Imports the oracle with test config, drives `test_client()`, validates each response against its schema, normalizes, and writes `cases/`. |
| `../../scripts/contract_check.py` | Cross-checks `routes.json` against the live `url_map`, validates the schema manifest, replays every case, and semantically diffs. `--twice` proves determinism. |

## Regenerate

From the `pyne-zig` repo root:

```sh
TMPDIR=/mnt/data/tmp/oo-p0a python3 scripts/contract_capture.py
TMPDIR=/mnt/data/tmp/oo-p0a python3 scripts/contract_check.py --oracle --twice
```

The oracle root defaults to the sibling `../pynescript` checkout. Override it
with `--oracle-root /path/to/pynescript` or `PYNESCRIPT_ROOT`. Override the
temp root with `--tmp-root` or `OO_CONTRACT_TMP`; it must stay under
`/mnt/data/tmp`.

The capture script refuses to run if the oracle cannot be imported. It does
not install packages and does not use the network. `jsonschema` must be
available in the Python environment that runs the harness.

## Normalization rules (`rules-v1`)

Both capture and replay apply the same rules. Expected and actual are compared
after normalization; the raw response is validated against its schema first.

| Rule | Fields / values | Replacement |
|---|---|---|
| Timestamps | `timestamp`, `rendered_at`, `completed_at`, `created_at`, `last_used`, `updated_at`, `reset_at`, `expires_at` | `<timestamp>` (`null` stays `null`) |
| Version | `version` (not `api_version`) | `<version>` |
| Build id | `git_sha` | `<git_sha>` |
| Process id | `pid` | `<pid>` |
| Run id | `run_id` | `<run_id>` |
| Secret | `api_key` | `<api_key>` |
| Durations | any key ending `_ms`, plus `total_ms`, `idle_seconds` | `<duration>` (`null` stays `null`) |
| Paths | `disk_cache_dir`; any string under the capture temp root | `<path>`; temp prefix becomes `<tmp>` |
| Compile counts | `source_entries`, `ir_entries` | `<count>` (`null` stays `null`) |
| Non-finite floats | `NaN`, `Infinity`, `-Infinity` | `"<nan>"`, `"<inf>"`, `"<-inf>"` |
| Message | any `message` key | best-effort: presence and string type must match; text is not compared |
| Status / code | `status`, `code` | exact |
| Everything else | | semantic JSON equality: key order irrelevant, list order preserved |

Owner decision 5 (`docs/port/BACKEND-PLAN.md` §7) is the reason `message` is
best-effort and non-finite floats are normalized at the boundary. `status` and
`code` stay exact.

## Cases

| Case | Request | Why it is safe |
|---|---|---|
| `get_health` | `GET /` | Public; no key, no feed. |
| `get_health_alias` | `GET /health` | Same handler as `GET /`. |
| `post_run_interpret` | `POST /run` with `plot(close)`, five fixed inline bars, `mode: interpret` | Interpreter path; no compile cache dependency, no feed. |
| `post_run_unknown_fields` | `POST /run` with an extra `bogus` field | Fails in schema validation before execution. |
| `get_session_missing` | `GET /session/contract-missing` | Deterministic 404 `NO_SESSION`. |

The run response still contains volatile `run_id` and profile timings; they are
normalized. `script_id` is a content hash and stays exact.

## Phase-0 gate

Phase 0a is green only when all of these hold:

1. `routes.json` has exactly 49 main-app rules (46 HTTP + 3 WS) plus 1 datafeed
   root, and `contract_check.py` matches every rule against the live Flask
   `url_map` (49 non-static rules, 47 distinct handlers).
2. `schemas/manifest.json` lists 62 valid draft 2020-12 schemas: 19 request,
   37 response, 3 common, 3 WebSocket; every route schema ref resolves.
3. At least three cases replay against the oracle; all five current cases pass
   status, schema, and semantic JSON checks.
4. `--twice` replays the oracle in two independent subprocesses and the
   normalized outputs are identical.
5. `./scripts/verify.sh` stays green; no Zig endpoints and no `src/` or
   `build.zig` edits.

The checker exits non-zero on any route, schema, status, header, or JSON
mismatch and prints a readable diff.

## Adding a case

1. Add a spec to `CASE_SPECS` in `scripts/contract_capture.py`. Keep it public,
   offline, and deterministic after the rules above.
2. Run the capture command; it writes `cases/<id>.json` and validates the raw
   response against the schema.
3. Run `contract_check.py --oracle --twice`. A case that is not deterministic
   twice is not a contract case.

## Out of scope in 0a

- WebSocket transcripts (`/ws/run`, `/ws/live`, `/datafeed/watch`).
- Python-created API keys, the SQLite key store, and admin fail-closed cases.
- Session create/tick/append/tail transcripts and the full route corpus.
- Any external feed, CCXT, Redis, OAuth upstream, or alert delivery.

Those are phase 0b/0c and phases 2–6; the schemas and route table here are the
frozen target they build against.
