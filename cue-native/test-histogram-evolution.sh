#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
model=cue-native/registry.cue
cat >"$tmp/base.cue" <<'CUE'
package registry
publication: schema_url: "https://example.test/schemas/1.0.0"
registry: metrics: "demo.latency": {
	instrument: "histogram"
	unit: "s"
	stability: "stable"
	brief: "Demo latency."
}
CUE
sed 's/1\.0\.0/2.0.0/' "$tmp/base.cue" >"$tmp/head.cue"
for side in base head; do "$cue_bin" vet -c "$model" "$tmp/$side.cue"; done
"$cue_bin" export "$model" "$tmp/base.cue" -e resolvedRegistry >"$tmp/base.json"
"$cue_bin" import -p registry -l evolutionBaseline: "$tmp/base.json" -o "$tmp/baseline.cue"
cat >"$tmp/map.cue" <<'CUE'
package registry
evolutionMapping: {
	baseline: "https://example.test/schemas/1.0.0"
	head: "https://example.test/schemas/2.0.0"
	mode: "rollout_only"
	rollout: {reason: "Removed boundary cannot be reconstructed.", checkpoint: "before-cutover"}
	histogram_coarsening: {metric: "demo.latency", from_bounds: [1, 2], to_bounds: [2]}
}
CUE
run() {
    action=$1; head=$2; mapping=$3
    shift 3
    "$cue_bin" "$action" "$model" cue-native/evolution.cue cue-native/evolution-from-registry.cue "$tmp/baseline.cue" \
        "$tmp/$head.cue" "$tmp/$mapping.cue" "$@"
}
run vet head map -c
run export head map -e evolutionPlan >"$tmp/plan.json"

python3 - "$tmp" <<'PY'
from bisect import bisect_left
from decimal import Decimal
from pathlib import Path
import json
import sys

tmp = Path(sys.argv[1])
plan = json.loads((tmp / "plan.json").read_text())
assert plan["mode"] == "rollout_only" and "reverse" not in plan
assert plan["mapped_metrics"] == 1
assert plan["histogram_coarsening"] == dict(metric="demo.latency", from_bounds=[1, 2], to_bounds=[2])
assert plan["rollout"]["checkpoint"] == "before-cutover"

def point(samples, bounds, start=10, end=20):
    # Independent computation from observations, not the coarsening algorithm.
    counts = [0] * (len(bounds) + 1)
    for v in samples:
        counts[bisect_left(bounds, v)] += 1
    return dict(temporality="delta", start_unix_nano=start, time_unix_nano=end,
                attributes={"service": "checkout"}, bounds=bounds, bucket_counts=counts,
                count=len(samples), sum=float(sum(samples)), min=min(samples), max=max(samples))

def save(name, direction, schema, payload, metric="demo.latency"):
    value = dict(schema_url="https://example.test/schemas/" + schema, metric=metric, payload=payload)
    record = dict(direction=direction, value=value)
    (tmp / (name + ".cue")).write_text("package registry\nevolutionRecord: " + json.dumps(record) + "\n")
    return value

first = [0, Decimal("0.5"), Decimal("1.5"), 2, 3]
second = [0, 1, 1, 2, 3]
a, b = point(first, [1, 2]), point(second, [1, 2])
assert a["bucket_counts"] == [2, 2, 1]
assert b["bucket_counts"] == [3, 1, 1]
direct = point(first, [2])
assert direct == point(second, [2]) and direct["bucket_counts"] == [4, 1]
v1 = save("first", "forward", "1.0.0", a)
save("second", "forward", "1.0.0", b)
expected = save("valid-v2-reverse", "reverse", "2.0.0", direct)
(tmp / "expected.json").write_text(json.dumps(expected))
# Probe the right-tail merge and preservation of bucket order.
right_tail = save("right-tail", "reverse", "2.0.0", point(first, [1]))
(tmp / "tail.json").write_text(json.dumps(right_tail))
all_buckets = save("all-buckets", "reverse", "2.0.0", point(first, []))
(tmp / "all.json").write_text(json.dumps(all_buckets))
# This point was written natively after cutover, not by mapping v1 data.
post = point([0, Decimal("1.25"), 2, 4], [2], 20, 30)
assert post["bucket_counts"] == [3, 1] and post["sum"] == 7.25
assert post["start_unix_nano"] == a["time_unix_nano"]
post_v2 = save("after-cutover-reverse", "reverse", "2.0.0", post)
checkpoint = tmp / "checkpoint.json"
checkpoint.write_text(json.dumps([v1]))
restored = json.loads(checkpoint.read_text())
assert restored == [v1]  # The pre-cutover bytes are recoverable.
def identity(record):
    payload = record["payload"]
    return (record["metric"], tuple(payload["attributes"].items()),
            payload["start_unix_nano"], payload["time_unix_nano"])
