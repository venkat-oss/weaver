#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?A local checkout of the pinned Weaver Packages oracle is required}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/oracle" "$tmp/control" "$tmp/controls"
git -C "$packages" archive "$pin" policies/check/naming_conventions diagnostic_templates     | tar -xf - -C "$tmp/oracle"
source="$tmp/oracle/policies/check/naming_conventions"
for f in attribute_name_collisions constant_name_collisions enum_member_collisions; do
    cp "$source/$f.rego" "$tmp/controls"
done
printf '# Isolated configuration.\n' >"$tmp/weaver.toml"
cat >"$tmp/control/model.yaml" <<'YAML'
file_format: definition/2
metrics:
  - {name: cross.signal, instrument: counter, unit: '1', stability: stable, brief: 'Cross-kind shape.'}
events:
  - {name: cross_signal, stability: stable, brief: 'Cross-kind shape.'}
attributes:
  - key: demo.exact
    brief: Exact mixed enum.
    stability: stable
    type:
      members:
        - {id: integer_a, value: 9007199254740993, stability: stable}
        - {id: integer_b, value: 9007199254740993, stability: stable}
        - {id: matching_string, value: '9007199254740993', stability: stable}
        - {id: near_integer, value: 9007199254740992, stability: stable}
        - {id: old_integer, value: 9007199254740993, stability: stable, deprecated: {reason: obsoleted, note: Old.}}
YAML

assert_denied() {
    status=0
    "$@" || status=$?
    test "$status" -eq 1
}
check_stock() {
    "$stock" --quiet --config "$tmp/weaver.toml" registry check --v2 -r "$1" -p "$2"         --diagnostic-template "$tmp/oracle/diagnostic_templates" --diagnostic-format json --diagnostic-stdout
}
for case in metric_constant_collision span_constant_collision attribute_constant_collision     enum_member_constant_collision enum_member_value_collision control; do
    if [ "$case" = control ]; then
        input="$tmp/control"
        active="$tmp/controls"
    else
        input="$source/tests/$case/current"
        active="$source"
    fi
    case "$case" in
        metric_*|span_*) rule=signal_constant_collisions ;;
        attribute_*) rule=attribute_constant_collisions ;;
        enum_*) rule=enum_member_collisions ;;
        control) rule="signal_constant_collisions: true
attribute_constant_collisions: true
enum_member_collisions" ;;
    esac
    export_dir="$tmp/$case-results"
    mkdir "$export_dir"
    printf 'package registry\npackagePolicy: {\n%s: true\n}\n' "$rule" >"$export_dir/policy.cue"
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$input/model.yaml" -l source:         -e registry >"$export_dir/imported.json"
    "$cue" import -p registry -l registry: "$export_dir/imported.json" -o "$export_dir/imported.cue"
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue         "$export_dir/imported.cue" "$export_dir/policy.cue" -e packageFindings >"$export_dir/projected.json"
    assert_denied check_stock "$input" "$active" >"$export_dir/stock.json"
    if [ "${WEAVER_CONSTANT_NAMING_PROJECTION_ONLY:-0}" != 1 ]; then
        assert_denied "$native" --quiet --config "$tmp/weaver.toml" registry check --v2             --cue-file "$export_dir/imported.cue" --cue-policy-file "$export_dir/policy.cue"             --diagnostic-format json --diagnostic-stdout >"$export_dir/native.json"
        if [ "$case" = control ]; then
            # A policy denial never creates a new output path or overwrites old files.
            for dest in "$export_dir/absent/path" "$export_dir/existing"; do
                if [ "$dest" = "$export_dir/existing" ]; then
                    mkdir "$dest"
                    printf 'existing manifest\n' >"$dest/manifest.yaml"
                    printf 'existing registry\n' >"$dest/resolved.yaml"
                fi
                assert_denied "$native" --quiet --config "$tmp/weaver.toml" registry package --v2                     --cue-file "$export_dir/imported.cue"                     --cue-file cue-native/testdata/package/publication.cue                     --cue-policy-file "$export_dir/policy.cue" --resolved-registry-uri resolved.yaml                     --diagnostic-format json --diagnostic-stdout -o "$dest" >"$export_dir/denial.json"
                grep -F naming_convention_enum_member_collision "$export_dir/denial.json" >/dev/null
            done
            test ! -e "$export_dir/absent"
            grep -Fx 'existing manifest' "$export_dir/existing/manifest.yaml" >/dev/null
            grep -Fx 'existing registry' "$export_dir/existing/resolved.yaml" >/dev/null
            test "$(find "$export_dir/existing" -type f | wc -l)" -eq 2
        fi
    fi
done

python3 - "$tmp" "$source" <<'PY'
import json
import sys
from pathlib import Path

root, reference = map(Path, sys.argv[1:])
def rows(path):
    return json.loads(path.read_text())
def findings(path):
    return [row["error"]["violation"] for row in rows(path) if "violation" in row["error"]]
def normalize(values):
    return sorted(json.dumps({k: v for k, v in row.items() if k != "type" and v is not None}, sort_keys=True)
                  for row in values)
for folder in sorted(root.glob("*-results")):
    case = folder.name.removesuffix("-results")
    stock = findings(folder / "stock.json")
    if case == "control":
        assert {row["context"]["member_id"] for row in stock} == {"integer_a", "integer_b"}, stock
        assert all("9007199254740993" in row["message"] for row in stock), stock
        assert all(row["id"] == "naming_convention_enum_member_collision" for row in stock), stock
    else:
        assert normalize(stock) == normalize(findings(reference / "tests" / case / "expected-diagnostic-output.json")), case
    assert len(stock) == 2, (case, stock)
    expected = normalize(stock)
    assert normalize(rows(folder / "projected.json")) == expected, case
    native = folder / "native.json"
    if native.is_file():
        actual = normalize(findings(native))
        assert actual == expected, (case, actual, expected)
PY
printf '%s\n' 'CUE naming: five locked collision cases, exact scalar values, per-kind names and deprecation controls match stock.'
