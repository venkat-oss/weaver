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
cat >> "$tmp/registry/model.yaml" <<'YAML'
    attributes:
      - ref: lab.active
        requirement_level: recommended
events:
  - name: lab.event
    stability: stable
    brief: Log event with the same name as a span event sample.
    requirement_level: recommended
    attributes:
      - ref: lab.active
        requirement_level: recommended
attribute_groups:
  - id: lab.event.attributes
    visibility: public
    stability: stable
    brief: Accepted span event attributes.
    attributes:
      - ref: lab.active
        requirement_level: recommended
YAML
cp "$fixture/matcher.toml" "$tmp/parent.toml"
cp "$tmp/parent.toml" "$tmp/group.toml"
cat >> "$tmp/group.toml" <<'TOML'

[[live-check.matchers]]
id = "lab.event.matcher"
attribute_groups = ["lab.event.attributes"]
sample_type = "span_event"
when = 'name.startsWith("nested-")'
TOML
sed 's/^attribute_groups = .*$/signal = "lab.event"/' "$tmp/group.toml" > "$tmp/signal.toml"
cat > "$tmp/samples.json" <<'JSON'
[{"span":{"name":"advise-parent","kind":"internal","attributes":[{"name":"lab.active","value":"parent"}],"span_events":[
  {"name":"lab.event","attributes":[{"name":"lab.active","value":"matching event name"}]},
  {"name":"nested-match","attributes":[{"name":"lab.active","value":"attribute group matcher"}]},
  {"name":"orphan-event","attributes":[{"name":"lab.active","value":"unbound in event"},{"name":"inner","value":"missing namespace"}]}
]}}]
JSON

expect_one() {
    label=$1
    shift
    status=0
    "$@" >"$tmp/$label.json" 2>"$tmp/$label.err" || status=$?
    if [ "$status" -ne 1 ]; then
        cat "$tmp/$label.err" >&2
        printf '%s: expected exit 1, got %s\n' "$label" "$status" >&2
        exit 1
    fi
}
stock_run() {
    config=$1
    shift
    "$stock" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        -r "$tmp/registry" --input-source "$tmp/samples.json" --input-format json --format json "$@"
}
expect_one stock-parent stock_run parent
expect_one stock-group stock_run group
expect_one stock-global stock_run group --search-all-attributes
expect_one stock-signal stock_run signal
test ! -s "$tmp/stock-signal.json"
grep -F 'does not allow. Use `attribute_groups` instead' "$tmp/stock-signal.err" >/dev/null

python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
shape = {"missing_namespace", "extends_namespace", "illegal_namespace"}
expected = {
    "extends_namespace": ("information", {"attribute_key": "lab.active", "namespace": "lab"},
                          "Attribute key 'lab.active' collides with existing namespace 'lab'"),
    "illegal_namespace": ("violation", {"attribute_key": "lab.active", "namespace": "lab"},
                          "Namespace 'lab' collides with existing attribute 'lab.active'"),
    "missing_namespace": ("improvement", {"attribute_key": "inner"},
                          "Attribute key 'inner' must include a namespace (e.g. '{namespace}.{attribute_key}')"),
}

def findings(attribute):
    rows = [f for f in attribute["live_check_result"]["all_advice"] if f["id"] in shape]
    for f in rows:
        assert (f["signal_type"], f["signal_name"]) == ("span", "advise-parent"), f
        assert (f["level"], f["context"], f["message"]) == expected[f["id"]], f
    return sorted(f["id"] for f in rows)

def check(mode, no_extensions):
    text = (root / f"stock-{mode}.json").read_text().lstrip()
    sample, end = json.JSONDecoder().raw_decode(text)
    stats = json.loads(text[end:])
    span = sample["span"]
    assert findings(span["attributes"][0]) == ["illegal_namespace"]
    assert [event["name"] for event in span["span_events"]] == ["lab.event", "nested-match", "orphan-event"]
    for event in span["span_events"]:
        name = event["name"]
        want = ["illegal_namespace"] if name in no_extensions else ["extends_namespace", "illegal_namespace"]
        assert findings(event["attributes"][0]) == want, (mode, name)
        if name == "orphan-event":
            assert findings(event["attributes"][1]) == ["missing_namespace"]
    assert {key: stats["advice_type_counts"].get(key, 0) for key in shape} == {
        "extends_namespace": 3 - len(no_extensions),
        "illegal_namespace": 4,
        "missing_namespace": 1,
    }

check("parent", set())
check("group", {"nested-match"})
check("global", {"lab.event", "nested-match", "orphan-event"})
PYTHON

if [ "${WEAVER_ADVICE_ORACLE_ONLY:-0}" != 1 ]; then
    # Isolate host admission guards using an otherwise supported scalar registry.
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$fixture/registry/model.yaml" \
        -l source: -e registry >"$tmp/model.json"
    "$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
    cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: schema_url: "https://test.example/advice/1.0.0"
CUE
    native_run() {
        config=$1
        "$native" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
            --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" --cue-skip-live-advice \
            --input-source "$tmp/samples.json" --input-format json --format json --diagnostic-format json
    }
    expect_one native-sample native_run parent
    grep -F 'CUE replay supports only spans without events or links' "$tmp/native-sample.err" >/dev/null
    expect_one native-matcher native_run group
    grep -F 'CUE replay supports only span matchers' "$tmp/native-matcher.err" >/dev/null
    test ! -s "$tmp/native-sample.json" && test ! -s "$tmp/native-matcher.json"
fi

printf '%s\n' 'Span event advice: stock parent isolation, independent group matcher, global lookup, parent attribution; no native parity claim.'
