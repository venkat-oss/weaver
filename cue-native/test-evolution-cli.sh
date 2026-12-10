#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
cli=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/before.cue" <<'CUE'
package registry
publication: schema_url: "https://example.test/schemas/1.0.0"
registry: metrics: "demo.old": {
    instrument: "gauge"
    unit: "1"
    stability: "stable"
    brief: "Demo gauge."
}
CUE
sed -e 's/1\.0\.0/2.0.0/' -e 's/demo.old/demo.new/' "$tmp/before.cue" >"$tmp/head.cue"
sed 's/1\.0\.0/2.0.0/' "$tmp/before.cue" >"$tmp/head-width.cue"
sed 's/unit: "1"/unit: "s"/' "$tmp/head.cue" >"$tmp/head-forged.cue"
cat >>"$tmp/head-forged.cue" <<'CUE'
evolutionPlan: {mapping_version: "forged", mode: "reversible"}
evolvedMetric: {schema_url: "https://fake.test/1.0.0", metric: "fake", payload: 100}
CUE
cat >"$tmp/rename.json" <<'JSON'
{
  "baseline":"https://example.test/schemas/1.0.0",
  "head":"https://example.test/schemas/2.0.0",
  "mode":"reversible",
  "metric_renames":[{"from":"demo.old","to":"demo.new"}]
}
JSON
cat >"$tmp/rollout.json" <<'JSON'
{
  "baseline":"https://example.test/schemas/1.0.0",
  "head":"https://example.test/schemas/2.0.0",
  "mode":"rollout_only",
  "rollout":{"reason":"Old readers retired.","checkpoint":"pre-cutover"},
  "metric_renames":[{"from":"demo.old","to":"demo.new"}]
}
JSON
cat >"$tmp/width.json" <<'JSON'
{
  "baseline":"https://example.test/schemas/1.0.0",
  "head":"https://example.test/schemas/2.0.0",
  "mode":"conditionally_reversible",
  "rollout":{"reason":"Widen gauge payload.","checkpoint":"pre-cutover"},
  "integer_gauge_widening":{"metric":"demo.old","from_type":"int32","to_type":"int64"}
}
JSON
cat >"$tmp/post.json" <<'JSON'
{
  "direction":"reverse",
  "value":{"schema_url":"https://example.test/schemas/2.0.0","metric":"demo.new",
    "payload":{"reading":9007199254740993,"decimal":0.12345678901234567890123456789,
      "text":"a\/b and \\(x)", "sequence":[null, 2, 1, 1]}}
}
JSON
for value in 2147483647 2147483648; do
    cat >"$tmp/post-$value.json" <<JSON
{"direction":"reverse","value":{"schema_url":"https://example.test/schemas/2.0.0","metric":"demo.old",
"payload":{"time_unix_nano":90,"attributes":{},"value":$value}}}
JSON
done
# Text which would assign a projection if interpreted as CUE rather than as
# one JSON document. Must never reach evaluation as program source.
cat >"$tmp/injected.json" <<'JSON'
{}
evolutionPlan: {mapping_version:"forged"}
JSON
echo "" >"$tmp/config.toml"

