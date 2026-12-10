#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 3 ]; then
    printf 'Usage: %s metrics|events RELAY_PACKAGE LEAF_PACKAGE\n' "$0" >&2
    exit 2
fi
kind=$1
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for side in relay:${2} leaf:${3}; do
    role=${side%%:*}
    pkg=${side#*:}
    for part in manifest:Manifest resolved:Wire; do
        name=${part%%:*}
        label=$role${part#*:}
        cp "$pkg/$name.yaml" "$tmp/$label.yaml"
        "$cue" import -p registry -l "$label:" "$tmp/$label.yaml" -o "$tmp/$label.cue"
    done
done
"$cue" export "$module/registry.cue" "$module/read-mixed-relay.cue" "$module/mixed-relay-selection.cue" "$tmp"/*.cue \
    -t "kind=$kind" -e relayCatalog
