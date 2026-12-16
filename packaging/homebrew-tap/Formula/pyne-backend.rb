# pyne-backend 0.2.0 — published 2026-12-16 from the v0.2.0 release
# (hashes from the release's SHA256SUMS). Bumping: see ../UPDATING.md.

class PyneBackend < Formula
  desc "pyne-backend — Zig HTTP/WS engine service for the PYNE Pine Script v6 toolchain"
  homepage "https://github.com/hoox-sh/pyne-zig"
  version "0.2.0"
  license "AGPL-3.0-or-later OR LicenseRef-Commercial"

  on_macos do
    on_arm do
      url "https://github.com/hoox-sh/pyne-zig/releases/download/v#{version}/pyne-backend-darwin-arm64.tar.gz"
      sha256 "af0c07338fc5a8e902b43fe755bc9e08f20a3297da6b5a86d87292da2877a0bf"
    end
    on_intel do
      url "https://github.com/hoox-sh/pyne-zig/releases/download/v#{version}/pyne-backend-darwin-x64.tar.gz"
      sha256 "403e24d85450be61b5dd26758e5ae146040927709f82ae8a3c9f7f16aa172cdc"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/hoox-sh/pyne-zig/releases/download/v#{version}/pyne-backend-linux-x64.tar.gz"
      sha256 "8c4a49a09fb10e8d7be52eb25f4784d1751dc43386964737a01553c071c132f7"
    end
    on_arm do
      url "https://github.com/hoox-sh/pyne-zig/releases/download/v#{version}/pyne-backend-linux-arm64.tar.gz"
      sha256 "4fd953323b29679a94b17b9b3fb4de9cab57056372dcf9e9f5454ac4bbcc5784"
    end
  end

  def install
    dir = Dir["pyne-backend-*/"].first || "."
    bin.install "#{dir}pyne-backend"
    pkgshare.install "#{dir}LICENSE", "#{dir}NOTICE", "#{dir}SOURCE.txt"
  end

  def caveats
    <<~EOS
      Binaries are not code-signed or notarized. macOS may block the first run:
      right-click the binary and choose Open, or clear the quarantine flag:
        xattr -d com.apple.quarantine "$(brew --prefix)/bin/pyne-backend"

      The server binds 127.0.0.1:8080 by default; configure with
      PYNE_BACKEND_ADDR and point API_KEY_STORE_SQLITE at a writable path.

      AGPL-3.0-or-later OR LicenseRef-Commercial. Corresponding source is the
      git tag this release was built from; LICENSE, NOTICE and SOURCE.txt ship
      in the archive (installed to #{pkgshare}).
    EOS
  end

  test do
    port = free_port
    pid = spawn("#{bin}/pyne-backend", "-e", { "PYNE_BACKEND_ADDR" => "127.0.0.1:#{port}" })
    sleep 1
    assert_match "healthy", shell_output("curl -fsS http://127.0.0.1:#{port}/health")
  ensure
    Process.kill("TERM", pid) if pid
  end
end
