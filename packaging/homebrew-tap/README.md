# homebrew-tap (DRAFT — not created or published)

Draft layout for the planned `hoox-sh/homebrew-tap` Homebrew tap. **This
directory is a draft: the tap repository does not exist yet, and nothing
here has been pushed anywhere.** A human with owner rights must create the
repository and push it (see `../README.md` in the parent `packaging/` tree).

## Planned usage (after publication)

```bash
brew tap hoox-sh/tap
brew trust hoox-sh/tap        # Homebrew 4.x tap-trust, first time only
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
