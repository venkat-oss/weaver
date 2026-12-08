#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Filesystem adapter only; CUE owns all validation, resolution and serialization.
set -eu
if [ "$#" -lt 2 ]; then
    printf 'Usage: %s OUTPUT_DIR INPUT.cue [INPUT.cue ...]\n' "$0" >&2
    exit 2
fi
output=$1
shift
if [ -e "$output" ] || [ -L "$output" ]; then
    printf 'Output already exists: %s\n' "$output" >&2
    exit 1
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
staged=$(mktemp -d -- "$(dirname -- "$output")/.weaver-cue.XXXXXX")
trap 'rm -rf -- "$staged"' EXIT
"$cue" vet -c "$module/registry.cue" "$module/package.cue" "$@"
"$cue" export "$module/registry.cue" "$module/package.cue" "$@" -e publicationArtifacts.resolved --out yaml >"$staged/resolved.yaml"
"$cue" export "$module/registry.cue" "$module/package.cue" "$@" -e publicationArtifacts.manifest --out yaml >"$staged/manifest.yaml"
mv -T --no-clobber -- "$staged" "$output"
if [ -d "$staged" ]; then
    printf 'Output already exists: %s\n' "$output" >&2
    exit 1
fi
