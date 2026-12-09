#!/usr/bin/env python3
"""Capture the Python backend contract with Flask's in-process test client.

Phase 0b extends the phase-0a corpus to every Zig-owned HTTP route; phase 0c
adds the three WebSocket transcripts (driven with an in-process fake
transport) and the provider-fake success paths for ``POST /data/series/fetch``
and ``POST /data/session/<id>/tick``.  Phase 0d adds the offline sidecar
contract: the five LSP bridge routes (driven in-process), the two Git OAuth
proxy routes (with a fake HTTP client), the five datafeed gateway routes, and
the standalone datafeed root.  Phase 0e completes the sidecar surface: the
eight runner/cron routes (with a temp SQLite runner store, the scheduler off,
and no webhook delivery) and the three preview/backtest routes (fixed inline
bars, in-memory Agg rendering).  The script imports the oracle app, drives it
through ``app.test_client()`` (HTTP) or the inner WS handler (fake socket),
normalizes volatile fields, and writes the safe cases under
``tests/contract/``.  It never starts a server and never opens a network
socket.

Cases are split into environment groups because Flask reads ``ADMIN_TOKEN``,
``PYNE_RUNNER``, and the key-store backend at import/request time:

* ``admin``       -- ``ADMIN_TOKEN`` set; mints the ``pyn_v2_`` key through
  ``POST /auth/create_key`` and seeds one legacy ``pyn_`` row.
* ``base``        -- ``ADMIN_TOKEN`` unset (admin fail-closed); reuses the
  SQLite key store and runs the public, session, data-series, auth, LSP,
  OAuth, and preview/backtest cases.
* ``datafeed``    -- the standalone ``backend.datafeed_app`` app (not the main
  app); reuses the minted key for the session bind/unbind cases.
* ``runner``      -- ``PYNE_RUNNER=1``, ``PYNE_RUNNER_SCHEDULER=0``,
  ``ADMIN_TOKEN`` set, temp SQLite runner store; success plus fail-closed
  cases for the eight runner/cron routes.
* ``runner_open`` -- ``PYNE_RUNNER=1``, ``ADMIN_TOKEN`` unset; proves the
  local/dev fail-open write branch in its own subprocess.

Each group runs in its own subprocess against a shared temp root so the
environment is read fresh.  Raw keys and session ids never reach the corpus:
requests use ``$API_KEY`` / ``$SESSION_ID`` placeholders and expected JSON is
normalized to ``<api_key>`` / ``<session_id>``.  Phase 0d adds secret-shaped
OAuth fields (``device_code``, ``user_code``, ``access_token``,
``refresh_token``) to the same placeholder scheme.

Run from the pyne-zig repo root:

    python3 scripts/contract_capture.py

The oracle root defaults to the sibling ``pynescript`` checkout; override it
with ``--oracle-root`` or ``PYNESCRIPT_ROOT``.  Every temp/cache path defaults
under ``/mnt/data/tmp/oo-p0e``; override with ``OO_CONTRACT_TMP``.
"""
from __future__ import annotations

import argparse
import base64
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
DEFAULT_TMP_ROOT = Path("/mnt/data/tmp/oo-p0e")
ALLOWED_TMP_ROOT = Path("/mnt/data/tmp")

NORMALIZATION = "rules-v5"
ADMIN_TOKEN = "contract-admin-token"
LEGACY_API_KEY = "pyn_contract_legacy_key_0001"
LEGACY_KEY_ID = "contractlegacy0001"

# Phase-0d fixture values.  They are resolved in memory by ``substitute`` and
# never persisted: the case request keeps the ``$NAME`` placeholder.
OAUTH_CLIENT_ID = "contract-oauth-client"
OAUTH_DEVICE_CODE = "contract-device-code"
DATAFEED_API_KEY = "contract-datafeed-api-key"
DATAFEED_SECRET = "contract-datafeed-secret"
OVERSIZE_SOURCE = "a" * (256 * 1024 + 1)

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

# Phase-0e runner fixture: a minimal indicator evaluated by the real runtime
# against the oracle's own seeded mock provider (no harness fake).
RUNNER_SCRIPT = """//@version=6
indicator("Contract Runner")
plot(close)
"""
RUNNER_BODY = {
    "id": "contract-runner",
    "script": RUNNER_SCRIPT,
    "name": "Contract Runner",
    "symbol": "BTCUSDT",
    "timeframe": "1d",
    "mode": "interpret",
    "enabled": True,
    "data_source": "mock",
    "data_options": {"seed": 7},
    "period": "6mo",
    "max_bars": 5000,
    "webhook_url": "",
    "forward_alerts": False,
    "alert_last_bar": False,
    "alert_batch": False,
    "inputs": {},
    "libraries": [],
}
RUNNER_OPEN_BODY = {
    **RUNNER_BODY,
    "id": "contract-runner-open",
    "name": "Contract Runner Open",
}

# Phase-0e preview fixtures: the same five fixed bars in the columnar shape
# the preview routes consume.  No wall-clock or random source is involved.
PREVIEW_OHLCV = {
    "open": [bar["open"] for bar in BARS],
    "high": [bar["high"] for bar in BARS],
    "low": [bar["low"] for bar in BARS],
    "close": [bar["close"] for bar in BARS],
    "volume": [bar["volume"] for bar in BARS],
}

# Phase-0e backtest fixture: 30 fixed bars with a deterministic sine close.
# The quick-backtest engine uses a 10/20 SMA crossover on ``close`` and starts
# at bar 20, so this series produces exactly one closed trade.
BACKTEST_CLOSE = [round(100 + 10 * math.sin(i / 2.0), 2) for i in range(30)]
BACKTEST_BARS = [
    {
        "time": 1700000000 + i * 86400,
        "open": round(close - 0.5, 2),
        "high": round(close + 1.0, 2),
        "low": round(close - 1.0, 2),
        "close": close,
        "volume": 1000.0 + i,
    }
    for i, close in enumerate(BACKTEST_CLOSE)
]
BACKTEST_OHLCV = {
    key: [bar[key] for bar in BACKTEST_BARS]
    for key in ("open", "high", "low", "close", "volume")
}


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


# ---------------------------------------------------------------------------
# Phase 0d fixtures
# ---------------------------------------------------------------------------

# LSP sources are ordinary Pine text; the handlers parse/lint/convert them
# in-process.  ``LSP_COMPLETION_SOURCE`` ends in ``ta.sm`` so the completion
# list is three items (stable and small); ``close`` on line 2 is a documented
# hover target.  No bars, no pygls server, no workspace state.
LSP_SOURCE = "//@version=6\nindicator(\"Contract\")\nplot(close)\n"
LSP_COMPLETION_SOURCE = LSP_SOURCE + "ta.sm"
LSP_DIAGNOSTICS_ERROR_SOURCE = "plot(\n"
LSP_CONVERT_V4_SOURCE = "//@version=4\nstudy(\"Contract\")\nplot(close)\n"

