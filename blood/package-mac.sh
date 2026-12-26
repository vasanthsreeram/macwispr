#!/usr/bin/env bash
# Build "MacWispr Blood.app", the preview of MacWispr written in Blood.
#   BLOOD=/path/to/blood                 compiler, 0.0.23
#   MACWISPR_SIGN_IDENTITY, MACWISPR_NOTARY_PROFILE   optional, as in scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")"
BLOOD="${BLOOD:-blood}"
VERSION="${VERSION:-0.2.0}"
OUT="$(cd .. && pwd)/dist"
APP="$OUT/MacWispr Blood.app"
mkdir -p "$OUT"
MACOSX_DEPLOYMENT_TARGET=15.0 "$BLOOD" build -o "$OUT/macwispr-blood"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/licenses"
strip -x "$OUT/macwispr-blood" 2>/dev/null
codesign --force -s - "$OUT/macwispr-blood" 2>/dev/null # strip broke its signature, and macOS would not start it
cp "$OUT/macwispr-blood" "$APP/Contents/MacOS/MacWispr Blood"
cp ../Vendor/licenses/* "$APP/Contents/Resources/licenses/"
cp native/ed25519/license.txt "$APP/Contents/Resources/licenses/ed25519-LICENSE.txt"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s ../docs/assets/logo.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) ../docs/assets/logo.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
# The same pictures again, stored a second time.
rm "$ICONSET/icon_256x256.png" "$ICONSET/icon_512x512.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>MacWispr Blood</string>
  <key>CFBundleIdentifier</key><string>com.vasanthsreeram.macwispr.blood</string>
  <key>CFBundleName</key><string>MacWispr Blood</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>MacWispr records audio from other apps (calls, meetings) only while you record a meeting. Audio and transcripts stay on this Mac.</string>
  <key>NSMicrophoneUsageDescription</key><string>MacWispr listens while you hold the shortcut and writes down what you say, on this Mac.</string>
</dict></plist>
P
cat > "$OUT/blood.entitlements" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/></dict></plist>
P
codesign --force --options runtime --timestamp --entitlements "$OUT/blood.entitlements" \
  -s "${MACWISPR_SIGN_IDENTITY:--}" "$APP" 2>/dev/null \
  || codesign --force --options runtime --entitlements "$OUT/blood.entitlements" -s "${MACWISPR_SIGN_IDENTITY:--}" "$APP"
codesign --verify --strict "$APP"
echo "✓ $APP ($(du -sh "$APP" | cut -f1))"
