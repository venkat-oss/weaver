#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Exercise exact local V1 inheritance without publishing private helpers.
set -eu
cd "$(dirname "$0")/.."

fixture=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic-conventions v1.40.0 checkout required}
pin=7fe537301d17919af7d7eb65b32e9be35da2c497
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

git -C "$fixture" archive "$pin" model/process/registry.yaml model/error/registry.yaml \
    model/cli/spans.yaml >"$tmp/source.tar"
tar -xf "$tmp/source.tar" -C "$tmp"
(
    cd "$tmp"
    sha256sum -c <<'SHA'
77103e4230297dc9b1af3cbde7d1b399d7a77185c6556f5fb8d8c961300f1e78  model/process/registry.yaml
2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68  model/error/registry.yaml
5986a74e5e910f3ab4cca75ea9bbb2706748c43185fee8660302577781b86560  model/cli/spans.yaml
SHA
)
process="$tmp/model/process/registry.yaml"
errors="$tmp/model/error/registry.yaml"
spans="$tmp/model/cli/spans.yaml"
printf '# Intentionally empty.\n' >"$tmp/config.toml"
cat >"$tmp/model/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://lab.example/cli/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://lab.example/cli/1.0.0"
    stability: "development"
}
CUE

package_stock() {
    "$stock" --quiet --config "$tmp/config.toml" registry package -r "$1" --v2 \
        --skip-policies --resolved-registry-uri resolved.yaml -o "$2"
}
package_native() {
    output=$1
    shift
    CUE="$cue" cue-native/import-mixed.sh --with-sources "$@" >"$output.cue"
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$output.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$output"
    else
        CUE="$cue" cue-native/package.sh "$output" "$output.cue" "$tmp/publication.cue"
    fi
}
compare_packages() {
    "$cue" export "$1/resolved.yaml" >"$1.json"
    "$cue" export "$2/resolved.yaml" >"$2.json"
    python3 - "$1.json" "$2.json" "${3:-exact}" <<'PY'
import json
from pathlib import Path
import sys

left, right = (json.loads(Path(p).read_text()) for p in sys.argv[1:3])

def wire_row_order_only(package):
    # Stock orders missing optional catalog fields differently. Keep every
    # complete row and remap every physical index to a stable row ordering.
    rows = package["attribute_catalog"]
    order = sorted(range(len(rows)), key=lambda i: json.dumps(rows[i], sort_keys=True))
    remap = {original: new for new, original in enumerate(order)}

    def replace(value):
        if isinstance(value, dict):
            return {k: remap[v] if k == "base" else replace(v) for k, v in value.items()}
        if isinstance(value, list):
            return [replace(v) for v in value]
        return value

    normalized = replace(package)
    normalized["attribute_catalog"] = [rows[i] for i in order]
    normalized["registry"]["attributes"] = [remap[i] for i in package["registry"]["attributes"]]
    return normalized

if sys.argv[3] == "catalog-order":
    left, right = map(wire_row_order_only, (left, right))
assert json.dumps(left, sort_keys=True) == json.dumps(right, sort_keys=True)
PY
}

package_stock "$tmp/model" "$tmp/stock"
package_native "$tmp/native" "$spans" "$process" "$errors"
compare_packages "$tmp/stock" "$tmp/native"
"$cue" export "$tmp/native.cue" -e mixedInputSources >"$tmp/authored.json"
"$cue" export "$spans" >"$tmp/authored-spans.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def load(name):
    return json.loads((root / (name + ".json")).read_text())
report = load("native")
registry = report["registry"]
assert len(registry["attributes"]) == 35
assert not registry["attribute_groups"]
assert {span["type"] for span in registry["spans"]} == {"cli.client", "cli.internal"}
catalog = report["attribute_catalog"]
for span in registry["spans"]:
    bindings = {catalog[binding["base"]]["key"]: binding for binding in span["attributes"]}
    assert len(bindings) == 6
    assert bindings["error.type"]["requirement_level"] == {
        "conditionally_required": "if and only if process.exit.code is not 0",
    }
assert load("authored")[0]["definition"] == load("authored-spans")
PY

