#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/known" "$tmp/unknown"
cat > "$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/metric-replay/1.0.0"
CUE
: > "$tmp/all.toml"
cat > "$tmp/filtered.toml" <<'TOML'
[[live-check.finding_filters]]
exclude = ["invalid_format"]
TOML
python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
names = ["standalone", "lab.good", "bad__metric", "Bad.metric"]
for lane in ("known", "unknown"):
    (tmp / lane / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://test.example/metric-replay/1.0.0\n"
        "stability: stable\n"
    )
    (tmp / lane / "model.yaml").write_text("file_format: definition/2\nmetrics:\n" + "".join(
        f"  - name: {name}\n"
        "    instrument: counter\n"
        "    unit: '1'\n"
        "    stability: stable\n"
        "    brief: Example counter.\n"
        "    requirement_level: recommended\n"
        for name in (names if lane == "known" else names[:2])
    ))
samples = [{"metric": {"name": name, "instrument": "counter", "unit": "1"}} for name in names]
attribute = {"attribute": {"name": "lab.Bad", "value": "demo"}}
for filename, observed in {
    "mixed": samples + [attribute],
    "metrics": samples,
    "wrong-shape": samples + [{"span": {"name": "unqualified", "kind": "internal"}}],
    "data-points": samples + [{"metric": {
        "name": "lab.good", "instrument": "counter", "unit": "1",
        "data_points": [],
    }}],
    "array-value": samples + [{"attribute": {"name": "lab.Bad", "value": ["demo"]}}],
    "duplicates": samples + [samples[2], attribute, attribute],
    "empty": [],
}.items():
    (tmp / f"{filename}.json").write_text(json.dumps(observed) + "\n")

PYTHON
for lane in known unknown; do
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$lane/model.yaml" \
        -l source: -e registry > "$tmp/$lane/model.json"
    "$cue" import -p registry -l registry: "$tmp/$lane/model.json" -o "$tmp/$lane/model.cue"
done

expect() {
    label=$1
    want=$2
    shift 2
    status=0
    "$@" > "$tmp/$label.json" 2> "$tmp/$label.err" || status=$?
    if [ "$status" -ne "$want" ]; then
        cat "$tmp/$label.err" >&2
        printf '%s: expected exit %s, got %s\n' "$label" "$want" "$status" >&2
        exit 1
    fi
}
stock_run() {
    lane=$1; samples=$2; config=$3
    "$stock" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        -r "$tmp/$lane" --input-source "$tmp/$samples.json" --input-format json --format json
}
native_run() {
    lane=$1; samples=$2; config=$3
    shift 3
    "$native" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        --cue-file "$tmp/$lane/model.cue" --cue-file "$tmp/publication.cue" \
        --cue-invalid-metric-format-advice --diagnostic-format json --input-source "$tmp/$samples.json" \
        --input-format json --format json "$@"
}
compare() {
    name=$1; status=$2
    shift 2
    expect "stock-$name" "$status" stock_run "$@"
    if [ "${WEAVER_METRIC_ORACLE_ONLY:-0}" != 1 ]; then
        expect "native-$name" "$status" native_run "$@"
    fi
}
compare known 1 known mixed all
compare unknown 1 unknown mixed all
compare filtered 1 known mixed filtered
compare metrics-only 0 known metrics filtered
compare duplicates 1 known duplicates all
compare empty 0 known empty all
if [ "${WEAVER_METRIC_ORACLE_ONLY:-0}" != 1 ]; then
    for shape in wrong-shape data-points array-value; do
        expect "refused-$shape" 1 native_run known "$shape" all
        test ! -s "$tmp/refused-$shape.json"
        grep -q 'supports only standalone metrics without data points and standalone scalar attributes' "$tmp/refused-$shape.err"
    done
    expect conflict 2 native_run known mixed all --cue-otlp-spans
    test ! -s "$tmp/conflict.json"
fi

python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
decoder = json.JSONDecoder()

def read(prefix, label):
    text = (root / f"{prefix}-{label}.json").read_text().lstrip()
    samples = []
    while text:
        value, pos = decoder.raw_decode(text)
        text = text[pos:].lstrip()
        samples.append(value)
    counts = samples.pop()
    findings = []
    for sample in samples:
        kind, row = next(iter(sample.items()))
        results = row["live_check_result"]
        findings.append((kind, row["name"], {
            **results, "all_advice": sorted(results["all_advice"], key=lambda f: f["id"]),
        }))
    return findings, counts

known, known_stats = read("stock", "known")
assert [len(result["all_advice"]) for _, _, result in known] == [0, 0, 1, 1, 2], known
for kind, name, result in known:
    if kind == "metric":
        assert result["match_info"] == {
            "signal": name, "unmatched": False, "signal_expected": True,
        }
    for f in result["all_advice"]:
        if f["id"] == "invalid_format" and kind == "metric":
            assert f == {
                "type": "PolicyFinding", "id": "invalid_format", "level": "violation",
                "signal_type": "metric", "signal_name": name, "context": {"metric_name": name},
                "message": f"Metric name '{name}' does not match name formatting rules.",
            }, f
assert known_stats["advice_type_counts"] == {"invalid_format": 3, "missing_attribute": 1}

_, unknown_stats = read("stock", "unknown")
assert unknown_stats["advice_type_counts"] == {
    "invalid_format": 3, "missing_attribute": 1, "missing_metric": 2,
}
_, filtered_stats = read("stock", "filtered")
assert filtered_stats["advice_type_counts"] == {"missing_attribute": 1}
_, metric_stats = read("stock", "metrics-only")
assert metric_stats["no_advice_count"] == 4

for label in ("known", "unknown", "filtered", "metrics-only", "duplicates", "empty"):
    if (root / f"native-{label}.json").exists():
        assert read("native", label) == read("stock", label), label
PYTHON
printf '%s\n' 'CUE standalone metric replay: stock findings, base matching, duplicates, filters, and thresholds.'
