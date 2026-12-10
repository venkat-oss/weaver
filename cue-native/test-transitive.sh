#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
root=cue-native/testdata/transitive/registry.cue
fixture=cue-native/testdata/dependencies
leaf=https://provider.example/schemas/1.0.0
middle=https://bridge.example/schemas/1.0.0
top=https://top.example/schemas/1.0.0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/leaf" "$tmp/middle" "$tmp/top" "$tmp/next"
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$leaf" = "$tmp/leaf-package"
"$middle" = "$tmp/middle-package"
TOML
stock() { "$ref" --quiet --config "$tmp/config.toml" registry "$@"; }
native() { "$fork" --quiet --config "$tmp/config.toml" registry "$@"; }
definitions() {
    cat >"$tmp/$1/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $2
stability: stable
YAML
    if [ "$#" -gt 2 ]; then
        cat >>"$tmp/$1/manifest.yaml" <<YAML
dependencies:
  - schema_url: $3
    registry_path: '$tmp/$4'
YAML
    fi
}
package_stock() {
    stock package --v2 --skip-policies -r "$tmp/$1" --resolved-registry-uri resolved.yaml -o "$tmp/$2"
}
definitions leaf "$leaf"
cp "$fixture/provider.yaml" "$tmp/leaf/model.yaml"
package_stock leaf leaf-package
definitions middle "$middle" "$leaf" leaf-package
cp "$fixture/consumer.yaml" "$tmp/middle/model.yaml"
package_stock middle middle-package
definitions top "$top" "$middle" middle-package
cat >"$tmp/top/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics:
    - root.hits
YAML
package_stock top stock
cue-native/read-metric-provider.sh "$tmp/middle-package" "$tmp/leaf-package" root.hits >"$tmp/import.cue"
cat >"$tmp/publication.cue" <<CUE
package registry
publication: {schema_url: "$top", stability: "stable"}
CUE
native check --v2 --skip-policies --cue-file "$root" --cue-file "$tmp/import.cue"
native package --v2 --skip-policies --cue-file "$root" --cue-file "$tmp/import.cue" \
    --cue-file "$tmp/publication.cue" --resolved-registry-uri resolved.yaml -o "$tmp/native"

for artifact in manifest resolved; do
    cue import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$tmp/stock/$artifact.yaml" -o "$tmp/expected.cue"
    cue export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
stock stats --v2 -r "$tmp/top" >"$tmp/stock.txt"
native stats --v2 --cue-file "$root" --cue-file "$tmp/import.cue" >"$tmp/native.txt"
cmp "$tmp/stock.txt" "$tmp/native.txt"

# Test the semantic identities and the two distinct dependency projections.
cat >"$tmp/assert.cue" <<CUE
package registry
pkg: _
man: _
let metric = pkg.registry.metrics[0]
let use = metric.attributes[0]
let attribute = pkg.attribute_catalog[use.base]
parity: true &
    (man.dependencies == [{schema_url: "$middle"}]) &
    (pkg.dependencies == ["$middle", "$leaf"]) &
    (pkg.dependencies[metric.provenance.source] == "$middle") &
    (pkg.dependencies[attribute.provenance.source] == "$leaf") &
    (attribute.key == "demo.scope") &
    (attribute.note == "Used by root.") &
    (use.requirement_level == "required")
CUE
cue import -p registry -l pkg: "$tmp/native/resolved.yaml" -o "$tmp/resolved.cue"
cue import -p registry -l man: "$tmp/native/manifest.yaml" -o "$tmp/manifest.cue"
cue export "$tmp/assert.cue" "$tmp/resolved.cue" "$tmp/manifest.cue" -e parity >/dev/null
cat >"$tmp/views.cue" <<CUE
package registry
parity: true &
    (dependencyGraph == {"$top": ["$middle"], "$middle": ["$leaf"], "$leaf": []}) &
    (materialized.metrics[0].provenance.source == "$middle") &
    (materialized.metrics[0].attributes[0].provenance.source == "$leaf")
CUE
cue export cue-native/registry.cue cue-native/package.cue cue-native/materialized.cue \
    "$root" "$tmp/import.cue" "$tmp/publication.cue" "$tmp/views.cue" -e parity >/dev/null

# Read the CUE result in stock through yet another dependent registry.
definitions next "https://downstream.example/schemas/1.0.0" "$top" native
cp "$tmp/top/model.yaml" "$tmp/next/model.yaml"
package_stock next consumed
cue import -p registry -l pkg: "$tmp/consumed/resolved.yaml" -o "$tmp/consumed.cue"
cat >"$tmp/assert-readback.cue" <<CUE
package registry
pkg: _
let metric = pkg.registry.metrics[0]
let use = metric.attributes[0]
let attribute = pkg.attribute_catalog[use.base]
parity: true &
    (pkg.dependencies[metric.provenance.source] == "$middle") &
    (pkg.dependencies[attribute.provenance.source] == "$leaf") &
    (attribute.key == "demo.scope") &
    (use.requirement_level == "required")
CUE
cue export "$tmp/assert-readback.cue" "$tmp/consumed.cue" -e parity >/dev/null

# A root-local declaration with the same key must not capture an already
# bound imported use. Compare the actual catalog rows addressed by both.
cat >"$tmp/same-key.cue" <<'CUE'
package registry
registry: attributes: "demo.scope": {
    type: "string"
    stability: "development"
    brief: "A different local scope."
    examples: "top"
}
CUE
native package --v2 --skip-policies --cue-file "$root" --cue-file "$tmp/import.cue" \
    --cue-file "$tmp/publication.cue" --cue-file "$tmp/same-key.cue" \
    --resolved-registry-uri resolved.yaml -o "$tmp/native-shadow"
