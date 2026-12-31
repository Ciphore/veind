#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BLOOD_BIN="${BLOOD_BIN:-blood}"
TARGET="${TARGET:-native}"
OUT_DIR="${OUT_DIR:-$ROOT/dist}"
USE_AWSLC="${USE_AWSLC:-0}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="$2"; shift 2 ;;
    --target=*) TARGET="${1#--target=}"; shift ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --awslc) USE_AWSLC=1; shift ;;
    *) TARGET="$1"; shift ;;
  esac
done

ENTRY="veind.main"
BIN_NAME="veind"
if [[ "$USE_AWSLC" == "1" ]]; then
  ENTRY="veind_awslc.main"
  BIN_NAME="veind-awslc"
fi

cd "$ROOT"
mkdir -p "$OUT_DIR"

echo "[1/3] Running host blood check & blood test..."
env -u BLOOD_CC -u BLOOD_MUSL_SYSROOT -u BLOOD_CPU "$BLOOD_BIN" check
env -u BLOOD_CC -u BLOOD_MUSL_SYSROOT -u BLOOD_CPU "$BLOOD_BIN" test

if [[ "$TARGET" == "native" ]]; then
  echo "[2/3] Building native release binary ($ENTRY, --opt 3 --lto full)..."
  "$BLOOD_BIN" build "$ENTRY" --release --opt 3 --lto full -o "$OUT_DIR/$BIN_NAME"
  strip "$OUT_DIR/$BIN_NAME" || true
  if [[ "$(uname -s)" == "Darwin" ]]; then
    codesign -s - -f "$OUT_DIR/$BIN_NAME"
  fi
  echo "[3/3] Built:"
  ls -lh "$OUT_DIR/$BIN_NAME"
  "$OUT_DIR/$BIN_NAME" version
else
  echo "[2/3] Cross-compiling $TARGET release binary ($ENTRY, --opt 3 --lto full)..."
  OUT_PATH="$OUT_DIR/${BIN_NAME}-${TARGET}"
  "$BLOOD_BIN" build "$ENTRY" --release --opt 3 --lto full --target "$TARGET" -o "$OUT_PATH"
  if command -v llvm-strip >/dev/null 2>&1; then
    llvm-strip "$OUT_PATH"
  elif command -v /opt/homebrew/opt/llvm/bin/llvm-strip >/dev/null 2>&1; then
    /opt/homebrew/opt/llvm/bin/llvm-strip "$OUT_PATH"
  fi
  echo "[3/3] Built:"
  ls -lh "$OUT_PATH"
  file "$OUT_PATH"
fi
