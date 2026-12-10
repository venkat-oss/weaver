#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/legacy-mixed-oracle
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/mixed source"
root="$tmp/mixed source"
cp "$fixture/legacy.yaml" "$root/legacy.yaml"
cp "$fixture/modern.yaml" "$root/modern.yaml"
cat >"$root/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://mixed.example/schemas/1.0.0
stability: development
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry

publication: {
    schema_url: "https://mixed.example/schemas/1.0.0"
    stability: "development"
}
CUE
printf '# No overrides.\n' >"$tmp/config.toml"
package() {
    bin=$1
    destination=$2
    shift 2
    "$bin" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -o "$destination" "$@" >/dev/null 2>"$destination.log"
}
import() {
    CUE="$cue" cue-native/import-mixed.sh "$@"
}
assert_parity() {
    "$cue" import -f -p registry -l actual: "$2" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$3" -o "$tmp/expected.cue"
    "$cue" export "$1" "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
}
compare_package() {
    assert_parity cue-native/testdata/package/cli-parity.cue "$1/manifest.yaml" "$2/manifest.yaml"
    assert_parity cue-native/testdata/scalars/package-oracle.cue "$1/resolved.yaml" "$2/resolved.yaml"
}

import "$root/legacy.yaml" "$root/modern.yaml" >"$tmp/registry.cue"
import --with-sources "$root/modern.yaml" "$root/legacy.yaml" >"$tmp/with-sources.cue"
"$cue" export cue-native/registry.cue "$tmp/registry.cue" -e resolvedRegistry >"$tmp/registry.json"
"$cue" export cue-native/registry.cue "$tmp/with-sources.cue" -e resolvedRegistry >"$tmp/with-sources.json"
"$cue" export "$tmp/with-sources.cue" -e mixedInputSources >"$tmp/sources.json"
for name in modern legacy; do
    "$cue" export "$root/$name.yaml" >"$tmp/$name.json"
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

tmp = Path(sys.argv[1])
def read(name):
    return json.loads((tmp / (name + ".json")).read_text())

canonical = read("registry")
assert canonical == read("with-sources")
assert "mixedInputSources" not in (tmp / "registry.cue").read_text()
assert str(tmp) not in (tmp / "registry.cue").read_text()
assert canonical["explicit_requirements"]["metrics"] == {
    "lab.legacy": {},
    "lab.modern": {"requirement_level": "recommended"},
}
assert canonical["attributes"]["local"]["lab.old"]["examples"] == ["one", "two"]
assert canonical["metrics"]["lab.modern"]["attributes"]["lab.old"]["examples"] == ["two", "one"]
sources = read("sources")
assert sources == [
    {"path": str(tmp / "mixed source/modern.yaml"), "definition": read("modern")},
    {"path": str(tmp / "mixed source/legacy.yaml"), "definition": read("legacy")},
]
assert "file_format" not in sources[1]["definition"]
PY

package "$stock" "$tmp/stock" -r "$root"
package "$native" "$tmp/native" --cue-file "$tmp/registry.cue" --cue-file "$tmp/publication.cue"
compare_package "$tmp/native" "$tmp/stock"
for parent in stock native; do
    consumer="$tmp/$parent-consumer"
    mkdir "$consumer"
    cp "$fixture/consumer.yaml" "$consumer/model.yaml"
    cat >"$consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://mixed.example/schemas/1.0.0
    registry_path: '$tmp/$parent'
YAML
    package "$stock" "$tmp/$parent-consumed" -r "$consumer"
done
compare_package "$tmp/native-consumed" "$tmp/stock-consumed"
"$cue" export "$tmp/native-consumed/resolved.yaml" >"$tmp/downstream.json"
python3 - "$tmp/downstream.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    wire = json.load(source)
by_id = {r["id"]: r for r in wire["refinements"]["metrics"]}
assert set(by_id) == {"lab.consumer.legacy", "lab.consumer.modern"}
assert "requirement_level" not in by_id["lab.consumer.legacy"]
assert by_id["lab.consumer.modern"]["requirement_level"] == "recommended"
for refinement in by_id.values():
    (binding,) = refinement["attributes"]
    attribute = wire["attribute_catalog"][binding["base"]]
    assert wire["dependencies"][attribute["provenance"]["source"]] == "https://mixed.example/schemas/1.0.0"
