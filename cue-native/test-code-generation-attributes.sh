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
rules=policies/check/naming_conventions
git -C "$packages" archive "$pin" "$rules/attribute_name_collisions.rego" \
    "$rules/enum_member_collisions.rego" "$rules/reference_attributes.rego" diagnostic_templates >"$tmp/oracle.tar"
tar -xf "$tmp/oracle.tar" -C "$tmp"
mkdir "$tmp/reference-rules"
mv "$tmp/$rules/reference_attributes.rego" "$tmp/reference-rules/"
printf '# Isolated configuration.\n' >"$tmp/config.toml"
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: {attribute_constant_collisions: true, enum_member_collisions: true}
CUE
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
for case, flag in {"omit": None, "false": False, "true": True, "invalid": "true"}.items():
    d = root / case
    d.mkdir()
    owner = "https://example.test/code-generation/1.0.0"
    (d / "manifest.yaml").write_text(json.dumps(dict(file_format="definition_manifest/2.0",
                                                     schema_url=owner, stability="stable")))
    member = {"id": "a.b", "value": "same", "stability": "stable"}
    attrs = [{"key": key, "brief": "Visibility fixture.", "stability": "stable", "type": "string"}
             for key in ("demo.a.b", "demo.a_b", "demo.dep_hidden")]
    attrs[2]["annotations"] = {"dependency_resolution": {"exclude": True}}
    if flag is not None:
        member["annotations"] = {"code_generation": {"exclude": flag}}
        attrs[0]["annotations"] = {"code_generation": {"exclude": flag}}
    attrs.append({"key": "demo.mode", "brief": "Visibility of enum constants.", "stability": "stable",
                  "type": {"members": [member, {"id": "a_b", "value": "same", "stability": "stable"}]}})
    (d / "model.yaml").write_text(json.dumps(dict(file_format="definition/2", attributes=attrs)))
d = root / "reference"
d.mkdir()
attrs = [
    {"key": "demo.mode", "type": "string", "stability": "stable", "brief": "Base mode.",
     "annotations": {"value": {"unbounded_size": True}}},
    {"key": "demo.mode_ref", "stability": "stable", "brief": "Enum-reference diagnostic.",
     "type": {"members": [dict(id=name, value=name, stability="stable", annotations=annotation)
                           for name, annotation in [
                               ("a", {"code_generation": {"exclude": False}}),
                               ("b", {"code_generation": {}}),
                               ("c", {}),
                           ]]}},
]
(d / "model.yaml").write_text(json.dumps(dict(file_format="definition/2", attributes=attrs)))
PY
check_exit() {
    expected=$1
    shift
    actual=0
    "$@" || actual=$?
    test "$actual" -eq "$expected"
}
import_model() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$1/model.yaml" -l source: \
        -e registry >"$tmp/import.json" &&
    "$cue_bin" import -f -p registry -l registry: "$tmp/import.json" -o "$1/current.cue"
}
for case in omit false true; do
    d="$tmp/$case"
    # Keep generated CUE out of the stock source directory.
    check_exit 1 "$stock" --quiet --config "$tmp/config.toml" registry check --v2 \
        -r "$d" -p "$tmp/$rules" --diagnostic-template "$tmp/diagnostic_templates" \
        --diagnostic-format json --diagnostic-stdout >"$d/stock.json"
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies -r "$d" \
        --resolved-registry-uri resolved.yaml -o "$d/stock-package"
    import_model "$d"
    printf '\npublication: {schema_url: "https://example.test/code-generation/1.0.0", stability: "stable"}\n' >>"$d/current.cue"
    "$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$d/current.cue" "$tmp/policy.cue" -e packageFindings >"$d/projection.json"
    if [ "${WEAVER_CODE_GENERATION_ATTRIBUTE_PROJECTION_ONLY:-0}" = 1 ]; then
        mkdir "$d/native-package"
        cp "$d/stock-package/manifest.yaml" "$d/native-package/manifest.yaml"
        "$cue_bin" export cue-native/registry.cue cue-native/package.cue "$d/current.cue" \
            -e publicationArtifacts.resolved --out yaml >"$d/native-package/resolved.yaml"
    else
        check_exit 1 "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
            --cue-file "$d/current.cue" --cue-policy-file "$tmp/policy.cue" \
            --diagnostic-format json --diagnostic-stdout >"$d/native.json"
        "$native" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --cue-file "$d/current.cue" --resolved-registry-uri resolved.yaml -o "$d/native-package"
    fi
    for lane in stock native; do
        "$cue_bin" export "$d/$lane-package/resolved.yaml" >"$d/$lane-wire.json"
        for key in demo.a.b demo.mode; do
            CUE="$cue_bin" sh cue-native/read-provider.sh "$d/$lane-package" "$key" >"$d/$lane-$key.cue"
        done
        check_exit 1 env CUE="$cue_bin" sh cue-native/read-provider.sh "$d/$lane-package" demo.dep_hidden \
            >"$d/$lane-refused.cue" 2>"$d/$lane-refused.log"
        test ! -s "$d/$lane-refused.cue"
        CUE="$cue_bin" sh cue-native/read-attribute-upgrade.sh "$d/$lane-package" "$d/$lane-package" >"$d/$lane-upgrade.cue"
    done
    for lane in stock native; do
        for key in demo.a.b demo.mode; do
            "$cue_bin" export cue-native/registry.cue "$d/$lane-$key.cue" \
                -e dependencyInputs.attributeProvider >"$d/$lane-$key-read.json"
        done
        "$cue_bin" export cue-native/registry.cue "$d/$lane-upgrade.cue" \
            -e dependencyInputs.attributeUpgrade.selected.attributes >"$d/$lane-upgrade.json"
    done
