#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
fixture=cue-native/testdata/live-advice-namespace
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null

cp -r "$fixture/registry" "$tmp/registry"
cat >>"$tmp/registry/model.yaml" <<'YAML'
    attributes:
      - ref: lab.active
        requirement_level: recommended
YAML
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/registry/model.yaml"     -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/advice/1.0.0"
CUE
cp "$fixture/matcher.toml" "$tmp/base.toml"
cat >"$tmp/samples.json" <<'JSON'
[
  {"span":{"name":"advise-parent","kind":"internal","attributes":[{"name":"lab.active","value":"parent"}],"span_events":[
    {"name":"child","attributes":[{"name":"lab.active","value":"child"},{"name":"inner","value":3}]},
    {"name":"empty","attributes":[]},
    {"name":"child","attributes":[{"name":"lab.active","value":"another child"}]}
  ]}},
  {"span":{"name":"unmatched-parent","kind":"internal","attributes":[{"name":"lab.active","value":"second parent"}],"span_events":[
    {"name":"child","attributes":[{"name":"lab.active","value":"same name, third child"}]}
  ]}}
]
JSON
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys
p = Path(sys.argv[1])
samples = json.loads((p / "samples.json").read_text())
samples[1]["span"]["span_events"][0]["attributes"][0]["value"] = ["non", "scalar"]
(p / "array-input.json").write_text(json.dumps(samples))
PY
cp "$tmp/base.toml" "$tmp/event-matcher.toml"
cat >> "$tmp/event-matcher.toml" <<'TOML'

[[live-check.matchers]]
id = "must_not_silently_enable"
sample_type = "span_event"
when = 'name == "child"'
TOML
cat >"$tmp/forged.cue" <<'CUE'
package registry
_replayOccurrenceLookups: "span:0/event:0/attribute:0": {
  attributeKey: "lab.active"
  hit: true
}
CUE

expect() {
    label=$1
    want=$2
    shift 2
    status=0
    "$@" >"$tmp/$label.json" 2>"$tmp/$label.err" || status=$?
    if [ "$status" -ne "$want" ]; then
        cat "$tmp/$label.err" >&2
        printf '%s: expected exit %s, got %s
' "$label" "$want" "$status" >&2
        exit 1
    fi
}
stock_run() {
    "$stock" --quiet --config "$tmp/base.toml" registry live-check --v2 --skip-policies         -r "$tmp/registry" --input-source "$tmp/samples.json" --input-format json --format json "$@"
}
native_run() {
    config=$1
    input=$2
    shift 2
    "$native" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies         --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue"         --input-source "$tmp/$input.json" --input-format json --format json --diagnostic-format json "$@"
}
expect stock 1 stock_run
expect stock-global 1 stock_run --search-all-attributes
if [ "${WEAVER_ADVICE_ORACLE_ONLY:-0}" != 1 ]; then
    expect native 1 native_run base samples --cue-namespace-shape-advice --cue-illegal-namespace-advice
    expect native-global 1 native_run base samples --cue-namespace-shape-advice --cue-illegal-namespace-advice --search-all-attributes
    expect forged 1 native_run base samples --cue-namespace-shape-advice --cue-file "$tmp/forged.cue"
    expect array 1 native_run base array-input --cue-namespace-shape-advice
    expect unselected 1 native_run base samples --cue-skip-live-advice
    expect event-matcher 1 native_run event-matcher samples --cue-namespace-shape-advice

    grep -F '_replayOccurrenceLookups' "$tmp/forged.err" >/dev/null
    grep -F 'scalar replay attributes' "$tmp/array.err" >/dev/null
    grep -F 'spans without events or links' "$tmp/unselected.err" >/dev/null
    grep -F 'only span matchers' "$tmp/event-matcher.err" >/dev/null
    for rejected in forged array unselected event-matcher; do
        test ! -s "$tmp/$rejected.json"
    done
fi
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys

root = Path(sys.argv[1])
decoder = json.JSONDecoder()
ids = {"illegal_namespace", "missing_namespace", "extends_namespace"}

def report(label):
    text = (root / f"{label}.json").read_text()
    docs = []
    while text.strip():
        doc, end = decoder.raw_decode(text.lstrip())
        docs.append(doc)
        text = text.lstrip()[end:]
    assert len(docs) == 3, docs
    rows = []
    for doc in docs[:2]:
        span = doc["span"]
        rows.append([])
        for attrs in [span["attributes"]] + [ev["attributes"] for ev in span["span_events"]]:
            attr_rows = []
            rows[-1].append(attr_rows)
            for attr in attrs:
                fs = [f for f in attr["live_check_result"]["all_advice"] if f["id"] in ids]
                fs.sort(key=lambda f: f["id"])
                for f in fs:
                    assert (f["signal_type"], f["signal_name"]) == ("span", span["name"])
                attr_rows.append(fs)
    stats = docs[-1]["advice_type_counts"]
    return rows, {key: stats.get(key, 0) for key in ids}

stock, local_stats = report("stock")
global_, global_stats = report("stock-global")
assert local_stats == {"extends_namespace": 4, "illegal_namespace": 5, "missing_namespace": 1}
assert global_stats == {"extends_namespace": 0, "illegal_namespace": 5, "missing_namespace": 1}
assert [f["id"] for f in stock[0][0][0]] == ["illegal_namespace"]
assert [f["id"] for f in stock[0][1][0]] == ["extends_namespace", "illegal_namespace"]
assert [f["id"] for f in stock[0][1][1]] == ["missing_namespace"]
assert stock[0][2] == []
assert [f["id"] for f in stock[1][0][0]] == ["extends_namespace", "illegal_namespace"]
if (root / "native.json").exists():
    assert report("native") == (stock, local_stats)
    assert report("native-global") == (global_, global_stats)
PY
if [ "${WEAVER_ADVICE_ORACLE_ONLY:-0}" = 1 ]; then
    printf '%s\n' 'Pinned stock nested span-event lookup oracle passed.'
else
    printf '%s\n' 'Native nested span-event namespace replay matches stock for selected advice and refuses unsupported inputs before samples are emitted.'
fi
