#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
source=cue-native/testdata/any-template/model.yaml
publication=cue-native/testdata/package/publication.cue
model=cue-native/registry.cue
importer=cue-native/import-v2.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/source" "$tmp/consumer"
cp "$source" "$tmp/source/model.yaml"
cat >"$tmp/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML

"$cue_bin" export "$model" "$importer" "$source" -l source: -e registry >"$tmp/imported.json"
"$cue_bin" export "$model" "$importer" "$source" -l source: -e resolvedRegistry >"$tmp/resolved.json"
"$cue_bin" import -p registry -l registry: "$tmp/imported.json" -o "$tmp/imported.cue"
"$cue_bin" export "$model" "$tmp/imported.cue" -e resolvedRegistry >"$tmp/roundtrip.json"
cmp "$tmp/resolved.json" "$tmp/roundtrip.json"

"$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    -r "$tmp/source" -o "$tmp/stock"
"$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    --cue-file "$tmp/imported.cue" --cue-file "$publication" -o "$tmp/native"
for lane in stock native; do
    "$cue_bin" export "$tmp/$lane/resolved.yaml" >"$tmp/$lane.json"
done

# Check the package's effective per-use rows, not catalog ordinal or numeric equality.
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://test.example/schemas/1.0.0
    registry_path: '$tmp/native'
YAML
{ printf 'file_format: definition/2\n'; sed -n '/^metrics:/,$p' "$source" | sed '/^        examples:/d'; } >"$tmp/consumer/model.yaml"
"$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    -r "$tmp/consumer" -o "$tmp/downstream"
"$cue_bin" export "$tmp/downstream/resolved.yaml" >"$tmp/downstream.json"
cue-native/read-provider.sh "$tmp/native" test.any >"$tmp/provider.cue"
"$cue_bin" export "$tmp/provider.cue" -e 'dependencyInputs.attributeProvider.attributes["test.any"]' >"$tmp/provider.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def load(name):
    return json.loads((root / (name + ".json")).read_text())
def typed(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False)
def attributes(package):
    return {row["key"]: row for row in (
        package["attribute_catalog"][i] for i in package["registry"]["attributes"]
    )}
def uses(package):
    return {row["key"]: row["examples"] for row in (
        package["attribute_catalog"][a["base"]] for a in package["registry"]["metrics"][0]["attributes"]
    )}
stock, native, downstream = map(load, ["stock", "native", "downstream"])
assert typed(attributes(native)) == typed(attributes(stock))
assert typed(uses(native)) == typed(uses(stock))
assert typed(uses(downstream)) == typed({
    k: attributes(native)[k]["examples"] for k in uses(native)
})
assert typed(attributes(native)["test.any"]["examples"]) == '["zero", 1, 2.0, true]'
assert attributes(native)["test.template.any"]["examples"] == [
    'test.template.any.my-custom-metadata-attribute=["zero", 1, 2.0, true]'
]
assert typed(uses(native)["test.any"]) == '[false, 0, 0.0, ""]'
assert typed(load("provider")["examples"]) == '["zero", 1, 2.0, true]'
PY

"$stock" --quiet registry stats --v2 -r "$tmp/source" >"$tmp/stock.txt"
"$native" --quiet registry stats --v2 --cue-file "$tmp/imported.cue" >"$tmp/native.txt"
cmp "$tmp/stock.txt" "$tmp/native.txt"

# Neither concrete maps nor explicit null can round-trip on the publication wire.
# Numeric-only mixed lists get coerced to doubles by the stock reader.
for invalid in '{x: 1}' null '[[1], ["a"]]' '[1, 2.0]' 9223372036854775808; do
    sed "s/\[\"zero\", 1, 2.0, true\]$/$invalid/" "$source" >"$tmp/invalid.yaml"
    if "$cue_bin" export "$model" "$importer" "$tmp/invalid.yaml" -l source: -e resolvedRegistry >"$tmp/out" 2>"$tmp/error"; then
        echo "Unrepresentable any example accepted: $invalid" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
    grep -F '.examples' "$tmp/error" >/dev/null
done
# Witness stock's lossy cases rather than assuming loader parity on them.
for pair in 'null|null' 'mixed|[1, 2.0]'; do
    name=${pair%|*}
    value=${pair#*|}
    sed "s/\[\"zero\", 1, 2.0, true\]$/$value/" "$source" >"$tmp/source/model.yaml"
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
        -r "$tmp/source" -o "$tmp/stock-$name"
    "$cue_bin" export "$tmp/stock-$name/resolved.yaml" >"$tmp/$name.json"
done
python3 - "$tmp" <<'PYTEST'
import json, sys
from pathlib import Path
def canonical_any(name):
    doc = json.loads((Path(sys.argv[1]) / (name + ".json")).read_text())
    return next(doc["attribute_catalog"][i] for i in doc["registry"]["attributes"]
                if doc["attribute_catalog"][i]["key"] == "test.any")
assert "examples" not in canonical_any("null")
assert json.dumps(canonical_any("mixed")["examples"]) == "[1.0, 2.0]"
PYTEST

# Absence itself is representable. Reference overrides cannot bypass the type.
sed '/examples: \["zero", 1, 2.0, true\]$/d' "$source" >"$tmp/absent.yaml"
"$cue_bin" export "$model" "$importer" "$tmp/absent.yaml" -l source: \
    -e 'resolvedRegistry.attributes.local["test.any"]' >"$tmp/absent.json"
python3 -c 'import json,sys; assert "examples" not in json.load(sys.stdin)' <"$tmp/absent.json"
sed 's/\[false, 0, 0.0, ""\]/[0, 0.0]/' "$source" >"$tmp/override.yaml"
if "$cue_bin" export "$model" "$importer" "$tmp/override.yaml" -l source: -e resolvedRegistry >"$tmp/out" 2>"$tmp/error"; then
    echo 'An unrepresentable example entered through a reference' >&2
    exit 1
fi
grep -F '.examples' "$tmp/error" >/dev/null
printf '%s\n' 'CUE any/templates: typed and ordered examples, checked omissions, package/stock consumer readback, and stats parity.'
