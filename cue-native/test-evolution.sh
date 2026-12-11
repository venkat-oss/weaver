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
publication: schema_url: "https://example.test/schemas/1.0.0"
registry: metrics: "demo.old": {
	instrument: "counter"
	unit: "1"
	stability: "stable"
	brief: "Demo."
}
CUE
sed -e 's/1\.0\.0/1.1.0/' -e 's/demo.old/demo.new/' "$tmp/base.cue" >"$tmp/head.cue"
for side in base head; do "$cue_bin" vet -c "$model" "$tmp/$side.cue"; done
"$cue_bin" export "$model" "$tmp/base.cue" -e resolvedRegistry >"$tmp/base.json"
"$cue_bin" import -p registry -l evolutionBaseline: "$tmp/base.json" -o "$tmp/baseline.cue"
cat >"$tmp/rename.cue" <<'CUE'
package registry
evolutionMapping: {
    baseline: "https://example.test/schemas/1.0.0"
    head: "https://example.test/schemas/1.1.0"
    metric_renames: [{from: "demo.old", to: "demo.new"}]
}
CUE
cat >"$tmp/reversible.cue" <<'CUE'
package registry
evolutionMapping: mode: "reversible"
CUE
cat >"$tmp/one-way.cue" <<'CUE'
package registry
evolutionMapping: {
	mode: "rollout_only"
	rollout: {reason: "Old reader retired.", checkpoint: "before-cutover"}
}
CUE
run() {
    action=$1; head=$2; mode=$3
    shift 3
    "$cue_bin" "$action" "$model" "$evolution" cue-native/evolution-from-registry.cue "$tmp/baseline.cue" "$tmp/$head.cue" \
        "$tmp/rename.cue" "$tmp/$mode.cue" "$@"
}
run vet head reversible -c
run export head reversible -e evolutionPlan >"$tmp/plan.json"
run vet head one-way -c
run export head one-way -e evolutionPlan >"$tmp/one-way.json"
python3 - "$tmp/plan.json" "$tmp/one-way.json" <<'PY'
import json, sys

normal, one_way = [json.load(open(path)) for path in sys.argv[1:]]
assert normal["mapped_metrics"] == 1
assert normal["forward"] == {"demo.old": "demo.new"}
assert normal["reverse"] == {"demo.new": "demo.old"}
assert one_way["forward"] == normal["forward"]
assert "reverse" not in one_way
assert one_way["rollout"]["checkpoint"] == "before-cutover"
PY

record() {
    printf 'package registry\nevolutionRecord: {direction: "%s", value: %s}\n' "$1" "$2" >"$3"
}
project() {
    run export head reversible "$1" -e evolvedMetric
}
for direction in forward reverse; do
    case "$direction" in
        forward) original='{"schema_url":"https://example.test/schemas/1.0.0","metric":"demo.old","payload":{"points":[3, 3, 1],"nullable":null}}'; inverse=reverse ;;
        reverse) original='{"schema_url":"https://example.test/schemas/1.1.0","metric":"demo.new","payload":{"points":[9, 2],"note":"written after rollout"}}'; inverse=forward ;;
    esac
    record "$direction" "$original" "$tmp/record.cue"
    project "$tmp/record.cue" >"$tmp/converted.json"
    python3 - "$original" "$direction" "$tmp/converted.json" <<'PY2'
import json, sys

before, direction = json.loads(sys.argv[1]), sys.argv[2]
after = json.load(open(sys.argv[3]))
name, version = ("demo.new", "1.1.0") if direction == "forward" else ("demo.old", "1.0.0")
assert after == {"schema_url": "https://example.test/schemas/" + version,
                 "metric": name, "payload": before["payload"]}
PY2
    record "$inverse" "$(cat "$tmp/converted.json")" "$tmp/record.cue"
    project "$tmp/record.cue" >"$tmp/returned.json"
    python3 - "$original" "$tmp/returned.json" <<'PY'
import json, sys
assert json.loads(sys.argv[1]) == json.load(open(sys.argv[2]))
PY
done

# Host routing must preserve the exact existing untagged metric envelope.
legacy_payload='{"schema_url":"https://example.test/schemas/1.0.0","metric":"demo.old","payload":{"reading":9007199254740993}}'
record forward "$legacy_payload" "$tmp/legacy-record.cue"
sed 's/^evolutionRecord:/evolutionRecordInput:/' "$tmp/legacy-record.cue" >"$tmp/cli-record.cue"
project "$tmp/legacy-record.cue" >"$tmp/legacy-result.json"
project "$tmp/cli-record.cue" >"$tmp/cli-result.json"
cmp "$tmp/legacy-result.json" "$tmp/cli-result.json"
run export head reversible "$tmp/cli-record.cue" -e evolutionRecordRoute --out text >"$tmp/route"
test "$(cat "$tmp/route")" = metric

