#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."

cue=${CUE:-cue}
upstream=crates/weaver_resolver/data/registry-test-v2-1-everything/expected-schema.yaml
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Exercise the public workflow and compare its concrete structured output to
# the same projection of the upstream resolver's checked-in expectation.
"$cue" vet -c cue-native/registry.cue cue-native/testdata/http/*.cue
"$cue" export cue-native/registry.cue cue-native/testdata/http/*.cue -e output >"$tmp/metrics.json"
"$cue" export cue-native/registry.cue cue-native/testdata/http/*.cue \
    cue-native/testdata/reference.cue "$upstream" -l upstream: -e parity >/dev/null

reject() {
    needle=$1
    shift
    if "$cue" vet -c cue-native/registry.cue "$@" >"$tmp/error" 2>&1; then
        printf 'Expected rejection: %s\n' "$*" >&2
        exit 1
    fi
    if ! grep -F "$needle" "$tmp/error" >/dev/null; then
        cat "$tmp/error" >&2
        exit 1
    fi
}

reject '_requiredSignals'
reject 'server.port' cue-native/testdata/http/*.cue cue-native/testdata/invalid/conflict.cue
reject 'unknown.port' cue-native/testdata/http/*.cue cue-native/testdata/invalid/dangling.cue
reject 'examples' cue-native/testdata/http/*.cue cue-native/testdata/invalid/refinement.cue
reject 'description' cue-native/testdata/http/*.cue cue-native/testdata/invalid/unknown-field.cue
printf '%s\n' 'CUE registry: upstream projection parity and five refusal checks passed.'
