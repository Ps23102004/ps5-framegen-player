#!/bin/bash
# small.sh TUNE [BIN]
cd "$(dirname "$0")"; BIN=${2:-realclip2}
TUNE_="$1"; printf "== %s\n" "$1"
for spec in "truth60_gta5pc_4k60 truth 200 300" "colourC_4k60 dist 440 500" "colourA_4k60 dist 30 230"; do
  set -- $spec
  printf "  %-5s " "$2$1" | cut -c1-9 | tr -d '\n'
  MOTION_TUNE="$TUNE_" ./out/$BIN ../../testclips/$1.mov $2 block $3 $4 "" t 2>/dev/null | head -1 | sed 's/^[^ ]* [a-z]* \[block\] //; s/ | fallback.*//' | sed 's/pairs [0-9]* (moving \([0-9]*\)): /m\1 /; s/created edges @0.5: mean/ce/; s/ripple share/rs/; s/ of flat pixels//' | cut -c1-200
done
