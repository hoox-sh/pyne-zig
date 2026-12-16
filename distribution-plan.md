# Distribution plan — pyne-zig

**Status:** plan + scaffolding implemented (2026-12-14) — **owner go given
(2026-12-15):** remote `https://github.com/hoox-sh/pyne-zig.git` added,
full history pushed to `main`, `v0.2.0` tagged and published (GitHub
Release + ghcr image; executed 2026-12-16). Execution record at the bottom.
Publishing steps that remain owner-gated (tap/bucket/AUR creation, code
signing) are listed under "Decision needed from owner".
**Date:** 2026-12-14 · **Author:** engineering seat (oo-spec-2)
**Where this lives:** repo root, next to `LICENSING.md` (same convention as
`pyne-ts/distribution-plan.md`). Owner may move it.

## Baseline (verified 2026-12-14, this checkout)

What exists today, with the probe results that shape the plan:

- **No remote.** The repository was local-only until **2026-12-15**, when
  the owner ordered the first push (`https://github.com/hoox-sh/pyne-zig.git`;
  the GitHub side existed since 2026-12-13, public, description/homepage/topics
  set, empty). Pushed as `main`, full history, per decision 1 below.
- **Artifacts the build produces:** `pyne-backend` (the HTTP/WS engine
  service; the only shippable binary) and `pyne-bench` (internal benchmark
  harness — not shipped, same policy as pyne-rust). The engine itself is a
  Zig module (`pyne`) consumable through `build.zig.zon`.
- **Cross-target matrix, all `ReleaseSafe`, verified locally today:**

  | Target | Result | Notes |
  | --- | --- | --- |
  | `x86_64-linux-gnu` | ✅ builds | native |
  | `x86_64-linux-musl` | ✅ builds | **fully static**, ~20.8 MB |
  | `aarch64-linux-gnu` | ✅ builds | ARM fixes required (below) |
  | `aarch64-linux-musl` | ✅ builds | **fully static** |
  | `x86_64-macos` | ✅ builds | macOS entropy fix required |
  | `aarch64-macos` | ✅ builds | ARM alignment fix required |
  | `x86_64-windows-gnu` | ✅ builds | compile-verified; runtime unverified |

- **Portability findings fixed in this change** (they blocked every
  non-native target):
  - **F1 — `SQLITE_TRANSIENT` alignment.** `@ptrFromInt(maxInt(usize))` to a
    function-pointer type fails on ARM (aligned function pointers). The
    sentinel is now materialized by copying its bits into a typed slot
    (`backend/db.zig::transientDestructor`) — the documented Zig workaround;
    the value is the exact C `((sqlite3_destructor_type)-1)`.
  - **F2 — `std.c.getrandom` is Linux-only.** New `backend/osal.zig` seam:
    `getrandom(2)` on Linux, `arc4random_buf(3)` on macOS/BSD,
    `RtlGenRandom` (`advapi32!SystemFunction036`) on Windows; the duplicated
    implementations in the key store and run plane now share it.
  - **F3 — `std.c.clock_gettime` is broken on Windows** (`clockid_t` is void
    there). All clock reads moved behind `backend/osal.zig`:
    `CLOCK_MONOTONIC`/`CLOCK_REALTIME` on POSIX, the query performance
    counter and `GetSystemTimeAsFileTime` on Windows.
  - **F4 — Windows server loop.** `std.posix.poll` and `sigaction` are
    compile-blocked on this Zig release's Windows target; the Windows loop
    blocks in `accept` and Ctrl-C uses the default console handler, and the
    per-IP auth limiter buckets Windows peers as `"unknown"` (no
    `std.Io` peer-name path) until a ws2_32 shim lands.
- **The golden harness is CI-reproducible:** `hoox-pyne==0.7.6` — the exact
  parity pin — is on PyPI, so `scripts/*_golden.py --check` and
  `parity_manifest.py --check` run in a plain runner with
  `pip install hoox-pyne==0.7.6`. No sibling checkout needed.
