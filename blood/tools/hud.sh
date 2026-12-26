#!/usr/bin/env bash
# hud.sh <work folder>: draw the recording window at the reference times and compare it.
set -euo pipefail
cd "$(dirname "$0")/.."
B="${BLOOD:-blood}" W="$1"; MODE="${2:-island}" LOOK="${3:-light}"
"$B" build macwispr.snapshot.main -o "$W/snap" > "$W/build.log" 2>&1 || { cat "$W/build.log"; exit 1; }
O="$W/ours/$MODE-$LOOK"; mkdir -p "$O"-{0,8,16,24,32,40,48}
[[ "$W/compare" -nt tools/compare.m ]] || clang -O2 -fobjc-arc -framework AppKit tools/compare.m -o "$W/compare"
"$W/snap" "$W/hudref/out/$MODE-$LOOK/times.txt" "$O" "$LOOK" "$MODE"
[[ $MODE == classic* ]] && export MASK_SHADOW=1
"$W/compare" "$W/cmp-$MODE-$LOOK.png" "$W/hudref/out/$MODE-$LOOK" "$O"-{0,8,16,24,32,40,48} > "$W/cmp-$MODE-$LOOK.txt"
grep -E 'ALL|sheet' "$W/cmp-$MODE-$LOOK.txt"
