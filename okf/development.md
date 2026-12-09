---
type: Guide
title: Development
description: Setup, checks, and the pre-commit hook.
tags: [development, verification]
status: stable
---

# Development

## Checks

```sh
./scripts/verify.sh
```

`./scripts/verify.sh` runs format (`zig fmt --check .`), OKF validation, the
artifact checks, and the test suite (`zig build test`). Lint and typecheck have
no configured command. Pass `pre-commit` or `pre-push` to match the hooks.

The Artifact step (`oo:custom` in `scripts/verify.sh`) runs the parity manifest
plus the AST, unparse, builtin and eval golden checks. The manifest verifies
that `parity/gaps.json` is up to date with `parity/pyne-builtins-0.7.6.txt`,
`parity/engine_supported.txt`, and `parity/overrides.tsv` (currently: 942
registered names, 942 implemented, 0 missing).

Run the safety-checked suite with `zig build -Doptimize=ReleaseSafe test`; the
release gate expects both debug and ReleaseSafe green.

The pre-commit hook runs format, lint, typecheck, and OKF validation. The
pre-push hook adds the test suite. Skip a step for one run with:

```sh
OO_SKIP="lint,typecheck" git commit ...
```

Set `OO_STRICT=1` to fail instead of skipping a missing tool.

## Backend contract harness

Phase 0e of the backend port freezes the Python Pro API contract under
`tests/contract/` before any Zig endpoint exists. The harness is no-network:
HTTP is driven through Flask's in-process `app.test_client()`, WebSocket
handlers through an in-process fake transport (no socket, no server), and
every temp/cache path stays under `/mnt/data/tmp`.

```sh
python3 scripts/contract_capture.py
python3 scripts/contract_check.py --oracle --twice
```

- `tests/contract/routes.json` — 49 main-app rules (46 HTTP + 3 WS) plus the
  datafeed root, cross-checked against the live Flask `url_map`.
- `tests/contract/schemas/` — 62 draft 2020-12 schemas (19 request, 37
  response, 3 common, 3 WebSocket) with `manifest.json`.
- `tests/contract/cases/` — 126 captured offline HTTP cases covering 50/50
  frozen rules (23/23 Zig-owned HTTP, 13/13 phase-0d sidecar, 11/11 phase-0e
  runner/preview, plus the datafeed root); `--twice` must report `identical`.
  The runner groups set `PYNE_RUNNER=1` with temp SQLite stores and the
  scheduler off; `runner_open` proves the unset-`ADMIN_TOKEN` fail-open branch.
- `tests/contract/ws/` — three WebSocket transcripts (40 frames) for
  `/ws/run`, `/ws/live`, and `/datafeed/watch`, normalized with
  `rules-v3-ws`; `scripts/contract_ws.py` owns the fake transports, fixed
  bars, and replay driver.
- `tests/contract/README.md` — purpose, normalization rules (`rules-v5`),
  runner/preview configuration, regeneration, and the phase-0e gate.

The oracle root defaults to the sibling `../pynescript` checkout; override it
with `--oracle-root` or `PYNESCRIPT_ROOT`. The harness requires `jsonschema`
and `matplotlib` (3.11.0 on this host) in the Python environment; it installs
nothing and never uses the network.

## Hooks

The hooks live in `.githooks/` and run through `scripts/verify.sh`. Install or
repair them with:

```sh
./scripts/install-hooks.sh
```

If husky already owns `core.hooksPath`, leave it alone and compose instead:

```sh
oo hooks compose
```

## Related

- [Architecture](architecture.md)
- [Security](security.md)
