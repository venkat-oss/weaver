#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
root=cue-native/testdata/diamond/registry.cue
leaf=https://provider.example/schemas/1.0.0
left=https://left.example/schemas/1.0.0
right=https://right.example/schemas/1.0.0
top=https://top.example/schemas/1.0.0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/leaf" "$tmp/left" "$tmp/right" "$tmp/top" "$tmp/next"
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$leaf" = "$tmp/leaf-package"
"$left" = "$tmp/left-package"
"$right" = "$tmp/right-package"
TOML
stock() { "$ref" --quiet --config "$tmp/config.toml" registry "$@"; }
native() { "$fork" --quiet --config "$tmp/config.toml" registry "$@"; }
manifest() {
    cat >"$tmp/$1/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $2
stability: stable
YAML
}
package_stock() {
    stock package --v2 --skip-policies -r "$tmp/$1" --resolved-registry-uri resolved.yaml -o "$tmp/$2"
}
package_native() {
    output=$1
    shift
    native package --v2 --skip-policies --cue-file "$root" --cue-file "$tmp/publication.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/$output" "$@"
}
manifest leaf "$leaf"
cp cue-native/testdata/dependencies/provider.yaml "$tmp/leaf/model.yaml"
package_stock leaf leaf-package
manifest left "$left"
manifest right "$right"
for branch in left right; do
    cat >>"$tmp/$branch/manifest.yaml" <<YAML
dependencies:
  - schema_url: $leaf
    registry_path: '$tmp/leaf-package'
YAML
    cat >"$tmp/$branch/model.yaml" <<'YAML'
file_format: definition/2
imports:
  metrics:
    - demo.hits
YAML
    package_stock "$branch" "$branch-package"
done
manifest top "$top"
cat >>"$tmp/top/manifest.yaml" <<YAML
dependencies:
  - schema_url: $left
    registry_path: '$tmp/left-package'
  - schema_url: $right
    registry_path: '$tmp/right-package'
YAML
cp "$tmp/left/model.yaml" "$tmp/top/model.yaml"
package_stock top stock
cue-native/read-metric-provider.sh "$tmp/left-package" "$tmp/leaf-package" demo.hits >"$tmp/left.cue"
cue-native/read-metric-provider.sh --peer "$tmp/right-package" "$tmp/leaf-package" demo.hits >"$tmp/right.cue"
cat >"$tmp/publication.cue" <<CUE
package registry
publication: {schema_url: "$top", stability: "stable"}
CUE
native check --v2 --skip-policies --cue-file "$root" --cue-file "$tmp/left.cue" --cue-file "$tmp/right.cue"
package_native native --cue-file "$tmp/left.cue" --cue-file "$tmp/right.cue"
package_native reversed --cue-file "$tmp/right.cue" --cue-file "$tmp/left.cue"

for artifact in manifest resolved; do
    cmp "$tmp/native/$artifact.yaml" "$tmp/reversed/$artifact.yaml"
    cue import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$tmp/stock/$artifact.yaml" -o "$tmp/expected.cue"
    cue export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
stock stats --v2 -r "$tmp/top" >"$tmp/stock.txt"
native stats --v2 --cue-file "$root" --cue-file "$tmp/left.cue" --cue-file "$tmp/right.cue" >"$tmp/native.txt"
cmp "$tmp/stock.txt" "$tmp/native.txt"

cat >"$tmp/assert.cue" <<CUE
package registry
parity: true &
    (dependencyGraph == {"$top": ["$left", "$right"], "$left": ["$leaf"], "$right": ["$leaf"], "$leaf": []}) &
    (resolvedRegistry.dependency_symbols.metrics["demo.hits"] == {
        symbol: {kind: "metric", namespace: "base", id: "demo.hits"},
        encounters: [
            {via: "$left", original_owner: "$leaf"},
            {via: "$right", original_owner: "$leaf"},
        ],
        selected_owner: "$leaf",
    }) &
    (resolvedRegistry.metrics["demo.hits"].provenance.source ==
        resolvedRegistry.dependency_symbols.metrics["demo.hits"].selected_owner) &
    (len(materialized.metrics) == 1) &
    (materialized.metrics[0].name == "demo.hits") &
    (materialized.metrics[0].provenance.source == "$leaf") &
    (materialized.metrics[0].attributes[0].provenance.source == "$leaf")
