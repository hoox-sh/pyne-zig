# homebrew-tap — published as [hoox-sh/homebrew-tap](https://github.com/hoox-sh/homebrew-tap)

This tree is the source of record for the live tap repository
(`hoox-sh/homebrew-tap`, published 2026-12-16 on the owner's order). The
formula carries the real release hashes; changes go to both places in the
same change (see `../README.md` and `UPDATING.md`).

## Usage

```bash
brew tap hoox-sh/tap
brew install pyne-backend
```

`pyne-backend` ships as a prebuilt `zig build` binary from the matching
GitHub Release. Supported: macOS Apple Silicon, macOS Intel, Linux x86_64,
Linux arm64. Fully static musl variants exist as tarball assets for
container/minimal-host use, but Homebrew installs the glibc-linked builds.

## Provenance & license

- Binary builds are produced by `.github/workflows/release.yml` on the
  `v*` tag; every asset (tarballs, `.deb`, `.rpm`) is covered by a Sigstore
  build-provenance attestation
  (`gh attestation verify <file> --repo hoox-sh/pyne-zig`) and listed in the
  release's `SHA256SUMS`.
- macOS binaries are **not code-signed or notarized** (no paid Apple
  certificate yet). Expect a Gatekeeper prompt on first run.
- License: `AGPL-3.0-or-later OR LicenseRef-Commercial`. The tap formula
  installs `LICENSE`, `NOTICE` and `SOURCE.txt` (the AGPL §6
  corresponding-source pointer) into `pkgshare`.
