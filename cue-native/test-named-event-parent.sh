#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/provider" "$tmp/consumer"
provider=https://example.test/named-provider/1.0.0
consumer=https://example.test/named-consumer/1.0.0
cat >"$tmp/provider/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $provider
stability: stable
YAML
cat >"$tmp/provider/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: string
    stability: stable
    brief: Code.
    examples: [provider]
events:
  - name: lab.event
    stability: stable
    brief: Base event.
    requirement_level: opt_in
    attributes:
      - ref: lab.code
        requirement_level: recommended
event_refinements:
  - id: lab.event.special
    ref: lab.event
    note: Named parent.
YAML
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $consumer
stability: stable
dependencies:
  - schema_url: $provider
    registry_path: '$tmp/provider-pkg'
YAML
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
event_refinements:
  - id: lab.downstream
    ref: lab.event.special
    brief: Child event.
YAML
stock_package() {
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$1" -o "$2"
}
stock_package "$tmp/provider" "$tmp/provider-pkg"
stock_package "$tmp/consumer" "$tmp/stock"
CUE="$cue_bin" cue-native/read-event-refinement.sh "$tmp/provider-pkg" lab.event.special >"$tmp/snapshot.json"
"$cue_bin" import -p registry "$tmp/snapshot.json" -o "$tmp/snapshot.cue"
cat >"$tmp/author.cue" <<CUE
package registry
publication: {schema_url: "$consumer", stability: "stable"}
registry: {
    event_refinement_parent: {schema_url: "$provider", id: "lab.event.special"}
    event_refinements: "lab.downstream": {ref: "lab.event.special", brief: "Child event."}
}
CUE
"$cue_bin" export cue-native/registry.cue "$tmp/author.cue" "$tmp/snapshot.cue" -e resolvedRegistry >"$tmp/canonical.json"
"$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    --cue-file "$tmp/author.cue" --cue-file "$tmp/snapshot.cue" -o "$tmp/native"
"$cue_bin" import -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
python3 - "$tmp/canonical.json" "$provider" <<'PY'
import json
import sys
from pathlib import Path
model = json.loads(Path(sys.argv[1]).read_text())
assert model["events"] == {}
parent = model["selected_event_refinement_parent"]["published"]
assert parent["id"] == "lab.event.special" and parent["resolved"]["name"] == "lab.event"
assert parent["binding_order"] == ["lab.code"]
child = model["refinements"]["events"]["lab.downstream"]
assert child["parent"] == parent["id"]
assert child["resolved"]["note"] == "Named parent."
assert child["resolved"]["attributes"]["lab.code"]["provenance"]["source"] == sys.argv[2]
PY
for invalid in wrong-id wrong-owner; do
    case "$invalid" in
        wrong-id) sed 's/id: "lab.event.special"/id: "lab.event.unrelated"/' "$tmp/author.cue" ;;
        wrong-owner) sed 's/named-provider/named-unrelated/' "$tmp/author.cue" ;;
    esac >"$tmp/invalid.cue"
    if "$cue_bin" export cue-native/registry.cue "$tmp/invalid.cue" "$tmp/snapshot.cue" -e resolvedRegistry >"$tmp/error" 2>&1; then
        echo "CUE accepted mismatched named event parent: $invalid" >&2
        exit 1
    fi
done
for kind in orphan-pin orphan-snapshot; do
    case "$kind" in
        orphan-pin) fragment="$tmp/author.cue" ;;
        orphan-snapshot) fragment="$tmp/snapshot.cue" ;;
    esac
    if "$cue_bin" export cue-native/registry.cue "$fragment" -e resolvedRegistry >"$tmp/error" 2>&1; then
        echo "CUE accepted $kind" >&2
        exit 1
    fi
done
printf '%s\n' 'CUE named event parent: distinct refinement ID, dependency-owned binding, stock package parity.'
