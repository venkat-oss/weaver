#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/registry"
: > "$tmp/config.toml"
cat > "$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/metric-points-replay/1.0.0
stability: stable
YAML
cat > "$tmp/registry/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: string
    stability: stable
    brief: Example dimension.
metrics:
  - name: lab.good
    instrument: counter
    unit: '1'
    stability: stable
    brief: Example counter.
    requirement_level: recommended
    attributes:
      - ref: lab.code
        requirement_level: required
YAML
cat > "$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/metric-points-replay/1.0.0"
CUE
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/registry/model.yaml" \
    -l source: -e registry > "$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
points = [
    {"value": 9007199254740993, "attributes": [
        {"name": "lab.code", "value": "first"}, {"name": "foreign.Bad", "value": True},
    ]},
    {"value": 0.125, "attributes": [{"name": "foreign.Bad", "value": 7}]},
]
samples = [{"metric": {"name": name, "instrument": "counter", "unit": "1", "data_points": points}}
           for name in ("lab.good", "unknown.Bad")]

def write(name, rows):
    (root / f"{name}.json").write_text(json.dumps(rows) + "\n")

write("samples", samples)
base = {"name": "lab.good", "instrument": "counter", "unit": "1"}
for name, row in {
    "arrays": dict(base, data_points=[{"value": 1, "attributes": [{"name": "lab.code", "value": [1]}]}]),
    "malformed": dict(base, data_points=[{"value": "1", "attributes": []}]),
    "unsigned-overflow": dict(base, data_points=[{"value": 9223372036854775808, "attributes": []}]),
    "exemplar": dict(base, data_points=[{
        "value": 1, "attributes": [], "exemplars": [{
            "filtered_attributes": [], "value": 1, "timestamp": "2026-01-01T00:00:00Z",
            "span_id": "01", "trace_id": "02",
        }],
    }]),
    "too-many": dict(base, data_points=[{"value": 1, "attributes": []}] * 33),
    "too-many-attrs": dict(base, data_points=[{
        "value": 1, "attributes": [{"name": "lab.code", "value": "x"}] * 33,
    }]),
    "incompatible": dict(base, instrument="histogram", data_points=[{"value": 1, "attributes": []}]),
}.items():
    write(name, samples + [{"metric": row}])
PY

stock_result=0
"$stock" --quiet --config "$tmp/config.toml" registry live-check --v2 --skip-policies \
    -r "$tmp/registry" --input-source "$tmp/samples.json" --input-format json --format json \
    >"$tmp/stock.json" 2>"$tmp/stock.err" || stock_result=$?
[ "$stock_result" = 1 ] || { cat "$tmp/stock.err" >&2; exit 1; }

native_run() {
    "$native" --quiet --config "$tmp/config.toml" registry live-check --v2 --skip-policies \
        --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" --cue-invalid-metric-format-advice \
        --diagnostic-format json --input-source "$tmp/$1.json" --input-format json --format json
}
if [ "${WEAVER_METRIC_POINTS_ORACLE_ONLY:-0}" != 1 ]; then
    native_result=0
    native_run samples >"$tmp/native.json" 2>"$tmp/native.err" || native_result=$?
    [ "$native_result" = "$stock_result" ] || { cat "$tmp/native.err" >&2; exit 1; }
    for shape in arrays malformed unsigned-overflow exemplar too-many too-many-attrs incompatible; do
        status=0
        native_run "$shape" >"$tmp/refused.json" 2>"$tmp/refused.err" || status=$?
        [ "$status" = 1 ]
        test ! -s "$tmp/refused.json"
        grep -Fq 'numeric data points' "$tmp/refused.err" || { cat "$tmp/refused.err" >&2; exit 1; }
    done
fi

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
decoder = json.JSONDecoder()

def canonical(value):
    if isinstance(value, dict):
        return {k: (sorted(v, key=lambda x: json.dumps(x, sort_keys=True)) if k == "all_advice"
                    else canonical(v)) for k, v in value.items()}
    if isinstance(value, list):
        return [canonical(v) for v in value]
    return value

def decode(path):
    text = path.read_text().lstrip()
    result = []
    while text:
        obj, offset = decoder.raw_decode(text)
        result.append(canonical(obj))
        text = text[offset:].lstrip()
    return result

known, unknown, stats = observed = decode(root / "stock.json")
assert known["metric"]["name"] == "lab.good" and unknown["metric"]["name"] == "unknown.Bad"
for row in (known, unknown):
    points = row["metric"]["data_points"]
    assert [point["value"] for point in points] == [9007199254740993, 0.125]
    assert type(points[0]["value"]) is int and type(points[1]["value"]) is float
    duplicate = [point["attributes"][-1] for point in points]
    assert [x["name"] for x in duplicate] == ["foreign.Bad", "foreign.Bad"]
    assert [type(x["value"]) for x in duplicate] == [bool, int]
    assert all(any(f["id"] == "invalid_format" for f in x["live_check_result"]["all_advice"])
               for x in duplicate)
known_missing = known["metric"]["data_points"][1]["live_check_result"]["all_advice"]
assert any("lab.code" in json.dumps(f) for f in known_missing), known_missing
assert {f["id"] for f in unknown["metric"]["live_check_result"]["all_advice"]} == {
    "invalid_format", "missing_metric",
}
known_lab = known["metric"]["data_points"][0]["attributes"][0]["live_check_result"]["all_advice"]
unknown_lab = unknown["metric"]["data_points"][0]["attributes"][0]["live_check_result"]["all_advice"]
assert not any(f["id"] == "extends_namespace" for f in known_lab), known_lab
extension, = [f for f in unknown_lab if f["id"] == "extends_namespace"]
assert extension["context"] == {"attribute_key": "lab.code", "namespace": "lab"}, extension
assert extension["signal_name"] == "unknown.Bad", extension
assert stats["advice_type_counts"]["invalid_format"] == 5, stats
if (root / "native.json").is_file():
    candidate = decode(root / "native.json")
    assert candidate == observed, (observed, candidate)
PY
printf '%s\n' 'CUE metric numeric data-point replay: stock findings, binding checks, per-occurrence advice and exact typed values.'
