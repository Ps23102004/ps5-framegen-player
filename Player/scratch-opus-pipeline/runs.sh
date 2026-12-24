#!/bin/bash
# usage: runs.sh <tag>  -> three replays with the private build, each to its own out dir, plus coverage.
cd "$(dirname "$0")/.."
B=scratch-opus-pipeline/PS5Player.app/Contents/MacOS/PS5Player
for x in "colourA_4k60 60" "colourC_4k60 60" "colourA_4k30 30"; do
  set -- $x; [ -n "${ONLY:-}" ] && [ "$1" != "$ONLY" ] && continue
  O=out/replay-$1-$(date +%H%M%S)-$TAG
  $B --test replay --source file --clip ../testclips/$1.mov --pace $2 --gen 2 --seconds 20 --syphon on --audio on --audio-out BlackHole --out $O > $O.log 2>&1
  echo "== $1 pace $2 exit $? -> $O"
  grep -E "^== run|Pipeline.summary|^  |^(PASS|FAIL|info)|RESULT|trace slots" $O.log | grep -v "headless sink"
  python3 scratch-opus-pipeline/coverage.py $(grep -m1 "^trace:" $O.log | cut -d" " -f2)
done
