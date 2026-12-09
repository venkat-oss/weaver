#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src"
model=cue-native/testdata/entity-refinements/model.yaml
cp "$model" "$tmp/src/model.yaml"
url=https://example.com/entities/1.0.0
printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$url" >"$tmp/src/manifest.yaml"
stock_package() {
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$tmp/src" -o "$tmp/$1"
}
import_model() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/src/model.yaml" -l source: -e registry >"$tmp/model.json"
    "$cue_bin" import -f -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
    printf '\npublication: {schema_url: "%s", stability: "stable"}\n' "$url" >>"$tmp/model.cue"
}
native_package() {
    "$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml --cue-file "$tmp/model.cue" -o "$tmp/$1"
}
stock_package stock
import_model
native_package native
"$native" --quiet registry check --v2 --skip-policies --cue-file "$tmp/model.cue"
"$cue_bin" import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -f -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
"$cue_bin" export "$tmp/native/resolved.yaml" >"$tmp/wire.json"
"$cue_bin" export cue-native/registry.cue "$tmp/model.cue" -e resolvedRegistry >"$tmp/semantic.json"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
wire = json.loads((root / "wire.json").read_text())
model = json.loads((root / "semantic.json").read_text())
catalog = wire["attribute_catalog"]
base, = wire["registry"]["entities"]
refs = {ref["id"]: ref for ref in wire["refinements"]["entities"]}
edge = refs["lab.host.edge"]
assert edge["type"] == base["type"] == "lab.host"
assert edge["brief"] == "Edge host."
assert edge["requirement_level"] == base["requirement_level"] == "opt_in"
def identities(entity):
    return [catalog[index] for index in entity["identity"]]
before, after = identities(base), identities(edge)
assert [row["key"] for row in before] == [row["key"] for row in after] == ["lab.id", "lab.zone"]
assert before[0]["note"] == "Original identity note."
assert after[0]["note"] == "Refined identity note."
assert after[0]["examples"] == ["edge-1"]
assert before[1] == after[1]
old, = base["description"]
new, = edge["description"]
assert (catalog[old["base"]]["key"], old["requirement_level"]) == ("lab.description", "opt_in")
assert (catalog[new["base"]]["key"], new["requirement_level"]) == ("lab.edge", "required")
assert {m["name"]: m["entity_associations"] for m in wire["registry"]["metrics"]} == {
    "lab.base": [{"type": "lab.host"}],
    "lab.normalized": [{"type": "lab.host.edge"}],
}
assert model["refinements"]["entities"]["lab.host.edge"]["sourceID"] == "entity.lab.host.edge"
assert model["refinements"]["entities"]["lab.host.edge"]["parent"] == "lab.host"
PY

for variant in promote demote remove-identity missing-parent raw-association; do
    case $variant in
        promote) sed '/^      - ref: lab.id$/{N;s/lab.id\(\n        note: Refined identity note.\)/lab.description\1/;P;D;}' "$model" >"$tmp/src/model.yaml"; needle=lab.description ;;
        demote) sed 's/^      - ref: lab.edge$/      - ref: lab.zone/' "$model" >"$tmp/src/model.yaml"; needle=lab.zone ;;
        remove-identity) sed 's/unref: lab.description/unref: lab.zone/' "$model" >"$tmp/src/model.yaml"; needle=lab.zone ;;
        missing-parent) sed 's/ref: entity.lab.host$/ref: lab.missing/' "$model" >"$tmp/src/model.yaml"; needle=lab.missing ;;
        raw-association) sed 's/associations: \[lab.host.edge\]/associations: [entity.lab.host.edge]/' "$model" >"$tmp/src/model.yaml"; needle=entity.lab.host.edge ;;
    esac
    if stock_package "stock-$variant" >"$tmp/stock-error" 2>&1; then
        echo "Stock unexpectedly accepted $variant" >&2
        exit 1
    fi
    import_model
    if native_package "native-$variant" >"$tmp/native-error" 2>&1; then
        echo "Native unexpectedly accepted $variant" >&2
        exit 1
    fi
    grep -Fq "$needle" "$tmp/stock-error"
    grep -Fq "$needle" "$tmp/native-error"
    test ! -e "$tmp/native-$variant/resolved.yaml"
    test ! -e "$tmp/stock-$variant/resolved.yaml"
done
printf '%s\n' 'Entity refinement parity: normalized associations, retained identity, independent catalog overrides, and fail-closed role changes.'
