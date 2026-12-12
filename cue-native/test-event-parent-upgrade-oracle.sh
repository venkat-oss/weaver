#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
old=https://example.test/member/1.0.0
new=https://example.test/member/1.1.0
parent=https://example.test/event/1.0.0
root=https://example.test/consumer/1.0.0
manifest() {
    mkdir "$tmp/$1"
    printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$2" >"$tmp/$1/manifest.yaml"
}
package_stock() {
    source_dir=$1; dest_dir=$2
    shift 2
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -r "$tmp/$source_dir" -o "$tmp/$dest_dir" "$@"
}
select_member() {
    member=$1
    cat >"$tmp/root/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: $root
stability: stable
dependencies:
  - schema_url: $parent
    registry_path: '$tmp/parent-pkg'
  - schema_url: $new
    registry_path: '$tmp/$member'
YAML
    cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$old" = "$tmp/old-pkg"
"$new" = "$tmp/$member"
"$parent" = "$tmp/parent-pkg"
TOML
}
manifest old "$old"
manifest new "$new"
manifest parent "$parent"
manifest root "$root"
select_member new-pkg
cat >"$tmp/old/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: string
    stability: stable
    brief: Original code.
    note: Original note.
    examples: [old]
YAML
sed 's/Original/Selected/g; s/\[old\]/[new]/' "$tmp/old/model.yaml" >"$tmp/new/model.yaml"
cat >>"$tmp/parent/manifest.yaml" <<YAML
dependencies:
  - schema_url: $old
    registry_path: '$tmp/old-pkg'
YAML
cat >"$tmp/parent/model.yaml" <<'YAML'
file_format: definition/2
events:
  - name: lab.event
    stability: stable
    brief: Parent event.
    requirement_level: opt_in
    attributes:
      - ref: lab.code
        requirement_level: recommended
        note: Parent binding note.
  - name: lab.omitted
    stability: stable
    brief: Omitted note.
    attributes:
      - ref: lab.code
        requirement_level: recommended
  - name: lab.equal
    stability: stable
    brief: Explicit equal note.
    attributes:
      - ref: lab.code
        requirement_level: recommended
        note: Original note.
  - name: lab.empty
    stability: stable
    brief: Explicit empty note.
    attributes:
      - ref: lab.code
        requirement_level: recommended
        note: ""
YAML
cat >"$tmp/root/model.yaml" <<'YAML'
file_format: definition/2
event_refinements:
  - id: lab.remove
    ref: lab.event
    attributes:
      - unref: lab.code
YAML
package_stock old old-pkg
package_stock new new-pkg
package_stock parent parent-pkg
for name in event omitted equal empty; do
    CUE="$cue_bin" cue-native/read-event-parent.sh "$tmp/parent-pkg" "lab.$name" >"$tmp/snapshot-$name.json"
done
package_stock root removed
# Run the selection control separately. The failing cases below deliberately
# have no sibling that retains lab.code and could fail for an unrelated reason.
sed '/event_refinements:/a\  - id: lab.retain\n    ref: lab.event' "$tmp/root/model.yaml" >"$tmp/retain.yaml"
mv "$tmp/root/model.yaml" "$tmp/remove.yaml"
cp "$tmp/retain.yaml" "$tmp/root/model.yaml"
for mode in omitted equal empty; do
    printf '  - id: lab.retain_%s\n    ref: lab.%s\n' "$mode" "$mode" >>"$tmp/root/model.yaml"
done
package_stock root retained
# Supplying the authored parent loads its original member definition.
# The stock adapter can then distinguish unchanged fields from overrides.
cp "$tmp/root/manifest.yaml" "$tmp/published-manifest.yaml"
cp "$tmp/config.toml" "$tmp/published-config.toml"
sed 's@/parent-pkg@/parent@g' "$tmp/published-manifest.yaml" >"$tmp/root/manifest.yaml"
sed 's@/parent-pkg@/parent@g' "$tmp/published-config.toml" >"$tmp/config.toml"
package_stock root retained-source
cp "$tmp/remove.yaml" "$tmp/root/model.yaml"
for pkg in parent-pkg removed retained retained-source; do
    "$cue_bin" export "$tmp/$pkg/resolved.yaml" >"$tmp/$pkg.json"
done
python3 - "$tmp" "$old" "$new" "$parent" <<'PY'
import json
import sys
from pathlib import Path

tmp, old, new, parent_url = sys.argv[1:]
def load(name):
    return json.loads((Path(tmp) / (name + ".json")).read_text())
def event(pkg, identifier):
    return next(item for item in pkg["refinements"]["events"] if item["id"] == identifier)