PY

reject() {
    reason=$1
    shift
    if import "$@" >"$tmp/unsafe" 2>"$tmp/error"; then
        printf 'Mixed import unexpectedly accepted: %s\n' "$reason" >&2
        exit 1
    fi
    test ! -s "$tmp/unsafe"
}
# Valid declarations in separate source files do not get silently unified.
sed -e 's/key: lab.new/key: lab.old/' -e 's/name: lab.modern/name: lab.other/' \
    "$root/modern.yaml" >"$tmp/conflicting-attribute.yaml"
sed -e 's/name: lab.modern/name: lab.legacy/' -e 's/key: lab.new/key: lab.other/' \
    "$root/modern.yaml" >"$tmp/conflicting-metric.yaml"
cp "$root/modern.yaml" "$tmp/identical-modern.yaml"
sed -e 's/id: lab.old$/id: lab.other/' -e 's/metric\.lab\.legacy/metric.lab.other/' \
    -e 's/metric_name: lab.legacy/metric_name: lab.other/' "$root/legacy.yaml" >"$tmp/duplicate-group.yaml"
reject conflicting-attribute "$root/legacy.yaml" "$root/modern.yaml" "$tmp/conflicting-attribute.yaml"
grep -F '_attributeKeys:' "$tmp/error" >/dev/null
reject conflicting-metric "$root/legacy.yaml" "$root/modern.yaml" "$tmp/conflicting-metric.yaml"
grep -F '_metricNames:' "$tmp/error" >/dev/null
reject identical-definition "$root/legacy.yaml" "$root/modern.yaml" "$tmp/identical-modern.yaml"
grep -F '_attributeKeys:' "$tmp/error" >/dev/null
reject repeated-input "$root/legacy.yaml" "$root/modern.yaml" "$root/modern.yaml"
grep -F '_mixedPaths:' "$tmp/error" >/dev/null
reject duplicate-legacy-group "$root/legacy.yaml" "$root/modern.yaml" "$tmp/duplicate-group.yaml"
grep -F '_legacyIDs:' "$tmp/error" >/dev/null

sed '/type: attribute_group/a\    extends: lab.base' "$root/legacy.yaml" >"$tmp/extends.yaml"
sed '/file_format:/a\imports: {metrics: ["lab.*"]}' "$root/modern.yaml" >"$tmp/imports.yaml"
sed 's|definition/2|definition/3|' "$root/modern.yaml" >"$tmp/unknown.yaml"
{ cat "$root/legacy.yaml"; printf '\n---\n'; cat "$root/modern.yaml"; } >"$tmp/two-documents.yaml"
reject unsupported-legacy-extension "$tmp/extends.yaml" "$root/modern.yaml"
reject unsupported-modern-selector "$root/legacy.yaml" "$tmp/imports.yaml"
reject unsupported-format "$root/legacy.yaml" "$tmp/unknown.yaml"
reject multiple-documents "$tmp/two-documents.yaml"
reject only-modern-input "$root/modern.yaml"

# Explicit and implicit V1 markers normalize to the same registry.
{ printf 'file_format: definition/1\n'; cat "$root/legacy.yaml"; } >"$tmp/explicit-v1.yaml"
import "$tmp/explicit-v1.yaml" "$root/modern.yaml" >"$tmp/explicit.cue"
"$cue" export cue-native/registry.cue "$tmp/explicit.cue" -e resolvedRegistry >"$tmp/explicit.json"
cmp "$tmp/registry.json" "$tmp/explicit.json"
printf '%s\n' 'CUE mixed import: stock package and downstream parity, source preservation, and fail-closed input checks.'
