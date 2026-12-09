#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=$PWD/cue-native/testdata/arrays
model=cue-native/registry.cue
importer=cue-native/import-v2.cue
pub=cue-native/testdata/package/publication.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/source"
cp "$fixture/model.yaml" "$tmp/source/"
cat >"$tmp/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML

"$cue_bin" vet -c "$model" "$importer" "$fixture/model.yaml" -l source:
"$cue_bin" export "$model" "$importer" "$fixture/model.yaml" -l source: -e resolvedRegistry >"$tmp/initial.json"
"$cue_bin" export "$model" "$importer" "$fixture/model.yaml" -l source: -e registry >"$tmp/source.json"
"$cue_bin" import -p registry -l registry: "$tmp/source.json" -o "$tmp/from-export.cue"
"$cue_bin" export "$model" "$tmp/from-export.cue" -e resolvedRegistry >"$tmp/roundtrip.json"
cmp "$tmp/initial.json" "$tmp/roundtrip.json"

"$stock" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    -r "$tmp/source" -o "$tmp/stock"
"$native" --quiet registry package --v2 --skip-policies --resolved-registry-uri resolved.yaml \
    --cue-file "$tmp/from-export.cue" --cue-file "$pub" -o "$tmp/native"
"$cue_bin" import -p registry -l actual: "$tmp/native/resolved.yaml" -o "$tmp/actual.cue"
"$cue_bin" import -p registry -l expected: "$tmp/stock/resolved.yaml" -o "$tmp/expected.cue"
"$cue_bin" export cue-native/testdata/scalars/package-oracle.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null

# A provider import must recover the canonical row, not its use-site override.
cue-native/read-provider.sh "$tmp/native" app.ints >"$tmp/provider.cue"
"$cue_bin" export "$tmp/provider.cue" -e 'dependencyInputs.attributeProvider' >"$tmp/provider.json"
python3 - "$tmp/initial.json" "$tmp/provider.json" <<'PY'
import json
import sys
from pathlib import Path

model, provider = [json.loads(Path(path).read_text()) for path in sys.argv[1:]]
canonical = model["attributes"]["local"]
assert provider["schema_url"] == "https://test.example/schemas/1.0.0"
assert provider["attributes"]["app.ints"] == canonical["app.ints"]
assert canonical["app.ints"]["examples"] == [[-(2**63), 2**63 - 1], [1, 1]]
uses = model["metrics"]["app.samples"]["attributes"]
assert uses["app.ints"]["examples"] == [4, 4, 2]
assert uses["app.bools"]["examples"] == [[False, True], [True]]
assert uses["app.strings"]["examples"] == [["", "two"], ["one"]]
assert uses["app.doubles"]["examples"] == [0.5, -0.125]
PY

for invalid in scalar-for-array mixed-depth wrong-element override-type int-overflow bool-as-int; do
    case $invalid in
        scalar-for-array) sed 's/examples: \["one", "two"\]/examples: "one"/' "$fixture/model.yaml" ;;
        mixed-depth) sed 's/examples: \[4, 4, 2\]/examples: [4, [4, 2]]/' "$fixture/model.yaml" ;;
        wrong-element) sed 's/\[true, false\]/[true, "false"]/' "$fixture/model.yaml" ;;
        override-type) sed 's/\[0.5, -0.125\]/[0.5, "bad"]/' "$fixture/model.yaml" ;;
        int-overflow) sed 's/9223372036854775807/9223372036854775808/' "$fixture/model.yaml" ;;
        bool-as-int) sed 's/\[4, 4, 2\]/[4, true, 2]/' "$fixture/model.yaml" ;;
    esac >"$tmp/invalid.yaml"
    if cue-native/import-v2.sh "$tmp/invalid.yaml" >"$tmp/out" 2>"$tmp/error"; then
        echo "Invalid array example accepted: $invalid" >&2
        exit 1
    fi
    grep -F examples "$tmp/error" >/dev/null
    test ! -s "$tmp/out"
done
printf '%s\n' 'CUE array attributes: four typed element kinds, source round trip, provider readback, and stock publication parity.'