def binding(pkg, item):
    ref, = item["attributes"]
    row = pkg["attribute_catalog"][ref["base"]]
    return (row["key"], row["examples"], row.get("note"), ref["requirement_level"],
            pkg["dependencies"][row["provenance"]["source"]])

parent = load("parent-pkg")
assert binding(parent, event(parent, "lab.event")) == (
    "lab.code", ["old"], "Parent binding note.", "recommended", old)
removed = load("removed")
child = event(removed, "lab.remove")
assert child["name"] == "lab.event" and child["requirement_level"] == "opt_in"
assert not child.get("attributes")
retained = load("retained")
# Without the old canonical definition in stock's cache, a published
# parent keeps previously bound examples even though its owner changes.
assert binding(retained, event(retained, "lab.retain")) == (
    "lab.code", ["old"], "Parent binding note.", "recommended", new)
assert set(retained["dependencies"]) == {parent_url, new}
authored_parent = load("retained-source")
assert binding(authored_parent, event(authored_parent, "lab.retain")) == (
    "lab.code", ["new"], "Parent binding note.", "recommended", new)
assert set(authored_parent["dependencies"]) == {parent_url, new}
# Empty authored note becomes absent on the wire. With no old canonical
# comparison stock fills that absence; with evidence it remains distinct
# from the old nonempty canonical note.
for package, inherited_note, empty_note in [
    (retained, "Original note.", "Selected note."),
    (authored_parent, "Selected note.", None),
]:
    for mode, note in [("omitted", inherited_note), ("equal", inherited_note), ("empty", empty_note)]:
        row = binding(package, event(package, "lab.retain_" + mode))
        assert row[2] == note and row[4] == new, (mode, row)
for name, note in [("event", "Parent binding note."), ("omitted", "Original note."),
                   ("equal", "Original note."), ("empty", None)]:
    snap = load("snapshot-" + name)["dependencyInputs"]["eventParentSnapshot"]
    assert set(snap) == {"schema_url", "member_schema_url", "explicit_requirement", "resolved"}
    assert (snap["schema_url"], snap["member_schema_url"]) == (parent_url, old)
    assert snap["explicit_requirement"] == ({"requirement_level": "opt_in"} if name == "event" else {})
    row = snap["resolved"]["attributes"]["lab.code"]
    assert (row.get("note"), row["examples"], row["provenance"]["source"]) == (note, ["old"], old)
    assert snap["resolved"]["name"] == "lab." + name
PY
# Native parity consumes the original published snapshot and explicit
# canonical evidence, and leaves the dependency base out of registry.events.
for evidence in unavailable available; do
    for name in event empty; do
        select_member new-pkg
        if [ "$evidence" = available ]; then
            sed 's@/parent-pkg@/parent@g' "$tmp/published-manifest.yaml" >"$tmp/root/manifest.yaml"
            sed 's@/parent-pkg@/parent@g' "$tmp/published-config.toml" >"$tmp/config.toml"
            CUE="$cue_bin" cue-native/read-attribute-upgrade.sh --for-event-parent "$tmp/old-pkg" "$tmp/new-pkg" >"$tmp/upgrade.cue"
        else
            CUE="$cue_bin" cue-native/read-attribute-upgrade.sh --for-event-parent-selected "$tmp/new-pkg" >"$tmp/upgrade.cue"
        fi
        sed "s/ref: lab.event/ref: lab.$name/g" "$tmp/retain.yaml" >"$tmp/root/model.yaml"
        package_stock root "stock-$evidence-$name"
        "$cue_bin" import -f -p registry "$tmp/snapshot-$name.json" -o "$tmp/snapshot.cue"
        cat >"$tmp/native.cue" <<CUE
package registry
publication: {schema_url: "$root", stability: "stable"}
registry: {
    event_parent: {schema_url: "$parent", event: "lab.$name", selected_schema_url: "$new", original_evidence: "$evidence"}
    event_refinements: {
        "lab.remove": {ref: "lab.$name", attributes: [{unref: "lab.code"}]}
        "lab.retain": {ref: "lab.$name"}
    }
}
CUE
        "$cue_bin" vet -c cue-native/registry.cue "$tmp/native.cue" "$tmp/snapshot.cue" "$tmp/upgrade.cue"
        "${WEAVER_CLI:-target/debug/weaver}" --quiet registry package --v2 --skip-policies \
            --resolved-registry-uri resolved.yaml --cue-file "$tmp/native.cue" --cue-file "$tmp/snapshot.cue" \
            --cue-file "$tmp/upgrade.cue" -o "$tmp/native-$evidence-$name"
        "$cue_bin" import -f -p registry -l expected: "$tmp/stock-$evidence-$name/resolved.yaml" -o "$tmp/expected.cue"
        "$cue_bin" import -f -p registry -l actual: "$tmp/native-$evidence-$name/resolved.yaml" -o "$tmp/actual.cue"
        "$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
        "$cue_bin" export cue-native/registry.cue "$tmp/native.cue" "$tmp/snapshot.cue" "$tmp/upgrade.cue" \
            -e resolvedRegistry >"$tmp/native-model.json"
        python3 - "$tmp/native-model.json" "$old" "$new" "$parent" "$name" <<'PY3'
