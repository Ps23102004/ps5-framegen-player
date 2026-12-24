#!/bin/bash
# usage: build_real2.sh [Motion source file] [output name]
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=${1:-Sources/Motion.swift}; OUT=${2:-realclip2}
others=(); for s in stubs/*.swift; do b=$(basename "$s"); [ "$b" = Main.swift ] || [ "$b" = Motion.swift ] || others+=("$s"); done
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -module-cache-path build/check-modules -F ../vendor/Frameworks \
  Sources/Types.swift "${others[@]}" "$SRC" scratch-opus-motion/real2/main.swift -o scratch-opus-motion/out/$OUT 2>&1 | grep -E "error" -A5 || true
echo built $OUT
