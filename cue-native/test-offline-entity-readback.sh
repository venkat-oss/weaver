#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
fixture=$PWD/crates/weaver_resolver/data/entity-assoc-imports
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
leaf=https://example.com/base/1.0.0
middle=https://example.com/middle/1.0.0
top=https://example.com/root/1.0.0
mkdir "$tmp/source-middle" "$tmp/top"
cp "$fixture/middle_reexport/registry/"*.yaml "$tmp/source-middle/"
# Keep this slice to already-bound associations, not leaf-owned metric attrs.
sed -i '/^    attributes:/,+1d' "$tmp/source-middle/registry.yaml"
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$leaf" = "$fixture/base"
"$middle" = "$tmp/source-middle"
TOML
stock_package() {
    "$ref" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        -r "$1" --resolved-registry-uri resolved.yaml -o "$tmp/$2"
}
cat >"$tmp/top/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $top
stability: stable
dependencies:
  - schema_url: $middle
    registry_path: '$tmp/source-middle'
YAML
cat >"$tmp/top/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics: [middle.request.count]
YAML
stock_package "$tmp/source-middle" middle-pkg
stock_package "$tmp/top" stock
cat >"$tmp/root.cue" <<CUE
package registry
publication: {schema_url: "$top", stability: "stable"}
registry: metric_import: {schema_url: "$middle", leaf_schema_url: "$leaf", name: "middle.request.count"}
CUE

# This path is driven entirely by the middle publication, not a leaf path,
# stock resolver cache, or network.
cue-native/read-metric-provider.sh --reexport "$tmp/middle-pkg" middle.request.count >"$tmp/edge.cue"
"$fork" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    -o "$tmp/native" --cue-file "$tmp/root.cue" --cue-file "$tmp/edge.cue"
for artifact in manifest resolved; do
    "$cue" import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$tmp/stock/$artifact.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
cat >"$tmp/assert.cue" <<CUE
package registry
let leafRef = materialized.metrics[0].entity_associations[0]
parity: true &
    (leafRef.provenance.source == "$leaf") &
    (metricAssociationTargets["$leaf"].host.identity[0].key == "host.id") &
    (dependencyGraph == {"$top": ["$middle"], "$middle": ["$leaf"]})
CUE
"$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package.cue "$tmp/root.cue" "$tmp/edge.cue" "$tmp/assert.cue" -e parity >/dev/null

# Change only the candidate's ownership, leave the metric binding unchanged.
# Do not allow a locally authored middle host to satisfy the old leaf binding.
cp -R "$tmp/middle-pkg" "$tmp/decoy"
awk '
    /^  entities:$/ && !seen {seen=1}
    /^refinements:/ {seen=0}
    !seen && /^    - type: host$/ && !bound {
        print; print "      provenance:"; print "        source: 0"; bound=1; next
    }
    seen && /^    provenance:$/ {getline; next}
    {print}
' "$tmp/middle-pkg/resolved.yaml" >"$tmp/decoy/resolved.yaml"
"$cue" import -f -p registry -l wire: "$tmp/decoy/resolved.yaml" -o "$tmp/decoy.cue"
test "$("$cue" export "$tmp/decoy.cue" -e '[for k, _ in wire.registry.entities[0] if k == "provenance" {k}]')" = '[]'
reject_reader() {
    if cue-native/read-metric-provider.sh --reexport "$tmp/$1" middle.request.count >"$tmp/invalid.cue" 2>"$tmp/invalid.log"; then
        echo "Reader accepted invalid offline evidence: $1" >&2
        exit 1
    fi
    test ! -s "$tmp/invalid.cue"
}
reject_reader decoy
grep -F 'conflicting values 0 and 1' "$tmp/invalid.log" >/dev/null

# The branch manifest must witness the graph edge, not just carry the entity.
cp -R "$tmp/middle-pkg" "$tmp/unreachable"
sed -i '/^dependencies:/,$d' "$tmp/unreachable/manifest.yaml"
reject_reader unreachable
printf '%s\n' 'CUE offline association readback: correct owner through a re-export, unknown leaf adjacency, wrong owner and absent edge refused.'
