#!/usr/bin/env bash
# record.sh <folder>: run the programs from build.sh through every style.
set -e
cd $1
for a in "island dark" "classic light" "classic dark" "mini light"; do ./hudref out/${a/ /-} $a; done
./hudref out/classict-dark classic dark tinted; ./hudref out/islandp-dark island dark particles; ./hudref out/classicp-light classic light particles
./sparkref out/sparks-light light; ./sparkref out/sparks-dark dark
