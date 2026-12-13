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
mkdir "$tmp/oracle" "$tmp/control"
git -C "$packages" archive "$pin" policies/check/stability diagnostic_templates | tar -xf - -C "$tmp/oracle"
reference="$tmp/oracle/policies/check/stability"
printf '# Isolated configuration.\n' >"$tmp/weaver.toml"
printf 'package registry\npackagePolicy: deprecation_renames: true\n' >"$tmp/policy.cue"
cat >"$tmp/control/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: demo.first
    brief: A rename to a retired destination.
    type: string
    stability: stable
    deprecated: {reason: renamed, renamed_to: demo.retired, note: Replaced.}
  - key: demo.retired
    brief: Contains a retired qualified value.
    stability: stable
    deprecated: {reason: obsoleted, note: Retired.}
    type: string
  - key: demo.enum
    brief: Includes a retired member.
    stability: stable
    type:
      members:
        - {id: old, value: old, stability: stable, deprecated: {reason: renamed, renamed_to: retired, note: Replaced.}}
        - {id: retired, value: retired, stability: stable, deprecated: {reason: obsoleted, note: Retired.}}
metrics:
  - {name: demo.old, brief: Old metric., instrument: counter, unit: "1", stability: stable, deprecated: {reason: renamed, renamed_to: demo.retired_metric}}
  - {name: demo.retired_metric, brief: Retired metric., instrument: counter, unit: "1", stability: stable, deprecated: {reason: obsoleted, note: Retired.}}
  - {name: chain.start, brief: Starting metric., instrument: counter, unit: "1", stability: stable, deprecated: {reason: renamed, renamed_to: chain.middle}}
  - {name: chain.middle, brief: Intermediate metric., instrument: counter, unit: "1", stability: stable, deprecated: {reason: renamed, renamed_to: chain.active}}
  - {name: chain.active, brief: Active metric., instrument: counter, unit: "1", stability: stable}
  - {name: demo.renamed_once, brief: Valid rename., instrument: counter, unit: "1", stability: stable, deprecated: {reason: renamed, renamed_to: chain.active}}
YAML

cat >"$tmp/control/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/metric-rename/1.0.0
stability: stable
YAML

mkdir "$tmp/control-reversed"
cp "$tmp/control/manifest.yaml" "$tmp/control-reversed/manifest.yaml"
"$cue" export "$tmp/control/model.yaml" | python3 -c '
import json, sys
data = json.load(sys.stdin)
for key in ("attributes", "metrics"):
    data[key].reverse()
json.dump(data, sys.stdout)
' >"$tmp/control-reversed/model.yaml"

