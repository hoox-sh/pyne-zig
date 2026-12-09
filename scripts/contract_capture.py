#!/usr/bin/env python3
"""Capture the Python backend contract with Flask's in-process test client.

Phase 0b extends the phase-0a corpus to every Zig-owned HTTP route; phase 0c
adds the three WebSocket transcripts (driven with an in-process fake
transport) and the provider-fake success paths for ``POST /data/series/fetch``
and ``POST /data/session/<id>/tick``.  The script imports the oracle app,
drives it through ``app.test_client()`` (HTTP) or the inner WS handler (fake
socket), normalizes volatile fields, and writes the safe cases under
``tests/contract/``.  It never starts a server and never opens a network
socket.

Cases are split into environment groups because Flask reads ``ADMIN_TOKEN``
and the key-store backend at import/request time:

* ``admin`` -- ``ADMIN_TOKEN`` set; mints the ``pyn_v2_`` key through
  ``POST /auth/create_key`` and seeds one legacy ``pyn_`` row.
* ``base``  -- ``ADMIN_TOKEN`` unset (admin fail-closed); reuses the SQLite
  key store and runs the public, session, data-series and auth cases.

Each group runs in its own subprocess against a shared temp root so the
environment is read fresh.  Raw keys and session ids never reach the corpus:
requests use ``$API_KEY`` / ``$SESSION_ID`` placeholders and expected JSON is
normalized to ``<api_key>`` / ``<session_id>``.

Run from the pyne-zig repo root:

    python3 scripts/contract_capture.py

The oracle root defaults to the sibling ``pynescript`` checkout; override it
with ``--oracle-root`` or ``PYNESCRIPT_ROOT``.  Every temp/cache path defaults
under ``/mnt/data/tmp/oo-p0b``; override with ``OO_CONTRACT_TMP``.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import shutil
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[1]
CONTRACT_DIR = REPO_ROOT / "tests" / "contract"
CASES_DIR = CONTRACT_DIR / "cases"
SCHEMAS_DIR = CONTRACT_DIR / "schemas"
DEFAULT_TMP_ROOT = Path("/mnt/data/tmp/oo-p0b")
ALLOWED_TMP_ROOT = Path("/mnt/data/tmp")

NORMALIZATION = "rules-v2"
ADMIN_TOKEN = "contract-admin-token"
LEGACY_API_KEY = "pyn_contract_legacy_key_0001"
LEGACY_KEY_ID = "contractlegacy0001"

# Fixed five-bar fixture: no clocks, no feeds, no random data.
BARS = [
    {"time": 1700000000 + i * 86400, "open": 100.0 + i, "high": 101.0 + i,
     "low": 99.0 + i, "close": 100.5 + i, "volume": 1000.0 + i}
    for i in range(5)
]
TICK_BAR = {**BARS[-1], "close": 123.5, "high": 124.0}
APPEND_BAR = {
    "time": BARS[-1]["time"] + 86400,
    "open": 104.0,
    "high": 131.0,
    "low": 103.0,
    "close": 130.0,
    "volume": 2000.0,
}

# Original fixture strategy for POST /optimize.  Not copied from the oracle
# test suite: a generic two-state SMA crossover with one searchable input.
STRATEGY = """//@version=6
strategy("Contract HPO", overlay=true)
period = input.int(2, "Period", minval=1, maxval=6)
avg = ta.sma(close, period)
if close > avg
    strategy.entry("L", strategy.long)
if close < avg
    strategy.close("L")