done
ref="$tmp/reference"
printf 'package registry\npackagePolicy: reference_attributes: true\n' >"$tmp/reference-policy.cue"
check_exit 1 "$stock" --quiet --config "$tmp/config.toml" registry check --v2 \
    -r "$ref" -p "$tmp/reference-rules" --diagnostic-template "$tmp/diagnostic_templates" \
    --diagnostic-format json --diagnostic-stdout >"$ref/stock.json"
import_model "$ref"
"$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
    "$ref/current.cue" "$tmp/reference-policy.cue" -e packageFindings >"$ref/projection.json"
if [ "${WEAVER_CODE_GENERATION_ATTRIBUTE_PROJECTION_ONLY:-0}" != 1 ]; then
    check_exit 1 "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
        --cue-file "$ref/current.cue" --cue-policy-file "$tmp/reference-policy.cue" \
        --diagnostic-format json --diagnostic-stdout >"$ref/native.json"
fi
check_exit 1 import_model "$tmp/invalid" 2>"$tmp/invalid.log"
test ! -e "$tmp/invalid/current.cue"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
ABSENT = object()

def records(rows):
    if any("error" in item for item in rows):
        rows = [item["error"]["violation"] for item in rows if "violation" in item.get("error", {})]
    return sorted(json.dumps({k: v for k, v in row.items() if k != "type" and v is not None},
                             sort_keys=True) for row in rows)

for case, flag, count in [("omit", ABSENT, 6), ("false", False, 6), ("true", True, 2)]:
    path = root / case
    read = lambda name: json.loads((path / name).read_bytes())
    expected = records(read("stock.json"))
    assert len(expected) == count, (case, expected)
    assert records(read("projection.json")) == expected, case
    if (path / "native.json").exists():
        assert records(read("native.json")) == expected, case
    if case == "true":
        assert all("Member with value" in json.loads(r)["message"] for r in expected), expected
    wanted = ABSENT if flag is ABSENT else {"code_generation": {"exclude": flag}}
    for lane in ("stock", "native"):
        data = read(f"{lane}-wire.json")
        rows = {data["attribute_catalog"][i]["key"]: data["attribute_catalog"][i] for i in data["registry"]["attributes"]}
        assert rows["demo.a.b"].get("annotations", ABSENT) == wanted, (case, lane, rows)
        assert rows["demo.dep_hidden"]["annotations"] == {"dependency_resolution": {"exclude": True}}
        members = rows["demo.mode"]["type"]["members"]
        assert [m["id"] for m in members] == ["a.b", "a_b"]
        assert members[0].get("annotations", ABSENT) == wanted and "annotations" not in members[1]
    for key in ("demo.a.b", "demo.mode"):
        stock_provider = read(f"stock-{key}-read.json")
        assert read(f"native-{key}-read.json") == stock_provider
        assert stock_provider["schema_url"] == "https://example.test/code-generation/1.0.0"
    upgrade = read("native-upgrade.json")
    assert upgrade == read("stock-upgrade.json")
    assert upgrade["demo.a.b"]["definition"].get("annotations", ABSENT) == wanted
    assert upgrade["demo.a.b"]["visible"] is True
    assert upgrade["demo.dep_hidden"]["visible"] is False
    assert "annotations" not in upgrade["demo.dep_hidden"]["definition"]

ref = root / "reference"
ref_read = lambda file: records(json.loads((ref / file).read_bytes()))
expected = ref_read("stock.json")
assert len(expected) == 1 and json.loads(expected[0])["id"] == "naming_convention_attribute_ref_type_violation"
assert ref_read("projection.json") == expected
if (ref / "native.json").exists():
    assert ref_read("native.json") == expected
PY
printf '%s\n' 'Typed attribute and enum code-generation exclusions match stock collision findings and publication readback.'