# Datafeed fake markets: two rows, all required fields, no venue call.
DATAFEED_EXCHANGE = "contractex"
DATAFEED_SYMBOL = "CONTRACT/USDT"
DATAFEED_MARKETS = [
    {"symbol": "CONTRACT/USDT", "base": "CONTRACT", "quote": "USDT", "active": True},
    {"symbol": "CONTRACT/BTC", "base": "CONTRACT", "quote": "BTC", "active": False},
]


class FixedFeedProvider:
    """Deterministic datafeed-gateway provider; candles/markets only."""

    def fetch_ohlcv(self, symbol, timeframe, since=None, limit=None):  # noqa: ANN001, ANN201
        return [list(candle) for candle in FIXED_CANDLES]

    def _get_exchange(self):  # noqa: ANN202
        return self

    def fetch_markets(self):  # noqa: ANN201
        return [dict(market) for market in DATAFEED_MARKETS]


class FailingFeedProvider:
    """Provider stand-in that fails before any venue is constructed."""

    def fetch_ohlcv(self, *args, **kwargs):  # noqa: ANN002, ANN003, ANN201
        raise RuntimeError("contract provider offline")

    def _get_exchange(self):  # noqa: ANN202
        raise RuntimeError("contract provider offline")


# The provider fake is selected per case.  ``none`` proves the 503
# "CCXT not installed" branch, ``failing`` proves the 502 branch, and
# ``fixed`` supplies deterministic candles/markets.  No mode constructs a
# CCXT exchange object or opens a socket.
DATAFEED_PROVIDER_MODE: dict[str, str] = {"mode": "none"}


def _fake_make_provider(exchange, credentials=None, market="spot"):  # noqa: ANN001, ANN202
    mode = DATAFEED_PROVIDER_MODE["mode"]
    if mode == "none":
        return None
    if mode == "failing":
        return FailingFeedProvider()
    if mode == "fixed":
        return FixedFeedProvider()
    raise AssertionError(f"unknown datafeed provider mode: {mode}")


def install_datafeed_fake() -> None:
    """Patch the datafeed gateway provider seam inside this subprocess.

    Only ``backend.api.datafeed._make_provider`` is replaced.  The datafeed
    routes call ``_resolve_session(owner, exchange, cred)`` with the real
    three-argument signature, so no session shim is installed here.  The fake
    returns ``None`` (503), a provider that raises (502), or fixed data (200).
    """
    from backend.api import datafeed  # noqa: PLC0415 - after the oracle import

    datafeed._make_provider = _fake_make_provider


# OAuth fake modes are selected per case.  The fake is the only HTTP client
# the OAuth routes can reach in the harness; it never opens a socket.
OAUTH_FAKE_MODE: dict[str, str] = {"mode": "start_success"}


def _fake_post_form(url: str, params: dict[str, str]) -> tuple[int, dict[str, Any]]:
    mode = OAUTH_FAKE_MODE["mode"]
    if "device/code" in url:
        if mode == "start_success":
            if params.get("client_id") != OAUTH_CLIENT_ID:
                raise AssertionError("oauth start did not forward client_id")
            return 200, {
                "device_code": "contract-fake-device-code",
                "user_code": "CONTRACT-CODE",
                "verification_uri": "https://github.com/login/device",
                "expires_in": 900,
                "interval": 5,
            }
        if mode == "start_error":
            return 400, {"error": "invalid_client", "error_description": "contract fake"}
        raise AssertionError(f"unknown oauth start mode: {mode}")
    if "access_token" in url:
        if params.get("device_code") != OAUTH_DEVICE_CODE:
            raise AssertionError("oauth poll did not forward device_code")
        if mode == "poll_pending":
            return 200, {
                "error": "authorization_pending",
                "error_description": "contract pending",
                "interval": 5,
            }
        if mode == "poll_success":
            return 200, {
                "access_token": "contract-fake-access-token",
                "token_type": "bearer",
                "scope": "repo read:user",
            }
        if mode == "poll_error":
            return 200, {}
        raise AssertionError(f"unknown oauth poll mode: {mode}")
    raise AssertionError(f"unexpected oauth upstream url: {url}")


def install_oauth_fake() -> None:
    """Replace the OAuth module's HTTP client with :func:`_fake_post_form`.

    ``backend.api.git_oauth._post_form`` is the only function that calls
    ``urllib.request.urlopen``.  Replacing it is the complete network cut for
    both device routes; the route, status, code and envelope code is untouched.
    """
    from backend.api import git_oauth  # noqa: PLC0415 - after the oracle import

    git_oauth._post_form = _fake_post_form


def apply_case_fake(spec: dict[str, Any]) -> None:
    """Select the fake mode named by a case before it is replayed."""
    fake = spec.get("fake") or {}
    if "oauth" in fake:
        OAUTH_FAKE_MODE["mode"] = fake["oauth"]
    if "datafeed_provider" in fake:
        DATAFEED_PROVIDER_MODE["mode"] = fake["datafeed_provider"]


def _install_group_fakes(group: str) -> None:
    if group in RUNNER_GROUPS:
        # The runner group needs no fake: its bars come from the oracle's own
        # seeded mock provider and no webhook is configured.
        return
    if GROUP_CONFIGS[group].get("app") == "datafeed":
        install_datafeed_fake()
        return
    install_provider_fake()
    install_oauth_fake()


def _assert_runner_offline(group: str) -> None:
    """Prove the runner group really has the scheduler off and no thread."""
    if group not in RUNNER_GROUPS:
        return
    import threading  # noqa: PLC0415 - only needed for the runner guard

    from backend.runner import runner_enabled  # noqa: PLC0415
    from backend.runner import scheduler_enabled  # noqa: PLC0415

    if not runner_enabled():
        raise SystemExit(f"{group}: PYNE_RUNNER is not enabled")
    if scheduler_enabled():
        raise SystemExit(f"{group}: PYNE_RUNNER_SCHEDULER is enabled")
    if any(thread.name == "pyne-runner" for thread in threading.enumerate()):
        raise SystemExit(f"{group}: pyne-runner scheduler thread started")


