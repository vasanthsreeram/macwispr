#!/usr/bin/env bash
# Attacks the updater with fake updates. Uses its own throwaway key and app; changes nothing else.
set -euo pipefail
cd "$(dirname "$0")/.."
W="$(mktemp -d)"
trap '/bin/rm -r "$W"' EXIT
clang -O1 -g -fsanitize=address,undefined -fno-sanitize=shift -fobjc-arc -DMW_UPDATE_TEST -Inative tools/update_test.m native/update.m \
  native/ed25519/{fe,ge,sc,sha512,verify}.c -Inative/ed25519 tools/ed25519/{keypair,sign}.c \
  -framework AppKit -framework Security -o "$W/test"
# Optional: the live feed, the release it names and its public key.
"$W/test" "$W" "$@"
