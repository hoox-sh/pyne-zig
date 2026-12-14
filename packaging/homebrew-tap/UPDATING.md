# Updating the pyne-backend Homebrew formula

Done by a maintainer with write access to `hoox-sh/homebrew-tap` after every
`v*` release of `hoox-sh/pyne-zig`.

1. Download the release assets and `SHA256SUMS` for the new tag `vX.Y.Z`:
   ```bash
   gh release download vX.Y.Z --repo hoox-sh/pyne-zig --pattern 'SHA256SUMS' --pattern 'pyne-backend-*.tar.gz'
   ```
2. Edit `Formula/pyne-backend.rb`:
   - bump `version`,
   - replace the four `sha256` lines (darwin-arm64, darwin-x64, linux-x64,
     linux-arm64) with the values from `SHA256SUMS`.
3. Sanity checks (need Homebrew):
   ```bash
   brew audit --strict --new --online Formula/pyne-backend.rb   # in a tap checkout
   brew install --build-from-source ./pyne-backend.rb           # or copy into the tap first
   brew test pyne-backend                                       # starts the server and probes /health
   brew style ./pyne-backend.rb
   ```
4. Commit and push to `hoox-sh/homebrew-tap`:
   ```bash
   git clone https://github.com/hoox-sh/homebrew-tap.git
   cp Formula/pyne-backend.rb ../homebrew-tap/Formula/pyne-backend.rb
   cd ../homebrew-tap && git add -A && git commit -m "pyne-backend X.Y.Z" && git push
   ```

The sha256 values can also be read straight from the release page — GitHub
shows per-asset digests — but `SHA256SUMS` is authoritative.

If the tarball layout ever changes (top-level directory name), update the
`install` method's `Dir["pyne-backend-*/"]` glob — it assumes one top-level
`pyne-backend-<platform>/` directory per the release workflow.
