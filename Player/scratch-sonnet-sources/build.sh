#!/bin/bash
# Builds the scratch driver: Types.swift + my three files + driver main (no other stubs needed).
cd "$(dirname "$0")/.."
mkdir -p build/scratch-sonnet-sources
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -module-cache-path build/check-modules \
  -F ../vendor/Frameworks -framework Syphon -Xlinker -rpath -Xlinker "$PWD/../vendor/Frameworks" \
  Sources/Types.swift Sources/LiveSource.swift Sources/FileSource.swift Sources/StreamOut.swift scratch-sonnet-sources/main.swift \
  -o build/scratch-sonnet-sources/driver 2>&1 | grep -E "error|main.swift.*warning" ; echo "build exit: ${PIPESTATUS[0]}"
