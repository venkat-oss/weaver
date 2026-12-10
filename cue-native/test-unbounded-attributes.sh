#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?pinned packages checkout is required}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
test "$("$stock" --version)" = 'weaver 0.29.0'
git -C "$packages" archive "$pin" policies/check/naming_conventions diagnostic_templates >"$tmp/oracle.tar"
tar -xf "$tmp/oracle.tar" -C "$tmp"
policy="$tmp/policies/check/naming_conventions"
fixture="$policy/tests/unbounded_attribute_required"
printf '# Isolated configuration.\n' >"$tmp/config.toml"
printf 'package registry\npackagePolicy: unbounded_attributes: true\n' >"$tmp/policy.cue"
check_exit() {
    expected=$1
    shift
    actual=0
    "$@" || actual=$?
    test "$actual" -eq "$expected"
}
import_model() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$1" -l source: -e registry >"$tmp/import.json"
    "$cue_bin" import -f -p registry -l registry: "$tmp/import.json" -o "$2"
}
assert_stock() {
    check_exit 1 "$stock" --quiet --config "$tmp/config.toml" registry check --v2 -r "$1" -p "$2" \
        --diagnostic-template "$tmp/diagnostic_templates" --diagnostic-format json --diagnostic-stdout >"$3"
}
assert_native() {
    first=$1
    result=$2
    "$cue_bin" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue "$first" "$tmp/policy.cue"
    "$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$first" "$tmp/policy.cue" -e packageFindings >"$result-projected.json"
    if [ "${WEAVER_UNBOUNDED_PROJECTION_ONLY:-0}" != 1 ]; then
        check_exit 1 "$native" --quiet --config "$tmp/config.toml" registry check --v2 --cue-file "$first" \
            --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout >"$result-native.json"
    fi
}
import_model "$fixture/current/model.yaml" "$tmp/official.cue"
assert_stock "$fixture/current" "$policy" "$tmp/official-stock.json"
assert_native "$tmp/official.cue" "$tmp/official"
mkdir "$tmp/control" "$tmp/rules"
cp "$policy/unbounded_attributes.rego" "$tmp/rules"
cat >"$tmp/control/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: demo.body
    type: string
    brief: Body.
    stability: stable
    annotations: {value: {unbounded_size: true}}
  - key: demo.absent
    type: string
    brief: No authored flag.
    stability: stable
  - key: demo.bounded
    type: string
    brief: Explicitly bounded.
    stability: stable
    annotations: {value: {unbounded_size: false}}
attribute_groups:
  - id: body.group
    visibility: public
    stability: stable
    brief: Body attributes.
    attributes:
      - {ref: demo.body, requirement_level: required}
      - {ref: demo.absent, requirement_level: required}
      - {ref: demo.bounded, requirement_level: required}
entities:
  - type: demo.entity
    stability: stable
    brief: An entity.
    identity: [{ref: demo.absent}]
    description:
      - {ref: demo.body, requirement_level: required}
      - {ref: demo.bounded, requirement_level: required}
YAML
printf 'file_format: definition_manifest/2.0\nschema_url: https://example.test/size/1.0.0\nstability: stable\n' >"$tmp/control/manifest.yaml"
import_model "$tmp/control/model.yaml" "$tmp/control.cue"
assert_stock "$tmp/control" "$tmp/rules" "$tmp/control-stock.json"
assert_native "$tmp/control.cue" "$tmp/control"
printf '\npublication: {schema_url: "https://example.test/size/1.0.0", stability: "stable"}\n' >>"$tmp/control.cue"
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies -r "$tmp/control" \
    --resolved-registry-uri resolved.yaml -o "$tmp/stock-package"
"$cue_bin" export "$tmp/stock-package/resolved.yaml" >"$tmp/stock-wire.json"
if [ "${WEAVER_UNBOUNDED_PROJECTION_ONLY:-0}" = 1 ]; then
    mkdir "$tmp/native-package"
    cp "$tmp/stock-package/manifest.yaml" "$tmp/native-package/manifest.yaml"
    "$cue_bin" export cue-native/registry.cue cue-native/package.cue "$tmp/control.cue" \
        -e publicationArtifacts.resolved --out yaml >"$tmp/native-package/resolved.yaml"
