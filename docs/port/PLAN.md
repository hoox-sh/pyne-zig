# pyne-zig — Port Plan (Zig Pine Script v6 from PYNE)

Status: **implemented through Phase 5b — 0.1.0 tagged (`v0.1.0`, 2026-12-04).**
Drafted 2026-12-02. Seat: oo-spec-2 (Engineering). Inputs: `pyne-rust`
(reference implementation), `pynescript` (Python SoT, 0.7.6), this repo's
scaffold (README/GLOSSARY/`.oo`/`scripts/verify.sh` — no engine code existed at
draft time).

This document is the plan of record, not the progress report. The slice gates
below are the acceptance criteria; the current parity state is in
`docs/port/PARITY.md` (**942 of 942 implemented, 0 missing**). The 0.1.0
release bar is met except for the smoke corpus, which the owner **explicitly
waived for 0.1.0** (not met; post-0.1.0 item); clean-clone verification passed
on the tagged tree. The JIT memo's owner sign-off landed 2026-12-04, and the
release is tagged `v0.1.0`.
Where a fact could not be verified, it is listed under **Open questions** rather
than asserted.

## 1. Goal and definition of parity

Build a Zig implementation of the Pine Script v6 toolchain — lexer → parser →
AST → unparser → evaluator (→ IR/VM) — that is **behavior-identical** to the
PYNE Python engine and to the `pyne-rust` reference implementation.

Parity means, exactly and only:

1. **Same parse/AST semantics** — same token streams, same grammar acceptance,
   same AST shapes and diagnostics behavior as PYNE produces.
2. **Same evaluator semantics** — same values, `na` behavior, series/history
   semantics, strategy/ledger behavior, error behavior, per the PYNE evaluator.
3. **Same builtins** — all **942** PYNE 0.7.6 registered builtins
   (`BuiltinEvaluator._build_builtin_map()`) resolve and behave identically.
4. **Same goldens / parity-manifest behavior** — the checked-in goldens and the
   machine-checked `parity/gaps.json` manifest, generated from PYNE, pass byte/
   value comparisons; counts are generated, never asserted by hand.

**No new behavior.** The port does not add builtins, syntax, diagnostics modes,
or conveniences. Anything PYNE does not do, pyne-zig does not do. Deliberate,
documented divergences are exceptions recorded in `PARITY.md`, each with an
owner decision attached — never silent.

Definition of done for the program is the **0.1.0 release bar** (§8), not the
first green build.

### SoT boundary and the one rule

The source of truth is the **PYNE Python package** (`pynescript` 0.7.6,
`/home/jango/hx/pynescript`): its ANTLR grammar
(`src/pynescript/ast/grammar/antlr4/`), its ASDL AST (`ast/grammar/asdl/`), its
evaluator (`ast/evaluator/`), and the goldens generated from it. `pyne-rust` is
a *reference for how to do the port and how to test it* — not a second SoT.

**The one rule: when in doubt, PYNE Python wins.** If PYNE and pyne-rust
disagree, PYNE is correct and the pyne-rust divergence is a bug (or a documented
deliberate divergence — check pyne-rust `PARITY.md` before assuming which). If
pyne-zig and either disagree, PYNE wins again. Fix the doc, not the source.

In scope (whole project): everything a Pine v6 script needs to lex, parse,
round-trip, evaluate, and compile to the IR/VM semantics — matching PYNE.
Out of scope (whole project): the LSP, charts/backends, the package registry,
and publishing to any registry before the 0.1.0 bar is met (see Open questions).
The FastAPI/uvicorn Python backend service is deferred to its own phase after
Phase 6 (0.1.0 engine bar), planned separately (owner decision, 2026-12-02);
the engine gate does not depend on it.

### Out of scope for this card

- Implementing any engine code (no lexer, parser, evaluator, or build files —
  the only artifacts of this card are `docs/port/PLAN.md` and
  `docs/port/PARITY.md`).
- The Python backend service (FastAPI/uvicorn `pynescript/backend/`) — not ported.
- Publishing or releasing to registries of any kind.
- Changing any config or HQ file (`.oo/`, `opencode.jsonc`, `scripts/verify.sh`,
  `GLOSSARY.md`, CI, hooks). The slice-0 card may touch `scripts/verify.sh`
  under its own scope; this card does not.

