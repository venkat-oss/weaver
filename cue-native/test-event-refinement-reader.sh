#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue_bin=${CUE:-cue}
reader=cue-native/read-event-refinement.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
owner=https://reader.example/owner/1.0.0
provider=https://reader.example/provider/1.0.0
consumer=https://reader.example/consumer/1.0.0
manifest() {
    mkdir "$tmp/$1"
    printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$2" >"$tmp/$1/manifest.yaml"
}
package() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
        -r "$tmp/$1" -o "$tmp/$2" >"$tmp/stock.log" 2>&1 || { cat "$tmp/stock.log" >&2; return 1; }
}
manifest owner "$owner"
manifest local https://reader.example/local/1.0.0
manifest provider "$provider"
manifest consumer "$consumer"
cat >"$tmp/owner/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.external
    type: string
    brief: External.
    stability: stable
YAML
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$owner" = "$tmp/owner-pkg"
"$provider" = "$tmp/provider-pkg"
TOML
package owner owner-pkg
cat >>"$tmp/provider/manifest.yaml" <<YAML
dependencies:
  - schema_url: $owner
    registry_path: '$tmp/owner-pkg'
YAML
cp cue-native/testdata/event-refinement-reader/provider.yaml "$tmp/provider/model.yaml"
cat >"$tmp/provider/foreign.yaml" <<'YAML'
file_format: definition/2
events:
  - name: lab.foreign
    brief: Foreign attribute owner.
    stability: stable
    attributes:
      - ref: lab.external
        requirement_level: opt_in
event_refinements:
  - id: lab.foreign.selected
    ref: lab.foreign
YAML
cp "$tmp/provider/model.yaml" "$tmp/local/model.yaml"
package local local-pkg
CUE="$cue_bin" "$reader" "$tmp/local-pkg" lab.event.selected >"$tmp/local.json"
package provider provider-pkg
for event in event omitted explicit foreign; do
    CUE="$cue_bin" "$reader" "$tmp/provider-pkg" "lab.$event.selected" >"$tmp/$event.json"
done
# Verify the exact ID is actually usable by a stock downstream consumer.
cat >>"$tmp/consumer/manifest.yaml" <<YAML
dependencies:
  - schema_url: $provider
    registry_path: '$tmp/provider-pkg'
YAML
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
event_refinements:
  - id: lab.downstream
    ref: lab.event.selected
YAML
package consumer consumer-pkg
"$cue_bin" export "$tmp/consumer-pkg/resolved.yaml" >"$tmp/consumer.json"
"$cue_bin" export "$tmp/provider-pkg/manifest.yaml" >"$tmp/manifest.json"
"$cue_bin" export "$tmp/provider-pkg/resolved.yaml" >"$tmp/resolved.json"
python3 - "$tmp" "$provider" "$owner" <<'PY'
import copy
import json
import sys
from pathlib import Path

root, provider, owner = Path(sys.argv[1]), *sys.argv[2:]
def read(name):
    return json.loads((root / (name + ".json")).read_text())
def snapshot(name):
    return read(name)["dependencyInputs"]["eventRefinementSnapshot"]

