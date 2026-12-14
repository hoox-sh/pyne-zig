# scoop-bucket (DRAFT — not created or published)

Draft layout for the planned `hoox-sh/scoop-bucket` Scoop bucket. **This
directory is a draft: the bucket repository does not exist yet, and nothing
here has been pushed anywhere.** A human with owner rights must create the
repository and push it (see `../README.md` in the parent `packaging/` tree).

## Planned usage (after publication)

```powershell
scoop bucket add hoox-sh https://github.com/hoox-sh/scoop-bucket
scoop install pyne-backend
```

`pyne-backend` ships the prebuilt `windows-x64` zip from the matching GitHub
Release; the manifest's `autoupdate` block reads new hashes from the
release's `SHA256SUMS`.
