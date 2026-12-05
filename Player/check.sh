#!/bin/bash
# Typecheck your own file(s) against Types.swift and the frozen stage-1 stubs of every file you do not own.
# Usage: Player/check.sh Sources/Motion.swift [Sources/Other.swift ...]   (paths relative to Player/)
set -euo pipefail
cd "$(dirname "$0")"
[ $# -ge 1 ] || { echo "usage: $0 Sources/<YourFile>.swift ..."; exit 2; }
mine=(); for f in "$@"; do f="${f#Player/}"; mine+=("$f"); done
others=(); for s in stubs/*.swift; do b=$(basename "$s"); skip=0; for m in "${mine[@]}"; do [ "$(basename "$m")" = "$b" ] && skip=1; done; [ $skip = 1 ] || others+=("$s"); done
mkdir -p build/check-modules
xcrun swiftc -typecheck -swift-version 5 -target arm64-apple-macos27.0 -parse-as-library -module-cache-path build/check-modules \
  -F ../vendor/Frameworks Sources/Types.swift "${others[@]}" "${mine[@]}"
echo "typecheck OK: ${mine[*]}"