## 2. What exists today (verified 2026-12-02)

| Asset | State |
|---|---|
| `/home/jango/hx/pyne-rust` | Complete reference port. 0.1.0 pre-release; **942/942 builtins implemented, 0 stubs/missing/out-of-scope/host-dependent** (2026-12-01/02, `PARITY.md`); ~3,150 default tests / ~3,230 `--all-features` (per pyne-rust `PARITY.md`); release bar written, not met (0.1.0 untagged). |
| `/home/jango/hx/pynescript` | PYNE 0.7.6 source. Lexer/parser via ANTLR4; ASDL AST; evaluator under `ast/evaluator/`; `BuiltinEvaluator` registry = 942 names; goldens and corpus live in its test tree. |
| `/home/jango/hx/pyne-zig` | Scaffold only: README, DESIGN stub, GLOSSARY (engineering vocabulary), `okf/`, `.oo/`, `scripts/verify.sh` running the `okn` OKF check **plus** `python3 scripts/parity_manifest.py --check` (`ARTIFACT_CMD`) — still **no format/lint/typecheck/test commands** (expected until slice 0). Not a git-worktree of either upstream. |
| Zig toolchain | **0.17.1 installed 2026-12-02** at `/home/jango/.local/bin/zig` (symlink to `~/.local/zig/zig-0.17.1/`), on PATH. CI provisioning/pinning still an open question (§9). |

## 3. Layout decision (lexer → parser → AST → eval → IR/VM)

### Recommendation: one module, one library product, staged by slice — not staged crates

Single build, one library module (`pyne`), internal files organized by stage:
`lexer` → `ast` → `parser` → `unparse` → `eval` → `ir` (later `ir` pulls in an
optional `vm`). A `pyne` CLI is deferred to post-0.1.0 (out of scope).

Why this is the right call for Zig specifically:

- **Zig has no crate-cycle or version-skew pressure between sub-libraries.**
  The Rust "one crate, split later" advice exists because Cargo makes splits
  cheap but not free; in Zig, intra-package module boundaries
  (`@import("lexer.zig")`) are already the compile unit's internal seam, and a
  premature `pyne-syntax`/`pyne-eval` split would buy nothing but `build.zig`
  indirection and cross-module visibility keywords.
- **The parity gate is behavioral, not structural.** Goldens compare token
  streams, ASTs, and values. Where code lives is invisible to the harness; where
  boundaries add friction (error sets crossing module edges, `pub` audits) is
  real. Keep one module until API hygiene or compile times say otherwise.
- **AST stability is the real split trigger.** pyne-rust deferred splitting
  until after slice 3 (`unparse` fixed point). Do the same: revisit module
  splitting only after the AST shape survives Phases 2–4 unchanged in shape
  (fields added, layout stable). If a split ever happens, split at
  `ast` (vocabulary) vs `eval` (semantics) — never mid-eval.
- **Executables are separate from day one.** Tests link the library module
  directly; the fuzz/bench helpers are dev-time tools, not published artifacts.

Build graph (slice 0 creates it): `build.zig` + `build.zig.zon`, library
module `pyne`, `zig build test` running unit + integration tests under
`tests/`, one `check` step folded into `scripts/verify.sh` alongside the
existing `okn` line and the ported artifact checks. Nothing else.

Non-goals for the layout: no workspace, no plugin system, no comptime feature
matrix, no public API promises before 0.1.0.

## 4. What to reuse from pyne-rust — verbatim vs re-derive

### 4.1 Reuse verbatim (as data, spec, and harness logic)

These are Python or data artifacts and are **engine-agnostic**. Port by copying
and adjusting paths only; do not rewrite them in Zig.

