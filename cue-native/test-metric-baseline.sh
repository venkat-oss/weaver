#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/base" "$tmp/head"
printf '# no overrides\n' >"$tmp/default.toml"
metrics() {
    printf 'file_format: definition/2\nmetrics:\n'
    while IFS=' ' read -r name stability instrument unit; do
        cat <<YAML
  - name: app.$name
    brief: Metric $name.
    stability: $stability
    instrument: $instrument
    unit: $unit
    requirement_level: recommended
YAML
    done
}
metrics >"$tmp/base/model.yaml" <<'ROWS'
changed stable counter s
same stable counter s
experimental development counter s
downgraded stable counter s
removed stable counter s
ROWS
metrics >"$tmp/head/model.yaml" <<'ROWS'
changed stable gauge ms
same stable counter s
experimental development gauge ms
downgraded development counter ms
added stable gauge ms
ROWS
# A stock comparison policy expressing just the two scoped public rules.
cat >"$tmp/oracle.rego" <<'REGO'
package comparison_after_resolution

import rego.v1

shape_fields := {"unit", "instrument"}

deny contains result if {
    some old in data.registry.metrics
    old.stability == "stable"
    some new in input.registry.metrics
    old.name == new.name
    some field in shape_fields
    old[field] != new[field]
    result := {
        "id": sprintf("compatibility_metric_changed_%s", [field]),
        "context": {sprintf("previous_%s", [field]): old[field], sprintf("current_%s", [field]): new[field]},
        "message": sprintf("Metric '%s' cannot change %s (was '%s', now: '%s')", [old.name, field, old[field], new[field]]),
        "level": "violation",
        "signal_type": "metric",
        "signal_name": old.name,
    }
}
REGO
printf 'package registry\npackagePolicy: metric_shape_changes: true\n' >"$tmp/policy.cue"
printf 'package registry\npackagePolicy: span_removals: true\n' >"$tmp/span-policy.cue"
cat >"$tmp/baseline-span.cue" <<'CUE'
package registry
registry: spans: "app.old_span": {
    kind: "internal"
    name: note: "A removed span."
    brief: "The old span."
    stability: "stable"
}
CUE
printf 'package registry\npackagePolicy: forbidden_required_metric_attributes: "unrelated.attr": true\n' >"$tmp/without-baseline-rules.cue"
printf 'package registry\n_policyBaselineFacts: {span_types: [], metrics: {}}\n' >"$tmp/fake.cue"
printf 'package registry\npolicyBaselineFacts: metrics: "app.added": {unit: "s", instrument: "counter", stability: "stable"}\n' >"$tmp/inject.cue"
printf 'package registry\n_policyBaselineFacts: metrics: "app.changed": {unit: "ms", instrument: "gauge", stability: "stable"}\n' >"$tmp/conflict.cue"
for side in base head; do
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source: \
        -e registry >"$tmp/$side.json"
    "$cue" import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
deny() {
    output=$1
    shift
    if "$@" >"$tmp/$output.json"; then
        printf 'Unexpected success: %s\n' "$output" >&2
        exit 1
    fi
}
check() {
    "$native" --quiet --config "$tmp/default.toml" registry check --v2 \
        --diagnostic-format json --diagnostic-stdout "$@"
}
deny stock "$stock" --quiet --config "$tmp/default.toml" registry check --v2 -r "$tmp/head" \
    --baseline-registry "$tmp/base" -p "$tmp/oracle.rego" --diagnostic-format json --diagnostic-stdout
deny native check --cue-file "$tmp/head.cue" --cue-policy-file "$tmp/policy.cue" --cue-baseline-file "$tmp/base.cue"
deny composed check --cue-file "$tmp/head.cue" --cue-policy-file "$tmp/policy.cue" --cue-file "$tmp/span-policy.cue" \
    --cue-baseline-file "$tmp/base.cue" --cue-baseline-file "$tmp/baseline-span.cue"
check --cue-file "$tmp/head.cue" --cue-policy-file "$tmp/policy.cue" --cue-baseline-file "$tmp/head.cue"
check --cue-file "$tmp/head.cue" --cue-policy-file "$tmp/without-baseline-rules.cue" --cue-baseline-file "$tmp/base.cue"
deny missing check --cue-file "$tmp/head.cue" --cue-policy-file "$tmp/policy.cue"
deny fake check --cue-file "$tmp/head.cue" --cue-file "$tmp/fake.cue" --cue-policy-file "$tmp/policy.cue"
deny conflict check --cue-file "$tmp/head.cue" --cue-policy-file "$tmp/policy.cue" \
    --cue-file "$tmp/conflict.cue" --cue-baseline-file "$tmp/base.cue"
deny inject check --cue-file "$tmp/head.cue" --cue-policy-file "$tmp/policy.cue" \
    --cue-baseline-file "$tmp/base.cue" --cue-baseline-file "$tmp/inject.cue"
deny package "$native" --quiet --config "$tmp/default.toml" registry package --v2 \
    --resolved-registry-uri resolved.yaml -o "$tmp/no-package" --diagnostic-format json --diagnostic-stdout \
    --cue-file "$tmp/head.cue" --cue-file "$tmp/fake.cue" --cue-policy-file "$tmp/policy.cue" \
    --cue-file cue-native/testdata/package/publication.cue
test ! -e "$tmp/no-package"
for case in missing fake package; do
    grep -F 'metric_shape_changes_requires_CUE_baseline' "$tmp/$case.json" >/dev/null
done
grep -F '_policyBaselineFacts.metrics' "$tmp/conflict.json" >/dev/null
grep -F 'policyBaselineFacts.metrics' "$tmp/inject.json" >/dev/null

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def findings(case):
    data = json.loads((root / f"{case}.json").read_text())
    return sorted(
        (row["error"]["violation"] for row in data if "violation" in row["error"]),
        key=lambda item: (item["signal_name"], item["id"]),
    )

expected, actual = findings("stock"), findings("native")
assert actual == expected, (actual, expected)
assert [(f["signal_name"], f["id"], f["context"]) for f in actual] == [
    ("app.changed", "compatibility_metric_changed_instrument",
     {"previous_instrument": "counter", "current_instrument": "gauge"}),
    ("app.changed", "compatibility_metric_changed_unit",
     {"previous_unit": "s", "current_unit": "ms"}),
    ("app.downgraded", "compatibility_metric_changed_unit",
     {"previous_unit": "s", "current_unit": "ms"}),
], actual
combined = findings("composed")
assert [f for f in combined if f["signal_type"] == "metric"] == actual
remaining, = [f for f in combined if f["signal_type"] == "span"]
assert (remaining["signal_name"], remaining["id"]) == ("app.old_span", "compatibility_span_missing")
for case in ("missing", "fake", "conflict", "inject", "package"):
    assert not findings(case), case
PY
printf '%s\n' 'CUE metric baseline: stock-equivalent shape findings use actual baseline snapshots.'
