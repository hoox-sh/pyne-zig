# scoop-bucket — published as [hoox-sh/scoop-bucket](https://github.com/hoox-sh/scoop-bucket)

This tree is the source of record for the live bucket repository
(`hoox-sh/scoop-bucket`, published 2026-12-16 on the owner's order). The
manifest carries the real release hash; changes go to both places in the
same change (see `../README.md`).

## Usage

```powershell
scoop bucket add hoox-sh https://github.com/hoox-sh/scoop-bucket
scoop install pyne-backend
```

`pyne-backend` ships the prebuilt `windows-x64` zip from the matching GitHub
Release; the manifest's `autoupdate` block reads new hashes from the
release's `SHA256SUMS`.