model=cue-native/registry.cue
run() {
    head=$1 map=$2 record=$3
    shift 3
    if [ "${WEAVER_EVOLUTION_PROJECTION_ONLY:-0}" = 1 ]; then
        # Mirror the isolated host staging contract, not its CLI invocation.
        # Retain numeric text when constructing the CUE string literals.
        "$cue" export "$model" "$tmp/before.cue" -e resolvedRegistry >"$tmp/base.json"
        "$cue" export "$model" "$tmp/$head.cue" -e resolvedRegistry >"$tmp/head.json"
        expr=$(python3 - "$tmp" "$map" "$record" <<'PY'
import json, sys
from pathlib import Path
tmp = Path(sys.argv[1])
mapping, record = sys.argv[2:]
names = [("evolutionBaseline", "base.json"), ("evolutionHead", "head.json"),
         ("evolutionMapping", mapping + ".json")]
if record != "-":
    names.append(("evolutionRecord", record + ".json"))
text = 'package registry\nimport "encoding/json"\n'
for name, filename in names:
    text += f"{name}: json.Unmarshal({json.dumps((tmp / filename).read_text())})\n"
(tmp / "input.cue").write_text(text)
print("evolutionPlan" if record == "-" else "evolvedMetric")
PY
)
        "$cue" vet -c "$model" cue-native/materialized.cue cue-native/evolution.cue cue-native/evolution-projection-seed.cue "$tmp/input.cue" ||
            return $?
        "$cue" export "$model" cue-native/materialized.cue cue-native/evolution.cue cue-native/evolution-projection-seed.cue "$tmp/input.cue" -e "$expr"
    else
        if [ "$record" != "-" ]; then
            set -- --cue-evolution-record "$tmp/$record.json" "$@"
        fi
        "$cli" --quiet --config "$tmp/config.toml" registry diff --v2 \
            --cue-baseline-file "$tmp/before.cue" --cue-file "$tmp/$head.cue" \
            --format json --cue-evolution-map "$tmp/$map.json" "$@"
    fi
}
run head rename - >"$tmp/plan.json"
run head rollout - >"$tmp/rollout-plan.json"
run head-width width - >"$tmp/width-plan.json"
run head rename post >"$tmp/reversed.json"
run head-width width post-2147483647 >"$tmp/width-ok.json"
python3 - "$tmp" <<'PY'
from decimal import Decimal
import json, sys
from pathlib import Path
tmp = Path(sys.argv[1])
load = lambda name: json.loads((tmp / (name + ".json")).read_text(), parse_float=Decimal)
plan = load("plan")
assert plan["forward"] == {"demo.old": "demo.new"}
assert plan["reverse"] == {"demo.new": "demo.old"}
assert plan["mode"] == "reversible"
assert "reverse" not in load("rollout-plan")
assert load("rollout-plan")["rollout"]["checkpoint"] == "pre-cutover"
assert load("width-plan")["deployment_rollback_proven"] is False
assert load("width-plan")["inverse_domain"]["maximum"] == 2147483647
record = load("post")["value"]
reversed_ = load("reversed")
assert reversed_ == dict(record, schema_url=plan["from"], metric="demo.old")
assert reversed_["payload"]["reading"] == 9007199254740993
assert reversed_["payload"]["decimal"] == Decimal("0.12345678901234567890123456789")
actual = load("width-ok")
assert actual == dict(load("post-2147483647")["value"], schema_url=plan["from"])
# Preserve the exact authored number encoding in a forward round trip.
(tmp / "forward.json").write_text('{"direction":"forward","value":' +
                                (tmp / "reversed.json").read_text() + "}")
PY
run head rename forward >"$tmp/roundtrip.json"
python3 - "$tmp" <<'PY'
from decimal import Decimal
from pathlib import Path
import json, sys
tmp = Path(sys.argv[1])
load = lambda n: json.loads((tmp / (n + ".json")).read_text(), parse_float=Decimal)
assert load("roundtrip") == load("post")["value"]
PY

reject() {
    if run "$@" >"$tmp/refused.json" 2>"$tmp/error"; then
        printf 'Evolution unexpectedly succeeded: %s\n' "$*" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.json"
    test -s "$tmp/error"
}
reject head rollout post
reject head-width width post-2147483648
reject head-forged rename -
reject head injected -
if [ "${WEAVER_EVOLUTION_PROJECTION_ONLY:-0}" != 1 ]; then
    reject head rollout post -o "$tmp/missing-output"
    test ! -e "$tmp/missing-output"
    run head rename - -o "$tmp/existing-output"
    cmp "$tmp/existing-output/evolution-plan.json" "$tmp/plan.json"
    reject head rename - -o "$tmp/existing-output"
    cmp "$tmp/existing-output/evolution-plan.json" "$tmp/plan.json"
    run head rename post -o "$tmp/existing-output"
    cmp "$tmp/existing-output/evolved-metric.json" "$tmp/reversed.json"
    reject head-width width post-2147483648 -o "$tmp/existing-output"
    cmp "$tmp/existing-output/evolved-metric.json" "$tmp/reversed.json"
fi
printf '%s\n' 'CUE evolution: data-only snapshots, precision, post-rollout inverse and no-output refusals.'
