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

CONFIG="release"
if [[ "${1:-}" == "--debug" ]]; then
  CONFIG="debug"
elif [[ "${1:-}" == "--release" || -z "${1:-}" ]]; then
  CONFIG="release"
else
  echo "Usage: $0 [--debug|--release]" >&2
  exit 2
fi

APP_NAME="Vetro"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CLI_DEST="$BUILD_DIR/vetro"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
BUNDLED_CLI="$HELPERS_DIR/vetro"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
ENTITLEMENTS="$ROOT_DIR/Vetro.entitlements"

VERSION="$(sed -n 's/.*public static let current = "\([^"]*\)".*/\1/p' "$ROOT_DIR/Sources/VetroCore/Models.swift")"
if [[ -z "$VERSION" ]]; then
  echo "Error: could not read VetroVersion.current from Models.swift" >&2
  exit 1
fi
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  BUILD_NUMBER="1"
fi

SWIFT_BUILD_FLAGS=(-c "$CONFIG" -Xswiftc -warnings-as-errors)
if [[ -n "${SWIFT_EXTRA_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  SWIFT_BUILD_FLAGS+=(${SWIFT_EXTRA_FLAGS})
fi

echo "==> Building VetroApp and vetro CLI ($CONFIG)..."
swift build "${SWIFT_BUILD_FLAGS[@]}" --product VetroApp
swift build "${SWIFT_BUILD_FLAGS[@]}" --product vetro

BIN_DIR="$(swift build "${SWIFT_BUILD_FLAGS[@]}" --show-bin-path)"
APP_BIN="$BIN_DIR/VetroApp"
CLI_BIN="$BIN_DIR/vetro"

if [[ ! -x "$APP_BIN" ]]; then
  echo "Error: expected app binary not found at $APP_BIN" >&2
  exit 1
fi
if [[ ! -x "$CLI_BIN" ]]; then
  echo "Error: expected CLI binary not found at $CLI_BIN" >&2
  exit 1
fi

echo "==> Assembling $APP_BUNDLE (v$VERSION)..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$HELPERS_DIR" "$RESOURCES_DIR"
cp "$APP_BIN" "$MACOS_DIR/$APP_NAME"
chmod 755 "$MACOS_DIR/$APP_NAME"
cp "$CLI_BIN" "$BUNDLED_CLI"
chmod 755 "$BUNDLED_CLI"
if [[ "$MACOS_DIR/$APP_NAME" -ef "$BUNDLED_CLI" ]]; then
  echo "Error: GUI app binary and bundled CLI resolved to the same inode" >&2
  exit 1
fi

ICON_SOURCE="$ROOT_DIR/Resources/AppIcon.png"
if [[ -f "$ICON_SOURCE" ]]; then
  echo "==> Generating AppIcon.icns from $ICON_SOURCE..."
  ICON_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vetro-iconset.XXXXXX")"
  trap 'rm -rf "$ICON_WORK_DIR"' EXIT
  ICONSET_DIR="$ICON_WORK_DIR/AppIcon.iconset"
  mkdir -p "$ICONSET_DIR"

  for spec in \
    "16:icon_16x16.png" \
    "32:icon_16x16@2x.png" \
    "32:icon_32x32.png" \
    "64:icon_32x32@2x.png" \
    "128:icon_128x128.png" \
    "256:icon_128x128@2x.png" \
    "256:icon_256x256.png" \
    "512:icon_256x256@2x.png" \
    "512:icon_512x512.png" \
    "1024:icon_512x512@2x.png"
  do
    size="${spec%%:*}"
    name="${spec#*:}"
    sips -z "$size" "$size" "$ICON_SOURCE" \
      --out "$ICONSET_DIR/$name" >/dev/null
  done

  iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
  rm -rf "$ICON_WORK_DIR"
  trap - EXIT
fi

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Vetro</string>
  <key>CFBundleExecutable</key>
  <string>Vetro</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.ziggy42.vetro</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Vetro</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key>
  <string>26.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 Andrea Pivetta. Apache License 2.0.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Vetro requests microphone access only for virtual machines where you explicitly enable microphone input.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

echo "==> Copying sibling CLI to $CLI_DEST..."
cp "$CLI_BIN" "$CLI_DEST"
chmod 755 "$CLI_DEST"

echo "==> Ad-hoc signing bundled CLI, Vetro.app, and sibling CLI with $ENTITLEMENTS..."
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$BUNDLED_CLI"
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP_BUNDLE"
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$CLI_DEST"

echo "==> Verifying signatures and entitlements..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
codesign --verify --verbose=2 "$BUNDLED_CLI"
codesign --verify --verbose=2 "$CLI_DEST"
codesign -d --entitlements :- "$APP_BUNDLE" 2>/dev/null || true
codesign -d --entitlements :- "$BUNDLED_CLI" 2>/dev/null || true
codesign -d --entitlements :- "$CLI_DEST" 2>/dev/null || true

echo "==> Ready:"
echo "    App:         $APP_BUNDLE"
echo "    Bundled CLI: $BUNDLED_CLI"
echo "    CLI:         $CLI_DEST"