| Artifact (in `pyne-rust`) | What it is | How pyne-zig uses it |
|---|---|---|
| `parity/pyne-builtins-0.7.6.txt` | Registry snapshot, 942 names | Copied byte-identical; the machine-checked target list |
| `parity/corpus-counts.tsv`, `bare-aliases.tsv`, `bare-aliases-summary.md`, `undefined-bare-names.md` | Corpus frequency evidence (25,533-file scan, 2026-11-30) | Priority ordering of eval waves; copied verbatim |
| `parity/gaps.json` | Machine-readable classification, gated | **Regenerated for pyne-zig from an empty `engine_supported.txt`** — do not copy pyne-rust's 942/942 counts; that would fabricate parity |
| `parity/overrides.tsv` | Host-dependent / out-of-scope overrides | Re-derived: pyne-zig starts with **zero** overrides (all 942 in scope, per the same 2026-12-01 owner ruling pyne-rust adopted); keep the column format |
| `scripts/parity_manifest.py` | `--write` / `--check` classifier | Copied with path edits only; stays Python |
| `scripts/lexer_golden.py`, `scripts/ast_dump.py`, `scripts/eval_golden.py`, `scripts/builtin_golden.py` | Golden generators/checkers; `builtins.tsv` = 244 rows | Copied with path edits; they drive the Zig goldens exactly as they drove Rust's |
| `tests/fixtures/**` | 14 lexer fixtures, adversarial, parser/unparse fixtures | Copied verbatim (fixtures are SoT data, not Rust code) |
| `tests/golden/**` | JSON goldens (canonical) + TSV (engine-facing) | Copied verbatim; Zig tests read the TSV (no JSON dependency needed) or JSON via `std.json` |
| Golden formats | JSON: `{type,text,line,column,channel}` stream incl. EOF + hidden/comment channels; TSV: `type\tchannel\tline\tcolumn\tescaped_text` | Unchanged |
| Slice methodology | Corpus-frequency priority (P0≥1000, P1 100–999, P2 1–99, P3 0), dependency-order before name order, per-slice acceptance (both-engine tests → both-surface tests, goldens, manifest flip, verify green, no new deps) | Adopted, re-numbered for Zig (§6) |
| Release bar language | "Not met yet; required: …" | Adapted in §8 — same conditions, Zig commands |
| Counting-honesty rules | Engine extras never counted toward 942; stubs split from implemented | Adopted verbatim as manifest policy |
| Divergence-recording practice | `PARITY.md` "Known divergences" table | Adopted verbatim; pyne-rust's divergences do **not** transfer — pyne-zig re-derives its own (see §7) |

### 4.2 Re-derive in Zig (do not transliterate)

- **Lexer** — hand-written, as in Rust (see §7 risks). Zig specifics: columns
  count **Unicode code points** (PYNE/ANTLR count code points, not bytes) —
  use `std.unicode` for iteration and byte-vs-codepoint mapping in spans;
  diagnostics as error unions + an owned diagnostic list, never panics;
  synthetic `<INDENT>/<DEDENT>/<NEWLINE>/<EOF>` texts byte-identical to the
  Rust goldens.
