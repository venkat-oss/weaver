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

"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$fixture/registry/model.yaml" \
    -l source: -e registry > "$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
cat > "$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/advice/1.0.0"
CUE
cat > "$tmp/samples.json" <<'JSON'
[
  {"span":{"name":"advise-one","kind":"internal","attributes":[
    {"name":"lab.Part","value":"first"},
    {"name":"lab.Part","value":"second"},
    {"name":"lab.active.extra","value":"namespace only"},
    {"name":"unknown.year_2025","value":"accepted"}
  ]}}
]
JSON
for config in both format namespace neither; do
    cp "$fixture/matcher.toml" "$tmp/$config.toml"
    cat >> "$tmp/$config.toml" <<'TOML'

[[live-check.finding_filters]]
exclude = ["extends_namespace", "missing_attribute"]
TOML
    if [ "$config" = format ] || [ "$config" = neither ]; then
        cat >> "$tmp/$config.toml" <<'TOML'

[[live-check.finding_filters]]
exclude = ["illegal_namespace"]
TOML
    fi
    if [ "$config" = namespace ] || [ "$config" = neither ]; then
        cat >> "$tmp/$config.toml" <<'TOML'

[[live-check.finding_filters]]
exclude = ["invalid_format"]
TOML
    fi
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
    config=$1
    "$stock" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        -r "$fixture/registry" --input-source "$tmp/samples.json" --input-format json --format json
}
native_run() {
    config=$1
    shift
    "$native" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" \
        --input-source "$tmp/samples.json" --input-format json --format json "$@"
}
expect stock-both 1 stock_run both
expect stock-format 1 stock_run format
expect stock-namespace 1 stock_run namespace
expect stock-neither 0 stock_run neither
if [ "${WEAVER_ADVICE_ORACLE_ONLY:-0}" != 1 ]; then
    expect native-both 1 native_run both --cue-invalid-attribute-format-advice --cue-illegal-namespace-advice
    # Each rule must also be selectable without suppressing the other via config.
    expect native-format 1 native_run both --cue-invalid-attribute-format-advice
    expect native-namespace 1 native_run both --cue-illegal-namespace-advice
    expect native-neither 0 native_run neither --cue-invalid-attribute-format-advice --cue-illegal-namespace-advice
    expect native-conflict 2 native_run both --cue-invalid-attribute-format-advice --cue-skip-live-advice
    test ! -s "$tmp/native-conflict.json"
fi

python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
decoder = json.JSONDecoder()

def read(name):
    text = (root / f"{name}.json").read_text().lstrip()
    sample, pos = decoder.raw_decode(text)
    stats = json.loads(text[pos:])
    attrs = sample["span"]["attributes"]
    assert [item["name"] for item in attrs] == [
        "lab.Part", "lab.Part", "lab.active.extra", "unknown.year_2025",
    ]
    # Stock set order and the order of selecting two CLI flags are not an API.
    answers = [
        sorted(
            (f for f in row["live_check_result"]["all_advice"]
             if f["id"] in {"illegal_namespace", "invalid_format"}),
            key=lambda finding: (finding["id"], finding["message"]),
        )
        for row in attrs
    ]
    return answers, {
        key: stats["advice_type_counts"].get(key, 0)
        for key in ("illegal_namespace", "invalid_format")
    }

both = read("stock-both")
assert both[0][0] == both[0][1] and len(both[0][0]) == 2
assert len(both[0][2]) == 2 and both[0][3] == []
assert both[1] == {"illegal_namespace": 4, "invalid_format": 2}
for name in ("both", "format", "namespace", "neither"):
    if (root / f"native-{name}.json").exists():
        assert read(f"native-{name}") == read(f"stock-{name}"), name
PYTHON
printf '%s\n' 'CUE replay advice: independent and combined stock findings, duplicate occurrences, filters, and thresholds.'
