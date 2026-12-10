#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 2 ]; then
    printf 'Usage: %s PACKAGE_DIR BASE_EVENT_NAME\n' "$0" >&2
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
"$cue" import -p registry -l eventManifest: "$tmp/manifest.yaml" -o "$tmp/manifest.cue"
"$cue" import -p registry -l eventResolved: "$tmp/resolved.yaml" -o "$tmp/resolved.cue"
evaluate() {
    "$cue" export "$module/registry.cue" "$module/read-event-parent.cue" \
        "$tmp/manifest.cue" "$tmp/resolved.cue" -t "event=$2" -e "$1"
}
evaluate eventParentChecks "$2" >/dev/null
evaluate eventParentReadback "$2"
