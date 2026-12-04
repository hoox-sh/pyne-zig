#!/usr/bin/env python3
# Copyright (C) 2026 jango-blockchained (hoox-sh)
# SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
"""PYNE parity manifest generator / checker.

Single source of truth for "which of the 942 builtins registered by
pynescript 0.7.6 are implemented in pyne-zig". Inputs (all checked in):

  parity/pyne-builtins-0.7.6.txt  registry snapshot (one name per line)
  parity/engine_supported.txt     name<TAB>status[TAB>note] — implemented|stub
  parity/overrides.tsv            name<TAB>status<TAB>phase<TAB>note
                                  status: host_dependent | out_of_scope | missing
  parity/corpus-counts.tsv        name<TAB>files<TAB>occurrences (optional input)

Output:
  parity/gaps.json                machine-readable classification of every
                                  registered builtin (sorted, deterministic)

Usage:
  python3 scripts/parity_manifest.py --write   # regenerate parity/gaps.json
  python3 scripts/parity_manifest.py --check   # verify inputs are consistent
                                               # and gaps.json is up to date
  python3 scripts/parity_manifest.py --write-registry
      # re-snapshot parity/pyne-builtins-<version>.txt from a local pynescript
      # checkout (PYNESCRIPT_ROOT or ../pynescript). Not part of the gate.

Exit codes: 0 ok, 1 check failed, 2 usage error.
"""
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PARITY = ROOT / "parity"
REGISTRY = PARITY / "pyne-builtins-0.7.6.txt"
SUPPORTED = PARITY / "engine_supported.txt"
OVERRIDES = PARITY / "overrides.tsv"
CORPUS = PARITY / "corpus-counts.tsv"
GAPS = PARITY / "gaps.json"

PHASE_BY_NAMESPACE = {
    "math": 1, "str": 1, "color": 1, "input": 1, "runtime": 1, "plot": 1, "format": 1,
    "ta": 2,
    "strategy": 3,
    "array": 4, "map": 4, "matrix": 4,
    "box": 5, "polyline": 5, "linefill": 5, "chart": 5, "line": 5, "label": 5, "table": 5,
    "request": 6, "footprint": 6, "volume_row": 6, "log": 6, "alert": 6, "ticker": 6,
}

def load_registry():
    names = []
    for raw in REGISTRY.read_text().splitlines():
        line = raw.strip()
        if line and not line.startswith("#"):
            names.append(line)
    if len(names) != len(set(names)):
        dupes = sorted({n for n in names if names.count(n) > 1})
        raise SystemExit(f"registry has duplicate entries: {dupes}")
    return names

def load_supported():
    out = {}
    for raw in SUPPORTED.read_text().splitlines():
        line = raw.rstrip("\n")
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2 or parts[1] not in ("implemented", "stub"):
            raise SystemExit(f"engine_supported.txt: bad line: {line!r}")
        note = parts[2] if len(parts) > 2 else ""
        out[parts[0]] = (parts[1], note)
    return out

def load_overrides():
    out = {}
    for raw in OVERRIDES.read_text().splitlines():
        line = raw.rstrip("\n")
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 4:
            raise SystemExit(f"overrides.tsv: bad line (want name<TAB>status<TAB>phase<TAB>note): {line!r}")
        name, status, phase_s, note = parts[0], parts[1], parts[2], parts[3]
        if status not in ("host_dependent", "out_of_scope", "missing"):
            raise SystemExit(f"overrides.tsv: bad status {status!r} for {name!r}")
        phase = None if phase_s == "-" else int(phase_s)
        out[name] = (status, phase, note)
    return out

def load_corpus():
    occ = {}
    if not CORPUS.exists():
        return occ
    for raw in CORPUS.read_text().splitlines():
        if not raw.strip() or raw.startswith("#"):
            continue
        name, files, occurrences = raw.split("\t")
        occ[name] = (int(files), int(occurrences))
    return occ

def priority(files):
    if files >= 1000:
        return "P0"
    if files >= 100:
        return "P1"
    if files >= 1:
        return "P2"
    return "P3"

