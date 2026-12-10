#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
provider=https://events.example/provider/1.0.0
consumer=https://events.example/consumer/1.0.0
mkdir "$tmp/provider" "$tmp/consumer"
cat >"$tmp/provider/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $provider
stability: stable
YAML
cat >"$tmp/provider/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    brief: Code.
    stability: stable
    type: int
    examples: [9007199254740992, 9007199254740993]
  - key: lab.required
    brief: Required code family.
    stability: stable
    type: string
events:
  - name: lab.visible
    brief: Visible.
    stability: stable
    attributes:
      - ref: lab.code
        requirement_level:
          conditionally_required: when active
      - ref: lab.required
        requirement_level: required
  - name: lab.default
    brief: Explicit default.
    stability: stable
    requirement_level: recommended
  - name: lab.hidden
    brief: Hidden.
    stability: stable
    annotations:
      dependency_resolution:
        exclude: true
event_refinements:
  - id: lab.visible.special
    ref: lab.visible
    note: Named override.
YAML
cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $consumer
stability: stable
dependencies:
  - schema_url: $provider
    registry_path: '$tmp/provider-pkg'
YAML
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
imports:
  events:
    - 'lab.vis?ble'
    - 'lab.{visible,default}'
    - 'lab.visible.special'
    - 'lab.hid*'
    - 'lab.fault*'
    - 'lab.fault*'
YAML
package() {
    "$stock" --quiet registry package --v2 --skip-policies --diagnostic-format json --diagnostic-stdout \
        --resolved-registry-uri resolved.yaml -r "$tmp/$1" -o "$tmp/$2" >"$tmp/$2-diagnostics.json"
}
successful() {
    package "$1" "$2" || { cat "$tmp/$2-diagnostics.json" >&2; return 1; }
    "$cue" export "$tmp/$2/resolved.yaml" >"$tmp/$2.json"
}
successful provider provider-pkg
successful consumer imports-pkg
cat >>"$tmp/consumer/model.yaml" <<'YAML'
event_refinements:
  - id: lab.child
    ref: lab.visible
    note: Child.
YAML
successful consumer child-pkg
cp "$tmp/consumer/model.yaml" "$tmp/with-child.yaml"
for case in remove required absent; do
    case "$case" in
        remove) key=lab.code ;;
        required) key=lab.required ;;
        absent) key=lab.absent ;;
    esac
    cp "$tmp/with-child.yaml" "$tmp/consumer/model.yaml"
    printf '    attributes:\n      - unref: %s\n' "$key" >>"$tmp/consumer/model.yaml"
    if [ "$case" = remove ]; then
        successful consumer remove-pkg
    else
        if package consumer "$case-pkg"; then
            printf 'Expected stock to reject event attribute removal: %s\n' "$key" >&2
            exit 1
        fi
        test ! -e "$tmp/$case-pkg/resolved.yaml"
        test ! -e "$tmp/$case-pkg/manifest.yaml"
        case "$case" in
            required) expected='required by `lab.visible`' ;;
            absent) expected='is not inherited' ;;
        esac
        grep -F "$expected" "$tmp/$case-pkg-diagnostics.json" >/dev/null
    fi
done
cp "$tmp/with-child.yaml" "$tmp/consumer/model.yaml"
cat >>"$tmp/consumer/model.yaml" <<'YAML'
events:
  - name: lab.visible
    brief: Rival local.
    stability: stable
YAML
if package consumer rivalry; then
    printf 'Expected a local/imported event collision to fail.\n' >&2
    exit 1
fi
test ! -e "$tmp/rivalry/manifest.yaml"
test ! -e "$tmp/rivalry/resolved.yaml"

python3 - "$tmp" "$provider" "$consumer" <<'PY'
import json
import sys
from pathlib import Path

root, provider, consumer = Path(sys.argv[1]), *sys.argv[2:]
def read(name):
    return json.loads((root / (name + ".json")).read_text())
def diagnostics(case):
    return [row["error"] for row in read(case + "-diagnostics")]

source = read("provider-pkg")
assert [e["name"] for e in source["registry"]["events"]] == ["lab.default", "lab.hidden", "lab.visible"]
hidden = source["registry"]["events"][1]
assert hidden["annotations"] == {"dependency_resolution": {"exclude": True}}
assert [r["id"] for r in source["refinements"]["events"]] == [
    "lab.default", "lab.hidden", "lab.visible", "lab.visible.special"
]

