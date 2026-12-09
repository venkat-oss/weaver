#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src"
model=cue-native/testdata/metric-refinement-chains/model.yaml
cp "$model" "$tmp/src/model.yaml"
url=https://example.com/chains/1.0.0
printf 'file_format: definition_manifest/2.0\nschema_url: %s\nstability: stable\n' "$url" >"$tmp/src/manifest.yaml"
stock_package() {
    "$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml -r "$tmp/src" -o "$tmp/$1"
}
import_model() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/src/model.yaml" -l source: -e registry >"$tmp/model.json"
    "$cue_bin" import -f -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
    printf '\npublication: {schema_url: "%s", stability: "stable"}\n' "$url" >>"$tmp/model.cue"
}
native_package() {
    "$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml --cue-file "$tmp/model.cue" -o "$tmp/$1"
}
stock_package stock
import_model
native_package native
"$native" --quiet registry check --v2 --skip-policies --cue-file "$tmp/model.cue"
"$cue_bin" import -f -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" import -f -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/expected.cue" "$tmp/actual.cue" -e parity >/dev/null
"$cue_bin" export "$tmp/native/resolved.yaml" >"$tmp/wire.json"
"$cue_bin" export cue-native/registry.cue "$tmp/model.cue" -e resolvedRegistry >"$tmp/semantic.json"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
wire = json.loads((root / "wire.json").read_text())
model = json.loads((root / "semantic.json").read_text())
catalog = wire["attribute_catalog"]
base, = wire["registry"]["metrics"]
assert [m["id"] for m in wire["refinements"]["metrics"]] == ["lab.a", "lab.request", "lab.z"]
refs = {m["id"]: m for m in wire["refinements"]["metrics"]}
def attrs(metric):
    return {
        catalog[ref["base"]]["key"]: (ref["requirement_level"], catalog[ref["base"]].get("note"))
        for ref in metric["attributes"]
    }
assert attrs(base) == {"lab.latency": ("opt_in", None), "lab.route": ("opt_in", "Root route note.")}
assert attrs(refs["lab.a"]) == attrs(refs["lab.z"]) == {
    "lab.route": ("required", "Middle route note.")
}
assert refs["lab.a"]["brief"] == "Chained."
assert all(row["name"] == "lab.request" and row["requirement_level"] == "opt_in" for row in refs.values())
entries = model["refinements"]["metrics"]
assert entries["lab.a"]["parent"] == "lab.z"
assert entries["lab.a"]["declaration"]["ref"] == "metric.lab.z"
assert entries["lab.z"]["parent"] == "lab.request"
PY

for variant in required absent cycle depth; do
    case $variant in
        required) sed '/    brief: Chained./a\    attributes: [{unref: lab.route}]' "$model" >"$tmp/src/model.yaml"
            stock_pattern='required by'; native_pattern='required by the parent'; key=lab.route ;;
        absent) sed '/    brief: Chained./a\    attributes: [{unref: lab.latency}]' "$model" >"$tmp/src/model.yaml"
            stock_pattern='not inherited from'; native_pattern='is not inherited'; key=lab.latency ;;
        cycle) sed 's/    ref: lab.request$/    ref: lab.a/' "$model" >"$tmp/src/model.yaml"
            stock_pattern='which is not resolved'; native_pattern='has a cycle or exceeds two refinement levels'; key=lab.z ;;
        depth) cp "$model" "$tmp/src/model.yaml"
            printf '  - id: lab.deep\n    ref: lab.a\n' >>"$tmp/src/model.yaml"
            native_pattern='has a cycle or exceeds two refinement levels'; key=lab.deep ;;
    esac
    if [ "$variant" = depth ]; then
        stock_package "stock-$variant"
    else
        if stock_package "stock-$variant" >"$tmp/stock-error" 2>&1; then
            echo "Stock unexpectedly accepted $variant" >&2
            exit 1
        fi
        grep -Fq "$stock_pattern" "$tmp/stock-error"
        grep -Fq "$key" "$tmp/stock-error"
        test ! -e "$tmp/stock-$variant/resolved.yaml"
    fi
    import_model
    if native_package "native-$variant" >"$tmp/native-error" 2>&1; then
        echo "Native unexpectedly accepted $variant" >&2
        exit 1
    fi
    if "$cue_bin" vet -c cue-native/registry.cue "$tmp/model.cue" >"$tmp/raw-error" 2>&1; then
        exit 1
    fi
    grep -Fq "$native_pattern" "$tmp/raw-error"
    grep -Fq "$key" "$tmp/raw-error"
    test ! -e "$tmp/native-$variant/resolved.yaml"
done
printf '%s\n' 'Metric refinement chains: exact stock package parity, immediate effective parents, and fail-closed cycles or excess depth.'
