#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Emit one verified report without replacing an existing destination.
set -eu
if [ "$#" -ne 2 ]; then
    printf 'Usage: %s STAGED_INPUT.json REPORT.json\n' "$0" >&2
    exit 2
fi
input=$1
output=$2
case "$input" in
    *.json) ;;
    *) printf '%s\n' 'Expected an independently decoded JSON input.' >&2; exit 2;;
esac
if [ -e "$output" ] || [ -L "$output" ]; then
    printf 'Output already exists: %s\n' "$output" >&2
    exit 1
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
scratch=$(mktemp -d -- "$(dirname -- "$output")/.weaver-span-owner.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
export CUE_REGISTRY=none CUE_CACHE_DIR="$scratch/cache"
"$cue" export "$module/registry.cue" "$module/staged-dependency-graph.cue" \
    "$module/staged-dependency-payload.cue" "$module/staged-span-owner.cue" \
    "$module/staged-span-owner-input.cue" "$input" \
    -l _stagedSpanInput: -e stagedSpanOwnerReceipt --out json >"$scratch/report.json"
# Hard-link in the same filesystem for atomic no-replacement (no race window).
ln -T -- "$scratch/report.json" "$output"
