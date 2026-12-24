#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
others=(); for s in stubs/*.swift; do b=$(basename "$s"); [ "$b" = Main.swift ] || [ "$b" = Motion.swift ] || others+=("$s"); done
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -module-cache-path build/check-modules -F ../vendor/Frameworks \
  Sources/Types.swift "${others[@]}" Sources/Motion.swift scratch-opus-motion/real/main.swift -o scratch-opus-motion/out/realclip 2>&1 | grep -E "error" -A5 || true
echo built
