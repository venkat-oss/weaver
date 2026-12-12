#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
root=$PWD
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
test "$("$stock" --version)" = "weaver 0.29.0"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
url() { printf 'https://attribute.example/%s/1.0.0' "$1"; }
printf '[resolve.schema_url_overrides]\n' >"$tmp/config.toml"
init() {
    name=$1; shift
    mkdir "$tmp/$name"
    printf '"%s" = "%s"\n' "$(url "$name")" "$tmp/$name-pkg" >>"$tmp/config.toml"
    {
        printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$(url "$name")"
        if [ "$#" -gt 0 ]; then
            printf 'dependencies:\n'
            for dep; do printf '  - schema_url: %s\n    registry_path: "%s"\n' "$(url "$dep")" "$tmp/$dep-pkg"; done
        fi
    } >"$tmp/$name/manifest.yaml"
}
stock_package() {
    "$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --resolved-registry-uri resolved.yaml -r "$tmp/$1" -o "$tmp/$1-pkg" >"$tmp/$1.log" 2>&1
}
init leaf
cat >"$tmp/leaf/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: lab.shared
    type: int
    brief: Shared leaf definition.
    examples: [9007199254740993]
    stability: stable
YAML
stock_package leaf || { cat "$tmp/leaf.log" >&2; exit 1; }
for branch in left right; do
    init "$branch" leaf
    cat >"$tmp/$branch/model.yaml" <<YAML
file_format: definition/2
attributes:
  - key: lab.$branch
    type: string
    brief: Local $branch attribute.
    stability: stable
metrics:
  - name: lab.$branch.calls
    brief: Branch calls.
    stability: stable
    instrument: counter
    unit: '1'
    attributes:
      - ref: lab.shared
YAML
    stock_package "$branch" || { cat "$tmp/$branch.log" >&2; exit 1; }
    "$root/cue-native/read-attribute-branch.sh" "$tmp/$branch-pkg" "$tmp/leaf-pkg" \
        "lab.$branch" >"$tmp/$branch.cue"
done
init root left right
cat >"$tmp/root/model.yaml" <<'YAML'
file_format: definition/2
metrics:
  - name: lab.calls
    brief: Calls.
    stability: stable
    requirement_level: recommended
    instrument: counter
    unit: '1'
    attributes:
      - ref: lab.left
        requirement_level: recommended
      - ref: lab.right
        requirement_level: opt_in
YAML
stock_package root || { cat "$tmp/root.log" >&2; exit 1; }
init stock-hidden left right
sed 's/lab.right/lab.shared/' "$tmp/root/model.yaml" >"$tmp/stock-hidden/model.yaml"
if stock_package stock-hidden; then echo 'stock improperly exported a branch use-site row' >&2; exit 1; fi
grep 'Attribute reference: lab.shared' "$tmp/stock-hidden.log" >/dev/null
test ! -e "$tmp/stock-hidden-pkg"

if [ "${1:-}" = --direct-leaf ]; then
    . "$root/cue-native/testdata/direct-attribute-leaf/assert.sh"
    exit 0
fi

cat >"$tmp/pins.cue" <<CUE
package registry
registry: {
    attribute_dependencies: ["$(url left)", "$(url right)"]
    attribute_shared_leaf: "$(url leaf)"
}
publication: {schema_url: "$(url root)", stability: "stable"}
CUE
"$cue" export "$root/cue-native/registry.cue" "$root/cue-native/import-v2.cue" \
    "$tmp/pins.cue" "$tmp/left.cue" "$tmp/right.cue" "$tmp/root/model.yaml" \
    -l source: -e registry >"$tmp/authored.json"
"$cue" import -p registry -l registry: "$tmp/authored.json" -o "$tmp/authored.cue"
render() {
    "$cue" export "$root/cue-native/registry.cue" "$root/cue-native/materialized.cue" \
        "$root/cue-native/package.cue" "$tmp/authored.cue" "$tmp/pins.cue" "$@" -e publicationWire
}
render "$tmp/right.cue" "$tmp/left.cue" >"$tmp/direct.json"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
data = json.loads((tmp / "direct.json").read_text())
dest = tmp / "direct"
dest.mkdir()
for key in ("manifest", "resolved"):
    (dest / f"{key}.yaml").write_text(data[key])
PY
"$cue" export "$root/cue-native/registry.cue" "$tmp/authored.cue" "$tmp/pins.cue" \
    "$tmp/left.cue" "$tmp/right.cue" -e resolvedRegistry >"$tmp/canonical.json"