expect_exit() {
    expected=$1
    shift
    status=0
    "$@" || status=$?
    test "$status" -eq "$expected"
}
for case in attribute_renamed_to_type_mismatch attribute_renamed_to_valid enum_member_renamed_to_invalid control control-reversed; do
    input="$reference/tests/$case/current"
    status=1
    case "$case" in
        attribute_renamed_to_valid) status=0 ;;
        control|control-reversed) input="$tmp/$case" ;;
    esac
    output="$tmp/$case-results"
    mkdir "$output"
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$input/model.yaml" -l source: \
        -e registry >"$output/imported.json"
    "$cue" import -p registry -l registry: "$output/imported.json" -o "$output/imported.cue"
    "$cue" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$output/imported.cue" "$tmp/policy.cue"
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$output/imported.cue" "$tmp/policy.cue" -e packageFindings >"$output/projected.json"
    expect_exit "$status" "$stock" --quiet --config "$tmp/weaver.toml" registry check --v2 \
        -r "$input" -p "$reference" --diagnostic-template "$tmp/oracle/diagnostic_templates" \
        --diagnostic-format json --diagnostic-stdout >"$output/stock.json"
    if [ "$case" = control ] || [ "$case" = control-reversed ]; then
        expect_exit 1 "$stock" --quiet --config "$tmp/weaver.toml" registry package --v2 \
            -r "$input" -p "$reference" --resolved-registry-uri resolved.yaml \
            --diagnostic-format json --diagnostic-stdout -o "$output/stock-absent" \
            >"$output/stock-package.json"
        test ! -e "$output/stock-absent"
    fi
    if [ "${WEAVER_DEPRECATION_RENAME_PROJECTION_ONLY:-0}" != 1 ]; then
        expect_exit "$status" "$native" --quiet --config "$tmp/weaver.toml" registry check --v2 \
            --cue-file "$output/imported.cue" --cue-policy-file "$tmp/policy.cue" \
            --diagnostic-format json --diagnostic-stdout >"$output/native.json"
        if [ "$case" = control ] || [ "$case" = control-reversed ]; then
            expect_exit 1 "$native" --quiet --config "$tmp/weaver.toml" registry package --v2 \
                --cue-file "$output/imported.cue" --cue-file cue-native/testdata/package/publication.cue \
                --cue-policy-file "$tmp/policy.cue" --resolved-registry-uri resolved.yaml \
                --diagnostic-format json --diagnostic-stdout -o "$output/absent/path" >"$output/denial.json"
            grep -F deprecation_enum_member_renamed_to_invalid "$output/denial.json" >/dev/null
            test ! -e "$output/absent"
            mkdir "$output/occupied"
            printf '%s\n' 'Keep existing destination.' >"$output/occupied/resolved.yaml"
            expect_exit 1 "$native" --quiet --config "$tmp/weaver.toml" registry package --v2 \
                --cue-file "$output/imported.cue" --cue-file cue-native/testdata/package/publication.cue \
                --cue-policy-file "$tmp/policy.cue" --resolved-registry-uri resolved.yaml \
                --diagnostic-format json --diagnostic-stdout -o "$output/occupied" >"$output/occupied-denial.json"
            test "$(cat "$output/occupied/resolved.yaml")" = 'Keep existing destination.'
            test ! -e "$output/occupied/manifest.yaml"
        fi
    fi
done

python3 - "$tmp" "$reference" <<'PY'
import json
import sys
from pathlib import Path

root, reference = map(Path, sys.argv[1:])
def rows(path):
    return json.loads(path.read_bytes() or b"[]")
def findings(path):
    return [row["error"]["violation"] for row in rows(path) if "violation" in row["error"]]
def wire_order(values):
    return [{k: v for k, v in row.items() if k != "type" and v is not None} for row in values]
def normalize(values):
    return sorted(json.dumps(row, sort_keys=True) for row in wire_order(values))
counts = {"attribute_renamed_to_type_mismatch": 2, "attribute_renamed_to_valid": 0,
          "enum_member_renamed_to_invalid": 1, "control": 4, "control-reversed": 4}
for case, count in counts.items():
    folder = root / (case + "-results")
    stock = findings(folder / "stock.json")
    assert len(stock) == count, (case, stock)
    if case in ("control", "control-reversed"):
        assert {row["id"] for row in stock} == {
            "deprecation_attribute_renamed_to_invalid", "deprecation_enum_member_renamed_to_invalid",
            "deprecation_metric_renamed_to_invalid",
        }
        assert {row["signal_name"] for row in stock
                if row["id"] == "deprecation_metric_renamed_to_invalid"} == {"demo.old", "chain.start"}
        assert [row.get("signal_name") for row in stock] == [None, None, "chain.start", "demo.old"]
        assert [row["id"] for row in stock[:2]] == [
            "deprecation_enum_member_renamed_to_invalid", "deprecation_attribute_renamed_to_invalid",
        ]
        assert wire_order(rows(folder / "projected.json")) == wire_order(stock), stock
        assert wire_order(findings(folder / "stock-package.json")) == wire_order(stock)
        for path in (folder / "native.json", folder / "denial.json", folder / "occupied-denial.json"):
            if path.is_file():
                assert wire_order(findings(path)) == wire_order(stock), path
    else:
        locked = findings(reference / "tests" / case / "expected-diagnostic-output.json")
        assert normalize(stock) == normalize(locked), case
    expected = normalize(stock)
    assert normalize(rows(folder / "projected.json")) == expected, case
    native = folder / "native.json"
    if native.is_file():
        assert normalize(findings(native)) == expected, case
        if count == 0:
            assert not native.read_bytes(), case
PY
printf '%s\n' 'CUE deprecation rename policy matches stock type, active target, and member checks.'
