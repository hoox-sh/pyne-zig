#!/usr/bin/env python3
# Copyright (C) 2026 jango-blockchained (hoox-sh)
# SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
"""Generate/verify PYNE lexer goldens for the pyne-zig lexer port.

Uses PYNE's ANTLR lexer (the source of truth) to tokenize every fixture in
``tests/fixtures/lexer/*.pine`` and writes (--write) or verifies (--check)
two artifacts per fixture:

- ``tests/golden/lexer/<fixture>.json`` — canonical golden. A JSON array of
  ``{type, text, line, column, channel}`` objects in stream order, including
  EOF and hidden/comment-channel tokens.
- ``tests/golden/lexer_tsv/<fixture>.tsv`` — the same stream in a flat,
  JSON-free format for Zig integration tests (the Zig crate has no
  dependencies, so it cannot parse JSON):

      type <TAB> channel <TAB> line <TAB> column <TAB> escaped_text

  one token per line, with ``\\``, TAB, LF and CR escaped as ``\\\\``,
  ``\\t``, ``\\n``, ``\\r``. The TSV is *derived* from the same token list;
  the JSON is canonical.

Golden fields:

- ``type``    : symbolic token name from the grammar (``EOF`` for the end).
- ``text``    : raw token text as the lexer emitted it (synthetic tokens use
                the lexer's ``<NAME>`` placeholder, e.g. ``<INDENT>``).
- ``line``    : ANTLR line, 1-based.
- ``column``  : ANTLR column, 0-based, in Unicode code points.
- ``channel`` : ANTLR channel number (0 = default, 1 = hidden, 2 = comment).

``\\r\\n`` is normalized to ``\\n`` before lexing. Any lexer error is fatal:
fixtures must be lexically valid Pine v6.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURE_DIR = REPO_ROOT / "tests" / "fixtures" / "lexer"
GOLDEN_DIR = REPO_ROOT / "tests" / "golden" / "lexer"
TSV_DIR = REPO_ROOT / "tests" / "golden" / "lexer_tsv"

from antlr4 import InputStream, Token
from antlr4.error.ErrorListener import ErrorListener

from pynescript.ast.grammar.antlr4.generated.PinescriptLexer import PinescriptLexer


class CollectingErrorListener(ErrorListener):
    def __init__(self) -> None:
        super().__init__()
        self.errors: list[str] = []

    def syntaxError(self, recognizer, offendingSymbol, line, column, msg, e):  # noqa: N802 - ANTLR API
        self.errors.append(f"line {line}:{column} {msg}")


def token_type_name(token_type: int) -> str:
    if token_type == Token.EOF:
        return "EOF"
    names = PinescriptLexer.symbolicNames
    if 0 <= token_type < len(names) and names[token_type]:
        return names[token_type]
    return str(token_type)


def tokenize_fixture(path: Path) -> list[dict]:
    source = path.read_bytes().decode("utf-8").replace("\r\n", "\n").replace("\r", "\n")
    lexer = PinescriptLexer(InputStream(source))
    lexer.removeErrorListeners()
    errors = CollectingErrorListener()
    lexer.addErrorListener(errors)
    tokens: list[dict] = []
    while True:
        token = lexer.nextToken()
        tokens.append(
            {
                "type": token_type_name(token.type),
                "text": token.text,
                "line": token.line,
                "column": token.column,
                "channel": token.channel,
            }
        )
        if token.type == Token.EOF:
            break
    if errors.errors:
        raise SystemExit(f"lexer errors in {path.name}:\n" + "\n".join(errors.errors))
    return tokens


def golden_path(fixture: Path) -> Path:
    return GOLDEN_DIR / (fixture.stem + ".json")


def tsv_path(fixture: Path) -> Path:
    return TSV_DIR / (fixture.stem + ".tsv")


def render_json(tokens: list[dict]) -> str:
    return json.dumps(tokens, ensure_ascii=False, indent=2) + "\n"


def escape_tsv_text(text: str) -> str:
    return (
        text.replace("\\", "\\\\")
        .replace("\t", "\\t")
        .replace("\n", "\\n")
        .replace("\r", "\\r")
    )


def render_tsv(tokens: list[dict]) -> str:
    lines = [
        f"{t['type']}\t{t['channel']}\t{t['line']}\t{t['column']}\t{escape_tsv_text(t['text'])}"
        for t in tokens
    ]
    return "\n".join(lines) + ("\n" if lines else "")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--write", action="store_true", help="write goldens to tests/golden/lexer*/")
    mode.add_argument("--check", action="store_true", help="regenerate in memory and diff against goldens")
    args = parser.parse_args()

    fixtures = sorted(FIXTURE_DIR.glob("*.pine"))
    if not fixtures:
        print(f"no fixtures found in {FIXTURE_DIR}", file=sys.stderr)
        return 1

    total_tokens = 0
    drifted: list[str] = []
    for fixture in fixtures:
        tokens = tokenize_fixture(fixture)
        total_tokens += len(tokens)
        rendered = {
            golden_path(fixture): render_json(tokens),
            tsv_path(fixture): render_tsv(tokens),
        }
        for target, content in rendered.items():
            if args.write:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content, encoding="utf-8")
            else:
                if not target.exists():
                    drifted.append(f"{fixture.stem}: missing golden {target}")
                elif target.read_text(encoding="utf-8") != content:
                    drifted.append(f"{fixture.stem}: golden differs from fresh lex ({target.name})")

    if drifted:
        for line in drifted:
            print(f"DRIFT {line}", file=sys.stderr)
        print("run: python3 scripts/lexer_golden.py --write", file=sys.stderr)
        return 1

    print(f"OK_lexer_goldens fixtures={len(fixtures)} tokens={total_tokens}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
