# Changelog

All notable changes to pyne-zig are documented here.

## [Unreleased]

### Added

- Initialized the OpenOrchestrate team, hooks, and knowledge bundle.

## [0.1.0] — 2026-12-04 (tagged v0.1.0)

The 0.1.0 engine port: a Zig implementation of the PYNE Pine Script v6
toolchain. The annotated **`v0.1.0`** tag marks the release commit. The smoke
corpus was **waived by the owner for 0.1.0** — it was not re-materialized and
is not claimed as met; clean-clone verification passed on the tagged tree.

### Added

- **Front end** — hand-written lexer (indentation protocol, channels, Unicode
  code-point columns), recursive-descent parser, spanned AST and unparser,
  gated byte-for-byte against PYNE: 14/14 lexer, 30/30 parser and 36/36
  unparse goldens.
- **Evaluator** — bar loop, `na`/series semantics, `EvalOutput` records, the
  strategy broker and ledger, and the complete builtin surface: **942 / 942**
  PYNE 0.7.6 registered names implemented, **0** missing, **0** stubs.
- **IR/VM** — span-preserving IR with the shared `CallDyn` dispatch seam; the
  interpreter and IR share the registry, per-call-site `ta.*` state and the
  strategy kernel. The differential sweep runs all 244 `builtins.tsv` and 169
  `scalar.tsv` rows through both surfaces.
- **Collections and drawings** — mutable `array.*` / `map.*` / `matrix.*`
  values, `chart.point.*`, and line/label/box/polyline/linefill/table records.
- **Host seams** — `RequestProvider` for `request.*` and footprint data,
  record-only `alert` / `log.*`, and the `strategy(...)` declaration.
- **Documented divergences** — `docs/port/PARITY.md` records every deliberate
  difference from PYNE 0.7.6: diagnostics instead of exceptions, deterministic
  RNG, literal-only `str.match`, bar time in seconds, record-only drawing and
  host surfaces, and the rest.

### Verification

- `zig build test` and `zig build -Doptimize=ReleaseSafe test`: **291 / 291**
  tests, **51 / 51** build steps.
- `python3 scripts/parity_manifest.py --check`: `implemented=942 missing=0`.
- `./scripts/verify.sh all`: exit 0.
