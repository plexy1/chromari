#!/bin/bash
# Builds Chromari.app into ./build (release by default).
#   ./build.sh            release build
#   ./build.sh debug      debug build
#   ./build.sh install    release build, then copy to /Applications
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=release
INSTALL=0
for arg in "$@"; do
  case "$arg" in
    debug) CONFIG=debug ;;
    install) INSTALL=1 ;;
  esac
done

ARCH=$(uname -m)
echo "▸ Compiling ($CONFIG, $ARCH)…"
swift build -c "$CONFIG" --arch "$ARCH" 2>&1 | grep -v "^\[" || true
BIN="$(swift build -c "$CONFIG" --arch "$ARCH" --show-bin-path)/Chromari"
[ -x "$BIN" ] || { echo "Build failed"; exit 1; }

APP=build/Chromari.app
echo "▸ Assembling $APP…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Chromari"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/pages "$APP/Contents/Resources/pages"
cp Resources/ChromiumLICENSE.txt "$APP/Contents/Resources/"
cp Resources/ThirdPartyNotices.txt "$APP/Contents/Resources/"

if [ ! -f Resources/AppIcon.icns ] || [ tools/make_icon.swift -nt Resources/AppIcon.icns ]; then
  echo "▸ Rendering app icon…"
  TMP=$(mktemp -d)
  swiftc -O tools/make_icon.swift -o "$TMP/make_icon"
  "$TMP/make_icon" "$TMP/AppIcon.iconset"
  iconutil -c icns "$TMP/AppIcon.iconset" -o Resources/AppIcon.icns
  rm -rf "$TMP"
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "▸ Signing (ad-hoc)…"
codesign --force --deep --sign - --entitlements Resources/Chromari.entitlements "$APP" >/dev/null

if [ "$INSTALL" = 1 ]; then
  echo "▸ Installing to /Applications…"
  rm -rf /Applications/Chromari.app
  cp -R "$APP" /Applications/Chromari.app
  echo "✓ Installed /Applications/Chromari.app"
else
  echo "✓ Built $APP"
fi
