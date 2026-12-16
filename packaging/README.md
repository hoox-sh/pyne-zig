# Packaging (nfpm wired; tap + bucket published; AUR pending upload)

`nfpm.yaml` is wired into `.github/workflows/release.yml` and builds the
`.deb`/`.rpm` release assets from the same staged layout as the tarballs.
The Homebrew tap and Scoop bucket were published 2026-12-16 (owner order)
with the real `v0.2.0` hashes; the AUR `PKGBUILD` is finalized with real
hashes and waits on an owner AUR account + SSH key for the actual upload.

| Path            | What                                                             | Status                              |
| --------------- | ---------------------------------------------------------------- | ----------------------------------- |
| `nfpm.yaml`     | nfpm config (deb/rpm) used by `release.yml`                      | wired, tag-gated                    |
| `homebrew-tap/` | Homebrew tap layout: `Formula/pyne-backend.rb`, README, UPDATING | **published** — [hoox-sh/homebrew-tap](https://github.com/hoox-sh/homebrew-tap) |
| `scoop-bucket/` | Scoop bucket layout: `bucket/pyne-backend.json`, README         | **published** — [hoox-sh/scoop-bucket](https://github.com/hoox-sh/scoop-bucket) |
| `aur/`          | AUR `pyne-backend-bin`: `PKGBUILD`, maintainer notes              | hashes filled; AUR upload pending owner account |

## Remaining owner actions

1. **AUR upload**: owner AUR account + SSH key; publish per
   `aur/README.md` (the `PKGBUILD` already carries the v0.2.0 checksums).
2. **Code signing / notarization**: paid Apple Developer and Windows
   certificates — deliberately deferred (see `distribution-plan.md`).

## Update procedure after each release

- **Homebrew**: per `homebrew-tap/UPDATING.md` — bump `version`, replace
  the four sha256 lines from the release's `SHA256SUMS`, push to
  `hoox-sh/homebrew-tap`.
- **Scoop**: bump `version` + `url` in `bucket/pyne-backend.json`, set
  `hash` from `SHA256SUMS`, push to `hoox-sh/scoop-bucket` (the manifest's
  `autoupdate` covers scoop users on later releases).
- **AUR**: bump `pkgver`/`pkgrel`, refresh both sha256 sums, regenerate
  `.SRCINFO`, push to `aur.archlinux.org/pyne-backend-bin.git`.

## apt repository — recommendation

**Skip hosting an apt repository; ship the `.deb` as a release asset (done
via nfpm) and point users at `dpkg -i`.** Hosting (e.g. GitHub Pages +
reprepro) means: a signing keypair to generate, store, rotate and protect;
repository metadata to regenerate and re-sign on every release; a second
publish credential in CI; and an always-on Pages site that can silently go
stale. It also does nothing for non-Debian users (Fedora needs the rpm path,
others want the tarball or the container image). The deb-as-release-asset
covers the actual ask (`dpkg -i pyne-backend_<v>_amd64.deb`) with zero new
infrastructure, and the `SHA256SUMS` + provenance attestation cover
integrity. Revisit only if users ask for `apt install pyne-backend`
specifically — at that point reprepro-on-Pages is the cheapest option and
this paragraph is the starting point. (Same call as pyne-ts, 2026-11-30.)
