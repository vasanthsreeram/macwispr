#!/usr/bin/env bash
# Rebuild Vendor/CohereASR.xcframework: Cohere Transcribe 2 Nano on mlx-asm
# (https://github.com/lintware/mlx-asm, branch feat/cohere-asr), our C + Metal
# engine. Parts derive from nanoattention (MIT): Vendor/licenses.
#
# The result is committed, so building MacWispr does not need this. Usage:
#   MLX_ASM=/path/to/mlx-asm scripts/build-cohere-engine.sh
set -euo pipefail

COMMIT="1f83538931fa6517a6cb5ed9e22e63ff21fde272"
MLX_ASM="${MLX_ASM:-$HOME/Documents/lintlabs/mlx-asm-cohere}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/CohereASR.xcframework"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
git clone -q "$MLX_ASM" "$WORK/src"
git -C "$WORK/src" checkout -q "$COMMIT"
# macOS 14 target: keeps the Metal 4 classes weak-linked for older systems.
MACOSX_DEPLOYMENT_TARGET=14.0 make -C "$WORK/src" cohere build/bench_cohere_mlx >/dev/null
if nm -m "$WORK/src/build/bench_cohere_mlx" | grep 'CLASS.*MTL4' | grep -vq weak; then
  echo "error: Metal 4 symbols are not weak-linked" >&2
  exit 1
fi

mkdir -p "$WORK/headers" "$WORK/lib"
cp "$WORK/src/build/libcohere_asr.a" "$WORK/lib/libcohere.a"
strip -S "$WORK/lib/libcohere.a"
cp "$WORK/src/src/cohere_asr.h" "$WORK/headers/"
printf 'module CohereASR {\n  header "cohere_asr.h"\n  link framework "Metal"\n  link framework "Accelerate"\n  link framework "Foundation"\n  export *\n}\n' > "$WORK/headers/module.modulemap"
rm -rf "$OUT"
xcodebuild -create-xcframework -library "$WORK/lib/libcohere.a" -headers "$WORK/headers" -output "$OUT" >/dev/null
echo "✓ $OUT ($(du -sh "$OUT" | cut -f1), mlx-asm $COMMIT)"
