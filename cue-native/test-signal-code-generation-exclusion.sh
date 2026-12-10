#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
packages=${WEAVER_PACKAGES:?pinned Weaver Packages checkout required}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
test "$("$stock" --version)" = 'weaver 0.29.0'
mkdir "$tmp/rules"
git -C "$packages" show "$pin:policies/check/naming_conventions/constant_name_collisions.rego" >"$tmp/rules/constant_name_collisions.rego"
printf '# Isolated config.\n' >"$tmp/config.toml"
printf 'package registry\npackagePolicy: signal_constant_collisions: true\n' >"$tmp/policy.cue"
printf 'package registry\npublication: {schema_url: "https://example.test/codegen/1.0.0", stability: "stable"}\n' >"$tmp/publication.cue"
python3 - "$tmp" <<'PY'
import copy, json, sys
from pathlib import Path

root = Path(sys.argv[1])
owners = ("metric", "span", "event", "entity")
for case in ("collision", "excluded_left", "excluded_right", "invalid"):
    folder = root / case
    (folder / "source").mkdir(parents=True)
    (folder / "source" / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://example.test/codegen/1.0.0\nstability: stable\n"
    )
    model = {"file_format": "definition/2", "attributes": [
        {"key": "test.id", "brief": "A stable identity.", "type": "string", "stability": "stable"}
    ]}
    for kind in owners:
        shape = {
            "metric": {"instrument": "counter", "unit": "1"},
            "span": {"kind": "server", "name": {"note": "Span display name."}},
            "event": {},
            "entity": {"identity": [{"ref": "test.id"}]},
        }[kind]
        name_field = "name" if kind in ("metric", "event") else "type"
        base = dict(shape, brief="A stable definition.", stability="stable", requirement_level="recommended")
        left = copy.deepcopy(dict(base, **{name_field: "test.signal_count"}))
        right = copy.deepcopy(dict(base, **{name_field: "test.signal.count"}))
        parent = copy.deepcopy(dict(base, **{name_field: "test.parent"}))
        parent["annotations"] = {"code_generation": {"exclude": True}}
        if case in ("excluded_left", "invalid"):
            left["annotations"] = {"code_generation": {"exclude": True if case == "excluded_left" else "true"}}
        right["annotations"] = {"code_generation": {"exclude": case == "excluded_right"}}
        model[kind + "s" if kind != "entity" else "entities"] = [left, right, parent]
        # Event local refinements use unqualified IDs; the other kinds
        # exercise their already supported qualified source forms.
        prefix = "" if kind == "event" else kind + "."
        model[kind + "_refinements"] = [
            {"id": f"{prefix}test.child", "ref": f"{prefix}test.parent"},
            {"id": f"{prefix}test.child_override", "ref": f"{prefix}test.parent",
             "annotations": {"code_generation": {"exclude": False}}},
            {"id": f"{prefix}test.child_empty", "ref": f"{prefix}test.parent",
             "annotations": {"code_generation": {}}},
        ]
    (folder / "source" / "model.yaml").write_text(json.dumps(model))
PY
status_is() {
    expected=$1
    shift
    actual=0
    "$@" || actual=$?
    test "$expected" -eq "$actual"
}
for case in collision excluded_left excluded_right; do
    folder="$tmp/$case"
    expected=0
    if [ "$case" = collision ]; then expected=1; fi
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$folder/source/model.yaml"         -l source: -e registry >"$folder/import.json"
    "$cue_bin" import -p registry -l registry: "$folder/import.json" -o "$folder/model.cue"
    status_is "$expected" "$stock" --quiet --config "$tmp/config.toml" registry check --v2         -r "$folder/source" -p "$tmp/rules" --diagnostic-format json --diagnostic-stdout >"$folder/stock.json"
    if [ "${WEAVER_SIGNAL_CODEGEN_PROJECTION_ONLY:-0}" = 1 ]; then
        "$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue             "$folder/model.cue" "$tmp/policy.cue" -e packageFindings >"$folder/native.json"
        CUE="$cue_bin" cue-native/package.sh "$folder/native" "$folder/model.cue" "$tmp/publication.cue"
    else
        status_is "$expected" "$native" --quiet --config "$tmp/config.toml" registry check --v2             --cue-file "$folder/model.cue" --cue-policy-file "$tmp/policy.cue"             --diagnostic-format json --diagnostic-stdout >"$folder/native.json"
        "$native" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies             --cue-file "$folder/model.cue" --cue-file "$tmp/publication.cue"             --resolved-registry-uri resolved.yaml -o "$folder/native"
    fi
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies         -r "$folder/source" --resolved-registry-uri resolved.yaml -o "$folder/stock"         --diagnostic-format json --diagnostic-stdout >"$folder/stock-package.json"
    for variant in stock native; do
        "$cue_bin" export "$folder/$variant/resolved.yaml" >"$folder/$variant-wire.json"
    done
done
status_is 1 "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/invalid/source/model.yaml"     -l source: -e registry >"$tmp/invalid.json" 2>"$tmp/invalid.stderr"
test ! -s "$tmp/invalid.json"
grep -q 'conflicting values' "$tmp/invalid.stderr"
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
kinds = {"metric": ("metrics", "name"), "span": ("spans", "type"),
         "event": ("events", "name"), "entity": ("entities", "type")}
def findings(path):
    raw = path.read_text()
    rows = json.loads(raw) if raw.strip() else []
    facts = [r.get("error", {}).get("violation") if "error" in r else r for r in rows]
    return sorted(json.dumps({k: v for k, v in f.items() if k != "type"}, sort_keys=True) for f in facts if f)
for name in ("collision", "excluded_left", "excluded_right"):
    folder = root / name
    stock, native = (findings(folder / (kind + ".json")) for kind in ("stock", "native"))
    assert native == stock, (name, stock, native)
    expected = [] if name != "collision" else [f"naming_convention_{kind}_constant_collision" for kind in kinds for _ in range(2)]
    assert sorted(json.loads(f)["id"] for f in native) == sorted(expected), native
    wire = [json.loads((folder / (kind + "-wire.json")).read_text()) for kind in ("stock", "native")]
    assert wire[0] == wire[1], (name, wire)
    for kind, (plural, key) in kinds.items():
        expected_bases = {
            "test.signal_count": {"code_generation": {"exclude": True}} if name == "excluded_left" else None,
            "test.signal.count": {"code_generation": {"exclude": name == "excluded_right"}},
            "test.parent": {"code_generation": {"exclude": True}},
        }
        expected_children = {
            "test.child": {"code_generation": {"exclude": True}},
            "test.child_override": {"code_generation": {"exclude": False}},
            "test.child_empty": {"code_generation": {"exclude": True}},
        }
        for value in wire:
            actual_bases = {row[key]: row.get("annotations") for row in value["registry"][plural]}
            assert actual_bases == expected_bases, (name, kind, actual_bases)
            actual_children = {
                row["id"].removeprefix(kind + "."): row.get("annotations")
                for row in value["refinements"][plural]
                if row["id"].removeprefix(kind + ".") in expected_children
            }
            assert actual_children == expected_children, (name, kind, actual_children, value["refinements"][plural])
PY
printf '%s\n' 'Signal code-generation exclusion: exact Stock V2 rule payloads, all four signal kinds, no cross-kind collision, and presence/inheritance in published wire.'