- **Diagnostics** — no exceptions. `error{...}` sets plus a collector that
  keeps going after errors (PYNE's error-listener behavior); tests assert
  collected diagnostics, not thrown errors.
- **AST** — tagged unions (`Value`, `Expr`, `Stmt`, `Decl`), spans carried on
  every node, arena-allocated per parse. No Rc/RefCell — Zig ownership is
  explicit; children point into the arena.
- **Allocator discipline** — one `std.heap.ArenaAllocator` per parse and per
  bar-loop run; scratch state (series buffers) reset per bar; tests run under
  `std.testing.allocator` (or a GPA with `.deinit()` leak check) so every leak
  fails CI. No global allocator state; no `c_allocator` default.
- **Value model / `na`** — explicit `na` in the `Value` union mirroring PYNE's
  three-state semantics, not bare IEEE NaN arithmetic; series as ring/slice
  buffers with `var` min-history tracking. The exact layout is ratified in the
  lexer/eval slices, not here.
- **Numeric kernels** — no numpy equivalent exists. Statistics (variance,
  stdev, kurtosis, skewness, percentiles with linear interpolation, ranking)
  and matrix kernels (Gaussian elimination for `det`/`inv`/`rank`, Jacobi sweep
  for `eigen*`) are hand-rolled, each pinned by known-answer tests generated
  from PYNE itself (golden-driven, like the builtin harness).
- **Test harness** — `build.zig` test step + per-fixture golden-comparison
  helper module; integration tests in `tests/`; fuzz only where cheap (parser
  adversarial fixtures).
- **Build/gate commands** — `zig fmt --check .`, `zig build test`,
  `zig build -Doptimize=ReleaseSafe test` (closest thing to
  `--all-features`), `python3 scripts/parity_manifest.py --check`,
  `./scripts/verify.sh` (OKF + ported artifact checks). No clippy equivalent
  exists in Zig — see §7.
- **CLI** — deferred; not a slice in this plan.

### 4.3 Drop / defer entirely

- **Cranelift JIT tier** (pyne-rust `jit` feature) — no Zig equivalent; explicit
  deferred decision, see §7 and §6 (Phase 5).
- **`rayon` parallel sweeps** — defer; single-threaded until the bar is met.
- **Rust cargo metadata, `deny.toml`, crates.io publish flow** — replaced by
  `build.zig.zon` + git-tag decision (open question).
- **License-header script** — reuse only if the owner confirms pyne-zig keeps
  the AGPL/commercial dual license (open question).

## 5. Verification and the per-slice gate

Every slice, no exceptions, ends with the same gate. This is the pyne-rust
slice template adapted to Zig; `./scripts/verify.sh` is the front door and must
be green before any card moves to Ready for Review.

1. `zig fmt --check .` clean.
2. `zig build test` green (unit + integration), including golden comparisons.
3. `zig build -Doptimize=ReleaseSafe test` green (safety-checked; the Zig
   analogue of pyne-rust's `--all-features` run; there is no feature matrix
   until/unless a JIT lands).
4. `python3 scripts/parity_manifest.py --check` exits 0 (registry ↔ engine
   support ↔ `gaps.json` consistent). This gate exists from slice 0 — it
   fails honestly (everything `missing`) until slices land.
5. Golden checks green: `lexer_golden.py --check`, `ast_dump.py --check`,
   `eval_golden.py --check`, `builtin_golden.py --check` (each as it lands).
6. `./scripts/verify.sh all` green — with slice 0 wiring `FORMAT_CMD`,
   `LINT_CMD` (or an explicit skip note if no linter is adopted), `TEST_CMD`
   via the `oo:commands` block, leaving the existing `okn` and `oo:custom`
   blocks untouched otherwise.
7. `PARITY.md` and `parity/gaps.json` regenerated **in the same change** as any
   count movement; `engine_supported.txt` updated row-by-row.
8. No new dependencies without an explicit owner decision (Zig stdlib only,
   by default).
9. `PARITY.md` divergences table updated if behavior differs from PYNE.
10. GLOSSARY.md entry in the same change for any new coined term.

Known harmless divergence from pyne-rust's gate: there is no `clippy`
equivalent. The gap is covered by `ReleaseSafe`, review, and the golden/parity
harness — not by silence. `zig fmt --check .` replaces `cargo fmt --check`.

## 6. Phased slice roadmap

Ordering mirrors pyne-rust's wave order (dependency order first: engine state
before accessors, object models before their members, enums before inputs that
use them), re-numbered for a green-field Zig port. Slice IDs are stable labels,
not promises of calendar order. Wave references in parentheses name the
pyne-rust slices being mirrored.

### Phase 0 — Scaffold and toolchain (one slice)

| Slice | Deliverable | Gate |
|---|---|---|
| **0** | `build.zig`, `build.zig.zon`, `src/root.zig` (empty `pyne` module), `tests/` skeleton, ported python harness (`scripts/parity_manifest.py`, `scripts/{lexer_golden,ast_dump,eval_golden,builtin_golden}.py`) and `parity/` seed (`pyne-builtins-0.7.6.txt`, **empty** `engine_supported.txt`, regenerated `gaps.json` showing 942 missing), fixtures + goldens copied, `scripts/verify.sh` oo:commands wired to `zig fmt --check .` / `zig build test`, this plan + `PARITY.md` linked from README (docs-only edit, if at all in this slice) | `zig build test` green; `verify.sh all` green; `parity_manifest.py --check` exit 0 (all-missing is a valid check state); goldens verify against PYNE |

### Phase 1 — Lexer and golden harness