CUE
cue export cue-native/registry.cue cue-native/package.cue cue-native/materialized.cue "$root" \
    "$tmp/left.cue" "$tmp/right.cue" "$tmp/publication.cue" "$tmp/assert.cue" -e parity >/dev/null

# Never confuse same schema identity with same spelling. Change only the
# right-hand signal's owner by defining the same metric locally on that branch.
printf 'file_format: definition/2\n' >"$tmp/right/model.yaml"
sed -n '/^metrics:/,$p' "$tmp/leaf/model.yaml" >>"$tmp/right/model.yaml"
package_stock right rival-package
sed -i "s|$tmp/right-package|$tmp/rival-package|g" "$tmp/config.toml" "$tmp/top/manifest.yaml"
if package_stock top stock-rival >"$tmp/stock-error" 2>&1; then
    printf '%s\n' 'Expected stock Weaver to reject a rival owner.' >&2
    exit 1
fi
test ! -e "$tmp/stock-rival/resolved.yaml"
grep -F demo.hits "$tmp/stock-error" >/dev/null
cue-native/read-metric-provider.sh --peer "$tmp/rival-package" "$tmp/leaf-package" demo.hits >"$tmp/rival.cue"

reject_native() {
    needle=$1
    shift
    if package_native refused --cue-file "$tmp/left.cue" "$@" >"$tmp/native-error" 2>&1; then
        printf '%s\n' "Expected CUE Weaver to reject: $needle" >&2
        exit 1
    fi
    if ! grep -F "$needle" "$tmp/native-error" >/dev/null; then
        cat "$tmp/native-error" >&2
        exit 1
    fi
    test ! -e "$tmp/refused"
}
reject_native _metricOwnersAgree --cue-file "$tmp/rival.cue"
sed 's/brief: *"Hits."/brief: "Changed without changing origin."/' "$tmp/right.cue" >"$tmp/disagrees.cue"
grep -F "Changed without changing origin." "$tmp/disagrees.cue" >/dev/null
reject_native _metricPayloadsAgree --cue-file "$tmp/disagrees.cue"
# These checks must be reachable from the canonical metric projection,
# not just from the package CLI's whole-module concrete vet.
reject_projection() {
    if cue export cue-native/registry.cue "$root" "$tmp/left.cue" "$1" \
        -e 'resolvedRegistry.metrics["demo.hits"]' >"$tmp/bad-model.json" 2>"$tmp/bad-model-error"; then
        printf 'Canonical metric projection accepted disagreement: %s\n' "$2" >&2
        exit 1
    fi
    grep -F "$2" "$tmp/bad-model-error" >/dev/null
}
reject_projection "$tmp/rival.cue" _metricOwnersAgree
reject_projection "$tmp/disagrees.cue" _metricPayloadsAgree
reject_native _importPinMatches

# A stale re-export is not evidence that the exact leaf package still
# exposes the metric under that name.
cp -R "$tmp/leaf-package" "$tmp/leaf-excluded"
sed -i '/^    brief: Hits\.$/a\    annotations: {dependency_resolution: {exclude: true}}' "$tmp/leaf-excluded/resolved.yaml"
grep -F 'annotations: {dependency_resolution: {exclude: true}}' "$tmp/leaf-excluded/resolved.yaml" >/dev/null
if cue-native/read-metric-provider.sh "$tmp/left-package" "$tmp/leaf-excluded" demo.hits >"$tmp/excluded.cue" 2>"$tmp/excluded-error"; then
    printf '%s\n' 'Expected the stale re-export of a hidden owner metric to be refused.' >&2
    exit 1
fi
test ! -s "$tmp/excluded.cue"
grep -F metricOriginChecks "$tmp/excluded-error" >/dev/null

printf '%s\n' 'CUE diamond metric: two direct edges, one original-owner metric, stock package/stats parity, fatal rival owner, and order-independent output.'
