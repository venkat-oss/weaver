#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
model=cue-native/registry.cue
importer=cue-native/import-v2.cue
fixture=cue-native/testdata/attribute-groups/model.yaml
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

package_stock() {
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$1" -o "$2"
}
package_native() {
    "$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
        --cue-file "$1" --cue-file "$publication" -o "$2"
}
import_registry() {
    "$cue_bin" vet -c "$model" "$importer" "$1" -l source:
    "$cue_bin" export "$model" "$importer" "$1" -l source: -e registry >"$tmp/authored.json"
    "$cue_bin" import -f -p registry -l registry: "$tmp/authored.json" -o "$2"
}
assert_packages_match() {
    "$cue_bin" import -f -p registry -l expected: "$1/resolved.yaml" -o "$tmp/expected.cue"
    "$cue_bin" import -f -p registry -l actual: "$2/resolved.yaml" -o "$tmp/actual.cue"
    "$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
}
import_registry "$fixture" "$tmp/authored.cue"
"$cue_bin" export "$model" "$importer" "$fixture" -l source: -e resolvedRegistry >"$tmp/model.json"
"$cue_bin" export "$model" "$tmp/authored.cue" -e resolvedRegistry >"$tmp/roundtrip.json"
cmp "$tmp/model.json" "$tmp/roundtrip.json"
package_stock "$tmp/source" "$tmp/stock"
package_native "$tmp/authored.cue" "$tmp/native"
assert_packages_match "$tmp/stock" "$tmp/native"
"$cue_bin" export "$model" cue-native/materialized.cue "$tmp/authored.cue" -e materialized.attribute_groups >"$tmp/groups.json"
"$stock" --quiet registry stats --v2 --format json -r "$tmp/source" >"$tmp/stock-stats.json"
"$native" --quiet registry stats --v2 --format json --cue-file "$tmp/authored.cue" >"$tmp/native-stats.json"

# Stock consumes a public group from an actual CUE package, not just local YAML.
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
  - name: downstream.requests
    instrument: counter
    unit: "{request}"
    brief: Downstream.
    stability: stable
    requirement_level: recommended
    attributes:
      - ref_group: lab.public
YAML
package_stock "$tmp/consumer" "$tmp/downstream"
"$cue_bin" export "$tmp/downstream/resolved.yaml" >"$tmp/downstream.json"
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
def load(name):
    return json.loads((root / (name + ".json")).read_text())
model = load("model")
all_groups = model["attribute_groups"]
assert set(all_groups) == {"lab.base", "lab.internal", "lab.public"}
assert all_groups["lab.internal"]["declaration"]["attributes"] == [{"ref_group": "lab.base"}]
assert all_groups["lab.internal"]["exclusions"] == []
assert model["metric_attribute_entries"]["lab.requests"][0] == {"ref_group": "lab.internal"}
assert model["attributes"]["local"]["lab.code"]["examples"] == ["base"]
metric_attr = model["metrics"]["lab.requests"]["attributes"]["lab.code"]
assert (metric_attr["note"], metric_attr["examples"], metric_attr["requirement_level"]) == (
    "Included.", ["override"], "required")
groups = load("groups")
assert [g["id"] for g in groups] == ["lab.base", "lab.public"]
assert groups[1]["attributes"][0]["note"] == "Group."
assert load("stock-stats") == load("native-stats")
assert load("native-stats")["registry"]["attribute_groups"]["common"]["count"] == 2
dep = load("downstream")
attr = dep["registry"]["metrics"][0]["attributes"][0]
assert attr["requirement_level"] == "required"
value = dep["attribute_catalog"][attr["base"]]
assert value["note"] == "Group." and value["examples"] == ["included"]
PY

# Exclusion travels across an internal wrapper even though the wrapper is not wire-visible.
sed '/  - id: lab.public/,/^metrics:/{ /^metrics:/!d; }' "$fixture" >"$tmp/control.yaml"
sed '/    brief: Base group./a\    annotations: {dependency_resolution: {exclude: true}}' \
    "$tmp/control.yaml" >"$tmp/source/model.yaml"
if package_stock "$tmp/source" "$tmp/refused-stock" >"$tmp/log" 2>&1; then exit 1; fi
grep -F "attribute_group 'lab.base' is marked as excluded" "$tmp/log" >/dev/null
grep -F "cannot be used by 'metric.lab.requests'" "$tmp/log" >/dev/null
"$cue_bin" export "$model" "$importer" "$tmp/source/model.yaml" -l source: -e registry >"$tmp/refused.json"
"$cue_bin" import -p registry -l registry: "$tmp/refused.json" -o "$tmp/refused.cue"
if package_native "$tmp/refused.cue" "$tmp/refused-native" >"$tmp/log" 2>&1; then exit 1; fi
grep -F 'lab.base cannot be used in metric.lab.requests' "$tmp/log" >/dev/null
test ! -e "$tmp/refused-native/resolved.yaml"
test ! -e "$tmp/refused-stock/resolved.yaml"

sed '/    brief: Metric./a\    annotations: {dependency_resolution: {exclude: true}}' \
    "$tmp/source/model.yaml" >"$tmp/allowed.yaml"