compare() {
    for file in manifest resolved; do
        "$cue" export "$tmp/$1/$file.yaml" >"$tmp/$1-$file.json"
    done
    python3 - "$tmp" "$1" <<'PY'
import json
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
read = lambda name: json.loads((tmp / f"{name}.json").read_text())
for part in ("manifest", "resolved"):
    assert read(f"root-pkg-{part}") == read(f"{sys.argv[2]}-{part}"), part
url = lambda name: f"https://attribute.example/{name}/1.0.0"
wire = read(f"{sys.argv[2]}-resolved")
assert wire["dependencies"] == [url("leaf"), url("left"), url("right")]
assert [(x["key"], wire["dependencies"][x["provenance"]["source"]])
        for x in wire["attribute_catalog"]] == [("lab.left", url("left")), ("lab.right", url("right"))]
assert read("canonical")["dependencies"] == {
    "direct": [url("left"), url("right")],
    "closure": [url("leaf"), url("left"), url("right")],
    "observed": {url("root"): [url("left"), url("right")], url("left"): [url("leaf")],
                 url("right"): [url("leaf")], url("leaf"): []},
}
assert set(read("canonical")["attributes"]["visible"]) == {"lab.left", "lab.right"}
PY
}
for file in manifest resolved; do "$cue" export "$tmp/root-pkg/$file.yaml" >"$tmp/root-pkg-$file.json"; done
compare direct

reader_refuses() {
    if "$root/cue-native/read-attribute-branch.sh" "$1" "$tmp/leaf-pkg" "$2" \
        >"$tmp/refused.cue" 2>"$tmp/refused.log"; then
        echo "accepted invalid artifact $1 / $2" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
}
reader_refuses "$tmp/left-pkg" lab.shared
# Observe actual stock-built use-site bytes; preserve JSON types and
# independently vary numeric kind, optional presence, or dictionary order.
typed_variant() {
    "$cue" export "$tmp/left-pkg/resolved.yaml" | python3 -c '
import json, sys
wire = json.load(sys.stdin)
mode = sys.argv[1]
def reverse(value):
    if isinstance(value, dict):
        return {k: reverse(v) for k, v in reversed(list(value.items()))}
    if isinstance(value, list):
        return [reverse(v) for v in value]
    return value
if mode == "reorder":
    print(json.dumps(reverse(wire)))
else:
    row, = [r for r in wire["attribute_catalog"] if r["key"] == "lab.shared"]
    assert row["provenance"] == {"source": 0}
    if mode == "presence":
        assert "note" not in row
        row["note"] = ""
    frozen = json.dumps(wire)
    if mode in ("numeric-kind", "numeric-exponent"):
        assert row["examples"] == [9007199254740993] and frozen.count("9007199254740993") == 1
        suffix = "e0" if mode == "numeric-exponent" else ".0"
        frozen = frozen.replace("9007199254740993", "9007199254740993"+suffix)
    print(frozen)
' "$1"
}
mkdir "$tmp/tampered"
for variant in payload numeric-kind numeric-exponent presence owner edge missing; do
    cp "$tmp/left-pkg/manifest.yaml" "$tmp/tampered/manifest.yaml"
    cp "$tmp/left-pkg/resolved.yaml" "$tmp/tampered/resolved.yaml"
    case "$variant" in
        payload) sed 's/9007199254740993/9007199254740992/' "$tmp/left-pkg/resolved.yaml" >"$tmp/tampered/resolved.yaml" ;;
        numeric-kind|numeric-exponent|presence)
            typed_variant "$variant" >"$tmp/tampered/resolved.yaml"
            "$cue" export "$tmp/tampered/resolved.yaml" >/dev/null
            ;;
        owner) sed 's/source: 0/source: 1/' "$tmp/left-pkg/resolved.yaml" >"$tmp/tampered/resolved.yaml" ;;
        edge) sed 's@/leaf/1.0.0@/leaf/2.0.0@' "$tmp/left-pkg/manifest.yaml" >"$tmp/tampered/manifest.yaml" ;;
        missing) rm "$tmp/tampered/manifest.yaml" ;;
    esac
    reader_refuses "$tmp/tampered" lab.left
done

# Artifact dictionary reorder is still the same verified input.
cp "$tmp/left-pkg/manifest.yaml" "$tmp/tampered/manifest.yaml"
typed_variant reorder >"$tmp/tampered/resolved.yaml"
"$root/cue-native/read-attribute-branch.sh" "$tmp/tampered" "$tmp/leaf-pkg" lab.left >"$tmp/reordered.cue"
for name in left reordered; do
    "$cue" export "$tmp/$name.cue" -e dependencyInputs >"$tmp/$name.json"