# Environment groups.  ADMIN_TOKEN and PYNE_RUNNER are read per request (and
# per import) by the oracle; each group runs in a fresh process so fail-closed
# and success are both honest.  The ``ws`` group only drives the socket-free WS
# handlers and reads the key store the admin group wrote.  The ``datafeed``
# group imports the standalone datafeed app, not the main app.  The runner
# groups turn the runner on with separate temp SQLite stores and the scheduler
# off; ``runner_open`` proves the local/dev branch where an unset ADMIN_TOKEN
# leaves writes open.
GROUP_CONFIGS: dict[str, dict[str, str]] = {
    "admin": {"ADMIN_TOKEN": ADMIN_TOKEN, "app": "main"},
    "base": {"ADMIN_TOKEN": "", "app": "main"},
    "ws": {"ADMIN_TOKEN": "", "app": "main"},
    "datafeed": {"ADMIN_TOKEN": "", "app": "datafeed"},
    "runner": {
        "ADMIN_TOKEN": ADMIN_TOKEN,
        "app": "main",
        "runner": "1",
        "runner_db": "runner.db",
    },
    "runner_open": {
        "ADMIN_TOKEN": "",
        "app": "main",
        "runner": "1",
        "runner_db": "runner-open.db",
    },
}
GROUP_ORDER = ["admin", "base", "datafeed", "runner", "runner_open"]
RUNNER_GROUPS = {"runner", "runner_open"}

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

    # ── base group: LSP HTTP bridge (phase 0d) ────────────────────────────
    {
        "id": "post_lsp_completion_success",
        "description": "POST /lsp/completion at the end of `ta.sm` returns three items.",
        "group": "base",
        "order": 600,
        "route": "POST /lsp/completion",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/completion",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": LSP_COMPLETION_SOURCE, "line": 3, "character": 5},
        },
        "response_schema": "response/lsp_completion.schema.json",
    },
    {
        "id": "post_lsp_completion_missing_source",
        "description": "POST /lsp/completion without source: 400 source string required.",
        "group": "base",
        "order": 610,
        "route": "POST /lsp/completion",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/completion",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"line": 0, "character": 0},
        },
        "response_schema": "response/lsp_completion.schema.json",
    },
    {
        "id": "post_lsp_completion_oversize",
        "description": "POST /lsp/completion with a 256 KiB+ source: 413 SOURCE_TOO_LARGE.",
        "group": "base",
        "order": 620,
        "route": "POST /lsp/completion",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/completion",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": "$OVERSIZE_SOURCE", "line": 0, "character": 0},
        },
        "response_schema": "response/lsp_completion.schema.json",
    },
    {
        "id": "post_lsp_hover_success",
        "description": "POST /lsp/hover on `close` returns the variable documentation and range.",
        "group": "base",
        "order": 630,
        "route": "POST /lsp/hover",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/hover",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": LSP_SOURCE, "line": 2, "character": 6},
        },
        "response_schema": "response/lsp_hover.schema.json",
    },
    {
        "id": "post_lsp_hover_missing_source",
        "description": "POST /lsp/hover without source: 400 source string required.",
        "group": "base",
        "order": 640,
        "route": "POST /lsp/hover",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/hover",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/lsp_hover.schema.json",
    },
    {
        "id": "post_lsp_diagnostics_success",
        "description": "POST /lsp/diagnostics on a clean v6 script returns ok true and no diagnostics.",
        "group": "base",
        "order": 650,
        "route": "POST /lsp/diagnostics",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/diagnostics",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": LSP_SOURCE},
        },
        "response_schema": "response/lsp_diagnostics.schema.json",
    },
    {
        "id": "post_lsp_diagnostics_lint_error",
        "description": "POST /lsp/diagnostics on `plot(` returns ok false with syntax/version diagnostics.",
        "group": "base",
        "order": 660,
        "route": "POST /lsp/diagnostics",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/diagnostics",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": LSP_DIAGNOSTICS_ERROR_SOURCE},
        },
        "response_schema": "response/lsp_diagnostics.schema.json",
    },
    {
        "id": "post_lsp_diagnostics_missing_source",
        "description": "POST /lsp/diagnostics without source: 400 source string required.",
        "group": "base",
        "order": 670,
        "route": "POST /lsp/diagnostics",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/diagnostics",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/lsp_diagnostics.schema.json",
    },
    {
        "id": "post_lsp_diagnostics_oversize",
        "description": "POST /lsp/diagnostics with a 256 KiB+ source: 413 SOURCE_TOO_LARGE.",
        "group": "base",
        "order": 680,
        "route": "POST /lsp/diagnostics",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/diagnostics",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": "$OVERSIZE_SOURCE"},
        },
        "response_schema": "response/lsp_diagnostics.schema.json",
    },
    {
        "id": "post_lsp_preevaluate_success",
        "description": "POST /lsp/preevaluate is the same handler as /lsp/diagnostics.",
        "group": "base",
        "order": 690,
        "route": "POST /lsp/preevaluate",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/preevaluate",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": LSP_SOURCE},
        },
        "response_schema": "response/lsp_diagnostics.schema.json",
    },
    {
        "id": "post_lsp_preevaluate_missing_source",
        "description": "POST /lsp/preevaluate without source: 400 source string required.",
        "group": "base",
        "order": 700,
        "route": "POST /lsp/preevaluate",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/preevaluate",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/lsp_diagnostics.schema.json",
    },
    {
        "id": "post_lsp_convert_v4",
        "description": "POST /lsp/convert rewrites a v4 study to v6 and reports changed true.",
        "group": "base",
        "order": 710,
        "route": "POST /lsp/convert",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/convert",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": LSP_CONVERT_V4_SOURCE},
        },
        "response_schema": "response/lsp_convert.schema.json",
    },
    {
        "id": "post_lsp_convert_v6",
        "description": "POST /lsp/convert on a v6 script reports changed false.",
        "group": "base",
        "order": 720,
        "route": "POST /lsp/convert",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/convert",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"source": LSP_SOURCE},
        },
        "response_schema": "response/lsp_convert.schema.json",
    },
    {
        "id": "post_lsp_convert_missing_source",
        "description": "POST /lsp/convert without source: 400 source string required.",
        "group": "base",
        "order": 730,
        "route": "POST /lsp/convert",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/lsp/convert",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/lsp_convert.schema.json",
    },

    # ── base group: Git OAuth device proxy (phase 0d) ─────────────────────
    {
        "id": "post_git_oauth_start_missing_client",
        "description": "POST /api/git/oauth/device/start without clientId/env: 400 NO_CLIENT_ID.",
        "group": "base",
        "order": 740,
        "route": "POST /api/git/oauth/device/start",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/start",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/oauth_start.schema.json",
    },
    {
        "id": "post_git_oauth_start_success",
        "description": "POST /api/git/oauth/device/start with the fake upstream returns a device-code envelope.",
        "group": "base",
        "order": 750,
        "route": "POST /api/git/oauth/device/start",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/start",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"clientId": "$OAUTH_CLIENT_ID"},
        },
        "response_schema": "response/oauth_start.schema.json",
        "fake": {"oauth": "start_success"},
    },
    {
        "id": "post_git_oauth_start_upstream_error",
        "description": "POST /api/git/oauth/device/start with a failing fake upstream: 502 OAUTH_UPSTREAM.",
        "group": "base",
        "order": 760,
        "route": "POST /api/git/oauth/device/start",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/start",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"clientId": "$OAUTH_CLIENT_ID"},
        },
        "response_schema": "response/oauth_start.schema.json",
        "fake": {"oauth": "start_error"},
    },
    {
        "id": "post_git_oauth_poll_missing_client",
        "description": "POST /api/git/oauth/device/poll without clientId/env: 400 NO_CLIENT_ID.",
        "group": "base",
        "order": 770,
        "route": "POST /api/git/oauth/device/poll",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/poll",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {},
        },
        "response_schema": "response/oauth_poll.schema.json",
    },
    {
        "id": "post_git_oauth_poll_missing_device_code",
        "description": "POST /api/git/oauth/device/poll without device_code: 400 BAD_REQUEST.",
        "group": "base",
        "order": 780,
        "route": "POST /api/git/oauth/device/poll",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/poll",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"clientId": "$OAUTH_CLIENT_ID"},
        },
        "response_schema": "response/oauth_poll.schema.json",
    },
    {
        "id": "post_git_oauth_poll_pending",
        "description": "POST /api/git/oauth/device/poll with a pending fake upstream: 200 status pending.",
        "group": "base",
        "order": 790,
        "route": "POST /api/git/oauth/device/poll",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/poll",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {
                "clientId": "$OAUTH_CLIENT_ID",
                "device_code": "$OAUTH_DEVICE_CODE",
            },
        },
        "response_schema": "response/oauth_poll.schema.json",
        "fake": {"oauth": "poll_pending"},
    },
    {
        "id": "post_git_oauth_poll_success",
        "description": "POST /api/git/oauth/device/poll with an approved fake upstream: 200 success.",
        "group": "base",
        "order": 800,
        "route": "POST /api/git/oauth/device/poll",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/poll",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {
                "clientId": "$OAUTH_CLIENT_ID",
                "device_code": "$OAUTH_DEVICE_CODE",
            },
        },
        "response_schema": "response/oauth_poll.schema.json",
        "fake": {"oauth": "poll_success"},
    },
    {
        "id": "post_git_oauth_poll_upstream_error",
        "description": "POST /api/git/oauth/device/poll with an empty fake upstream: 502 OAUTH_UPSTREAM.",
        "group": "base",
        "order": 810,
        "route": "POST /api/git/oauth/device/poll",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/api/git/oauth/device/poll",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {
                "clientId": "$OAUTH_CLIENT_ID",
                "device_code": "$OAUTH_DEVICE_CODE",
            },
        },
        "response_schema": "response/oauth_poll.schema.json",
        "fake": {"oauth": "poll_error"},
    },

    # ── base group: preview/backtest sidecar (phase 0e) ───────────────────
    {
        "id": "post_preview_chart_success",
        "description": "POST /preview/chart line render with five fixed bars; base64 PNG normalized.",
        "group": "base",
        "order": 820,
        "route": "POST /preview/chart",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/preview/chart",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {
                "script": "plot(close)",
                "data": PREVIEW_OHLCV,
                "options": {
                    "type": "line",
                    "color": "#2196F3",
                    "show_volume": False,
                    "width": 600,
                    "height": 300,
                },
            },
        },
        "response_schema": "response/preview_chart.schema.json",
        "assert_png": True,
    },
    {
        "id": "post_preview_chart_ohlcv_success",
        "description": "POST /preview/chart OHLCV render with the same five fixed bars.",
        "group": "base",
        "order": 830,
        "route": "POST /preview/chart",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/preview/chart",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {
                "script": "plot(close)",
                "data": PREVIEW_OHLCV,
                "options": {"type": "ohlcv", "width": 600, "height": 300},
            },
        },
        "response_schema": "response/preview_chart.schema.json",
        "assert_png": True,
    },
    {
        "id": "post_preview_chart_no_data",
        "description": "POST /preview/chart with an empty body: 400 NO_DATA.",
        "group": "base",
        "order": 840,
        "route": "POST /preview/chart",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/preview/chart",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {},
        },
        "response_schema": "response/preview_chart.schema.json",
    },
    {
        "id": "post_preview_chart_no_close",
        "description": "POST /preview/chart with data but no close column: 400 NO_CLOSE_DATA.",
        "group": "base",
        "order": 850,
        "route": "POST /preview/chart",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/preview/chart",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {"data": {"open": [100.0, 101.0]}},
        },
        "response_schema": "response/preview_chart.schema.json",
    },
    {
        "id": "post_preview_indicator_success",
        "description": "POST /preview/indicator SMA(3) over five fixed closes; base64 PNG normalized.",
        "group": "base",
        "order": 860,
        "route": "POST /preview/indicator",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/preview/indicator",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {
                "expression": "ta.sma(close, 3)",
                "data": {"close": PREVIEW_OHLCV["close"]},
            },
        },
        "response_schema": "response/preview_indicator.schema.json",
        "assert_png": True,
    },
    {
        "id": "post_preview_indicator_no_data",
        "description": "POST /preview/indicator with an empty body: 400 NO_DATA.",
        "group": "base",
        "order": 870,
        "route": "POST /preview/indicator",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/preview/indicator",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {},
        },
        "response_schema": "response/preview_indicator.schema.json",
    },
    {
        "id": "post_backtest_quick_success",
        "description": "POST /backtest/quick over 30 fixed bars; one deterministic SMA-crossover trade.",
        "group": "base",
        "order": 880,
        "route": "POST /backtest/quick",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/backtest/quick",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {
                "script": STRATEGY,
                "data": BACKTEST_OHLCV,
                "initial_capital": 10000.0,
                "mock_data": False,
                "mock_bars": 252,
            },
        },
        "response_schema": "response/backtest_quick.schema.json",
        "assert_png": True,
    },
    {
        "id": "post_backtest_quick_no_script",
        "description": "POST /backtest/quick with data but no script: 400 NO_SCRIPT.",
        "group": "base",
        "order": 890,
        "route": "POST /backtest/quick",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/backtest/quick",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {
                "data": BACKTEST_OHLCV,
                "initial_capital": 10000.0,
                "mock_data": False,
            },
        },
        "response_schema": "response/backtest_quick.schema.json",
    },
    {
        "id": "post_backtest_quick_no_data",
        "description": "POST /backtest/quick with a script but no data and mock_data false: 400 NO_DATA.",
        "group": "base",
        "order": 895,
        "route": "POST /backtest/quick",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/backtest/quick",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "Authorization": "Bearer $API_KEY",
            },
            "json": {
                "script": STRATEGY,
                "data": {},
                "initial_capital": 10000.0,
                "mock_data": False,
            },
        },
        "response_schema": "response/backtest_quick.schema.json",
    },
    {
        "id": "get_runner_scripts_disabled",
        "description": "GET /scripts with PYNE_RUNNER=0: 404 RUNNER_DISABLED.",
        "group": "base",
        "order": 899,
        "route": "GET /scripts",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/scripts",
            "query": {},
            "headers": {},
            "json": None,
        },
        "response_schema": "response/runner_scripts.schema.json",
    },

    # ── datafeed group: standalone datafeed app (phase 0d) ───────────────
    {
        "id": "get_datafeed_health",
        "description": "GET /datafeed/health on the standalone app: ok, ccxt false, no sessions.",
        "group": "datafeed",
        "order": 900,
        "route": "GET /datafeed/health",
        "app": "datafeed",
        "request": {"method": "GET", "path": "/datafeed/health", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/datafeed_health.schema.json",
    },
    {
        "id": "get_datafeed_ohlcv_missing_exchange",
        "description": "GET /datafeed/ohlcv without exchange: 400 exchange and symbol are required.",
        "group": "datafeed",
        "order": 910,
        "route": "GET /datafeed/ohlcv",
        "app": "datafeed",
        "request": {"method": "GET", "path": "/datafeed/ohlcv", "query": {}, "headers": {}, "json": None},
        "response_schema": None,
    },
    {
        "id": "get_datafeed_ohlcv_missing_symbol",
        "description": "GET /datafeed/ohlcv without symbol: 400 exchange and symbol are required.",
        "group": "datafeed",
        "order": 920,
        "route": "GET /datafeed/ohlcv",
        "app": "datafeed",
        "request": {
            "method": "GET",
            "path": "/datafeed/ohlcv",
            "query": {"exchange": DATAFEED_EXCHANGE},
            "headers": {},
            "json": None,
        },
        "response_schema": None,
    },
    {
        "id": "get_datafeed_ohlcv_provider_unavailable",
        "description": "GET /datafeed/ohlcv with a missing provider: 503 Data provider not installed.",
        "group": "datafeed",
        "order": 930,
        "route": "GET /datafeed/ohlcv",
        "app": "datafeed",
        "request": {
            "method": "GET",
            "path": "/datafeed/ohlcv",
            "query": {
                "exchange": DATAFEED_EXCHANGE,
                "symbol": DATAFEED_SYMBOL,
                "timeframe": "1h",
            },
            "headers": {},
            "json": None,
        },
        "response_schema": None,
        "fake": {"datafeed_provider": "none"},
    },
    {
        "id": "get_datafeed_ohlcv_provider_failure",
        "description": "GET /datafeed/ohlcv with a failing provider: 502 Failed to fetch OHLCV data.",
        "group": "datafeed",
        "order": 940,
        "route": "GET /datafeed/ohlcv",
        "app": "datafeed",
        "request": {
            "method": "GET",
            "path": "/datafeed/ohlcv",
            "query": {
                "exchange": DATAFEED_EXCHANGE,
                "symbol": DATAFEED_SYMBOL,
                "timeframe": "1h",
            },
            "headers": {},
            "json": None,
        },
        "response_schema": None,
        "fake": {"datafeed_provider": "failing"},
    },
    {
        "id": "get_datafeed_ohlcv_success",
        "description": "GET /datafeed/ohlcv with the fixed provider returns the five fixture bars.",
        "group": "datafeed",
        "order": 950,
        "route": "GET /datafeed/ohlcv",
        "app": "datafeed",
        "request": {
            "method": "GET",
            "path": "/datafeed/ohlcv",
            "query": {
                "exchange": DATAFEED_EXCHANGE,
                "symbol": DATAFEED_SYMBOL,
                "timeframe": "1h",
                "limit": "10",
            },
            "headers": {},
            "json": None,
        },
        "response_schema": "response/datafeed_bars.schema.json",
        "fake": {"datafeed_provider": "fixed"},
    },
    {
        "id": "get_datafeed_markets_missing_exchange",
        "description": "GET /datafeed/markets without exchange: 400 exchange is required.",
        "group": "datafeed",
        "order": 960,
        "route": "GET /datafeed/markets",
        "app": "datafeed",
        "request": {"method": "GET", "path": "/datafeed/markets", "query": {}, "headers": {}, "json": None},
        "response_schema": None,
    },
    {
        "id": "get_datafeed_markets_provider_failure",
        "description": "GET /datafeed/markets with a failing provider: 502 Failed to fetch market data.",
        "group": "datafeed",
        "order": 970,
        "route": "GET /datafeed/markets",
        "app": "datafeed",
        "request": {
            "method": "GET",
            "path": "/datafeed/markets",
            "query": {"exchange": DATAFEED_EXCHANGE},
            "headers": {},
            "json": None,
        },
        "response_schema": None,
        "fake": {"datafeed_provider": "failing"},
    },
    {
        "id": "get_datafeed_markets_success",
        "description": "GET /datafeed/markets with the fixed provider returns two simplified markets.",
        "group": "datafeed",
        "order": 980,
        "route": "GET /datafeed/markets",
        "app": "datafeed",
        "request": {
            "method": "GET",
            "path": "/datafeed/markets",
            "query": {"exchange": DATAFEED_EXCHANGE},
            "headers": {},
            "json": None,
        },
        "response_schema": "response/datafeed_markets.schema.json",
        "fake": {"datafeed_provider": "fixed"},
    },
    {
        "id": "post_datafeed_session_bind",
        "description": "POST /datafeed/session binds a fake inline credential: 204 empty.",
        "group": "datafeed",
        "order": 990,
        "route": "POST /datafeed/session",
        "app": "datafeed",
        "request": {
            "method": "POST",
            "path": "/datafeed/session",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {
                "exchange": DATAFEED_EXCHANGE,
                "apiKey": "$DATAFEED_API_KEY",
                "secret": "$DATAFEED_SECRET",
            },
        },
        "response_schema": None,
    },
    {
        "id": "get_datafeed_health_after_bind",
        "description": "GET /datafeed/health after the bind lists contractex in active_sessions.",
        "group": "datafeed",
        "order": 1000,
        "route": "GET /datafeed/health",
        "app": "datafeed",
        "request": {"method": "GET", "path": "/datafeed/health", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/datafeed_health.schema.json",
    },
    {
        "id": "delete_datafeed_session",
        "description": "DELETE /datafeed/session?exchange=contractex unbinds: 204 empty.",
        "group": "datafeed",
        "order": 1010,
        "route": "DELETE /datafeed/session",
        "app": "datafeed",
        "request": {
            "method": "DELETE",
            "path": "/datafeed/session",
            "query": {"exchange": DATAFEED_EXCHANGE},
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": None,
    },
    {
        "id": "get_datafeed_health_after_unbind",
        "description": "GET /datafeed/health after unbind has an empty active_sessions list.",
        "group": "datafeed",
        "order": 1020,
        "route": "GET /datafeed/health",
        "app": "datafeed",
        "request": {"method": "GET", "path": "/datafeed/health", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/datafeed_health.schema.json",
    },
    {
        "id": "post_datafeed_session_no_credentials",
        "description": "POST /datafeed/session for an exchange with no inline/env credentials: 404.",
        "group": "datafeed",
        "order": 1030,
        "route": "POST /datafeed/session",
        "app": "datafeed",
        "request": {
            "method": "POST",
            "path": "/datafeed/session",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {"exchange": DATAFEED_EXCHANGE},
        },
        "response_schema": None,
    },
    {
        "id": "post_datafeed_session_missing_exchange",
        "description": "POST /datafeed/session without exchange: 400 exchange is required.",
        "group": "datafeed",
        "order": 1040,
        "route": "POST /datafeed/session",
        "app": "datafeed",
        "request": {
            "method": "POST",
            "path": "/datafeed/session",
            "query": {},
            "headers": {"Content-Type": "application/json", "Authorization": "Bearer $API_KEY"},
            "json": {"apiKey": "$DATAFEED_API_KEY", "secret": "$DATAFEED_SECRET"},
        },
        "response_schema": None,
    },
    {
        "id": "delete_datafeed_session_missing_exchange",
        "description": "DELETE /datafeed/session without exchange/cred: 400 exchange is required.",
        "group": "datafeed",
        "order": 1050,
        "route": "DELETE /datafeed/session",
        "app": "datafeed",
        "request": {
            "method": "DELETE",
            "path": "/datafeed/session",
            "query": {},
            "headers": {"Authorization": "Bearer $API_KEY"},
            "json": None,
        },
        "response_schema": None,
    },
    {
        "id": "post_datafeed_session_unauthorized",
        "description": "POST /datafeed/session without a key: 401 UNAUTHORIZED.",
        "group": "datafeed",
        "order": 1060,
        "route": "POST /datafeed/session",
        "app": "datafeed",
        "request": {
            "method": "POST",
            "path": "/datafeed/session",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {
                "exchange": DATAFEED_EXCHANGE,
                "apiKey": "$DATAFEED_API_KEY",
                "secret": "$DATAFEED_SECRET",
            },
        },
        "response_schema": None,
    },
    {
        "id": "get_datafeed_root",
        "description": "GET / on the standalone datafeed app returns the health payload.",
        "group": "datafeed",
        "order": 1070,
        "route": "GET /",
        "app": "datafeed",
        "request": {"method": "GET", "path": "/", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/datafeed_health.schema.json",
    },

    # ── runner group: runner enabled, admin token set (phase 0e) ─────────
    {
        "id": "get_runner_scripts_empty",
        "description": "GET /scripts with an empty temp runner store: 200, count 0.",
        "group": "runner",
        "order": 1000,
        "route": "GET /scripts",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/scripts",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/runner_scripts.schema.json",
    },
    {
        "id": "post_runner_script_forbidden_missing_token",
        "description": "POST /scripts with ADMIN_TOKEN set and no token: 403 FORBIDDEN.",
        "group": "runner",
        "order": 1010,
        "route": "POST /scripts",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/scripts",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": RUNNER_BODY,
        },
        "response_schema": "response/runner_script.schema.json",
    },
    {
        "id": "post_runner_script_forbidden_wrong_token",
        "description": "POST /scripts with ADMIN_TOKEN set and a wrong token: 403 FORBIDDEN.",
        "group": "runner",
        "order": 1020,
        "route": "POST /scripts",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/scripts",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "X-Admin-Token": "wrong-admin-token",
            },
            "json": RUNNER_BODY,
        },
        "response_schema": "response/runner_script.schema.json",
    },
    {
        "id": "post_runner_script",
        "description": "POST /scripts with the admin token: 201, canonical script record.",
        "group": "runner",
        "order": 1030,
        "route": "POST /scripts",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/scripts",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "X-Admin-Token": ADMIN_TOKEN,
            },
            "json": RUNNER_BODY,
        },
        "response_schema": "response/runner_script.schema.json",
    },
    {
        "id": "get_runner_script",
        "description": "GET /scripts/<id> after create: source plus default cron state.",
        "group": "runner",
        "order": 1040,
        "route": "GET /scripts/<script_id>",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/scripts/contract-runner",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/runner_script.schema.json",
    },
    {
        "id": "get_runner_scripts_list",
        "description": "GET /scripts after create: one public script record, count 1.",
        "group": "runner",
        "order": 1050,
        "route": "GET /scripts",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/scripts",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/runner_scripts.schema.json",
    },
    {
        "id": "get_runner_cron_jobs",
        "description": "GET /cron/jobs after create: one job with default cron state.",
        "group": "runner",
        "order": 1060,
        "route": "GET /cron/jobs",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/cron/jobs",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/cron_jobs.schema.json",
    },
    {
        "id": "put_runner_cron_jobs_disable",
        "description": "PUT /cron/jobs disables the contract script: updated enabled false.",
        "group": "runner",
        "order": 1070,
        "route": "PUT /cron/jobs",
        "app": "main",
        "request": {
            "method": "PUT",
            "path": "/cron/jobs",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "X-Admin-Token": ADMIN_TOKEN,
            },
            "json": {"jobs": [{"script_id": "contract-runner", "enabled": False}]},
        },
        "response_schema": "response/cron_jobs_update.schema.json",
    },
    {
        "id": "get_runner_cron_jobs_disabled",
        "description": "GET /cron/jobs after disable: the job reports enabled false.",
        "group": "runner",
        "order": 1080,
        "route": "GET /cron/jobs",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/cron/jobs",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/cron_jobs.schema.json",
    },
    {
        "id": "put_runner_cron_jobs_enable",
        "description": "PUT /cron/jobs re-enables the contract script: updated enabled true.",
        "group": "runner",
        "order": 1090,
        "route": "PUT /cron/jobs",
        "app": "main",
        "request": {
            "method": "PUT",
            "path": "/cron/jobs",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "X-Admin-Token": ADMIN_TOKEN,
            },
            "json": {"jobs": [{"script_id": "contract-runner", "enabled": True}]},
        },
        "response_schema": "response/cron_jobs_update.schema.json",
    },
    {
        "id": "put_runner_cron_jobs_forbidden",
        "description": "PUT /cron/jobs with ADMIN_TOKEN set and no token: 403 FORBIDDEN.",
        "group": "runner",
        "order": 1100,
        "route": "PUT /cron/jobs",
        "app": "main",
        "request": {
            "method": "PUT",
            "path": "/cron/jobs",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"jobs": [{"script_id": "contract-runner", "enabled": False}]},
        },
        "response_schema": "response/cron_jobs_update.schema.json",
    },
    {
        "id": "post_runner_cron_run_forbidden",
        "description": "POST /cron/run with ADMIN_TOKEN set and no token: 403 FORBIDDEN.",
        "group": "runner",
        "order": 1110,
        "route": "POST /cron/run",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/cron/run",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": {"force": False, "script_id": "contract-runner"},
        },
        "response_schema": "response/cron_run.schema.json",
    },
    {
        "id": "post_runner_cron_run",
        "description": "POST /cron/run evaluates the seeded mock script: one ok job, 180 bars.",
        "group": "runner",
        "order": 1120,
        "route": "POST /cron/run",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/cron/run",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "X-Admin-Token": ADMIN_TOKEN,
            },
            "json": {"force": False, "script_id": "contract-runner"},
        },
        "response_schema": "response/cron_run.schema.json",
    },
    {
        "id": "post_runner_cron_run_skipped",
        "description": "POST /cron/run again: the fixed last bar is unchanged, skipped no_new_bar.",
        "group": "runner",
        "order": 1130,
        "route": "POST /cron/run",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/cron/run",
            "query": {},
            "headers": {
                "Content-Type": "application/json",
                "X-Admin-Token": ADMIN_TOKEN,
            },
            "json": {"force": False, "script_id": "contract-runner"},
        },
        "response_schema": "response/cron_run.schema.json",
    },
    {
        "id": "get_runner_script_after_run",
        "description": "GET /scripts/<id> after the ok run: cron last_status ok and last_bar_time set.",
        "group": "runner",
        "order": 1140,
        "route": "GET /scripts/<script_id>",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/scripts/contract-runner",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/runner_script.schema.json",
    },
    {
        "id": "get_runner_cron_history",
        "description": "GET /cron/history filters the one recorded ok run for the script.",
        "group": "runner",
        "order": 1150,
        "route": "GET /cron/history",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/cron/history",
            "query": {"script_id": "contract-runner", "limit": "10"},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/cron_history.schema.json",
    },
    {
        "id": "get_runner_cron_history_invalid",
        "description": "GET /cron/history with an invalid script id: 400 INVALID_SCRIPT.",
        "group": "runner",
        "order": 1160,
        "route": "GET /cron/history",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/cron/history",
            "query": {"script_id": "bad!id"},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/cron_history.schema.json",
    },
    {
        "id": "delete_runner_script_forbidden",
        "description": "DELETE /scripts/<id> with ADMIN_TOKEN set and no token: 403 FORBIDDEN.",
        "group": "runner",
        "order": 1170,
        "route": "DELETE /scripts/<script_id>",
        "app": "main",
        "request": {
            "method": "DELETE",
            "path": "/scripts/contract-runner",
            "query": {},
            "headers": {},
            "json": None,
        },
        "response_schema": "response/runner_delete.schema.json",
    },
    {
        "id": "delete_runner_script",
        "description": "DELETE /scripts/<id> with the admin token: 200, deleted id.",
        "group": "runner",
        "order": 1180,
        "route": "DELETE /scripts/<script_id>",
        "app": "main",
        "request": {
            "method": "DELETE",
            "path": "/scripts/contract-runner",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/runner_delete.schema.json",
    },
    {
        "id": "get_runner_script_after_delete",
        "description": "GET /scripts/<id> after delete: 404 NOT_FOUND.",
        "group": "runner",
        "order": 1190,
        "route": "GET /scripts/<script_id>",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/scripts/contract-runner",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/runner_script.schema.json",
    },
    {
        "id": "delete_runner_script_missing",
        "description": "DELETE /scripts/<id> after delete: 404 NOT_FOUND.",
        "group": "runner",
        "order": 1200,
        "route": "DELETE /scripts/<script_id>",
        "app": "main",
        "request": {
            "method": "DELETE",
            "path": "/scripts/contract-runner",
            "query": {},
            "headers": {"X-Admin-Token": ADMIN_TOKEN},
            "json": None,
        },
        "response_schema": "response/runner_delete.schema.json",
    },

    # ── runner_open group: ADMIN_TOKEN unset (phase 0e) ──────────────────
    {
        "id": "post_runner_script_open_no_token",
        "description": "POST /scripts with PYNE_RUNNER=1 and ADMIN_TOKEN unset: 201, writes open.",
        "group": "runner_open",
        "order": 1300,
        "route": "POST /scripts",
        "app": "main",
        "request": {
            "method": "POST",
            "path": "/scripts",
            "query": {},
            "headers": {"Content-Type": "application/json"},
            "json": RUNNER_OPEN_BODY,
        },
        "response_schema": "response/runner_script.schema.json",
    },
    {
        "id": "get_runner_scripts_open_no_token",
        "description": "GET /scripts with ADMIN_TOKEN unset: 200, one script, webhook_url empty.",
        "group": "runner_open",
        "order": 1310,
        "route": "GET /scripts",
        "app": "main",
        "request": {
            "method": "GET",
            "path": "/scripts",
            "query": {},
            "headers": {},
            "json": None,
        },
        "response_schema": "response/runner_scripts.schema.json",
    },
]

