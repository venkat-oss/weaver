#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 3 ]; then
    printf 'Usage: %s BRANCH_DIRECTORY LEAF_DIRECTORY ATTRIBUTE_KEY\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for row in branch leaf; do
    case "$row" in branch) package=$1 ;; leaf) package=$2 ;; esac
    for part in Manifest Wire; do
        case "$part" in Manifest) name=manifest ;; Wire) name=resolved ;; esac
        artifact=$package/$name.yaml
        test -f "$artifact" || { printf 'Missing package artifact: %s\n' "$artifact" >&2; exit 1; }
        cp "$artifact" "$tmp/$row-$name.yaml"
        "$cue" import -p registry -l "$row$part:" "$tmp/$row-$name.yaml" -o "$tmp/$row-$name.cue"
    done
done
projection=$(
    "$cue" export "$module/registry.cue" "$module/read-attribute-branch.cue" "$tmp"/*.cue \
        -t "attribute=$3" -e 'attributeBranchProjection.dependencyInputs' --out cue
)
printf 'package registry\n\ndependencyInputs: %s\n' "$projection"
