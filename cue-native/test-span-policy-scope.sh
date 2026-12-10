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
mkdir -p "$tmp/base" "$tmp/current" "$tmp/policy"
git -C "$packages" show 40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/backwards-compatibility/compat.rego \
    >"$tmp/policy/compat.rego"
cat >"$tmp/base/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - {key: z, brief: Unstable attribute., type: string, stability: development}
  - {key: a, brief: Optional attribute., type: string, stability: stable}
spans:
  - type: app.retained
    name: {note: Name.}
    kind: client
    stability: stable
    brief: Stable span.
    attributes:
      - {ref: z, requirement_level: recommended}
      - {ref: a, requirement_level: opt_in}
  - type: app.unstable
    name: {note: Name.}
    kind: server
    stability: alpha
    brief: Unstable span.
    attributes:
      - {ref: z, requirement_level: required}
YAML
cat >"$tmp/current/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - {key: z, brief: Unstable attribute., type: string, stability: development}
  - {key: a, brief: Optional attribute., type: string, stability: stable}
spans:
  - type: app.retained
    name: {note: Name.}
    kind: client
    stability: stable
    brief: Stable span with attributes removed.
  - type: app.unstable
    name: {note: Name.}
    kind: client
    stability: development
    brief: Unstable span with kind, stability and bindings changed.
YAML
for side in base current; do
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source: \
        -e registry >"$tmp/$side.json"
    "$cue" import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
printf 'package registry\npackagePolicy: span_retained_compatibility: true\n' >"$tmp/policy.cue"
"$cue" export cue-native/registry.cue cue-native/policy-baseline.cue "$tmp/base.cue" \
    -e policyBaselineFacts >"$tmp/facts.json"
{ printf 'package registry\n_policyBaselineFacts: close('; cat "$tmp/facts.json"; printf ')\n'; } \
    >"$tmp/facts.cue"
project() {
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$tmp/current.cue" "$@" -e packageFindings
}
require_deny() {
    status=0
    "$@" || status=$?
    test "$status" -eq 1
}
require_deny "$stock" --quiet registry check --v2 -r "$tmp/current" --baseline-registry "$tmp/base" \
    -p "$tmp/policy" --diagnostic-format json --diagnostic-stdout=true >"$tmp/stock.json"
project "$tmp/policy.cue" "$tmp/facts.cue" >"$tmp/cue.json"
require_deny project "$tmp/policy.cue" >"$tmp/missing.stdout" 2>"$tmp/missing.stderr"
grep -F '_policy_requires_CUE_baseline' "$tmp/missing.stderr" >/dev/null
if [ "${WEAVER_SPAN_POLICY_PROJECTION_ONLY:-0}" != 1 ]; then
    check() {
        "$native" --quiet registry check --v2 --cue-file "$tmp/current.cue" \
            --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout=true "$@"
    }
    require_deny check --cue-baseline-file "$tmp/base.cue" >"$tmp/native.json"
    require_deny check >"$tmp/baseline-error.json"
    grep -F 'span_retained_compatibility_requires_CUE_baseline' "$tmp/baseline-error.json" >/dev/null
fi
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / name).read_bytes())
def findings(rows):
    return [
        {k: v for k, v in row["error"]["violation"].items() if k != "type"}
        for row in rows if "violation" in row["error"]
    ]
expected = [{
    "id": "compatibility_span_dropped_attributes",
    "context": {"missing_attributes": ["a", "z"]},
    "message": "Span 'app.retained' cannot remove stable attributes (missing '{\"a\", \"z\"}')",
    "level": "violation",
    "signal_type": "span",
    "signal_name": "app.retained",
}]
stock = findings(read("stock.json"))
assert stock == expected, stock
actual = read("cue.json")
assert actual == expected, actual
if (root / "native.json").is_file():
    native = findings(read("native.json"))
    assert native == expected, native
PY
printf '%s\n' "CUE retained span compatibility: stable scope and all sorted binding keys match pinned stock."
