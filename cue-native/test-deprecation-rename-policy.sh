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
YAML

expect_exit() {
    expected=$1
    shift
    status=0
    "$@" || status=$?
    test "$status" -eq "$expected"
}
for case in attribute_renamed_to_type_mismatch attribute_renamed_to_valid enum_member_renamed_to_invalid control; do
    input="$reference/tests/$case/current"
    status=1
    case "$case" in
        attribute_renamed_to_valid) status=0 ;;
        control) input="$tmp/control" ;;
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
    if [ "${WEAVER_DEPRECATION_RENAME_PROJECTION_ONLY:-0}" != 1 ]; then
        expect_exit "$status" "$native" --quiet --config "$tmp/weaver.toml" registry check --v2 \
            --cue-file "$output/imported.cue" --cue-policy-file "$tmp/policy.cue" \
            --diagnostic-format json --diagnostic-stdout >"$output/native.json"
        if [ "$case" = control ]; then
            expect_exit 1 "$native" --quiet --config "$tmp/weaver.toml" registry package --v2 \
                --cue-file "$output/imported.cue" --cue-file cue-native/testdata/package/publication.cue \
                --cue-policy-file "$tmp/policy.cue" --resolved-registry-uri resolved.yaml \
                --diagnostic-format json --diagnostic-stdout -o "$output/absent/path" >"$output/denial.json"
            grep -F deprecation_enum_member_renamed_to_invalid "$output/denial.json" >/dev/null
            test ! -e "$output/absent"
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
def normalize(values):
    return sorted(json.dumps({k: v for k, v in row.items() if k != "type" and v is not None}, sort_keys=True)
                  for row in values)
counts = {"attribute_renamed_to_type_mismatch": 2, "attribute_renamed_to_valid": 0,
          "enum_member_renamed_to_invalid": 1, "control": 2}
for case, count in counts.items():
    folder = root / (case + "-results")
    stock = findings(folder / "stock.json")
    assert len(stock) == count, (case, stock)
    if case == "control":
        assert {row["id"] for row in stock} == {
            "deprecation_attribute_renamed_to_invalid", "deprecation_enum_member_renamed_to_invalid",
        }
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
