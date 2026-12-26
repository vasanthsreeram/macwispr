#!/usr/bin/env bash
# compare.sh <work folder>: draw every recorded moment of 1.4 with the Blood app and compare the pixels.
# Record first with tools/reference/build.sh and tools/reference/record.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
B="${BLOOD:-blood}" W="$1"
"$B" build macwispr.snapshot.main -o "$W/snap" > "$W/build.log" 2>&1 || { cat "$W/build.log"; exit 1; }
[[ "$W/compare" -nt tools/compare.m ]] || clang -O2 -fobjc-arc -framework AppKit tools/compare.m -o "$W/compare"
one() { # name of the recording
  local style="${1%-*}" look="${1##*-}" o="$W/ours/$1"
  if [[ $style == sparks ]]; then
    mkdir -p "$o"; "$W/snap" sparks "$o" "$look"; "$W/compare" "$W/cmp-$1.png" "$W/out/$1" "$o" > "$W/cmp-$1.txt"
  else
    mkdir -p "$o"-{0,8,16,24,32,40,48}; "$W/snap" hud "$W/out/$1/times.txt" "$o" "$look" "$style"
    [[ $style == island* ]] || export MASK_SHADOW=1
    "$W/compare" "$W/cmp-$1.png" "$W/out/$1" "$o"-{0,8,16,24,32,40,48} > "$W/cmp-$1.txt"
  fi
  echo "$1: $(grep ALL "$W/cmp-$1.txt") $(grep -m1 'sheet row' "$W/cmp-$1.txt")"
}
for d in "$W"/out/*/; do one "$(basename "$d")" & done
wait
