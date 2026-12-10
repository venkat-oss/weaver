#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
mode=single
if [ "${1:-}" = --multi ]; then
    mode=multi
    shift
fi
if [ "$#" -ne 2 ]; then
    printf 'Usage: %s [--multi] PACKAGE_DIR ATTRIBUTE_KEY\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
pkg=$(CDPATH='' cd -- "$1" && pwd)
# Snapshot just the two expected local artifacts; never fetch a URI from them.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for part in manifest resolved; do
    test -f "$pkg/$part.yaml" || { printf 'Missing package artifact: %s.yaml\n' "$part" >&2; exit 1; }
    cp "$pkg/$part.yaml" "$tmp/$part.yaml"
done
# Lift each YAML input under its own field and evaluate the immutable snapshot.
"$cue" import -p registry -l providerManifest: "$tmp/manifest.yaml" -o "$tmp/manifest.cue"
"$cue" import -p registry -l providerResolved: "$tmp/resolved.yaml" -o "$tmp/resolved.cue"
projection=$(
    "$cue" export "$module/registry.cue" "$module/read-provider.cue" \
        "$tmp/manifest.cue" "$tmp/resolved.cue" \
        -t "attribute=$2" -t "provider_mode=$mode" -e providerProjection --out cue
)
printf 'package registry\n\n%s\n' "$projection"
