# SPDX-License-Identifier: Apache-2.0
# Sourced by the common stock leaf/branches fixture.
"$root/cue-native/read-provider.sh" --multi "$tmp/leaf-pkg" lab.shared >"$tmp/leaf.cue"
"$cue" export "$tmp/leaf-pkg/resolved.yaml" >"$tmp/leaf-wire.json"
python3 - "$tmp/leaf-wire.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
assert [doc["attribute_catalog"][i]["key"] for i in doc["registry"]["attributes"]] == ["lab.shared"]
PY

check_direct_leaf() {
    name=$1; shift
    init "$name" "$@"
    sed 's/lab.right/lab.shared/' "$tmp/root/model.yaml" >"$tmp/$name/model.yaml"
    stock_package "$name" || { cat "$tmp/$name.log" >&2; exit 1; }

    {
        printf 'package registry\nregistry: {attribute_dependencies: ['
        for dep; do printf '"%s", ' "$(url "$dep")"; done
        printf '], attribute_shared_leaf: "%s"}\n' "$(url leaf)"
        printf 'publication: {schema_url: "%s", stability: "stable"}\n' "$(url "$name")"
    } >"$tmp/pins.cue"

    "$cue" export "$root/cue-native/registry.cue" "$root/cue-native/import-v2.cue" \
        "$tmp/pins.cue" "$tmp/left.cue" "$tmp/right.cue" "$tmp/leaf.cue" "$tmp/$name/model.yaml" \
        -l source: -e registry >"$tmp/authored.json"
    rm -f "$tmp/authored.cue"
    "$cue" import -p registry -l registry: "$tmp/authored.json" -o "$tmp/authored.cue"
    "$cue" vet -c "$root/cue-native/registry.cue" "$tmp/authored.cue" "$tmp/pins.cue" \
        "$tmp/right.cue" "$tmp/left.cue" "$tmp/leaf.cue"
    "$cue" export "$root/cue-native/registry.cue" "$root/cue-native/materialized.cue" \
        "$root/cue-native/package.cue" "$tmp/authored.cue" "$tmp/pins.cue" \
        "$tmp/right.cue" "$tmp/left.cue" "$tmp/leaf.cue" -e publicationWire >"$tmp/direct.json"
    "$cue" export "$root/cue-native/registry.cue" "$tmp/authored.cue" "$tmp/pins.cue" \
        "$tmp/right.cue" "$tmp/left.cue" "$tmp/leaf.cue" -e resolvedRegistry >"$tmp/canonical.json"
    mkdir -p "$tmp/direct"
    python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
tmp = Path(sys.argv[1])
for name, body in json.loads((tmp / "direct.json").read_text()).items():
    (tmp / "direct" / f"{name}.yaml").write_text(body)
PY
    for package in "$name-pkg" direct; do
        for part in manifest resolved; do
            "$cue" export "$tmp/$package/$part.yaml" >"$tmp/$package-$part.json"
        done
    done
    python3 - "$tmp" "$name" "$@" <<'PY'
import json, sys
from pathlib import Path
tmp = Path(sys.argv[1])
def read(name):
    return json.loads((tmp / f"{name}.json").read_text())
def url(name):
    return f"https://attribute.example/{name}/1.0.0"
name = sys.argv[2]
for part in ("manifest", "resolved"):
    assert read(f"direct-{part}") == read(f"{name}-pkg-{part}"), part
canonical = read("canonical")
direct = [url(x) for x in sys.argv[3:]]
closure = [url(x) for x in ("leaf", "left", "right")]
assert [row["schema_url"] for row in read("direct-manifest")["dependencies"]] == direct
assert canonical["dependencies"] == {"direct": direct, "closure": closure,
    "observed": {url(name): direct, url("leaf"): [], url("left"): [url("leaf")],
                 url("right"): [url("leaf")]}}
wire = read("direct-resolved")
assert wire["dependencies"] == closure
assert wire["registry"]["attributes"] == []
assert [(r["key"], closure[r["provenance"]["source"]]) for r in wire["attribute_catalog"]] == [
    ("lab.left", url("left")), ("lab.shared", url("leaf"))]
assert wire["attribute_catalog"][1]["examples"] == [9007199254740993]
assert canonical["attributes"]["visible"]["lab.shared"]["provenance"] == {"source": url("leaf")}
PY

    if [ "${WEAVER_ATTRIBUTE_BRANCH_CUE_ONLY:-0}" != 1 ]; then
        native_package "$tmp/$name-native" --cue-file "$tmp/leaf.cue"
        for part in manifest resolved; do
            "$cue" export "$tmp/$name-native/$part.yaml" >"$tmp/native-$part.json"
            diff -u "$tmp/direct-$part.json" "$tmp/native-$part.json"
        done
    fi
}
native_package() {
    destination=$1; shift
    "$native" --quiet registry package --v2 --skip-policies --diagnostic-format json \
        --cue-file "$tmp/authored.cue" --cue-file "$tmp/pins.cue" --cue-file "$tmp/left.cue" \
        --cue-file "${right:-$tmp/right.cue}" --resolved-registry-uri resolved.yaml -o "$destination" "$@"
}

