#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?A local checkout of the pinned Weaver Packages oracle is required}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/base" "$tmp/current"
git -C "$packages" show 40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/backwards-compatibility/compat.rego >"$tmp/compat.rego"
cat >"$tmp/base/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - {key: demo.removed, type: string, brief: Unstable attribute., stability: alpha}
  - key: demo.unstable_enum
    brief: Unstable enum.
    stability: alpha
    type:
      members:
        - {id: changed, value: OLD, stability: alpha}
        - {id: missing, value: gone, stability: development}
  - key: demo.typed_enum
    brief: Stable enum with independently named equal values.
    stability: stable
    type:
      members:
        - {id: a, value: 9007199254740993, stability: development}
        - {id: b, value: 9007199254740993, stability: development}
YAML
cat >"$tmp/current/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: demo.unstable_enum
    brief: Unstable enum.
    stability: development
    type:
      members:
        - {id: changed, value: NEW, stability: development}
  - key: demo.typed_enum
    brief: Stable enum with independently named equal values.
    stability: stable
    type:
      members:
        - {id: a, value: 9007199254740994, stability: development}
        - {id: b, value: 9007199254740994, stability: development}
YAML
for side in base current; do
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" \
        -l source: -e registry >"$tmp/$side.json"
    "$cue" import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
printf 'package registry\npackagePolicy: attribute_compatibility: true\n' >"$tmp/policy.cue"
"$cue" export cue-native/registry.cue cue-native/policy-baseline.cue "$tmp/base.cue" \
    -e policyBaselineFacts >"$tmp/facts.json"
{ printf 'package registry\n_policyBaselineFacts: close('; cat "$tmp/facts.json"; printf ')\n'; } >"$tmp/facts.cue"
project() {
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$tmp/current.cue" "$tmp/policy.cue" "$@" -e packageFindings
}
expect_deny() {
    rc=0
    "$@" || rc=$?
    test "$rc" -eq 1
}
expect_deny "$stock" --quiet registry check --v2 -r "$tmp/current" --baseline-registry "$tmp/base" \
    -p "$tmp/compat.rego" --diagnostic-format json --diagnostic-stdout=true >"$tmp/stock.json"
project "$tmp/facts.cue" >"$tmp/project.json"
expect_deny project >"$tmp/missing.json" 2>"$tmp/missing.stderr"
grep -F '_policy_requires_CUE_baseline' "$tmp/missing.stderr" >/dev/null
if [ "${WEAVER_ATTRIBUTE_COMPATIBILITY_PROJECTION_ONLY:-0}" != 1 ]; then
    run_native() {
        "$native" --quiet registry check --v2 --cue-file "$tmp/current.cue" \
            --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout=true "$@"
    }
    expect_deny run_native --cue-baseline-file "$tmp/base.cue" >"$tmp/native.json"
    expect_deny run_native >"$tmp/native-missing.json"
    grep -F 'attribute_compatibility_requires_CUE_baseline' "$tmp/native-missing.json" >/dev/null
fi
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys

root = Path(sys.argv[1])
def load(name):
    return json.loads((root / name).read_bytes())
def canonical(items):
    return sorted(json.dumps(item, sort_keys=True) for item in items)
def diagnostic_findings(filename):
    return [
        {key: value for key, value in row["error"]["violation"].items()
         if key != "type" and value is not None}
        for row in load(filename)
        if "violation" in row["error"]
    ]

def finding(rule, message, context):
    return {"id": rule, "message": message, "context": context, "level": "violation"}

expected = canonical([
    finding("compatibility_removed_attribute",
            "Attribute 'demo.removed' no longer exists in the attribute registry",
            {"attribute_key": "demo.removed"}),
    finding("compatibility_stable_enum_member_missing",
            "Enum 'demo.unstable_enum' had member 'missing', but is no longer defined",
            {"attribute_key": "demo.unstable_enum", "member_id": "missing"}),
    finding("compatibility_stable_enum_member_changed_from_stable",
            "Enum 'demo.typed_enum' had stable value '9007199254740993', but is now '9007199254740994'",
            {"attribute_key": "demo.typed_enum", "previous_value": 9007199254740993,
             "current_value": 9007199254740993}),
])
assert canonical(diagnostic_findings("stock.json")) == expected
assert canonical(load("project.json")) == expected
if (root / "native.json").exists():
    assert canonical(diagnostic_findings("native.json")) == expected
PY
printf '%s\n' 'CUE attribute compatibility: unstable scope, typed int64 values, duplicate finding suppression, and missing baseline refusal.'