def classify():
    registry = load_registry()
    supported = load_supported()
    overrides = load_overrides()
    corpus = load_corpus()

    for name in supported:
        if name not in registry:
            raise SystemExit(f"engine_supported.txt: {name!r} is not in the registry snapshot")
    for name in overrides:
        if name not in registry:
            raise SystemExit(f"overrides.tsv: {name!r} is not in the registry snapshot")
    overlap = set(supported) & set(overrides)
    if overlap:
        raise SystemExit(f"name(s) in both engine_supported.txt and overrides.tsv: {sorted(overlap)}")

    rows = []
    totals = {"implemented": 0, "stub": 0, "host_dependent": 0, "out_of_scope": 0, "missing": 0}
    for name in sorted(registry):
        namespace = name.split(".", 1)[0] if "." in name else "<bare>"
        files, occurrences = corpus.get(name, (0, 0))
        if name in supported:
            status, note = supported[name]
            phase = None
        elif name in overrides:
            status, phase, note = overrides[name]
        else:
            status, note = "missing", ""
            phase = PHASE_BY_NAMESPACE.get(namespace, 7)
        totals[status] += 1
        rows.append({
            "name": name,
            "namespace": namespace,
            "status": status,
            "phase": phase,
            "priority": priority(files) if status not in ("out_of_scope",) else "-",
            "corpus_files": files,
            "corpus_occurrences": occurrences,
            "note": note,
        })
    doc = {
        "schema": 1,
        "pyne_version": "0.7.6",
        "registry": "parity/pyne-builtins-0.7.6.txt",
        "totals": {**totals, "total": len(registry)},
        "builtins": rows,
    }
    return doc

def main() -> int:
    args = sys.argv[1:]
    if "--write-registry" in args:
        root = os.environ.get("PYNESCRIPT_ROOT") or str(ROOT.parent / "pynescript")
        sys.path.insert(0, root / "src")
        try:
            from pynescript.ast.evaluator.builtins import BuiltinEvaluator  # type: ignore
            import pynescript  # type: ignore
        except Exception as e:
            print(f"cannot import pynescript from {root}: {e}", file=sys.stderr)
            return 2
        be = BuiltinEvaluator.__new__(BuiltinEvaluator)
        names = sorted(be._build_builtin_map())
        version = getattr(pynescript, "__version__", "unknown")
        target = PARITY / f"pyne-builtins-{version}.txt"
        with target.open("w") as f:
            f.write(f"# PYNE builtin registry snapshot — pynescript {version}\n")
            f.write("# Source: BuiltinEvaluator._build_builtin_map() (read-only import).\n")
            for n in names:
                f.write(n + "\n")
        print(f"wrote {target} ({len(names)} names)")
        return 0

    doc = classify()
    if "--write" in args:
        GAPS.write_text(json.dumps(doc, indent=1, sort_keys=False) + "\n")
        print(f"wrote {GAPS} ({doc['totals']})")
        return 0
    if "--check" in args or not args:
        if not GAPS.exists():
            print(f"MISSING {GAPS} — run with --write", file=sys.stderr)
            return 1
        current = json.loads(GAPS.read_text())
        if current != doc:
            print("parity/gaps.json is stale — re-run: python3 scripts/parity_manifest.py --write", file=sys.stderr)
            cur, new = current.get("builtins", []), doc["builtins"]
            have = {r["name"]: r for r in cur}
            for r in new:
                o = have.get(r["name"])
                if o != r:
                    print(f"  diff: {r['name']}: {o} -> {r}")
            return 1
        t = doc["totals"]
        print(
            f"OK_parity_manifest total={t['total']} implemented={t['implemented']} "
            f"stub={t['stub']} missing={t['missing']} host_dependent={t['host_dependent']} "
            f"out_of_scope={t['out_of_scope']}"
        )
        return 0
    print(__doc__, file=sys.stderr)
    return 2

if __name__ == "__main__":
    sys.exit(main())
