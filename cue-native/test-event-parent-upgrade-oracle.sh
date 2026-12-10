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
    examples: [old]
YAML
sed 's/Original/Selected/; s/\[old\]/[new]/' "$tmp/old/model.yaml" >"$tmp/new/model.yaml"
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
package_stock root removed
# Run the selection control separately. The failing cases below deliberately
# have no sibling that retains lab.code and could fail for an unrelated reason.
sed '/event_refinements:/a\  - id: lab.retain\n    ref: lab.event' "$tmp/root/model.yaml" >"$tmp/retain.yaml"
mv "$tmp/root/model.yaml" "$tmp/remove.yaml"
cp "$tmp/retain.yaml" "$tmp/root/model.yaml"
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
    return (row["key"], row["examples"], row["note"], ref["requirement_level"],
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
PY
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
done
printf '%s\n' 'Stock event parent upgrade: selected binding validated before unref; missing or excluded selected members refuse.'
