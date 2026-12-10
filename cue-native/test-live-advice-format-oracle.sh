#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue=${CUE:-cue}
fixture=cue-native/testdata/live-advice-namespace
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null

cp -r "$fixture/registry" "$tmp/scalars"
cp -r "$fixture/registry" "$tmp/templates"
sed '/^spans:/i\  - key: lab.dynamic\n    type: template[string]\n    stability: stable\n    brief: Escape hatch for dynamic suffixes.' \
    "$tmp/scalars/model.yaml" >"$tmp/templates/model.yaml"
cat >"$tmp/samples.json" <<'JSON'
[
  {"span":{"name":"advise-stock","kind":"internal","attributes":[
    {"name":"lab.Part","value":"caps"},
    {"name":"lab..part","value":"dupe"},
    {"name":"lab.year_2025","value":"ok"},
    {"name":"lab.a\n","value":"newline"},
    {"name":"lab.é","value":"unicode"},
    {"name":"lab.dynamic.Bad","value":"template"},
    {"name":"lab.dash-key","value":"punctuation"}
  ]}}
]
JSON
run() {
    name=$1
    source=$2
    shift 2
    status=0
    "$stock" --quiet --config "$fixture/matcher.toml" registry live-check --v2 --skip-policies \
        -r "$tmp/$source" --input-source "$tmp/samples.json" --input-format json --format json "$@" \
        >"$tmp/$name.json" 2>"$tmp/$name.err" || status=$?
    test "$status" -eq 1
}
run stock-scalars scalars
run stock-template-searched templates --search-all-attributes
run stock-template-unsearched templates

for source in scalars templates; do
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$source/model.yaml" \
        -l source: -e registry >"$tmp/$source-model.json"
    "$cue" import -p registry -l registry: "$tmp/$source-model.json" -o "$tmp/$source.cue"
done
python3 - "$tmp/samples.json" >"$tmp/keys.cue" <<'PY'
import json, sys
from pathlib import Path
samples = json.loads(Path(sys.argv[1]).read_text())
keys = {a["name"]: True for s in samples for a in s["span"]["attributes"]}
print("package registry")
print("_liveAdviceAttributeKeys: close(" + json.dumps(keys, ensure_ascii=False) + ")")
PY

project() {
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/live-check.cue \
        cue-native/live-advice.cue cue-native/live-advice-format.cue "$tmp/$1.cue" "$tmp/keys.cue" \
        -e liveAttributeFormatAdviceByAttribute
}
project scalars >"$tmp/format.json"
if project templates >"$tmp/template.json" 2>"$tmp/template.err"; then
    echo 'CUE accepted a template-dependent format rule without a lookup proof' >&2
    exit 1
fi
grep -F 'attribute format advice requires the local scalar replay contract' "$tmp/template.err" >/dev/null
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
decoder = json.JSONDecoder()

def checks(case):
    sample, _ = decoder.raw_decode((root / (case + ".json")).read_text().lstrip())
    attrs = sample["span"]["attributes"]
    return {
        item["name"]: [{k: f[k] for k in ("id", "level", "message", "context")}
                       for f in item["live_check_result"]["all_advice"] if f["id"] == "invalid_format"]
        for item in attrs
    }

stock = checks("stock-scalars")
assert stock == json.loads((root / "format.json").read_text())
assert stock["lab.year_2025"] == []
assert {k for k, v in stock.items() if v} == {
    "lab.Part", "lab..part", "lab.a\n", "lab.é", "lab.dynamic.Bad", "lab.dash-key",
}
assert checks("stock-template-unsearched") == stock
assert checks("stock-template-searched") == {**stock, "lab.dynamic.Bad": []}
PY
printf '%s\n' 'Attribute name advice: exact stock/CUE scalar formatting, resolved-template exemption and refusal.'
