#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

UPDATE_CASK=0
if [[ "${1:-}" == "--update-cask" ]]; then
  UPDATE_CASK=1
elif [[ -n "${1:-}" ]]; then
  echo "Usage: $0 [--update-cask]" >&2
  exit 2
fi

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

CASK_FILE="$ROOT_DIR/Casks/vetro.rb"
if [[ -f "$CASK_FILE" ]]; then
  ZIP_SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
  if [[ "$UPDATE_CASK" -eq 1 ]]; then
    echo "==> Updating $CASK_FILE for v$VERSION..."
    sed -i '' -E \
      -e "s/^([[:space:]]*version \").*(\")$/\\1${VERSION}\\2/" \
      -e "s/^([[:space:]]*sha256 \").*(\")$/\\1${ZIP_SHA}\\2/" \
      "$CASK_FILE"
    grep -E '^[[:space:]]*(version|sha256) ' "$CASK_FILE"
  else
    echo "==> Homebrew Cask values ($CASK_FILE):"
    echo "    version \"${VERSION}\""
    echo "    sha256 \"${ZIP_SHA}\""
    if ! grep -q "version \"${VERSION}\"" "$CASK_FILE" \
      || ! grep -q "sha256 \"${ZIP_SHA}\"" "$CASK_FILE"
    then
      echo "    (Run './scripts/release.sh --update-cask' to sync $CASK_FILE)"
    fi
  fi
fi
