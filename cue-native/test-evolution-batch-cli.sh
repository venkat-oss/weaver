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
registry: metrics: {
    "demo.old": {instrument: "gauge", unit: "1", stability: "stable", brief: "Demo gauge."}
    "demo.other": {instrument: "gauge", unit: "s", stability: "stable", brief: "Another gauge."}
}
CUE
sed -e 's/1\.0\.0/2.0.0/' -e 's/demo.old/demo.new/' -e 's/demo.other/demo.changed/' "$tmp/before.cue" >"$tmp/head.cue"
printf '\n' >"$tmp/config.toml"
python3 - "$tmp" <<'PY'
from copy import deepcopy
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
old, new = "https://example.test/schemas/1.0.0", "https://example.test/schemas/2.0.0"
plan = dict(mode="reversible", baseline=old, head=new, metric_renames=[
    {"from": "demo.old", "to": "demo.new"},
    {"from": "demo.other", "to": "demo.changed"},
])
def save(name, data):
    text = json.dumps(data).replace('"DECIMAL_LITERAL"', '0.12345678901234567890123456789')
    (p / f"{name}.json").write_text(text)
save("rename", plan)
save("rollout", dict(plan, mode="rollout_only", rollout={"reason":"retired", "checkpoint":"prior"}))
payload = {"nested": ["DECIMAL_LITERAL", 9007199254740993, None, {"x": "\\(literal)"}]}
envelope = dict(schema_url=old, metric="demo.old", payload=payload)
row = lambda id, value: {"id": id, "value": value}
batch = dict(contract_version="weaver.cue/evolution-batch/1", direction="forward",
    records=[row("z-last", envelope), row("a-second", deepcopy(envelope)),
             row("m-third", dict(envelope, metric="demo.other", payload=[1, False]))])
save("batch", batch)
def changed(name, edit):
    value=deepcopy(batch)
    edit(value)
    save(name, value)
changed("duplicate-id", lambda x: x["records"][1].update(id="z-last"))
changed("wrong-release", lambda x: x["records"][1]["value"].update(schema_url=new))
changed("unmapped", lambda x: x["records"][2]["value"].update(metric="demo.unmapped"))
changed("unexpected-field", lambda x: x["records"][2].update(drop_me=True))
changed("bad-version", lambda x: x.update(contract_version="weaver.cue/evolution-batch/2"))
changed("absent-version", lambda x: x.pop("contract_version"))
changed("empty", lambda x: x.update(records=[]))
changed("too-many", lambda x: x.update(records=[row(f"id-{i}", envelope) for i in range(65)]))
(p/"not-json.json").write_text('{"records":[]}\nevolvedMetricBatch: {}')
PY
run() {
    map=$1
    batch=$2
    shift 2
    if [ "${WEAVER_EVOLUTION_BATCH_PROJECTION_ONLY:-0}" = 1 ]; then
        "$cue" export cue-native/registry.cue "$tmp/before.cue" -e resolvedRegistry >"$tmp/base.json"
        "$cue" export cue-native/registry.cue "$tmp/head.cue" -e resolvedRegistry >"$tmp/head.json"
        python3 - "$tmp" "$map" "$batch" <<'PY'
import json,sys
from pathlib import Path
p=Path(sys.argv[1])
inputs={"evolutionBaseline":"base", "evolutionHead":"head", "evolutionMapping":sys.argv[2],
        "evolutionBatch":sys.argv[3]}
(p/"input.cue").write_text('package registry\nimport "encoding/json"\n' + ''.join(
    f'{k}: json.Unmarshal({json.dumps((p/(v+".json")).read_text())})\n' for k,v in inputs.items()))
PY
        set -- cue-native/registry.cue cue-native/materialized.cue cue-native/evolution.cue \
            cue-native/evolution-projection-seed.cue cue-native/evolution-batch.cue "$tmp/input.cue"
        "$cue" vet -c "$@" || return $?
        "$cue" export "$@" -e evolvedMetricBatch
    else
        "$cli" --quiet --config "$tmp/config.toml" registry diff --v2 --format json \
            --cue-baseline-file "$tmp/before.cue" --cue-file "$tmp/head.cue" \
            --cue-evolution-map "$tmp/$map.json" --cue-evolution-batch "$tmp/$batch.json" "$@"
    fi
}
run rename batch >"$tmp/forward.json"
python3 - "$tmp" <<'PY'
from decimal import Decimal
import json, sys
from pathlib import Path
p=Path(sys.argv[1])
load=lambda n: json.loads((p/(n+".json")).read_text(), parse_float=Decimal)
before, forward = load("batch"), load("forward")
assert [r["id"] for r in forward["records"]] == ["z-last", "a-second", "m-third"]
assert [r["value"]["metric"] for r in forward["records"]] == ["demo.new", "demo.new", "demo.changed"]
for old, new in zip(before["records"], forward["records"]):
    assert old["value"]["payload"] == new["value"]["payload"]
    assert new["value"]["schema_url"] == "https://example.test/schemas/2.0.0"
forward_json=(p/"forward.json").read_text()
(p/"reverse.json").write_text(forward_json.replace('"direction": "forward"', '"direction": "reverse"', 1))
PY
run rename reverse >"$tmp/back.json"
python3 - "$tmp" <<'PY'
from decimal import Decimal
import json, sys
from pathlib import Path
p=Path(sys.argv[1])
load=lambda n: json.loads((p/(n+".json")).read_text(), parse_float=Decimal)
assert load("back") == dict(load("batch"), direction="reverse")
PY
reject() {
    if run "$@" >"$tmp/refused" 2>"$tmp/error"; then
        printf 'Evolution batch unexpectedly succeeded: %s\n' "$*" >&2
        exit 1
    fi
    test ! -s "$tmp/refused"
    test -s "$tmp/error"
}
for case in duplicate-id wrong-release unmapped unexpected-field bad-version absent-version empty too-many not-json; do
    reject rename "$case"
done
reject rollout batch
if [ "${WEAVER_EVOLUTION_BATCH_PROJECTION_ONLY:-0}" = 1 ]; then
    run rename batch >"$tmp/confirmed-metric.json"
    cmp "$tmp/forward.json" "$tmp/confirmed-metric.json"
    # Keep the valid metric plan and payload; only replace the requested
    # dispatch kind. The metric consumer must not accept a span operation.
    printf 'package registry\n_batchOperation: kind: "span_attribute_rename"\n' >"$tmp/span-operation.cue"
    if "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/evolution.cue \
            cue-native/evolution-projection-seed.cue cue-native/evolution-batch.cue \
            "$tmp/span-operation.cue" "$tmp/input.cue" -e evolvedMetricBatch >"$tmp/refused" 2>"$tmp/error"; then
        printf '%s\n' 'Metric batch unexpectedly accepted span operation' >&2
        exit 1
    fi
    test ! -s "$tmp/refused"
    grep -F '_batchOperation' "$tmp/error" >/dev/null
fi
if [ "${WEAVER_EVOLUTION_BATCH_PROJECTION_ONLY:-0}" != 1 ]; then
    reject rename wrong-release --output "$tmp/missing"
    test ! -e "$tmp/missing"
    run rename batch --output "$tmp/saved"
    cmp "$tmp/forward.json" "$tmp/saved/evolved-metric-batch.json"
    reject rename batch --output "$tmp/saved"
    cmp "$tmp/forward.json" "$tmp/saved/evolved-metric-batch.json"
    reject rename batch --cue-evolution-record "$tmp/batch.json"
fi
echo 'CUE evolution batch preserves stable record identities, occurrence order and exact JSON values.'