- **`okn` (the OKF validator) is not installable in CI** — it is a local
  binary from the private `openOrchestrate` tree and is not on any registry.
  CI mirrors the pyne-rust precedent: run every gate that a runner can
  reproduce and leave OKF to the local pre-commit hook (notice step in CI).
- **Zig is pinned twice:** `build.zig.zon` says `minimum_zig_version =
  "0.17.1"` and CI pins `mlugg/setup-zig` to the same version.
- **Docker is provable locally** (Docker 29.10.1) — the image below is
  build- and smoke-tested in this change.

## What this plan serves

| Channel | Status | Mechanics |
| --- | --- | --- |
| GitHub Release tarballs | ✅ wired, tag-gated | `release.yml`: 7 targets × `tar.gz` (zip for Windows), each staged with `LICENSE` + `NOTICE` + `SOURCE.txt` (AGPL §6 corresponding-source pointer), `SHA256SUMS`, Sigstore keyless build-provenance attestation |
| `.deb` / `.rpm` | ✅ wired, tag-gated | nfpm (pinned + checksum-verified) from the same staged layout for `linux-x64` and `linux-arm64`; attached to the same release and covered by `SHA256SUMS` |
| Container image | ✅ wired, tag-gated | `Dockerfile` + `docker.yml`: musl-**static** `pyne-backend` in a `FROM scratch` image (no base distro, non-root uid), multi-arch `linux/amd64` + `linux/arm64` on `ghcr.io/hoox-sh/pyne-zig` on `v*` tags only; build + smoke on every push |
| Zig package dependency | ✅ verified | `build.zig.zon` URL + hash against the deterministic `pyne-zig-0.2.0-source.tar.gz` release asset (git archive of the tag; GitHub auto-archives are not byte-stable); consumer verified end-to-end |
| Homebrew tap | ✅ live | `hoox-sh/homebrew-tap` published 2026-12-16 (owner order) with the v0.2.0 hashes; source of record `packaging/homebrew-tap/` |
| Scoop bucket | ✅ live | `hoox-sh/scoop-bucket` published 2026-12-16 (owner order) with the v0.2.0 hash; manifest autoupdates from `SHA256SUMS` |
| AUR package | 📝 hashes filled, upload pending | `packaging/aur/` PKGBUILD carries the v0.2.0 checksums; the AUR push needs an owner AUR account + SSH key |

Zig consumers depend on the engine module like this (hash computed with
`zig fetch` against the release source archive — the asset is a
deterministic `git archive` of the tag, sha256
`bdde974c8ee79297dae8f2ed700b806fff0c50f20df224352ddd4b39a4cd6613`;
GitHub's auto-generated tag archives are **not** byte-stable and must not
be used as `.url`s). Verified end-to-end: a scratch consumer resolved the
hash, compiled, and imported the `pyne` module from this asset:

```zig
// build.zig.zon
.dependencies = .{
    .pyne = .{
        .url = "https://github.com/hoox-sh/pyne-zig/releases/download/v0.2.0/pyne-zig-0.2.0-source.tar.gz",
        .hash = "pyne-0.2.0-WAL8y4HqNADgNoQcXUGgdvZMy5ggo5l4zsJXGmIiliNu",
    },
},
```

## CI (`.github/workflows/ci.yml`)

Mirrors the local `./scripts/verify.sh` plus what a runner adds:

- **fmt** — `zig fmt --check .`
- **test (ubuntu-latest)** — `zig build test` in debug **and** ReleaseSafe,
  then the parity artifacts (`parity_manifest.py --check`, `ast_dump.py`,
  `unparse_golden.py`, `builtin_golden.py`, `eval_golden.py`) with
  `pip install hoox-pyne==0.7.6`
- **okf** — notice-only skip (local `okn` binary; the pre-commit hook owns
  this gate)
- **backend-smoke (ubuntu-latest)** — builds `pyne-backend`, starts it on a
  loopback port, asserts the frozen `/health` envelope and a `POST /run`
  interpret round-trip, then shuts it down
