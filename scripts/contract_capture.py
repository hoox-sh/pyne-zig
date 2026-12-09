#!/usr/bin/env python3
"""Capture the Python backend contract with Flask's in-process test client.

Phase 0a only: this script imports the oracle app, drives it through
``app.test_client()``, normalizes volatile fields, and writes the safe cases
under ``tests/contract/cases/``.  It never starts a server and never opens a
network socket.

Run from the pyne-zig repo root:

    python3 scripts/contract_capture.py

The oracle root defaults to the sibling ``pynescript`` checkout; override it
with ``--oracle-root`` or ``PYNESCRIPT_ROOT``.  Every temp/cache path defaults
under ``/mnt/data/tmp``; override with ``OO_CONTRACT_TMP``.
"""
from __future__ import annotations

import argparse
import json
import math
import os
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[1]
CONTRACT_DIR = REPO_ROOT / "tests" / "contract"
CASES_DIR = CONTRACT_DIR / "cases"
SCHEMAS_DIR = CONTRACT_DIR / "schemas"
DEFAULT_TMP_ROOT = Path("/mnt/data/tmp/oo-contract")

# Fixed five-bar fixture: no clocks, no feeds, no random data.
BARS = [
    {"time": 1700000000 + i * 86400, "open": 100.0 + i, "high": 101.0 + i,
     "low": 99.0 + i, "close": 100.5 + i, "volume": 1000.0 + i}
    for i in range(5)
]

# Each case is deliberately public, offline and deterministic after
# normalization.  Add a case only when it needs no external feed or key.
CASE_SPECS: list[dict[str, Any]] = [
    {
        "id": "get_health",
        "description": "Main health envelope (GET /).",
        "request": {"method": "GET", "path": "/", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/health.schema.json",
    },
    {
        "id": "get_health_alias",
        "description": "Health alias shares the GET / handler.",
        "request": {"method": "GET", "path": "/health", "query": {}, "headers": {}, "json": None},
        "response_schema": "response/health.schema.json",
    },
    {
        "id": "post_run_interpret",
        "description": "POST /run, interpret mode, minimal script and inline bars; no feed.",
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
        "id": "get_session_missing",
        "description": "GET /session/<id> for an unknown id: 404 NO_SESSION.",
        "request": {"method": "GET", "path": "/session/contract-missing", "query": {},
                    "headers": {}, "json": None},
        "response_schema": "response/session_status.schema.json",
    },
]

# ---------------------------------------------------------------------------
# Normalization rules (version 1)
#
# Key-based:
#   timestamp/rendered_at/completed_at/created_at/last_used/updated_at/
#   reset_at/expires_at      -> <timestamp> (None stays None)
#   version                  -> <version>   (api_version is NOT touched)
#   git_sha                  -> <git_sha>
#   pid                      -> <pid>
#   run_id                   -> <run_id>
#   api_key                  -> <api_key>
#   *_ms, prewarm_ms, total_ms, idle_seconds -> <duration>
#   disk_cache_dir           -> <path>
#   compile.source_entries / compile.ir_entries -> <count>
#
# Value-based:
#   non-finite floats        -> <nan> / <inf> / <-inf>
#   strings under the capture temp root -> prefix replaced with <tmp>
#
# Everything else is compared semantically: dict key order is irrelevant,
# list order is preserved, status/code are exact, and `message` is
# best-effort (presence/type only, not text).
# ---------------------------------------------------------------------------

TIMESTAMP_KEYS = {
    "timestamp", "rendered_at", "completed_at", "created_at", "last_used",
    "updated_at", "reset_at", "expires_at",
}
DURATION_KEYS = {"idle_seconds", "total_ms"}
PATH_KEYS = {"disk_cache_dir"}
COUNT_KEYS = {"source_entries", "ir_entries"}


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
    if key == "api_key":
        return "<api_key>"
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


def prepare_oracle_env(tmp_root: Path, oracle_root: Path) -> dict[str, str]:
    """Set deterministic, offline oracle config before importing backend.app."""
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
        "STORE_BACKEND": "json",
        "PYNE_SESSION_DB": str(tmp_root / "sessions.db"),
        # No runner, no scheduler, no debug, no binary WS encoding.
        "PYNE_RUNNER": "0",
        "PYNE_RUNNER_SCHEDULER": "0",
        "PYNE_DEBUG": "0",
        "PYNE_AXB1_ENABLED": "0",
        # Admin stays fail-closed; no case needs it.
        "ADMIN_TOKEN": "",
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
# Replay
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
        return client.put(path, json=body, headers=headers)
    if method == "DELETE":
        return client.delete(path, json=body, headers=headers)
    raise SystemExit(f"unsupported method in case: {method}")


def response_record(resp, tmp_root: Path) -> dict:
    return {
        "status": resp.status_code,
        "headers": {"content-type": resp.headers.get("Content-Type", "")},
        "json": normalize(resp.get_json(silent=True), tmp_root),
    }


# ---------------------------------------------------------------------------
# Capture
# ---------------------------------------------------------------------------


def capture(cases: list[dict], out_dir: Path, oracle_root: Path, tmp_root: Path) -> None:
    prepare_oracle_env(tmp_root, oracle_root)
    app = import_oracle(oracle_root)
    client = app.test_client()

    out_dir.mkdir(parents=True, exist_ok=True)
    written = []
    for spec in cases:
        resp = replay(client, spec["request"])
        raw = resp.get_json(silent=True)
        if raw is not None and spec.get("response_schema"):
            validate_against_schema(raw, spec["response_schema"], spec["id"])
        record = {
            "id": spec["id"],
            "description": spec["description"],
            "request": spec["request"],
            "expected": response_record(resp, tmp_root),
            "response_schema": spec.get("response_schema"),
            "normalization": "rules-v1",
        }
        path = out_dir / f"{spec['id']}.json"
        path.write_text(json.dumps(record, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        written.append(spec["id"])
        print(f"captured {spec['id']}: HTTP {resp.status_code}")

    index = {
        "contract": "pyne-zig backend phase 0a cases",
        "version": 1,
        "normalization": "rules-v1",
        "no_network": True,
        "oracle": "Flask app.test_client()",
        "cases": [
            {"id": spec["id"], "description": spec["description"],
             "response_schema": spec.get("response_schema")}
            for spec in cases
        ],
    }
    (out_dir / "index.json").write_text(
        json.dumps(index, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    print(f"wrote {len(written)} cases to {out_dir}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--oracle-root", default=None, help="pynescript checkout root")
    parser.add_argument("--out", default=str(CASES_DIR), help="case output directory")
    parser.add_argument("--tmp-root", default=os.environ.get("OO_CONTRACT_TMP", str(DEFAULT_TMP_ROOT)),
                        help="temp/cache root (default /mnt/data/tmp/oo-contract)")
    args = parser.parse_args(argv)

    oracle_root = resolve_oracle_root(args.oracle_root)
    tmp_root = Path(args.tmp_root).resolve()
    capture(CASE_SPECS, Path(args.out), oracle_root, tmp_root)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
