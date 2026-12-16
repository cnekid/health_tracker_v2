#!/usr/bin/env bash
set -euo pipefail

MAC_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$MAC_DIR/.." && pwd)"
APP_NAME="HealthTracker_V2"
VERSION="2.0.0"
BUILD_DIR="$MAC_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
ZIP_PATH="$BUILD_DIR/$APP_NAME-v$VERSION-macOS.zip"
INSTALL_PATH="/Applications/$APP_NAME.app"
SDK_PATH="$(xcrun --show-sdk-path)"

SOURCES=(
  "$MAC_DIR/Sources/BleRadar.swift"
  "$MAC_DIR/Sources/LocalServer.swift"
  "$MAC_DIR/Sources/AppMain.swift"
)

FRAMEWORKS=(
  -framework AppKit
  -framework WebKit
  -framework CoreBluetooth
  -framework Network
)

rm -rf "$APP_BUNDLE" "$ZIP_PATH" "$BUILD_DIR/$APP_NAME-arm64" "$BUILD_DIR/$APP_NAME-x86_64"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

echo "[1/5] Compiling Universal Binary (arm64 + x86_64)..."
swiftc -swift-version 5 -O -target arm64-apple-macos13.0 -sdk "$SDK_PATH" "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "$BUILD_DIR/$APP_NAME-arm64"
swiftc -swift-version 5 -O -target x86_64-apple-macos13.0 -sdk "$SDK_PATH" "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "$BUILD_DIR/$APP_NAME-x86_64"
lipo -create "$BUILD_DIR/$APP_NAME-arm64" "$BUILD_DIR/$APP_NAME-x86_64" -output "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
rm -f "$BUILD_DIR/$APP_NAME-arm64" "$BUILD_DIR/$APP_NAME-x86_64"

echo "[2/5] Copying Resources (Info.plist, AppIcon, monitor.html, firebase_config.js)..."
cp "$MAC_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$MAC_DIR/Resources/monitor.html" "$APP_BUNDLE/Contents/Resources/monitor.html"
if [[ -f "$MAC_DIR/Resources/AppIcon.icns" ]]; then
  cp "$MAC_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
if [[ -f "$ROOT_DIR/firebase_config.js" ]]; then
  cp "$ROOT_DIR/firebase_config.js" "$APP_BUNDLE/Contents/Resources/firebase_config.js"
  echo "      -> Local firebase_config.js bundled (excluded from Git)."
else
  echo "      -> Note: firebase_config.js not found in $ROOT_DIR (can configure in app Settings)."
fi

echo "[3/5] Applying ad-hoc code signature..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "[4/5] Packaging release zip..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "[5/5] Installing to $INSTALL_PATH..."
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  pkill -x "$APP_NAME" || true
  sleep 0.3
fi
rm -rf "$INSTALL_PATH"
cp -R "$APP_BUNDLE" "$INSTALL_PATH"

echo "Done: $INSTALL_PATH"
echo "Release zip: $ZIP_PATH"