- **cross-build matrix (ubuntu-latest)** — all 7 targets, `ReleaseSafe`,
  compile gate
- **test (macos-latest, arm64)** — native `zig build test` + backend smoke: the
  real darwin-arm64 runtime proof
- **test (windows-latest)** — native `zig build test` + backend smoke: the
  Windows runtime proof this plan could not produce locally; expected green
  after F1–F4, and the first push is the evidence

## Release (`release.yml`) and container (`docker.yml`)

Both copy the pyne-ts patterns with the pyne-zig specifics:

- `release.yml`: `v*` tags plus `workflow_dispatch` dry runs (build + job
  artifacts, nothing published). Matrix of the 7 targets, staged archives
  with the AGPL payload, nfpm `.deb`/`.rpm`, per-asset smoke of the
  `linux-x64` binary before upload, `SHA256SUMS`, keyless provenance
  attestation, `softprops/action-gh-release` upload. Binaries are **not
  code-signed** — Gatekeeper/SmartScreen will warn; documented in the
  release body.
- `docker.yml`: build + smoke (`/health`) on every push to `main` and PRs,
  push `linux/amd64` + `linux/arm64` to `ghcr.io/hoox-sh/pyne-zig` **only on
  `v*` tags** with the default `GITHUB_TOKEN`.

## Rejected

| Candidate | Why not |
| --- | --- |
| npm / PyPI wrapper package | The deliverable is a Zig module + a server binary; a JS/Python wrapper adds a version-skew surface for zero named consumers |
| A `pyne` CLI binary | pyne-zig ships the **server**; a CLI would duplicate pyne-rust/pyne-ts territory — revisit on a concrete ask |
| Hosted apt repository | `.deb` release assets cover Debian/Ubuntu; a hosted repo is standing infrastructure (mirrors, signing keys) with no demand signal |
| Code signing / notarization now | Paid Apple/Microsoft certificates; unsigned + documented beats never-released (same call as pyne-ts) |
| Dynamic-linked darwin/windows assets | musl gives Linux a static story; macOS/Windows static is either unsupported or impractical — gnu/msvc-style dynamic is the family norm |
| Publish `zig-out` per commit | Release-channel noise; tags are the go/no-go signal everywhere else in the family |

## Decision needed from owner

