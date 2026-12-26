#!/usr/bin/env bash
# Deploy fuckwisprflow.com and macwispr.lintlabs.org together with cf.
# Refuses if the two sites offer different Mac versions, or one that is not
# downloadable yet. Usage: ./deploy.sh [--dry-run]
set -euo pipefail
cd "$(dirname "$0")"

versions() { grep -ohE 'MacWispr-[0-9][0-9A-Za-z.]*-macos-arm64\.(dmg|zip)' "$1" | sort -u; }
main="$(versions ../website/index.html)"
soft="$(versions ../website-macwispr/index.html)"
if [[ -z "$main" || "$main" != "$soft" ]]; then
  printf 'error: the sites link different downloads\n  website:          %s\n  website-macwispr: %s\n' "$main" "$soft" >&2
  exit 1
fi
for file in $main; do
  # The live download function reads the same R2 bucket.
  if ! curl -fsI "https://fuckwisprflow.com/download/$file" | grep -qiE '^content-type: application/(x-apple-diskimage|zip)'; then
    echo "error: $file is not in the macwispr-downloads bucket; upload it first" >&2
    [[ "${1:-}" == "--dry-run" ]] || exit 1
  fi
done

[[ -d node_modules ]] || npm ci
npx cf deploy "$@"
npx cf deploy --mode macwispr "$@"
