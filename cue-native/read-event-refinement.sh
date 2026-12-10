#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 2 ]; then
    printf 'Usage: %s PACKAGE_DIR REFINEMENT_ID\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
pkg=$(CDPATH='' cd -- "$1" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for part in manifest resolved; do
    test -f "$pkg/$part.yaml" || { printf 'Missing package artifact: %s.yaml\n' "$part" >&2; exit 1; }
    cp "$pkg/$part.yaml" "$tmp/$part.yaml"
done
"$cue" import -p registry -l refinementManifest: "$tmp/manifest.yaml" -o "$tmp/manifest.cue"
"$cue" import -p registry -l refinementResolved: "$tmp/resolved.yaml" -o "$tmp/resolved.cue"
evaluate() {
    "$cue" export "$module/registry.cue" "$module/read-event-refinement.cue" \
        "$tmp/manifest.cue" "$tmp/resolved.cue" -t "refinement=$2" -e "$1"
}
evaluate eventRefinementChecks "$2" >/dev/null
evaluate eventRefinementReadback "$2"
