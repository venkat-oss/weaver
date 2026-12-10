#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 1 ]; then
    printf 'Usage: %s PACKAGE_DIR\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$cue" import -p registry -l associationManifest: "$1/manifest.yaml" -o "$tmp/manifest.cue"
"$cue" import -p registry -l associationResolved: "$1/resolved.yaml" -o "$tmp/resolved.cue"
evaluate() {
    "$cue" export "$module/registry.cue" "$module/read-association-provider.cue" \
        "$tmp/manifest.cue" "$tmp/resolved.cue" -e "$@"
}
evaluate associationProviderChecks >/dev/null
evaluate associationProviderReadback --out cue