cat >>"$tmp/top/model.yaml" <<'YAML'
attributes:
  - key: demo.scope
    type: string
    stability: development
    brief: A different local scope.
    examples: top
YAML
package_stock top stock-shadow
cue import -p registry -l actual: "$tmp/native-shadow/resolved.yaml" -o "$tmp/shadow-actual.cue"
cue import -p registry -l expected: "$tmp/stock-shadow/resolved.yaml" -o "$tmp/shadow-expected.cue"
cue export cue-native/testdata/scalars/package-oracle.cue "$tmp/shadow-actual.cue" "$tmp/shadow-expected.cue" -e parity >/dev/null

reject_reader() {
    if cue-native/read-metric-provider.sh "$@" >"$tmp/rejected.cue" 2>"$tmp/err"; then
        printf 'Expected metric reader refusal for %s\n' "$*" >&2
        exit 1
    fi
    test ! -s "$tmp/rejected.cue"
}
reject_reader "$tmp/middle-package" "$tmp/leaf-package" absent.metric
reject_reader "$tmp/middle-package" "$tmp/middle-package" root.hits
cp -R "$tmp/middle-package" "$tmp/wrong-edge"
sed -i 's|provider.example|unrelated.example|' "$tmp/wrong-edge/manifest.yaml"
reject_reader "$tmp/wrong-edge" "$tmp/leaf-package" root.hits
cp -R "$tmp/leaf-package" "$tmp/excluded"
sed -i '/^  examples: demo$/a\  annotations: {dependency_resolution: {exclude: true}}' "$tmp/excluded/resolved.yaml"
grep -F "annotations: {dependency_resolution: {exclude: true}}" "$tmp/excluded/resolved.yaml" >/dev/null
reject_reader "$tmp/middle-package" "$tmp/excluded" root.hits

reject_package() {
    if native package --v2 --skip-policies --cue-file "$root" --cue-file "$tmp/import.cue" \
        --cue-file "$tmp/publication.cue" --resolved-registry-uri resolved.yaml -o "$tmp/refused" "$@" >"$tmp/out" 2>"$tmp/err"; then
        printf 'Expected packaging to refuse %s\n' "$*" >&2
        exit 1
    fi
    test ! -e "$tmp/refused"
}
cat >"$tmp/local-use.cue" <<'CUE'
package registry
registry: metrics: "local.hits": {
    instrument: "counter"
    unit: "{request}"
    stability: "stable"
    brief: "Must not resolve a transitive leaf by name."
    attributes: "demo.scope": requirement_level: "required"
}
CUE
reject_package --cue-file "$tmp/local-use.cue"
sed 's/local.hits/root.hits/; /attributes:/d' "$tmp/local-use.cue" >"$tmp/conflict.cue"
reject_package --cue-file "$tmp/conflict.cue"

cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: forbidden_required_metric_attributes: "demo.scope": true
CUE
if native package --v2 --cue-file "$root" --cue-file "$tmp/import.cue" \
    --cue-file "$tmp/publication.cue" --cue-policy-file "$tmp/policy.cue" \
    --resolved-registry-uri resolved.yaml --diagnostic-format json --diagnostic-stdout -o "$tmp/policy-refused" >"$tmp/policy-log" 2>&1; then
    printf '%s\n' 'Imported required use was not checked by policy.' >&2
    exit 1
fi
test ! -e "$tmp/policy-refused"
grep -F forbidden_required_metric_attribute "$tmp/policy-log" >/dev/null
grep -F demo.scope "$tmp/policy-log" >/dev/null

# Only the dependency-neutral model is needed for inspection.
cue export cue-native/registry.cue "$root" "$tmp/import.cue" -e resolvedRegistry.dependencies >"$tmp/unpublished.json"
python3 - "$tmp/unpublished.json" "$middle" "$leaf" <<'PYTHON'
import json
import sys
p, mid, leaf = sys.argv[1:]
with open(p) as f:
    graph = json.load(f)
assert graph == {"direct": [mid], "closure": sorted([mid, leaf]), "observed": {mid: [leaf], leaf: []}}
PYTHON

cat >"$tmp/published-cycle.cue" <<CUE
package registry
publication: {schema_url: "${middle%/*}/1.1.0", stability: "stable"}
CUE
if cue export cue-native/registry.cue "$root" "$tmp/import.cue" "$tmp/published-cycle.cue" -e resolvedRegistry.dependencies >"$tmp/cycle-out" 2>"$tmp/cycle-err"; then
    printf 'Canonical pinned resolver unexpectedly bypassed the kernel root-family check.\n' >&2
    exit 1
fi
grep -F 'dependency closure includes root family' "$tmp/cycle-err" >/dev/null

# Do not publish a version-selected graph with the first lane's unchanged
# payload if two supported encounters resolve to different release pins.
cat >"$tmp/superseded-branch.cue" <<CUE
package registry
registry: metric_import: peer_schema_url: "${middle%/*}/1.1.0"
dependencyInputs: metricPeer: {
    schema_url: "${middle%/*}/1.1.0"
    for k, v in dependencyInputs.metricProvider
    if k != "schema_url" && k != "origin_schema_url" {(k): v}
}
CUE
if cue export cue-native/registry.cue "$root" "$tmp/import.cue" "$tmp/superseded-branch.cue" \
    -e resolvedRegistry.dependencies >"$tmp/superseded-out" 2>"$tmp/superseded-err"; then
    printf 'Canonical pinned resolver accepted a superseded payload without an upgrade mapping.\n' >&2
    exit 1
fi
grep -F 'supersedes an owner without a qualified payload mapping' "$tmp/superseded-err" >/dev/null

printf '%s\n' 'CUE transitive metric: stock package parity, direct edges separate from closure, distinct owners, stock re-import, and seven refusals.'
