#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue=${CUE:-cue}
native=${WEAVER_CLI:-target/debug/weaver}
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
    {"name":"solo.unregistered","value":"not a known namespace"},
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
        cue-native/live-advice.cue cue-native/live-namespace-rule.cue cue-native/live-advice-namespace-shape.cue \
        "$tmp/model.cue" "$tmp/keys.cue" "$@" -e liveNamespaceShapeAdviceByAttribute
}
project >"$tmp/projection.json"
cat >"$tmp/forged-prefix.cue" <<'CUE'
package registry
_namespacePolicyPrefixes: solo: true
CUE
project "$tmp/forged-prefix.cue" >"$tmp/forged.json"
cmp "$tmp/projection.json" "$tmp/forged.json"
if [ "${WEAVER_ADVICE_ORACLE_ONLY:-0}" != 1 ]; then
    cat > "$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/advice/1.0.0"
CUE
    native_run() {
        "$native" --quiet --config "$fixture/matcher.toml" registry live-check --v2 --skip-policies \
            --diagnostic-format json \
            --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" \
            --input-source "$samples" --input-format json --format json \
            --cue-namespace-shape-advice "$@"
    }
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
    samples="$tmp/samples.json"
    expect native-bound 1 native_run
    expect native-global 1 native_run --search-all-attributes
    expect native-combined 1 native_run --cue-illegal-namespace-advice --cue-invalid-attribute-format-advice
    expect native-conflict 2 native_run --cue-skip-live-advice
    test ! -s "$tmp/native-conflict.json"
    sed 's/"value":"lookup"/"value":["non-scalar"]/' "$samples" >"$tmp/samples-array.json"
    samples="$tmp/samples-array.json"
    expect native-array 1 native_run
    test ! -s "$tmp/native-array.json"
    grep -F 'namespace shape advice requires scalar replay attributes' "$tmp/native-array.err" >/dev/null
fi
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
    all_findings = []
    stats = None
    while text:
        doc, end = decoder.raw_decode(text)
        text = text[end:].lstrip()
        if "span" not in doc:
            stats = doc
            continue
        span = doc["span"]
        names.append(span["name"])
        for attr in span["attributes"]:
            findings = [f for f in attr["live_check_result"]["all_advice"]
                        if f["id"] in ("extends_namespace", "missing_namespace")]
            all_findings.append(findings)
            assert all(f["signal_type"] == "span" and f["signal_name"] == span["name"]
                       for f in findings)
            actual = [{k: f[k] for k in ("id", "level", "context", "message")}
                      for f in findings]
            decisions = projection[attr["name"]]
            scope = "boundExtensions" if (span["name"], attr["name"]) in bound else "unboundExtensions"
            assert actual == decisions["missingNamespace"] + decisions[scope], (span, attr, actual)
    assert names == ["advise-bound", "unmatched"]
    assert stats is not None
    counts = {key: stats["advice_type_counts"].get(key, 0)
              for key in ("extends_namespace", "missing_namespace")}
    return all_findings, counts

assert projection["lab.branch.new"]["unboundExtensions"][0]["context"]["namespace"] == "lab.branch"
assert projection["old.value.new"]["unboundExtensions"][0]["context"]["namespace"] == "old"
assert projection["solo_key"]["missingNamespace"][0]["level"] == "improvement"
assert projection[".solo"]["missingNamespace"] == projection["solo."]["missingNamespace"] == []
bound = {("advise-bound", "lab.active")}
global_ = bound | {("advise-bound", "lab"),
                   ("unmatched", "lab.active"), ("unmatched", "lab.branch.leaf")}
stock_bound = verify("bound", bound)
stock_global = verify("global", global_)
if (root / "native-bound.json").exists():
    assert verify("native-bound", bound) == stock_bound
    assert verify("native-global", global_) == stock_global
    assert verify("native-combined", bound) == stock_bound
PYTHON
printf '%s\n' 'Namespace shape advice: stock longest prefix, deprecated prefix, dot presence, and per-occurrence lookup boundary.'
