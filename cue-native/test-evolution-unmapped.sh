#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
model=cue-native/registry.cue
evolution=cue-native/evolution.cue
cat >"$tmp/base.cue" <<'CUE'
package registry

publication: {
    schema_url: "https://example.test/schemas/1.0.0"
    description: "Checkout registry."
}
registry: {
    metrics: {
        "demo.old": {instrument: "counter", unit: "1", stability: "stable", brief: "Renamed metric."}
        "demo.kept": {instrument: "counter", unit: "1", stability: "stable", brief: "Unchanged metric."}
    }
    events: "demo.done": {stability: "stable", brief: "Done."}
}
CUE
sed -e 's/1\.0\.0/1.1.0/' -e 's/demo.old/demo.new/' "$tmp/base.cue" >"$tmp/head.cue"
"$cue_bin" export "$model" "$tmp/base.cue" -e resolvedRegistry >"$tmp/base.json"
"$cue_bin" import -p registry -l evolutionBaseline: "$tmp/base.json" -o "$tmp/baseline.cue"
cat >"$tmp/map.cue" <<'CUE'
package registry

evolutionMapping: {
    baseline: "https://example.test/schemas/1.0.0"
    head: "https://example.test/schemas/1.1.0"
    mode: "reversible"
    metric_renames: [{from: "demo.old", to: "demo.new"}]
}
CUE
cat >"$tmp/post-cutover.cue" <<'CUE'
package registry

evolutionRecord: {
    direction: "reverse"
    value: {
        schema_url: "https://example.test/schemas/1.1.0"
        metric: "demo.new"
        payload: {point: 9007199254740993, dimensions: ["blue", "green"], nullable: null}
    }
}
CUE
run() {
    head=$1
    shift
    "$cue_bin" export "$model" "$evolution" cue-native/evolution-from-registry.cue "$tmp/baseline.cue" "$tmp/$head.cue" "$tmp/map.cue" "$@"
}
"$cue_bin" vet -c "$model" "$evolution" cue-native/evolution-from-registry.cue "$tmp/baseline.cue" "$tmp/head.cue" "$tmp/map.cue" "$tmp/post-cutover.cue"
run head -e evolutionPlan >"$tmp/plan.json"
run head "$tmp/post-cutover.cue" -e evolvedMetric >"$tmp/record.json"
python3 - "$tmp/plan.json" "$tmp/record.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    assert json.load(source)["reverse"] == {"demo.new": "demo.old"}
with open(sys.argv[2]) as source:
    assert json.load(source) == {
        "schema_url": "https://example.test/schemas/1.0.0",
        "metric": "demo.old",
        "payload": {"point": 9007199254740993, "dimensions": ["blue", "green"], "nullable": None},
    }
PY

sed '/"demo.kept":/d' "$tmp/head.cue" >"$tmp/deleted.cue"
sed '/"demo.kept":/p; s/"demo.kept"/"demo.added"/' "$tmp/head.cue" >"$tmp/added.cue"
sed 's/Unchanged metric/Edited metric/' "$tmp/head.cue" >"$tmp/changed.cue"
sed '/"demo.kept":/s/brief:/requirement_level: "recommended", brief:/' "$tmp/head.cue" >"$tmp/presence.cue"
sed 's/Done\./Done differently./' "$tmp/head.cue" >"$tmp/event.cue"
sed 's/Checkout registry\./Changed publication./' "$tmp/head.cue" >"$tmp/publication.cue"
reject() {
    if run "$@" >"$tmp/unsafe" 2>"$tmp/error"; then
        printf 'Evolution unexpectedly accepted unqualified input: %s\n' "$*" >&2
        exit 1
    fi
    test ! -s "$tmp/unsafe"
}
for head in deleted added changed presence event publication; do
    # These are valid new registries, but not changes authorized by the map.
    "$cue_bin" vet -c "$model" "$tmp/$head.cue"
    reject "$head" -e evolutionPlan
    reject "$head" "$tmp/post-cutover.cue" -e evolvedMetric
done
sed '/metric:/d' "$tmp/post-cutover.cue" >"$tmp/malformed.cue"
reject head "$tmp/malformed.cue" -e evolvedMetric
printf '%s\n' 'CUE evolution: mapped rollback preserves a valid post-cutover record and refuses unlisted snapshot changes.'