reject() {
    head=$1; mode=$2; expression=$3
    shift 3
    if run export "$head" "$mode" "$@" -e "$expression" >"$tmp/unsafe.json" 2>"$tmp/refusal"; then
        echo "Evolution unexpectedly accepted: $head $mode $expression $*" >&2
        exit 1
    fi
    test ! -s "$tmp/unsafe.json"
}
sed 's/unit: "1"/unit: "s"/' "$tmp/head.cue" >"$tmp/bad-unit.cue"
reject bad-unit reversible evolutionPlan
sed 's/1\.1\.0/0.9.0/' "$tmp/head.cue" >"$tmp/older.cue"
reject older reversible evolutionPlan
sed 's/example.test/other.test/' "$tmp/head.cue" >"$tmp/other.cue"
reject other reversible evolutionPlan
# A matching input pin still cannot authorize nonascending or cross-lineage plans.
for invalid in older other; do
    case "$invalid" in
        older) sed 's/1\.1\.0/0.9.0/' "$tmp/rename.cue" ;;
        other) sed 's@example.test/schemas/1.1.0@other.test/schemas/1.1.0@' "$tmp/rename.cue" ;;
    esac >"$tmp/invalid-plan.cue"
    if "$cue_bin" export "$model" "$evolution" cue-native/evolution-from-registry.cue "$tmp/baseline.cue" "$tmp/$invalid.cue" \
        "$tmp/invalid-plan.cue" "$tmp/reversible.cue" -e evolutionPlan >/dev/null 2>&1; then
        echo "Invalid evolution lineage accepted: $invalid" >&2
        exit 1
    fi
done
# A second old metric must not map to an already claimed target.
sed 's/demo.old/demo.second/' "$tmp/base.cue" >"$tmp/extra-base.cue"
"$cue_bin" export "$model" "$tmp/base.cue" "$tmp/extra-base.cue" -e resolvedRegistry >"$tmp/extra.json"
"$cue_bin" import -p registry -l evolutionBaseline: "$tmp/extra.json" -o "$tmp/extra.cue"
sed 's/to: "demo.new"}]/to: "demo.new"}, {from: "demo.second", to: "demo.new"}]/' "$tmp/rename.cue" >"$tmp/many-to-one.cue"
if "$cue_bin" export "$model" "$evolution" cue-native/evolution-from-registry.cue "$tmp/extra.cue" "$tmp/head.cue" \
    "$tmp/many-to-one.cue" "$tmp/reversible.cue" -e evolutionPlan >/dev/null 2>&1; then
    echo 'Many-to-one evolution map accepted as reversible' >&2
    exit 1
fi
sed '/unit: "1"/a\    requirement_level: "recommended"' "$tmp/head.cue" >"$tmp/explicit.cue"
reject explicit reversible evolutionPlan
printf 'package registry\nevolutionMapping: mode: "rollout_only"\n' >"$tmp/no-checkpoint.cue"
reject head no-checkpoint evolutionPlan
record reverse '{"schema_url":"https://example.test/schemas/1.1.0","metric":"demo.new","payload":{}}' "$tmp/record.cue"
reject head one-way evolvedMetric "$tmp/record.cue"
record forward '{"schema_url":"https://example.test/schemas/1.1.0","metric":"demo.old","payload":{}}' "$tmp/record.cue"
reject head reversible evolvedMetric "$tmp/record.cue"
record forward '{"schema_url":"https://example.test/schemas/1.0.0","metric":"demo.unknown","payload":{}}' "$tmp/record.cue"
reject head reversible evolvedMetric "$tmp/record.cue"
# A partial inverse is a property of the gauge operation, not a rename mode.
sed 's/mode: "rollout_only"/mode: "conditionally_reversible"/' "$tmp/one-way.cue" >"$tmp/conditional-rename.cue"
reject head conditional-rename evolutionPlan
record forward '{"schema_url":"https://example.test/schemas/1.0.0","metric":"demo.old","payload":{}}' "$tmp/record.cue"
reject head conditional-rename evolvedMetric "$tmp/record.cue"
printf '%s\n' 'CUE evolution: checked metric rename, two round trips, rollout-only admission, and unsafe mapping refusals.'