assert {identity(p) for p in [expected, post_v2]} - {identity(p) for p in restored} == {identity(post_v2)}

save("bad-shape", "forward", "1.0.0", dict(a, bucket_counts=[5]))
save("bad-count", "forward", "1.0.0", dict(a, count=6))
save("negative-count", "forward", "1.0.0", dict(a, bucket_counts=[-1, 5, 1]))
save("absent-count", "forward", "1.0.0", {k: v for k, v in a.items() if k != "count"})
save("absent-bounds", "forward", "1.0.0", {k: v for k, v in a.items() if k != "bounds"})
save("wrong-bounds", "forward", "1.0.0", dict(a, bounds=[1, 3]))
save("unsupported-field", "forward", "1.0.0", dict(a, exemplars=[]))
save("wrong-schema", "forward", "2.0.0", a)
save("wrong-metric", "forward", "1.0.0", a, "other")
PY

for sample in first second; do
    run export head map "$tmp/$sample.cue" -e evolvedMetric >"$tmp/$sample.json"
done
sed 's/to_bounds: \[2\]/to_bounds: [1]/' "$tmp/map.cue" >"$tmp/tail.cue"
sed 's/to_bounds: \[2\]/to_bounds: []/' "$tmp/map.cue" >"$tmp/all.cue"
for sample in tail all; do
    run export head "$sample" "$tmp/first.cue" -e evolvedMetric >"$tmp/$sample-result.json"
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

p = Path(sys.argv[1])
for expected, results in [("expected", ["first", "second"]), ("tail", ["tail-result"]), ("all", ["all-result"])]:
    for result in results:
        assert json.loads((p / f"{result}.json").read_text()) == json.loads((p / f"{expected}.json").read_text())
PY

reject() {
    if run export "$@" >"$tmp/unsafe.json" 2>"$tmp/refusal"; then
        echo "Histogram evolution unexpectedly accepted: $*" >&2
        exit 1
    fi
    test ! -s "$tmp/unsafe.json"
}
for sample in valid-v2-reverse after-cutover-reverse bad-shape bad-count negative-count absent-count absent-bounds wrong-bounds unsupported-field wrong-schema wrong-metric; do
    reject head map "$tmp/$sample.cue" -e evolvedMetric
done
sed 's/instrument: "histogram"/instrument: "counter"/' "$tmp/head.cue" >"$tmp/counter.cue"
reject counter map -e evolutionPlan
sed 's/to_bounds: \[2\]/to_bounds: [1.5]/' "$tmp/map.cue" >"$tmp/shift.cue"
sed 's/to_bounds: \[2\]/to_bounds: [1, 2]/' "$tmp/map.cue" >"$tmp/identity.cue"
sed 's/from_bounds: \[1, 2\]/from_bounds: [2, 2]/' "$tmp/map.cue" >"$tmp/duplicate.cue"
sed 's/from_bounds: \[1, 2\]/from_bounds: [2, 1]/' "$tmp/map.cue" >"$tmp/descending.cue"
sed 's/mode: "rollout_only"/mode: "reversible"/; /rollout: {/d' "$tmp/map.cue" >"$tmp/reversible.cue"
sed '/histogram_coarsening:/d' "$tmp/map.cue" >"$tmp/missing-map.cue"
sed '/rollout: {/d' "$tmp/map.cue" >"$tmp/no-rollout.cue"
sed 's/, checkpoint: "before-cutover"//' "$tmp/map.cue" >"$tmp/no-checkpoint.cue"
sed 's/"before-cutover"/""/' "$tmp/map.cue" >"$tmp/empty-checkpoint.cue"
sed '/histogram_coarsening:/a\    metric_renames: [{from: "demo.latency", to: "demo.other"}]' "$tmp/map.cue" >"$tmp/ambiguous.cue"
for mapping in shift identity duplicate descending reversible missing-map no-rollout no-checkpoint empty-checkpoint ambiguous; do
    reject head "$mapping" -e evolutionPlan
    reject head "$mapping" "$tmp/first.cue" -e evolvedMetric
done
printf '%s\n' 'CUE evolution: histogram coarsening matches direct observations, with an explicit non-injective forward mapping and no rollback.'
