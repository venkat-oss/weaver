#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
if [ "$#" -lt 2 ]; then
    printf 'Usage: %s REGISTRY.cue POLICY.cue [INPUT.cue ...]\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$cue" vet -c "$module/registry.cue" "$module/policy.cue" "$@"
"$cue" export "$module/registry.cue" "$module/policy.cue" "$@" -e policyReport >"$tmp/report.json"
cat "$tmp/report.json"
[ "$("$cue" export "$tmp/report.json" -e passed)" = true ]
