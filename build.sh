#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUTPUT_DIR="$ROOT_DIR/build"
OUTPUT_BIN="$OUTPUT_DIR/MacDisplayAgent"

source "$ROOT_DIR/lib/common.sh"
BUILD_SDK="$(select_build_sdk)" || { echo "No linkable macOS SDK found" >&2; exit 1; }
export SDKROOT="$BUILD_SDK"

mkdir -p "$OUTPUT_DIR"

clang \
  -fobjc-arc \
  -fblocks \
  -framework Foundation \
  -framework AppKit \
  -framework CoreGraphics \
  -isysroot "$BUILD_SDK" \
  "$ROOT_DIR/src/main.m" \
  -o "$OUTPUT_BIN"

bash "$ROOT_DIR/build-ui.sh" >/dev/null

echo "$OUTPUT_BIN"
