#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
fixture=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic-conventions v1.40.0 checkout required}
pin=7fe537301d17919af7d7eb65b32e9be35da2c497
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$fixture" archive "$pin" model/openshift/entities.yaml model/openshift/registry.yaml >"$tmp/fixture.tar"
tar -xf "$tmp/fixture.tar" -C "$tmp"
source="$tmp/model/openshift"
printf '# Intentionally empty.\n' >"$tmp/config.toml"
cat >"$source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://v1-entity.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://v1-entity.example/schemas/1.0.0"
    stability: "development"
}
CUE

# These two authentic source files are unchanged. The independent control in
# a third source tests association lookup and an explained use-site binding
# without importing the real metrics' cross-namespace dependencies.
cat >"$source/association.yaml" <<'YAML'
groups:
  - id: metric.lab.quota
    type: metric
    metric_name: lab.quota
    instrument: gauge
    unit: '1'
    brief: Controlled association.
    stability: stable
    entity_associations:
      - openshift.clusterquota
    attributes:
      - ref: openshift.clusterquota.name
        requirement_level:
          conditionally_required: When a quota name is available.
YAML

stock_resolve() {
    "$stock" --quiet --config "$tmp/config.toml" registry resolve --skip-policies \
        --format json --diagnostic-format json --v2="$1" -r "$source"
}
stock_resolve false >"$tmp/stock-v1.json"
stock_resolve true >"$tmp/stock-v2.json"
cue-native/import-mixed.sh --with-sources \
    "$source/registry.yaml" "$source/entities.yaml" "$source/association.yaml" >"$tmp/model.cue"
"$cue" vet -c cue-native/registry.cue cue-native/materialized.cue "$tmp/model.cue"
"$cue" export cue-native/registry.cue cue-native/materialized.cue "$tmp/model.cue" \
    -e '{view: materialized, sources: mixedInputSources}' >"$tmp/direct.json"
cue-native/import-mixed.sh --with-sources \
    "$source/association.yaml" "$source/entities.yaml" "$source/registry.yaml" >"$tmp/reversed.cue"
"$cue" export cue-native/registry.cue cue-native/materialized.cue "$tmp/reversed.cue" \
    -e materialized >"$tmp/reversed.json"

if [ "${1:-}" != --direct-only ]; then
    candidate=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
    "$candidate" --quiet --config "$tmp/config.toml" registry resolve --v2 --skip-policies \
        --format json --diagnostic-format json --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" >"$tmp/native.json"
fi

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def load(name):
    return json.loads((root / name).read_text())

v1 = {row["id"]: row for row in load("stock-v1.json")["groups"]}
legacy_entity = v1["entity.openshift.clusterquota"]
legacy_group = v1["registry.openshift"]
assert legacy_entity["name"] == "openshift.clusterquota"
assert [(row["name"], row["role"], row["requirement_level"]) for row in legacy_entity["attributes"]] == [
    ("openshift.clusterquota.name", "descriptive", "recommended"),
    ("openshift.clusterquota.uid", "identifying", "recommended"),
]
assert legacy_group["display_name"] == "Openshift Attributes"
assert v1["metric.lab.quota"]["entity_associations"] == ["openshift.clusterquota"]
v2 = load("stock-v2.json")["registry"]
assert len(v2["entities"]) == len(v2["metrics"]) == 1
assert "requirement_level" not in v2["entities"][0]
assert "requirement_level" not in v2["entities"][0]["identity"][0]
assert v2["metrics"][0]["attributes"][0]["requirement_level"] == {
    "conditionally_required": "When a quota name is available."
}
assert v2["metrics"][0]["entity_associations"] == [{"type": "openshift.clusterquota"}]

direct = load("direct.json")
sources = direct["sources"]
assert [Path(row["path"]).name for row in sources] == ["registry.yaml", "entities.yaml", "association.yaml"]
assert sources[0]["definition"]["groups"][0]["display_name"] == legacy_group["display_name"]
authored = sources[1]["definition"]["groups"][0]["attributes"]
assert all("requirement_level" not in row for row in authored)
assert [row["role"] for row in authored] == ["identifying", "descriptive"]
materialized = direct["view"]
assert load("reversed.json") == materialized
assert materialized["entities"][0]["requirement_level"] == "recommended"

# Compare decoded entities and metrics with only physical provenance removed.
# CUE materialization has an explicit semantic default; the optional V1 source
# omitted it as corroborated above.
def project(value):
    if isinstance(value, dict):
        return {k: project(v) for k, v in value.items() if k != "provenance"}
    if isinstance(value, list):
        return [project(v) for v in value]
    return value

def compare(candidate):
    for kind in ("entities", "metrics"):
        actual, expected = map(project, (candidate[kind], v2[kind]))
        for a, e in zip(actual, expected, strict=True):
            if "requirement_level" not in e:
                assert a.pop("requirement_level", "recommended") == "recommended"
            assert a == e, (kind, a, e)

compare(materialized)
if (root / "native.json").exists():
    compare(load("native.json")["registry"])
PY

refused() {
    if cue-native/import-mixed.sh "$@" >"$tmp/refused.cue" 2>"$tmp/refused.err"; then
        echo "unexpected importer acceptance: $*" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
}
refused "$source/registry.yaml" "$source/entities.yaml"
grep -F 'display_name is source-only' "$tmp/refused.err" >/dev/null
sed 's/role: identifying/role: descriptive/' "$source/entities.yaml" >"$tmp/no-identity.yaml"
refused --with-sources "$source/registry.yaml" "$tmp/no-identity.yaml" "$source/association.yaml"
sed 's/name: openshift.clusterquota/name: openshift.unmatched/' "$source/entities.yaml" >"$tmp/mismatched-name.yaml"
refused --with-sources "$source/registry.yaml" "$tmp/mismatched-name.yaml"
sed 's/role: identifying/role: identifying\n        requirement_level: opt_in/' "$source/entities.yaml" >"$tmp/identity-opt-in.yaml"
refused --with-sources "$source/registry.yaml" "$tmp/identity-opt-in.yaml"
sed 's/      - openshift.clusterquota/      - openshift.missing/' "$source/association.yaml" >"$tmp/unknown-association.yaml"
refused --with-sources "$source/registry.yaml" "$source/entities.yaml" "$tmp/unknown-association.yaml"
printf '%s\n' 'Authentic V1 named entity survives canonical import; exact stock V2 role/association payloads and source metadata retained.'