# Derived cross-kind case: field-wise overrides at two depths. A helper is
# not a definition, and field omission cannot override a prior requirement.
mkdir "$tmp/overlays"
cp "$tmp/model/manifest.yaml" "$tmp/overlays/manifest.yaml"
cat >"$tmp/overlays/model.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Global definitions.
    attributes:
      - id: lab.shared
        type: string
        brief: Definition brief.
        stability: development
        examples: [original]
  - id: attributes.lab.base
    type: attribute_group
    brief: Private base helper.
    attributes:
      - ref: lab.shared
        requirement_level: required
        note: Inherited note.
  - id: attributes.lab.child
    type: attribute_group
    brief: Private child helper.
    extends: attributes.lab.base
    attributes:
      - ref: lab.shared
        brief: Child brief.
  - id: metric.lab.derived
    type: metric
    metric_name: lab.derived
    unit: "1"
    instrument: counter
    brief: Inherits attribute requirements.
    stability: development
    extends: attributes.lab.child
    attributes:
      - ref: lab.shared
        requirement_level: required
        examples: [nearer]
        brief: Metric-local brief.
  - id: span.lab.derived
    type: span
    span_kind: internal
    brief: Inherits a private helper.
    stability: development
    extends: attributes.lab.child
    attributes:
      - ref: lab.shared
        requirement_level: opt_in
        sampling_relevant: true
        brief: Span-local brief.
  - id: event.lab.derived
    type: event
    name: lab.derived
    brief: Inherits a private helper.
    stability: development
    extends: attributes.lab.child
  - id: span.lab.direct
    type: span
    span_kind: internal
    brief: Direct attribute override.
    stability: development
    attributes:
      - ref: lab.shared
        brief: Direct span brief.
  - id: event.lab.direct
    type: event
    name: lab.direct
    brief: Direct attribute override.
    stability: development
    attributes:
      - ref: lab.shared
        brief: Direct event brief.
YAML
package_stock "$tmp/overlays" "$tmp/overlay-stock"
package_native "$tmp/overlay-native" "$tmp/overlays/model.yaml"
compare_packages "$tmp/overlay-stock" "$tmp/overlay-native" catalog-order
python3 - "$tmp/overlay-native.json" <<'PYCONTROL'
import json
from pathlib import Path
import sys

data = json.loads(Path(sys.argv[1]).read_text())
catalog = data["attribute_catalog"]
registry = data["registry"]
assert not registry["attribute_groups"]
binding_index, = registry["attributes"]
assert catalog[binding_index]["brief"] == "Definition brief."
assert "note" not in catalog[binding_index]
referenced = {binding_index}
for kind, requirement in (("metrics", "required"), ("spans", "opt_in"), ("events", "required")):
    signals = {signal["type"] if kind == "spans" else signal["name"]: signal for signal in registry[kind]}
    signal = signals.pop("lab.derived")
    (binding,) = signal["attributes"]
    referenced.add(binding["base"])
    row = catalog[binding["base"]]
    expected_brief = {"metrics": "Metric-local brief.", "spans": "Span-local brief.", "events": "Child brief."}
    assert row["brief"] == expected_brief[kind] and row["note"] == "Inherited note."
    assert row["examples"] == (["nearer"] if kind == "metrics" else ["original"])
    assert binding["requirement_level"] == requirement
    assert (binding.get("sampling_relevant") is True) == (kind == "spans")
    if kind != "metrics":
        (direct,) = signals.pop("lab.direct")["attributes"]
        referenced.add(direct["base"])
        direct_row = catalog[direct["base"]]
        assert direct_row["brief"] == ("Direct span brief." if kind == "spans" else "Direct event brief.")
        assert "note" not in direct_row and direct_row["examples"] == ["original"]
        assert direct["requirement_level"] == "recommended"
    assert not signals
# Stock keeps the intermediate metadata row, but no binding points to it.
(intermediate,) = [row for i, row in enumerate(catalog) if i not in referenced]
assert intermediate["brief"] == "Definition brief." and intermediate["note"] == "Inherited note."
PYCONTROL

