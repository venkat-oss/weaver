#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/attribute-use-annotations
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
test "$("$stock" --version)" = 'weaver 0.29.0'
mkdir "$tmp/provider" "$tmp/consumer"
printf '# Isolated configuration.\n' >"$tmp/config.toml"
provider=https://provider.example/schema/1.0.0
consumer=https://consumer.example/schema/1.0.0
cp "$fixture/provider.yaml" "$tmp/provider/model.yaml"
cp "$fixture/consumer.yaml" "$tmp/consumer/model.yaml"
printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$provider" >"$tmp/provider/manifest.yaml"
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $consumer
stability: stable
dependencies:
  - schema_url: $provider
    registry_path: '$tmp/provider-package'
YAML
stock_package() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -r "$1" -o "$2" 2>"$2.log" || { cat "$2.log" >&2; return 1; }
}
native_package() {
    "$native" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --diagnostic-format json --resolved-registry-uri resolved.yaml "$@"
}
import_source() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$1" -l source: -e registry >"$tmp/import.json" &&
        "$cue_bin" import -f -p registry -l registry: "$tmp/import.json" -o "$2"
}
stock_package "$tmp/provider" "$tmp/provider-package"
stock_package "$tmp/consumer" "$tmp/stock"
import_source "$fixture/provider.yaml" "$tmp/native-provider.cue"
printf '\npublication: {schema_url: "%s", stability: "stable"}\n' "$provider" >>"$tmp/native-provider.cue"
import_source "$fixture/consumer.yaml" "$tmp/native-consumer.cue"
cat >>"$tmp/native-consumer.cue" <<CUE
registry: group_dependency: {schema_url: "$provider", group: "lab.external_group"}
publication: {schema_url: "$consumer", stability: "stable"}
CUE
native_package -o "$tmp/native-provider" --cue-file "$tmp/native-provider.cue"
CUE="$cue_bin" cue-native/read-group-provider.sh "$tmp/provider-package" lab.external_group >"$tmp/stock-group.cue"
CUE="$cue_bin" cue-native/read-group-provider.sh "$tmp/native-provider" lab.external_group >"$tmp/native-group.cue"
for lane in stock native; do
    "$cue_bin" export cue-native/registry.cue "$tmp/$lane-group.cue" -e dependencyInputs.groupProvider >"$tmp/$lane-group.json"
done
python3 - "$tmp/stock-group.json" "$tmp/native-group.json" <<'PYTHON'
import json
import sys
from pathlib import Path
assert json.loads(Path(sys.argv[1]).read_bytes()) == json.loads(Path(sys.argv[2]).read_bytes())
PYTHON
for lane in provider-package native-provider; do
    if CUE="$cue_bin" cue-native/read-provider.sh "$tmp/$lane" lab.hidden >"$tmp/rejected.cue" 2>"$tmp/rejected.log"; then
        echo "Read back a dependency-private definition from $lane" >&2
        exit 1
    fi
    test ! -s "$tmp/rejected.cue"
done
native_package -o "$tmp/native" --cue-file "$tmp/native-consumer.cue" --cue-file "$tmp/native-group.cue"
"$cue_bin" import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -f -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
"$cue_bin" export "$tmp/native/resolved.yaml" >"$tmp/wire.json"
"$cue_bin" export "$tmp/native/manifest.yaml" >"$tmp/manifest.json"
"$cue_bin" export cue-native/registry.cue "$tmp/native-consumer.cue" "$tmp/native-group.cue" -e resolvedRegistry >"$tmp/model.json"
python3 - "$tmp" "$provider" <<'PY'
import json
import sys
from pathlib import Path

root, provider = Path(sys.argv[1]), sys.argv[2]
read = lambda name: json.loads((root / (name + ".json")).read_bytes())
wire, model = read("wire"), read("model")
catalog = wire["attribute_catalog"]
canonical = {catalog[i]["key"]: catalog[i] for i in wire["registry"]["attributes"]}

def uses(signal):
    return {catalog[ref["base"]]["key"]: catalog[ref["base"]] for ref in signal["attributes"]}