# ---------------------------------------------------------------------------
# Normalization rules (version 5)
#
# Key-based:
#   timestamp/rendered_at/completed_at/created_at/last_used/updated_at/
#   reset_at/expires_at/last_run_at/next_due_at/ts
#                            -> <timestamp> (None stays None)
#   version                  -> <version>   (api_version is NOT touched)
#   git_sha                  -> <git_sha>
#   pid                      -> <pid>
#   run_id                   -> <run_id>
#   session_id               -> <session_id>
#   key_id                   -> <key_id>
#   api_key                  -> <api_key>
#   device_code              -> <device_code>
#   user_code                -> <user_code>
#   access_token             -> <access_token>
#   refresh_token            -> <refresh_token>
#   chart, equity_chart      -> <png> when non-empty; "" stays ""
#   message                  -> <message>  (presence/type only; never text)
#   *_ms, ms, total_ms, prewarm_ms, idle_seconds -> <duration>
#   disk_cache_dir           -> <path>
#   source_entries, ir_entries, persisted, shared, sessions -> <count>
#   calls_used, calls_remaining -> <count>  (per-key usage counters move with
#                              every authenticated success; the schema pins
#                              the integer type, not the running total)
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
    "updated_at", "reset_at", "expires_at", "last_run_at", "next_due_at", "ts",
}
DURATION_KEYS = {"idle_seconds", "total_ms", "ms", "prewarm_ms"}
PATH_KEYS = {"disk_cache_dir"}
COUNT_KEYS = {
    "source_entries", "ir_entries", "persisted", "shared", "sessions",
    "calls_used", "calls_remaining",
}
IMAGE_KEYS = {"chart", "equity_chart"}
SECRET_KEYS = {"api_key", "session_id", "key_id"}
OAUTH_SECRET_KEYS = {
    "device_code": "<device_code>",
    "user_code": "<user_code>",
    "access_token": "<access_token>",
    "refresh_token": "<refresh_token>",
}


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
    if key in OAUTH_SECRET_KEYS:
        return None if value is None else OAUTH_SECRET_KEYS[key]
    if key in IMAGE_KEYS:
        if value is None:
            return None
        return "<png>" if value else ""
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
    for name in ("data", "compile-cache", "run", "twice", "mpl"):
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
        "runner.db",
        "runner.db-wal",
        "runner.db-shm",
        "runner.db-journal",
        "runner.db.lock",
        "runner-open.db",
        "runner-open.db-wal",
        "runner-open.db-shm",
        "runner-open.db-journal",
        "runner-open.db.lock",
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
        # Runner: off by default; the runner groups turn it on with their own
        # temp SQLite store.  The scheduler is always off and never starts a
        # thread.  MPLCONFIGDIR keeps the Agg font cache under the temp root.
        "PYNE_RUNNER": "1" if GROUP_CONFIGS[group].get("runner") == "1" else "0",
        "PYNE_RUNNER_SCHEDULER": "0",
        "PYNE_RUNNER_STORE_BACKEND": "sqlite",
        "PYNE_RUNNER_WORKERS": "1",
        "PYNE_RUNNER_DB": str(
            tmp_root / GROUP_CONFIGS[group].get("runner_db", "runner.db")
        ),
        "MPLCONFIGDIR": str(tmp_root / "mpl"),
        "PYNE_DEBUG": "0",
        "PYNE_AXB1_ENABLED": "0",
        "FREE_TIER_LIMITS": "0",
        "ALLOW_API_KEY_QUERY": "0",
        "PYNE_FEED_SOURCE": "internal",
        # Phase 0d: OAuth has no env client id, so the missing-client cases
        # are honest; the fake HTTP client is the only upstream.  The LSP rate
        # limit is pinned high enough for the corpus and the 429 branch is
        # explicitly out of scope.
        "GITHUB_OAUTH_CLIENT_ID": "",
        "GITLAB_OAUTH_CLIENT_ID": "",
        "LSP_RATE_LIMIT": "120",
        "LSP_RATE_WINDOW_SEC": "60",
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


