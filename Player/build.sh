#!/bin/bash
# Build Player/build/PS5Player.app (optimized, Syphon embedded, ad-hoc signed). Run from anywhere.
set -euo pipefail
cd "$(dirname "$0")"
APP=build/PS5Player.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources" build/modules
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -parse-as-library -D PLAYER_INTEGRATED \
  -module-cache-path build/modules \
  -F ../vendor/Frameworks -framework Syphon \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist \
  Sources/*.swift -o "$APP/Contents/MacOS/PS5Player"
cp Info.plist "$APP/Contents/Info.plist"
ditto ../vendor/Frameworks/Syphon.framework "$APP/Contents/Frameworks/Syphon.framework"
cp ../vendor/Syphon-Framework/License.txt "$APP/Contents/Resources/Syphon-License.txt"
# Stable identity when available so macOS keeps Camera/Microphone permission across rebuilds; ad-hoc otherwise.
ID=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')
codesign --force --deep -s "${ID:--}" "$APP"
codesign --verify --deep --strict "$APP"
echo "built $APP"
