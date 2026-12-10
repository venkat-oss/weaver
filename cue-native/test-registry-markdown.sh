#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/mixed" "$tmp/spans" "$tmp/metrics" "$tmp/groups"
templates=$PWD/tests/v2_forge/templates
cp cue-native/testdata/entities/model.yaml "$tmp/mixed/model.yaml"
awk '/^metrics:/ {
    print "  - key: attr2"
    print "    type: int"
    print "    stability: stable"
    print "    brief: Standalone attribute."
} {print}' cue-native/testdata/spans/model.yaml >"$tmp/spans/model.yaml"
cp cue-native/testdata/instruments/model.yaml "$tmp/metrics/model.yaml"
# Put a lexically last group first in the source to cover deterministic order.
# Dependency exclusion does not hide a public group from the registry index.
awk '/^attribute_groups:/ {
    print
    print "  - id: lab.z_excluded"
    print "    visibility: public"
    print "    brief: Excluded from dependency resolution."
    print "    stability: stable"
    print "    annotations: {dependency_resolution: {exclude: true}}"
    print "    attributes:"
    print "      - ref: lab.code"
    next
} {print}' cue-native/testdata/attribute-groups/model.yaml >"$tmp/groups/model.yaml"
for fixture in mixed spans metrics groups; do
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
grep -F -- '- `lab.base`: Base group.' "$tmp/groups-native/registry.md" >/dev/null
grep -F -- '- `lab.public`: Public group.' "$tmp/groups-native/registry.md" >/dev/null
grep -F -- '- `lab.z_excluded`: Excluded from dependency resolution.' "$tmp/groups-native/registry.md" >/dev/null
if grep -F 'lab.internal' "$tmp/groups-native/registry.md" >/dev/null; then
    echo 'Internal group leaked into registry Markdown' >&2
    exit 1
fi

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
printf '%s\n' 'CUE registry Markdown: stock full-tree parity for mixed, metric-only, span and attribute-group registries; unsafe keys rejected before writing.'
