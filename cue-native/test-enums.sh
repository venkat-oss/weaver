#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=$PWD/cue-native/testdata/enums
model=cue-native/registry.cue
importer=cue-native/import-v2.cue
pub=cue-native/testdata/package/publication.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/source"
cp "$fixture/model.yaml" "$tmp/source/"
cat >"$tmp/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML

"$cue_bin" vet -c "$model" "$importer" "$fixture/model.yaml" -l source:
"$cue_bin" export "$model" "$importer" "$fixture/model.yaml" -l source: -e resolvedRegistry >"$tmp/model.json"
"$cue_bin" export "$model" "$importer" "$fixture/model.yaml" -l source: -e registry >"$tmp/authored.json"
"$cue_bin" import -p registry -l registry: "$tmp/authored.json" -o "$tmp/from-export.cue"
"$cue_bin" export "$model" "$tmp/from-export.cue" -e resolvedRegistry >"$tmp/roundtrip.json"
cmp "$tmp/model.json" "$tmp/roundtrip.json"
"$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    -r "$tmp/source" -o "$tmp/stock"
"$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    --cue-file "$tmp/from-export.cue" --cue-file "$pub" -o "$tmp/native"
"$cue_bin" import -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" import -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null

cue-native/read-provider.sh "$tmp/native" app.outcome >"$tmp/provider.cue"
"$cue_bin" export "$tmp/provider.cue" -e 'dependencyInputs.attributeProvider' >"$tmp/provider.json"
python3 - "$tmp/authored.json" "$tmp/model.json" "$tmp/provider.json" <<'PY'
import json, sys
from pathlib import Path

authored, model, provider = [json.loads(Path(path).read_text()) for path in sys.argv[1:]]
source_members = authored["attributes"]["app.outcome"]["type"]["members"]
assert "value" not in source_members[0]
assert source_members[1]["value"] == "explicit"
explicit = model["explicit_enum_values"]["app.outcome"]
assert "implicit" not in explicit
assert explicit["explicit"] == "explicit"
assert explicit["false_flag"] is False
assert type(explicit["zero_count"]) is int
definition = model["attributes"]["local"]["app.outcome"]
assert provider["attributes"]["app.outcome"] == definition
members = definition["type"]["members"]
assert [x["id"] for x in members] == [x["id"] for x in source_members]
assert members[0]["value"] == "implicit"
assert members[2]["value"] is False
assert type(members[3]["value"]) is int and members[3]["value"] == 0
assert [x["value"] for x in members[4:6]] == [2**53, 2**53+1]
assert members[5]["deprecated"] == {"reason":"obsoleted", "note":"Kept only for compatibility."}
assert members[6]["value"] == 0.625
assert model["metrics"]["app.requests"]["attributes"]["app.outcome"]["examples"] == ["additional"]
PY
"$stock" --quiet registry stats --v2 -r "$tmp/source" >"$tmp/stock.txt"
"$native" --quiet registry stats --v2 --cue-file "$tmp/from-export.cue" >"$tmp/native.txt"
cmp "$tmp/stock.txt" "$tmp/native.txt"
grep -F 'enum(card:007): 1' "$tmp/native.txt" >/dev/null

# The stock binary must also accept the CUE publication as a dependency.
mkdir "$tmp/consumer"
cp "$fixture/model.yaml" "$tmp/consumer/model.yaml"
sed -i '/^attributes:/,/^metrics:/{ /^metrics:/!d; }' "$tmp/consumer/model.yaml"
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://test.example/schemas/1.0.0
    registry_path: '$tmp/native'
YAML
"$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    -r "$tmp/consumer" -o "$tmp/downstream"
test "$("$cue_bin" export "$tmp/downstream/resolved.yaml" \
    -e 'attribute_catalog[registry.metrics[0].attributes[0].base].type.members[5].value')" = 9007199254740993

# Effective-value collisions are policy concerns, not alterations of the data.
sed 's/value: explicit/value: implicit/' "$fixture/model.yaml" >"$tmp/source/model.yaml"
"$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    -r "$tmp/source" -o "$tmp/stock-collision"
"$cue_bin" export "$model" "$importer" "$tmp/source/model.yaml" -l source: -e registry >"$tmp/collision.json"
"$cue_bin" import -p registry -l registry: "$tmp/collision.json" -o "$tmp/collision.cue"
"$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    --cue-file "$tmp/collision.cue" --cue-file "$pub" -o "$tmp/native-collision"
"$cue_bin" import -f -p registry -l actual: "$tmp/native-collision/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" import -f -p registry -l expected: "$tmp/stock-collision/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null

for invalid in duplicate-id object-value int-overflow nested-example; do
    case $invalid in
        duplicate-id) sed 's/id: explicit/id: implicit/' "$fixture/model.yaml" ;;
        object-value) sed 's/value: explicit/value: {other: explicit}/' "$fixture/model.yaml" ;;
        int-overflow) sed 's/value: 0.625/value: 9223372036854775808/' "$fixture/model.yaml" ;;
        nested-example) sed 's/examples: \["additional"\]/examples: [["additional"]]/' "$fixture/model.yaml" ;;
    esac >"$tmp/invalid.yaml"
    if cue-native/import-v2.sh "$tmp/invalid.yaml" >"$tmp/out" 2>"$tmp/error"; then
        echo "Invalid enum accepted: $invalid" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
done

# JSON numeric overflow must not enter the model. YAML's plain scalar
# classifier may interpret an overflowing exponent token as a string.
sed 's/0.625/1e309/' "$tmp/authored.json" >"$tmp/out-of-range.json"
"$cue_bin" import -p registry -l registry: "$tmp/out-of-range.json" -o "$tmp/out-of-range.cue"
if "$cue_bin" vet -c "$model" "$tmp/out-of-range.cue" >"$tmp/out" 2>"$tmp/error"; then
    echo 'Out-of-range enum number accepted' >&2
    exit 1
fi
printf '%s\n' 'CUE enums: source presence, effective defaults, exact integer values, canonical provider readback, and stock package/stats parity.'
