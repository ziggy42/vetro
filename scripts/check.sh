#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck source=scripts/swift-env.sh
source "$ROOT_DIR/scripts/swift-env.sh"

SWIFT_FLAGS=(-Xswiftc -warnings-as-errors)
if [[ -n "${SWIFT_EXTRA_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  SWIFT_FLAGS+=(${SWIFT_EXTRA_FLAGS})
fi

echo "==> Linting Swift code (Google Swift Style, 80-char, strict)..."
swift format lint --strict --recursive Sources Tests Package.swift

echo "==> Building Vetro..."
swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}

echo "==> Running unit tests..."
swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
  ${VETRO_TEST_PLUGIN_FLAGS[@]+"${VETRO_TEST_PLUGIN_FLAGS[@]}"}

echo "==> All checks passed."
