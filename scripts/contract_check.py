#!/usr/bin/env python3
"""Replay the phase-0e contract cases against the Python oracle.

Target is ``--oracle``: import the Flask app, drive it with
``app.test_client()`` (no sockets, no server), validate each response against
its frozen schema, normalize volatile fields, and semantically diff against
``tests/contract/cases/``.  Cases run in per-environment subprocess groups so
``ADMIN_TOKEN`` fail-closed and admin success are both exercised honestly, the
phase-0d datafeed cases run against the standalone datafeed app, and the
phase-0e runner cases run with ``PYNE_RUNNER=1`` against temp SQLite stores
(scheduler off, no webhook delivery).

    python3 scripts/contract_check.py --oracle
    python3 scripts/contract_check.py --oracle --twice

``--twice`` replays the oracle in two independent subprocesses and asserts the
normalized outputs are identical.  Exit code is non-zero on any mismatch.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import contract_capture as cc  # noqa: E402
import contract_ws as cw  # noqa: E402

CONTRACT_DIR = cc.CONTRACT_DIR
CASES_DIR = cc.CASES_DIR
SCHEMAS_DIR = cc.SCHEMAS_DIR
ROUTES_PATH = CONTRACT_DIR / "routes.json"
MANIFEST_PATH = SCHEMAS_DIR / "manifest.json"

EXPECTED_SCHEMA_COUNTS = {"total": 62, "request": 19, "response": 37, "common": 3, "ws": 3}
PROVIDER_SUCCESS_CASES = {
    "post_data_series_fetch_success": "POST /data/series/fetch",
    "post_data_session_tick_success": "POST /data/session/<session_id>/tick",
}

# Phase 0d: twelve sidecar routes on the main app plus the standalone datafeed
# root.  The root shares "GET /" with the Zig-owned health rule, so coverage
# for it is proven by the case's ``app: "datafeed"`` field, not the route key.
PHASE_0D_SIDECAR_ROUTES = {
    ("POST", "/lsp/completion"),
    ("POST", "/lsp/hover"),
    ("POST", "/lsp/diagnostics"),
    ("POST", "/lsp/preevaluate"),
    ("POST", "/lsp/convert"),
    ("POST", "/api/git/oauth/device/start"),
    ("POST", "/api/git/oauth/device/poll"),
    ("GET", "/datafeed/ohlcv"),
    ("GET", "/datafeed/markets"),
    ("POST", "/datafeed/session"),
    ("DELETE", "/datafeed/session"),
    ("GET", "/datafeed/health"),
}
PHASE_0D_DATAFEED_ROUTES = {
    ("GET", "/datafeed/ohlcv"),
    ("GET", "/datafeed/markets"),
    ("POST", "/datafeed/session"),
    ("DELETE", "/datafeed/session"),
    ("GET", "/datafeed/health"),
}
PHASE_0D_MAIN_ROUTES = PHASE_0D_SIDECAR_ROUTES - PHASE_0D_DATAFEED_ROUTES
DATAFEED_ROOT_ROUTE = ("GET", "/")
EXPECTED_PHASE0D_ROUTES = 13

# Phase 0e: the eight runner/cron routes and the three preview/backtest
# sidecar routes.  All run on the main app; the runner groups set
# PYNE_RUNNER=1 with temp SQLite stores, the preview cases use fixed bars.
PHASE_0E_RUNNER_ROUTES = {
    ("GET", "/scripts"),
    ("POST", "/scripts"),
    ("GET", "/scripts/<script_id>"),
    ("DELETE", "/scripts/<script_id>"),
    ("GET", "/cron/jobs"),
    ("PUT", "/cron/jobs"),
    ("POST", "/cron/run"),
    ("GET", "/cron/history"),
}
PHASE_0E_PREVIEW_ROUTES = {
    ("POST", "/preview/chart"),
    ("POST", "/preview/indicator"),
    ("POST", "/backtest/quick"),
}
PHASE_0E_ROUTES = PHASE_0E_RUNNER_ROUTES | PHASE_0E_PREVIEW_ROUTES
EXPECTED_PHASE0E_ROUTES = 11
EXPECTED_TOTAL_RULES = 50  # 49 main-app (46 HTTP + 3 WS) + 1 datafeed root


def load_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def load_routes() -> dict:
    return load_json(ROUTES_PATH)


def load_cases() -> list[dict]:
    """Load cases in index order; ignore unlisted stale files."""
    index = load_json(CASES_DIR / "index.json")
    cases = []
    for entry in index.get("cases", []):
        path = CASES_DIR / f"{entry['id']}.json"
        if not path.is_file():
            raise SystemExit(f"case listed in index but missing: {path.name}")
        cases.append(load_json(path))
    return cases


# ---------------------------------------------------------------------------
# Route table cross-check against the live Flask url_map
# ---------------------------------------------------------------------------


def check_routes(app) -> list[str]:
    errors: list[str] = []
    contract = load_routes()
    rules = contract["rules"]
    main = [r for r in rules if r["endpoint"] != "root" or r["method"] != "GET"]
    root = [r for r in rules if r["endpoint"] == "root" and r["method"] == "GET"]

    if len(rules) != 50:
        errors.append(f"routes.json: expected 50 rules (49 main + 1 datafeed root), got {len(rules)}")
    if len(main) != 49:
        errors.append(f"routes.json: expected 49 main-app rules, got {len(main)}")
    if len(root) != 1:
        errors.append(f"routes.json: expected 1 datafeed root rule, got {len(root)}")

    observed = [r for r in app.url_map.iter_rules() if r.endpoint != "static"]
    if len(observed) != 49:
        errors.append(f"oracle url_map: expected 49 non-static rules, got {len(observed)}")
    if len({r.endpoint for r in observed}) != 47:
        errors.append(
            f"oracle url_map: expected 47 distinct handlers, got {len({r.endpoint for r in observed})}"
        )

    by_method: dict[str, int] = {}
    for rule in observed:
        for method in rule.methods:
            if method not in ("HEAD", "OPTIONS"):
                by_method[method] = by_method.get(method, 0) + 1
    expected_observed = {"GET": 18, "POST": 26, "DELETE": 4, "PUT": 1}
    if by_method != expected_observed:
        errors.append(f"oracle url_map methods: expected {expected_observed}, got {by_method}")

    contract_counts = contract.get("counts", {})
    if contract_counts.get("main_app_rules") != 49:
        errors.append("routes.json counts.main_app_rules is not 49")
    if contract_counts.get("main_app_http") != 46 or contract_counts.get("main_app_ws") != 3:
        errors.append("routes.json counts: expected 46 HTTP + 3 WS")
    if contract_counts.get("by_method") != {"DELETE": 4, "GET": 15, "POST": 26, "PUT": 1, "WS": 3}:
        errors.append(f"routes.json counts.by_method mismatch: {contract_counts.get('by_method')}")

    matched: set[int] = set()
    for item in main:
        path = item["path"]
        method = item["method"]
        endpoint = item["endpoint"]
        candidates = [
            (idx, rule) for idx, rule in enumerate(observed)
            if rule.rule == path and rule.endpoint == endpoint
        ]
        if not candidates:
            errors.append(f"route not in oracle url_map: {method} {path} ({endpoint})")
            continue
        if method == "WS":
            ok = [idx for idx, rule in candidates if "GET" in rule.methods]
        else:
            ok = [idx for idx, rule in candidates if method in rule.methods]
        if not ok:
            errors.append(f"route method mismatch: {method} {path} ({endpoint})")
            continue
        matched.update(ok)

    unmatched = [rule for idx, rule in enumerate(observed) if idx not in matched]
    for rule in unmatched:
        errors.append(
            f"oracle rule missing from routes.json: {sorted(rule.methods - {'HEAD', 'OPTIONS'})} "
            f"{rule.rule} ({rule.endpoint})"
        )

    # Standalone datafeed root: a second app, same blueprint, one extra rule.
    try:
        from backend.datafeed_app import create_app as create_datafeed_app  # noqa: PLC0415

        datafeed = create_datafeed_app()
        roots = [
            r for r in datafeed.url_map.iter_rules()
            if r.rule == "/" and r.endpoint == "root" and "GET" in r.methods
        ]
        if len(roots) != 1:
            errors.append("datafeed_app: expected GET / root handler")
    except Exception as exc:  # pragma: no cover - environment guard
        errors.append(f"datafeed_app import failed: {exc}")

    return errors


# ---------------------------------------------------------------------------
# Schema manifest and refs
# ---------------------------------------------------------------------------


def check_schemas(routes: dict) -> list[str]:
    errors: list[str] = []
    try:
        from jsonschema import Draft202012Validator
    except ImportError:
        return ["jsonschema is not installed; cannot validate schemas"]

    manifest = load_json(MANIFEST_PATH)
    counts = manifest.get("counts", {})
    if counts != EXPECTED_SCHEMA_COUNTS:
        errors.append(f"manifest counts: expected {EXPECTED_SCHEMA_COUNTS}, got {counts}")

    files = sorted(SCHEMAS_DIR.rglob("*.schema.json"))
    if len(files) != EXPECTED_SCHEMA_COUNTS["total"]:
        errors.append(f"schema files: expected {EXPECTED_SCHEMA_COUNTS['total']}, got {len(files)}")

    ids: set[str] = set()
    listed = {entry["path"] for entry in manifest.get("schemas", [])}
    actual = {p.relative_to(SCHEMAS_DIR).as_posix() for p in files}
    for missing in sorted(actual - listed):
        errors.append(f"schema not in manifest: {missing}")
    for stale in sorted(listed - actual):
        errors.append(f"manifest lists missing schema: {stale}")

    for path in files:
        rel = path.relative_to(SCHEMAS_DIR).as_posix()
        try:
            schema = load_json(path)
            Draft202012Validator.check_schema(schema)
        except Exception as exc:
            errors.append(f"invalid JSON Schema {rel}: {exc}")
            continue
        schema_id = schema.get("$id")
        if not schema_id:
            errors.append(f"schema missing $id: {rel}")
        elif schema_id in ids:
            errors.append(f"duplicate $id: {schema_id}")
        else:
            ids.add(schema_id)

    for rule in routes["rules"]:
        for field in ("request_schema", "response_schema"):
            ref = rule.get(field)
            if ref and not (SCHEMAS_DIR / ref).is_file():
                errors.append(f"{field} ref missing for {rule['method']} {rule['path']}: {ref}")

    return errors


def zig_http_routes(routes: dict) -> set[tuple[str, str]]:
    return {
        (rule["method"], rule["path"])
        for rule in routes["rules"]
        if rule.get("owner") == "zig" and rule.get("method") != "WS"
    }


def check_phase0d_routes(routes: dict) -> list[str]:
    """The 13 phase-0d sidecar rules must exist with the right owner/phase."""
    errors: list[str] = []
    rules = routes["rules"]
    by_key: dict[tuple[str, str], list[dict]] = {}
    for rule in rules:
        by_key.setdefault((rule["method"], rule["path"]), []).append(rule)

    for method, path in sorted(PHASE_0D_SIDECAR_ROUTES):
        candidates = [
            rule for rule in by_key.get((method, path), [])
            if rule.get("owner") == "python-sidecar"
        ]
        if len(candidates) != 1:
            errors.append(
                f"phase 0d route missing or ambiguous: {method} {path} "
                f"(python-sidecar rules: {len(candidates)})"
            )
            continue
        rule = candidates[0]
        if rule.get("phase") != 6:
            errors.append(f"phase 0d route {method} {path}: phase {rule.get('phase')!r} != 6")

    roots = [
        rule for rule in rules
        if rule.get("method") == "GET"
        and rule.get("path") == "/"
        and rule.get("endpoint") == "root"
    ]
    if len(roots) != 1:
        errors.append(f"phase 0d datafeed root: expected 1 GET / root rule, got {len(roots)}")
    else:
        root = roots[0]
        if root.get("owner") != "python-sidecar":
            errors.append(f"phase 0d datafeed root owner: {root.get('owner')!r} != 'python-sidecar'")
        if root.get("phase") != 6:
            errors.append(f"phase 0d datafeed root phase: {root.get('phase')!r} != 6")

    if len(PHASE_0D_SIDECAR_ROUTES) + 1 != EXPECTED_PHASE0D_ROUTES:
        errors.append("phase 0d route constant does not add up to 13")
    return errors


def check_phase0e_routes(routes: dict) -> list[str]:
    """The 11 phase-0e runner/preview rules must exist with the right owner/phase."""
    errors: list[str] = []
    by_key: dict[tuple[str, str], list[dict]] = {}
    for rule in routes["rules"]:
        by_key.setdefault((rule["method"], rule["path"]), []).append(rule)

    for method, path in sorted(PHASE_0E_ROUTES):
        candidates = [
            rule for rule in by_key.get((method, path), [])
            if rule.get("owner") == "python-sidecar"
        ]
        if len(candidates) != 1:
            errors.append(
                f"phase 0e route missing or ambiguous: {method} {path} "
                f"(python-sidecar rules: {len(candidates)})"
            )
            continue
        rule = candidates[0]
        if rule.get("phase") != 6:
            errors.append(f"phase 0e route {method} {path}: phase {rule.get('phase')!r} != 6")

    if len(PHASE_0E_ROUTES) != EXPECTED_PHASE0E_ROUTES:
        errors.append("phase 0e route constant does not add up to 11")
    if len(PHASE_0E_RUNNER_ROUTES) != 8:
        errors.append("phase 0e runner route constant does not add up to 8")
    if len(PHASE_0E_PREVIEW_ROUTES) != 3:
        errors.append("phase 0e preview route constant does not add up to 3")
    return errors


def check_cases(cases: list[dict], routes: dict) -> list[str]:
    errors: list[str] = []
    expected_specs = cc.CASE_SPECS
    if len(cases) != len(expected_specs):
        errors.append(f"expected {len(expected_specs)} cases, got {len(cases)}")

    ids = [case.get("id") for case in cases]
    if len(ids) != len(set(ids)):
        errors.append(f"duplicate case id(s): {sorted({i for i in ids if ids.count(i) > 1})}")

    spec_by_id = {spec["id"]: spec for spec in expected_specs}
    if ids != [spec["id"] for spec in expected_specs]:
        errors.append("case index is out of sync with CASE_SPECS; rerun contract_capture.py")

    expected_routes = zig_http_routes(routes)
    if len(expected_routes) != 23:
        errors.append(f"routes.json: expected 23 Zig-owned HTTP routes, got {len(expected_routes)}")
    allowed_routes = expected_routes | PHASE_0D_SIDECAR_ROUTES | PHASE_0E_ROUTES
    covered: set[tuple[str, str]] = set()

    for case in cases:
        for key in ("id", "request", "expected", "group", "order", "route"):
            if key not in case:
                errors.append(f"case missing {key}: {case.get('id', '<unknown>')}")
        if case.get("normalization") != cc.NORMALIZATION:
            errors.append(
                f"case {case.get('id')}: unknown normalization {case.get('normalization')}"
            )
        route = case.get("route")
        if isinstance(route, str) and " " in route:
            method, path = route.split(" ", 1)
            covered.add((method, path))
        else:
            errors.append(f"case {case.get('id')}: invalid route {route!r}")
            continue

        if (method, path) in PHASE_0D_MAIN_ROUTES and case.get("app", "main") != "main":
            errors.append(
                f"case {case.get('id')}: phase-0d main-app route must use app 'main'"
            )
        if (method, path) in PHASE_0D_DATAFEED_ROUTES and case.get("app", "main") != "datafeed":
            errors.append(
                f"case {case.get('id')}: datafeed route must use the standalone datafeed app"
            )
        if (method, path) in PHASE_0E_ROUTES and case.get("app", "main") != "main":
            errors.append(
                f"case {case.get('id')}: phase-0e route must use app 'main'"
            )

        spec = spec_by_id.get(case.get("id"))
        if spec is None:
            errors.append(f"case {case.get('id')}: not present in CASE_SPECS")
            continue
        for field in ("group", "order", "route"):
            if case.get(field) != spec.get(field):
                errors.append(
                    f"case {case.get('id')}: {field} {case.get(field)!r} != spec {spec.get(field)!r}"
                )
        if case.get("app", "main") != spec.get("app", "main"):
            errors.append(
                f"case {case.get('id')}: app {case.get('app', 'main')!r} "
                f"!= spec {spec.get('app', 'main')!r}"
            )

    missing = sorted(expected_routes - covered)
    for method, path in missing:
        errors.append(f"route has no case: {method} {path}")
    missing_sidecar = sorted(PHASE_0D_SIDECAR_ROUTES - covered)
    for method, path in missing_sidecar:
        errors.append(f"phase 0d sidecar route has no case: {method} {path}")
    missing_phase0e = sorted(PHASE_0E_ROUTES - covered)
    for method, path in missing_phase0e:
        errors.append(f"phase 0e route has no case: {method} {path}")
    if not any(
        case.get("app") == "datafeed" and case.get("route") == "GET /"
        for case in cases
    ):
        errors.append("phase 0d datafeed root has no case: GET / (app=datafeed)")
    extra = sorted(covered - allowed_routes)
    for method, path in extra:
        errors.append(f"case route is not a known HTTP route: {method} {path}")

    return errors


def check_provider_success_paths(cases: list[dict]) -> list[str]:
    """The two 0b provider-blocked routes must have a captured 200 success."""
    errors: list[str] = []
    by_id = {case.get("id"): case for case in cases}
    for case_id, route in PROVIDER_SUCCESS_CASES.items():
        case = by_id.get(case_id)
        if case is None:
            errors.append(f"provider success case missing: {case_id} ({route})")
            continue
        expected = case.get("expected") or {}
        if expected.get("status") != 200:
            errors.append(f"{case_id}: expected HTTP 200, got {expected.get('status')}")
        body = expected.get("json") or {}
        if body.get("status") != "success":
            errors.append(f"{case_id}: expected json status success, got {body.get('status')!r}")
    return errors


# ---------------------------------------------------------------------------
# WebSocket transcripts
# ---------------------------------------------------------------------------


def load_ws_corpus() -> dict[str, dict]:
    index = load_json(cw.WS_DIR / "index.json")
    corpus: dict[str, dict] = {}
    for entry in index.get("routes", []):
        corpus[entry["route"]] = load_json(cw.WS_DIR / entry["file"])
    return corpus


def check_ws_corpus(routes: dict) -> list[str]:
    """Cross-check the WS index, schemas, echo ids and frame counts."""
    errors: list[str] = []
    try:
        from jsonschema import Draft202012Validator
    except ImportError:
        return ["jsonschema is not installed; cannot validate WS schemas"]

    rules = {f"WS {rule['path']}": rule for rule in routes["rules"] if rule.get("method") == "WS"}
    if set(rules) != set(cw.ROUTE_FILES):
        errors.append(
            f"routes.json WS rules {sorted(rules)} != transcript routes {sorted(cw.ROUTE_FILES)}"
        )

    index_path = cw.WS_DIR / "index.json"
    if not index_path.is_file():
        return [f"ws index missing: {index_path}"]
    index = load_json(index_path)
    if index.get("normalization") != cw.WS_NORMALIZATION:
        errors.append(
            f"ws index normalization {index.get('normalization')!r} != {cw.WS_NORMALIZATION!r}"
        )
    listed = {entry["route"]: entry for entry in index.get("routes", [])}
    if set(listed) != set(rules):
        errors.append(f"ws index routes {sorted(listed)} != routes.json WS rules {sorted(rules)}")

    for route, rule in sorted(rules.items()):
        entry = listed.get(route)
        if entry is None:
            errors.append(f"ws route has no transcript entry: {route}")
            continue
        if entry.get("owner") != rule.get("owner"):
            errors.append(f"{route}: owner {entry.get('owner')!r} != {rule.get('owner')!r}")
        path = cw.WS_DIR / entry.get("file", "")
        if not path.is_file():
            errors.append(f"{route}: transcript file missing: {path.name}")
            continue
        record = load_json(path)
        if record.get("route") != route:
            errors.append(f"{path.name}: route {record.get('route')!r} != {route!r}")
        if record.get("owner") != rule.get("owner"):
            errors.append(f"{path.name}: owner {record.get('owner')!r} != {rule.get('owner')!r}")
        if record.get("normalization") != cw.WS_NORMALIZATION:
            errors.append(
                f"{path.name}: normalization {record.get('normalization')!r} != {cw.WS_NORMALIZATION!r}"
            )
        sessions = record.get("sessions") or []
        if not sessions:
            errors.append(f"{path.name}: no sessions")
            continue

        schema = load_json(SCHEMAS_DIR / rule["response_schema"])
        Draft202012Validator.check_schema(schema)
        validator = Draft202012Validator(schema)
        total_frames = 0
        for session in sessions:
            frames = session.get("frames") or []
            total_frames += len(frames)
            if not frames:
                errors.append(f"{path.name}/{session.get('id')}: no frames")
                continue
            client_ids: set = set()
            for idx, frame in enumerate(frames):
                direction = frame.get("dir")
                frame_type = frame.get("type")
                payload = frame.get("frame")
                where = f"{path.name}/{session.get('id')}[{idx}]"
                if direction not in ("c2s", "s2c"):
                    errors.append(f"{where}: bad direction {direction!r}")
                    continue
                if not isinstance(frame_type, str) or not frame_type:
                    errors.append(f"{where}: missing frame type")
                if direction == "c2s":
                    if isinstance(payload, dict) and "id" in payload:
                        client_ids.add(payload["id"])
                    continue
                if isinstance(payload, dict) and payload.get("id") is not None:
                    if payload["id"] not in client_ids:
                        errors.append(f"{where}: server id does not echo a client id")
                for problem in validator.iter_errors(payload):
                    location = "$" + "".join(f"[{p!r}]" for p in problem.path)
                    errors.append(f"{where}: schema {location}: {problem.message}")
        if entry.get("frames") != total_frames:
            errors.append(f"{path.name}: index frames {entry.get('frames')} != {total_frames}")

    return errors


def compare_ws(expected: dict[str, dict], actual: dict[str, dict]) -> list[str]:
    """Semantic diff of replayed WS transcripts (direction + type + frame)."""
    errors: list[str] = []
    for route, exp in expected.items():
        act = actual.get(route)
        if act is None:
            errors.append(f"{route}: no ws replay result")
            continue
        for field in ("version", "normalization", "route", "owner", "transport"):
            if exp.get(field) != act.get(field):
                errors.append(f"{route}: {field} expected {exp.get(field)!r}, actual {act.get(field)!r}")
        exp_sessions = exp.get("sessions") or []
        act_sessions = act.get("sessions") or []
        if len(exp_sessions) != len(act_sessions):
            errors.append(f"{route}: session count {len(exp_sessions)} != {len(act_sessions)}")
        for exp_session, act_session in zip(exp_sessions, act_sessions):
            sid = exp_session.get("id")
            if sid != act_session.get("id"):
                errors.append(f"{route}: session id {sid!r} != {act_session.get('id')!r}")
                continue
            for problem in diff(exp_session.get("handshake"), act_session.get("handshake"), f"{route}.{sid}.handshake"):
                errors.append(problem)
            exp_frames = exp_session.get("frames") or []
            act_frames = act_session.get("frames") or []
            if len(exp_frames) != len(act_frames):
                errors.append(f"{route}.{sid}: frame count {len(exp_frames)} != {len(act_frames)}")
            for idx, (exp_frame, act_frame) in enumerate(zip(exp_frames, act_frames)):
                where = f"{route}.{sid}[{idx}]"
                if exp_frame.get("dir") != act_frame.get("dir"):
                    errors.append(
                        f"{where}: direction {exp_frame.get('dir')!r} != {act_frame.get('dir')!r}"
                    )
                if exp_frame.get("type") != act_frame.get("type"):
                    errors.append(f"{where}: type {exp_frame.get('type')!r} != {act_frame.get('type')!r}")
                for problem in diff(exp_frame.get("frame"), act_frame.get("frame"), where):
                    errors.append(problem)
    return errors



# ---------------------------------------------------------------------------
# Replay and semantic diff
# ---------------------------------------------------------------------------


def replay_all(cases: list[dict], oracle_root: Path, tmp_root: Path,
               reset: bool = True) -> dict[str, dict]:
    """Replay every case in per-environment subprocess groups."""
    return cc.replay_groups(cases, oracle_root, tmp_root, reset=reset)


def _is_message(key: Any) -> bool:
    return key == "message"


def diff(expected: Any, actual: Any, path: str = "$") -> list[str]:
    """Semantic diff: key order ignored, status/code exact, message best-effort."""
    problems: list[str] = []
    if isinstance(expected, dict) and isinstance(actual, dict):
        for key in sorted(set(expected) | set(actual), key=str):
            child = f"{path}.{key}"
            if key not in expected:
                problems.append(f"{child}: unexpected key (actual={actual[key]!r})")
                continue
            if key not in actual:
                problems.append(f"{child}: missing key (expected={expected[key]!r})")
                continue
            if _is_message(key):
                if not isinstance(expected[key], str) or not isinstance(actual[key], str):
                    problems.append(
                        f"{child}: message must be a string on both sides "
                        f"(expected={type(expected[key]).__name__}, actual={type(actual[key]).__name__})"
                    )
                continue
            problems.extend(diff(expected[key], actual[key], child))
        return problems

    if isinstance(expected, list) and isinstance(actual, list):
        if len(expected) != len(actual):
            problems.append(f"{path}: list length {len(expected)} != {len(actual)}")
        for idx, (exp, act) in enumerate(zip(expected, actual)):
            problems.extend(diff(exp, act, f"{path}[{idx}]"))
        return problems

    if type(expected) is not type(actual):
        # int/float are both JSON numbers; keep the comparison value-based.
        if not (isinstance(expected, (int, float)) and not isinstance(expected, bool)
                and isinstance(actual, (int, float)) and not isinstance(actual, bool)):
            problems.append(f"{path}: type {type(expected).__name__} != {type(actual).__name__}")
            return problems

    if expected != actual:
        problems.append(f"{path}: expected {expected!r}, actual {actual!r}")
    return problems


def compare_cases(cases: list[dict], actual: dict[str, dict]) -> list[str]:
    errors: list[str] = []
    for case in cases:
        cid = case["id"]
        if cid not in actual:
            errors.append(f"{cid}: no replay result (schema or request failed)")
            continue
        exp = case["expected"]
        act = actual[cid]
        if exp.get("status") != act.get("status"):
            errors.append(f"{cid}: HTTP status expected {exp.get('status')}, actual {act.get('status')}")
        exp_headers = exp.get("headers") or {}
        act_headers = act.get("headers") or {}
        for key, value in exp_headers.items():
            got = act_headers.get(key)
            if str(got).lower() != str(value).lower():
                errors.append(f"{cid}: header {key} expected {value!r}, actual {got!r}")
        for problem in diff(exp.get("json"), act.get("json")):
            errors.append(f"{cid}: {problem}")
    return errors


# ---------------------------------------------------------------------------
# --twice: two independent oracle processes
# ---------------------------------------------------------------------------


def emit_normalized(cases: list[dict], out_path: Path, oracle_root: Path, tmp_root: Path) -> None:
    cc.emit_normalized(cases, out_path, oracle_root, tmp_root)


def run_twice(cases: list[dict], oracle_root: Path, tmp_root: Path) -> list[str]:
    errors: list[str] = []
    base = tmp_root / "twice"
    if base.exists():
        shutil.rmtree(base)
    outputs = []
    for name in ("a", "b"):
        run_root = base / name
        out_path = base / f"normalized-{name}.json"
        env = os.environ.copy()
        cmd = [
            sys.executable, str(Path(__file__).resolve()),
            "--emit-normalized", str(out_path),
            "--oracle-root", str(oracle_root),
            "--tmp-root", str(run_root),
        ]
        try:
            proc = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=900)
        except subprocess.TimeoutExpired:
            errors.append(f"twice/{name}: subprocess timed out")
            continue
        if proc.returncode != 0:
            errors.append(f"twice/{name}: subprocess failed ({proc.returncode})\n{proc.stdout}\n{proc.stderr}")
            continue
        outputs.append(load_json(out_path))

    if len(outputs) == 2:
        for problem in diff(outputs[0], outputs[1], "$twice"):
            errors.append(problem)
    return errors


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--oracle", action="store_true", help="replay against the Python oracle")
    parser.add_argument("--twice", action="store_true", help="replay twice and compare normalized output")
    parser.add_argument("--emit-normalized", default=None, help=argparse.SUPPRESS)
    parser.add_argument("--oracle-root", default=None)
    parser.add_argument("--tmp-root", default=os.environ.get("OO_CONTRACT_TMP", str(cc.DEFAULT_TMP_ROOT)))
    args = parser.parse_args(argv)

    oracle_root = cc.resolve_oracle_root(args.oracle_root)
    tmp_root = cc.ensure_tmp_root(args.tmp_root)
    cases = load_cases()
    routes = load_routes()

    if args.emit_normalized:
        emit_normalized(cases, Path(args.emit_normalized), oracle_root, tmp_root)
        return 0

    if not args.oracle:
        print("phase 0e supports --oracle only (no network target)", file=sys.stderr)
        return 2

    errors: list[str] = []
    errors.extend(check_cases(cases, routes))
    errors.extend(check_phase0d_routes(routes))
    errors.extend(check_phase0e_routes(routes))
    errors.extend(check_provider_success_paths(cases))
    errors.extend(check_schemas(routes))
    errors.extend(check_ws_corpus(routes))
    ws_expected = load_ws_corpus()

    cc.reset_tmp_state(tmp_root)
    cc.prepare_oracle_env(tmp_root, oracle_root, "base")
    app = cc.import_oracle(oracle_root)
    errors.extend(check_routes(app))

    try:
        actual = replay_all(cases, oracle_root, tmp_root, reset=False)
    except SystemExit as exc:
        errors.append(f"replay/schema failure: {exc}")
        actual = {}
    errors.extend(compare_cases(cases, actual))

    try:
        ws_actual = cw.replay_ws(tmp_root, oracle_root)
    except SystemExit as exc:
        errors.append(f"ws replay failure: {exc}")
        ws_actual = {}
    errors.extend(compare_ws(ws_expected, ws_actual))

    twice_errors: list[str] = []
    if args.twice:
        twice_errors = run_twice(cases, oracle_root, tmp_root)
        errors.extend(twice_errors)

    print("routes: 49 main-app rules (46 HTTP + 3 WS) + 1 datafeed root")
    print(f"schemas: {EXPECTED_SCHEMA_COUNTS['total']} "
          f"({EXPECTED_SCHEMA_COUNTS['request']} request, "
          f"{EXPECTED_SCHEMA_COUNTS['response']} response, "
          f"{EXPECTED_SCHEMA_COUNTS['common']} common, "
          f"{EXPECTED_SCHEMA_COUNTS['ws']} ws)")
    covered = {
        tuple(case["route"].split(" ", 1))
        for case in cases
        if isinstance(case.get("route"), str) and " " in case["route"]
    }
    ws_frames = sum(
        len(session["frames"])
        for record in ws_expected.values()
        for session in record.get("sessions", [])
    )
    zig_covered = covered & zig_http_routes(routes)
    sidecar_covered = covered & PHASE_0D_SIDECAR_ROUTES
    phase0e_covered = covered & PHASE_0E_ROUTES
    root_covered = any(
        case.get("app") == "datafeed" and case.get("route") == "GET /"
        for case in cases
    )
    sidecar_total = len(sidecar_covered) + (1 if root_covered else 0)
    total_rules = len(routes["rules"])
    full_coverage = (
        len(zig_covered) + sidecar_total + len(phase0e_covered) + len(ws_expected)
    )
    print(f"cases: {len(cases)}")
    print(f"routes covered: {len(zig_covered)}/23 Zig-owned HTTP")
    print(f"sidecar routes covered: {sidecar_total}/{EXPECTED_PHASE0D_ROUTES} phase-0d")
    print(
        f"phase-0e routes covered: {len(phase0e_covered)}/{EXPECTED_PHASE0E_ROUTES} "
        f"({len(phase0e_covered & PHASE_0E_RUNNER_ROUTES)}/8 runner, "
        f"{len(phase0e_covered & PHASE_0E_PREVIEW_ROUTES)}/3 preview)"
    )
    print(f"ws routes covered: {len(ws_expected)}/3 ({ws_frames} frames)")
    print(f"coverage: {full_coverage}/{total_rules} rules (49 main-app + datafeed root)")
    if full_coverage != total_rules or total_rules != EXPECTED_TOTAL_RULES:
        errors.append(
            f"full route coverage is {full_coverage}/{total_rules}, "
            f"expected {EXPECTED_TOTAL_RULES}/{EXPECTED_TOTAL_RULES}"
        )
    if len(phase0e_covered) != EXPECTED_PHASE0E_ROUTES:
        errors.append(
            f"phase 0e coverage is {len(phase0e_covered)}/{EXPECTED_PHASE0E_ROUTES}"
        )
    print(
        "provider success: "
        + ", ".join(f"{route} ({case_id})" for case_id, route in PROVIDER_SUCCESS_CASES.items())
    )
    print(f"replay: {len(actual)}/{len(cases)}")
    if args.twice:
        print("twice: " + ("identical" if not twice_errors else "DIFF"))

    if errors:
        print(f"\nFAIL: {len(errors)} mismatch(es)", file=sys.stderr)
        for error in errors[:80]:
            print(f"  - {error}", file=sys.stderr)
        if len(errors) > 80:
            print(f"  ... {len(errors) - 80} more", file=sys.stderr)
        return 1

    print("OK: routes, schemas, cases and semantic diffs are green")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