else
    check_exit 1 "$native" --quiet --config "$tmp/config.toml" registry package --v2 \
        --cue-file "$tmp/control.cue" --cue-policy-file "$tmp/policy.cue" --resolved-registry-uri resolved.yaml \
        --diagnostic-format json --diagnostic-stdout -o "$tmp/absent/child" >"$tmp/denied.json"
    test ! -e "$tmp/absent"
    "$native" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --cue-file "$tmp/control.cue" --resolved-registry-uri resolved.yaml -o "$tmp/native-package"
fi
"$cue_bin" export "$tmp/native-package/resolved.yaml" >"$tmp/native-wire.json"
cat >"$tmp/consumer.cue" <<'CUE'
package registry
registry: attribute_dependency: "https://example.test/size/1.0.0"
CUE
for key in demo.body demo.absent demo.bounded; do
    CUE="$cue_bin" sh cue-native/read-provider.sh "$tmp/stock-package" "$key" >"$tmp/stock-read.cue"
    CUE="$cue_bin" sh cue-native/read-provider.sh "$tmp/native-package" "$key" >"$tmp/native-read.cue"
    cmp "$tmp/stock-read.cue" "$tmp/native-read.cue"
    "$cue_bin" export cue-native/registry.cue "$tmp/consumer.cue" "$tmp/native-read.cue" \
        -e resolvedRegistry.attributes.visible >"$tmp/$key-read.json"
done
"$cue_bin" export cue-native/registry.cue "$tmp/control.cue" -e resolvedRegistry >"$tmp/canonical.json"
# Import refuses non-booleans instead of coercing them or weakening the schema.
sed "s/unbounded_size: false/unbounded_size: 'false'/" "$tmp/control/model.yaml" >"$tmp/invalid.yaml"
check_exit 1 import_model "$tmp/invalid.yaml" "$tmp/invalid.cue" 2>"$tmp/invalid.log"
test ! -e "$tmp/invalid.cue"
python3 - "$tmp" "$fixture/expected-diagnostic-output.json" <<'PY'
import json
import sys
from pathlib import Path

root, expectation = map(Path, sys.argv[1:])

def records(path):
    data = json.loads(path.read_bytes())
    rows = [r["error"]["violation"] for r in data if "violation" in r.get("error", {})] if any(
        "error" in r for r in data) else data
    return sorted(json.dumps({k: v for k, v in r.items() if k != "type" and v is not None},
                             sort_keys=True) for r in rows)

for case, count in (("official", 4), ("control", 2)):
    stock = records(root / f"{case}-stock.json")
    assert len(stock) == count, stock
    assert records(root / f"{case}-projected.json") == stock, case
    candidate = root / f"{case}-native.json"
    if candidate.exists():
        assert records(candidate) == stock, case
    if case == "official":
        assert records(expectation) == stock
    else:
        assert {json.loads(row)["context"].get("group_id") for row in stock} == {"body.group", None}

missing = object()
expected = {"demo.body": {"value": {"unbounded_size": True}},
            "demo.absent": missing, "demo.bounded": {"value": {"unbounded_size": False}}}

def assert_annotations(rows):
    assert {r["key"]: r.get("annotations", missing) for r in rows} == expected, rows

for wire in ("stock-wire", "native-wire"):
    data = json.loads((root / f"{wire}.json").read_bytes())
    catalog, registry = data["attribute_catalog"], data["registry"]
    assert_annotations([catalog[i] for i in registry["attributes"]])
    assert_annotations([catalog[r["base"]] for r in registry["attribute_groups"][0]["attributes"]])

canonical = json.loads((root / "canonical.json").read_bytes())
assert_annotations([{"key": k, **v} for k, v in canonical["attributes"]["local"].items()])
assert_annotations([{"key": k, **v} for k, v in canonical["attribute_groups"]["body.group"]["attributes"].items()])
readback = []
for key in expected:
    row = json.loads((root / f"{key}-read.json").read_bytes())[key]
    assert row["provenance"]["source"] == "https://example.test/size/1.0.0", row
    readback.append({"key": key, **row})
assert_annotations(readback)
PY
printf '%s\n' 'Unbounded attribute policies match stock and typed annotation presence survives actual publication.'
