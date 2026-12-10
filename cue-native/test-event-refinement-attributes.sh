#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
model=cue-native/registry.cue
importer=cue-native/import-v2.cue
fixture=cue-native/testdata/event-refinement-attributes/model.yaml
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
stock_package "$tmp/source" "$tmp/stock"
cue-native/import-v2.sh --signals "$fixture" >"$tmp/import.json"
author "$fixture" "$tmp/authored.cue"
"$cue_bin" export "$model" "$importer" "$fixture" -l source: -e resolvedRegistry >"$tmp/model.json"
"$cue_bin" export "$model" "$tmp/authored.cue" -e resolvedRegistry >"$tmp/roundtrip.json"
cmp "$tmp/model.json" "$tmp/roundtrip.json"
native_package "$tmp/authored.cue" "$tmp/native"
"$cue_bin" import -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
"$cue_bin" export "$model" cue-native/materialized.cue "$tmp/authored.cue" -e materialized.event_refinements >"$tmp/view.json"

# Read the refinement from the CUE package with stock Weaver. Its
# offsets and attributes must be interpreted against the publication.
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
  - id: frontend.request
    ref: lab.request.implicit
    brief: Downstream.
  - id: frontend.published_group
    ref: lab.request.implicit
    attributes:
      - ref_group: lab.implicit
YAML
stock_package "$tmp/consumer" "$tmp/downstream"
"$cue_bin" export "$tmp/downstream/resolved.yaml" >"$tmp/downstream.json"

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / (name + ".json")).read_text())
model = read("model")
cond = {"conditionally_required": "when retrying"}
base = model["events"]["lab.request"]
refs = model["refinements"]["events"]
implicit = refs["lab.request.implicit"]
explicit = refs["lab.request.explicit"]["resolved"]
removed = refs["lab.request.remove"]["resolved"]
assert base["attributes"]["lab.route"]["requirement_level"] == cond
assert base["attributes"]["lab.route"]["note"] == "Parent note."
assert implicit["declaration"]["attributes"][0] == {"ref_group": "lab.implicit"}
assert "requirement_level" not in model["attribute_groups"]["lab.implicit"]["declaration"]["attributes"][0]
route = implicit["resolved"]["attributes"]["lab.route"]
assert route["requirement_level"] == cond and route["brief"] == "Refined route."
assert route["note"] == "Group note." and route["examples"] == ["parent"]
assert explicit["attributes"]["lab.route"]["requirement_level"] == "recommended"
assert set(removed["attributes"]) == {"lab.required"}
assert all(e["name"] == "lab.request" and e["requirement_level"] == "opt_in"
           for e in (implicit["resolved"], explicit, removed))
view = next(e for e in read("view") if e["id"] == "lab.request.implicit")
assert {row["key"]: row["requirement_level"] for row in view["attributes"]}["lab.route"] == cond
pkg = read("downstream")
dependent = next(e for e in pkg["refinements"]["events"] if e["id"] == "frontend.request")
attrs = {pkg["attribute_catalog"][a["base"]]["key"]: (pkg["attribute_catalog"][a["base"]], a["requirement_level"])
         for a in dependent["attributes"]}
assert attrs["lab.route"][1] == cond and attrs["lab.route"][0]["brief"] == "Refined route."
assert attrs["lab.extra"][0]["examples"] == [2**53, 2**53+1]
assert dependent["name"] == "lab.request"
# The published provider has a concrete default; the stock downstream
# overlay cannot reconstruct the original authored omission.
published_group = next(e for e in pkg["refinements"]["events"] if e["id"] == "frontend.published_group")
published_levels = {pkg["attribute_catalog"][a["base"]]["key"]: a["requirement_level"]
                    for a in published_group["attributes"]}
assert published_levels["lab.route"] == "recommended"
PY

for kind in required missing included; do
    case "$kind" in
        required) sed 's/unref: lab.route/unref: lab.required/' "$fixture" ;;
        missing) sed 's/unref: lab.route/unref: lab.missing/' "$fixture" ;;
        included) sed '/unref: lab.route/a\      - ref_group: lab.implicit' "$fixture" ;;
    esac >"$tmp/source/model.yaml"
    if stock_package "$tmp/source" "$tmp/stock-$kind" >"$tmp/stock.log" 2>&1; then
        echo "Stock accepted invalid event refinement ($kind)" >&2
        exit 1
    fi
    author "$tmp/source/model.yaml" "$tmp/invalid.cue"
    if native_package "$tmp/invalid.cue" "$tmp/native-$kind" >"$tmp/native.log" 2>&1; then
        echo "CUE accepted invalid event refinement ($kind)" >&2
        exit 1
    fi
    case "$kind" in
        required) pattern='required by the parent' ;;
        missing) pattern='is not inherited' ;;
        included) pattern='also included by a ref or ref_group' ;;
    esac
    if "$cue_bin" vet -c "$model" "$tmp/invalid.cue" >"$tmp/raw.log" 2>&1; then exit 1; fi
    grep -F "$pattern" "$tmp/raw.log" >/dev/null
    test ! -e "$tmp/stock-$kind/resolved.yaml"
    test ! -e "$tmp/native-$kind/resolved.yaml"
done
# Native event refinements deliberately do not accept a materialized
# external group, including members propagated through a local wrapper.
CUE="$cue_bin" cue-native/read-group-provider.sh "$tmp/native" lab.implicit >"$tmp/provider.cue"
cat >"$tmp/external.cue" <<'CUE'
package registry
publication: {schema_url: "https://consumer.example/schemas/1.0.0", stability: "stable"}
registry: {
    group_dependency: {schema_url: "https://test.example/schemas/1.0.0", group: "lab.implicit"}
    attribute_groups: "lab.wrapper": {visibility: "internal", attributes: [{ref_group: "lab.implicit"}]}
    events: "lab.external": {stability: "stable", brief: "Local event.", attributes: {}}
    event_refinements: "lab.external.refined": {ref: "lab.external", attributes: [{ref_group: "lab.implicit"}]}
}
CUE
sed 's/attributes: \[{ref_group: "lab.implicit"}\]}$/attributes: [{ref_group: "lab.wrapper"}]}/' "$tmp/external.cue" |
    sed '/attribute_groups:/s/ref_group: "lab.wrapper"/ref_group: "lab.implicit"/' >"$tmp/wrapped.cue"
for kind in external wrapped; do
    if "$cue_bin" vet -c "$model" "$tmp/$kind.cue" "$tmp/provider.cue" >"$tmp/raw.log" 2>&1; then
        echo "CUE accepted out-of-scope external group in event refinement ($kind)" >&2
        exit 1
    fi
    grep -E 'external group (attribute )?.*not supported' "$tmp/raw.log" >/dev/null
done
printf '%s\n' 'CUE event attributes: local omission versus explicit requirement, conditional removal, stock package and downstream parity.'
