#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/legacy-mixed-extends
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
for lane in mixed modern; do
    mkdir "$tmp/$lane"
    cp "$fixture/modern.yaml" "$tmp/$lane/modern.yaml"
    cat >"$tmp/$lane/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://mixed.example/schemas/1.0.0
stability: development
YAML
done
cp "$fixture/base.yaml" "$fixture/child.yaml" "$tmp/mixed/"
cp "$fixture/converted.yaml" "$tmp/modern/"
printf 'package registry\npublication: {schema_url: "https://mixed.example/schemas/1.0.0", stability: "development"}\n' >"$tmp/publication.cue"
printf '# No overrides.\n' >"$tmp/config.toml"

package() {
    bin=$1
    directory=$2
    shift 2
    "$bin" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -o "$directory" "$@" >"$directory.stdout" 2>"$directory.stderr" || {
        cat "$directory.stderr" >&2
        return 1
    }
}
parity() {
    "$cue" import -f -p registry -l actual: "$1/resolved.yaml" -o "$tmp/actual.cue"
    "$cue" import -f -p registry -l expected: "$2/resolved.yaml" -o "$tmp/expected.cue"
    "$cue" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
}
mixed_import() {
    CUE="$cue" cue-native/import-mixed.sh "$@"
}

# The edge crosses files; neither file nor input position defines ownership.
mixed_import --with-sources "$tmp/mixed/child.yaml" "$tmp/mixed/modern.yaml" "$tmp/mixed/base.yaml" >"$tmp/registry.cue"
"$cue" export cue-native/registry.cue "$tmp/registry.cue" -e resolvedRegistry >"$tmp/canonical.json"
"$cue" export "$tmp/registry.cue" -e mixedInputSources >"$tmp/source.json"
package "$native" "$tmp/native-package" --cue-file "$tmp/registry.cue" --cue-file "$tmp/publication.cue"
for lane in mixed modern; do
    package "$stock" "$tmp/$lane-package" -r "$tmp/$lane"
    parity "$tmp/native-package" "$tmp/$lane-package"
done
for parent in mixed native; do
    mkdir "$tmp/$parent-consumer"
    cp "$fixture/consumer.yaml" "$tmp/$parent-consumer/model.yaml"
    cat >"$tmp/$parent-consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://mixed.example/schemas/1.0.0
    registry_path: '$tmp/$parent-package'
YAML
    package "$stock" "$tmp/$parent-readback" -r "$tmp/$parent-consumer"
done
parity "$tmp/native-readback" "$tmp/mixed-readback"
"$cue" export "$tmp/native-readback/resolved.yaml" >"$tmp/downstream.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

directory = Path(sys.argv[1])
def load(path):
    return json.loads((directory / path).read_text())

registry = load("canonical.json")
base, child = (registry["attribute_groups"][f"lab.{name}"] for name in ("base", "child"))
assert base["declaration"]["note"] == "Parent group note."
assert "note" not in child["declaration"]
assert child["declaration"]["attributes"][:3] == [
    {"ref_group": "lab.base"},
    {"ref": "lab.code", "note": "Child field note.", "examples": ["b", "a"]},
    {"ref": "lab.keep", "requirement_level": "required"},
]
assert base["attributes"]["lab.code"]["requirement_level"] == "required"
assert base["attributes"]["lab.keep"]["requirement_level"] == "opt_in"
assert child["attributes"]["lab.code"]["requirement_level"] == "required"
assert child["attributes"]["lab.code"]["note"] == "Child field note."
assert child["attributes"]["lab.code"]["examples"] == ["b", "a"]
assert child["attributes"]["lab.keep"]["requirement_level"] == "required"
assert child["attributes"]["lab.keep"]["examples"] == ["retained"]
assert "requirement_level" not in registry["attributes"]["local"]["lab.code"]
assert registry["attributes"]["local"]["lab.code"]["examples"] == ["a", "b"]
assert load("source.json")[0]["definition"]["groups"][0]["extends"] == "attribute_group.lab.base"

downstream = load("downstream.json")
(metric,) = downstream["registry"]["metrics"]
owners = downstream["dependencies"]
bindings = {}
for binding in metric["attributes"]:
    attribute = downstream["attribute_catalog"][binding["base"]]
    assert owners[attribute["provenance"]["source"]] == "https://mixed.example/schemas/1.0.0"
    bindings[attribute["key"]] = (binding["requirement_level"], attribute["examples"])
assert bindings == {
    "lab.code": ("required", ["b", "a"]),
    "lab.extra": ("recommended", ["modern-example"]),
    "lab.keep": ("required", ["retained"]),
}
PY

reject() {
    reason=$1
    shift
    if mixed_import "$@" >"$tmp/unsafe" 2>"$tmp/error"; then
        printf 'Mixed group extension unexpectedly accepted: %s\n' "$reason" >&2
        exit 1
    fi
    test ! -s "$tmp/unsafe"
}
sed 's/extends: attribute_group.lab.base/extends: lab.base/' "$fixture/child.yaml" >"$tmp/wrong-raw-parent.yaml"
sed 's/extends: attribute_group.lab.base/extends: attribute_group.lab.child/' "$fixture/child.yaml" >"$tmp/self-cycle.yaml"
sed 's/id: attribute_group.lab.child/id: attribute_group.lab.third/; s/extends: attribute_group.lab.base/extends: attribute_group.lab.child/' \
    "$fixture/child.yaml" >"$tmp/nested.yaml"
sed 's/id: attribute_group.lab.base/id: lab.base/; s/id: lab.code/id: lab.other/; s/id: lab.keep/id: lab.other_keep/' \
    "$fixture/base.yaml" >"$tmp/collision.yaml"
sed '/visibility: public/d; /note: Parent group note./d; /requirement_level:/d' "$fixture/base.yaml" >"$tmp/private-parent.yaml"
reject private-parent "$tmp/private-parent.yaml" "$fixture/child.yaml" "$fixture/modern.yaml"
reject wrong-raw-parent "$fixture/base.yaml" "$tmp/wrong-raw-parent.yaml" "$fixture/modern.yaml"
reject self-cycle "$fixture/base.yaml" "$tmp/self-cycle.yaml" "$fixture/modern.yaml"
reject nested "$fixture/base.yaml" "$fixture/child.yaml" "$tmp/nested.yaml" "$fixture/modern.yaml"
grep -F 'nested legacy public group extension is not supported' "$tmp/error" >/dev/null
reject normalized-group-collision "$fixture/base.yaml" "$fixture/child.yaml" "$tmp/collision.yaml" "$fixture/modern.yaml"
grep -F '_groupIDs:' "$tmp/error" >/dev/null
printf '%s\n' 'CUE mixed public group extends: retained inheritance and overrides, stock and downstream parity, unsafe edges refused.'
