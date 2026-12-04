# pyne-zig

Zig implementation of the PYNE Pine Script v6 toolchain: lexer → parser → AST →
unparser → evaluator → IR/VM.

## Status

- **0.1.0 (tagged v0.1.0, 2026-12-04).** Registry complete: **942 / 942** PYNE
  0.7.6 registered builtins implemented, **0** missing, **0** stubs, **0**
  out-of-scope. The smoke corpus was **waived by the owner for 0.1.0**
  (explicit waiver, not re-materialized, not claimed as met); the clean-clone
  verification passed on the tagged tree (log attached to the release card).
  [`docs/port/PARITY.md`](docs/port/PARITY.md) is the report of record.
- **Tests:** **291 / 291** green in debug and ReleaseSafe (`51 / 51` build
  steps), with every builtin wave run through both execution surfaces — the
  interpreter and the IR.
- **Not TradingView certified; partial where documented.** pyne-zig is a
  PYNE-parity engine, not a TradingView product: deliberate divergences are
  listed in `PARITY.md`, and no compatibility claim is made.

<!-- oo:readme:begin -->
## OpenOrchestrate

This repository uses a six-seat OpenCode team: Chief, Ops, Checker, two
Specialists, and Misc. The team is configured in `.oo/`.

| File                | Purpose                                  |
| ------------------- | ---------------------------------------- |
| `.oo/board.md`      | The work queue.                          |
| `.oo/playbook.md`   | Operating rules and gates.               |
| `okf/index.md`      | The knowledge bundle.                    |
| `GLOSSARY.md`       | Shared vocabulary for humans and seats.  |
| `scripts/verify.sh` | Format, lint, typecheck, OKF, and tests. |

## Development

```sh
./scripts/verify.sh
```

The pre-commit hook runs format, lint, typecheck, and OKF validation. The
pre-push hook adds the test suite. Run everything manually with:

```sh
./scripts/verify.sh
```
<!-- oo:readme:end -->
