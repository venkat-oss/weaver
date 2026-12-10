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
cp -r "$fixture/registry" "$tmp/source"
sed -i '/^spans:/i\  - key: lab.branch.leaf\n    type: string\n    stability: stable\n    brief: Nested attribute.' "$tmp/source/model.yaml"
cat >> "$tmp/source/model.yaml" <<'YAML'
    attributes:
      - ref: lab.active
        requirement_level: recommended
YAML
cat > "$tmp/samples.json" <<'JSON'
[
  {"span":{"name":"advise-bound","kind":"internal","attributes":[
    {"name":"lab.active","value":"lookup"},
    {"name":"lab.branch.new","value":"most specific"},
    {"name":"old.value.new","value":"deprecated namespace"},
    {"name":"solo","value":"missing"},
    {"name":"Solo","value":"format and missing"},
    {"name":".solo","value":"contains dot"},
    {"name":"solo.","value":"contains dot"},
    {"name":"solo_key","value":"underscore is not namespace"},
    {"name":"lab","value":"global exact"},
    {"name":"lab.active","value":"duplicate"}
  ]}},
  {"span":{"name":"unmatched","kind":"internal","attributes":[
    {"name":"lab.active","value":"not bound"},
    {"name":"lab.branch.leaf","value":"not bound exact"}
  ]}}
]
JSON
run() {
    label=$1
    shift
    status=0
    "$stock" --quiet --config "$fixture/matcher.toml" registry live-check --v2 --skip-policies \
        -r "$tmp/source" --input-source "$tmp/samples.json" --input-format json --format json "$@" \
        >"$tmp/$label.json" 2>"$tmp/$label.err" || status=$?
    test "$status" -eq 1
}
run bound
run global --search-all-attributes
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/source/model.yaml" \
    -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
python3 - "$tmp/samples.json" >"$tmp/keys.cue" <<'PYTHON'
import json
import sys
from pathlib import Path

samples = json.loads(Path(sys.argv[1]).read_text())
keys = {attr["name"]: True for sample in samples for attr in sample["span"]["attributes"]}
print("package registry")
print("_liveAdviceAttributeKeys: close(" + json.dumps(keys) + ")")
PYTHON
project() {
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/live-check.cue \
        cue-native/live-advice.cue cue-native/live-advice-namespace-shape.cue \
        "$tmp/model.cue" "$tmp/keys.cue" "$@" -e liveNamespaceShapeAdviceByAttribute
}
project >"$tmp/projection.json"
cat >"$tmp/unsupported.cue" <<'CUE'
package registry
registry: attributes: "lab.dynamic": {
	type: "template[string]"
	stability: "stable"
	brief: "Template lookup is intentionally unsupported in scalar replay."
}
CUE
if project "$tmp/unsupported.cue" >"$tmp/unsupported.json" 2>"$tmp/unsupported.err"; then
    echo "Unsupported projection should fail closed" >&2
    exit 1
fi
grep -F 'namespace shape advice requires the local scalar replay contract' "$tmp/unsupported.err" >/dev/null
python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
projection = json.loads((root / "projection.json").read_text())
decoder = json.JSONDecoder()

def verify(mode, bound):
    text = (root / f"{mode}.json").read_text().lstrip()
    names = []
    while text:
        doc, end = decoder.raw_decode(text)
        text = text[end:].lstrip()
        if "span" not in doc:
            continue
        span = doc["span"]
        names.append(span["name"])
        for attr in span["attributes"]:
            findings = [f for f in attr["live_check_result"]["all_advice"]
                        if f["id"] in ("extends_namespace", "missing_namespace")]
            assert all(f["signal_type"] == "span" and f["signal_name"] == span["name"]
                       for f in findings)
            actual = [{k: f[k] for k in ("id", "level", "context", "message")}
                      for f in findings]
            decisions = projection[attr["name"]]
            scope = "boundExtensions" if (span["name"], attr["name"]) in bound else "unboundExtensions"
            assert actual == decisions["missingNamespace"] + decisions[scope], (span, attr, actual)
    assert names == ["advise-bound", "unmatched"]

assert projection["lab.branch.new"]["unboundExtensions"][0]["context"]["namespace"] == "lab.branch"
assert projection["old.value.new"]["unboundExtensions"][0]["context"]["namespace"] == "old"
assert projection["solo_key"]["missingNamespace"][0]["level"] == "improvement"
assert projection[".solo"]["missingNamespace"] == projection["solo."]["missingNamespace"] == []
verify("bound", {("advise-bound", "lab.active")})
verify("global", {("advise-bound", "lab.active"), ("advise-bound", "lab"),
                  ("unmatched", "lab.active"), ("unmatched", "lab.branch.leaf")})
PYTHON
printf '%s\n' 'Namespace shape advice: stock longest prefix, deprecated prefix, dot presence, and per-occurrence lookup boundary.'
