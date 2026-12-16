# Changelog

All notable changes to pyne-zig are documented here.

## [Unreleased]

### Added

- Initialized the OpenOrchestrate team, hooks, and knowledge bundle.
- **Backend phase 3 — the core run plane is complete.** `POST /run/batch`
  (max 8 scripts, per-script `EXECUTION_ERROR` sanitization, exactly-12-key
  success items); `POST /optimize` — the full `run_study` port with a
  bit-exact CPython 3.14 MT19937 (seed 7 reproduces the frozen case's
  params), random/grid/TPE samplers, walk-forward validation, and the
  strategy-stats pairing; `POST /compile/prewarm` (manual body, cap 16,
  per-script parse isolation); `WS /ws/run` (the frozen 8-frame
  transcript, result frame ≡ the REST `/run` envelope, live upgrade wired);
  and the owner-approved cooperative fuel budget — bar iterations +
  dispatches, checked at the two cooperative points both engine surfaces
  share, answering `504` + `timed_out` on exhaustion (the recorded
  divergence from the oracle's 500), with `PYNE_RUN_TIMEOUT` /
  `PYNE_RUN_TIMEOUT_MAX` envs.
- **Packaging channels live:** `hoox-sh/homebrew-tap` and
  `hoox-sh/scoop-bucket` published with the v0.2.0 hashes (checker-verified
  against the release `SHA256SUMS`); the AUR `PKGBUILD` finalized pending
  an owner AUR account.
- **Zig module dependency channel verified:** the release gained the
  deterministic `pyne-zig-0.2.0-source.tar.gz` (a `git archive` of the
  signed tag; GitHub's auto-archives are not byte-stable) and a consumer
  proven end-to-end — fetch, compile, `import pyne`.
- Workflow dependency bumps (docker actions, `download-artifact@v8`,
  `action-gh-release@v3`) — release dry run proven on the new versions.

### Fixed

- `zig build test` never collected inline tests from named modules (root
  files only) — the phase-3c prewarm unit tests were silently not running;
  they moved into the suite where they execute (and the same audit applied
  everywhere else).

## [0.2.0] — 2026-12-16 (tagged v0.2.0)

The 0.2.0 backend release: the `pyne-backend` HTTP/WS engine service ships,
and with it the first published distribution — GitHub Release binaries for
seven targets, `.deb`/`.rpm` packages, and a static multi-arch container
image on `ghcr.io/hoox-sh/pyne-zig`. The annotated **`v0.2.0`** tag marks
the release commit. The local `v0.1.0` engine tag stays unpushed
(`distribution-plan.md` decision 1); `v0.2.0` is the first public release.

### Added

- **HTTP/WS skeleton (backend phase 1)** — the `pyne-backend` binary on
  `std.http.Server`: shared error envelope, 404/405 routing, CORS, body cap
  and request id, plus the WebSocket handshake and frame loop over the
  in-memory transport. Everything is gated against the frozen phase-0
  Python contract corpus (**50 / 50** route rules, 126 cases, deterministic
  `--twice`).
- **SQLite + auth (backend phase 2)** — vendored SQLite 3.55.0 amalgamation
  (SHA3-256 verified), thin DB layer (WAL, `synchronous=NORMAL`), the
  PBKDF2-HMAC-SHA256 API-key store (`pyn_v2_` minting, legacy `pyn_`
  fallback, tier limits, usage counters), the auth routes
  (`POST /auth/create_key`, `GET /auth/usage`, `POST /auth/validate`), and
  the sliding-window per-IP rate limiter (30 req / 60 s default;
  `AUTH_RATE_LIMIT` / `AUTH_RATE_WINDOW_SEC`).
- **Run plane (backend phase 3a)** — `POST /run` interpret with the oracle
  error codes (`UNKNOWN_FIELDS`, `MISSING_FIELD`, `INVALID_FIELD`,
  `INVALID_BODY`, `SCRIPT_ERROR`), inline bars → `eval.Bar`, and
  `EvalOutput` serialization against the frozen run-response schema.
- **Cross-target portability** — `backend/osal.zig`, the per-OS seam
  (entropy: `getrandom` / `arc4random_buf` / `RtlGenRandom`; clocks:
  `CLOCK_MONOTONIC` / `CLOCK_REALTIME` vs QPC + `GetSystemTimeAsFileTime`),
  the `SQLITE_TRANSIENT` bit-copy for ARM-aligned function pointers, and
  the Windows accept loop. All seven targets build `ReleaseSafe`: linux
  gnu/musl (x64, arm64), darwin (x64, arm64), windows-x64; both musl builds
  are fully static.
- **Distribution pipeline** — `ci.yml` (fmt, debug + ReleaseSafe suites, the
  five parity artifacts against `hoox-pyne==0.7.6`, live backend smoke, the
  7-target cross matrix, native macOS + Windows jobs), `release.yml`
  (`v*`-tag-gated: seven staged archives with `LICENSE` + `NOTICE` +
  `SOURCE.txt`, nfpm `.deb`/`.rpm`, `SHA256SUMS`, Sigstore build
  provenance), `Dockerfile` + `docker.yml` (musl-static `FROM scratch`
  image, multi-arch push to `ghcr.io/hoox-sh/pyne-zig` on `v*`), packaging
  drafts for Homebrew / Scoop / AUR, Dependabot, and the issue/PR templates.
  The plan of record is [`distribution-plan.md`](distribution-plan.md).

### Verification

- `zig build test` and `zig build test -Doptimize=ReleaseSafe`: **416 / 416**
  tests, **70 / 70** build steps.
- `python3 scripts/parity_manifest.py --check`: `implemented=942 missing=0`.
- All seven cross targets build:
  `zig build backend -Dtarget=… -Doptimize=ReleaseSafe` (exit 0).
- `./scripts/verify.sh all`: exit 0.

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
