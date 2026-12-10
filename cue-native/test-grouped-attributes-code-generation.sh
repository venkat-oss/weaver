#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue=${CUE:-cue}
native=${WEAVER_CLI:-$PWD/target/debug/weaver}
test "$("$stock" --version)" = "weaver 0.29.0"
tmp=$(mktemp -d /tmp/stock-codegen-visibility.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/owner" "$tmp/templates/visibility"
printf '# Isolated config.\n' >"$tmp/weaver.toml"
run() { "$stock" --config "$tmp/weaver.toml" --quiet registry "$@"; }
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
owner = "https://example.test/owner/1.0.0"
def write(path, obj): path.write_text(json.dumps(obj))
def manifest(name, version, dependencies=()):
    return dict(file_format="definition_manifest/2.0", schema_url=version, stability="stable", dependencies=list(dependencies))
write(p/"owner"/"manifest.yaml", manifest("owner", owner))
flags = {"code_only":{"code_generation":{"exclude":True}},
         "dep_only":{"dependency_resolution":{"exclude":True}},
         "explicit_false":{"code_generation":{"exclude":False},"dependency_resolution":{"exclude":False}},
         "both":{"code_generation":{"exclude":True},"dependency_resolution":{"exclude":True}},
         "absent":{}}
model = dict(file_format="definition/2", attributes=[
    dict(key="demo."+name, type="string", stability="stable", brief="Visibility fixture.",
         **({"annotations": value} if value else {})) for name,value in flags.items()])
write(p/"owner"/"model.yaml", model)
for name in flags:
    sub = p/name; sub.mkdir(exist_ok=True)
    write(sub/"manifest.yaml", manifest(name, f"https://example.test/{name}/1.0.0",
          [dict(schema_url=owner, registry_path=str(p/"owner-package"))]))
    write(sub/"model.yaml", dict(file_format="definition/2", metrics=[
        dict(name="consumer.requests", instrument="counter", unit="1", brief="Requests.",
             stability="stable", attributes=[{"ref":"demo."+name}])]))
target = p/"templates"/"visibility"
write(target/"weaver.yaml", {"templates":[
    {"template":name+".json","filter":expr,"application_mode":"single"}
    for name,expr in {
        "default":"semconv_grouped_attributes({\"v2\": true})",
        "ignore":"semconv_grouped_attributes({\"v2\": true, \"ignore_code_generation_annotations\": true})"
    }.items()
]})
for name in ("default","ignore"):
    (target/f"{name}.json").write_text("{{ ctx | tojson(indent=true) }}\n")
PY
run package --v2 --skip-policies -r "$tmp/owner" --resolved-registry-uri resolved.yaml -o "$tmp/owner-package"
"$cue" export "$tmp/owner-package/resolved.yaml" >"$tmp/resolved.json"
"$stock" --quiet registry generate --v2 --skip-policies -r "$tmp/owner" -t "$tmp/templates" visibility "$tmp/out"
for fixture in code_only explicit_false absent; do
    run package --v2 --skip-policies -r "$tmp/$fixture" --resolved-registry-uri resolved.yaml -o "$tmp/$fixture-package"
    "$cue" export "$tmp/$fixture-package/resolved.yaml" >"$tmp/$fixture.json"
done
for fixture in dep_only both; do
    status=0
    run package --v2 --skip-policies -r "$tmp/$fixture" --resolved-registry-uri resolved.yaml -o "$tmp/$fixture-package" \
        --diagnostic-format json --diagnostic-stdout >"$tmp/$fixture.diagnostic.json" || status=$?
    test "$status" = 1
    test ! -e "$tmp/$fixture-package"
done
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
p=Path(sys.argv[1]); load=lambda x:json.loads((p/x).read_text())
r=load("resolved.json")
owner_rows={r["attribute_catalog"][i]["key"]:r["attribute_catalog"][i].get("annotations",{}) for i in r["registry"]["attributes"]}
def candidates(x):
    if isinstance(x,dict):
        if x.get("key","").startswith("demo."): yield x["key"]
        for v in x.values(): yield from candidates(v)
    if isinstance(x,list):
        for v in x: yield from candidates(v)
cases = {
    "demo.code_only": {"code_generation": {"exclude": True}},
    "demo.dep_only": {"dependency_resolution": {"exclude": True}},
    "demo.explicit_false": {"code_generation": {"exclude": False}, "dependency_resolution": {"exclude": False}},
    "demo.both": {"code_generation": {"exclude": True}, "dependency_resolution": {"exclude": True}},
    "demo.absent": {},
}
assert owner_rows == cases
assert "annotations" not in next(row for row in r["attribute_catalog"] if row["key"] == "demo.absent")
assert sorted(candidates(load("out/default.json"))) == ["demo.absent", "demo.dep_only", "demo.explicit_false"]
assert sorted(candidates(load("out/ignore.json"))) == sorted(cases)
for n in ("code_only", "explicit_false", "absent"):
    x = load(n+".json")
    assert x["dependencies"] == ["https://example.test/owner/1.0.0"]
    assert len(x["attribute_catalog"]) == 1
    row = x["attribute_catalog"][0]
    assert row["key"] == "demo."+n and row["provenance"] == {"source": 0}
    assert row.get("annotations", {}) == cases[row["key"]]
    assert ("annotations" in row) == (n != "absent")
for n in ("dep_only", "both"):
    x = load(n+".diagnostic.json")
    assert len(x) == 1
    error = x[0]["error"]["Resolver"]["UnresolvedAttributeRef"]
    assert error["attribute_ref"] == "demo."+n and error["group_id"] == "metric.consumer.requests"
print("Pinned Forge V2: exclusion affects only its own consumer; package flags and provider identity preserved.")
PY

"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/owner/model.yaml" \
    -l source: -e registry >"$tmp/authoring.json"
"$cue" import -p registry -l registry: "$tmp/authoring.json" -o "$tmp/registry.cue"
printf 'package registry\ngroupedAttributeOptions: ignore_code_generation_annotations: true\n' >"$tmp/ignore.cue"
printf 'package registry\ngroupedAttributeOptions: ignore_code_generation_annotations: "true"\n' >"$tmp/invalid.cue"
project() {
    "$cue" export cue-native/registry.cue cue-native/grouped-attributes.cue "$tmp/registry.cue" "$@" -e groupedAttributes
}
project >"$tmp/cue-default.json"
project "$tmp/ignore.cue" >"$tmp/cue-ignore.json"

if [ "${WEAVER_GROUPED_ATTRIBUTES_PROJECTION_ONLY:-0}" != 1 ]; then
    run_native() {
        out=$1; shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
            --cue-file "$tmp/registry.cue" "$@" cue-grouped-attributes "$out"
    }
    run_native "$tmp/native-default"
    run_native "$tmp/native-ignore" --cue-file "$tmp/ignore.cue"
    cp "$tmp/native-default/grouped-attributes.json" "$tmp/before.json"
    if run_native "$tmp/native-default" --cue-file "$tmp/ignore.cue" >"$tmp/no-clobber.log" 2>&1; then
        echo "Unexpected overwrite" >&2; exit 1
    fi
    cmp "$tmp/before.json" "$tmp/native-default/grouped-attributes.json"
    if run_native "$tmp/invalid/artifact" --cue-file "$tmp/invalid.cue" >"$tmp/invalid.log" 2>&1; then
        echo "Unexpected non-boolean projection option" >&2; exit 1
    fi
    test ! -e "$tmp/invalid"
    grep -q ignore_code_generation_annotations "$tmp/invalid.log"
fi

python3 - "$tmp" <<'EOPY'
import json
import sys
from pathlib import Path
root = Path(sys.argv[1])
def read(name):
    return json.loads((root / name).read_text())
for mode in ("default", "ignore"):
    expected = read(f"out/{mode}.json")
    for group in expected:
        for attribute in group["attributes"]:
            # An imported canonical local definition does not claim a
            # stock-specific source-file provenance path.
            assert attribute.pop("provenance") == {"path": str(root / "owner/model.yaml")}
    assert read(f"cue-{mode}.json") == expected
    generated = f"native-{mode}/grouped-attributes.json"
    if (root / generated).is_file():
        assert read(generated) == expected
print("CUE grouped generation matches stock filtering with both options and keeps package visibility separate.")
EOPY
