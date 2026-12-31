# syntax=docker/dockerfile:1
#
# Builds a minimal static `veind` image (~2 MiB total on FROM scratch).
#
# Pull the official multi-arch image:
#   docker pull ghcr.io/ciphore/veind:latest
#
# Build using a prebuilt static binary:
#   ./scripts/build-release.sh --target aarch64-unknown-linux-musl
#   docker build --target prebuilt --build-arg BINARY=dist/veind-aarch64-unknown-linux-musl -t veind:latest .
#
# Build from source inside Docker:
#   docker build --target from-source -t veind:latest .

FROM alpine:3.21 AS certs
RUN apk add --no-cache ca-certificates

FROM alpine:3.21 AS musl-sysroot
RUN apk add --no-cache musl-dev libunwind-static compiler-rt

FROM debian:bookworm-slim AS source-builder
ARG TARGETARCH
ARG BLOOD_VERSION=0.0.28
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl clang lld llvm \
    && rm -rf /var/lib/apt/lists/*
RUN case "${TARGETARCH}" in \
      amd64) BLOOD_ARCH="x86_64"; MUSL_TARGET="x86_64-unknown-linux-musl" ;; \
      arm64) BLOOD_ARCH="arm64";  MUSL_TARGET="aarch64-unknown-linux-musl" ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && mkdir -p /opt/blood \
    && curl -fsSL "https://github.com/anomalyco/blood/releases/download/v${BLOOD_VERSION}/blood-${BLOOD_VERSION}-linux-${BLOOD_ARCH}.tar.gz" \
       | tar -xz -C /opt/blood \
    && printf '#!/bin/sh\nexec clang -fuse-ld=lld "$@"\n' > /usr/local/bin/musl-clang \
    && chmod +x /usr/local/bin/musl-clang \
    && echo "${MUSL_TARGET}" > /tmp/musl-target
COPY --from=musl-sysroot /usr /opt/musl-sysroot/usr
ENV PATH="/opt/blood:${PATH}"
ENV BLOOD_CC="/usr/local/bin/musl-clang"
ENV BLOOD_MUSL_SYSROOT="/opt/musl-sysroot"
WORKDIR /src
COPY workspace.blood package.blood package.lock ./
COPY src ./src
COPY cmd ./cmd
RUN blood build veind.main --release --opt 3 --lto full --target "$(cat /tmp/musl-target)" -o /out/veind \
    && llvm-strip /out/veind

FROM scratch AS from-source
COPY --from=certs /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=source-builder /out/veind /veind
USER 65532:65532
ENTRYPOINT ["/veind"]
CMD ["run"]

FROM scratch AS multiarch
ARG TARGETOS
ARG TARGETARCH
COPY --from=certs /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY dist/${TARGETOS}/${TARGETARCH}/veind /veind
USER 65532:65532
ENTRYPOINT ["/veind"]
CMD ["run"]

FROM scratch AS prebuilt
ARG BINARY=dist/veind-aarch64-unknown-linux-musl
COPY --from=certs /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY ${BINARY} /veind
USER 65532:65532
ENTRYPOINT ["/veind"]
CMD ["run"]
