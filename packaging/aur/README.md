# Publishing the AUR package (draft — do not publish without the owner)

1. Create an AUR account for the maintainer and add your SSH key
   (`aurpkglogin` no longer exists — the AUR is Git-only).
2. Clone the package skeleton over SSH:
   ```bash
   git clone ssh://aur@aur.archlinux.org/pyne-backend-bin.git
   ```
3. Fill the real checksums from the release (`SHA256SUMS`) or run
   `updpkgsums`; bump `pkgver`/`pkgrel`.
4. Generate `.SRCINFO` before committing (the AUR web UI reads only the
   PKGBUILD; the RPC reads `.SRCINFO`):
   ```bash
   makepkg --printsrcinfo > .SRCINFO
   ```
5. Sanity checks:
   ```bash
   makepkg -si          # build + install locally (downloads the tarball)
   pyne-backend &       # /health on 127.0.0.1:8080
   ```
6. Commit and push: `git add -A && git commit -m "pyne-backend-bin X.Y.Z" && git push`.

The `-bin` suffix marks the prebuilt-binary package (AUR convention); a
`pyne-backend-git` source package would build from the repo with the Zig
toolchain — deferred until someone asks for it.
