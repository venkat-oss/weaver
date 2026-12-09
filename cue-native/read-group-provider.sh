#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
if [ "$#" -ne 2 ]; then
    printf 'Usage: %s PACKAGE_DIR GROUP_ID\n' "$0" >&2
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
"$cue" import -p registry -l groupManifest: "$tmp/manifest.yaml" -o "$tmp/manifest.cue"
"$cue" import -p registry -l groupResolved: "$tmp/resolved.yaml" -o "$tmp/resolved.cue"
projection=$(
    "$cue" export "$module/registry.cue" "$module/read-group-provider.cue" \
        "$tmp/manifest.cue" "$tmp/resolved.cue" \
        -t "group=$2" -e groupProviderProjection --out cue
)
printf 'package registry\n\n%s\n' "$projection"
