#!/usr/bin/env bash
# Opens "MacWispr Blood.app" with an invented history, invented meetings and two spoken files instead of the microphone and
# other apps, so the whole way of a meeting can be tried without recording anybody.
#   tools/meeting_try.sh [folder]      default: a new temporary folder, printed at the start
# Press Record Meeting, wait 15 s, press Stop. "Me" asks, "Others" answers; the third sentence is in both and must be dropped from "Me".
set -euo pipefail
cd "$(dirname "$0")/.."
DIR="${1:-$(mktemp -d)}"
APP="../dist/MacWispr Blood.app/Contents/MacOS/MacWispr Blood"
[[ -x "$APP" ]] || { echo "Build it first: ./package-mac.sh" >&2; exit 1; }
mkdir -p "$DIR/data" "$DIR/sound"
[[ -e "$DIR/data/history.json" ]] || python3 tools/library_data.py "$DIR/data" 60
say -o "$DIR/sound/mic.wav" --data-format=LEI16@22050 "When can we send the invitation? [[slnc 5000]] The room is booked until four o'clock."
say -o "$DIR/sound/system.wav" --data-format=LEI16@44100 "[[slnc 3000]] On Monday, once the text is final. [[slnc 2500]] The room is booked until four o'clock."
echo "$DIR"
MACWISPR_DATA_DIR="$DIR/data" MACWISPR_FAKE_MEETING="$DIR/sound" "$APP"
