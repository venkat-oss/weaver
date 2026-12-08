#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
weaver=${WEAVER:-weaver}
upstream=crates/weaver_resolver/data/registry-test-v2-1-everything/registry/http.yaml
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$weaver" --version | grep -Fx 'weaver 0.29.0' >/dev/null
"$cue" export cue-native/registry.cue cue-native/testdata/http/*.cue -e output >"$tmp/authored.json"
CUE="$cue" ./cue-native/import-v2.sh "$upstream" >"$tmp/imported.json"
cmp "$tmp/authored.json" "$tmp/imported.json"

reject() {
    case_name=$1
    cue_path=$2
    weaver_message=$3
    mkdir "$tmp/$case_name"
    "$cue" export cue-native/testdata/import-cases.cue "$upstream" -l input: -e "$case_name" --out yaml >"$tmp/$case_name/model.yaml"
    if CUE="$cue" ./cue-native/import-v2.sh "$tmp/$case_name/model.yaml" >"$tmp/out" 2>"$tmp/cue.log"; then
        printf 'CUE should reject %s\n' "$case_name" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
    grep -F "$cue_path" "$tmp/cue.log" >/dev/null
    if "$weaver" registry check --v2=true --skip-policies -r "$tmp/$case_name" >"$tmp/weaver.log" 2>&1; then
        printf 'Weaver should reject %s\n' "$case_name" >&2
        exit 1
    fi
    if ! grep -iF "$weaver_message" "$tmp/weaver.log" >/dev/null; then
        cat "$tmp/weaver.log" >&2
        exit 1
    fi
}
reject duplicateAttribute '_attributeKeys' 'declared multiple times'
reject duplicateReference '_refKeys' 'duplicate'
printf '%s\n' 'CUE v2 import: native descriptor parity and duplicate rejection match Weaver 0.29.0.'
