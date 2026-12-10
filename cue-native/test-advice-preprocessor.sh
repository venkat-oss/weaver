#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/live-check-oracle
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -r "$fixture/registry" "$tmp/registry"
python3 - "$tmp/registry/model.yaml" "$fixture/samples.json" "$tmp/samples.json" <<'PY'
import json
import sys
from pathlib import Path

registry, samples, output = map(Path, sys.argv[1:])
content = registry.read_text().replace("spans:", """  - key: demo.checkout.legacy
    type: string
    stability: stable
    brief: Old identifier.
    deprecated: {reason: obsoleted, note: Use demo.checkout.id.}
  - key: demo.dynamic
    type: template[string]
    stability: stable
    brief: An attribute family.
entities:
  - type: lab.host
    stability: stable
    requirement_level: recommended
    brief: Local host.
    identity:
      - ref: demo.checkout.id
entity_refinements:
  - id: lab.host.edge
    ref: lab.host
    brief: Edge host.
spans:""")
registry.write_text(content)
output.write_text(json.dumps(json.loads(samples.read_text())[:1]))
PY

cat >"$tmp/policy.rego" <<'REGO'
package live_check_advice
import rego.v1

deny contains {
  "id": "inspect_advice_document",
  "level": "information",
  "message": "Inspect advice data.",
  "context": {
    "attributes_set": data.attributes_set,
    "deprecated_attributes_set": data.deprecated_attributes_set,
    "templates_set": data.templates_set,
    "schema_url": data.schema_url,
    "entities": data.entities,
    "namespaces_to_check_set": data.namespaces_to_check_set,
  },
} if {
  input.sample.span.name == "checkout-good"
}
REGO

cat >"$tmp/explicit.jq" <<'JQ'
{marker: "explicit-jq", input_registry: .registry.schema_url, has_attributes: (.semconv_attributes | has("demo.checkout.id"))}
JQ
cat >"$tmp/explicit.rego" <<'REGO'
package live_check_advice
import rego.v1

deny contains {
  "id": "inspect_explicit_document",
  "level": "information",
  "message": "Inspect explicit advice data.",
  "context": {
    "marker": data.marker,
    "input_registry": data.input_registry,
    "has_attributes": data.has_attributes,
  },
} if {
  input.sample.span.name == "checkout-good"
  not data.attributes_set
}
REGO

for side in stock native; do
    case "$side" in
        stock) bin=$stock ;;
        native) bin=$native ;;
    esac
    run() {
        "$bin" --quiet --config "$fixture/matcher.toml" registry live-check --v2 --skip-policies \
            -r "$tmp/registry" --input-source "$tmp/samples.json" --input-format json --format json "$@"
    }
    run --advice-policies "$tmp/policy.rego" >"$tmp/$side-default.json" 2>"$tmp/$side-default.err"
    run --advice-policies "$tmp/explicit.rego" --advice-preprocessor "$tmp/explicit.jq" \
        >"$tmp/$side-explicit.json" 2>"$tmp/$side-explicit.err"
done

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
decoder = json.JSONDecoder()

def read(side, case):
    # JSON output streams the sample document and then the final statistics.
    text = (tmp / f"{side}-{case}.json").read_text().lstrip()
    sample, end = decoder.raw_decode(text)
    report, end = decoder.raw_decode(text[end:].lstrip())
    findings = sample["span"]["live_check_result"]["all_advice"]
    finding, = findings
    assert finding["level"] == "information"
    assert finding["signal_name"] == "checkout-good"
    assert report["total_advisories"] == 1
    return finding

default = read("native", "default")
assert default == read("stock", "default")
assert default["id"] == "inspect_advice_document"
context = default["context"]
url = "https://test.example/live-check/1.0.0"
assert set(context) == {
    "attributes_set", "deprecated_attributes_set", "templates_set",
    "schema_url", "entities", "namespaces_to_check_set",
}
assert context["schema_url"] == url
assert context["attributes_set"] == {"demo.checkout.id": True, "demo.checkout.legacy": True}
assert context["deprecated_attributes_set"] == {"demo.checkout.legacy": True}
assert context["templates_set"] == {"demo.dynamic": True}
assert context["namespaces_to_check_set"] == {"demo": True, "demo.checkout": True}
assert set(context["entities"]) == {url}
rows = context["entities"][url]
assert set(rows) == {"lab.host", "lab.host.edge"}
assert rows["lab.host"]["id"] == "lab.host"
assert rows["lab.host.edge"]["id"] == "lab.host.edge"
assert rows["lab.host.edge"]["type"] == "lab.host"
assert rows["lab.host.edge"]["identity"][0]["key"] == "demo.checkout.id"
assert rows["lab.host.edge"]["provenance"]["path"].endswith("/registry/model.yaml")

explicit = read("native", "explicit")
assert explicit == read("stock", "explicit")
assert explicit["id"] == "inspect_explicit_document"
assert explicit["context"] == {"marker": "explicit-jq", "input_registry": url, "has_attributes": True}
PY
printf '%s\n' 'Live advice: exact default policy data and explicit jq override match stock.'
