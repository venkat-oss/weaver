#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=$(realpath "$(command -v "${WEAVER:-weaver}")")
fork=${WEAVER_CLI:-target/debug/weaver}
fixtures=cue-native/testdata/metric-markdown
policy=cue-native/testdata/package-policy
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/registry"
cp cue-native/testdata/instruments/model.yaml "$tmp/registry/"
cat >>"$tmp/registry/model.yaml" <<'YAML'
  - name: rpc.server.duration
    instrument: histogram
    stability: stable
    unit: s
    brief: Duration of RPC server requests.
YAML
printf '# No overrides.\n' >"$tmp/config.toml"
templates=$(realpath tests/v2_forge/templates)
if ! (cd "$tmp" && "$ref" --quiet registry generate markdown "$tmp/reference" \
    --v2 --skip-policies -r "$tmp/registry" --templates "$templates") >"$tmp/stock.log" 2>&1; then
    cat "$tmp/stock.log" >&2
    exit 1
fi

generate() {
    dest=$1
    shift
    "$fork" --quiet --config "$tmp/config.toml" registry generate cue-metric-markdown "$dest" --v2 --diagnostic-format json --diagnostic-stdout "$@"
}
generate "$tmp/native" --skip-policies \
    --cue-file cue-native/testdata/instruments/registry.cue --cue-file "$fixtures/extra.cue"
diff -ru "$tmp/reference/metrics" "$tmp/native/metrics"
# A project config and a template config use separate CLI values.
"$fork" --quiet --config "$tmp/config.toml" registry generate markdown "$tmp/legacy" \
    --v2 --skip-policies -r "$tmp/registry" --templates "$templates" \
    -c "$templates/markdown/weaver.yaml" >"$tmp/legacy.log" 2>&1 || { cat "$tmp/legacy.log" >&2; exit 1; }
diff -ru "$tmp/reference/metrics" "$tmp/legacy/metrics"
test "$(find "$tmp/native" -type f | wc -l)" -eq 2
generate "$tmp/reordered" --skip-policies \
    --cue-file "$fixtures/extra.cue" --cue-file cue-native/testdata/instruments/registry.cue
diff -ru "$tmp/native" "$tmp/reordered"
if generate "$tmp/native" --skip-policies --cue-file "$fixtures/extra.cue" >"$tmp/error" 2>&1; then
    printf '%s\n' 'Expected generation to refuse an existing output' >&2
    exit 1
fi
diff -ru "$tmp/native" "$tmp/reordered"

deny() {
    path=$1
    message=$2
    shift 2
    if generate "$path" "$@" >"$tmp/error" 2>&1; then
        printf 'Expected generation to fail: %s\n' "$message" >&2
        exit 1
    fi
    if ! grep -F "$message" "$tmp/error" >/dev/null; then
        cat "$tmp/error" >&2
        exit 1
    fi
    test ! -e "$path"
}
deny "$tmp/bad" 'unsafe' --skip-policies --cue-file "$fixtures/invalid.cue"
deny "$tmp/bad-mixed" "unsafe" --skip-policies --cue-file "$fixtures/extra.cue" --cue-file "$fixtures/invalid.cue"
deny "$tmp/implicit-bypass" 'cannot enforce Weaver policies' --cue-file "$fixtures/extra.cue"
deny "$tmp/policy-violation" 'demo.backend.duration' --cue-file "$policy/registry.cue" \
    --cue-file "$policy/violations.cue" --cue-file "$policy/frontend-exception.cue" --cue-policy-file "$policy/policy.cue"
generate "$tmp/with-policy" --cue-file "$policy/registry.cue" --cue-policy-file "$policy/policy.cue"
test -s "$tmp/with-policy/metrics/demo.md"
printf '%s\n' 'CUE generation: metric Markdown matches stock Weaver; policies and invalid paths block writes.'