| Slice | Deliverable | Gate |
|---|---|---|
| **1a** | Lexer contract as tests: token-type table, channel protocol (hidden/comment), INDENT/DEDENT synthesis, `<INDENT>`-style synthetic texts, code-point columns. Tests written against the 14 lexer fixtures + adversarial fixtures before implementation. | All lexer golden fixtures fail (no lexer yet) in the expected way — i.e., the gate is "harness runs and reports diffs", mirroring pyne-rust slice 1a |
| **1b** | Hand-written lexer: scanning, block-header/indent protocol, line-joining (hidden NEWLINE after operators/`to`/`by`/`in`/`dot`/open brackets), triple-quoted strings, `#` COLOR vs comment vs `#`-alone error, Unicode identifiers (`\p{L}`/`\p{Nd}` via `std.unicode`), diagnostics collector, no panics on garbage | All 14 lexer goldens byte-identical (`type,text,line,column,channel`, EOF included, channels preserved); adversarial fixtures produce diagnostics, not crashes; `zig fmt`/`zig build test`/goldens/manifest green |

### Phase 2 — Parser (recursive descent + Pratt)

| Slice | Deliverable | Gate |
|---|---|---|
| **2** | `ast` (tagged unions, spanned nodes, arena) + `parser` mirroring `PinescriptParser.g4` rule-for-rule; Pratt only for expressions, never statements; error-recovery tests mirroring PYNE's listener model; hook for `ast_dump.py --check` | All parser fixtures parse; AST goldens vs PYNE (or canonical S-expressions if PYNE dumps prove unstable — decision recorded in this doc's changelog); recovery tests pass; span assertions; no panics on malformed corpus |

### Phase 3 — Unparser

| Slice | Deliverable | Gate |
|---|---|---|
| **3** | `unparse` — parse → unparse → reparse is a fixed point; output text snapshots | Fixed-point holds on all fixtures; snapshot tests stable; `unparse_crosscheck.py`-equivalent behavior verified |

### Phase 4 — Evaluator (builtin-namespace wave order)

Preamble slice **E0** (before 4.1): `eval` skeleton — `Bar` input,
`EvalOutput` (plots/fills/drawings/strategy events/alerts as records, no
rendering), `Series` buffers, bar loop, `na` semantics, and a **thin IR
skeleton** (`ir` module with a `CallDyn` shared-dispatch seam, interpreter as
the only backend). Landing the IR seam here — not in Phase 5 — keeps every
subsequent eval slice dual-surface, exactly as pyne-rust's "both engines"
rule. If the seam proves premature at review, the fallback is an explicit
retrofit pass in Phase 5 with per-builtin IR tests; that fallback is a known
risk, recorded here so it is a decision, not a drift.

| Slice | Deliverable (namespace / pyne-rust wave) | Gate |
|---|---|---|
| **E1** | Scalar core: `math.*`, `str.*`, `color.*`, `input.*` (incl. `input.enum`, `input.session`), `plot.linestyle_*`, `runtime.error`, bare `iff`/`string` (≈ 29a + 29c) | builtin goldens (`builtins.tsv` rows) + unit tests; manifest rows flip to `implemented`; both surfaces (interp + `CallDyn`) |
| **E2** | Bare time intrinsics (`timenow`, `time_close`, `year`, … 14 names) and the bare scalar tail (`offset`, `max_bars_back`) (≈ 29b/29g) | bar-time semantics tests; UTC calendar; manifest rows flip |
| **E3** | `request.*` provider seam: `RequestProvider` vtable (Zig interface via struct of fn pointers or tagged provider union), default no-op provider → `na`; `request.security` HTF barmerge (`gaps_on/off`, `lookahead_on/off`, same-symbol passthrough), `security_lower_tf`, `seed` (≈ 29h) | mock provider tests; no network in tests; manifest rows flip |
| **E4** | `ta.*` standard wave: `vwap`, `hma`, `dema`, `tema`, `kama`, `cci`, `mfi`, `obv`, `ad`/`accdist`, `cum`, `roc`, `percentrank`, `variance`, `correlation`, oscillators (`adx`, `ao`, `aroon`, `uo`, `vpt`, `cmf`, `dpo`, `kst`, `sum`, `range`, `max`, `min`), stats tail (`kurtosis`, `skewness`, `r_squared`, percentiles), pivots/patterns (`pivot_point_levels`, `zigzag`, `supertrend`, …) (Phase 2 waves 2a–2d) | 195-case IR parity battery analogue; goldens; property tests on windowed state; manifest rows flip |
| **E5** | `strategy.*`: 3a closed-trade state + `max_drawdown`/`max_runup` tracking → 3b trade-detail accessors (`closedtrades.*`, `opentrades.*`, `first_index`, `eventrades`) → 3c aggregates (`avg_trade*`, `grossprofit*`, `netprofit_percent`, leverage, margin) → 3d order engine (`order`, `cancel`, `cancel_all`, OCA, `qty_percent`, `limit`/`stop`, `trail_*`, commission/slippage/margin) → 3e risk (`strategy.risk.*`, `default_entry_qty`, `convert_to_*`, `position_entry_name`) (Phase 3 waves 3a–3e) | multi-bar synthetic-bar ledger equality interp vs IR; commission/margin edge tests; manifest rows flip |
| **E6** | Collections: `array.*` remainder, then `map.*`, then `matrix.*` (largest single wave; split 3–4 slices; hand-rolled numeric kernels per §4.2) (Phase 4 waves 4a–4c) | per-wave gates; matrix known-answer tests; manifest rows flip |
| **E7** | Drawing objects: `chart.point.*` first, then `box.*`, `polyline.*`, `linefill.*`, `line.*`/`label.*`/`table.*` gaps (Phase 5 waves 5a–5d) | record-model parity tests (records in `EvalOutput`, no rendering); unknown-handle hard errors; manifest rows flip |
| **E8** | Host-adjacent: `ticker.*` (9 pure builders) first, then `alert`/`log.*` as record-only into `EvalOutput` (recommended, mirroring pyne-rust 37c), `footprint.*`/`volume_row.*` behind a provider seam (≈ Phase 6) | record-shape tests; no I/O; manifest rows flip only as genuinely implemented |
| **E9** | Bare aliases and legacy/extension names (≈ 31a–39b): bare v3/v4 aliases, bare legacy indicators, and the PYNE extension `ta.*`/extension-heuristic families (~80 names) — **only after an explicit owner decision on the extension library** (see open questions); until then these stay `missing` with notes | per-family slices; manifest rows flip; decision recorded |

