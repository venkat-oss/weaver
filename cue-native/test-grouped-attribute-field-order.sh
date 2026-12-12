#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
model=cue-native/testdata/grouped-attribute-field-order/model.cue
export CUE_REGISTRY=none
for option in false true; do
    printf 'package registry\ngroupedAttributeOptions: ignore_code_generation_annotations: %s\n' "$option" >"$tmp/input.cue"
    "$cue" export cue-native/registry.cue cue-native/grouped-attributes.cue "$model" "$tmp/input.cue" \
        -e groupedAttributes >"$tmp/$option.json"
done
# Exact public CLI artifact bytes from the bridge on the pinned CUE 0.18 runtime.
(cd "$tmp" && sha256sum -c <<'SHA'
7e711cd841a9d540d0c9ba72c54090e65bce2257337bcb23362d895d6220435c  false.json
a2ef00a074836fbd0179cb82b6cc6a3cc3e2bd76d9c391b3565c6e2abfe6516d  true.json
SHA
)
python3 - "$tmp" <<'PY'
from decimal import Decimal
import json
from pathlib import Path
import sys

def unique(items):
    result = {}
    for key, value in items:
        assert key not in result, key
        result[key] = value
    return result

def parse(source):
    return json.loads(source, parse_float=Decimal,
                      object_pairs_hook=unique)

def same_typed_value(a, b):
    if type(a) is not type(b):
        return False
    if isinstance(a, dict):
        return a.keys() == b.keys() and all(same_typed_value(v, b[k]) for k, v in a.items())
    if isinstance(a, list):
        return len(a) == len(b) and all(same_typed_value(x, y) for x, y in zip(a, b))
    return a == b

candidate = parse('{"z":9007199254740993,"a":4.0}')
assert same_typed_value(candidate, parse('{"a":4.0,"z":9007199254740993}'))
assert not same_typed_value(candidate, parse('{"a":4.0,"z":9007199254740992}'))
assert not same_typed_value(candidate, parse('{"a":4,"z":9007199254740993}'))
base = Path(sys.argv[1])
actual = parse((base / "false.json").read_bytes())
include = parse((base / "true.json").read_bytes())
rows = {row["key"]: row for group in actual for row in group["attributes"]}
all_rows = {row["key"]: row for group in include for row in group["attributes"]}
assert "app.hidden" not in rows and all_rows.pop("app.hidden")["annotations"] == {
    "code_generation": {"exclude": True}}
assert same_typed_value(rows, all_rows)
assert rows["app.offset"]["examples"] == [9007199254740993]
assert type(rows["app.offset"]["examples"][0]) is int
assert rows["app.units"]["examples"] == [Decimal("4.0"), Decimal("5.125")]
assert all(type(value) is Decimal for value in rows["app.units"]["examples"])
assert rows["app.offset"]["note"] == "" and rows["other.plain"]["annotations"] == {}
assert "annotations" not in rows["app.offset"]
PY
printf 'package registry\ngroupedAttributeOptions: ignore_code_generation_annotations: "true"\n' >"$tmp/invalid.cue"
if "$cue" export cue-native/registry.cue cue-native/grouped-attributes.cue "$model" "$tmp/invalid.cue" \
        -e groupedAttributes >"$tmp/invalid.json" 2>"$tmp/invalid.stderr"; then
    echo 'Unexpected option coercion.' >&2
    exit 1
fi
test ! -s "$tmp/invalid.json"
grep -q ignore_code_generation_annotations "$tmp/invalid.stderr"
