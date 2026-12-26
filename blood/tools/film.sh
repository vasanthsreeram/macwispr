#!/usr/bin/env bash
# film.sh <layers folder> <out.mp4>: page, recording window and flight as one film.
set -euo pipefail
ffmpeg -y -loglevel error -framerate 60 -i "$1/a%04d.png" -framerate 60 -i "$1/b%04d.png" -framerate 60 -i "$1/c%04d.png" \
  -filter_complex "[0][1]overlay=format=rgb[x];[x][2]overlay=format=rgb,format=yuv420p" -c:v libx264 -crf 14 -preset medium -movflags +faststart "$2"
