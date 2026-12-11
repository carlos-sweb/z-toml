#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles libztoml.a (z-run Plugin C-ABI v1) locally for all 7 supported
# Zig 0.17 targets. Nothing is compiled on GitHub Actions.
#
# Usage:
#   cd ~/z-yaml && bash scripts/build-release.sh

VERSION="$(grep '\.version' build.zig.zon | sed -E 's/.*"([^"]+)".*/\1/')"
TAG="v${VERSION}"
DIST_DIR="dist/${TAG}"

TARGETS=(
  "x86_64-linux-musl"
  "aarch64-linux-musl"
  "riscv64-linux-musl"
  "aarch64-macos"
  "x86_64-macos"
  "x86_64-freebsd"
  "aarch64-freebsd"
)

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

echo "=== Building libztoml ${TAG} locally (${#TARGETS[@]} targets, ReleaseFast) ==="

BUILT=()
FAILED=()

for target in "${TARGETS[@]}"; do
  echo "--> [${target}] Building libztoml.a..."
  PREFIX="${DIST_DIR}/stage-${target}"
  if zig build lib \
      -Dlinkage=static \
      -Dtarget="${target}" \
      -Doptimize=ReleaseFast \
      --prefix "${PREFIX}"; then
    ARCHIVE="${DIST_DIR}/libztoml-${target}.tar.gz"
    tar -czf "${ARCHIVE}" -C "${PREFIX}" lib/libztoml.a
    SIZE="$(du -h "${ARCHIVE}" | awk '{print $1}')"
    echo "    OK: ${ARCHIVE} (${SIZE})"
    BUILT+=("${target}")
  else
    echo "    FAIL: ${target}"
    FAILED+=("${target}")
  fi
  rm -rf "${PREFIX}"
done

echo ""
echo "=== Generating SHA256SUMS.txt ==="
(
  cd "$DIST_DIR"
  sha256sum libztoml-*.tar.gz > SHA256SUMS.txt
)
cat "${DIST_DIR}/SHA256SUMS.txt"

echo ""
echo "Built (${#BUILT[@]}): ${BUILT[*]}"
if [ "${#FAILED[@]}" -gt 0 ]; then
  echo "Failed (${#FAILED[@]}): ${FAILED[*]}"
fi
