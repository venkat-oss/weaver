#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=$(realpath "$(command -v "${CUE:-cue}")")
fixture=${WEAVER_SEMCONV_V140:?pinned OpenTelemetry semantic-conventions v1.40.0 checkout required}
pin=7fe537301d17919af7d7eb65b32e9be35da2c497
if [ "${1:-}" != --direct-only ]; then
    candidate=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

git -C "$fixture" archive "$pin" model/cicd/entities.yaml model/cicd/registry.yaml >"$tmp/fixture.tar"
tar -xf "$tmp/fixture.tar" -C "$tmp"
mv "$tmp/model/cicd" "$tmp/authentic"
rmdir "$tmp/model"
printf '# Intentionally empty.\n' >"$tmp/config.toml"
cat >"$tmp/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://v1-demotion.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {
    schema_url: "https://v1-demotion.example/schemas/1.0.0"
    stability: "development"
}
CUE

stock_run() {
    "$stock" --quiet --config "$tmp/config.toml" registry resolve --skip-policies \
        --format json --diagnostic-format json --v2="$1" -r model
}
check_case() (
    cd "$tmp/$1"
    cp "$tmp/manifest.yaml" model/manifest.yaml
    stock_run false >v1.json 2>v1.err
    stock_run true >v2.json 2>v2.err
    "$repo/cue-native/import-mixed.sh" --with-sources model/registry.yaml model/entities.yaml >native.cue
    "$cue" export native.cue >quoted.json
    work=$PWD
    (cd "$repo"; "$cue" export cue-native/registry.cue cue-native/materialized.cue "$work/native.cue" \
        -e materialized) >view.json
    if [ -n "${candidate:-}" ]; then
        "$candidate" --quiet --config "$tmp/config.toml" registry resolve --skip-policies \
            --format json --diagnostic-format json --v2 --cue-file native.cue --cue-file "$tmp/publication.cue" \
            >cli.json
    fi
)
# Keep stdout/artifacts absent on refusals, even if canonicalization could
# collapse otherwise-identical rows or an association could silently vanish.
refuse_native() {
    if "$repo/cue-native/import-mixed.sh" "$@" >"$tmp/refused.cue" 2>"$tmp/refused.err"; then
        echo "unexpected importer acceptance: $*" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
}
mkdir "$tmp/auth-work"
mv "$tmp/authentic" "$tmp/auth-work/model"
check_case auth-work

for lane in derived overridden explicit fallback; do
    mkdir -p "$tmp/$lane/model"
    cat >"$tmp/$lane/model/registry.yaml" <<'YAML'
groups:
  - id: registry.legacy
    type: attribute_group
    brief: Legacy properties.
    attributes:
      - id: legacy.id
        type: string
        brief: Legacy id.
        stability: development
        examples: [abc]
        role: identifying
YAML
    cat >"$tmp/$lane/model/entities.yaml" <<'YAML'
groups:
  - id: entity.legacy
    type: entity
    name: legacy
    brief: Legacy entity.
    note: Entity note.
    stability: development
    attributes:
      - ref: legacy.id
        requirement_level: required
YAML
done
printf '        role: descriptive\n' >>"$tmp/overridden/model/entities.yaml"
printf '        role: identifying\n' >>"$tmp/explicit/model/entities.yaml"
sed -i '/role: identifying/d' "$tmp/fallback/model/registry.yaml"
for lane in derived overridden explicit fallback; do
    check_case "$lane"
done

refuse_native "$tmp/derived/model/registry.yaml" "$tmp/derived/model/entities.yaml"
grep -F 'role is source-only' "$tmp/refused.err" >/dev/null
cat >"$tmp/overridden/model/association.yaml" <<'YAML'
groups:
  - id: metric.lab.gauge
    type: metric
    metric_name: lab.gauge
    instrument: gauge
    unit: '1'
    brief: Association to the legacy entity.
    stability: development
    entity_associations: [legacy]
YAML
(
    cd "$tmp/overridden"
    stock_run false >association-v1.json 2>association-v1.err
    if stock_run true >association-v2.json 2>association-v2.err; then exit 1; fi
    test ! -s association-v2.json
    grep -F 'metric.lab.gauge is associated with entity legacy' association-v2.err >/dev/null
    refuse_native --with-sources model/registry.yaml model/entities.yaml model/association.yaml
    grep -F 'unresolved entity association' "$tmp/refused.err" >/dev/null
)

# Duplicate normalized V2 group identities from supported inputs are refused
# independently of stock's additional inline-definition/refinement shapes.
cat >"$tmp/fallback/model/collision.yaml" <<'YAML'
groups:
  - id: attribute_group.entity.legacy
    type: attribute_group
    visibility: public
    brief: An unrelated group.
    stability: development
    attributes:
      - id: legacy.other
        type: string
        brief: Another key.
        stability: development
        examples: [def]
        requirement_level: required
YAML
(
    cd "$tmp/fallback"
    stock_run true >collision.json 2>collision.err
    grep -F 'CollidingV2SignalId' collision.err >/dev/null
    refuse_native --with-sources model/registry.yaml model/entities.yaml model/collision.yaml
    grep -F 'list.UniqueItems' "$tmp/refused.err" >/dev/null
)