"""
OPTIMIZE_SPACE = {"params": [{"name": "Period", "kind": "int", "min": 2, "max": 4}]}

SERIES_QUERY = {
    "exchange": "contractex",
    "symbol": "CONTRACT/USDT",
    "interval": "1h",
}
SERIES_BODY = {**SERIES_QUERY, "market": "spot"}

# CCXT-shaped fixed candles for the provider fake.  Milliseconds, exactly what
# ``datafeed._candle_to_bar`` expects; the five bars are the same fixture the
# rest of the corpus uses, so the persisted bounds stay constant.
FIXED_CANDLES = [
    [bar["time"] * 1000, bar["open"], bar["high"], bar["low"], bar["close"], bar["volume"]]
    for bar in BARS
]


class FixedProvider:
    """Deterministic stand-in for the CCXT provider; data only, no network."""

    def fetch_ohlcv(self, symbol, timeframe, since=None, limit=None):  # noqa: ANN001, ANN201
        return [list(candle) for candle in FIXED_CANDLES]


def install_provider_fake() -> None:
    """Patch the oracle's provider seam inside this capture subprocess only.

    The oracle at this commit calls ``datafeed._resolve_session(exchange, "")``
    with two arguments while the function takes three
    (``owner, exchange, cred``), so ``POST /data/series/fetch`` and
    ``POST /data/session/<id>/tick`` raise ``TypeError`` before any provider
    call.  Two minimal patches supply data and nothing else:

    * ``_resolve_session`` becomes a variadic shim: a two-argument call gets
      the missing ``owner`` (``"anonymous"``, the same owner the datafeed
      gateway uses for public reads); three-argument calls pass through.
    * ``_make_provider`` returns :class:`FixedProvider` instead of constructing
      a real CCXT exchange object.

    No route, status, code, envelope, or session code is touched.
    """
    from backend.api import datafeed  # noqa: PLC0415 - after the oracle import

    real_resolve = datafeed._resolve_session

    def resolve_shim(*args):  # noqa: ANN002, ANN202
        if len(args) == 2:
            return real_resolve("anonymous", args[0], args[1])
        return real_resolve(*args)

    datafeed._resolve_session = resolve_shim
    datafeed._make_provider = (
        lambda exchange, credentials=None, market="spot": FixedProvider()
    )


# Environment groups.  ADMIN_TOKEN is read per request by the oracle; each
# group runs in a fresh process so fail-closed and success are both honest.
# The ``ws`` group only drives the socket-free WS handlers and reads the key
# store the admin group wrote.
GROUP_CONFIGS: dict[str, dict[str, str]] = {
    "admin": {"ADMIN_TOKEN": ADMIN_TOKEN},
    "base": {"ADMIN_TOKEN": ""},
    "ws": {"ADMIN_TOKEN": ""},
}
GROUP_ORDER = ["admin", "base"]

# Each case is deliberately public, offline and deterministic after
# normalization.  Placeholders are resolved at replay time and never stored:
#   $API_KEY, $LEGACY_API_KEY, $KEY_ID, $SESSION_ID, $DATA_SESSION_ID
CASE_SPECS: list[dict[str, Any]] = [
    # ── admin group: mint fixtures, prove fail-closed ─────────────────────
    {
        "id": "post_auth_create_key_success",
        "description": "POST /auth/create_key with ADMIN_TOKEN set mints a pyn_v2_ key.",
        "group": "admin",
        "order": 10,
        "route": "POST /auth/create_key",
        "request": {
            "method": "POST",
            "path": "/auth/create_key",
            "query": {},
            "headers": {"Content-Type": "application/json", "X-Admin-Token": ADMIN_TOKEN},
            "json": {"tier": "hobby"},
        },
        "response_schema": "response/auth_create.schema.json",
        "extract": {"API_KEY": "/api_key", "KEY_ID": "/key_id"},
    },
    {
        "id": "post_auth_create_key_wrong_token",
        "description": "POST /auth/create_key with a wrong admin token: 403 FORBIDDEN.",
        "group": "admin",
        "order": 20,
        "route": "POST /auth/create_key",
        "request": {
            "method": "POST",
            "path": "/auth/create_key",
            "query": {},
            "headers": {"Content-Type": "application/json", "X-Admin-Token": "wrong-admin-token"},
            "json": {"tier": "hobby"},
        },
        "response_schema": "response/auth_create.schema.json",
    },
    {
        "id": "post_auth_create_key_invalid_tier",
        "description": "POST /auth/create_key with an unknown tier: 400 INVALID_TIER.",
        "group": "admin",
        "order": 30,
        "route": "POST /auth/create_key",
        "request": {
            "method": "POST",
            "path": "/auth/create_key",
            "query": {},
            "headers": {"Content-Type": "application/json", "X-Admin-Token": ADMIN_TOKEN},
            "json": {"tier": "gold"},
        },
        "response_schema": "response/auth_create.schema.json",
    },
    {
        "id": "post_auth_create_key_unknown_fields",
        "description": "POST /auth/create_key rejects unknown body fields before minting.",
        "group": "admin",
        "order": 40,
        "route": "POST /auth/create_key",
        "request": {
            "method": "POST",
            "path": "/auth/create_key",
            "query": {},
            "headers": {"Content-Type": "application/json", "X-Admin-Token": ADMIN_TOKEN},
            "json": {"tier": "hobby", "bogus": 1},
        },
        "response_schema": "response/auth_create.schema.json",
    },

    # ── base group: public surfaces ───────────────────────────────────────
    {
        "id": "get_stats",
        "description": "GET /stats first in the process: counters and latencies are empty.",
        "group": "base",
        "order": 100,
        "route": "GET /stats",
        "request": {"method": "GET", "path": "/stats", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/stats.schema.json",
    },
    {
        "id": "get_health",
        "description": "Main health envelope (GET /).",
        "group": "base",
        "order": 110,
        "route": "GET /",
        "request": {"method": "GET", "path": "/", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/health.schema.json",
    },
    {
        "id": "get_health_alias",
        "description": "Health alias shares the GET / handler.",
        "group": "base",
        "order": 120,
        "route": "GET /health",
        "request": {"method": "GET", "path": "/health", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/health.schema.json",
    },
    {
        "id": "post_run_interpret",
        "description": "POST /run, interpret mode, minimal script and inline bars; no feed.",
        "group": "base",
        "order": 130,
        "route": "POST /run",
        "request": {
            "method": "POST",
            "path": "/run",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"script": "plot(close)", "data": BARS, "mode": "interpret"},
        },
        "response_schema": "response/run.schema.json",
    },
    {
        "id": "post_run_unknown_fields",
        "description": "POST /run validation error: unknown fields are rejected before execution.",
        "group": "base",
        "order": 140,
        "route": "POST /run",
        "request": {
            "method": "POST",
            "path": "/run",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"script": "plot(close)", "data": BARS, "mode": "interpret", "bogus": 1},
        },
        "response_schema": "response/run.schema.json",
    },
    {
        "id": "post_run_batch",
        "description": "POST /run/batch runs two scripts over the same inline bars.",
        "group": "base",
        "order": 150,
        "route": "POST /run/batch",
        "request": {
            "method": "POST",
            "path": "/run/batch",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {
                "scripts": [
                    {"id": "a", "script": "plot(close)"},
                    {"id": "b", "script": "plot(open)"},
                ],
                "data": BARS,
                "mode": "interpret",
            },
        },
        "response_schema": "response/run_batch.schema.json",
    },
    {
        "id": "post_run_batch_no_scripts",
        "description": "POST /run/batch with an empty scripts array: 400 NO_SCRIPTS.",
        "group": "base",
        "order": 160,
        "route": "POST /run/batch",
        "request": {
            "method": "POST",
            "path": "/run/batch",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"scripts": [], "data": BARS},
        },
        "response_schema": "response/run_batch.schema.json",
    },
    {
        "id": "post_optimize",
        "description": "POST /optimize, one int parameter, two seeded in-sample trials.",
        "group": "base",
        "order": 170,
        "route": "POST /optimize",
        "request": {
            "method": "POST",
            "path": "/optimize",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {
                "script": STRATEGY,
                "data": BARS,
                "space": OPTIMIZE_SPACE,
                "n_trials": 2,
                "seed": 7,
                "validation": {"mode": "in-sample"},
                "min_trades": 0,
                "symbol": "CHART",
            },
        },
        "response_schema": "response/optimize.schema.json",
    },
    {
        "id": "post_optimize_invalid_objective",
        "description": "POST /optimize with an unknown objective: 400 INVALID_OBJECTIVE.",
        "group": "base",
        "order": 180,
        "route": "POST /optimize",
        "request": {
            "method": "POST",
            "path": "/optimize",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {
                "script": STRATEGY,
                "data": BARS,
                "space": OPTIMIZE_SPACE,
                "n_trials": 1,
                "seed": 7,
                "validation": {"mode": "in-sample"},
                "min_trades": 0,
                "objective": "bogus",
            },
        },
        "response_schema": "response/optimize.schema.json",
    },
    {
        "id": "post_compile_prewarm",
        "description": "POST /compile/prewarm with an empty body warms builtins offline.",
        "group": "base",
        "order": 190,
        "route": "POST /compile/prewarm",
        "request": {
            "method": "POST",
            "path": "/compile/prewarm",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/prewarm.schema.json",
    },

    # ── base group: live session lifecycle ────────────────────────────────
    {
        "id": "post_session_create",
        "description": "POST /session interprets the inline bars and returns a session id.",
        "group": "base",
        "order": 200,
        "route": "POST /session",
        "request": {
            "method": "POST",
            "path": "/session",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"script": "plot(close)", "data": BARS, "mode": "interpret"},
        },
        "response_schema": "common/session_envelope.schema.json",
        "extract": {"SESSION_ID": "/session_id"},
    },
    {
        "id": "get_session_status",
        "description": "GET /session/<id> reports five bars and the idle TTL.",
        "group": "base",
        "order": 210,
        "route": "GET /session/<session_id>",
        "request": {"method": "GET", "path": "/session/$SESSION_ID", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/session_status.schema.json",
    },
    {
        "id": "post_session_tick",
        "description": "POST /session/<id>/tick revises the forming bar in place.",
        "group": "base",
        "order": 220,
        "route": "POST /session/<session_id>/tick",
        "request": {
            "method": "POST",
            "path": "/session/$SESSION_ID/tick",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"bar": TICK_BAR},
        },
        "response_schema": "common/session_envelope.schema.json",
    },
    {
        "id": "post_session_append",
        "description": "POST /session/<id>/append adds one closed bar (count 5 -> 6).",
        "group": "base",
        "order": 230,
        "route": "POST /session/<session_id>/append",
        "request": {
            "method": "POST",
            "path": "/session/$SESSION_ID/append",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"bars": [APPEND_BAR]},
        },
        "response_schema": "common/session_envelope.schema.json",
    },
    {
        "id": "get_session_tail",
        "description": "GET /session/<id>/tail?since_count=4 returns the last two bars.",
        "group": "base",
        "order": 240,
        "route": "GET /session/<session_id>/tail",
        "request": {
            "method": "GET",
            "path": "/session/$SESSION_ID/tail",
            "query": {"since_count": "4"},
            "headers": {},
            "json": None,
        },
        "response_schema": "response/session_tail.schema.json",
    },
    {
        "id": "post_session_tick_no_bar",
        "description": "POST /session/<id>/tick without a bar object: 400 NO_BAR.",
        "group": "base",
        "order": 250,
        "route": "POST /session/<session_id>/tick",
        "request": {
            "method": "POST",
            "path": "/session/$SESSION_ID/tick",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "common/session_envelope.schema.json",
    },
    {
        "id": "post_session_append_no_bars",
        "description": "POST /session/<id>/append without a bars list: 400 NO_BARS.",
        "group": "base",
        "order": 260,
        "route": "POST /session/<session_id>/append",
        "request": {
            "method": "POST",
            "path": "/session/$SESSION_ID/append",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "common/session_envelope.schema.json",
    },
    {
        "id": "get_session_tail_missing",
        "description": "GET /session/<unknown>/tail: 404 NO_SESSION.",
        "group": "base",
        "order": 270,
        "route": "GET /session/<session_id>/tail",
        "request": {"method": "GET", "path": "/session/contract-missing/tail",
                    "query": {}, "headers": {}, "json": None},
        "response_schema": "response/session_tail.schema.json",
    },
    {
        "id": "get_session_missing",
        "description": "GET /session/<id> for an unknown id: 404 NO_SESSION.",
        "group": "base",
        "order": 280,
        "route": "GET /session/<session_id>",
        "request": {"method": "GET", "path": "/session/contract-missing", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/session_status.schema.json",
    },
    {
        "id": "delete_session",
        "description": "DELETE /session/<id> releases the live session.",
        "group": "base",
        "order": 290,
        "route": "DELETE /session/<session_id>",
        "request": {"method": "DELETE", "path": "/session/$SESSION_ID", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/session_delete.schema.json",
    },
    {
        "id": "get_session_after_delete",
        "description": "GET /session/<id> after DELETE: 404 NO_SESSION.",
        "group": "base",
        "order": 300,
        "route": "GET /session/<session_id>",
        "request": {"method": "GET", "path": "/session/$SESSION_ID", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/session_status.schema.json",
    },
    {
        "id": "delete_session_missing",
        "description": "DELETE /session/<unknown>: 404 NO_SESSION.",
        "group": "base",
        "order": 310,
        "route": "DELETE /session/<session_id>",
        "request": {"method": "DELETE", "path": "/session/contract-missing", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/session_delete.schema.json",
    },
    {
        "id": "post_session_create_unknown_fields",
        "description": "POST /session rejects unknown body fields before creating state.",
        "group": "base",
        "order": 320,
        "route": "POST /session",
        "request": {
            "method": "POST",
            "path": "/session",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"script": "plot(close)", "data": BARS, "bogus": 1},
        },
        "response_schema": "common/session_envelope.schema.json",
    },

    # ── base group: admin fail-closed + API keys ──────────────────────────
    {
        "id": "post_auth_create_key_forbidden_unset",
        "description": "POST /auth/create_key with ADMIN_TOKEN unset: 403 FORBIDDEN.",
        "group": "base",
        "order": 330,
        "route": "POST /auth/create_key",
        "request": {
            "method": "POST",
            "path": "/auth/create_key",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"tier": "hobby"},
        },
        "response_schema": "response/auth_create.schema.json",
    },
    {
        "id": "get_auth_usage",
        "description": "GET /auth/usage with the minted pyn_v2_ key.",
        "group": "base",
        "order": 340,
        "route": "GET /auth/usage",
        "request": {
            "method": "GET",
            "path": "/auth/usage",
            "query": {},
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": "response/auth_usage.schema.json",
    },
    {
        "id": "post_auth_validate",
        "description": "POST /auth/validate accepts the minted pyn_v2_ key.",
        "group": "base",
        "order": 350,
        "route": "POST /auth/validate",
        "request": {
            "method": "POST",
            "path": "/auth/validate",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"api_key": "$API_KEY"},
        },
        "response_schema": "response/auth_validate.schema.json",
    },
    {
        "id": "post_auth_validate_legacy",
        "description": "POST /auth/validate accepts a legacy pyn_ key (PBKDF2-only lookup).",
        "group": "base",
        "order": 360,
        "route": "POST /auth/validate",
        "request": {
            "method": "POST",
            "path": "/auth/validate",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"api_key": "$LEGACY_API_KEY"},
        },
        "response_schema": "response/auth_validate.schema.json",
    },
    {
        "id": "post_auth_validate_invalid",
        "description": "POST /auth/validate with an unknown pyn_v2_ key: 401 INVALID_KEY.",
        "group": "base",
        "order": 370,
        "route": "POST /auth/validate",
        "request": {
            "method": "POST",
            "path": "/auth/validate",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"api_key": "pyn_v2_contract_invalid_key"},
        },
        "response_schema": "response/auth_validate.schema.json",
    },
    {
        "id": "post_auth_validate_missing",
        "description": "POST /auth/validate without api_key: 400 MISSING_FIELD.",
        "group": "base",
        "order": 380,
        "route": "POST /auth/validate",
        "request": {
            "method": "POST",
            "path": "/auth/validate",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/auth_validate.schema.json",
    },
    {
        "id": "get_auth_usage_unauthorized",
        "description": "GET /auth/usage without a key: 401 UNAUTHORIZED.",
        "group": "base",
        "order": 390,
        "route": "GET /auth/usage",
        "request": {"method": "GET", "path": "/auth/usage", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/auth_usage.schema.json",
    },

    # ── base group: engine-owned data series ──────────────────────────────
    {
        "id": "post_data_series_provide",
        "description": "POST /data/series/provide stores five fixed bars for one key.",
        "group": "base",
        "order": 400,
        "route": "POST /data/series/provide",
        "request": {
            "method": "POST",
            "path": "/data/series/provide",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {**SERIES_BODY, "bars": BARS, "source": "contract-fixture"},
        },
        "response_schema": "response/data_series_provide.schema.json",
    },
    {
        "id": "post_data_series_provide_unknown_fields",
        "description": "POST /data/series/provide rejects unknown body fields.",
        "group": "base",
        "order": 410,
        "route": "POST /data/series/provide",
        "request": {
            "method": "POST",
            "path": "/data/series/provide",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {**SERIES_BODY, "bars": BARS, "bogus": 1},
        },
        "response_schema": "response/data_series_provide.schema.json",
    },
    {
        "id": "post_data_series_fetch_success",
        "description": "POST /data/series/fetch with the fixed provider source persists the five bars.",
        "group": "base",
        "order": 415,
        "route": "POST /data/series/fetch",
        "request": {
            "method": "POST",
            "path": "/data/series/fetch",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {**SERIES_BODY, "history_bars": 100000},
        },
        "response_schema": "response/data_series_fetch.schema.json",
    },
    {
        "id": "get_data_series_status",
        "description": "GET /data/series reports the five stored bars.",
        "group": "base",
        "order": 420,
        "route": "GET /data/series",
        "request": {
            "method": "GET",
            "path": "/data/series",
            "query": dict(SERIES_QUERY),
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": "response/data_series_status.schema.json",
    },
    {
        "id": "get_data_series_bars",
        "description": "GET /data/series/bars returns the newest stored bars ascending.",
        "group": "base",
        "order": 430,
        "route": "GET /data/series/bars",
        "request": {
            "method": "GET",
            "path": "/data/series/bars",
            "query": {**SERIES_QUERY, "limit": "10"},
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": "response/data_series_bars.schema.json",
    },
    {
        "id": "post_data_session_create",
        "description": "POST /data/session binds a live session to the stored series.",
        "group": "base",
        "order": 440,
        "route": "POST /data/session",
        "request": {
            "method": "POST",
            "path": "/data/session",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {**SERIES_BODY, "script": "plot(close)", "history_bars": 5},
        },
        "response_schema": "response/data_session.schema.json",
        "extract": {"DATA_SESSION_ID": "/session_id"},
    },
    {
        "id": "post_data_session_tick_mismatch",
        "description": "POST /data/session/<id>/tick with another key: 409 SESSION_KEY_MISMATCH.",
        "group": "base",
        "order": 450,
        "route": "POST /data/session/<session_id>/tick",
        "request": {
            "method": "POST",
            "path": "/data/session/$DATA_SESSION_ID/tick",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {"exchange": "otherex", "symbol": "CONTRACT/USDT"},
        },
        "response_schema": "common/session_envelope.schema.json",
    },
    {
        "id": "post_data_session_tick_unauthorized",
        "description": "POST /data/session/<id>/tick without a key: 401 UNAUTHORIZED.",
        "group": "base",
        "order": 460,
        "route": "POST /data/session/<session_id>/tick",
        "request": {
            "method": "POST",
            "path": "/data/session/$DATA_SESSION_ID/tick",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"exchange": "contractex", "symbol": "CONTRACT/USDT"},
        },
        "response_schema": "common/session_envelope.schema.json",
    },
    {
        "id": "post_data_session_tick_success",
        "description": "POST /data/session/<id>/tick with the fixed provider source returns a stable unchanged tick.",
        "group": "base",
        "order": 465,
        "route": "POST /data/session/<session_id>/tick",
        "request": {
            "method": "POST",
            "path": "/data/session/$DATA_SESSION_ID/tick",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {"exchange": "contractex", "symbol": "CONTRACT/USDT"},
        },
        "response_schema": "common/session_envelope.schema.json",
    },
    {
        "id": "post_data_session_miss",
        "description": "POST /data/session asking for more history than stored: 409 DATA_MISS.",
        "group": "base",
        "order": 470,
        "route": "POST /data/session",
        "request": {
            "method": "POST",
            "path": "/data/session",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {**SERIES_BODY, "script": "plot(close)", "history_bars": 5000},
        },
        "response_schema": "response/data_session.schema.json",
    },
    {
        "id": "post_data_session_no_script",
        "description": "POST /data/session with an empty script: 400 NO_SCRIPT.",
        "group": "base",
        "order": 480,
        "route": "POST /data/session",
        "request": {
            "method": "POST",
            "path": "/data/session",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {**SERIES_BODY, "script": "", "history_bars": 5},
        },
        "response_schema": "response/data_session.schema.json",
    },
    {
        "id": "delete_data_series",
        "description": "DELETE /data/series purges the key and drops its bound session.",
        "group": "base",
        "order": 490,
        "route": "DELETE /data/series",
        "request": {
            "method": "DELETE",
            "path": "/data/series",
            "query": dict(SERIES_QUERY),
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": "response/data_series_purge.schema.json",
    },
    {
        "id": "get_session_after_purge",
        "description": "GET /session/<bound id> after the series purge: 404 NO_SESSION.",
        "group": "base",
        "order": 500,
        "route": "GET /session/<session_id>",
        "request": {"method": "GET", "path": "/session/$DATA_SESSION_ID", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/session_status.schema.json",
    },
    {
        "id": "get_data_series_status_after_purge",
        "description": "GET /data/series after purge reports count 0 and null bounds.",
        "group": "base",
        "order": 510,
        "route": "GET /data/series",
        "request": {
            "method": "GET",
            "path": "/data/series",
            "query": dict(SERIES_QUERY),
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": "response/data_series_status.schema.json",
    },
    {
        "id": "get_data_series_missing_symbol",
        "description": "GET /data/series without symbol: 400 INVALID_KEY.",
        "group": "base",
        "order": 520,
        "route": "GET /data/series",
        "request": {
            "method": "GET",
            "path": "/data/series",
            "query": {"exchange": "contractex", "interval": "1h"},
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": "response/data_series_status.schema.json",
    },
    {
        "id": "get_data_series_bars_missing_symbol",
        "description": "GET /data/series/bars without symbol: 400 INVALID_KEY.",
        "group": "base",
        "order": 530,
        "route": "GET /data/series/bars",
        "request": {
            "method": "GET",
            "path": "/data/series/bars",
            "query": {"exchange": "contractex", "interval": "1h"},
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": "response/data_series_bars.schema.json",
    },
    {
        "id": "get_data_series_unauthorized",
        "description": "GET /data/series without a key: 401 UNAUTHORIZED.",
        "group": "base",
        "order": 540,
        "route": "GET /data/series",
        "request": {
            "method": "GET",
            "path": "/data/series",
            "query": dict(SERIES_QUERY),
            "headers": {},
            "json": None,
        },
        "response_schema": "response/data_series_status.schema.json",
    },
    {
        "id": "post_data_series_fetch_missing_interval",
        "description": "POST /data/series/fetch without interval: 400 MISSING_FIELD (offline).",
        "group": "base",
        "order": 550,
        "route": "POST /data/series/fetch",
        "request": {
            "method": "POST",
            "path": "/data/series/fetch",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {"exchange": "contractex", "symbol": "CONTRACT/USDT"},
        },
        "response_schema": "response/data_series_fetch.schema.json",
    },
    {
        "id": "post_data_series_fetch_invalid_history",
        "description": "POST /data/series/fetch with history_bars out of range: 400 INVALID_HISTORY_BARS.",
        "group": "base",
        "order": 560,
        "route": "POST /data/series/fetch",
        "request": {
            "method": "POST",
            "path": "/data/series/fetch",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {**SERIES_BODY, "history_bars": 100001},
        },
        "response_schema": "response/data_series_fetch.schema.json",
    },
]

# ---------------------------------------------------------------------------
# Normalization rules (version 2)
#
# Key-based:
#   timestamp/rendered_at/completed_at/created_at/last_used/updated_at/
#   reset_at/expires_at      -> <timestamp> (None stays None)
#   version                  -> <version>   (api_version is NOT touched)
#   git_sha                  -> <git_sha>
#   pid                      -> <pid>
#   run_id                   -> <run_id>
#   session_id               -> <session_id>
#   key_id                   -> <key_id>
#   api_key                  -> <api_key>
#   message                  -> <message>  (presence/type only; never text)
#   *_ms, ms, total_ms, prewarm_ms, idle_seconds -> <duration>
#   disk_cache_dir           -> <path>
#   source_entries, ir_entries, persisted, shared, sessions -> <count>
#
# Value-based:
#   non-finite floats        -> <nan> / <inf> / <-inf>
#   strings under the capture temp root -> prefix replaced with <tmp>
#
# Everything else is compared semantically: dict key order is irrelevant,
# list order is preserved, status/code are exact.
# ---------------------------------------------------------------------------

TIMESTAMP_KEYS = {
    "timestamp", "rendered_at", "completed_at", "created_at", "last_used",
    "updated_at", "reset_at", "expires_at",
}
DURATION_KEYS = {"idle_seconds", "total_ms", "ms", "prewarm_ms"}
PATH_KEYS = {"disk_cache_dir"}
COUNT_KEYS = {"source_entries", "ir_entries", "persisted", "shared", "sessions"}
SECRET_KEYS = {"api_key", "session_id", "key_id"}


def _normalize_scalar(value: Any, tmp_root: Path | None) -> Any:
    if isinstance(value, float):
        if math.isnan(value):
            return "<nan>"
        if math.isinf(value):
            return "<inf>" if value > 0 else "<-inf>"
        return value
    if isinstance(value, str) and tmp_root is not None:
        root = str(tmp_root)
        if value.startswith(root):
            return "<tmp>" + value[len(root):]
    return value


def normalize(value: Any, tmp_root: Path | None = None, key: str | None = None) -> Any:
    """Return a normalized deep copy of *value* (rules above)."""
    if isinstance(value, dict):
        out: dict[str, Any] = {}
        for k, v in value.items():
            out[k] = normalize(v, tmp_root, k)
        return out
    if isinstance(value, list):
        return [normalize(v, tmp_root, key) for v in value]

    value = _normalize_scalar(value, tmp_root)

    if key in TIMESTAMP_KEYS:
        return None if value is None else "<timestamp>"
    if key == "version":
        return "<version>"
    if key == "git_sha":
        return "<git_sha>"
    if key == "pid":
        return "<pid>"
    if key == "run_id":
        return "<run_id>"
    if key == "session_id":
        return None if value is None else "<session_id>"
    if key == "key_id":
        return None if value is None else "<key_id>"
    if key == "api_key":
        return None if value is None else "<api_key>"
    if key == "message":
        return None if value is None else "<message>"
    if key in DURATION_KEYS or (key is not None and key.endswith("_ms")):
        return None if value is None else "<duration>"
    if key in PATH_KEYS:
        return None if value is None else "<path>"
    if key in COUNT_KEYS:
        return None if value is None else "<count>"
    return value


# ---------------------------------------------------------------------------
# Oracle environment and import
# ---------------------------------------------------------------------------


def ensure_tmp_root(raw: str | Path) -> Path:
    root = Path(raw).resolve()
    if root != ALLOWED_TMP_ROOT and ALLOWED_TMP_ROOT not in root.parents:
        raise SystemExit(f"temp root must stay under {ALLOWED_TMP_ROOT}: {root}")
    return root


def resolve_oracle_root(explicit: str | None = None) -> Path:
    candidates = []
    if explicit:
        candidates.append(Path(explicit))
    if os.environ.get("PYNESCRIPT_ROOT"):
        candidates.append(Path(os.environ["PYNESCRIPT_ROOT"]))
    candidates.append(REPO_ROOT.parent / "pynescript")
    for path in candidates:
        if (path / "backend" / "app.py").is_file():
            return path.resolve()
    raise SystemExit(
        "oracle not found: pass --oracle-root or set PYNESCRIPT_ROOT "
        f"(tried: {', '.join(str(c) for c in candidates)})"
    )


def reset_tmp_state(tmp_root: Path) -> None:
    """Remove only harness state under the approved temp root."""
    tmp_root.mkdir(parents=True, exist_ok=True)
    for name in ("data", "compile-cache", "run", "twice"):
        path = tmp_root / name
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()
    for name in (
        "api_keys.json",
        "api_keys.db",
        "api_keys.db-wal",
        "api_keys.db-shm",
        "sessions.db",
        "sessions.db-wal",
        "sessions.db-shm",
        "fixtures.json",
        "ws-capture.json",
        "ws-replay.json",
    ):
        path = tmp_root / name
        if path.exists():
            path.unlink()


def prepare_oracle_env(tmp_root: Path, oracle_root: Path, group: str = "base") -> dict[str, str]:
    """Set deterministic, offline oracle config before importing backend.app."""
    if group not in GROUP_CONFIGS:
        raise SystemExit(f"unknown case group: {group}")
    tmp_root.mkdir(parents=True, exist_ok=True)
    for name in ("data", "compile-cache", "run"):
        (tmp_root / name).mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    existing_pythonpath = env.get("PYTHONPATH", "")
    env.update({
        "TMPDIR": str(tmp_root / "run"),
        "PYTHONPATH": str(oracle_root)
        + (os.pathsep + existing_pythonpath if existing_pythonpath else ""),
        "PYTHONDONTWRITEBYTECODE": "1",
        # Store isolation: never touch /data or the user's home.
        "PYNE_DATA_DIR": str(tmp_root / "data"),
        "API_KEY_STORE": str(tmp_root / "api_keys.json"),
        "API_KEY_STORE_SQLITE": str(tmp_root / "api_keys.db"),
        "STORE_BACKEND": "sqlite",
        "PYNE_SESSION_DB": str(tmp_root / "sessions.db"),
        # No runner, no scheduler, no debug, no binary WS encoding.
        "PYNE_RUNNER": "0",
        "PYNE_RUNNER_SCHEDULER": "0",
        "PYNE_DEBUG": "0",
        "PYNE_AXB1_ENABLED": "0",
        "FREE_TIER_LIMITS": "0",
        "ALLOW_API_KEY_QUERY": "0",
        "PYNE_FEED_SOURCE": "internal",
        # Admin is explicit per group: set for minting, empty for fail-closed.
        "ADMIN_TOKEN": GROUP_CONFIGS[group]["ADMIN_TOKEN"],
        # Keep the compile disk cache under the temp root.
        "PYNE_COMPILE_CACHE_DIR": str(tmp_root / "compile-cache"),
    })
    os.environ.update(env)
    return env


def import_oracle(oracle_root: Path):
    """Import the Flask app after prepare_oracle_env(); no server is started."""
    root = str(oracle_root)
    if root not in sys.path:
        sys.path.insert(0, root)
    from backend.app import app  # noqa: PLC0415 - deliberate late import

    app.config.update(TESTING=True)
    return app


# ---------------------------------------------------------------------------
# Schema validation
# ---------------------------------------------------------------------------


def load_schema(ref: str) -> dict:
    path = SCHEMAS_DIR / ref
    return json.loads(path.read_text(encoding="utf-8"))


def validate_against_schema(payload: Any, ref: str, case_id: str) -> None:
    try:
        from jsonschema import Draft202012Validator
    except ImportError as exc:  # pragma: no cover - environment guard
        raise SystemExit("jsonschema is required for the contract harness") from exc

    schema = load_schema(ref)
    Draft202012Validator.check_schema(schema)
    errors = sorted(Draft202012Validator(schema).iter_errors(payload), key=lambda e: list(e.path))
    if errors:
        first = errors[0]
        where = "$" + "".join(f"[{p!r}]" for p in first.path)
        raise SystemExit(f"{case_id}: response does not match {ref} at {where}: {first.message}")


# ---------------------------------------------------------------------------
# Replay, placeholders and fixtures
# ---------------------------------------------------------------------------


def replay(client, request: dict):
    method = request["method"].upper()
    path = request["path"]
    query = request.get("query") or {}
    headers = request.get("headers") or {}
    body = request.get("json")
    if method == "GET":
        return client.get(path, query_string=query, headers=headers)
    if method == "POST":
        return client.post(path, json=body, headers=headers)
    if method == "PUT":
        return client.put(path, query_string=query, json=body, headers=headers)
    if method == "DELETE":
        return client.delete(path, query_string=query, json=body, headers=headers)
    raise SystemExit(f"unsupported method in case: {method}")


def response_record(resp, tmp_root: Path) -> dict:
    return {
        "status": resp.status_code,
        "headers": {"content-type": resp.headers.get("Content-Type", "")},
        "json": normalize(resp.get_json(silent=True), tmp_root),
    }


def substitute(value: Any, ctx: dict[str, Any]) -> Any:
    """Replace ``$NAME`` tokens in strings; never persist the resolved value."""
    if isinstance(value, dict):
        return {k: substitute(v, ctx) for k, v in value.items()}
    if isinstance(value, list):
        return [substitute(v, ctx) for v in value]
    if isinstance(value, str):
        out = value
        for name, replacement in ctx.items():
            token = "$" + name
            if token in out:
                out = out.replace(token, str(replacement))
        return out
    return value


def _pointer(payload: Any, pointer: str) -> Any:
    current = payload
    for part in pointer.strip("/").split("/"):
        if not part:
            continue
        part = part.replace("~1", "/").replace("~0", "~")
        if isinstance(current, dict):
            current = current[part]
        elif isinstance(current, list):
            current = current[int(part)]
        else:
            raise KeyError(f"cannot walk {pointer!r} at {part!r}")
    return current


def apply_extract(spec: dict, payload: Any, ctx: dict[str, Any]) -> None:
    for name, pointer in (spec.get("extract") or {}).items():
        ctx[name] = _pointer(payload, pointer)


def assert_no_secrets(record: dict, ctx: dict[str, Any], case_id: str) -> None:
    secrets = [
        str(ctx[name])
        for name in ("API_KEY", "LEGACY_API_KEY", "KEY_ID", "SESSION_ID", "DATA_SESSION_ID")
        if ctx.get(name)
    ]

    def walk(value: Any) -> None:
        if isinstance(value, dict):
            for item in value.values():
                walk(item)
        elif isinstance(value, list):
            for item in value:
                walk(item)
        elif isinstance(value, str):
            for secret in secrets:
                if len(secret) >= 8 and secret in value:
                    raise SystemExit(f"{case_id}: secret leaked into the corpus")

    walk(record)


def fixtures_path(tmp_root: Path) -> Path:
    return tmp_root / "fixtures.json"


def load_fixtures(tmp_root: Path) -> dict[str, Any]:
    path = fixtures_path(tmp_root)
    if not path.is_file():
        return {}
    return json.loads(path.read_text(encoding="utf-8"))


def save_fixtures(tmp_root: Path, fixtures: dict[str, Any]) -> None:
    path = fixtures_path(tmp_root)
    path.write_text(json.dumps(fixtures, indent=2) + "\n", encoding="utf-8")
    os.chmod(path, 0o600)


def insert_legacy_key(tmp_root: Path) -> None:
    """Seed a legacy ``pyn_`` row (PBKDF2-only, no fingerprint) in SQLite."""
    db_path = tmp_root / "api_keys.db"
    if not db_path.is_file():
        raise SystemExit("legacy fixture needs the SQLite key store created by create_key")
    key_hash = "v2:" + hashlib.pbkdf2_hmac(
        "sha256",
        LEGACY_API_KEY.encode("utf-8"),
        b"pynescript-api-key-store",
        100_000,
    ).hex()
    conn = sqlite3.connect(str(db_path))
    try:
        conn.execute(
            "INSERT OR REPLACE INTO api_keys"
            " (key_hash, key_fingerprint, key_id, tier, calls_used, calls_limit, created_at, last_used)"
            " VALUES (?, ?, ?, ?, 0, ?, ?, 0)",
            (key_hash, "", LEGACY_KEY_ID, "hobby", 5000, 1700000000.0),
        )
        conn.commit()
    finally:
        conn.close()


def _group_cases(group: str) -> list[dict]:
    return [spec for spec in CASE_SPECS if spec["group"] == group]


def _fixture_ctx(fixtures: dict[str, Any]) -> dict[str, Any]:
    """Map on-disk fixture names to request placeholder names."""
    ctx: dict[str, Any] = {}
    if fixtures.get("api_key"):
        ctx["API_KEY"] = fixtures["api_key"]
    if fixtures.get("key_id"):
        ctx["KEY_ID"] = fixtures["key_id"]
    if fixtures.get("legacy_api_key"):
        ctx["LEGACY_API_KEY"] = fixtures["legacy_api_key"]
    return ctx


def _run_cases(cases: list[dict], group: str, tmp_root: Path, oracle_root: Path,
               fixtures: dict[str, Any]) -> list[dict]:
    prepare_oracle_env(tmp_root, oracle_root, group)
    app = import_oracle(oracle_root)
    install_provider_fake()
    client = app.test_client()
    ctx: dict[str, Any] = _fixture_ctx(fixtures)

    records: list[dict] = []
    for spec in cases:
        request = substitute(spec["request"], ctx)
        resp = replay(client, request)
        raw = resp.get_json(silent=True)
        if raw is not None and spec.get("response_schema"):
            validate_against_schema(raw, spec["response_schema"], spec["id"])
        apply_extract(spec, raw or {}, ctx)

        record = {
            "id": spec["id"],
            "description": spec["description"],
            "group": spec["group"],
            "order": spec["order"],
            "route": spec["route"],
            "request": spec["request"],
            "expected": response_record(resp, tmp_root),
            "response_schema": spec.get("response_schema"),
            "normalization": NORMALIZATION,
        }
        assert_no_secrets(record, ctx, spec["id"])
        records.append(record)
        print(f"captured {spec['id']}: HTTP {resp.status_code}")

    if group == "admin":
        insert_legacy_key(tmp_root)
        save_fixtures(tmp_root, {
            "api_key": ctx["API_KEY"],
            "key_id": ctx["KEY_ID"],
            "legacy_api_key": LEGACY_API_KEY,
        })
    return records


def capture_group(group: str, out_path: Path, oracle_root: Path, tmp_root: Path) -> None:
    fixtures = load_fixtures(tmp_root)
    records = _run_cases(_group_cases(group), group, tmp_root, oracle_root, fixtures)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(records, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def replay_group(group: str, out_path: Path, oracle_root: Path, tmp_root: Path) -> None:
    fixtures = load_fixtures(tmp_root)
    prepare_oracle_env(tmp_root, oracle_root, group)
    app = import_oracle(oracle_root)
    install_provider_fake()
    client = app.test_client()
    ctx: dict[str, Any] = _fixture_ctx(fixtures)

    actual: dict[str, dict] = {}
    for spec in _group_cases(group):
        request = substitute(spec["request"], ctx)
        resp = replay(client, request)
        raw = resp.get_json(silent=True)
        if raw is not None and spec.get("response_schema"):
            validate_against_schema(raw, spec["response_schema"], spec["id"])
        apply_extract(spec, raw or {}, ctx)
        actual[spec["id"]] = response_record(resp, tmp_root)

    if group == "admin":
        insert_legacy_key(tmp_root)
        save_fixtures(tmp_root, {
            "api_key": ctx["API_KEY"],
            "key_id": ctx["KEY_ID"],
            "legacy_api_key": LEGACY_API_KEY,
        })
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(actual, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _run_group_subprocess(mode: str, group: str, out_path: Path,
                          oracle_root: Path, tmp_root: Path) -> None:
    cmd = [
        sys.executable, str(Path(__file__).resolve()),
        f"--{mode}-group", group,
        "--group-out", str(out_path),
        "--oracle-root", str(oracle_root),
        "--tmp-root", str(tmp_root),
    ]
    proc = subprocess.run(cmd, env=os.environ.copy(), text=True, capture_output=True, timeout=900)
    if proc.returncode != 0:
        raise SystemExit(
            f"{mode} group {group} failed ({proc.returncode})\n{proc.stdout}\n{proc.stderr}"
        )
    if proc.stdout:
        print(proc.stdout, end="")


def replay_groups(cases: list[dict], oracle_root: Path, tmp_root: Path,
                  reset: bool = True) -> dict[str, dict]:
    if reset:
        reset_tmp_state(tmp_root)
    actual: dict[str, dict] = {}
    for group in GROUP_ORDER:
        out_path = tmp_root / f"replay-{group}.json"
        _run_group_subprocess("replay", group, out_path, oracle_root, tmp_root)
        actual.update(json.loads(out_path.read_text(encoding="utf-8")))
    return actual


def emit_normalized(cases: list[dict], out_path: Path, oracle_root: Path, tmp_root: Path) -> None:
    reset_tmp_state(tmp_root)
    actual = replay_groups(cases, oracle_root, tmp_root, reset=False)
    from contract_ws import replay_ws  # noqa: PLC0415 - avoid the import cycle

    ws_actual = replay_ws(tmp_root, oracle_root)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(
        json.dumps({"http": actual, "ws": ws_actual}, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


# ---------------------------------------------------------------------------
# Capture
# ---------------------------------------------------------------------------


def capture(cases: list[dict], out_dir: Path, oracle_root: Path, tmp_root: Path) -> None:
    reset_tmp_state(tmp_root)
    records: list[dict] = []
    for group in GROUP_ORDER:
        out_path = tmp_root / f"group-{group}.json"
        _run_group_subprocess("capture", group, out_path, oracle_root, tmp_root)
        records.extend(json.loads(out_path.read_text(encoding="utf-8")))

    out_dir.mkdir(parents=True, exist_ok=True)
    for record in records:
        path = out_dir / f"{record['id']}.json"
        path.write_text(json.dumps(record, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    # WebSocket transcripts need the admin-minted key, so they run after the
    # HTTP groups against the same temp root.
    from contract_ws import run_ws_subprocess, write_corpus  # noqa: PLC0415

    ws_records = run_ws_subprocess(tmp_root / "ws-capture.json", tmp_root, oracle_root)
    write_corpus(ws_records)

    index = {
        "contract": "pyne-zig backend phase 0c cases",
        "version": 3,
        "normalization": NORMALIZATION,
        "no_network": True,
        "oracle": "Flask app.test_client()",
        "groups": GROUP_ORDER,
        "cases": [
            {
                "id": record["id"],
                "description": record["description"],
                "group": record["group"],
                "order": record["order"],
                "route": record["route"],
                "response_schema": record.get("response_schema"),
            }
            for record in records
        ],
    }
    (out_dir / "index.json").write_text(
        json.dumps(index, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    print(f"wrote {len(records)} cases to {out_dir}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--oracle-root", default=None, help="pynescript checkout root")
    parser.add_argument("--out", default=str(CASES_DIR), help="case output directory")
    parser.add_argument("--tmp-root", default=os.environ.get("OO_CONTRACT_TMP", str(DEFAULT_TMP_ROOT)),
                        help="temp/cache root (default /mnt/data/tmp/oo-p0b)")
    parser.add_argument("--capture-group", default=None, help=argparse.SUPPRESS)
    parser.add_argument("--replay-group", default=None, help=argparse.SUPPRESS)
    parser.add_argument("--group-out", default=None, help=argparse.SUPPRESS)
    parser.add_argument("--ws-out", default=None, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)

    oracle_root = resolve_oracle_root(args.oracle_root)
    tmp_root = ensure_tmp_root(args.tmp_root)

    if args.ws_out:
        from contract_ws import capture_ws  # noqa: PLC0415

        capture_ws(Path(args.ws_out).resolve(), tmp_root, oracle_root)
        return 0

    if args.capture_group or args.replay_group:
        group = args.capture_group or args.replay_group
        if group not in GROUP_CONFIGS:
            raise SystemExit(f"unknown group: {group}")
        if not args.group_out:
            raise SystemExit("--group-out is required for group runs")
        out_path = Path(args.group_out).resolve()
        if args.capture_group:
            capture_group(group, out_path, oracle_root, tmp_root)
        else:
            replay_group(group, out_path, oracle_root, tmp_root)
        return 0

    capture(CASE_SPECS, Path(args.out), oracle_root, tmp_root)
    return 0


if __name__ == "__main__":
    # Let ``contract_ws`` import this module by name without a second copy.
    sys.modules.setdefault("contract_capture", sys.modules[__name__])
    raise SystemExit(main())