1. **First push** — **DECIDED (2026-12-14): approved, branch only.** Rename
   `master`→`main` (family convention; matches the repo's default branch),
   push the full history, **no tags** — the local `v0.1.0` tag stays
   unpushed so `release.yml` stays inert. Applied after the checker's review
   verdict on the distribution card.
2. **First release tag** — **DECIDED (2026-12-15): approved — `v0.2.0`.**
   Owner order (chat, 2026-12-15): "add remote and check full ci and
   workflows and create a distribution plan and push tag publish". The
   release workflow got the *next* tag after 0.1.0, which is `v0.2.0`
   (backend phases 0–3a + portability + the pipeline itself are in it);
   the local `v0.1.0` stays unpushed per decision 1. `build.zig.zon`
   bumped to `0.2.0` in the same change so the nfpm packages and the ghcr
   image tag match the release tag.
3. **Windows in the release matrix** — **DECIDED (2026-12-16): keep it.**
   The first windows-latest CI run reported green (native `zig build test` +
   backend smoke, ci run 49782093727 on the tagged tree); the asset ships
   build-verified with the runtime proof on every push.
4. **Tap/bucket/AUR creation** — **DECIDED (2026-12-16): tap + bucket
   created and published** on the owner's "do all" order —
   `hoox-sh/homebrew-tap` and `hoox-sh/scoop-bucket` are live with the
   v0.2.0 hashes. The **AUR upload stays pending**: it requires an owner
   AUR account + SSH key; the PKGBUILD is finalized with real checksums
   and ready per `packaging/aur/README.md`.

## Risks & rollback

- Every workflow is inert until the first push and none of them publish
  without a `v*` tag; rollback for a botched release is deleting the release
  and re-running on a fixed tag.
- The Windows CI job is the one genuinely unverified surface; if it runs
  red on the first push, the fix is scoped to `backend/osal.zig` /
  `backend/main.zig` (F2–F4) and does not touch the engine.
- The container image is `FROM scratch`: no shell, no package manager —
  debugging happens via the HTTP surface and mounted volumes; `VOLUME /data`
  holds the SQLite key store.
- AGPL: every binary archive carries `LICENSE` + `NOTICE` + `SOURCE.txt`
  pointing at the release tag; the image labels carry the same pointers.

## What this plan deliberately did not do

~~Push to the remote, cut a tag, publish a release, push an image to ghcr.io,
create a Homebrew tap / Scoop bucket / AUR package, or sign anything. All of
those are owner actions recorded above.~~

**Superseded (2026-12-15):** the owner ordered the push, the `v0.2.0` tag,
and the publish (chat, same day) — executed with this plan. Still owner-gated
and deliberately not done: Homebrew tap / Scoop bucket / AUR package creation
(all three drafts wait on real asset hashes and an explicit owner order) and
code signing / notarization (paid certificates, rejected for now).

## Execution record (2026-12-16)

Everything the owner ordered on 2026-12-15, executed and verified:

- **First push** — remote `https://github.com/hoox-sh/pyne-zig.git` added,
  `master`→`main`, full signed history pushed; the GitHub default branch set
  itself to `main`; no tags were sent (`v0.1.0` stays local-only, decision 1).
- **CI bring-up** — the first live runs surfaced four runner-only defects,
  each fixed and re-verified on the runners:
  1. `mlugg/setup-zig@v1` cannot resolve Zig 0.17.1 (requested the nightly
     filename from `ziglang.org/builds` → 404) → `@v2` (`c547bee`);
  2. the `macos-14` runner image is retired ("configuration not supported")
     → `macos-latest` (`c30a72b`);
  3. `backend_db_test`'s file DB hardcoded the dev-box path
     `/mnt/data/tmp/oo-p2a` — uncreatable on runners (`AccessDenied` /
     `ReadOnlyFileSystem`) → unique `std.testing.tmpDir` under
     `.zig-cache/tmp/` (`d10a786`);
  4. release staging installed `zig-out/bin/pyne-backend` without the
     windows `.exe` suffix ("install: cannot stat") → `matrix.ext` on both
     ends (`d10a786`).
  Tag-candidate gates all green: ci run `49782093727` (fmt, debug +
  ReleaseSafe suites, the 5 parity artifacts, backend smoke, the 7-target
  cross matrix, native darwin-arm64 and windows jobs), Docker run
  `49782093646`, and a release **dry run** `49782100365` (build + package +
  SHA256SUMS only, publish/attest jobs correctly gated off).
- **Tag** — signed annotated `v0.2.0` at `d10a786` (GPG EDDSA
  `19A4A504B0671B7F`), pushed 2026-12-16.
- **Release** —
  <https://github.com/hoox-sh/pyne-zig/releases/tag/v0.2.0> is live with 12
  assets: `pyne-backend-{linux-x64,linux-x64-musl,linux-arm64,linux-arm64-musl,darwin-x64,darwin-arm64}.tar.gz`,
  `pyne-backend-windows-x64.zip`, `pyne-backend_0.2.0-1_{amd64,arm64}.deb`,
  `pyne-backend-0.2.0-1.{x86_64,aarch64}.rpm`, and `SHA256SUMS`; every asset
  is covered by a Sigstore build-provenance attestation (workflow run
  `49784872412`; verify with
  `gh attestation verify <file> --repo hoox-sh/pyne-zig`).
- **Container** — `ghcr.io/hoox-sh/pyne-zig:0.2.0` and `:latest` are live,
  multi-arch `linux/amd64` + `linux/arm64` with provenance attestations in
  the index (workflow run `49784872252`); anonymous pull verified (200) —
  the image is public.
