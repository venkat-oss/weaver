#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
packages=${WEAVER_PACKAGES:?pinned packages checkout required}
if [ "${1:-}" != --direct-only ]; then
    native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
fi
module=$PWD/cue-native
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$packages" archive 40f160908195fe8042daeaddfdc6e7e2036aa986 templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
cp "$tmp/templates/docs/markdown/tests/snippets/params.yaml" "$tmp"
mkdir "$tmp/registry" "$tmp/stock"
cp "$module/testdata/otel-deprecated-event-snippets/model.yaml" "$tmp/registry/model.yaml"
for id in old other default new; do
    printf '<!-- weaver .registry.events[] | select(.name == "myapp.%s") -->\n<!-- endweaver -->\n' "$id"
done >"$tmp/input.md"
cp "$tmp/input.md" "$tmp/stock/events.md"
(
    cd "$tmp"
    "$stock" --quiet registry update-markdown --v2 -r registry --params params.yaml \
        --templates "$tmp/templates" --target docs/markdown stock
) >"$tmp/stock.log" 2>&1 || { cat "$tmp/stock.log" >&2; exit 1; }
test "$(grep -c '^<!-- weaver ' "$tmp/stock/events.md")" -eq 4
grep -F '**Renamed:** Use `myapp.new` instead.' "$tmp/stock/events.md" >/dev/null
grep -F '**Renamed:** Replaced by `myapp.new`.' "$tmp/stock/events.md" >/dev/null
grep -F '**Uncategorized:** Migration is application dependent.' "$tmp/stock/events.md" >/dev/null
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/registry/model.yaml" \
    -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
projection() {
    "$cue" export "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue" \
        "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-event-markdown.cue" "$tmp/model.cue" -e "$1"
}
projection otelEventSnippets >"$tmp/snippets.json"
projection '[for id, event in resolvedRegistry.events for field, _ in event if field == "deprecated" {id}]' >"$tmp/deprecated.json"
projection otelEventSnippetPlan >"$tmp/plan.json"
projection otelEventPages >"$tmp/pages.json"
python3 - "$tmp" <<'PY'
import json
import re
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
ids = {"myapp.old", "myapp.other", "myapp.default", "myapp.new"}
snippets = json.loads((tmp / "snippets.json").read_bytes())
assert set(snippets) == ids
plan = json.loads((tmp / "plan.json").read_bytes())
deprecated_ids = json.loads((tmp / "deprecated.json").read_bytes())
assert plan == {"snippets": snippets, "deprecatedEvents": deprecated_ids}
assert set(deprecated_ids) == ids - {"myapp.new"}
pages = json.loads((tmp / "pages.json").read_bytes())
assert set(pages) == {"myapp"}
assert "myapp.new" in pages["myapp"]
assert all(event not in pages["myapp"] for event in ids - {"myapp.new"})
pattern = r'\.registry\.events\[\] \| select\(\.name == "([^"]+)"\) -->\n(?=<!-- endweaver -->)'
updated, count = re.subn(pattern, lambda m: m[0] + snippets[m[1]], (tmp / "input.md").read_text())
assert count == 4
assert updated.encode() == (tmp / "stock/events.md").read_bytes()
PY
# Any canonical error must still prevent a fused plan.
cat >"$tmp/invalid.cue" <<'CUE'
package registry
registry: events: "myapp.new": name: "not.the.same"
CUE
if "$cue" vet -c "$module/registry.cue" "$tmp/model.cue" "$tmp/invalid.cue" >"$tmp/vet-denied" 2>&1; then
    echo "Unexpected whole-model vet success" >&2
    exit 1
fi
if "$cue" export "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue" \
    "$module/registry-markdown.cue" "$module/markdown-links.cue" "$module/otel-span-markdown.cue" \
    "$module/otel-event-markdown.cue" "$tmp/model.cue" "$tmp/invalid.cue" \
    -e otelEventSnippetPlan >"$tmp/invalid-plan" 2>"$tmp/invalid-plan.log"; then
    echo "Unexpected fused output for invalid model" >&2
    exit 1
fi
test ! -s "$tmp/invalid-plan"
if [ -n "${native:-}" ]; then
    mkdir "$tmp/native"
    cp "$tmp/input.md" "$tmp/native/events.md"
    "$native" --quiet registry update-markdown --v2 --diagnostic-format json \
        --cue-file "$tmp/model.cue" --target cue-otel-event-markdown "$tmp/native"
    diff -ru "$tmp/stock" "$tmp/native"
    "$native" --quiet registry update-markdown --v2 --diagnostic-format json \
        --cue-file "$tmp/model.cue" --target cue-otel-event-markdown "$tmp/native" --dry-run
fi
printf '%s\n' "Exact stock deprecated event snippets with authored and default rename notes (native CLI: ${native:+yes})."
