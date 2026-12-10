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
    -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/advice/1.0.0"
CUE
python3 - "$fixture/samples.json" >"$tmp/keys.cue" <<'PY'
import json
import sys
from pathlib import Path

samples = json.loads(Path(sys.argv[1]).read_text())
keys = {item["name"]: True for sample in samples for item in sample["span"]["attributes"]}
print("package registry")
print("_liveAdviceAttributeKeys: close(" + json.dumps(keys) + ")")
PY
"$cue" export cue-native/registry.cue cue-native/live-advice.cue "$tmp/model.cue" "$tmp/keys.cue" \
    -e liveAdviceByAttribute >"$tmp/projection.json"

# Other CUE inputs may not insert an attribute absent from host replay.
cat >"$tmp/forged-key.cue" <<'CUE'
package registry
_liveAdviceAttributeKeys: "lab.forged": true
CUE
if "$cue" export cue-native/registry.cue cue-native/live-advice.cue "$tmp/model.cue" \
    "$tmp/keys.cue" "$tmp/forged-key.cue" -e liveAdviceByAttribute \
    >"$tmp/forged.json" 2>"$tmp/forged.err"; then
    echo 'Unexpected forged replay key' >&2
    exit 1
fi
grep -F 'lab.forged' "$tmp/forged.err" >/dev/null

# Other built-in advice is intentionally absent from the CUE lane. Suppress
# missing_attribute for both backends to isolate the rule's effect on exit.
cp "$fixture/matcher.toml" "$tmp/matcher.toml"
cat >>"$tmp/matcher.toml" <<'TOML'

[[live-check.finding_filters]]
exclude = ["extends_namespace", "missing_attribute"]
TOML
cp "$tmp/matcher.toml" "$tmp/waived.toml"
cat >>"$tmp/waived.toml" <<'TOML'

[[live-check.finding_filters]]
exclude = ["illegal_namespace"]
TOML
expect() {
    label=$1
    want=$2
    shift 2
    rc=0
    "$@" >"$tmp/$label.json" 2>"$tmp/$label.err" || rc=$?
    if [ "$rc" -ne "$want" ]; then
        cat "$tmp/$label.err" >&2
        printf '%s: expected exit %s, got %s\n' "$label" "$want" "$rc" >&2
        exit 1
    fi
}
stock_run() {
    config=$1
    "$stock" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        -r "$fixture/registry" --input-source "$fixture/samples.json" --input-format json --format json
}
native_run() {
    config=$1
    shift
    "$native" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" \
        --input-source "$fixture/samples.json" --input-format json --format json "$@"
}
expect stock 1 stock_run matcher
expect stock-waived 0 stock_run waived
if [ "${WEAVER_ADVICE_ORACLE_ONLY:-0}" != 1 ]; then
    expect native 1 native_run matcher --cue-illegal-namespace-advice
    expect native-waived 0 native_run waived --cue-illegal-namespace-advice
    expect native-skip 0 native_run matcher --cue-skip-live-advice
    expect conflicts 2 native_run matcher --cue-illegal-namespace-advice --cue-skip-live-advice
    test ! -s "$tmp/conflicts.json"
fi
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
decoder = json.JSONDecoder()

def read(name):
    text = (root / f"{name}.json").read_text().lstrip()
    docs = []
    while text:
        item, end = decoder.raw_decode(text)
        docs.append(item)
        text = text[end:].lstrip()
    assert len(docs) == 6, (name, docs)
    return docs[:-1], docs[-1]

projection = json.loads((root / "projection.json").read_text())
patterns = {
    "lab.active.extra": ["lab", "lab.active"],
    "lab.active": ["lab"],
    "old.value.extra": [],
    "unknown.clean": [],
}
assert set(projection) == set(patterns)
for key, namespaces in patterns.items():
    assert [f["context"]["namespace"] for f in projection[key]] == namespaces, projection

def findings(name, active):
    samples, stats = read(name)
    result = []
    for doc in samples:
        span = doc["span"]
        attr, = span["attributes"]
        attr_findings = [f for f in attr["live_check_result"]["all_advice"] if f["id"] == "illegal_namespace"]
        assert all(f["signal_type"] == "span" and f["signal_name"] == span["name"] for f in attr_findings)
        assert [{k: f[k] for k in ("id", "level", "context", "message")} for f in attr_findings] == (
            projection[attr["name"]] if active else []
        )
        result.append(attr_findings)
    return result, stats["total_advisories"], stats["advice_type_counts"]

stock = findings("stock", True)
waived = findings("stock-waived", False)
assert stock[1] - waived[1] == stock[2]["illegal_namespace"] == 5
if (root / "native.json").exists():
    assert findings("native", True) == stock
    assert findings("native-waived", False) == waived
    assert findings("native-skip", False) == waived
PY
printf '%s\n' 'CUE namespace advice: exact stock rule, repeated samples, and replay filter/exit behavior.'
