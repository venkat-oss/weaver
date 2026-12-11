#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Explicit independently staged local packages; no locator discovery.
set -eu
mode=$1
shift
case "$mode" in
    span) projection=staged-span-package; seed=stagedPublicationSeed; rootLabel=_stagedSpanRoot ;;
    paired) projection=staged-paired-package; seed=stagedPublicationSeed; rootLabel=_stagedPairRoot ;;
    shared) projection=staged-shared-span-package; seed=stagedSharedPublicationSeed; rootLabel=_stagedSharedRoot ;;
    *) exit 2;;
esac
case "$mode:$#" in
    paired:7|paired:8|span:7|shared:7) ;;
    *)
        printf 'Usage: %s OUTPUT_DIR ROOT_MANIFEST.yaml ROOT_IMPORTS.yaml PACKAGE_A PACKAGE_B PACKAGE_OLD PACKAGE_NEW [PAIRED_RELAY]\n' "$0" >&2
        exit 2;;
esac
output=$1
authoring=$2
definition=$3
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
    cp -- "$2" "$tmp/artifact.yaml"
    "$cue" import -p registry --list -l "$1:" yaml: "$tmp/artifact.yaml" -o "$tmp/$1.cue"
}
decode "${rootLabel}Manifest" "$authoring"
decode "${rootLabel}Definition" "$definition"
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

set -- "$module/staged-dependency-graph.cue" "$module/staged-dependency-payload.cue" \
    "$module/verify-dependencies.cue" "$module/staged-span-owner.cue" "$module/$projection.cue" "$tmp/"*.cue
"$cue" export "$module/registry.cue" "$@" -e "$seed" >"$tmp/seed.json"
# Match the raw seed handoff without a machine-number conversion.
{
    printf 'package registry\n_stagedPublication: '
    cat "$tmp/seed.json"
    printf '\npublication: _stagedPublication.publication\n_verifiedStagedSpanImport: _stagedPublication.verified\n'
} >"$tmp/canonical.cue"
CUE="$cue" "$module/package.sh" "$output" "$tmp/canonical.cue"
