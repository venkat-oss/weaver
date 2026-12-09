#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/base" "$tmp/head"
cat >"$tmp/base/model.yaml" <<'YAML'
file_format: definition/2
spans:
  - type: app.moved
    kind: client
    name: {note: Name.}
    stability: stable
    brief: Moved.
  - type: app.removed
    kind: server
    name: {note: Name.}
    stability: stable
    brief: Removed.
    annotations:
      compatibility:
        policy_exceptions: [span_missing]
YAML
cat >"$tmp/head/model.yaml" <<'YAML'
file_format: definition/2
spans:
  - type: app.parent
    kind: client
    name: {note: Name.}
    stability: stable
    brief: Parent.
span_refinements:
  - id: span.app.moved
    ref: app.parent
    annotations:
      compatibility:
        policy_exceptions: [span_missing]
  - id: app.removed
    ref: app.parent
    annotations:
      stability:
        policy_exceptions: [span_missing]
YAML
cat >"$tmp/guard.cue" <<'CUE'
package registry
packagePolicy: span_removals: true
CUE
import() {
    side=$1
    cue vet -c cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source:
    cue export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source: \
        -e registry >"$tmp/$side.json"
    cue import -f -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
}
import base
import head
check() {
    "$native" --quiet registry check --v2 --cue-file "$tmp/head.cue" \
        --cue-policy-file "$tmp/guard.cue" --diagnostic-format json --diagnostic-stdout "$@"
}
reject() {
    if "$@" >"$tmp/rejected"; then
        echo "Invalid or incompatible registry unexpectedly passed" >&2
        exit 1
    fi
}
reject check --cue-baseline-file "$tmp/base.cue"
python3 - "$tmp/rejected" <<'PYTHON'
import json, sys
with open(sys.argv[1]) as stream:
    findings = [row["error"]["violation"] for row in json.load(stream)
                if "violation" in row["error"]]
assert [(f["id"], f["signal_type"], f["signal_name"]) for f in findings] == [
    ("compatibility_span_missing", "span", "app.removed")]
PYTHON
reject check
grep -F 'span_removals_requires_CUE_baseline' "$tmp/rejected" >/dev/null
check --cue-baseline-file "$tmp/head.cue"
printf 'package registry\nregistry: span_refinements: "app.moved": {ref: "app.parent"}\n' >"$tmp/duplicate.cue"
reject check --cue-file "$tmp/duplicate.cue" --cue-baseline-file "$tmp/base.cue"
grep -F 'sourceID' "$tmp/rejected" >/dev/null
printf 'package registry\nregistry: span_refinements: "app.orphan": {ref: "app.unknown"}\n' >"$tmp/orphan.cue"
reject check --cue-file "$tmp/orphan.cue" --cue-baseline-file "$tmp/base.cue"
grep -F 'app.orphan' "$tmp/rejected" >/dev/null

cat >"$tmp/head/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
"$stock" --quiet registry package --v2 --skip-policies -r "$tmp/head" \
    --resolved-registry-uri resolved.yaml -o "$tmp/stock"
"$native" --quiet registry package --v2 --skip-policies --cue-file "$tmp/head.cue" \
    --cue-file cue-native/testdata/package/publication.cue --resolved-registry-uri resolved.yaml -o "$tmp/native"
for side in stock native; do
    cue export "$tmp/$side/resolved.yaml" -e refinements.spans >"$tmp/$side-spans.json"
done
python3 - "$tmp/stock-spans.json" "$tmp/native-spans.json" <<'PYTHON'
import json, sys
def spans(path):
    with open(path) as stream:
        return {row["id"]: row for row in json.load(stream)}
expected, actual = map(spans, sys.argv[1:])
assert expected == actual, (expected, actual)
PYTHON
printf '%s\n' "CUE baseline span checks: only matching head refinements waive removals; stock refinement publication matches."
