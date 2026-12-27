#!/usr/bin/env bash
# Build "MacWispr Blood.app", the preview of MacWispr written in Blood, or the release:
#   ./package-mac.sh             the preview, with its own identity, settings and data, and without updates
#   ./package-mac.sh release     MacWispr.app, the zip for updates and the DMG, named as before
#   BLOOD=/path/to/blood                 compiler, 0.0.23
#   VERSION=1.5.1                        otherwise the numbers below
#   MACWISPR_SIGN_IDENTITY, MACWISPR_NOTARY_PROFILE   optional, as in scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")"
BLOOD="${BLOOD:-blood}"
ROOT="$(cd .. && pwd)"
OUT="${OUT:-$ROOT/dist}"
MODE="${1:-preview}"
if [[ "$MODE" == release ]]; then
  VERSION="${VERSION:-1.5.1}" NAME="MacWispr" ID="com.vasanthsreeram.macwispr"
  [[ "${MACWISPR_SIGN_IDENTITY:--}" != "-" ]] || { echo "A release needs MACWISPR_SIGN_IDENTITY (docs/context/SIGNING.md)." >&2; exit 1; }
else
  VERSION="${VERSION:-0.5.0}" NAME="MacWispr Blood" ID="com.vasanthsreeram.macwispr.blood"
fi
APP="$OUT/$NAME.app"
mkdir -p "$OUT"
MACOSX_DEPLOYMENT_TARGET=15.0 "$BLOOD" build -o "$OUT/macwispr-blood"
# The engine must be built for macOS 15 too (MACOSX_DEPLOYMENT_TARGET=14.0 make cohere in mlx-asm). Otherwise the app does
# not start there: macOS 15 has no Metal 4.
if nm -m "$OUT/macwispr-blood" | grep 'undefined.*MTL4' | grep -v weak; then echo "error: this needs macOS 26" >&2; exit 1; fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/licenses" "$APP/Contents/Helpers"
strip -x "$OUT/macwispr-blood" 2>/dev/null
codesign --force -s - "$OUT/macwispr-blood" 2>/dev/null # strip broke its signature, and macOS would not start it
cp "$OUT/macwispr-blood" "$APP/Contents/MacOS/$NAME"
cp ../Vendor/licenses/* "$APP/Contents/Resources/licenses/"
cp native/ed25519/license.txt "$APP/Contents/Resources/licenses/ed25519-LICENSE.txt"
# The `macwispr` command and MCP server, the same code and the same place as in 1.4: links and agents point there.
CLI="$(mktemp -d)"
F=(-O -wmo -swift-version 5 -target arm64-apple-macos15.0)
swiftc "${F[@]}" -parse-as-library -module-name MacWisprCore -emit-module -emit-module-path "$CLI/MacWisprCore.swiftmodule" -emit-object -o "$CLI/core.o" ../Sources/MacWisprCore/*.swift
swiftc "${F[@]}" -module-name MacWisprCLI -I "$CLI" ../Sources/MacWisprCLI/*.swift "$CLI/core.o" -Xlinker -dead_strip -o "$APP/Contents/Helpers/macwispr"
strip -x "$APP/Contents/Helpers/macwispr"
/bin/rm -r "$CLI"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s ../docs/assets/logo.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) ../docs/assets/logo.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
# The same pictures again, stored a second time.
rm "$ICONSET/icon_256x256.png" "$ICONSET/icon_512x512.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
FEED=""
[[ "$MODE" == release ]] && FEED="
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUFeedURL</key><string>${MACWISPR_FEED:-https://fuckwisprflow.com/appcast.xml}</string>
  <key>SUPublicEDKey</key><string>$(plutil -extract SUPublicEDKey raw ../Info.plist)</string>"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>MacWispr records audio from other apps (calls, meetings) only while you record a meeting. Audio and transcripts stay on this Mac.</string>
  <key>NSMicrophoneUsageDescription</key><string>MacWispr listens while you hold the shortcut and writes down what you say, on this Mac.</string>$FEED
</dict></plist>
P
cat > "$OUT/blood.entitlements" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/></dict></plist>
P
if [[ "$MODE" == release ]]; then
  # Signs, and with MACWISPR_NOTARY_PROFILE also has Apple check the app; then the zip and the DMG, which carry its ticket.
  MACWISPR_ENTITLEMENTS="$OUT/blood.entitlements" ../scripts/sign-and-notarize.sh "$APP"
  ZIP="$OUT/MacWispr-$VERSION-macos-arm64.zip"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  [[ "${SKIP_DMG:-0}" == 1 ]] || MACWISPR_VERSION="$VERSION" DIST_DIR="$OUT" ../scripts/build-dmg.sh "$APP"
  ls -l "$OUT"/MacWispr-*
else
  sign() { codesign --force --options runtime "$@" -s "${MACWISPR_SIGN_IDENTITY:--}"; }
  sign --timestamp "$APP/Contents/Helpers/macwispr" 2>/dev/null || sign "$APP/Contents/Helpers/macwispr"
  sign --timestamp --entitlements "$OUT/blood.entitlements" "$APP" 2>/dev/null || sign --entitlements "$OUT/blood.entitlements" "$APP"
fi
codesign --verify --strict --deep "$APP"
echo "✓ $APP $VERSION ($(du -sh "$APP" | cut -f1))"