import json
import sys
from pathlib import Path

path, old, new, parent, name = sys.argv[1:]
model = json.loads(Path(path).read_text())
snapshot = model["selected_event_parent"]
assert model["dependencies"]["observed"][parent] == [old]
assert set(model["dependencies"]["closure"]) == {parent, new}
assert snapshot["published"]["resolved"]["attributes"]["lab.code"]["provenance"]["source"] == old
assert snapshot["selected"]["attributes"]["lab.code"]["provenance"]["source"] == new
assert not model["events"]
refinements = model["refinements"]["events"]
assert not refinements["lab.remove"]["resolved"]["attributes"]
assert refinements["lab.retain"]["resolved"]["name"] == "lab." + name
PY3
    done
done
cp "$tmp/remove.yaml" "$tmp/root/model.yaml"
"$cue_bin" import -f -p registry "$tmp/snapshot-event.json" -o "$tmp/snapshot.cue"
sed -e 's/lab.empty/lab.event/g' -e '/"lab.retain"/d' "$tmp/native.cue" >"$tmp/removal-only.cue"
cp "$tmp/new/model.yaml" "$tmp/selected.yaml"
for variant in missing excluded; do
    case "$variant" in
        missing) sed 's/lab.code/lab.other/' "$tmp/selected.yaml" ;;
        excluded) cat "$tmp/selected.yaml"
                  printf '    annotations: {dependency_resolution: {exclude: true}}\n' ;;
    esac >"$tmp/new/model.yaml"
    package_stock new "$variant-pkg"
    select_member "$variant-pkg"
    if package_stock root "rejected-$variant" --diagnostic-format=json --diagnostic-stdout >"$tmp/error.log" 2>&1; then
        echo "Stock allowed unref to hide a $variant upgraded parent binding" >&2
        exit 1
    fi
    grep -F 'lab.code' "$tmp/error.log" >/dev/null
    grep -F 'found in upgraded dependency schema' "$tmp/error.log" >/dev/null
    grep -F "$new" "$tmp/error.log" >/dev/null
    test ! -e "$tmp/rejected-$variant/resolved.yaml"
    CUE="$cue_bin" cue-native/read-attribute-upgrade.sh --for-event-parent "$tmp/old-pkg" "$tmp/$variant-pkg" >"$tmp/bad-upgrade.cue"
    if "${WEAVER_CLI:-target/debug/weaver}" --quiet registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml --cue-file "$tmp/removal-only.cue" --cue-file "$tmp/snapshot.cue" \
        --cue-file "$tmp/bad-upgrade.cue" -o "$tmp/native-rejected-$variant" >"$tmp/error.log" 2>&1; then
        echo "CUE allowed unref to hide a $variant selected member" >&2
        exit 1
    fi
    test ! -e "$tmp/native-rejected-$variant/resolved.yaml"
    if "$cue_bin" export cue-native/registry.cue "$tmp/removal-only.cue" "$tmp/snapshot.cue" "$tmp/bad-upgrade.cue" \
        -e resolvedRegistry >"$tmp/out" 2>"$tmp/error.log"; then
        echo "Direct CUE export accepted a $variant selected member" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
