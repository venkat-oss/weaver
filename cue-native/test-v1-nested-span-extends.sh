#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/input"
printf '# Empty configuration.\n' >"$tmp/config.toml"
cat >"$tmp/input/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/nested/1.0.0
stability: stable
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://example.test/nested/1.0.0", stability: "stable"}
CUE
cat >"$tmp/input/root.yaml" <<'YAML'
groups:
  - id: registry.lab
    type: attribute_group
    brief: Test attributes.
    attributes:
      - id: lab.x
        type: string
        stability: stable
        brief: Definition.
        examples: ["control"]
  - id: span.lab.root
    type: span
    stability: stable
    span_kind: client
    brief: Root.
    note: Root note.
    name: Root name.
    attributes:
      - ref: lab.x
        sampling_relevant: true
        requirement_level: required
YAML
cat >"$tmp/input/child.yaml" <<'YAML'
groups:
  - id: span.lab.middle
    type: span
    stability: stable
    span_kind: client
    brief: Middle.
    note: Middle note.
    name: Middle name.
    extends: span.lab.root
    attributes:
      - ref: lab.x
        brief: Intermediate use-site brief.
        note: Intermediate use-site note.
  - id: span.lab.leaf
    type: span
    stability: stable
    span_kind: client
    brief: Leaf.
    extends: span.lab.middle
    attributes:
      - ref: lab.x
        sampling_relevant: false
  - id: span.lab.sibling
    type: span
    stability: stable
    span_kind: client
    brief: Sibling.
    extends: span.lab.root
    attributes:
      - ref: lab.x
        brief: Sibling-specific brief.
YAML
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    --diagnostic-format json -r "$tmp/input" --resolved-registry-uri resolved.yaml -o "$tmp/stock"
package_native() {
    output=$1
    shift
    CUE="$cue" timeout 30s cue-native/import-mixed.sh --with-sources "$@" >"$output.cue"
    if [ -n "${WEAVER_CLI:-}" ]; then
        "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
            --diagnostic-format json --cue-file "$output.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$output"
    else
        CUE="$cue" cue-native/package.sh "$output" "$output.cue" "$tmp/publication.cue"
    fi
}
package_native "$tmp/native" "$tmp/input/root.yaml" "$tmp/input/child.yaml"
package_native "$tmp/reversed" "$tmp/input/child.yaml" "$tmp/input/root.yaml"
for lane in stock native reversed; do
    for doc in resolved manifest; do
        "$cue" export "$tmp/$lane/$doc.yaml" >"$tmp/$lane-$doc.json"
    done
    "$stock" --quiet --config "$tmp/config.toml" registry stats --v2 --format json \
        -r "$tmp/$lane" >"$tmp/$lane-stats.json"
done
for lane in native reversed; do
    cmp "$tmp/stock-stats.json" "$tmp/$lane-stats.json"
    "$cue" export "$tmp/$lane.cue" -e mixedInputSources >"$tmp/$lane-sources.json"
done
for input in root child; do
    "$cue" export "$tmp/input/$input.yaml" >"$tmp/$input-source.json"
done
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / (name + ".json")).read_bytes())
for lane, sources in (("native", ["root", "child"]), ("reversed", ["child", "root"])):
    for doc in ("manifest", "resolved"):
        assert json.dumps(read(f"{lane}-{doc}"), sort_keys=True) == json.dumps(
            read(f"stock-{doc}"), sort_keys=True
        )
    assert read(f"{lane}-sources") == [
        {"path": str(root / f"input/{name}.yaml"), "definition": read(f"{name}-source")} for name in sources
    ]
wire = read("native-resolved")
root_span, = wire["registry"]["spans"]
assert root_span["type"] == "lab.root"
assert root_span["name"] == {"note": "Root name."}
assert root_span["note"] == "Root note."
refs = {span["id"]: span for span in wire["refinements"]["spans"]}
assert set(refs) == {"lab.root", "lab.middle", "lab.leaf", "lab.sibling"}
leaf = refs["lab.leaf"]
assert leaf["type"] == "lab.middle" and leaf["name"] == {} and "note" not in leaf
assert refs["lab.middle"]["type"] == "lab.root"
assert refs["lab.middle"]["note"] == "Middle note."
assert refs["lab.middle"]["name"] == {"note": "Middle name."}
bindings = {k: span["attributes"][0] for k, span in refs.items()}
catalog = wire["attribute_catalog"]
assert bindings["lab.leaf"]["sampling_relevant"] is False
assert bindings["lab.leaf"]["requirement_level"] == "required"
assert catalog[bindings["lab.leaf"]["base"]]["brief"] == "Intermediate use-site brief."
assert catalog[bindings["lab.leaf"]["base"]]["note"] == "Intermediate use-site note."
assert catalog[bindings["lab.sibling"]["base"]]["brief"] == "Sibling-specific brief."
assert catalog[bindings["lab.root"]["base"]]["brief"] == "Definition."
PY

refuse() {
    diagnostic=$1
    shift
    status=0
    CUE="$cue" timeout 30s cue-native/import-mixed.sh --with-sources "$@" >"$tmp/refused.cue" 2>"$tmp/refused.err" || status=$?
    test "$status" -eq 1
    test ! -s "$tmp/refused.cue"
    grep -F "$diagnostic" "$tmp/refused.err" >/dev/null || { cat "$tmp/refused.err" >&2; return 1; }
}
sha256sum "$tmp/native/"*.yaml >"$tmp/before.sha"
sed '/id: span.lab.root/a\    extends: span.lab.leaf' "$tmp/input/root.yaml" >"$tmp/cycle.yaml"
refuse 'nested or cyclic' "$tmp/cycle.yaml" "$tmp/input/child.yaml"
cp "$tmp/input/child.yaml" "$tmp/deep.yaml"
cat >>"$tmp/deep.yaml" <<'YAML'
  - id: span.lab.deep
    type: span
    stability: stable
    span_kind: client
    brief: Too deep.
    extends: span.lab.leaf
YAML
refuse 'beyond two edges' "$tmp/input/root.yaml" "$tmp/deep.yaml"
sed 's/extends: span.lab.middle/extends: lab.middle/' "$tmp/input/child.yaml" >"$tmp/alias.yaml"
refuse 'unresolved V1 private attribute helper lab.middle' "$tmp/input/root.yaml" "$tmp/alias.yaml"
sha256sum -c "$tmp/before.sha"

# The normalized V1 parent marker is not a native definition/2 field.
cat >"$tmp/v2.yaml" <<'YAML'
file_format: definition/2
span_refinements:
  - {id: child, ref: base, legacy_same_kind_parent: refinement}
YAML
if "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/v2.yaml" \
    -l source: -e registry >"$tmp/v2.json" 2>"$tmp/v2.err"; then
    echo 'V2 source admitted a V1 nested span marker' >&2
    exit 1
fi
test ! -s "$tmp/v2.json"
grep -F 'legacy_same_kind_parent: field not allowed' "$tmp/v2.err" >/dev/null
printf '%s\n' 'Two-edge local V1 span inheritance matches stock, preserving immediate parent and binding overlays.'
