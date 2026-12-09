#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/external-groups
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/provider" "$tmp/consumer"
provider=https://provider.example/schema/1.0.0
consumer=https://consumer.example/schema/1.0.0
cp "$fixture/provider.yaml" "$tmp/provider/model.yaml"
cp "$fixture/consumer.yaml" "$tmp/consumer/model.yaml"
printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$provider" >"$tmp/provider/manifest.yaml"
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $consumer
stability: stable
dependencies:
  - schema_url: $provider
    registry_path: '$tmp/provider-package'
YAML
stock_package() {
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$1" -o "$2"
}
native_package() {
    output=$1
    input=$2
    shift 2
    "$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
        --cue-file "$input" -o "$output" "$@"
}
read_group() {
    CUE="$cue_bin" cue-native/read-group-provider.sh "$1" "$2"
}
stock_package "$tmp/provider" "$tmp/provider-package"
stock_package "$tmp/consumer" "$tmp/stock"
read_group "$tmp/provider-package" lab.group >"$tmp/provider.cue"
"$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$fixture/consumer.yaml" -l source: -e registry >"$tmp/consumer.json"
"$cue_bin" import -p registry -l registry: "$tmp/consumer.json" -o "$tmp/consumer.cue"
cat >>"$tmp/consumer.cue" <<CUE
registry: group_dependency: {schema_url: "$provider", group: "lab.group"}
publication: {schema_url: "$consumer", stability: "stable"}
CUE
native_package "$tmp/native" "$tmp/consumer.cue" --cue-file "$tmp/provider.cue"
"$cue_bin" import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -f -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
"$cue_bin" export "$tmp/native/resolved.yaml" >"$tmp/resolved.json"
"$cue_bin" export "$tmp/native/manifest.yaml" >"$tmp/manifest.json"
"$cue_bin" export cue-native/registry.cue "$tmp/consumer.cue" "$tmp/provider.cue" -e resolvedRegistry >"$tmp/model.json"
python3 - "$tmp" "$provider" <<'PY'
import json, sys
from pathlib import Path
root, provider = Path(sys.argv[1]), sys.argv[2]
def load(name):
    return json.loads((root / (name + ".json")).read_text())
wire, model = load("resolved"), load("model")
by_id = {row["id"]: row for row in wire["refinements"]["metrics"]}
def binding(identifier):
    ref, = by_id[identifier]["attributes"]
    assert ref["requirement_level"] == "required"
    row = wire["attribute_catalog"][ref["base"]]
    origin = wire["dependencies"][row["provenance"]["source"]] if "provenance" in row else None
    return row["type"], origin, row["note"], row["examples"]
assert binding("lab.present_ref") == ("string", None, "Parent note.", ["local"])
assert binding("lab.absent_ref") == ("int", provider, "Provider note.", [9])
assert binding("lab.direct") == ("int", provider, "Direct inline note.", [9])
assert load("manifest")["dependencies"] == [{"schema_url": provider}]
assert model["external_attribute_groups"][provider]["lab.group"]["lab.same"]["provenance"]["source"] == provider
assert model["attributes"]["local"]["lab.same"]["type"] == "string"
assert wire["registry"]["attribute_groups"] == []
PY

for variant in missing-input wrong-schema wrong-group wrong-owner; do
    case $variant in
        missing-input) set -- ;;
        wrong-schema)
            sed 's#https://provider.example/schema/1.0.0#https://provider.example/schema/2.0.0#g' "$tmp/provider.cue" >"$tmp/invalid.cue"
            set -- --cue-file "$tmp/invalid.cue" ;;
        wrong-group)
            sed 's/"lab.group"/"lab.wrong"/' "$tmp/provider.cue" >"$tmp/invalid.cue"
            set -- --cue-file "$tmp/invalid.cue" ;;
        wrong-owner)
            sed '/provenance: source:/s/schema\/1.0.0/schema\/2.0.0/' "$tmp/provider.cue" >"$tmp/invalid.cue"
            set -- --cue-file "$tmp/invalid.cue" ;;
    esac
    if native_package "$tmp/$variant" "$tmp/consumer.cue" "$@" >"$tmp/log" 2>&1; then
        echo "Accepted invalid external group evidence: $variant" >&2
        exit 1
    fi
    test ! -e "$tmp/$variant/resolved.yaml"
done
sed '/    brief: Provider group./a\    annotations: {dependency_resolution: {exclude: true}}' \
    "$fixture/provider.yaml" >"$tmp/provider/model.yaml"
stock_package "$tmp/provider" "$tmp/excluded-package"
for variant in missing excluded; do
    case $variant in
        missing) set -- "$tmp/provider-package" lab.unknown ;;
        excluded) set -- "$tmp/excluded-package" lab.group ;;
    esac
    if read_group "$@" >"$tmp/refused.cue" 2>"$tmp/log"; then
        echo "Reader exported $variant group" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
done
printf '%s\n' 'CUE external groups: exact leaf pin, inherited vs new binding parity, decoded owner, and fail-closed readback.'
