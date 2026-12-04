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
