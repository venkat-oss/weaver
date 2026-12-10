#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Omitted V1 bindings stay omitted in authored input, default only in the wire.
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '# Intentionally empty stock config.\n' >"$tmp/config.toml"
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://omitted.example/schemas/1.0.0"
    stability: "development"
}
CUE

# Exercise the distinct span/event type and preserve authored vs explicit level.
mkdir "$tmp/control"
cat >"$tmp/control/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://omitted.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/control/model.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Attributes for scoped defaults controls.
    attributes:
      - {id: lab.absent, type: string, brief: Absent, stability: stable, examples: ["absent"]}
      - {id: lab.explicit, type: string, brief: Explicit, stability: stable, examples: ["explicit"]}
  - id: metric.lab.counter
    type: metric
    metric_name: lab.counter
    instrument: counter
    unit: "1"
    brief: Metric with implicit and explicit recommendation.
    stability: stable
    attributes:
      - {ref: lab.absent}
      - {ref: lab.explicit, requirement_level: recommended}
  - id: span.lab.operation
    type: span
    span_kind: internal
    name: lab.operation
    brief: Span with implicit and explicit recommendation.
    stability: stable
    attributes:
      - {ref: lab.absent, sampling_relevant: true}
      - {ref: lab.explicit, requirement_level: recommended}
  - id: event.lab.report
    type: event
    name: lab.report
    brief: Event with implicit recommendation and explicit requirement.
    stability: development
    attributes:
      - {ref: lab.absent}
      - {ref: lab.explicit, requirement_level: required}
YAML
CUE="$cue" cue-native/import-mixed.sh --with-sources "$tmp/control/model.yaml" >"$tmp/control.cue"
"$cue" export "$tmp/control.cue" -e mixedInputSources >"$tmp/control-sources.json"
if [ -n "${WEAVER_CLI:-}" ]; then
    "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --cue-file "$tmp/control.cue" --cue-file "$tmp/publication.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/control-native"
else
    CUE="$cue" cue-native/package.sh "$tmp/control-native" "$tmp/control.cue" "$tmp/publication.cue"
fi
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    -r "$tmp/control" --resolved-registry-uri resolved.yaml -o "$tmp/control-stock"
for lane in stock native; do
    "$cue" export "$tmp/control-$lane/resolved.yaml" >"$tmp/control-$lane.json"
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])

def load(name):
    return json.loads((root / f"control-{name}.json").read_bytes())

stock = load("stock")
assert json.dumps(load("native"), sort_keys=True) == json.dumps(stock, sort_keys=True)
_, metric, span, event = load("sources")[0]["definition"]["groups"]
assert "requirement_level" not in metric["attributes"][0]
assert metric["attributes"][1]["requirement_level"] == "recommended"
assert "requirement_level" not in span["attributes"][0]
assert span["attributes"][1]["requirement_level"] == "recommended"
assert "requirement_level" not in event["attributes"][0]
assert event["attributes"][1]["requirement_level"] == "required"
catalog = stock["attribute_catalog"]
for kind, explicit_level in (("metrics", "recommended"), ("spans", "recommended"), ("events", "required")):
    row, = stock["registry"][kind]
    bindings = {catalog[binding["base"]]["key"]: binding for binding in row["attributes"]}
    assert bindings["lab.absent"]["requirement_level"] == "recommended"
    assert bindings["lab.explicit"]["requirement_level"] == explicit_level
    if kind == "spans":
        assert bindings["lab.absent"]["sampling_relevant"] is True
PY

refuse() {
    if CUE="$cue" cue-native/import-mixed.sh --with-sources "$1" \
        >"$tmp/refused.cue" 2>"$tmp/refused.err"; then
        printf 'Unexpected acceptance for %s.\n' "$1" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
    grep -F "$2" "$tmp/refused.err" >/dev/null
}
sed 's/lab.absent, sampling/lab.unknown, sampling/' "$tmp/control/model.yaml" >"$tmp/unknown.yaml"
refuse "$tmp/unknown.yaml" lab.unknown
sed 's/requirement_level: required/requirement_level: impossible/' "$tmp/control/model.yaml" >"$tmp/invalid.yaml"
refuse "$tmp/invalid.yaml" 'validated.groups.3'
printf '%s\n' 'V1 omitted metric, span and event bindings preserve absence and match exact stock wire.'
