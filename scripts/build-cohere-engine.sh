#!/usr/bin/env bash
# Rebuild Vendor/CohereASR.xcframework: Cohere Transcribe on nanoattention's
# Metal kernels (MIT, https://github.com/justrach/nanoattention).
#
# The result is committed, so building MacWispr needs no Zig. Run this only to
# move to a newer nanoattention release. Needs Zig 0.17.0 (set ZIG=/path/to/zig).
set -euo pipefail

TAG="v0.3.91"
COMMIT="2b1311744eb85564013780fbeaa6c3e253bd0bd4"
ZIG="${ZIG:-zig}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/CohereASR.xcframework"

if [[ "$("$ZIG" version)" != "0.17.0" ]]; then
  echo "error: need Zig 0.17.0 (found $("$ZIG" version)); set ZIG=/path/to/zig" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
git clone -q --depth 1 --branch "$TAG" https://github.com/justrach/nanoattention.git "$WORK/src"
[[ "$(git -C "$WORK/src" rev-parse HEAD)" == "$COMMIT" ]] || { echo "error: $TAG moved" >&2; exit 1; }

# The smoke-test target builds only the Cohere library. macOS 14 deployment
# target keeps the Metal 4 classes weak-linked, so older systems still launch.
(cd "$WORK/src" && "$ZIG" build cohere-c-smoke -Doptimize=ReleaseFast -Dtarget=aarch64-macos.14.0)
LIB="$(find "$WORK/src/.zig-cache" -name libcohere.a | head -n1)"
if nm -m "$WORK/src/zig-out/bin/cohere-c-smoke" | grep 'MTL4' | grep -vq weak; then
  echo "error: Metal 4 symbols are not weak-linked" >&2
  exit 1
fi

mkdir -p "$WORK/headers" "$WORK/lib"
cp "$LIB" "$WORK/lib/libcohere.a"
strip -S "$WORK/lib/libcohere.a"
cp "$WORK/src/include/cohere_asr.h" "$WORK/headers/"
printf 'module CohereASR {\n  header "cohere_asr.h"\n  link framework "Metal"\n  link framework "Accelerate"\n  link framework "Foundation"\n  export *\n}\n' > "$WORK/headers/module.modulemap"
rm -rf "$OUT"
xcodebuild -create-xcframework -library "$WORK/lib/libcohere.a" -headers "$WORK/headers" -output "$OUT" >/dev/null
mkdir -p "$ROOT/Vendor/licenses"
cp "$WORK/src/LICENSE" "$ROOT/Vendor/licenses/nanoattention-LICENSE.txt"
cp "$WORK/src/THIRD_PARTY_NOTICES.md" "$ROOT/Vendor/licenses/nanoattention-THIRD_PARTY_NOTICES.md"
cp "$WORK/src/licenses/cohere-APACHE-2.0.txt" "$ROOT/Vendor/licenses/cohere-APACHE-2.0.txt"
echo "✓ $OUT ($(du -sh "$OUT" | cut -f1), nanoattention $TAG)"