for case in ("imports-pkg", "child-pkg", "remove-pkg"):
    package = read(case)
    default, visible = package["registry"]["events"]
    assert [default["name"], visible["name"]] == ["lab.default", "lab.visible"]
    assert default["requirement_level"] == "recommended"
    assert "requirement_level" not in visible
    assert package["dependencies"] == [provider]
    assert "note" not in visible
    attrs = {package["attribute_catalog"][use["base"]]["key"]: use for use in visible["attributes"]}
    assert set(attrs) == {"lab.code", "lab.required"}
    assert attrs["lab.required"]["requirement_level"] == "required"
    attr_use = attrs["lab.code"]
    assert attr_use["requirement_level"] == {"conditionally_required": "when active"}
    attr = package["attribute_catalog"][attr_use["base"]]
    assert attr["examples"] == [2**53, 2**53+1]
    assert attr["key"] == "lab.code"
    assert {package["dependencies"][row["provenance"]["source"]]
            for row in [default, visible, attr]} == {provider}
    refs = {row["id"]: row for row in package["refinements"]["events"]}
    assert refs.pop("lab.default") == {**default, "id": "lab.default"}
    assert refs.pop("lab.visible") == {**visible, "id": "lab.visible"}
    if case in ("child-pkg", "remove-pkg"):
        # The child is authored locally, but its attribute binding isn't.
        local = {k: v for k, v in visible.items() if k != "provenance"}
        if case == "remove-pkg":
            local["attributes"] = [attrs["lab.required"]]
        child = refs.pop("lab.child")
        assert child == {**local, "id": "lab.child", "note": "Child."}
        for use in child["attributes"]:
            row = package["attribute_catalog"][use["base"]]
            assert package["dependencies"][row["provenance"]["source"]] == provider
    assert not refs
    misses = [e["UnmatchedImport"] for e in diagnostics(case) if "UnmatchedImport" in e]
    assert misses == [
        {"pattern": pattern, "signal": "events"}
        for pattern in ["lab.visible.special", "lab.hid*", "lab.fault*", "lab.fault*"]
    ]

fatal, = diagnostics("rivalry")
collisions = {kind: value for error in fatal["Resolver"]["CompoundError"] for kind, value in error.items()}
assert set(collisions) == {"DuplicateGroupId", "DuplicateGroupName"}
assert collisions["DuplicateGroupId"]["group_id"] == "event.lab.visible"
assert collisions["DuplicateGroupName"]["group_name"] == "lab.visible"
for details in collisions.values():
    assert {p["schema_url"] for p in details["provenances"]} == {provider, consumer}
PY

# The native host matches globs while CUE owns event visibility, package
# pins, stable symbol ownership and the resolved signal definitions.
native=${WEAVER_CLI:-target/debug/weaver}
CUE="$cue" cue-native/read-event-catalog.sh "$tmp/provider-pkg" >"$tmp/catalog.json"
"$cue" import -p registry "$tmp/catalog.json" -o "$tmp/catalog.cue"
cat >"$tmp/selection.cue" <<CUE
package registry
publication: {schema_url: "$consumer", stability: "stable"}
registry: event_selectors: {
    provider_schema_url: "$provider"
    patterns: ["lab.vis?ble", "lab.{visible,default}", "lab.visible.special", "lab.hid*", "lab.fault*", "lab.fault*"]
}
CUE
native_package() {
    output=$1
    source=$2
    shift 2
    "$native" --quiet registry package --v2 --skip-policies --diagnostic-format json --diagnostic-stdout \
        --resolved-registry-uri resolved.yaml --cue-file "$tmp/catalog.cue" \
        --cue-file "$source" -o "$tmp/$output" "$@" >"$tmp/$output-diagnostics.json"
}
native_package native-pkg "$tmp/selection.cue"

for artifact in manifest resolved; do
    "$cue" import -p registry -l expected: "$tmp/imports-pkg/$artifact.yaml" -o "$tmp/expected.cue" -f
    "$cue" import -p registry -l actual: "$tmp/native-pkg/$artifact.yaml" -o "$tmp/actual.cue" -f
    "$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
# Diagnostic parity compares only unmatched-pattern occurrences. The
# stock YAML unstable-format warning is absent for native CUE input.
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def warnings(name):
    items = json.loads((root / f"{name}-diagnostics.json").read_text())
    return [d["error"]["UnmatchedImport"] for d in items if "UnmatchedImport" in d["error"]]
assert len(warnings("imports-pkg")) == 4
assert warnings("native-pkg") == warnings("imports-pkg")
PY

sed 's/"lab.vis?ble", "lab.{visible,default}", //g' "$tmp/selection.cue" >"$tmp/misses.cue"
native_package native-misses "$tmp/misses.cue"
"$cue" export "$tmp/native-misses/resolved.yaml" -e registry.events >"$tmp/miss-events.json"
test "$(cat "$tmp/miss-events.json")" = '[]'

