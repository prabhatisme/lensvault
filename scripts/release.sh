#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-v0.2.0}"
ARCH="$(uname -m)"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_PATH="$DIST_DIR/LensVault.app"
STAGE_DIR="$DIST_DIR/dmg-stage"
ZIP_NAME="LensVault-${VERSION}-macOS-${ARCH}.zip"
DMG_NAME="LensVault-${VERSION}-macOS-${ARCH}.dmg"

echo "==> Packaging LensVault ${VERSION} (${ARCH})..."
"$ROOT_DIR/scripts/build.sh"

# Update CFBundleShortVersionString in Info.plist to match tag (strip leading 'v').
CLEAN_VERSION="${VERSION#v}"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${CLEAN_VERSION}" "$APP_PATH/Contents/Info.plist"
codesign --force --deep --sign - "$APP_PATH"

echo "==> Creating ${ZIP_NAME}..."
rm -f "$DIST_DIR/$ZIP_NAME"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$DIST_DIR/$ZIP_NAME"

ARTIFACTS=("$ZIP_NAME")

echo "==> Creating ${DMG_NAME}..."
rm -rf "$STAGE_DIR" "$DIST_DIR/$DMG_NAME"
mkdir -p "$STAGE_DIR"
cp -R "$APP_PATH" "$STAGE_DIR/LensVault.app"
ln -s /Applications "$STAGE_DIR/Applications"
if hdiutil create \
    -volname "LensVault ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DIST_DIR/$DMG_NAME"; then
    ARTIFACTS=("$DMG_NAME" "$ZIP_NAME")
else
    echo "Warning: hdiutil unavailable in this environment; continuing with ${ZIP_NAME}." >&2
fi
rm -rf "$STAGE_DIR"

echo "==> Generating SHA256SUMS.txt..."
(
    cd "$DIST_DIR"
    shasum -a 256 "${ARTIFACTS[@]}" > SHA256SUMS.txt
)

echo "==> Release artifacts ready:"
for f in "${ARTIFACTS[@]}"; do
    echo "    $DIST_DIR/$f"
done
echo "    $DIST_DIR/SHA256SUMS.txt"