def annotated(exclude):
    return {"code_generation": {"exclude": exclude}, "value": {"unbounded_size": True}}

metrics = {m["name"]: uses(m) for m in wire["registry"]["metrics"]}
assert canonical["lab.same"]["annotations"] == annotated(True)
assert "annotations" not in canonical["lab.bare"]
assert metrics["lab.omitted"]["lab.same"] == canonical["lab.same"]
assert metrics["lab.omitted"]["lab.bare"] == canonical["lab.bare"]
assert metrics["lab.direct"]["lab.same"]["annotations"] == annotated(False)
assert metrics["lab.direct"]["lab.bare"]["annotations"] == {"code_generation": {}}
assert metrics["lab.local_group_use"]["lab.same"]["annotations"] == annotated(False)
external = metrics["lab.external_group_use"]["lab.external"]
assert external["annotations"] == annotated(False) and external["note"] == "Provider binding."
assert wire["dependencies"][external["provenance"]["source"]] == provider
unpatched_external = model["external_attribute_groups"][provider]["lab.external_group"]["lab.external"]
assert unpatched_external["annotations"] == annotated(True)
assert unpatched_external["provenance"]["source"] == provider
assert "lab.external" not in canonical and "lab.hidden" not in canonical
assert read("manifest")["dependencies"] == [{"schema_url": provider}]
assert uses(next(row for row in wire["refinements"]["metrics"] if row["id"] == "lab.override"))["lab.same"]["annotations"] == annotated(True)
for kind in ("spans", "events"):
    assert uses(wire["registry"][kind][0])["lab.same"]["annotations"] == annotated(False)
entity = wire["registry"]["entities"][0]
assert catalog[entity["description"][0]["base"]]["annotations"] == {"code_generation": {}}
assert catalog[entity["identity"][0]]["annotations"] == annotated(True)
assert catalog[next(row for row in wire["refinements"]["entities"] if row["id"] == "lab.sample.detail")["identity"][0]]["annotations"] == annotated(False)
PY
for kind in non-boolean definition-owned; do
    case "$kind" in
        non-boolean) field='code_generation: {exclude: "false"}'; needle=exclude ;;
        definition-owned) field='dependency_resolution: {exclude: false}'; needle=dependency_resolution ;;
    esac
    cat >"$tmp/invalid.yaml" <<YAML
file_format: definition/2
metrics: [{name: lab.invalid, instrument: counter, unit: "1", stability: stable, brief: Invalid override., attributes: [{ref: lab.same, annotations: {$field}}]}]
YAML
    if import_source "$tmp/invalid.yaml" "$tmp/invalid.cue" >"$tmp/rejected.out" 2>"$tmp/rejected.log"; then
        echo "Imported invalid binding annotations: $kind" >&2
        exit 1
    fi
    grep -Fq "$needle" "$tmp/rejected.log"
    test ! -e "$tmp/invalid.cue"
    cat >"$tmp/invalid.cue" <<CUE
package registry
// Use a map-only metric: lab.omitted imports with ordered bindings.
registry: metrics: "lab.annotation_probe": {
    instrument: "counter"
    unit: "1"
    stability: "stable"
    brief: "Reject invalid map annotations."
    attributes: "lab.same": {requirement_level: "recommended", annotations: {$field}}
}
CUE
    cp "$tmp/native/resolved.yaml" "$tmp/untouched.yaml"
    if native_package -o "$tmp/native" --cue-file "$tmp/native-consumer.cue" \
        --cue-file "$tmp/native-group.cue" --cue-file "$tmp/invalid.cue" >"$tmp/rejected.out" 2>"$tmp/rejected.log"; then
        echo "Packaged invalid binding annotations: $kind" >&2
        exit 1
    fi
    grep -Fq "$needle" "$tmp/rejected.log" "$tmp/rejected.out"
    cmp "$tmp/native/resolved.yaml" "$tmp/untouched.yaml"
    rm "$tmp/invalid.cue"
done
printf '%s\n' 'Typed code-generation binding overrides match stock recursively without changing dependency ownership.'