for lane in collision refinement; do
    mkdir -p "$tmp/upstream-$lane/model"
    cp "$repo/crates/weaver_resolver/data/v2-entity-without-identity/$lane/registry.yaml" \
        "$tmp/upstream-$lane/model/registry.yaml"
    cp "$tmp/manifest.yaml" "$tmp/upstream-$lane/model/manifest.yaml"
    (
        cd "$tmp/upstream-$lane"
        stock_run false >v1.json 2>v1.err
        rc=0
        stock_run true >v2.json 2>v2.err || rc=$?
        case "$lane" in
            collision) test "$rc" -eq 0; grep -F 'CollidingV2SignalId' v2.err >/dev/null ;;
            refinement) test "$rc" -eq 1; test ! -s v2.json; grep -F 'entity.legacy.child' v2.err >/dev/null ;;
        esac
        refuse_native --with-sources model/registry.yaml
    )
done

mkdir -p "$tmp/v2-empty/model"
cp "$tmp/manifest.yaml" "$tmp/v2-empty/model/manifest.yaml"
cat >"$tmp/v2-empty/model/registry.yaml" <<'YAML'
file_format: definition/2
entities:
  - type: legacy
    brief: Still a V2 entity.
    stability: development
    identity: []
YAML
(
    cd "$tmp/v2-empty"
    for version in false true; do
        if stock_run "$version" >v2-empty.json 2>v2-empty.err; then exit 1; fi
        test ! -s v2-empty.json
        grep -F 'EntityMissingIdentity' v2-empty.err >/dev/null
    done
    if "$repo/cue-native/import-v2.sh" --signals model/registry.yaml >"$tmp/refused.json" 2>"$tmp/refused.err"; then
        echo 'V2 import accepted an empty entity identity' >&2
        exit 1
    fi
    test ! -s "$tmp/refused.json"
)

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
uri = "https://v1-demotion.example/schemas/1.0.0"

def clean(value):
    if isinstance(value, dict):
        return {k: clean(v) for k, v in value.items() if k != "provenance"}
    if isinstance(value, list):
        return [clean(v) for v in value]
    return value

def project(data):
    groups = {r["id"]: clean(r) for r in data.get("attribute_groups", [])}
    entities = {}
    for entity in data.get("entities", []):
        normalized = clean(entity)
        # Stock omits the default materialized by the CUE view.
        assert normalized.pop("requirement_level", "recommended") == "recommended"
        if normalized.get("description") == []:
            del normalized["description"]
        entities[entity["type"]] = normalized
    return groups, entities

for lane in ("auth-work", "derived", "overridden", "explicit", "fallback"):
    work = root / lane
    read = lambda name: json.loads((work / name).read_text())
    stock = project(read("v2.json")["registry"])
    native = read("quoted.json")
    assert project(read("view.json")) == stock, lane
    if (work / "cli.json").exists():
        assert project(read("cli.json")["registry"]) == stock, lane
    expected_ids = sorted(stock[0])
    receipt = native.get("mixedImportDiagnostics", [])
    assert sorted(receipt, key=lambda r: r["group_id"]) == [
        {"code": "EntityConvertedToAttributeGroup", "group_id": id, "source_path": str(work / "model/entities.yaml")}
        for id in expected_ids
    ], lane
    if expected_ids:
        assert sorted(
            (x["error"]["EntityConvertedToAttributeGroup"] for x in read("v2.err")),
            key=lambda p: p["group_id"],
        ) == [{"group_id": id, "provenance": {"path": "model/entities.yaml", "schema_url": uri}}
              for id in expected_ids]
    else:
        assert not (work / "v2.err").read_text().strip()
    if lane == "auth-work":
        assert expected_ids == ["entity.cicd.pipeline", "entity.cicd.pipeline.run", "entity.cicd.worker"]
        groups = stock[0]
        worker = {a["key"]: a for a in groups["entity.cicd.worker"]["attributes"]}
        assert worker["cicd.worker.id"]["requirement_level"] == "required"
        assert worker["cicd.worker.name"]["requirement_level"] == "recommended"
        assert worker["cicd.worker.url.full"]["requirement_level"] == {"recommended": "If available"}
        continue
    source, use = [row["definition"]["groups"][0]["attributes"][0] for row in native["mixedInputSources"]]
    assert source.get("role") == (None if lane == "fallback" else "identifying")
    assert use.get("role") == {"overridden": "descriptive", "explicit": "identifying"}.get(lane)
    legacy = next(group for group in read("v1.json")["groups"] if group["id"] == "entity.legacy")
    [bound] = legacy["attributes"]
    assert bound.get("role") == {
        "derived": "identifying", "overridden": "descriptive", "explicit": "identifying", "fallback": None
    }[lane]
    assert bool(expected_ids) == (lane in ("overridden", "fallback"))
    if expected_ids:
        assert stock[0]["entity.legacy"]["attributes"][0]["requirement_level"] == "required"
    else:
        assert "requirement_level" not in stock[1]["legacy"]["identity"][0]
PY
printf '%s\n' 'Pinned V1 CICD entities demote to exact public groups; effective role precedence and fail-closed boundaries verified.'
