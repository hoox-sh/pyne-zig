<!--
  Copyright (c) 2026 HOOX · jango-blockchained (hoox-sh)
  SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
-->

# pyne-zig

Zig implementation of the **PYNE Pine Script v6 toolchain**: lexer → parser →
AST → unparser → evaluator → IR/VM, plus the `pyne-backend` HTTP/WS engine
service.

**0.2.0** · module `pyne` · [releases](https://github.com/hoox-sh/pyne-zig/releases) + `ghcr.io/hoox-sh/pyne-zig`

<div align="center">

![HOOX — Distributed by design](brand/png/tagline-distributed-by-design-github-1280x640-br-split-dark.png)

[![HOOX](https://img.shields.io/badge/HOOX-mesh-f38020?style=flat-square)](https://github.com/hoox-sh/hoox)
[![PYNE](https://img.shields.io/badge/PYNE-engine-3776ab?style=flat-square)](https://github.com/hoox-sh/pyne)
[![AXIS](https://img.shields.io/badge/AXIS-chart-5a0fc8?style=flat-square)](https://github.com/hoox-sh/axis)
[![CI](https://img.shields.io/github/actions/workflow/status/hoox-sh/pyne-zig/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/hoox-sh/pyne-zig/actions/workflows/ci.yml)
[![Zig](https://img.shields.io/badge/Zig-0.17.1-f7a41d?style=flat-square&logo=zig)](https://ziglang.org/)
[![Parity](https://img.shields.io/badge/parity-942%2F942-3776ab?style=flat-square)](docs/port/PARITY.md)
[![Tests](https://img.shields.io/badge/tests-483-22c55e?style=flat-square)](docs/port/PARITY.md)
[![License](https://img.shields.io/badge/license-AGPL--3.0--or--later_OR_LicenseRef--Commercial-6b7280?style=flat-square)](LICENSING.md)

[hoox.sh](https://hoox.sh) · [hoox.sh/pyne-zig](https://hoox.sh/pyne-zig) · [docs](https://hoox.sh/pyne-zig/docs) · [CHANGELOG](CHANGELOG.md)

</div>

pyne-zig is the **Zig engine** member of the [PYNE](https://github.com/hoox-sh/pyne) toolchain. [HOOX](https://github.com/hoox-sh/hoox) is the execution mesh; [AXIS](https://github.com/hoox-sh/axis) is the charting PWA. All three publish under [hoox.sh](https://hoox.sh).

---

## Status

- **0.2.0 (tagged v0.2.0, 2026-12-16).** First published release: the
  `pyne-backend` HTTP/WS engine service — SQLite key store, auth + rate
  limiting, `POST /run` interpret — with the full distribution pipeline:
  GitHub Release binaries (7 targets), `.deb`/`.rpm`, and the multi-arch
  `ghcr.io/hoox-sh/pyne-zig` image. Cross-target portability landed with it
  (`backend/osal.zig` seam, `SQLITE_TRANSIENT` bit-copy, Windows accept
  loop). Channel mechanics and gates: [`distribution-plan.md`](distribution-plan.md).
- **0.1.0 (tagged v0.1.0, 2026-12-04).** Registry complete: **942 / 942** PYNE
  0.7.6 registered builtins implemented, **0** missing, **0** stubs, **0**
  out-of-scope. The smoke corpus was **waived by the owner for 0.1.0**
  (explicit waiver, not re-materialized, not claimed as met); the clean-clone
  verification passed on the tagged tree (log attached to the release card).
  [`docs/port/PARITY.md`](docs/port/PARITY.md) is the report of record.
- **Tests:** **483 / 483** green in debug and ReleaseSafe (**80 / 80** build
  steps), with every builtin wave run through both execution surfaces — the
  interpreter and the IR — plus the golden, parity, backend, and run-plane
  suites.
- **Backend:** the Zig service port's **phase 3 (core run plane) is complete**
  ([`docs/port/BACKEND-PLAN.md`](docs/port/BACKEND-PLAN.md)) —
  `POST /run`, `/run/batch`, `/optimize` (a bit-exact CPython MT19937 under
  the study), `/compile/prewarm`, and `WS /ws/run` are all landed with the
  cooperative fuel budget (`504` + `timed_out` on exhaustion), gated against
  the frozen Python contract corpus. Sessions, the engine-owned data plane,
  and the sidecar cutover (phases 4–7) pend the owner go.
- **Not TradingView certified; partial where documented.** pyne-zig is a
  PYNE-parity engine, not a TradingView product: deliberate divergences are
  listed in [`docs/port/PARITY.md`](docs/port/PARITY.md), and no compatibility
  claim is made.

## Install

**At a glance** — the full channel matrix and mechanics live in
[`distribution-plan.md`](distribution-plan.md):

| Channel                 | Install                                                                                     | Status                                    |
| ----------------------- | ------------------------------------------------------------------------------------------- | ----------------------------------------- |
| Build from source      | `zig build backend -Doptimize=ReleaseSafe` (Zig **0.17.1**)                                 | ✅ works today                             |
| GitHub Release tarballs | linux x64/arm64 (gnu + **musl static**) · darwin x64/arm64 · windows x64                     | ✅ live — [v0.2.0](https://github.com/hoox-sh/pyne-zig/releases/tag/v0.2.0) |
| `.deb` / `.rpm`        | `sudo dpkg -i pyne-backend_<v>_amd64.deb` · `sudo rpm -i --nosignature pyne-backend-*.rpm`   | ✅ live — release assets (nfpm)            |
| Container image        | `docker run --rm -p 8080:8080 ghcr.io/hoox-sh/pyne-zig`                                     | ✅ live (`FROM scratch`, musl-static)     |
| Zig module dependency   | `build.zig.zon` URL + hash from the release source archive                                  | ✅ documented (no central Zig registry)    |
| Homebrew / Scoop        | `brew tap hoox-sh/tap && brew install pyne-backend` · `scoop bucket add hoox-sh https://github.com/hoox-sh/scoop-bucket && scoop install pyne-backend` | ✅ live — [hoox-sh/homebrew-tap](https://github.com/hoox-sh/homebrew-tap) + [hoox-sh/scoop-bucket](https://github.com/hoox-sh/scoop-bucket) |
| AUR                     | `packaging/aur/` PKGBUILD finalized with v0.2.0 checksums — upload pends an owner AUR account                     | 📝 pending upload                        |

From source:

```sh
git clone https://github.com/hoox-sh/pyne-zig.git
cd pyne-zig
zig build test                       # 483/483, debug + ReleaseSafe
zig build backend -Doptimize=ReleaseSafe
PYNE_BACKEND_ADDR=127.0.0.1:8080 ./zig-out/bin/pyne-backend
```

The server binds `PYNE_BACKEND_ADDR` (default `127.0.0.1:8080`), keeps its
SQLite key store under `API_KEY_STORE_SQLITE` (default `/data/api_keys.db`),
and reads `ADMIN_TOKEN` / `AUTH_RATE_LIMIT` / `DATAFEED_ALLOW_INLINE_KEYS` /
`ALERT_WEBHOOK_ALLOW_PRIVATE`. No TLS — terminate at your reverse proxy.

<!-- oo:readme:begin -->
## OpenOrchestrate

This repository uses a six-seat OpenCode team: Chief, Ops, Checker, two
Specialists, and Misc. The team is configured in `.oo/`.

| File                | Purpose                                  |
| ------------------- | ---------------------------------------- |
| `.oo/board.md`      | The work queue.                          |
| `.oo/playbook.md`   | Operating rules and gates.               |
| `okf/index.md`      | The knowledge bundle.                     |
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

---

## Ecosystem

```
                    https://hoox.sh
           ┌──────────────┼──────────────┐
           ▼              ▼              ▼
         HOOX            PYNE           AXIS
    (edge execution)  (Pine engine)  (charting UI)
```

| Product | Role | Docs |
| --- | --- | --- |
| **HOOX** | Signal in → risk → CEX / DEX hop → notify | [docs.hoox.sh](https://docs.hoox.sh) |
| **PYNE** | Pine Script™ grammar, AST, dual-engine runtime, LSP, Pro API | [hoox.sh/pyne/docs](https://hoox.sh/pyne/docs) |
| **AXIS** | Installable charting PWA (Solid + Vite; offline via Pyodide) | [hoox.sh/axis/docs](https://hoox.sh/axis/docs) |
| **pyne-zig** | Zig engine: lexer, parser/AST, evaluator, IR/VM, `pyne-backend` HTTP/WS service (this repo) | [hoox.sh/pyne-zig/docs](https://hoox.sh/pyne-zig/docs) |

Satellites: [PyneTS](https://github.com/hoox-sh/pyne-ts), [pyne-worker](https://github.com/hoox-sh/pyne-worker), [pyne-agent-worker](https://github.com/hoox-sh/pyne-agent-worker), [pyne-lsp / pyne-vscode](https://github.com/hoox-sh/pyne), [axis-plugin-boilerplate](https://github.com/hoox-sh/axis-plugin-boilerplate).

---

## License

**SPDX:** `AGPL-3.0-or-later OR LicenseRef-Commercial` · Copyright (C) 2026 jango-blockchained · [LICENSE](./LICENSE) · [LICENSING.md](./LICENSING.md) · [NOTICE](./NOTICE).

Educational and research use. Trading involves substantial risk of loss. This is not financial advice.

_Pine Script™_                                                                                                                                                                                                                                                                                                                