done
python3 -c 'import json, sys; assert json.load(open(sys.argv[1])) == json.load(open(sys.argv[2]))' \
    "$tmp/left.json" "$tmp/reordered.json"

# Float kind is distinct from int, but decimal scale alone is not identity.
mkdir "$tmp/float-branch" "$tmp/float-leaf"
cp "$tmp/left-pkg/manifest.yaml" "$tmp/float-branch/manifest.yaml"
cp "$tmp/leaf-pkg/manifest.yaml" "$tmp/float-leaf/manifest.yaml"
sed -e 's/type: int/type: double/' -e 's/9007199254740993/9007199254740993.0/' \
    "$tmp/left-pkg/resolved.yaml" >"$tmp/float-branch/resolved.yaml"
sed -e 's/type: int/type: double/' -e 's/9007199254740993/9007199254740993.00/' \
    "$tmp/leaf-pkg/resolved.yaml" >"$tmp/float-leaf/resolved.yaml"
"$root/cue-native/read-attribute-branch.sh" "$tmp/float-branch" "$tmp/float-leaf" lab.left >"$tmp/scale.cue"
"$cue" export "$tmp/scale.cue" -e dependencyInputs | python3 -c '
from decimal import Decimal
import json, sys
data = json.load(sys.stdin, parse_float=Decimal)
provider, = data["attributeProviders"].values()
value, = provider["observed_leaf_attributes"]["lab.shared"]["examples"]
assert type(value) is Decimal and value == Decimal("9007199254740993.0")
'

sed 's@/leaf/1.0.0@/leaf/2.0.0@' "$tmp/right.cue" >"$tmp/rival.cue"
# Keep the original right binding so the owner collision cannot merely pass as
# an unknown attribute reference. The duplicate definition bytes are identical.
cat >"$tmp/duplicate.cue" <<CUE
package registry
dependencyInputs: attributeProviders: "$(url right)": attributes: "lab.left": {
    type: "string", stability: "stable", brief: "Local left attribute."
}
CUE
cat >"$tmp/hidden.cue" <<'CUE'
package registry
registry: metrics: "lab.calls": attributes: "lab.shared": requirement_level: "required"
CUE
native_package() {
    destination=$1; shift
    "$native" --quiet registry package --v2 --skip-policies --diagnostic-format json \
        --cue-file "$tmp/authored.cue" --cue-file "$tmp/pins.cue" \
        --resolved-registry-uri resolved.yaml -o "$destination" "$@"
}
if [ "${WEAVER_ATTRIBUTE_BRANCH_CUE_ONLY:-0}" != 1 ]; then
    native_package "$tmp/native" --cue-file "$tmp/right.cue" --cue-file "$tmp/left.cue"
    compare native
    cp -r "$tmp/native" "$tmp/sentinel"
fi
for variant in missing rival duplicate hidden; do
    case "$variant" in
        missing) set -- ;;
        rival) set -- "$tmp/rival.cue" ;;
        duplicate|hidden) set -- "$tmp/right.cue" "$tmp/$variant.cue" ;;
    esac
    if "$cue" vet -c "$root/cue-native/registry.cue" "$tmp/authored.cue" "$tmp/pins.cue" \
        "$tmp/left.cue" "$@" >"$tmp/cue-$variant.log" 2>&1; then
        echo "CUE accepted invalid $variant publication" >&2
        exit 1
    fi
    if [ "${WEAVER_ATTRIBUTE_BRANCH_CUE_ONLY:-0}" != 1 ]; then
        for destination in "$tmp/absent" "$tmp/native"; do
            (
                case "$#" in
                    0) set -- ;;
                    1) set -- --cue-file "$1" ;;
                    2) set -- --cue-file "$1" --cue-file "$2" ;;
                esac
                if native_package "$destination" --cue-file "$tmp/left.cue" "$@" >"$tmp/error.log" 2>&1; then
                    echo "native accepted invalid $variant publication" >&2
                    exit 1
                fi
                test ! -e "$tmp/absent"
                diff -r "$tmp/sentinel" "$tmp/native"
            )
        done
    fi
done
printf '%s\n' 'Shared attribute leaf: exact stock decoded package, direct/closure distinction, and no promotion of a private use-site row.'
