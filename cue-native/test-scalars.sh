#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/scalars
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
cue export cue-native/registry.cue "$fixture/registry.cue" -e output >"$tmp/native.json"
cue-native/import-v2.sh "$fixture/model.yaml" >"$tmp/imported.json"
cue import -f -p registry -l actual: "$tmp/native.json" -o "$tmp/actual.cue"
cue import -f -p registry -l expected: "$tmp/imported.json" -o "$tmp/expected.cue"
cue export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
"$ref" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies -r "$tmp/registry" \
    --resolved-registry-uri resolved.yaml -o "$tmp/reference"
"$fork" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    --cue-file "$fixture/registry.cue" --cue-file "$publication" \
    --resolved-registry-uri resolved.yaml -o "$tmp/native"
for artifact in manifest resolved; do
    cue import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$tmp/reference/$artifact.yaml" -o "$tmp/expected.cue"
    oracle=cue-native/testdata/package/cli-parity.cue
    if [ "$artifact" = resolved ]; then oracle="$fixture/package-oracle.cue"; fi
    cue export "$oracle" "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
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
metrics:
  - name: demo.duration
    instrument: histogram
    stability: stable
    unit: s
    brief: Demo duration.
    requirement_level: recommended
    attributes:
      - ref: app.cached
        requirement_level: required
      - ref: app.ratio
        requirement_level: required
YAML
"$ref" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies -r "$tmp/consumer" \
    --resolved-registry-uri resolved.yaml -o "$tmp/consumed" >"$tmp/consumer.log"
test "$(cue export "$tmp/consumed/resolved.yaml" -e 'attribute_catalog[registry.metrics[0].attributes[0].base].type' --out text)" = boolean
test "$(cue export "$tmp/consumed/resolved.yaml" -e 'attribute_catalog[registry.metrics[0].attributes[1].base].type' --out text)" = double
"$ref" --quiet --config "$tmp/config.toml" registry stats --v2 -r "$tmp/registry" >"$tmp/stock.txt"
"$fork" --quiet --config "$tmp/config.toml" registry stats --v2 --cue-file "$fixture/registry.cue" >"$tmp/native.txt"
diff -u "$tmp/stock.txt" "$tmp/native.txt"
for invalid in boolean double int64 double_range; do
    case $invalid in
        boolean) sed 's/examples: \[true, false\]/examples: [1, 0]/' "$fixture/model.yaml" ;;
        double) sed 's/examples: 0.5/examples: true/' "$fixture/model.yaml" ;;
        double_range) sed 's/examples: 0.5/examples: 1e309/' "$fixture/model.yaml" ;;
        int64) sed 's/, 9223372036854775807]/, 9223372036854775808]/' "$fixture/model.yaml" ;;
    esac >"$tmp/invalid.yaml"
    if cue-native/import-v2.sh "$tmp/invalid.yaml" >"$tmp/out" 2>"$tmp/err"; then
        printf 'CUE accepted invalid %s examples\n' "$invalid" >&2
        exit 1
    fi
    grep -F examples "$tmp/err" >/dev/null
    test ! -s "$tmp/out"
done
printf '%s\n' 'Scalar attributes: CUE example checks, stock packaging and text stats parity passed.'
