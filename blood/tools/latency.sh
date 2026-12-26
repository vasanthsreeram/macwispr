#!/usr/bin/env bash
# latency.sh <folder from reference/build.sh> <Blood program>: how long until an event shows on the screen, in both apps.
set -euo pipefail
cd "$(dirname "$0")/.."; W="$1" APP="$2"
clang -O2 -dynamiclib -fobjc-arc -framework AppKit -framework QuartzCore tools/watch.m -o "$W/watch.dylib"
mkdir -p "$W/x"
for m in island classic; do a=(); b=()
for i in 1 2 3; do
DYLD_INSERT_LIBRARIES=$W/watch.dylib WATCH=$W/w-$m-$i.txt $W/hudlive $W/x $m light live > $W/e-$m-$i.txt; a+=($W/e-$m-$i.txt $W/w-$m-$i.txt)
MACWISPR_STILL=1 MACWISPR_DATA_DIR=$W/x MACWISPR_FAKE_MIC=$PWD/../bench/clips/speech_12s_16k.wav DYLD_INSERT_LIBRARIES=$W/watch.dylib WATCH=$W/wb-$m-$i.txt "$APP" -recordingWindowStyle $m -particleTextEnabled 0 2> $W/eb-$m-$i.txt; b+=($W/eb-$m-$i.txt $W/wb-$m-$i.txt)
done
echo "== $m 1.4"; python3 tools/latency.py swift "${a[@]}"; echo "== $m Blood"; python3 tools/latency.py blood "${b[@]}"; done; grep -h poll $W/w*-1.txt
