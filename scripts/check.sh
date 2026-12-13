#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# Auto-select MacOSX26.5.sdk on CLT-only macOS 27.2 hosts where SwiftUIMacros
# is absent from CommandLineTools.
if [[ -z "${SDKROOT:-}" && ! -d "/Applications/Xcode.app" ]]; then
  CLT_SDK_26="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
  if [[ -d "$CLT_SDK_26" ]]; then
    export SDKROOT="$CLT_SDK_26"
  fi
fi

SWIFT_FLAGS=(-Xswiftc -warnings-as-errors)
if [[ -n "${SWIFT_EXTRA_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  SWIFT_FLAGS+=(${SWIFT_EXTRA_FLAGS})
fi

TEST_PLUGIN_FLAGS=()
CLT_TESTING_PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ -d "$CLT_TESTING_PLUGINS" ]]; then
  TEST_PLUGIN_FLAGS=(-Xswiftc -plugin-path -Xswiftc "$CLT_TESTING_PLUGINS")
fi

echo "==> Linting Swift code (Google Swift Style, 80-char, strict)..."
swift format lint --strict --recursive Sources Tests Package.swift

echo "==> Building Vetro..."
swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}

echo "==> Running unit tests..."
swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
  ${TEST_PLUGIN_FLAGS[@]+"${TEST_PLUGIN_FLAGS[@]}"}

echo "==> All checks passed."