def import_datafeed_app(oracle_root: Path):
    """Import the standalone datafeed app; no server is started.

    The datafeed group must not reuse the main app: the standalone process is
    the deployment target for ``/datafeed/*`` and owns its own RAM session
    table.  ``create_app`` registers the same blueprint plus ``GET /``.
    """
    root = str(oracle_root)
    if root not in sys.path:
        sys.path.insert(0, root)
    from backend.datafeed_app import create_app  # noqa: PLC0415 - deliberate late import

    app = create_app()
    app.config.update(TESTING=True)
    return app


def import_app_for_group(group: str, oracle_root: Path):
    if GROUP_CONFIGS[group].get("app") == "datafeed":
        return import_datafeed_app(oracle_root)
    return import_oracle(oracle_root)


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


def assert_png_payload(payload: Any, case_id: str) -> None:
    """Prove a preview/backtest image field is a real base64 PNG.

    The schema only says ``type: string`` plus the ``contentEncoding``
    annotation; jsonschema does not decode it.  Normalization then replaces the
    bytes with ``<png>``, so the raw payload is checked here, before that.
    """
    def walk(value: Any, key: str | None = None) -> None:
        if isinstance(value, dict):
            for child_key, child in value.items():
                walk(child, child_key)
            return
        if isinstance(value, list):
            for child in value:
                walk(child, key)
            return
        if key not in IMAGE_KEYS or not isinstance(value, str) or not value:
            return
        try:
            raw = base64.b64decode(value, validate=True)
        except Exception as exc:  # noqa: BLE001 - report the field, not the decoder
            raise SystemExit(f"{case_id}: {key} is not valid base64: {exc}") from exc
        if not raw.startswith(b"\x89PNG\r\n\x1a\n"):
            raise SystemExit(f"{case_id}: {key} is base64 but not a PNG")

    walk(payload)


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
        for name in (
            "API_KEY",
            "LEGACY_API_KEY",
            "KEY_ID",
            "SESSION_ID",
            "DATA_SESSION_ID",
            "OAUTH_DEVICE_CODE",
            "DATAFEED_API_KEY",
            "DATAFEED_SECRET",
        )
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
    # Phase-0d placeholders: fake values, resolved in memory only.
    ctx["OAUTH_CLIENT_ID"] = OAUTH_CLIENT_ID
    ctx["OAUTH_DEVICE_CODE"] = OAUTH_DEVICE_CODE
    ctx["DATAFEED_API_KEY"] = DATAFEED_API_KEY
    ctx["DATAFEED_SECRET"] = DATAFEED_SECRET
    ctx["OVERSIZE_SOURCE"] = OVERSIZE_SOURCE
    return ctx


