#!/bin/bash
cd "$(dirname "$0")"
run() { # clip mode first last bin motion label
  printf "%-22s %-5s %-6s %-6s " "$1" "$2" "$6" "$7"
  ./out/$5 ../../testclips/$1.mov $2 $6 $3 $4 "" t 2>/dev/null | head -1 | sed 's/.*pairs/pairs/' | cut -c1-210
}
for spec in "colourA_4k60 dist 30 130" "colourC_4k60 dist 400 500" "truth60_gta5pc_4k60 truth 200 300"; do
  set -- $spec
  run $1 $2 $3 $4 realclip2_before block before
  run $1 $2 $3 $4 realclip2 block after
  run $1 $2 $3 $4 realclip2_before vtof before
  run $1 $2 $3 $4 realclip2 vtof after
done
