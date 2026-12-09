#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/spans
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

# Use stock Weaver as a consumer, not just an oracle: the inherited attribute
# and its span-specific sampling bit must survive dependency loading.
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
span_refinements:
  - id: frontend.request
    ref: http.example
    brief: HTTP span for the frontend.
YAML
stock package --v2 --skip-policies -r "$tmp/consumer" --resolved-registry-uri resolved.yaml -o "$tmp/consumed"
cat >"$tmp/inherited.cue" <<'CUE'
package registry
pkg: _
let span = pkg.refinements.spans[0]
parity: true &
    (span.kind == "server") &
    (span.name.note == "HTTP request.") &
    ([for k, _ in span.attributes[0] if k == "sampling_relevant" {k}] == []) &
    (span.attributes[1].sampling_relevant == false) &
    (span.attributes[2].sampling_relevant == true) &
    (pkg.attribute_catalog[span.attributes[2].base].key == "app.ratio")
CUE
cue import -f -p registry -l pkg: "$tmp/consumed/resolved.yaml" -o "$tmp/consumed.cue"
cue export "$tmp/inherited.cue" "$tmp/consumed.cue" -e parity >/dev/null

# An unresolved association must not disappear silently from authored CUE.
cat >"$tmp/unsupported.cue" <<'CUE'
package registry
registry: spans: "http.example": entity_associations: ["host"]
CUE
if native check --v2 --skip-policies --cue-file "$fixture/registry.cue" \
    --cue-file "$tmp/unsupported.cue" >"$tmp/out" 2>&1; then
    printf '%s\n' 'CUE accepted an unresolved span association' >&2
    exit 1
fi
grep -F entity_associations "$tmp/out" >/dev/null

# A span-only input is a usable registry; it does not need a placeholder metric.
cat >"$tmp/only.cue" <<'CUE'
package registry
registry: spans: "task.complete": {
    kind: "internal"
    name: note: "Task."
    stability: "stable"
    brief: "Complete a task."
}
CUE
native package --v2 --skip-policies --cue-file "$tmp/only.cue" --cue-file "$publication" \
    --resolved-registry-uri resolved.yaml -o "$tmp/span-only"
test "$(cue export "$tmp/span-only/resolved.yaml" -e 'len(registry.metrics)')" = 0
test "$(cue export "$tmp/span-only/resolved.yaml" -e 'registry.spans[0].type' --out text)" = task.complete

for invalid in kind template dangling duplicate; do
    case $invalid in
        kind) sed 's/kind: server/kind: invalid/' "$fixture/model.yaml" ;;
        template) sed 's/note: HTTP request./templates: ["{app.unbound}"]/' "$fixture/model.yaml" ;;
        dangling) sed '/^spans:/,$ s/ref: app.ratio/ref: unknown.ratio/' "$fixture/model.yaml" ;;
        duplicate) sed 's/type: internal.task/type: http.example/' "$fixture/model.yaml" ;;
    esac >"$tmp/invalid.yaml"
    if cue-native/import-v2.sh --signals "$tmp/invalid.yaml" >"$tmp/out" 2>"$tmp/err"; then
        printf 'CUE accepted invalid span input: %s\n' "$invalid" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
done
printf '%s\n' 'CUE spans: author/import agreement, stock package and stats parity, stock dependency consumption, span-only packaging, and five refusals.'
