# pyne-backend container image — musl-static Zig binary in a scratch image.
#
# Build stage: downloads the pinned Zig toolchain (checksum-verified from
# ziglang.org) and cross-compiles pyne-backend for the build platform's
# musl target, producing a fully static binary (no libc, no shell, no
# package manager in the final image).
#
# The engine itself stays libc-free; only pyne-backend links libc, and the
# musl target links it statically. See distribution-plan.md for the channel
# matrix and docs/port/BACKEND-PLAN.md for the server contract.
#
# Local build + smoke (single arch):
#   docker build -t pyne-backend .
#   docker run --rm -p 18099:8080 pyne-backend &
#   curl -fsS http://127.0.0.1:18099/health
#
# OCI labels follow the pyne-ts image conventions; the AGPL source offer is
# the git ref baked in by the workflow (--build-arg VCS_REF / VERSION).

# syntax=docker/dockerfile:1

ARG ZIG_VERSION=0.17.1
ARG ZIG_X86_64_SHA=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ARG ZIG_AARCH64_SHA=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795

FROM debian:bookworm-slim AS build

ARG ZIG_VERSION
ARG ZIG_X86_64_SHA
ARG ZIG_AARCH64_SHA
ARG TARGETARCH
ARG TARGETPLATFORM

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*

# Pinned toolchain, verified against the published ziglang.org checksum.
RUN set -eu; \
    case "${TARGETARCH}" in \
      amd64)   zig_arch=x86_64;   zig_sha="${ZIG_X86_64_SHA}" ;; \
      arm64)   zig_arch=aarch64;  zig_sha="${ZIG_AARCH64_SHA}" ;; \
      *) echo "unsupported TARGETARCH ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/zig.tar.xz "https://ziglang.org/download/${ZIG_VERSION}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz"; \
    echo "${zig_sha}  /tmp/zig.tar.xz" | sha256sum --check -; \
    mkdir -p /opt/zig /tmp/zig-cache; \
    tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1

COPY build.zig build.zig.zon /src/
COPY src/ /src/src/
COPY backend/ /src/backend/
COPY bench/ /src/bench/
COPY tests/ /src/tests/
COPY LICENSE NOTICE /src/

WORKDIR /src
RUN set -eu; \
    case "${TARGETARCH}" in \
      amd64)  zig_target=x86_64-linux-musl ;; \
      arm64)  zig_target=aarch64-linux-musl ;; \
    esac; \
    ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache /opt/zig/zig build backend \
      -Dtarget="${zig_target}" -Doptimize=ReleaseSafe \
    && mkdir -p /out/data /out/doc \
    && install -m 0755 zig-out/bin/pyne-backend /out/pyne-backend \
    && cp LICENSE NOTICE /out/doc/ \
    && printf '%s\n' \
      "pyne-backend — AGPL-3.0-or-later OR LicenseRef-Commercial" \
      "" \
      "This image contains the pyne-backend server, built statically against" \
      "musl libc from the source at the git ref recorded in the OCI labels" \
      "(org.opencontainers.image.revision / .source)." \
      "" \
      "License: AGPL-3.0-or-later — see /usr/share/doc/pyne-backend/LICENSE." \
      "Notices: see /usr/share/doc/pyne-backend/NOTICE." \
      > /out/doc/SOURCE.txt \
    && chown -R 65532:65532 /out/data

FROM scratch

ARG VERSION=dev
ARG VCS_REF=unknown

COPY --from=build /out/pyne-backend /pyne-backend
COPY --from=build --chown=65532:65532 /out/data /data
COPY --from=build --chown=65532:65532 /out/doc/ /usr/share/doc/pyne-backend/

LABEL org.opencontainers.image.title="pyne-backend" \
      org.opencontainers.image.description="Zig HTTP/WS engine service for the PYNE Pine Script v6 toolchain" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.licenses="AGPL-3.0-or-later OR LicenseRef-Commercial" \
      org.opencontainers.image.source="https://github.com/hoox-sh/pyne-zig" \
      org.opencontainers.image.revision="${VCS_REF}"

ENV PYNE_BACKEND_ADDR=0.0.0.0:8080 \
    API_KEY_STORE_SQLITE=/data/api_keys.db

EXPOSE 8080
VOLUME ["/data"]

# Non-root; the /data volume is pre-owned by this uid.
USER 65532:65532

ENTRYPOINT ["/pyne-backend"]
