#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
old=https://example.com/member/1.0.0
new=https://example.com/member/1.1.0
group=https://example.com/group/1.0.0
root=https://example.com/consumer/1.0.0
manifest() {
    mkdir "$tmp/$1"
    printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$2" >"$tmp/$1/manifest.yaml"
}
package_stock() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -r "$tmp/$1" -o "$tmp/$2"
}
manifest old "$old"
manifest new "$new"
manifest group "$group"
manifest root "$root"
cat >"$tmp/config.toml" <<TOML
[resolve.schema_url_overrides]
"$old" = "$tmp/old-pkg"
"$new" = "$tmp/new-pkg"
"$group" = "$tmp/group"
TOML
cat >"$tmp/old/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: string
    brief: Old brief.
    note: Old note.
    examples: [old]
    stability: stable
    annotations:
      lab: {region: old, owner: base, stale: true, order: [1]}
YAML
cat >"$tmp/new/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: string
    brief: New brief.
    note: New note.
    examples: [new]
    stability: stable
    annotations:
      lab: {region: new, owner: new-team, added: true, order: [2, 3]}
YAML
cat >>"$tmp/group/manifest.yaml" <<YAML
dependencies:
  - schema_url: $old
    registry_path: '$tmp/old-pkg'
YAML
cat >"$tmp/group/model.yaml" <<'YAML'
file_format: definition/2
attribute_groups:
  - id: lab.inherit
    visibility: public
    brief: Inherited metadata.
    stability: stable
    attributes:
      - ref: lab.code
        requirement_level: required
  - id: lab.override
    visibility: public
    brief: One metadata leaf overridden.
    stability: stable
    attributes:
      - ref: lab.code
        requirement_level: required
        note: Group note.
        annotations:
          lab: {owner: group}
YAML
cat >>"$tmp/root/manifest.yaml" <<YAML
dependencies:
  - schema_url: $group
    registry_path: '$tmp/group'
  - schema_url: $new
    registry_path: '$tmp/new-pkg'
YAML
cat >"$tmp/root/model.yaml" <<'YAML'
file_format: definition/2
metrics:
  - name: lab.inherit
    instrument: counter
    unit: "1"
    brief: Inherited.
    stability: stable
    requirement_level: recommended
    attributes:
      - ref_group: lab.inherit
  - name: lab.override
    instrument: counter
    unit: "1"
    brief: Overridden.
    stability: stable
    requirement_level: recommended
    attributes:
      - ref_group: lab.override
YAML
package_stock old old-pkg
package_stock new new-pkg
package_stock group group-pkg
package_stock root root-pkg
"$cue_bin" export "$tmp/root-pkg/resolved.yaml" >"$tmp/wire.json"
python3 - "$tmp/wire.json" "$group" "$new" <<'PY'
import json
import sys
from pathlib import Path

wire = json.loads(Path(sys.argv[1]).read_text())
group, new = sys.argv[2:]
assert set(wire["dependencies"]) == {group, new}
rows = {}
for metric in wire["registry"]["metrics"]:
    ref, = metric["attributes"]
    assert ref["requirement_level"] == "required"
    row = wire["attribute_catalog"][ref["base"]]
    assert wire["dependencies"][row["provenance"]["source"]] == new
    assert row["brief"] == "New brief."
    assert row["examples"] == ["new"]
    rows[metric["name"]] = row
assert set(rows) == {"lab.inherit", "lab.override"}
assert rows["lab.inherit"]["note"] == "New note."
assert rows["lab.inherit"]["annotations"] == {
    "lab": {"region": "new", "owner": "new-team", "added": True, "order": [2, 3]}
}
assert rows["lab.override"]["note"] == "Group note."
assert rows["lab.override"]["annotations"] == {
    "lab": {"region": "old", "owner": "group", "stale": True, "added": True, "order": [1]}
}
PY
# A newly bound slot requires a visible member from the selected version.
# An already bound local slot only inherits the group's requirement.
cp "$tmp/new/model.yaml" "$tmp/new-model"
for variant in missing excluded; do
    case $variant in
        missing) sed 's/lab.code/lab.other/' "$tmp/new-model" >"$tmp/new/model.yaml" ;;
        excluded)
            sed '/    annotations:/a\      dependency_resolution: {exclude: true}' "$tmp/new-model" >"$tmp/new/model.yaml" ;;
    esac
    package_stock new "$variant-pkg"
done
cp "$tmp/root/manifest.yaml" "$tmp/root-manifest"
cp "$tmp/config.toml" "$tmp/config"
for variant in missing excluded; do
    sed "s@/new-pkg@/$variant-pkg@g" "$tmp/root-manifest" >"$tmp/root/manifest.yaml"
    sed "s@/new-pkg@/$variant-pkg@g" "$tmp/config" >"$tmp/config.toml"
    if package_stock root "rejected-$variant" >"$tmp/error.log" 2>&1; then
        echo "Stock published with a $variant selected member" >&2
        exit 1
    fi
    grep -q 'found in upgraded dependency schema' "$tmp/error.log"
    test ! -e "$tmp/rejected-$variant/resolved.yaml"
done

sed 's@/new-pkg@/missing-pkg@g' "$tmp/root-manifest" >"$tmp/root/manifest.yaml"
sed 's@/new-pkg@/missing-pkg@g' "$tmp/config" >"$tmp/config.toml"
cat >"$tmp/root/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: int
    brief: Local attribute.
    stability: stable
    examples: [5]
metrics:
  - name: lab.parent
    instrument: counter
    unit: "1"
    brief: Parent.
    stability: stable
    requirement_level: recommended
    attributes:
      - ref: lab.code
        requirement_level: recommended
        note: Local note.
metric_refinements:
  - id: lab.refined
    ref: lab.parent
    attributes:
      - ref_group: lab.override
YAML
package_stock root inherited-pkg
"$cue_bin" export "$tmp/inherited-pkg/resolved.yaml" >"$tmp/inherited.json"
python3 - "$tmp/inherited.json" <<'PY2'
import json
import sys
from pathlib import Path

wire = json.loads(Path(sys.argv[1]).read_text())
refined, = [m for m in wire["refinements"]["metrics"] if m["id"] == "lab.refined"]
ref, = refined["attributes"]
assert ref["requirement_level"] == "required"
row = wire["attribute_catalog"][ref["base"]]
assert "provenance" not in row
assert "annotations" not in row
assert (row["key"], row["type"], row["note"], row["examples"]) == (
    "lab.code", "int", "Local note.", [5]
)
PY2

# A leaf group independently checks that arbitrary annotations are refused
# rather than silently stripped. The transitive fixture checks the wider
# unsupported package shape.
manifest leaf "$group"
cat >"$tmp/leaf/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.code
    type: string
    brief: Local attribute.
    stability: stable
    annotations:
      lab: {owner: leaf}
attribute_groups:
  - id: lab.leaf
    visibility: public
    brief: Local group.
    stability: stable
    attributes:
      - ref: lab.code
        requirement_level: required
YAML
package_stock leaf leaf-pkg
for input in group-pkg leaf-pkg; do
    case $input in
        group-pkg) id=lab.inherit ;;
        leaf-pkg) id=lab.leaf ;;
    esac
    if CUE="$cue_bin" cue-native/read-group-provider.sh "$tmp/$input" "$id" >"$tmp/refused.cue" 2>"$tmp/refused.log"; then
        echo "Reader unexpectedly admitted unsupported package $input" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
done
printf '%s\n' 'Stock group upgrade: selected owner, exact replacement, whole-map overlay; unsupported native readback fails closed.'