done
for variant in wrong-owner wrong-version missing-evidence unexpected-evidence; do
    case "$variant" in
        wrong-owner)
            sed "s@source: \"$old\"@source: \"$parent\"@" "$tmp/snapshot.cue" >"$tmp/wrong-owner.cue"
            set -- "$tmp/removal-only.cue" "$tmp/wrong-owner.cue" "$tmp/upgrade.cue" ;;
        wrong-version)
            sed "s@$new@https://example.test/member/2.0.0@g" "$tmp/removal-only.cue" >"$tmp/wrong-version.cue"
            sed "s@$new@https://example.test/member/2.0.0@g" "$tmp/upgrade.cue" >"$tmp/wrong-version-upgrade.cue"
            set -- "$tmp/wrong-version.cue" "$tmp/snapshot.cue" "$tmp/wrong-version-upgrade.cue" ;;
        missing-evidence)
            CUE="$cue_bin" cue-native/read-attribute-upgrade.sh --for-event-parent-selected "$tmp/new-pkg" >"$tmp/missing-evidence.cue"
            set -- "$tmp/removal-only.cue" "$tmp/snapshot.cue" "$tmp/missing-evidence.cue" ;;
        unexpected-evidence)
            sed 's/original_evidence: "available"/original_evidence: "unavailable"/' "$tmp/removal-only.cue" >"$tmp/unexpected-evidence.cue"
            set -- "$tmp/unexpected-evidence.cue" "$tmp/snapshot.cue" "$tmp/upgrade.cue" ;;
    esac
    if "$cue_bin" export cue-native/registry.cue "$@" -e resolvedRegistry >"$tmp/out" 2>"$tmp/error.log"; then
        echo "CUE accepted inconsistent event parent evidence: $variant" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
done
# Invalid wire metadata is not repaired by the reader. Use a JSON copy
# of the stock wire document so each mutation is explicit and isolated.
for variant in wrong-owner missing-owner bad-offset duplicate-binding duplicate-event no-bindings association wrong-package; do
    mkdir "$tmp/read-$variant"
    cp "$tmp/parent-pkg/manifest.yaml" "$tmp/read-$variant/manifest.yaml"
    python3 - "$tmp/parent-pkg.json" "$tmp/read-$variant/resolved.yaml" "$variant" <<'PY2'
import json
import sys
from pathlib import Path

source, dest, variant = sys.argv[1:]
wire = json.loads(Path(source).read_text())
event = next(e for e in wire["registry"]["events"] if e["name"] == "lab.event")
ref = event["attributes"][0]
row = wire["attribute_catalog"][ref["base"]]
if variant == "wrong-owner":
    row["provenance"]["source"] = 1
elif variant == "missing-owner":
    del row["provenance"]
elif variant == "bad-offset":
    ref["base"] = len(wire["attribute_catalog"])
elif variant == "duplicate-binding":
    event["attributes"].append(ref.copy())
elif variant == "duplicate-event":
    wire["registry"]["events"].append(event.copy())
elif variant == "no-bindings":
    event["attributes"] = []
elif variant == "association":
    event["entity_associations"] = [{"type": "lab.host"}]
elif variant == "wrong-package":
    wire["schema_url"] = "https://example.test/event/2.0.0"
Path(dest).write_text(json.dumps(wire))
PY2
    if CUE="$cue_bin" cue-native/read-event-parent.sh "$tmp/read-$variant" lab.event >"$tmp/out" 2>"$tmp/error.log"; then
        echo "Reader accepted $variant package metadata" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
done
if CUE="$cue_bin" cue-native/read-event-parent.sh "$tmp/parent-pkg" lab.not_a_base >"$tmp/out" 2>"$tmp/error.log"; then
    echo 'Reader accepted missing event base' >&2
    exit 1
fi
test ! -s "$tmp/out"
# A concrete comparison must preserve pre-0.18 structural equality:
# optional presence and list order matter, map field order does not,
# and numerically equal integer and decimal examples are distinct.
cat >"$tmp/equality-controls.cue" <<'CUE'
package registry

_equalityCases: {
	omittedNote: {left: {}, right: {note: ""}, same: false}
	omittedExamples: {left: {}, right: {examples: []}, same: false}
	omittedAnnotations: {left: {}, right: {annotations: {}}, same: false}
	order: {left: {examples: [1, 2]}, right: {examples: [2, 1]}, same: false}
	numericKind: {left: {examples: [[1]]}, right: {examples: [[1.0]]}, same: false}
	floatScale: {left: {examples: [1.0]}, right: {examples: [1.00]}, same: true}
	exactInt: {left: {examples: 9007199254740993}, right: {examples: 9007199254740992}, same: false}
	annotationOrder: {
		left: annotations: {value: {unbounded_size: true}, code_generation: {exclude: false}}
		right: annotations: {code_generation: {exclude: false}, value: {unbounded_size: true}}
		same: true
	}
}
equalityChecks: {
	for label, item in _equalityCases {
		let left = (#EventParentMetadataComparable & {input: item.left}).value
		let right = (#EventParentMetadataComparable & {input: item.right}).value
		(label): item.same & (left == right)
	}
}
CUE
"$cue_bin" export cue-native/registry.cue "$tmp/equality-controls.cue" -e equalityChecks >/dev/null
printf '%s\n' 'Stock event parent upgrade: selected binding validated before unref; missing or excluded selected members refuse.'