Phase 4 exit gate: `parity/gaps.json` shows 942 implemented / 0 missing (or a
descoped-with-sign-off subset for `strategy.*`, mirroring the release bar).

### Phase 5 — IR/VM completion

| Slice | Deliverable | Gate |
|---|---|---|
| **5a** | IR parity for everything lowered so far (`CallDyn` shared path, span-keyed state); IR-native-only ops where a fused op pays off — never semantic divergence | full IR-vs-interp differential suite green on the whole builtin corpus |
| **5b** | IR completion: enum declarations, `export type`, `for…in` destructuring (`[index, value]` and `(key, value)`), `legacy.*` lowering (`legacy::call` shared with interpreter) | for-in/enum goldens; IR tests green |
| **5c** | JIT decision memo, **deferred, not built** (§7); written in `docs/port/JIT-DECISION.md` | written decision, owner sign-off; no code |

### Phase 6 — Release bar (0.1.0)

See §8. Slices here are mechanical: docs sync, clean-clone verification,
changelog, PARITY.md regeneration, owner release decision.

## 7. Risks specific to Zig

| Risk | Why it bites here | Mitigation |
|---|---|---|
| **No ANTLR-generated path** | Zig has no ANTLR target; the `.g4` grammar cannot be consumed. Same constraint pyne-rust had; the answer is the same: hand-written lexer/parser with golden gates, never a "close enough" generator | Lexer/parser are the highest-risk slices; goldens are byte-exact; grammar mirrored rule-for-rule; adversarial fixtures |
| **No numeric stack (no numpy/BLAS)** | TA stats (kurtosis, percentiles, EMA families) and `matrix.*` (Jacobi, Gaussian elimination) are hand-rolled; subtle FP edge behavior will diverge from PYNE/numpy if done casually | Known-answer vectors generated from PYNE itself; property tests (symmetry, inverse round-trips); NaN propagation tests; never `@floatCast`-and-pray |
| **Allocator discipline** | No GC; leaks and use-after-free are real; arena-per-bar means a leak per bar is unbounded | `std.testing.allocator`/GPA leak detection in every test; arena reset per bar; no allocator in globals; document ownership at every `pub fn` boundary; fuzz the bar loop |
| **Ecosystem gaps vs Rust crates** | No regex (PYNE-compatible regex is out of scope — `str.match` ships literal-only with spanned error, exactly as pyne-rust did, pending an owner decision), no `rayon`-class parallelism, no criterion (hand-roll or skip benchmarks), no clippy, weaker lint signal; `std` API churns between Zig releases | Pin toolchain (slice 0); stdlib-only policy; document each re-derived kernel; `zig fmt` is the only automated style gate — lean on review + ReleaseSafe |
| **Toolchain availability** | `zig` **0.17.1 installed 2026-12-02** (`/home/jango/.local/bin/zig`, on PATH); risk is now pinning/CI and future hosts, not absence | Pin the version; CI image must install/pin it — open question §9 |
| **Unicode/columns** | ANTLR columns are code points; Zig strings are bytes | `std.unicode` decoding in the lexer; golden mismatch is the detector |
| **JIT/Cranelift tier has no equivalent** | pyne-rust's `jit` feature exists; Zig has no Cranelift integration path of comparable maturity; LLVM-C route is a heavy dependency and a second compiler to maintain | **Explicit defer**: the IR/VM is the execution engine; no JIT in 0.1.0 or on this plan. Revisit only after 0.1.0 as its own plan |
| **PYNE-vs-pyne-rust divergences leak into pyne-zig** | pyne-rust deliberately diverges (e.g. `str.match` literal-only; `str.format_time` single-pass) | Each pyne-rust divergence is re-adjudicated against PYNE in the owning slice: match PYNE, or document the divergence in `PARITY.md`. No silent inheritance |
| **Golden drift from hand-editing** | Goldens are data; hand edits corrupt the gate | Goldens only ever regenerated via the python harnesses; review diffs on regen |
| **Manifest dishonesty** | "Counts feel done" — declaring victory early | `engine_supported.txt` flips row-by-row in the same PR as the implementation; `--check` in the gate; PARITY.md targets, never claims |

