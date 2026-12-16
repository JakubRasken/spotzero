#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="SpotMenuLite"
BUILD_APP="$DIR/build/$APP_NAME.app"
INSTALL_APP="/Applications/$APP_NAME.app"

rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

echo "Compiling $APP_NAME (arm64, -O)..."
swiftc -O \
  -framework AppKit \
  -framework Foundation \
  -framework ServiceManagement \
  "$DIR/main.swift" \
  "$DIR/PlaylistStore.swift" \
  -o "$BUILD_APP/Contents/MacOS/$APP_NAME"

cp "$DIR/Info.plist" "$BUILD_APP/Contents/Info.plist"

echo "Signing ad-hoc..."
codesign --force --deep --sign - "$BUILD_APP"

echo "Installing to $INSTALL_APP..."
rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"
echo "Done: $INSTALL_APP"
