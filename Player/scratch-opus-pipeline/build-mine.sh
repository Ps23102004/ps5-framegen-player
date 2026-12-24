#!/bin/bash
# Private build of the full app from a snapshot of Sources/ into scratch-opus-pipeline/ (does not touch build/).
set -euo pipefail
cd "$(dirname "$0")/.."
S=scratch-opus-pipeline; APP=$S/PS5Player.app
rm -rf "$APP" $S/src; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" $S/src $S/modules
cp Sources/*.swift $S/src/; if [ -n "${STUB_LIVE:-}" ]; then cp stubs/LiveSource.swift $S/src/; fi
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -parse-as-library -D PLAYER_INTEGRATED \
  -module-cache-path $S/modules -F ../vendor/Frameworks -framework Syphon \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist \
  $S/src/*.swift -o "$APP/Contents/MacOS/PS5Player"
cp Info.plist "$APP/Contents/Info.plist"
ditto ../vendor/Frameworks/Syphon.framework "$APP/Contents/Frameworks/Syphon.framework"
codesign --force --deep -s - "$APP" >/dev/null 2>&1
echo "built $APP"
