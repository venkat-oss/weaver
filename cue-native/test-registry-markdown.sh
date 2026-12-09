#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/mixed" "$tmp/spans" "$tmp/metrics"
templates=$PWD/tests/v2_forge/templates
cp cue-native/testdata/entities/model.yaml "$tmp/mixed/model.yaml"
awk '/^metrics:/ {
    print "  - key: attr2"
    print "    type: int"
    print "    stability: stable"
    print "    brief: Standalone attribute."
} {print}' cue-native/testdata/spans/model.yaml >"$tmp/spans/model.yaml"
cp cue-native/testdata/instruments/model.yaml "$tmp/metrics/model.yaml"
for fixture in mixed spans metrics; do
    cue-native/import-v2.sh --signals "$tmp/$fixture/model.yaml" >/dev/null
    cue export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$fixture/model.yaml" -l source: -e registry >"$tmp/$fixture.json"
    cue import -p registry -l registry: "$tmp/$fixture.json" -o "$tmp/$fixture.cue"
    "$stock" --quiet registry generate markdown "$tmp/$fixture-stock" \
        --v2 --skip-policies -r "$tmp/$fixture" --templates "$templates"
    "$native" --quiet registry generate cue-registry-markdown "$tmp/$fixture-native" \
        --v2 --skip-policies --cue-file "$tmp/$fixture.cue"
    diff -ru "$tmp/$fixture-stock" "$tmp/$fixture-native"
done
test "$(find "$tmp/mixed-native" -type f | wc -l)" -eq 4
test "$(find "$tmp/metrics-native" -type f | wc -l)" -eq 2
test -s "$tmp/spans-native/attributes/attr2.md"
grep -F 'Host ID.' "$tmp/mixed-native/attributes/host.md" >/dev/null
grep -F '## Spans' "$tmp/mixed-native/registry.md" >/dev/null
grep -F 'Request span.' "$tmp/mixed-native/registry.md" >/dev/null

cat >"$tmp/unsafe.cue" <<'CUE'
package registry
registry: attributes: "../outside": {
    type: "string"
    stability: "stable"
    brief: "Unsafe filename"
}
CUE
if "$native" --quiet registry generate cue-registry-markdown "$tmp/rejected" \
    --v2 --skip-policies --cue-file "$tmp/mixed.cue" --cue-file "$tmp/unsafe.cue" \
    >"$tmp/error.log" 2>&1; then
    echo 'Expected unsafe attribute namespace to be rejected' >&2
    exit 1
fi
test ! -e "$tmp/rejected"
test ! -e "$tmp/outside.md"
printf '%s\n' 'CUE registry Markdown: stock full-tree parity for mixed and metric-only registries; unsafe keys rejected before writing.'
