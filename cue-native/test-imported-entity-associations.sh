#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
fixture=$PWD/crates/weaver_resolver/data/entity-assoc-imports
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
case $fork in /*) ;; *) fork=$PWD/$fork ;; esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
leaf=https://example.com/base/1.0.0
middle=https://example.com/middle/1.0.0
top=https://example.com/top-rebind/1.0.0
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$leaf" = "$fixture/base"
"$middle" = "$fixture/middle_assoc_export"
TOML
stock_package() {
    "$ref" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        -r "$fixture/$1" --resolved-registry-uri resolved.yaml -o "$tmp/$2"
}
native_package() {
    output=$1
    shift
    "$fork" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
        -o "$tmp/$output" "$@"
}
stock_package base base-pkg
stock_package middle_assoc_export middle-pkg
stock_package top_rebind/registry stock

cat >"$tmp/top.cue" <<CUE
package registry

publication: {
    schema_url: "$top"
}
registry: {
    attributes: "top.host.uid": {
        type: "string"
        stability: "stable"
        brief: "Host identifier, defined independently in top_rebind."
        examples: ["xyz789"]
    }
    entities: host: {
        stability: "stable"
        brief: "A host, defined independently in top_rebind."
        requirement_level: "recommended"
        identity: ["top.host.uid"]
        description: {}
    }
    metric_import: {schema_url: "$middle", leaf_schema_url: "$leaf", name: "middle.request.count"}
}
CUE
# Use precisely the stock folded scalar, including its trailing newline.
"$cue" import -f -p registry -l manifest: "$fixture/top_rebind/registry/manifest.yaml" -o "$tmp/fixture-manifest.cue"
cat >"$tmp/pub.cue" <<CUE
package registry
publication: {
    description: manifest.description
    stability: *"development" | "stable"
}
CUE
cue-native/read-metric-provider.sh "$tmp/middle-pkg" "$tmp/base-pkg" middle.request.count >"$tmp/binding.cue"
"$fork" --quiet registry check --v2 --skip-policies --cue-file "$tmp/top.cue" --cue-file "$tmp/binding.cue"
native_package native --cue-file "$tmp/top.cue" --cue-file "$tmp/binding.cue" \
    --cue-file "$tmp/pub.cue" --cue-file "$tmp/fixture-manifest.cue"
for artifact in resolved manifest; do
    "$cue" import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$tmp/stock/$artifact.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
"$cue" import -f -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue" import -f -p registry -l expected: "$fixture/top_rebind/expected-schema.yaml" -o "$tmp/expected.cue"
"$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
cat >"$tmp/assert.cue" <<CUE
package registry

let m = materialized.metrics[0]
let leaf = m.entity_associations[0]
let bound = resolvedRegistry.external_entities[leaf.provenance.source][leaf.type]
parity: true &
    (m.provenance.source == "$middle") &
    (leaf.provenance.source == "$leaf") &
    (leaf.type == "host") &
    (bound.identity[0].key == "host.id") &
    (resolvedRegistry.entities.host.identity[0].key == "top.host.uid") &
    (resolvedRegistry.dependencies.direct == ["$middle"]) &
    (resolvedRegistry.dependencies.observed["$middle"] == ["$leaf"]) &
    (materialized.entities[0].identity[0].key == "top.host.uid") &
    (len(materialized.entities) == 1)
CUE
"$cue" export cue-native/registry.cue cue-native/materialized.cue "$tmp/top.cue" "$tmp/binding.cue" "$tmp/assert.cue" -e parity >/dev/null

# The exact owner must export this entity; the unrelated root host is no fallback.
cp -R "$tmp/base-pkg" "$tmp/missing"
awk '
    /^  entities:/ && !done {print "  entities: []"; skip = 1; done = 1; next}
    /^refinements:/ {skip = 0}
    !skip
' "$tmp/base-pkg/resolved.yaml" >"$tmp/missing/resolved.yaml"
"$cue" import -f -p registry -l missing: "$tmp/missing/resolved.yaml" -o "$tmp/missing.cue"
test "$("$cue" export "$tmp/missing.cue" -e 'len(missing.registry.entities)')" = 0
if cue-native/read-metric-provider.sh "$tmp/middle-pkg" "$tmp/missing" middle.request.count >"$tmp/dangling.cue" 2>"$tmp/dangling.log"; then
    echo 'Reader accepted a missing original entity' >&2
    exit 1
fi
test ! -s "$tmp/dangling.cue"
grep -F "conflicting values 0 and 1" "$tmp/dangling.log" >/dev/null

# Exercise both owners inside one expression: middle owns service, base
# owns host. The stock middle fixture carries both inside a nested all_of.
sed 's|middle_assoc_export"|middle/registry"|' "$tmp/config.toml" >"$tmp/nested.toml"
"$ref" --quiet --config "$tmp/nested.toml" registry package --v2 --skip-policies \
    -r "$fixture/middle/registry" --resolved-registry-uri resolved.yaml -o "$tmp/nested-middle"
"$ref" --quiet --config "$tmp/nested.toml" registry package --v2 --skip-policies \
    -r "$fixture/top_rebind/registry" --resolved-registry-uri resolved.yaml -o "$tmp/nested-stock"
cue-native/read-metric-provider.sh "$tmp/nested-middle" "$tmp/base-pkg" middle.request.count >"$tmp/nested.cue"
native_package nested-native --cue-file "$tmp/top.cue" --cue-file "$tmp/nested.cue" \
    --cue-file "$tmp/pub.cue" --cue-file "$tmp/fixture-manifest.cue"
"$cue" import -f -p registry -l actual: "$tmp/nested-native/resolved.yaml" -o "$tmp/actual.cue"
"$cue" import -f -p registry -l expected: "$tmp/nested-stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
cat >"$tmp/nested-assert.cue" <<CUE
package registry
let leaves = materialized.metrics[0].entity_associations[0].all_of
nestedParity: true &
    ([for leaf in leaves {leaf.provenance.source}] == ["$middle", "$leaf"]) &
    ([for leaf in leaves {resolvedRegistry.external_entities[leaf.provenance.source][leaf.type].identity[0].key}] == ["service.name", "host.id"])
CUE
"$cue" export cue-native/registry.cue cue-native/materialized.cue "$tmp/top.cue" "$tmp/nested.cue" "$tmp/nested-assert.cue" -e nestedParity >/dev/null

# Importing that already-bound reference is not permission to author a
# new root association to service; the provider entity was not imported.
cat >"$tmp/new-reference.cue" <<'CUE'
package registry
registry: metrics: "top.new.count": {
    instrument: "counter"
    unit: "{request}"
    brief: "New root metric."
    stability: "stable"
    attributes: {}
    entity_associations: ["service"]
}
CUE
if native_package refused --cue-file "$tmp/top.cue" --cue-file "$tmp/nested.cue" \
    --cue-file "$tmp/pub.cue" --cue-file "$tmp/fixture-manifest.cue" \
    --cue-file "$tmp/new-reference.cue" >"$tmp/refused.log" 2>&1; then
    echo 'Root used a provider entity without importing it' >&2
    exit 1
fi
grep -F _exists "$tmp/refused.log" >/dev/null
test ! -e "$tmp/refused"

printf '%s\n' 'CUE pinned import: stock package parity, correct metric and entity owners, and no fallback to a same-named local host.'
