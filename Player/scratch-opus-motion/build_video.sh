#!/bin/bash
# like build.sh but with the real Video.swift instead of its stub
set -euo pipefail
cd "$(dirname "$0")/.."
others=(); for s in stubs/*.swift; do b=$(basename "$s"); [ "$b" = Main.swift ] || [ "$b" = Motion.swift ] || [ "$b" = Video.swift ] || others+=("$s"); done
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -module-cache-path build/check-modules -F ../vendor/Frameworks \
  Sources/Types.swift "${others[@]}" Sources/Video.swift Sources/Motion.swift scratch-opus-motion/main.swift -o scratch-opus-motion/out/motion_selftest_video 2>&1 | grep -E "error" -A5 || true
echo built
