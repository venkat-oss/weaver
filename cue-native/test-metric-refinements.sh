#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
model=cue-native/registry.cue
importer=cue-native/import-v2.cue
fixture=cue-native/testdata/metric-refinements/model.yaml
publication=cue-native/testdata/package/publication.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/source" "$tmp/consumer"
cp "$fixture" "$tmp/source/model.yaml"
cat >"$tmp/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
stock_package() {
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$1" -o "$2"
}
native_package() {
    "$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
        --cue-file "$1" --cue-file "$publication" -o "$2"
}
author() {
    "$cue_bin" export "$model" "$importer" "$1" -l source: -e registry >"$tmp/authored.json"
    "$cue_bin" import -f -p registry -l registry: "$tmp/authored.json" -o "$2"
}
author "$fixture" "$tmp/authored.cue"
"$cue_bin" export "$model" "$importer" "$fixture" -l source: -e resolvedRegistry >"$tmp/model.json"
"$cue_bin" export "$model" "$tmp/authored.cue" -e resolvedRegistry >"$tmp/roundtrip.json"
cmp "$tmp/model.json" "$tmp/roundtrip.json"
stock_package "$tmp/source" "$tmp/stock"
native_package "$tmp/authored.cue" "$tmp/native"
"$cue_bin" import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -f -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
"$cue_bin" export "$model" cue-native/materialized.cue "$tmp/authored.cue" -e materialized.metric_refinements >"$tmp/refinements.json"

# A stock downstream refinement must inherit the CUE-published explicit
# refinement, not the original metric with the same wire name.
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://test.example/schemas/1.0.0
    registry_path: '$tmp/native'
YAML
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
metric_refinements:
  - id: test.consumer
    ref: test.refined
    brief: Downstream.
YAML
stock_package "$tmp/consumer" "$tmp/downstream"
"$cue_bin" export "$tmp/downstream/resolved.yaml" >"$tmp/downstream.json"
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
d = Path(sys.argv[1])
def load(name):
    return json.loads((d / (name + ".json")).read_text())
model = load("model")
assert model["metrics"]["test.count"]["attributes"]["test.tag"]["note"] == "Parent binding."
entry = model["refinements"]["metrics"]["test.refined"]
assert entry["sourceID"] == "metric.test.refined" and entry["parent"] == "test.count"
assert entry["declaration"]["attributes"][0] == {"unref": "test.drop"}
assert entry["explicit_requirement"] == {}
resolved = entry["resolved"]
assert resolved["name"] == "test.count" and resolved["stability"] == "development"
tags = resolved["attributes"]
assert set(tags) == {"test.extra", "test.locked", "test.numeric", "test.tag"}
tag = tags["test.tag"]
assert (tag["type"], tag["brief"], tag["note"], tag["examples"], tag["requirement_level"]) == (
    "string", "Group tag.", "Inline override.", ["parent"], "required")
assert tags["test.extra"]["examples"] == ["group"]
assert load("refinements")[0]["id"] == "test.refined"
dep = load("downstream")
ref = next(item for item in dep["refinements"]["metrics"] if item["id"] == "test.consumer")
assert ref["name"] == "test.count" and ref["note"] == "Refinement note."
assert "requirement_level" not in ref
rows = {dep["attribute_catalog"][a["base"]]["key"]: (dep["attribute_catalog"][a["base"]], a["requirement_level"])
        for a in ref["attributes"]}
assert set(rows) == set(tags)
assert rows["test.tag"][0]["examples"] == ["parent"] and rows["test.tag"][1] == "required"
assert rows["test.extra"][0]["examples"] == ["group"]
assert rows["test.locked"][0]["examples"] == [2**53, 2**53+1]
assert json.dumps(rows["test.numeric"][0]["examples"]) == '["zero", 0, 0.0, false]'
PY

# The group's overlay and unref are validated as a set, not an ordered replay.
for kind in group-first unref-first required missing duplicate; do
    case "$kind" in
        group-first)
            sed -e '/      - unref: test.drop/d' -e '/      - ref_group: test.attributes/a\      - unref: test.tag' \
                -e '/^metric_refinements:/,$ { /      - ref: test.tag/d; /        note: Inline override./d; }' "$fixture"
            ;;
        unref-first)
            sed -e 's/unref: test.drop/unref: test.tag/' \
                -e '/^metric_refinements:/,$ { /      - ref: test.tag/d; /        note: Inline override./d; }' "$fixture"
            ;;
        required)
            sed 's/unref: test.drop/unref: test.locked/' "$fixture"
            ;;
        missing)
            sed 's/unref: test.drop/unref: test.unknown/' "$fixture"
            ;;
        duplicate)
            sed '/      - unref: test.drop/a\      - unref: test.drop' "$fixture"
            ;;
    esac >"$tmp/source/model.yaml"
    if stock_package "$tmp/source" "$tmp/stock-$kind" >"$tmp/stock.log" 2>&1; then
        echo "Stock accepted invalid metric refinement ($kind)" >&2
        exit 1
    fi
    case "$kind" in
        group-first|unref-first) grep -F 'included by ref_group' "$tmp/stock.log" >/dev/null ;;
    esac
    author "$tmp/source/model.yaml" "$tmp/invalid.cue"
    if native_package "$tmp/invalid.cue" "$tmp/native-$kind" >"$tmp/native.log" 2>&1; then
        echo "CUE accepted invalid metric refinement ($kind)" >&2
        exit 1
    fi
    case "$kind" in
        group-first|unref-first) pattern='also included by a ref or ref_group' ;;
        required) pattern='required by the parent' ;;
        missing) pattern='is not inherited' ;;
        duplicate) pattern='duplicate unref' ;;
    esac
    # CLI diagnostics wrap by display width; compare the unwrapped CUE error.
    if "$cue_bin" vet -c "$model" "$tmp/invalid.cue" >"$tmp/raw.log" 2>&1; then exit 1; fi
    grep -F "$pattern" "$tmp/raw.log" >/dev/null
    test ! -e "$tmp/stock-$kind/resolved.yaml"
    test ! -e "$tmp/native-$kind/resolved.yaml"
done
printf '%s\n' 'CUE metric refinements: authored operations, inherited overlays, stock downstream readback, and invalid unref refusal.'