cp "$tmp/allowed.yaml" "$tmp/source/model.yaml"
import_registry "$tmp/allowed.yaml" "$tmp/allowed.cue"
package_stock "$tmp/source" "$tmp/allowed-stock"
package_native "$tmp/allowed.cue" "$tmp/allowed-native"
assert_packages_match "$tmp/allowed-stock" "$tmp/allowed-native"
test "$("$cue_bin" export "$model" "$tmp/allowed.cue" -e 'resolvedRegistry.attribute_groups["lab.internal"].exclusions[0]')" = '"lab.base"'

cp "$tmp/control.yaml" "$tmp/source/model.yaml"
import_registry "$tmp/control.yaml" "$tmp/control.cue"
package_stock "$tmp/source" "$tmp/control-stock"
package_native "$tmp/control.cue" "$tmp/control-native"
assert_packages_match "$tmp/control-stock" "$tmp/control-native"

for case_name in cycle missing collision duplicate-group dangling-attribute; do
    case $case_name in
        cycle)
            sed '0,/      - ref: lab.code/s//      - ref_group: lab.internal/; /        requirement_level: required/d; /        note: Included./d; /        examples: \[included\]/d' "$fixture"
            ;;
        missing) sed 's/ref_group: lab.base/ref_group: lab.unknown/' "$fixture" ;;
        collision) sed '/      - ref_group: lab.base/a\      - ref_group: lab.base' "$fixture" ;;
        duplicate-group) sed '/^metrics:/i\  - id: lab.internal\n    visibility: internal' "$fixture" ;;
        dangling-attribute) sed 's/ref: lab.code/ref: lab.unknown/' "$fixture" ;;
    esac >"$tmp/source/model.yaml"
    if "$cue_bin" vet -c "$model" "$importer" "$tmp/source/model.yaml" -l source: >"$tmp/log" 2>&1; then
        printf 'CUE accepted invalid attribute groups (%s)\n' "$case_name" >&2
        exit 1
    fi
    case $case_name in
        cycle) pattern='attribute group cycle or more than seven inclusion edges:' ;;
        missing) pattern='unresolved attribute group lab.unknown' ;;
        collision) pattern='duplicate attributes from included groups' ;;
        duplicate-group) pattern='UniqueItems' ;;
        dangling-attribute) pattern='unresolved attribute lab.unknown' ;;
    esac
    grep -F "$pattern" "$tmp/log" >/dev/null
done

# V1-only provenance metadata must not be accepted in authored V2 groups.
sed 's/note: Included\./note: ""/' "$fixture" >"$tmp/empty-note.yaml"
note='resolvedRegistry.metrics["lab.requests"].attributes["lab.code"].note'
test "$("$cue_bin" export "$model" "$importer" "$tmp/empty-note.yaml" -l source: -e "$note")" = '""'
for metadata in 'legacy_clear_binding_notes: {lab.code: true}' 'retain_legacy_catalog: true'; do
    sed "/  - id: lab.internal/a\\    $metadata" "$tmp/empty-note.yaml" >"$tmp/injected.yaml"
    if "$cue_bin" export "$model" "$importer" "$tmp/injected.yaml" -l source: -e resolvedRegistry \
        >"$tmp/injected.stdout" 2>"$tmp/injected.stderr"; then
        printf 'Authored V2 must not accept V1-only metadata: %s\n' "$metadata" >&2
        exit 1
    fi
    test ! -s "$tmp/injected.stdout"
    grep -F "authored V2 attribute groups reject ${metadata%%:*}" "$tmp/injected.stderr" >/dev/null
done
printf '%s\n' 'Authored V2 retains explicit empty notes and rejects internal V1 note and catalog metadata.'

# Local group packages also work without any signals. Exercise more than two
# edges; the staged expansion must not depend on recursion limits of CUE.
python3 - "$tmp/groups-only.yaml" <<'PYTEST'
import sys
from pathlib import Path
head = """file_format: definition/2
attributes:
  - key: lab.code
    type: int
    brief: Code.
    stability: stable
attribute_groups:
"""
groups = []
for i in range(5):
    attrs = f"ref_group: lab.level{i+1}" if i < 4 else "ref: lab.code"
    group = f"  - id: lab.level{i}\n    attributes:\n      - {attrs}\n"
    group += "    visibility: internal\n" if i else (
        "    visibility: public\n    brief: Top level.\n    stability: stable\n")
    groups.append(group)
Path(sys.argv[1]).write_text(head + "".join(groups))
PYTEST
cp "$tmp/groups-only.yaml" "$tmp/source/model.yaml"
import_registry "$tmp/groups-only.yaml" "$tmp/groups-only.cue"
package_stock "$tmp/source" "$tmp/groups-only-stock"
package_native "$tmp/groups-only.cue" "$tmp/groups-only-native"
assert_packages_match "$tmp/groups-only-stock" "$tmp/groups-only-native"
printf '%s\n' 'CUE attribute groups: declaration/expansion separation, stock package and consumer parity, exclusion provenance, and invalid graph refusal.'
