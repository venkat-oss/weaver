#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
weaver=${WEAVER:-weaver}
fixture=crates/weaver_resolver/data/registry-test-v2-1-everything/registry/http.yaml
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$weaver" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/registry"
compare() {
    "$cue" vet -c cue-native/registry.cue cue-native/stats.cue "$@"
    "$cue" export cue-native/registry.cue cue-native/stats.cue "$@" -e statsText --out text >"$tmp/actual.txt"
    if ! "$weaver" --quiet registry stats --v2=true -r "$tmp/registry" --format text >"$tmp/expected.txt" 2>"$tmp/error"; then
        cat "$tmp/error" >&2
        exit 1
    fi
    cmp "$tmp/actual.txt" "$tmp/expected.txt"
}

cp "$fixture" "$tmp/registry/model.yaml"
compare cue-native/testdata/http/*.cue
"$cue" export cue-native/testdata/stats.cue "$fixture" -l input: -e moreMetrics --out yaml >"$tmp/registry/model.yaml"
compare cue-native/import-v2.cue "$tmp/registry/model.yaml" -l source:
printf '%s\n' 'CUE stats: Text bytes match Weaver 0.29.0 for both fixtures.'
