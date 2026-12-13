#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="$(sed -n 's/.*public static let current = "\([^"]*\)".*/\1/p' "$ROOT_DIR/Sources/VetroCore/Models.swift")"
if [[ -z "$VERSION" ]]; then
  echo "Error: could not read VetroVersion.current from Models.swift" >&2
  exit 1
fi

echo "==> Running full checks before packaging v$VERSION..."
./scripts/check.sh

echo "==> Building release bundle for v$VERSION..."
./scripts/bundle.sh --release

RELEASE_DIR="$ROOT_DIR/build/release"
APP_BUNDLE="$ROOT_DIR/build/Vetro.app"
DMG_NAME="Vetro-${VERSION}-arm64.dmg"
ZIP_NAME="Vetro-${VERSION}-arm64.zip"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"

rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/vetro-release.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

echo "==> Staging $DMG_NAME..."
ditto "$APP_BUNDLE" "$STAGE/Vetro.app"
ln -s /Applications "$STAGE/Applications"

hdiutil create \
  -volname "Vetro ${VERSION}" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

echo "==> Creating $ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Generating SHA256SUMS.txt..."
(
  cd "$RELEASE_DIR"
  shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
)

echo "==> Release artifacts ready in $RELEASE_DIR:"
ls -lh "$RELEASE_DIR"
cat "$RELEASE_DIR/SHA256SUMS.txt"
