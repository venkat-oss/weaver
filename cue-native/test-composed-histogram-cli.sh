#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cli=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '\n' >"$tmp/config.toml"
cat >"$tmp/old.cue" <<'CUE'
package registry
publication: schema_url: "https://example.test/schemas/1.0.0"
registry: metrics: {
    "lab.old": {instrument: "histogram", unit: "s", stability: "stable", brief: "Latency."}
    "lab.other": {instrument: "histogram", unit: "s", stability: "stable", brief: "Other latency."}
}
CUE
sed -e 's/1\.0\.0/2.0.0/' -e 's/lab.old/lab.new/' "$tmp/old.cue" >"$tmp/middle.cue"
sed 's/2\.0\.0/3.0.0/' "$tmp/middle.cue" >"$tmp/new.cue"
python3 - "$tmp" <<'PY'
from bisect import bisect_left
from pathlib import Path
import json
import sys

root = Path(sys.argv[1])
def save(name, data):
    (root / (name + ".json")).write_text(json.dumps(data))
def url(version):
    return f"https://example.test/schemas/{version}.0.0"
rename = dict(
    baseline=url(1), head=url(2), mode="reversible",
    metric_renames=[{"from": "lab.old", "to": "lab.new"}],
)
coarsening = dict(
    baseline=url(2), head=url(3), mode="rollout_only",
    histogram_coarsening={"metric": "lab.new", "from_bounds": [1, 2], "to_bounds": [2]},
    rollout={"reason": "Lost interval cannot be reconstructed", "checkpoint": "before-coarsening"},
)
save("rename", rename)
save("coarsening", coarsening)
save("unrelated", dict(coarsening, histogram_coarsening=dict(coarsening["histogram_coarsening"], metric="lab.other")))
save("wrong-pin", dict(coarsening, baseline="https://example.test/schemas/2.1.0"))
save("missing-checkpoint", dict(coarsening, rollout={"reason": "No checkpoint"}))
def row(id_, version, samples, bounds, start=9007199254740993):
    counts = [0] * (len(bounds) + 1)
    for value in samples:
        counts[bisect_left(bounds, value)] += 1
    return dict(id=id_, value=dict(
        schema_url=url(version), metric="lab.old" if version == 1 else "lab.new",
        payload=dict(temporality="delta", start_unix_nano=start, time_unix_nano=start + 1,
                     attributes={"host": "lab"}, bounds=bounds, bucket_counts=counts,
                     count=len(samples), sum=sum(samples), min=min(samples), max=max(samples))))
def batch(direction, *rows):
    return dict(contract_version="weaver.cue/evolution-batch/1", direction=direction, records=rows)
a_samples, b_samples = [0, .5, 1.5, 2, 3], [0, 1, 1, 2, 3]
a, b = row("first", 1, a_samples, [1, 2]), row("second", 1, b_samples, [1, 2])
assert a["value"]["payload"]["bucket_counts"] != b["value"]["payload"]["bucket_counts"]
expected_a, expected_b = row("first", 3, a_samples, [2]), row("second", 3, b_samples, [2])
assert expected_a["value"] == expected_b["value"]
save("forward", batch("forward", a, b))
save("forward-expected", batch("forward", expected_a, expected_b))
save("reverse", batch("reverse", row("post-cutover", 3, [0, 1.25, 2, 4], [2], 9007199254740994)))
save("bad-tail", batch("forward", a, row("bad-tail-bounds", 1, b_samples, [1, 3])))
PY
if test "${1:-}" = --direct-only; then
    model=cue-native/registry.cue
    native=cue-native/evolution.cue
    seed=cue-native/evolution-projection-seed.cue
    for side in old middle new; do
        "$cue_bin" export "$model" "$tmp/$side.cue" -e resolvedRegistry >"$tmp/$side-snapshot.json"
    done
    overlay() {
        python3 - "$tmp" "$@" <<'PY'
from pathlib import Path
import json
import sys
tmp = Path(sys.argv[1])
print('package registry\nimport "encoding/json"')
for arg in sys.argv[2:]:
    name, file = arg.split("=", 1)
    print(f'{name}: json.Unmarshal({json.dumps((tmp / (file + ".json")).read_text())})')
PY
    }
    overlay evolutionBaseline=old-snapshot evolutionHead=middle-snapshot evolutionMapping=rename >"$tmp/first.cue"
    overlay evolutionBaseline=middle-snapshot evolutionHead=new-snapshot evolutionMapping=coarsening >"$tmp/next.cue"
    "$cue_bin" export "$model" "$native" "$seed" "$tmp/first.cue" -e evolutionPlan >"$tmp/first-plan.json"
    "$cue_bin" export "$model" "$native" "$seed" "$tmp/next.cue" -e evolutionPlan >"$tmp/next-plan.json"
    overlay _first=first-plan _next=next-plan >"$tmp/join.cue"
    "$cue_bin" vet -c "$model" "$seed" cue-native/evolution-composition.cue "$tmp/join.cue"
    test "$("$cue_bin" export "$model" "$seed" cue-native/evolution-composition.cue "$tmp/join.cue" -e compositionMode)" = '"rollout_only"'
    overlay evolutionBatch=forward >"$tmp/batch.cue"
    "$cue_bin" export "$model" "$native" "$seed" cue-native/evolution-batch.cue "$tmp/first.cue" "$tmp/batch.cue" -e evolvedMetricBatch >"$tmp/intermediate.json"
    overlay evolutionBatch=intermediate >"$tmp/batch.cue"
    "$cue_bin" export "$model" "$native" "$seed" cue-native/evolution-batch.cue "$tmp/next.cue" "$tmp/batch.cue" -e evolvedMetricBatch >"$tmp/actual.json"
