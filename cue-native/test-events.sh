#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/events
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
cue export cue-native/registry.cue "$fixture/registry.cue" -e '{metrics: output, spans: spanOutput, events: eventOutput}' >"$tmp/authored.json"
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

mkdir "$tmp/consumer"
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://test.example/schemas/1.0.0
    registry_path: '$tmp/native'
YAML
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
event_refinements:
  - id: frontend.completed
    ref: app.completed
    brief: Completion event for the frontend.
YAML
stock package --v2 --skip-policies -r "$tmp/consumer" --resolved-registry-uri resolved.yaml -o "$tmp/consumed"
test "$(cue export "$tmp/consumed/resolved.yaml" -e 'refinements.events[0].name' --out text)" = app.completed
test "$(cue export "$tmp/consumed/resolved.yaml" -e 'attribute_catalog[refinements.events[0].attributes[0].base].examples' --out text)" = succeeded

for invalid in duplicate dangling association; do
    case $invalid in
        duplicate) sed 's/name: app.started/name: app.completed/' "$fixture/model.yaml" ;;
        dangling) sed 's/ref: app.status/ref: missing.status/' "$fixture/model.yaml" ;;
        association) sed '/brief: An operation completed./a\    entity_associations: [host]' "$fixture/model.yaml" ;;
    esac >"$tmp/invalid.yaml"
    if cue-native/import-v2.sh --signals "$tmp/invalid.yaml" >"$tmp/out" 2>"$tmp/err"; then
        printf 'CUE accepted invalid event input: %s\n' "$invalid" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
done
printf '%s\n' 'CUE events: author/import agreement, stock package and stats parity, inherited event consumption, and three refusals.'
