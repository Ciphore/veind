#!/bin/sh
set -eu

# veind installer — downloads a prebuilt static release binary, verifies SHA-256,
# and installs it into /usr/local/bin (or ~/.local/bin if non-root).
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/Ciphore/veind/main/scripts/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/Ciphore/veind/main/scripts/install.sh | VEIND_TLS=awslc sh
#   VEIND_VERSION=v0.2.0 VEIND_INSTALL_DIR=$HOME/bin sh install.sh

REPO="${VEIND_REPO:-Ciphore/veind}"
VERSION="${VEIND_VERSION:-latest}"
TLS_BACKEND="${VEIND_TLS:-pure}"

OS="$(uname -s)"
ARCH="$(uname -m)"

case "${TLS_BACKEND}" in
  pure|blood|"")
    BIN_PREFIX="veind"
    LINUX_LIBC="musl"
    ;;
  awslc|aws-lc)
    BIN_PREFIX="veind-awslc"
    LINUX_LIBC="gnu"
    ;;
  *)
    echo "veind install: unknown VEIND_TLS='${TLS_BACKEND}' (use 'pure' or 'awslc')" >&2
    exit 1
    ;;
esac

case "${OS}" in
  Linux)
    case "${ARCH}" in
      x86_64|amd64)   TARGET="x86_64-unknown-linux-${LINUX_LIBC}" ;;
      aarch64|arm64)  TARGET="aarch64-unknown-linux-${LINUX_LIBC}" ;;
      *) echo "veind install: unsupported Linux architecture: ${ARCH}" >&2; exit 1 ;;
    esac
    ;;
  Darwin)
    case "${ARCH}" in
      arm64|aarch64)  TARGET="aarch64-apple-darwin" ;;
      *) echo "veind install: unsupported macOS architecture: ${ARCH} (build from source with ./scripts/build-release.sh)" >&2; exit 1 ;;
    esac
    ;;
  *)
    echo "veind install: unsupported OS: ${OS}" >&2
    exit 1
    ;;
esac

if [ "${VERSION}" = "latest" ]; then
  BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
  BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

ARCHIVE="${BIN_PREFIX}-${TARGET}.tar.gz"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT INT TERM

echo "Downloading ${ARCHIVE} (${VERSION})..."
curl -fsSL "${BASE_URL}/${ARCHIVE}" -o "${TMP_DIR}/${ARCHIVE}"
curl -fsSL "${BASE_URL}/SHA256SUMS.txt" -o "${TMP_DIR}/SHA256SUMS.txt"

EXPECTED="$(awk -v f="${ARCHIVE}" '$2 == f || $2 == ("*" f) { print $1; exit }' "${TMP_DIR}/SHA256SUMS.txt")"
if [ -z "${EXPECTED}" ]; then
  echo "veind install: checksum entry for ${ARCHIVE} not found in SHA256SUMS.txt" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "${TMP_DIR}/${ARCHIVE}" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  ACTUAL="$(shasum -a 256 "${TMP_DIR}/${ARCHIVE}" | awk '{print $1}')"
else
  echo "veind install: need sha256sum or shasum to verify download" >&2
  exit 1
fi

if [ "${ACTUAL}" != "${EXPECTED}" ]; then
  echo "veind install: SHA-256 mismatch!" >&2
  echo "  expected: ${EXPECTED}" >&2
  echo "  actual:   ${ACTUAL}" >&2
  exit 1
fi
echo "SHA-256 verified: ${ACTUAL}"

tar -xzf "${TMP_DIR}/${ARCHIVE}" -C "${TMP_DIR}"

if [ -n "${VEIND_INSTALL_DIR:-}" ]; then
  INSTALL_DIR="${VEIND_INSTALL_DIR}"
elif [ -w "/usr/local/bin" ]; then
  INSTALL_DIR="/usr/local/bin"
else
  INSTALL_DIR="${HOME}/.local/bin"
fi

mkdir -p "${INSTALL_DIR}"
install -m 0755 "${TMP_DIR}/${BIN_PREFIX}" "${INSTALL_DIR}/veind"

echo "Installed to ${INSTALL_DIR}/veind"
"${INSTALL_DIR}/veind" version
case ":${PATH}:" in
  *":${INSTALL_DIR}:"*) ;;
  *) echo "Note: add ${INSTALL_DIR} to your PATH to run \`veind\` directly." ;;
esac