else
    run() {
        map=$1
        batch=$2
        shift 2
        "$cli" --quiet --config "$tmp/config.toml" registry diff --v2 --format json \
            --cue-baseline-file "$tmp/old.cue" --cue-file "$tmp/new.cue" \
            --cue-evolution-middle-file "$tmp/middle.cue" --cue-evolution-map "$tmp/rename.json" \
            --cue-evolution-next-map "$tmp/$map.json" \
            --cue-evolution-batch "$tmp/$batch.json" --diagnostic-format json "$@"
    }
    run coarsening forward --cue-evolution-direction forward >"$tmp/actual.json"
fi
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys
root = Path(sys.argv[1])
assert json.loads((root / "actual.json").read_text()) == json.loads((root / "forward-expected.json").read_text())
PY
if test "${1:-}" = --direct-only; then exit 0; fi
refuse() {
    diagnostic=$1
    shift
    if run "$@" >"$tmp/stdout" 2>"$tmp/stderr"; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
    test ! -s "$tmp/stdout"
    grep -F "$diagnostic" "$tmp/stderr" >/dev/null || { cat "$tmp/stderr" >&2; exit 1; }
}
refuse 'rollout-only composed evolution has no rollback' coarsening missing --cue-evolution-direction reverse -o "$tmp/absent"
refuse 'rollout-only composed evolution has no rollback' coarsening missing -o "$tmp/absent"
refuse 'batch direction does not match' coarsening reverse --cue-evolution-direction forward -o "$tmp/absent"
refuse 'second-edge preflight failed' wrong-pin missing --cue-evolution-direction forward -o "$tmp/absent"
refuse 'second-edge preflight failed' missing-checkpoint missing --cue-evolution-direction forward -o "$tmp/absent"
refuse 'edge join preflight failed' unrelated missing --cue-evolution-direction forward -o "$tmp/absent"
refuse 'histogram-coarsening batch edge failed' coarsening bad-tail --cue-evolution-direction forward -o "$tmp/absent"
grep -F 'bad-tail-bounds' "$tmp/stderr" >/dev/null
test ! -e "$tmp/absent"
mkdir "$tmp/existing"
printf 'preserve this\n' >"$tmp/sentinel"
cp "$tmp/sentinel" "$tmp/existing/evolved-metric-batch.json"
refuse 'histogram-coarsening batch edge failed' coarsening bad-tail --cue-evolution-direction forward -o "$tmp/existing"
cmp "$tmp/sentinel" "$tmp/existing/evolved-metric-batch.json"
refuse 'evolved-metric-batch.json' coarsening forward --cue-evolution-direction forward -o "$tmp/existing"
cmp "$tmp/sentinel" "$tmp/existing/evolved-metric-batch.json"
test "$(find "$tmp/existing" -type f | wc -l)" -eq 1
printf '%s\n' 'Composed evolution: versioned rename then loss-aware bucket coarsening; no rollback or partial result.'