# Pristine DNS and session definitions exercise direct overrides. Both
# session events bind the same definition, with different briefs.
mkdir "$tmp/briefs"
git -C "$fixture" archive "$pin" model/dns/metrics.yaml model/dns/registry.yaml \
    model/error/registry.yaml model/session/events.yaml model/session/registry.yaml >"$tmp/briefs.tar"
tar -xf "$tmp/briefs.tar" -C "$tmp/briefs"
(
    cd "$tmp/briefs"
    sha256sum -c <<'SHA'
b1bc7bebd2813f53a629dd5f3d7d50ea97af17cbde6652af6d5a358b8d5230b6  model/dns/metrics.yaml
ab3538c5edddedbf18e11c738f1953332074fa906432fba88ce796f71760c9e4  model/dns/registry.yaml
2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68  model/error/registry.yaml
30f265715b7c7061169295e303b7454335baaeff3d93276d07f9fe049e71ff43  model/session/events.yaml
5abf0cdd3b8230eac91f229ebdf2da56afa5f9bea55e024be738dc24d5f114ed  model/session/registry.yaml
SHA
)
briefs="$tmp/briefs/model"
cp "$tmp/model/manifest.yaml" "$briefs/manifest.yaml"
package_stock "$briefs" "$tmp/briefs-stock"
package_native "$tmp/briefs-native" "$briefs/dns/metrics.yaml" "$briefs/dns/registry.yaml" \
    "$briefs/error/registry.yaml" "$briefs/session/events.yaml" "$briefs/session/registry.yaml"
compare_packages "$tmp/briefs-stock" "$tmp/briefs-native" catalog-order
python3 - "$tmp/briefs-native.json" <<'PYBRIEFS'
import json
from pathlib import Path
import sys

document = json.loads(Path(sys.argv[1]).read_text())
catalog, registry = document["attribute_catalog"], document["registry"]
definitions = {catalog[i]["key"]: catalog[i] for i in registry["attributes"]}
assert definitions["session.id"]["brief"] == "A unique id to identify a session."
assert definitions["error.type"]["brief"].startswith("Describes a class of error")
for event in registry["events"]:
    by_key = {catalog[row["base"]]["key"]: catalog[row["base"]] for row in event["attributes"]}
    assert by_key["session.id"]["brief"] == {
        "session.start": "The ID of the new session being started.",
        "session.end": "The ID of the session being ended.",
    }[event["name"]]
(metric,) = registry["metrics"]
uses = {catalog[row["base"]]["key"]: (row, catalog[row["base"]]) for row in metric["attributes"]}
error_use, error = uses["error.type"]
assert error["brief"] == "Describes the error the DNS lookup failed with."
assert error_use["requirement_level"] == {"conditionally_required": "if and only if an error has occurred."}
assert error["examples"] == ["host_not_found", "no_recovery", "java.net.UnknownHostException"]
PYBRIEFS

reject() {
    expected=$1
    shift
    if CUE="$cue" cue-native/import-mixed.sh "$@" >"$tmp/refused.cue" 2>"$tmp/refused.err"; then
        echo "unexpected successful import (expected: $expected)" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
    grep -F "$expected" "$tmp/refused.err" >/dev/null || { cat "$tmp/refused.err" >&2; return 1; }
}
reject 'V1 private helper metadata is source-only' "$tmp/overlays/model.yaml"
sed 's/extends: attributes.lab.child/extends: unknown.helper/' "$tmp/overlays/model.yaml" >"$tmp/missing.yaml"
reject 'unresolved V1 private attribute helper unknown.helper' --with-sources "$tmp/missing.yaml"
sed 's/extends: attributes.lab.base/extends: attributes.lab.child/' "$tmp/overlays/model.yaml" >"$tmp/cycle.yaml"
reject 'attribute group cycle or more than seven inclusion edges' --with-sources "$tmp/cycle.yaml"
sed 's/brief: Direct event brief\./brief: 6/' "$tmp/overlays/model.yaml" >"$tmp/bad-brief.yaml"
reject 'brief' --with-sources "$tmp/bad-brief.yaml"
printf '%s\n' 'Pristine CLI, DNS and session and cross-kind V1 inheritance and briefs match pinned stock.'
