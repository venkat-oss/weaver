#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/entities
publication=cue-native/testdata/package/publication.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/registry"
cp "$fixture/model.yaml" "$tmp/registry/"
printf '# No overrides.\n' >"$tmp/config.toml"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
stock() { "$ref" --quiet --config "$tmp/config.toml" registry "$@"; }
native() { "$fork" --quiet --config "$tmp/config.toml" registry "$@"; }
oracle() {
    cue import -f -p registry -l actual: "$2" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$3" -o "$tmp/expected.cue"
    cue export "$1" "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
}
cue-native/import-v2.sh --signals "$fixture/model.yaml" >"$tmp/import.json"
cue export cue-native/registry.cue "$fixture/registry.cue" -e '{metrics: output, spans: spanOutput, events: eventOutput, entities: entityOutput, event_refinements: eventRefinementOutput}' >"$tmp/authored.json"
oracle cue-native/testdata/package/cli-parity.cue "$tmp/import.json" "$tmp/authored.json"
native check --v2 --skip-policies --cue-file "$fixture/registry.cue"
stock package --v2 --skip-policies -r "$tmp/registry" --resolved-registry-uri resolved.yaml -o "$tmp/stock"
native package --v2 --skip-policies --cue-file "$fixture/registry.cue" --cue-file "$publication" \
    --resolved-registry-uri resolved.yaml -o "$tmp/native"
oracle cue-native/testdata/package/cli-parity.cue "$tmp/native/manifest.yaml" "$tmp/stock/manifest.yaml"
oracle cue-native/testdata/scalars/package-oracle.cue "$tmp/native/resolved.yaml" "$tmp/stock/resolved.yaml"

stock stats --v2 -r "$tmp/registry" >"$tmp/stock.txt"
native stats --v2 --cue-file "$fixture/registry.cue" >"$tmp/native.txt"
diff -u "$tmp/stock.txt" "$tmp/native.txt"
stock stats --v2 -r "$tmp/registry" --format json >"$tmp/stock.json"
native stats --v2 --cue-file "$fixture/registry.cue" --format json >"$tmp/native.json"
oracle cue-native/testdata/stats-cli/oracle.cue "$tmp/native.json" "$tmp/stock.json"

cat >"$tmp/validate.cue" <<'CUE'
package registry
pkg: _
let events = {for e in pkg.refinements.events {(e.id): e}}
parity: true &
	(events["app.inherited"].entity_associations == [{type: "host"}]) &
	([for k, _ in events["app.cleared"] if k == "entity_associations" {k}] == []) &
	(events["app.replaced"].entity_associations == [{type: "service"}]) &
	(events["app.replaced"].brief == "Completion reported by a service.") &
	(pkg.attribute_catalog[events["app.cleared"].attributes[0].base].key == "service.name") &
	(events["app.cleared"].attributes[0].requirement_level == "required") &
	(pkg.registry.metrics[0].entity_associations == [{all_of: [{type: "host"}, {one_of: [{type: "service"}, {type: "host"}]}]}]) &
	(pkg.attribute_catalog[pkg.registry.entities[0].identity[0]].key == "host.id") &
	(pkg.attribute_catalog[pkg.registry.entities[0].description[0].base].key == "service.name")
CUE
for backend in stock native; do
    cue import -f -p registry -l pkg: "$tmp/$backend/resolved.yaml" -o "$tmp/package.cue"
    cue export "$tmp/validate.cue" "$tmp/package.cue" -e parity >/dev/null
done

# Import must preserve the absent and empty field distinction up to the
# refinement resolver, not merely produce an acceptable public schema.
cue import -f -p registry -l source: "$fixture/model.yaml" -o "$tmp/source.cue"
cue export cue-native/registry.cue cue-native/import-v2.cue "$tmp/source.cue" -e registry >"$tmp/imported-input.json"
cue import -f -p registry -l registry: "$tmp/imported-input.json" -o "$tmp/imported-input.cue"
native package --v2 --skip-policies --cue-file "$tmp/imported-input.cue" \
    --cue-file "$publication" --resolved-registry-uri resolved.yaml -o "$tmp/imported"
oracle cue-native/testdata/scalars/package-oracle.cue "$tmp/imported/resolved.yaml" "$tmp/stock/resolved.yaml"

for invalid in unknown-entity unknown-parent duplicate-id missing-identity malformed-tree; do
    case $invalid in
        unknown-entity) sed 's/      - host$/      - missing/' "$fixture/model.yaml" ;;
        unknown-parent) sed 's/ref: app.completed/ref: missing.event/' "$fixture/model.yaml" ;;
        duplicate-id) sed 's/id: app.replaced/id: app.inherited/' "$fixture/model.yaml" ;;
        missing-identity) sed 's/ref: host.id/ref: missing.id/' "$fixture/model.yaml" ;;
        malformed-tree) sed 's/- service$/- {one_of: [], all_of: [host]}/' "$fixture/model.yaml" ;;
    esac >"$tmp/invalid.yaml"
    if cue-native/import-v2.sh --signals "$tmp/invalid.yaml" >"$tmp/out" 2>"$tmp/err"; then
        printf 'CUE accepted invalid entity input: %s\n' "$invalid" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
done
printf '%s\n' 'CUE entities: stock package and stats parity, local nested associations, inherit/clear/replace, and five refusals.'
