#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/LensVault.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"

EXTRA_FLAGS=()
if [[ -n "${SWIFT_BUILD_FLAGS:-}" ]]; then
    # shellcheck disable=SC2206
    EXTRA_FLAGS=($SWIFT_BUILD_FLAGS)
fi

echo "==> Building LensVault (release)..."
cd "$ROOT_DIR"
swift build -c release ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"}

BIN_DIR="$(swift build -c release ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} --show-bin-path)"

echo "==> Packaging LensVault.app..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR"

cp "$BIN_DIR/LensVaultApp" "$MACOS_DIR/LensVaultApp"
cp "$BIN_DIR/LensVaultMCP" "$MACOS_DIR/LensVaultMCP"

cat > "$CONTENTS_DIR/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>LensVaultApp</string>
    <key>CFBundleIdentifier</key>
    <string>io.lensvault.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LensVault</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSPhotoLibraryUsageDescription</key>
    <string>LensVault reads your Apple Photos library in place for local search without copying or modifying original files.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>LensVault transcribes your local video audio tracks on-device so you can search spoken words privately.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Ad-hoc codesigning LensVault.app..."
codesign --force --deep --sign - "$APP_DIR"

echo "==> Done: $APP_DIR"
