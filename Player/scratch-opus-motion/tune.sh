#!/bin/bash
# tune.sh "lam,tex,t0,t1,c0,c1" [binary]
BIN=${2:-realclip2}
cd "$(dirname "$0")"
echo "== $1"
MOTION_TUNE="$1" ./out/$BIN ../../testclips/truth60_gta5pc_4k60.mov truth block 200 260 "" t 2>&1 | head -1 | sed 's/.*block\]//' | cut -c1-190
MOTION_TUNE="$1" ./out/$BIN ../../testclips/colourC_4k60.mov dist block 440 470 "" t 2>&1 | head -1 | sed 's/.*block\]//' | cut -c1-190
