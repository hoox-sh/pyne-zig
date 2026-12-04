#!/usr/bin/env python3
# Copyright (C) 2026 jango-blockchained (hoox-sh)
# SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
"""Generate/verify AST goldens for the pyne-zig parser (slice 2a).

Uses ``pynescript.ast.helper`` (parse + dump with defaults: annotate_fields,
no attributes, no indent) on every ``tests/fixtures/parser/*.pine`` and writes
(``--write``) or verifies (``--check``) ``tests/golden/ast/<fixture>.txt``.

The golden file contains the exact dump output — no trailing newline.
Exit codes: 0 ok, 1 drift/parse failure.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURE_DIR = REPO_ROOT / "tests" / "fixtures" / "parser"
GOLDEN_DIR = REPO_ROOT / "tests" / "golden" / "ast"

from pynescript.ast.helper import dump, parse


def render(path: Path) -> str:
    source = path.read_text(encoding="utf-8")
    tree = parse(source)
    return dump(tree)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--write", action="store_true")
    mode.add_argument("--check", action="store_true")
    args = ap.parse_args()

    fixtures = sorted(FIXTURE_DIR.glob("*.pine"))
    if not fixtures:
        print(f"no fixtures found in {FIXTURE_DIR}", file=sys.stderr)
        return 1

    drifted = []
    for fixture in fixtures:
        try:
            text = render(fixture)
        except Exception as exc:  # PYNE parse failure is a hard error
            print(f"PARSE_ERROR {fixture.name}: {exc}", file=sys.stderr)
            return 1
        target = GOLDEN_DIR / (fixture.stem + ".txt")
        if args.write:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text, encoding="utf-8")
        elif not target.exists():
            drifted.append(f"{fixture.stem}: missing golden {target}")
        elif target.read_text(encoding="utf-8") != text:
            drifted.append(f"{fixture.stem}: golden differs from fresh parse")

    if drifted:
        for line in drifted:
            print(f"DRIFT {line}", file=sys.stderr)
        print("run: python3 scripts/ast_dump.py --write", file=sys.stderr)
        return 1

    print(f"OK_ast_dumps fixtures={len(fixtures)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