event = snapshot("event")
assert (event["schema_url"], event["signal_source"], event["id"]) == (
    provider, provider, "lab.event.selected"
)
assert event["dependencies"] == [owner]
local = snapshot("local")
assert local["dependencies"] == []
assert local["signal_source"] == local["schema_url"] == "https://reader.example/local/1.0.0"
assert local["resolved"]["attributes"]["lab.a"]["provenance"]["source"] == local["schema_url"]
assert event["resolved"]["name"] == "lab.event"
assert event["resolved"]["note"] == "Named refinement."
assert event["explicit_requirement"] == {"requirement_level": "opt_in"}
assert event["resolved"]["requirement_level"] == "opt_in"
assert event["binding_order"] == ["lab.a", "lab.b"]
attrs = event["resolved"]["attributes"]
assert attrs["lab.a"]["note"] == "Refined binding."
assert attrs["lab.a"]["requirement_level"] == {"conditionally_required": "when active"}
assert attrs["lab.b"]["examples"] == [2**53, 2**53+1]
assert "note" not in attrs["lab.b"]
assert {row["provenance"]["source"] for row in attrs.values()} == {provider}
assert snapshot("omitted")["explicit_requirement"] == {}
assert snapshot("omitted")["resolved"]["requirement_level"] == "recommended"
assert snapshot("omitted")["binding_order"] == []
assert snapshot("explicit")["explicit_requirement"] == {"requirement_level": "recommended"}
assert snapshot("explicit")["resolved"]["requirement_level"] == "recommended"
assert snapshot("omitted")["resolved"]["attributes"] == {}
foreign = snapshot("foreign")
assert foreign["signal_source"] == provider
assert foreign["resolved"]["attributes"]["lab.external"]["provenance"]["source"] == owner
stock = read("consumer")
child, = stock["refinements"]["events"]
assert (child["id"], child["name"], child["note"], child["requirement_level"]) == (
    "lab.downstream", "lab.event", "Named refinement.", "opt_in"
)
stock_attrs = {stock["attribute_catalog"][ref["base"]]["key"]:
               (stock["attribute_catalog"][ref["base"]], ref["requirement_level"])
               for ref in child["attributes"]}
assert set(stock_attrs) == set(attrs)
for name, (row, requirement) in stock_attrs.items():
    assert requirement == attrs[name]["requirement_level"]
    assert row.get("note") == attrs[name].get("note")
    assert row.get("examples") == attrs[name].get("examples")
    assert stock["dependencies"][row["provenance"]["source"]] == attrs[name]["provenance"]["source"]

manifest, package = read("manifest"), read("resolved")
for case in ("duplicate", "refinements_not_list", "duplicate_binding", "missing_offset", "invalid_offset",
             "owner_index", "empty_provenance", "missing_url", "wrong_url",
             "missing_dependency", "bad_dependency_shape", "wrong_format", "annotations", "entities"):
    resolved = copy.deepcopy(package)
    row = next(row for row in resolved["refinements"]["events"] if row["id"] == event["id"])
    slot = row["attributes"][0]["base"]
    if case == "duplicate":
        resolved["refinements"]["events"].append(row)
    if case == "refinements_not_list":
        resolved["refinements"]["events"] = {"selected": row}
    if case == "duplicate_binding":
        row["attributes"].append(row["attributes"][0])
    if case == "missing_offset":
        del row["attributes"][0]["base"]
    if case == "invalid_offset":
        row["attributes"][0]["base"] = len(resolved["attribute_catalog"])
    if case == "owner_index":
        resolved["attribute_catalog"][slot]["provenance"] = {"source": 1}
    if case == "empty_provenance":
        row["provenance"] = {}
    if case == "missing_url":
        del resolved["schema_url"]
    if case == "wrong_url":
        resolved["schema_url"] = owner
    if case == "missing_dependency":
        del resolved["dependencies"]
    if case == "bad_dependency_shape":
        resolved["dependencies"] = {"owner": owner}
    if case == "wrong_format":
        resolved["file_format"] = "resolved/1.0"
    if case == "annotations":
        row["annotations"] = {"unrecognized": "metadata"}
    if case == "entities":
        row["entity_associations"] = [{"type": "lab.host"}]
    candidate = root / case
    candidate.mkdir()
    (candidate / "manifest.yaml").write_text(json.dumps(manifest))
    (candidate / "resolved.yaml").write_text(json.dumps(resolved))
PY
refuse() {
    if CUE="$cue_bin" "$reader" "$tmp/$1" "$2" >"$tmp/refused.json" 2>"$tmp/refused.log"; then
        printf 'Reader accepted unsupported package or lookup: %s %s\n' "$1" "$2" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.json"
}
refuse provider-pkg 'lab.event.s*'
refuse provider-pkg lab.event
refuse provider-pkg lab.event.missing
for case in duplicate refinements_not_list duplicate_binding missing_offset invalid_offset owner_index empty_provenance \
    missing_url wrong_url missing_dependency bad_dependency_shape wrong_format annotations entities; do
    refuse "$case" lab.event.selected
done
