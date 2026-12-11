#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Offline host adapter; the CUE stage proves inputs and owns the projection.
set -eu
if [ "$#" -ne 5 ]; then
    printf 'Usage: %s OUTPUT_DIR ROOT_MANIFEST.yaml ROOT_IMPORTS.yaml PROVIDER_A_PACKAGE_DIR PROVIDER_B_PACKAGE_DIR\n' "$0" >&2
    exit 2
fi
output=$1
manifest=$2
definition=$3
direct=$4
leaf=$5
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
decode _stagedRootManifest "$manifest"
decode _stagedRootDefinition "$definition"
decode _directManifest "$direct/manifest.yaml"
decode _directWire "$direct/resolved.yaml"
decode _leafManifest "$leaf/manifest.yaml"
decode _leafWire "$leaf/resolved.yaml"
printf 'package registry\n_cliProviders: [{manifest: _directManifest, wire: _directWire}, {manifest: _leafManifest, wire: _leafWire}]\n' >"$tmp/providers.cue"

set -- "$module/staged-dependency-graph.cue" "$module/staged-dependency-payload.cue" \
    "$module/verify-dependencies.cue" "$module/staged-metric-package.cue" "$tmp/"*.cue
"$cue" export "$module/registry.cue" "$@" -e stagedPublicationSeed >"$tmp/seed.json"
# Same raw seed/handoff as the strict Rust host, with no numeric transcoding.
{
    printf 'package registry\n_stagedPublication: '
    cat "$tmp/seed.json"
    printf '\npublication: _stagedPublication.publication\nregistry: metric_import: _stagedPublication.verified.metric_import\ndependencyInputs: metricProvider: _stagedPublication.verified.metric_provider\n'
} >"$tmp/canonical.cue"
CUE="$cue" "$module/package.sh" "$output" "$tmp/canonical.cue"
