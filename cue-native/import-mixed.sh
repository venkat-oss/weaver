#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
expression=mixedImport
if [ "${1:-}" = "--with-sources" ]; then
    expression=mixedImportWithSources
    shift
fi
if [ "$#" -eq 0 ]; then
    printf 'Usage: %s [--with-sources] LEGACY.yaml [DEFINITION.yaml ...]\n' "$0" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
if [ "$expression" = mixedImportWithSources ]; then
    printf '%s\n' 'package registry' '_mixedRetainsLegacyDisplayName: true' >"$tmp/source-mode.cue"
fi
i=0
for input do
    if [ ! -f "$input" ]; then
        printf 'Not a local definition file: %s\n' "$input" >&2
        exit 2
    fi
    case "$input" in
        /*) ;;
        *) input="./$input" ;;
    esac
    i=$((i+1))
    number=$(printf '%06d' "$i")
    # Force YAML decoding into data; never load a supplied source as CUE code.
    # --list makes the strict one-document restriction explicit in the model.
    "$cue" import -p registry --with-context --list -l mixedSources: -l "\"$number\"" \
        -l filename yaml: "$input" -o "$tmp/source-$number.cue"
done
"$cue" vet -c "$module/registry.cue" "$module/import-v2.cue" "$module/import-mixed.cue" "$tmp"/source-*.cue
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$module/import-mixed.cue" \
    "$tmp"/source-*.cue -e "$expression" >"$tmp/import.json"
"$cue" import -p registry "$tmp/import.json" -o -
