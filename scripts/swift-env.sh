# Shared Swift SDK and TestingMacros plugin detection for Vetro build scripts.
# Source this file from scripts/check.sh, scripts/bundle.sh, or Makefile.

if [[ -z "${SDKROOT:-}" && ! -d "/Applications/Xcode.app" ]]; then
  CLT_SDKS_DIR="/Library/Developer/CommandLineTools/SDKs"
  if [[ -d "$CLT_SDKS_DIR/MacOSX26.sdk" ]]; then
    export SDKROOT="$CLT_SDKS_DIR/MacOSX26.sdk"
  else
    latest_sdk=""
    for candidate in "$CLT_SDKS_DIR"/MacOSX2[6-9]*.sdk; do
      if [[ -d "$candidate" ]]; then
        latest_sdk="$candidate"
      fi
    done
    if [[ -n "$latest_sdk" ]]; then
      export SDKROOT="$latest_sdk"
    fi
  fi
fi

VETRO_TEST_PLUGIN_FLAGS=()
CLT_TESTING_PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ ! -d "/Applications/Xcode.app" && -d "$CLT_TESTING_PLUGINS" ]]; then
  VETRO_TEST_PLUGIN_FLAGS=(-Xswiftc -plugin-path -Xswiftc "$CLT_TESTING_PLUGINS")
fi
