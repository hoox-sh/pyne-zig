#!/usr/bin/env python3
# Copyright (C) 2026 jango-blockchained (hoox-sh)
# SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
"""Generate/verify unparse goldens for pyne-zig (slice 3).

Uses ``pynescript.ast.helper`` (parse + unparse) on every
``tests/fixtures/parser/*.pine`` and ``tests/fixtures/unparse/expr/*.pine``
and writes (``--write``) or verifies (``--check``)
``tests/golden/unparse/<fixture>.txt``.

The golden file contains PYNE's exact ``unparse()`` output — the byte target
for the Zig unparser. Exit codes: 0 ok, 1 drift/parse failure.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURE_DIRS = (
    REPO_ROOT / "tests" / "fixtures" / "parser",
    REPO_ROOT / "tests" / "fixtures" / "unparse" / "expr",
)
GOLDEN_DIR = REPO_ROOT / "tests" / "golden" / "unparse"

from pynescript.ast.helper import parse, unparse


def render(path: Path) -> str:
    source = path.read_text(encoding="utf-8")
    tree = parse(source)
    return unparse(tree)


def fixtures() -> list[Path]:
    found: list[Path] = []
    for directory in FIXTURE_DIRS:
        found.extend(sorted(directory.glob("*.pine")))
    return found


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--write", action="store_true")
    mode.add_argument("--check", action="store_true")
    args = ap.parse_args()

    paths = fixtures()
    if not paths:
        print("no fixtures found in " + ", ".join(str(d) for d in FIXTURE_DIRS), file=sys.stderr)
        return 1

    seen: dict[str, Path] = {}
    for path in paths:
        if path.stem in seen:
            print(f"DUPLICATE stem {path.stem}: {seen[path.stem]} and {path}", file=sys.stderr)
            return 1
        seen[path.stem] = path

    drifted = []
    for fixture in paths:
        try:
            text = render(fixture)
        except Exception as exc:  # PYNE parse/unparse failure is a hard error
            print(f"PARSE_ERROR {fixture.name}: {exc}", file=sys.stderr)
            return 1
        target = GOLDEN_DIR / (fixture.stem + ".txt")
        if args.write:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text, encoding="utf-8")
        elif not target.exists():
            drifted.append(f"{fixture.stem}: missing golden {target}")
        elif target.read_text(encoding="utf-8") != text:
            drifted.append(f"{fixture.stem}: golden differs from fresh unparse")

    if drifted:
        for line in drifted:
            print(f"DRIFT {line}", file=sys.stderr)
        print("run: python3 scripts/unparse_golden.py --write", file=sys.stderr)
        return 1

    print(f"OK_unparse_goldens fixtures={len(paths)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