## 8. Definition of done — 0.1.0 (release bar)

Adapted from pyne-rust's release bar. **All** are required; none is implied by
green tests alone:

1. Phases 1–5 complete; Phase 4 complete or `strategy.*` (or another named
   wave) explicitly descoped **with owner sign-off**, recorded in this doc.
2. **Zero unclassified names** in `parity/gaps.json` — every one of the 942
   registered names is `implemented`; enforced by
   `python3 scripts/parity_manifest.py --check` inside `verify.sh`.
3. Smoke corpus re-run green on **≥ 2 machines or in CI** (corpus location is
   an open question — pyne-rust could not re-materialize `/tmp/pyne-libs`;
   see §9). **Waived by the owner for 0.1.0 on 2026-12-04** (recorded in
   `docs/port/PARITY.md`); not met, and it stays a post-0.1.0 item.
4. `PARITY.md` counts match the manifest exactly (942/942), with **no `stub`
   entries** outside an explicit, documented, owner-approved stub list — and
   the target is zero.
5. `./scripts/verify.sh all` green on a clean clone, plus the ReleaseSafe
   equivalent of `--all-features` if/when any build-time option exists (if
   none ever exists, this line collapses into (2)+(7)).
6. Docs updated in the same release: `README.md`, `PARITY.md`, `CHANGELOG.md`,
   `okf/` per repo rules; this plan marked **implemented** with the tagged
   `v0.1.0` release.
7. **No public claim of "Pine v6 compatible"** — README and docs say
   "partial, see PARITY.md" until this bar is met. pyne-rust holds the same line.

## 9. Open questions

1. **Is the FastAPI/uvicorn PYNE Python backend in scope?** **Decision
   (2026-12-02, owner): in scope for pyne-zig, but scheduled after engine
   parity.** The PYNE Python backend service (FastAPI/uvicorn
   `pynescript/backend/`) is deferred to its own phase after Phase 6 (0.1.0
   engine bar); it gets its own plan and likely its own seats. The engine gate
   does not depend on it, and this plan does not design it.
2. **Release target / registry for a Zig package?** No Zig equivalent of
   crates.io/npm exists as a settled default. Candidates: (a) git tag +
   `build.zig.zon` consumed via git URL (Zig-idiomatic today), (b) mirror into
   the hoox registry/docs site only, (c) wait for a de-facto registry. Blocks
   the wording of the 0.1.0 install docs, not any slice. (pyne-rust's own 0.1.0
   is not on crates.io either — the bar here is release-tag + docs, not a
   registry publication, unless the owner says otherwise.)
