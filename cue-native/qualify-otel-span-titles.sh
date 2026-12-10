#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Qualify scoped CUE span headings against the locked public package corpus.
set -eu
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver $0 WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
cue_bin=$(realpath "$(command -v "${CUE:-cue}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$1" archive "$pin" templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/titles"
stock_pages() (
    cd "$1"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry \
        --params params.yaml --templates "$tmp/templates" docs/markdown "$2"
)
stock_pages "$fixture" "$tmp/locked"
diff -r "$fixture/expected" "$tmp/locked"

# Preserve all three namespaces and the span. Other signal pages are not
# supported by this CUE target; use the identical scoped input for both engines.
mkdir -p "$tmp/scope/registry"
cp "$fixture/.weaver.toml" "$fixture/params.yaml" "$tmp/scope/"
awk '/^(file_format|attributes|spans):/ {keep=1}
     /^(metrics|events|entities|attribute_groups):/ {keep=0}
     keep' "$fixture/registry/model.yaml" >"$tmp/scope/registry/model.yaml"
stock_pages "$tmp/scope" "$tmp/scoped-stock"
cmp "$tmp/locked/README.md" "$tmp/scoped-stock/README.md"
cmp "$tmp/locked/cicd/spans.md" "$tmp/scoped-stock/cicd/spans.md"
"$cue_bin" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/scope/registry/model.yaml" \
    -l source: -e registry >"$tmp/registry.json"
"$cue_bin" import -p registry -l registry: "$tmp/registry.json" -o "$tmp/registry.cue"
cat >"$tmp/titles.cue" <<'CUE'
package registry
otelSpanMarkdown: {
    humanizeHeadings: true
    namespaceTitles: cicd: "CI/CD"
    acronyms: ["HTTP"]
}
CUE
cue_pages() {
    action=$1
    shift
    "$cue_bin" "$action" "$module/registry.cue" "$module/materialized.cue" \
        "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-span-pages.cue" "$module/otel-span-snippets.cue" \
        "$tmp/registry.cue" "$tmp/titles.cue" "$@"
}
cue_pages vet -c
cue_pages export -e otelSpanPages >"$tmp/native.json"

python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

base = Path(sys.argv[1])
data = json.loads((base / "native.json").read_text())
native = {"README.md": data["index"]}
for namespace, pages in data["namespaces"].items():
    for name, content in pages.items():
        filename = {"readme": "README.md", "spans": "spans.md"}[name]
        native[f"{namespace}/{filename}"] = content
stock = base / "scoped-stock"
assert set(native) == {str(p.relative_to(stock)) for p in stock.rglob("*.md")}
for filename, content in native.items():
    assert (stock / filename).read_bytes() == content.encode(), filename
assert "## CI/CD Pipeline Run\n" in native["cicd/spans.md"]
assert "](#cicd-pipeline-run)" in native["cicd/spans.md"]
assert "](/cicd/spans.md#cicd-pipeline-run)" in native["cicd/README.md"]
assert "# HTTP\n" in native["http/README.md"]
assert "# Myapp\n" in native["myapp/README.md"]
PYTHON

cat >"$tmp/collision.cue" <<'CUE'
package registry
otelSpanMarkdown: namespaceTitles: other: "Run"
registry: spans: "cicd.pipeline.other": {
    kind: "internal"
    stability: "development"
    brief: "Collides with the published span heading."
    name: {}
}
CUE
if cue_pages export "$tmp/collision.cue" -e otelSpanPages >"$tmp/refused.json" 2>"$tmp/refused.log"; then
    echo 'Colliding humanized anchors were silently accepted' >&2
    exit 1
fi
test ! -s "$tmp/refused.json"
grep -F 'span headings must have unique anchors' "$tmp/refused.log" >/dev/null
printf '%s\n' "CUE span titles: byte-equal scoped title-map, acronym, and humanized-heading pages from stock ($pin); anchor collision refused."