check_direct_leaf leaf-last left right leaf
check_direct_leaf leaf-middle right leaf left

# A separately readable artifact with the same URL but a different payload is
# not interchangeable with the two branch observations.
cp -r "$tmp/leaf-pkg" "$tmp/rival-leaf"
sed -i 's/9007199254740993/9007199254740992/' "$tmp/rival-leaf/resolved.yaml"
"$root/cue-native/read-provider.sh" --multi "$tmp/rival-leaf" lab.shared >"$tmp/rival.cue"

# A definition marked as imported rather than owned cannot supply the pin.
sed -i '/brief: Shared leaf definition/a\  provenance: {source: 0}' "$tmp/rival-leaf/resolved.yaml"
if "$root/cue-native/read-provider.sh" --multi "$tmp/rival-leaf" lab.shared >"$tmp/refused.cue" 2>"$tmp/refused.log"; then
    echo 'reader accepted provenance on an allegedly local leaf' >&2
    exit 1
fi
test ! -s "$tmp/refused.cue"

cat >"$tmp/unwitnessed.cue" <<CUE
package registry
dependencyInputs: attributeProviders: "$(url right)": {
    schema_url: "$(url right)"
    leaf_schema_url: "$(url leaf)"
    attributes: "lab.right": {type: "string", brief: "Local right attribute.", stability: "stable"}
}
CUE
for variant in missing rival unwitnessed; do
    right="$tmp/right.cue"
    case "$variant" in
        missing) set -- ;;
        rival) set -- "$tmp/rival.cue" ;;
        unwitnessed) right="$tmp/unwitnessed.cue"; set -- "$tmp/leaf.cue" ;;
    esac
    if "$cue" vet -c "$root/cue-native/registry.cue" "$tmp/authored.cue" "$tmp/pins.cue" \
        "$tmp/left.cue" "$right" "$@" >"$tmp/cue-$variant.log" 2>&1; then
        echo "CUE accepted $variant direct leaf" >&2
        exit 1
    fi
    if [ "${WEAVER_ATTRIBUTE_BRANCH_CUE_ONLY:-0}" != 1 ]; then
        cp -r "$tmp/leaf-middle-native" "$tmp/sentinel-$variant"
        if [ "$#" -eq 1 ]; then set -- --cue-file "$1"; fi
        for output in "$tmp/absent" "$tmp/leaf-middle-native"; do
            if native_package "$output" "$@" >"$tmp/native-$variant.log" 2>&1; then
                echo "native accepted $variant direct leaf" >&2; exit 1
            fi
            test ! -e "$tmp/absent"
            diff -r "$tmp/sentinel-$variant" "$tmp/leaf-middle-native"
        done
    fi
done
printf '%s\n' 'Explicit leaf pin: stock decoded equality with two direct orders; actual leaf ownership, exact payload and no accidental promotion.'
