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
mkdir -p "$tmp/current" "$tmp/rules"
git -C "$packages" show '40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/stability/stability.rego' >"$tmp/rules/stability.rego"
cat >"$tmp/current/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - {key: test.beta, brief: Beta., type: string, stability: beta}
  - {key: test.rc, brief: Release candidate., type: string, stability: release_candidate}
  - {key: test.experimental, brief: Development., type: string, stability: development}
metrics:
  - name: test.rc
    brief: RC.
    stability: release_candidate
    instrument: gauge
    unit: '1'
    annotations:
      stability:
        policy_exceptions: [span_lower_stability_attribute, stability_metric_lower_stability_attribute]
      compatibility:
        policy_exceptions: [metric_lower_stability_attribute]
    attributes:
      - ref: test.beta
        requirement_level: {conditionally_required: Needed when running.}
      - ref: test.rc
        requirement_level: recommended
      - ref: test.experimental
        requirement_level: opt_in
  - name: test.excepted
    brief: Exempt.
    stability: stable
    instrument: gauge
    unit: '1'
    annotations:
      stability:
        policy_exceptions: [metric_lower_stability_attribute]
    attributes:
      - ref: test.experimental
        requirement_level: required
entities:
  - type: test.entity
    brief: Stable entity.
    stability: stable
    identity:
      - ref: test.experimental
YAML
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: {signal_binding_stability: true, enum_member_stability: true}
CUE
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/current/model.yaml" -l source: \
    -e registry >"$tmp/current.json"
"$cue" import -p registry -l registry: "$tmp/current.json" -o "$tmp/current.cue"
"$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
    "$tmp/current.cue" "$tmp/policy.cue" -e packageFindings >"$tmp/cue.json"
require_deny() {
    status=0
    "$@" || status=$?
    test "$status" -eq 1
}
require_deny "$stock" --quiet registry check --v2 -r "$tmp/current" -p "$tmp/rules" \
    --diagnostic-format json --diagnostic-stdout >"$tmp/stock.json"
if [ "${WEAVER_STABILITY_PROJECTION_ONLY:-0}" != 1 ]; then
    require_deny "$native" --quiet registry check --v2 --cue-file "$tmp/current.cue" \
        --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout \
        >"$tmp/native.json"
fi
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])

def read(name):
    return json.loads((root / name).read_bytes())

def findings(rows):
    return [{k: v for k, v in row["error"]["violation"].items() if k != "type"}
            for row in rows if row["error"].get("type") == "policy_violation"]

def digest(rows):
    return sorted(json.dumps(row, sort_keys=True) for row in rows)

stock = findings(read("stock.json"))
assert {(row["signal_type"], row["signal_name"], row["context"]["attribute_key"])
        for row in stock} == {("metric", "test.rc", "test.beta"),
                              ("entity", "test.entity", "test.experimental")}, stock
assert len(stock) == 2, stock
assert digest(read("cue.json")) == digest(stock), read("cue.json")
if (root / "native.json").is_file():
    assert digest(findings(read("native.json"))) == digest(stock), read("native.json")
PY
printf '%s\n' 'CUE stability policy matches stock: ranks, conditional requirements, precise exceptions and entity identity.'
