#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
if [ "$#" -ne 5 ] && [ "$#" -ne 8 ]; then
    printf 'Usage: %s OUTPUT ROOT_MANIFEST.yaml ROOT_IMPORTS.yaml PACKAGE_ONE PACKAGE_TWO [PACKAGE_THREE PACKAGE_FOUR PACKAGE_RELAY]\n' "$0" >&2
    exit 2
fi
output=$1
root=$2
imports=$3
shift 3
if [ -e "$output" ] || [ -L "$output" ]; then
    printf 'Output already exists: %s\n' "$output" >&2
    exit 1
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export CUE_REGISTRY=none CUE_CACHE_DIR="$tmp/cue-cache"
decode() {
    [ -f "$2" ] && [ ! -L "$2" ] || { printf 'Expected regular artifact: %s\n' "$2" >&2; exit 1; }
    cp -- "$2" "$tmp/source.yaml"
    "$cue" import -p registry --list -l "$1:" yaml: "$tmp/source.yaml" -o "$tmp/$1.cue"
}
decode _stagedSelectorsManifest "$root"
decode _stagedSelectorsDefinition "$imports"
printf 'package registry\n_cliProviders: [\n' >"$tmp/providers.cue"
i=0
for pair in "$@"; do
    [ -d "$pair" ] && [ ! -L "$pair" ] || { printf 'Expected real package directory: %s\n' "$pair" >&2; exit 1; }
    decode "_providerManifest$i" "$pair/manifest.yaml"
    decode "_providerWire$i" "$pair/resolved.yaml"
    printf '{manifest: _providerManifest%s, wire: _providerWire%s},\n' "$i" "$i" >>"$tmp/providers.cue"
    i=$((i + 1))
done
printf ']\n' >>"$tmp/providers.cue"
"$cue" export "$module/registry.cue" "$module/staged-dependency-graph.cue" \
    "$module/staged-dependency-payload.cue" "$module/verify-dependencies.cue" \
    "$module/staged-base-selectors.cue" "$tmp/"*.cue -e stagedPublicationSeed >"$tmp/seed.json"
{
    printf 'package registry\n_stagedPublication: '
    cat "$tmp/seed.json"
    printf '\npublication: _stagedPublication.publication\n_verifiedStagedBaseSelectors: _stagedPublication.verified\n'
} >"$tmp/canonical.cue"
if [ "$("$cue" export "$tmp/seed.json" -e 'len(warnings)')" -gt 0 ]; then
    "$cue" export "$tmp/seed.json" -e warnings >"$tmp/warnings.json"
fi
CUE="$cue" "$module/package.sh" "$output" "$tmp/canonical.cue"
if [ -f "$tmp/warnings.json" ]; then cat "$tmp/warnings.json" >&2; fi