3. **Seat-cap approval for adding an `oo-zig` seat** — being decided by the
   Principal Engineer/user. Until decided, pyne-zig work is owned by oo-spec-2;
   if the seat is approved, ownership and this plan transfer in the same change.
4. **Zig toolchain**: **resolved locally (2026-12-02)** — 0.17.1 installed at
   `/home/jango/.local/bin/zig` (symlink to `~/.local/zig/zig-0.17.1/`), on
   PATH. Remaining sub-question: which CI image/pinning for other machines; a
   fresh `git clone` on this host is verified (release card log), while
   verification on other machines remains open.
5. **Smoke corpus**: where the corpus lives and who re-materializes it
   (pyne-rust's last run recorded 19/20, durable set 19/19, but the corpus was
   not re-runnable there). Needed for release-bar line 3.
6. **PYNE extension library** (`*_signal`/`*_score`/heuristic family, ≈60 `ta.*`
   names + bare extensions): chase or not? pyne-rust's owner ruled
   "all 942 in scope" on 2026-12-01, which includes them; pyne-zig inherits
   that ruling unless the owner says otherwise. Listed here so it is a
   decision, not a default buried in E9.
7. **`str.match` / `str.format_time`**: port pyne-rust's documented
   divergences (literal-only match; single-pass format-time) or match PYNE
   exactly (needs a regex decision)? Recommendation: match PYNE where feasible;
   otherwise adopt pyne-rust's divergence **and its documentation** — but this
   needs an explicit call before E1 lands.
8. **License**: does pyne-zig keep the AGPL-3.0-or-later / commercial dual
   license and the copyright headers? Affects slice 0's file headers and any
   future release.
9. **divergence register**: should pyne-zig maintain a machine-checked
   divergence list (like `parity/overrides.tsv` generalized), or is `PARITY.md`
   prose sufficient? Cheap to do; needs a yes/no.

## 10. Immediate next slice

**Slice 0 — scaffold + golden-harness POC on ONE lexer fixture.** The smallest
change that produces a real green gate, and it de-risks the two SCARY unknowns
(Zig availability, harness porting) before any lexer work:

1. Open question 4's local half is resolved (2026-12-02: Zig 0.17.1 installed
   on this host); slice 0 proceeds on the local toolchain. The CI/clean-machine
   pinning sub-question (§9) remains open and does not block slice 0 here.
2. `build.zig` + `build.zig.zon` + `src/root.zig` (empty `pyne` module);
   `zig build test` passes trivially.
3. Port `scripts/parity_manifest.py` (paths only), seed `parity/` with the
   registry snapshot and an **empty** `engine_supported.txt`; regenerate
   `gaps.json` (942 missing); `--check` exits 0.
4. Copy `tests/fixtures/lexer/colors.pine` + its goldens
   (`tests/golden/lexer/colors.json` and `tests/golden/lexer_tsv/colors.tsv`) and the
   golden-check scripts; write the Zig-side golden-runner test helper.
5. Implement **only enough** lexer to tokenize `colors.pine`; the Zig test
   asserts byte-equality against `colors.tsv`. If the fixture needs a token the
   skeleton lacks, stub it red — slice 1b owns completeness.
6. Wire `verify.sh`: `FORMAT_CMD='zig fmt --check .'`, `TEST_CMD='zig build test'`;
   keep `okn` and `oo:custom` untouched; add the golden check to the artifact step.
7. Gate: `./scripts/verify.sh all` exits 0 **and** the colors-fixture parity
   test passes. `PARITY.md` unchanged (0/942). No other files touched.

Explicit non-goals for slice 0 (repeat, because they are tempting): no parser,
no AST, no eval, no IR, no other lexer fixtures wired, no release metadata, no
publishing, no config/HQ edits outside the `verify.sh` `oo:commands` block.

## Changelog

- 2026-12-02: Zig 0.17.1 installed 2026-12-02 at `/home/jango/.local/bin/zig` (symlink to `~/.local/zig/zig-0.17.1/`); docs synced to that state (§2 tables, §1 attribution, §7 risk row, §9 Q4, §10 step 1, PARITY.md).
- 2026-12-02: Initial plan. Author: oo-spec-2. No engine code exists; no slices
  delivered. PARITY.md created as the target-only parity report of record.
