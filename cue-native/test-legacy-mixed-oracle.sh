#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
fixture=cue-native/testdata/legacy-mixed-oracle
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '# No overrides.\n' >"$tmp/config.toml"
package() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --diagnostic-stdout -r "$1" \
        --resolved-registry-uri resolved.yaml -o "$2" >"$3"
}
for lane in mixed modern; do
    root="$tmp/$lane"
    mkdir -p "$root/source" "$root/consumer"
    cp "$fixture/modern.yaml" "$root/source/modern.yaml"
    case "$lane" in
        mixed) cp "$fixture/legacy.yaml" "$root/source/other.yaml" ;;
        modern) cp "$fixture/converted.yaml" "$root/source/other.yaml" ;;
    esac
    cat >"$root/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://mixed.example/schemas/1.0.0
YAML
    package "$root/source" "$root/published" "$root/publish-report.json"
    cat >"$root/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://mixed.example/schemas/1.0.0
    registry_path: '$root/published'
YAML
    cp "$fixture/consumer.yaml" "$root/consumer/model.yaml"
    package "$root/consumer" "$root/consumed" "$root/consume-report.json"
    for stage in published consumed; do
        for doc in manifest resolved; do
            "$cue_bin" export "$root/$stage/$doc.yaml" >"$root/$stage/$doc.json"
        done
    done
done

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
owner = "https://mixed.example/schemas/1.0.0"

def read(lane, path):
    return json.loads((root / lane / path).read_text())

def fallback(lane, stage):
    return [
        (entry["diagnostic"]["severity"], entry["error"]["MixedRegistryUsesV1Path"])
        for entry in read(lane, stage + "-report.json")
        if "MixedRegistryUsesV1Path" in entry["error"]
    ]

assert fallback("mixed", "publish") == [("Warning", {"schema_url": owner})]
assert not fallback("modern", "publish")
assert not fallback("mixed", "consume")
for stage in ("published", "consumed"):
    for artifact in ("manifest", "resolved"):
        path = f"{stage}/{artifact}.json"
        assert read("mixed", path) == read("modern", path), path

wire = read("mixed", "published/resolved.json")
assert wire["file_format"] == "resolved/2.0"
assert wire["schema_url"] == owner
catalog = wire["attribute_catalog"]
base = {catalog[index]["key"]: catalog[index] for index in wire["registry"]["attributes"]}
assert base["lab.old"]["examples"] == ["one", "two"]
assert not wire["registry"]["attribute_groups"]

def verify(data, metrics, inherited_owner=None):
    expectations = {
        "lab.legacy": ("lab.new", "opt_in", ["three", "four"]),
        "lab.modern": ("lab.old", "recommended", ["two", "one"]),
    }
    assert {metric["name"] for metric in metrics} == expectations.keys()
    for metric in metrics:
        name = metric["name"]
        key, requirement, examples = expectations[name]
        if name == "lab.legacy":
            assert "requirement_level" not in metric
        else:
            assert metric["requirement_level"] == "recommended"
        (binding,) = metric["attributes"]
        assert binding["requirement_level"] == requirement
        attribute = data["attribute_catalog"][binding["base"]]
        assert attribute["key"] == key
        assert attribute["examples"] == examples
        if inherited_owner is not None:
            assert data["dependencies"][attribute["provenance"]["source"]] == inherited_owner

verify(wire, wire["registry"]["metrics"])
consumer = read("mixed", "consumed/resolved.json")
assert not consumer["registry"]["metrics"]
refinements = consumer["refinements"]["metrics"]
assert {metric["id"] for metric in refinements} == {"lab.consumer.legacy", "lab.consumer.modern"}
verify(consumer, refinements, owner)
PY
printf '%s\n' 'Stock mixed registry: explicit fallback, scoped V2 conversion parity, and downstream presence/provenance.'
