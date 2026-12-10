#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=$PWD/cue-native/testdata/diff
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R "$fixture/base" "$fixture/head" "$tmp/"

import_side() {
    side=$1
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" \
        -l source: -e registry >"$tmp/$side.json"
    "$cue_bin" import -f -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
    sed -n 's/^schema_url: \(.*\)$/publication: schema_url: "\1"/p' "$tmp/$side/manifest.yaml" >>"$tmp/$side.cue"
}
stock_diff() {
    "$stock" --quiet registry diff --v2 -r "$tmp/head" --baseline-registry "$tmp/base" "$@"
}
native_diff() {
    "$native" --quiet registry diff --v2 --cue-file "$tmp/head.cue" --cue-baseline-file "$tmp/base.cue" "$@"
}
compare_stdout() {
    for format in ansi ansi-stats; do
        stock_diff --format "$format" >"$tmp/stock.log"
        native_diff --format "$format" >"$tmp/native.log"
        cmp "$tmp/stock.log" "$tmp/native.log"
    done
}

import_side base
import_side head
compare_stdout
stock_diff >"$tmp/stock.log"
native_diff >"$tmp/native.log"
cmp "$tmp/stock.log" "$tmp/native.log"
for format in ansi ansi-stats; do
    stock_diff --format "$format" -o "$tmp/stock-$format" >"$tmp/stock.log"
    native_diff --format "$format" -o "$tmp/native-$format" >"$tmp/native.log"
    test ! -s "$tmp/stock.log"
    test ! -s "$tmp/native.log"
    cmp "$tmp/stock-$format/diff.txt" "$tmp/native-$format/diff.txt"
    if native_diff --format "$format" -o "$tmp/native-$format" >"$tmp/rejected.log" 2>&1; then
        echo 'Existing ANSI diff report overwritten' >&2
        exit 1
    fi
    cmp "$tmp/stock-$format/diff.txt" "$tmp/native-$format/diff.txt"
done
if native_diff --format ansi --templates "$tmp/custom" -o "$tmp/unsupported-template" >"$tmp/rejected.log" 2>&1; then
    echo 'Native ANSI diff unexpectedly accepted custom templates' >&2
    exit 1
fi
test ! -e "$tmp/unsupported-template"
if native_diff --format unknown-oracle-format -o "$tmp/unsupported-format" >"$tmp/rejected.log" 2>&1; then
    echo 'Native ANSI diff unexpectedly accepted an unknown format' >&2
    exit 1
fi
test ! -e "$tmp/unsupported-format"

for deprecation in obsoleted uncategorized; do
    sed -e "s/reason: renamed/reason: $deprecation/" -e 's/renamed_to: demo.new/note: Replacement note./' \
        "$fixture/head/model.yaml" >"$tmp/head/model.yaml"
    import_side head
    compare_stdout
done

# A group-only change is preserved in JSON but omitted in both terminal views.
cp "$fixture/base/model.yaml" "$tmp/head/model.yaml"
cat >>"$tmp/head/model.yaml" <<'YAML'
attribute_groups:
  - id: lab.added
    visibility: public
    brief: Added group.
    stability: stable
    attributes:
      - ref: demo.id
YAML
import_side head
compare_stdout
native_diff --format json >"$tmp/group.json"
python3 - "$tmp/group.json" <<'PYTHON'
import json
import sys

with open(sys.argv[1]) as stream:
    changes = json.load(stream)["changes"]
assert changes["attribute_groups"] == [{"type": "added", "name": "lab.added"}]
assert all(not rows for kind, rows in changes.items() if kind != "attribute_groups")
PYTHON

cp "$fixture/base/model.yaml" "$tmp/head/model.yaml"
cp "$fixture/base/manifest.yaml" "$tmp/head/manifest.yaml"
import_side head
compare_stdout

# Stock sorts rename rows using a missing name and leaves order unstable. Compare
# exact styled rows as a set; independently require native old-name order.
python3 - "$fixture" "$tmp" <<'PYTHON'
from pathlib import Path
import sys

fixture, tmp = map(Path, sys.argv[1:])
for side in ("base", "head"):
    text = (fixture / side / "model.yaml").read_text()

    def metric(name):
        return (f"  - name: {name}\n    instrument: counter\n    unit: s\n"
                "    stability: stable\n    brief: Metric.\n")

    rows = []
    for suffix in ("Zulu", "alpha", "Alpha"):
        name = "demo." + suffix
        rows.append(metric(name))
        if side == "head":
            rows.extend([f"    deprecated:\n      reason: renamed\n      renamed_to: {name}.new\n",
                         metric(name + ".new")])
    (tmp / side / "model.yaml").write_text(text.replace("metrics:\n", "metrics:\n" + "".join(rows)))
    (tmp / side / "manifest.yaml").write_bytes((fixture / side / "manifest.yaml").read_bytes())
PYTHON
import_side base
import_side head
stock_diff --format ansi >"$tmp/stock.log"
native_diff --format ansi >"$tmp/native.log"
native_diff --format ansi >"$tmp/repeat.log"
cmp "$tmp/native.log" "$tmp/repeat.log"
python3 - "$tmp/stock.log" "$tmp/native.log" <<'PYTHON'
import re
import sys
from pathlib import Path

def renames(path):
    return [row for row in Path(path).read_bytes().splitlines() if row.startswith(b"  - Rename ")]

stock, native = map(renames, sys.argv[1:])
assert sorted(stock) == sorted(native)
old_names = [re.match(rb"  - Rename \x1b\[97m([^\x1b]+)", row)[1].decode() for row in native]
assert old_names == ["demo.Alpha", "demo.alpha", "demo.old", "demo.Zulu"], old_names
PYTHON
printf '%s\n' 'CUE ANSI comparison: stock stdout and diff.txt parity, deterministic rename order, and output guards.'