def _run_cases(cases: list[dict], group: str, tmp_root: Path, oracle_root: Path,
               fixtures: dict[str, Any]) -> list[dict]:
    prepare_oracle_env(tmp_root, oracle_root, group)
    app = import_app_for_group(group, oracle_root)
    _install_group_fakes(group)
    _assert_runner_offline(group)
    client = app.test_client()
    ctx: dict[str, Any] = _fixture_ctx(fixtures)

    records: list[dict] = []
    for spec in cases:
        apply_case_fake(spec)
        request = substitute(spec["request"], ctx)
        resp = replay(client, request)
        raw = resp.get_json(silent=True)
        if raw is not None and spec.get("response_schema"):
            validate_against_schema(raw, spec["response_schema"], spec["id"])
        if raw is not None and spec.get("assert_png"):
            assert_png_payload(raw, spec["id"])
        apply_extract(spec, raw or {}, ctx)

        record = {
            "id": spec["id"],
            "description": spec["description"],
            "group": spec["group"],
            "order": spec["order"],
            "route": spec["route"],
            "app": spec.get("app", "main"),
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
    app = import_app_for_group(group, oracle_root)
    _install_group_fakes(group)
    _assert_runner_offline(group)
    client = app.test_client()
    ctx: dict[str, Any] = _fixture_ctx(fixtures)

    actual: dict[str, dict] = {}
    for spec in _group_cases(group):
        apply_case_fake(spec)
        request = substitute(spec["request"], ctx)
        resp = replay(client, request)
        raw = resp.get_json(silent=True)
        if raw is not None and spec.get("response_schema"):
            validate_against_schema(raw, spec["response_schema"], spec["id"])
        if raw is not None and spec.get("assert_png"):
            assert_png_payload(raw, spec["id"])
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
        "contract": "pyne-zig backend phase 0e cases",
        "version": 5,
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
                "app": record.get("app", "main"),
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
                        help="temp/cache root (default /mnt/data/tmp/oo-p0d)")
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