native_refuse() {
    name=$1
    expected=$2
    shift 2
    if native_package "$name" "$@" >"$tmp/refused-stdout.txt" 2>"$tmp/refused-stderr.txt"; then
        printf 'Native event import unexpectedly accepted: %s\n' "$name" >&2
        exit 1
    fi
    grep -F "$expected" "$tmp/$name-diagnostics.json" "$tmp/refused-stderr.txt" >/dev/null
    test ! -e "$tmp/$name"
}
sed "s|$provider|https://events.example/wrong/1.0.0|" "$tmp/selection.cue" >"$tmp/wrong-pin.cue"
native_refuse native-wrong-pin _eventImportChecks "$tmp/wrong-pin.cue"
cat >"$tmp/refinement.cue" <<'CUE'
package registry
registry: event_refinements: "lab.child": {ref: "lab.visible", note: "Child."}
CUE
native_package native-child "$tmp/selection.cue" --cue-file "$tmp/refinement.cue"
cat >"$tmp/remove.cue" <<'CUE'
package registry
registry: event_refinements: "lab.child": attributes: [{unref: "lab.code"}]
CUE
native_package native-remove "$tmp/selection.cue" --cue-file "$tmp/refinement.cue" --cue-file "$tmp/remove.cue"
for case in child remove; do
    for artifact in manifest resolved; do
        "$cue" import -p registry -l expected: "$tmp/$case-pkg/$artifact.yaml" -o "$tmp/expected.cue" -f
        "$cue" import -p registry -l actual: "$tmp/native-$case/$artifact.yaml" -o "$tmp/actual.cue" -f
        "$cue" export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
    done
done
for case in required absent; do
    sed "s/lab.code/lab.$case/" "$tmp/remove.cue" >"$tmp/remove-$case.cue"
    case "$case" in
        required) expected='required by the parent' ;;
        absent) expected='is not inherited' ;;
    esac
    native_refuse "native-remove-$case" "$expected" "$tmp/selection.cue" \
        --cue-file "$tmp/refinement.cue" --cue-file "$tmp/remove-$case.cue"
done

# Named published children and unmatched bases do not become visible
# for exact lookup through the wildcard binding lane.
sed 's/lab.visible/lab.visible.special/' "$tmp/refinement.cue" >"$tmp/named-child.cue"
native_refuse native-refine-named selectedParent "$tmp/selection.cue" --cue-file "$tmp/named-child.cue"
native_refuse native-refine-unmatched selectedParent "$tmp/misses.cue" --cue-file "$tmp/refinement.cue"
sed 's/lab.child/lab.another/' "$tmp/refinement.cue" >"$tmp/second-child.cue"
native_refuse native-refine-twice refinementCount "$tmp/selection.cue" \
    --cue-file "$tmp/refinement.cue" --cue-file "$tmp/second-child.cue"
sed 's/unref/ref/' "$tmp/remove.cue" >"$tmp/addition.cue"
native_refuse native-refine-addition bindingRemovals "$tmp/selection.cue" \
    --cue-file "$tmp/refinement.cue" --cue-file "$tmp/addition.cue"
sed 's/Child\.//' "$tmp/refinement.cue" >"$tmp/empty-note.cue"
native_refuse native-refine-empty-note nonemptyNote "$tmp/selection.cue" --cue-file "$tmp/empty-note.cue"
sed 's/lab.child/lab.visible/' "$tmp/refinement.cue" >"$tmp/refinement-collision.cue"
native_refuse native-refine-collision noIDCollision "$tmp/selection.cue" --cue-file "$tmp/refinement-collision.cue"
cat >"$tmp/rival.cue" <<'CUE'
package registry
registry: events: "lab.visible": {brief: "Local rival.", stability: "stable"}
CUE
native_refuse native-rival noLocalDuplicates "$tmp/selection.cue" --cue-file "$tmp/rival.cue"

# A tree with dependency indices or hidden rows masquerading as selected
# names must not publish artifacts through the bounded adapter.
if CUE="$cue" cue-native/read-event-catalog.sh "$tmp/imports-pkg" >"$tmp/dependent.json" 2>&1; then
    printf 'Catalog reader accepted a package with dependencies.\n' >&2
    exit 1
fi
cat >"$tmp/forged.cue" <<'CUE'
package registry
_eventGlobMatches: [["lab.hidden"], [], [], [], [], []]
CUE
if "$cue" export cue-native/registry.cue "$tmp/catalog.cue" "$tmp/selection.cue" "$tmp/forged.cue" \
    -e resolvedRegistry >"$tmp/forged.json" 2>"$tmp/forged-error.txt"; then
    printf 'Canonical model accepted an excluded event in the selector output.\n' >&2
    exit 1
fi
test ! -s "$tmp/forged.json"
grep -F _eventImportChecks "$tmp/forged-error.txt" >/dev/null
