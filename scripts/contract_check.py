#!/usr/bin/env python3
"""Replay the phase-0a contract cases against the Python oracle.

Phase 0a target is ``--oracle``: import the Flask app, drive it with
``app.test_client()`` (no sockets, no server), validate each response against
its frozen schema, normalize volatile fields, and semantically diff against
``tests/contract/cases/``.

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

CONTRACT_DIR = cc.CONTRACT_DIR
CASES_DIR = cc.CASES_DIR
SCHEMAS_DIR = cc.SCHEMAS_DIR
ROUTES_PATH = CONTRACT_DIR / "routes.json"
MANIFEST_PATH = SCHEMAS_DIR / "manifest.json"

EXPECTED_SCHEMA_COUNTS = {"total": 62, "request": 19, "response": 37, "common": 3, "ws": 3}


def load_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def load_routes() -> dict:
    return load_json(ROUTES_PATH)


def load_cases() -> list[dict]:
    cases = []
    for path in sorted(CASES_DIR.glob("*.json")):
        if path.name == "index.json":
            continue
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


def check_cases(cases: list[dict]) -> list[str]:
    errors: list[str] = []
    if len(cases) < 3:
        errors.append(f"expected at least 3 cases, got {len(cases)}")
    ids = [case.get("id") for case in cases]
    if len(ids) != len(set(ids)):
        errors.append(f"duplicate case id(s): {sorted({i for i in ids if ids.count(i) > 1})}")
    for case in cases:
        for key in ("id", "request", "expected"):
            if key not in case:
                errors.append(f"case missing {key}: {case.get('id', '<unknown>')}")
        if case.get("normalization") != "rules-v1":
            errors.append(f"case {case.get('id')}: unknown normalization {case.get('normalization')}")
    return errors


# ---------------------------------------------------------------------------
# Replay and semantic diff
# ---------------------------------------------------------------------------


def replay_all(client, cases: list[dict], tmp_root: Path) -> dict[str, dict]:
    out: dict[str, dict] = {}
    for case in cases:
        resp = cc.replay(client, case["request"])
        raw = resp.get_json(silent=True)
        ref = case.get("response_schema")
        if raw is not None and ref:
            cc.validate_against_schema(raw, ref, case["id"])
        out[case["id"]] = cc.response_record(resp, tmp_root)
    return out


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
    cc.prepare_oracle_env(tmp_root, oracle_root)
    app = cc.import_oracle(oracle_root)
    client = app.test_client()
    actual = replay_all(client, cases, tmp_root)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(actual, indent=2, sort_keys=True) + "\n", encoding="utf-8")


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
            proc = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=300)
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
    tmp_root = Path(args.tmp_root).resolve()
    cases = load_cases()
    routes = load_routes()

    if args.emit_normalized:
        emit_normalized(cases, Path(args.emit_normalized), oracle_root, tmp_root)
        return 0

    if not args.oracle:
        print("phase 0a supports --oracle only (no network target)", file=sys.stderr)
        return 2

    errors: list[str] = []
    errors.extend(check_cases(cases))
    errors.extend(check_schemas(routes))

    cc.prepare_oracle_env(tmp_root, oracle_root)
    app = cc.import_oracle(oracle_root)
    errors.extend(check_routes(app))

    client = app.test_client()
    try:
        actual = replay_all(client, cases, tmp_root)
    except SystemExit as exc:
        errors.append(f"replay/schema failure: {exc}")
        actual = {}
    errors.extend(compare_cases(cases, actual))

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
    print(f"cases: {len(cases)}")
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
