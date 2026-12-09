#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
fixture=$PWD/cue-native/testdata/diff
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R "$fixture/base" "$fixture/head" "$tmp/"
import() {
    side=$1
    cue vet -c cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source:
    cue export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source: \
        -e registry >"$tmp/$side.json"
    cue import -f -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
    sed -n 's/^schema_url: \(.*\)$/publication: schema_url: "\1"/p' "$tmp/$side/manifest.yaml" >>"$tmp/$side.cue"
}
import base
import head
diff_cue() {
    "$native" --quiet registry diff --v2 --format json --cue-file "$tmp/head.cue" \
        --cue-baseline-file "$tmp/base.cue" "$@"
}
diff_markdown() {
    "$native" --quiet registry diff --v2 --format markdown --cue-file "$tmp/head.cue" \
        --cue-baseline-file "$tmp/base.cue" "$@"
}
compare_markdown() {
    "$stock" --quiet registry diff --v2 --format markdown -r "$tmp/head" \
        --baseline-registry "$tmp/base" >"$tmp/stock.md"
    diff_markdown >"$tmp/native.md"
    diff -u "$tmp/stock.md" "$tmp/native.md"
}
compare() {
    variant=$1
    "$stock" --quiet registry diff --v2 --format json -r "$tmp/head" \
        --baseline-registry "$tmp/base" >"$tmp/reference.json"
    diff_cue >"$tmp/native.json"
    compare_markdown
    python3 - "$variant" "$tmp/reference.json" "$tmp/native.json" <<'PYTHON'
import json, sys

variant, *paths = sys.argv[1:]
def read(path):
    with open(path) as stream:
        data = json.load(stream)
    for rows in data["changes"].values():
        rows.sort(key=lambda row: (row["type"], row.get("name", row.get("old_name", ""))))
    return data

stock, native = map(read, paths)
assert stock == native, (stock, native)
assert set(native["changes"]) == {"registry_attributes", "attribute_groups", "metrics",
                                   "events", "spans", "resources"}
assert native["baseline"] == {"semconv_version": "1.0.0"}
assert native["head"] == {"semconv_version": "1.1.0"}
assert native["changes"]["resources"] == [{"type": "removed", "name": "demo.entity"}]
expected = [{"type": "added", "name": "demo.new"}]
if variant == "rename":
    expected += [{"type": "renamed", "old_name": "demo.old", "new_name": "demo.new",
                  "note": "Replaced by `demo.new`."}]
elif variant == "removed":
    expected += [{"type": "removed", "name": "demo.old"}]
elif variant == "obsoleted":
    expected += [{"type": "obsoleted", "name": "demo.old", "note": "No longer emitted."}]
elif variant == "custom":
    expected += [{"type": "uncategorized", "name": "demo.old", "note": "Use two counters."}]
elif variant != "same-deprecation":
    raise ValueError(variant)
assert native["changes"]["metrics"] == expected, native
PYTHON
}
compare rename
"$stock" --quiet registry diff --v2 --format markdown -r "$tmp/head" \
    --baseline-registry "$tmp/base" -o "$tmp/stock-markdown"
diff_markdown -o "$tmp/native-markdown"
cmp "$tmp/stock-markdown/diff.md" "$tmp/native-markdown/diff.md"
if diff_markdown -o "$tmp/native-markdown" >"$tmp/unexpected" 2>&1; then
    echo 'Existing Markdown report overwritten' >&2
    exit 1
fi
cmp "$tmp/stock-markdown/diff.md" "$tmp/native-markdown/diff.md"
if diff_markdown --templates "$tmp/stock-markdown" -o "$tmp/unsupported" >"$tmp/reject" 2>&1; then
    echo 'Native Markdown unexpectedly accepted custom templates' >&2
    exit 1
fi
test ! -e "$tmp/unsupported"
diff_cue -o "$tmp/report"
cmp "$tmp/native.json" "$tmp/report/diff.json"
if diff_cue -o "$tmp/report" >"$tmp/unexpected" 2>&1; then
    echo 'Existing diff report overwritten' >&2
    exit 1
fi
cmp "$tmp/native.json" "$tmp/report/diff.json"
awk '/^  - name: demo.old$/{skip=1} /^  - name: demo.new$/{skip=0} !skip' \
    "$fixture/head/model.yaml" >"$tmp/head/model.yaml"
import head
compare removed
sed -e 's/reason: renamed/reason: obsoleted/' -e 's/renamed_to: demo.new/note: No longer emitted./' \
    "$fixture/head/model.yaml" >"$tmp/head/model.yaml"
import head
compare obsoleted
sed -e 's/reason: renamed/reason: uncategorized/' -e 's/renamed_to: demo.new/note: Use two counters./' \
    "$fixture/head/model.yaml" >"$tmp/head/model.yaml"
import head
compare custom
sed -e '/brief: Requests\./a\    deprecated:\n      reason: uncategorized\n      note: Use two counters.' \
    "$fixture/base/model.yaml" >"$tmp/base/model.yaml"
import base
compare same-deprecation
if "$native" --quiet registry diff --v2 --format json --cue-file "$tmp/head.cue" \
    -o "$tmp/no-baseline" >"$tmp/reject" 2>&1; then
    echo 'Missing baseline incorrectly accepted' >&2
    exit 1
fi
test ! -e "$tmp/no-baseline"
sed '/^publication:/d' "$tmp/base.cue" >"$tmp/no-version.cue"
if "$native" --quiet registry diff --v2 --format json --cue-file "$tmp/head.cue" \
    --cue-baseline-file "$tmp/no-version.cue" -o "$tmp/no-version" >"$tmp/reject" 2>&1; then
    echo 'Missing schema URL incorrectly accepted' >&2
    exit 1
fi
test ! -e "$tmp/no-version"
cp "$tmp/base/model.yaml" "$tmp/head/model.yaml"
cp "$tmp/base/manifest.yaml" "$tmp/head/manifest.yaml"
import head
compare_markdown
printf '%s\n' 'CUE v2 JSON and Markdown diff match stock: rename plus add, remove plus add, deprecations, resource changes, and version envelope.'
