#!/bin/bash
# bench3.sh BINARY LABEL  -> truth, colourA, colourC (block)
cd "$(dirname "$0")"
B=$1
for spec in "truth60_gta5pc_4k60 truth 100 400" "colourA_4k60 dist 30 330" "colourC_4k60 dist 400 500"; do
  set -- $spec
  printf "%-8s %-20s " "$2" "$1"
  ./out/$B ../../testclips/$1.mov $2 block $3 $4 "" t 2>/dev/null | head -1 | sed 's/^[^ ]* [a-z]* \[block\] //' | cut -c1-330
done
