#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Match the stock package footnotes for a span and its namespace attributes.
set -eu
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver $0 WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
native=${WEAVER_CLI:-$(dirname "$0")/../target/debug/weaver}
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
cue_bin=$(realpath "$(command -v "${CUE:-cue}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$1" archive "$pin" templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/footnotes"
cp -R "$fixture/markdown" "$tmp/stock-snippets"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry \
        --params params.yaml --templates "$tmp/templates" docs/markdown "$tmp/stock-pages"
    "$stock" --quiet registry update-markdown --v2 -r registry \
        --params params.yaml --templates "$tmp/templates" --target docs/markdown "$tmp/stock-snippets"
)
diff -r "$fixture/expected" "$tmp/stock-pages"
diff -r "$fixture/expected-markdown" "$tmp/stock-snippets"

# Other signal renderers are outside this projection. Keep the complete span
# and every attribute unchanged, and compare against the SAME locked stock run.
awk '/^(file_format|attributes|spans):/ {keep=1}
     /^(metrics|events|entities|attribute_groups):/ {keep=0}
     keep' "$fixture/registry/model.yaml" >"$tmp/scope.yaml"
"$cue_bin" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/scope.yaml" \
    -l source: -e registry >"$tmp/registry.json"
"$cue_bin" import -p registry -l registry: "$tmp/registry.json" -o "$tmp/registry.cue"
for expression in otelSpanPages otelSpanSnippets; do
    "$cue_bin" export "$module/registry.cue" "$module/materialized.cue" \
        "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-span-pages.cue" "$module/otel-span-snippets.cue" \
        "$tmp/registry.cue" -e "$expression" >"$tmp/$expression.json"
done

"$native" --quiet registry generate cue-otel-span-markdown "$tmp/native-pages" \
    --v2 --skip-policies --cue-file "$tmp/registry.cue"
diff -u "$tmp/stock-pages/myapp/spans.md" "$tmp/native-pages/myapp/spans.md"
mkdir "$tmp/native-snippets"
# Feed only the stock span directive to the span-only target. The fixture
# also has metric directives, which this target deliberately refuses.
awk '/^<!-- weaver .*registry[.]spans/ {span=1}
     span {print}
     span && /^<!-- endweaver -->/ {exit}' "$fixture/markdown/jobs.md" > "$tmp/native-snippets/jobs.md"
# Use a separate exact extraction for stock output, preserving interior blanks.
awk '/^<!-- weaver .*registry[.]spans/ {span=1}
     span {print}
     span && /^<!-- endweaver -->/ {exit}' "$tmp/stock-snippets/jobs.md" > "$tmp/expected-span.md"
"$native" --quiet registry update-markdown --v2 --target cue-otel-span-markdown \
    --cue-file "$tmp/registry.cue" "$tmp/native-snippets"
diff -u "$tmp/expected-span.md" "$tmp/native-snippets/jobs.md"

python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

p = Path(sys.argv[1])
generated = json.loads((p / "otelSpanPages.json").read_text())["namespaces"]["myapp"]
snippets = json.loads((p / "otelSpanSnippets.json").read_text())
assert list(snippets) == ["myapp.job.run"]
assert generated["spans"].encode() == (p / "stock-pages/myapp/spans.md").read_bytes()

stock = (p / "stock-snippets/jobs.md").read_bytes()
marker = b'<!-- weaver .registry.spans[] | select(.type == "myapp.job.run") -->\n'
assert stock.count(marker) == 1
body = stock.split(marker, 1)[1].split(b"<!-- endweaver -->", 1)[0]
assert snippets["myapp.job.run"].encode() == body
scope = b"span.myapp.job.run-note-"
assert body.count(b'id="' + scope + b'1"') == 1
assert body.count(b"](#" + scope + b"1)") == 2
assert b"**Requirement level:** When the scheduler assigns" in body
assert b"**Note:** The identifier is assigned by the scheduler" in body
assert b"| `1`; `3` |" in body

def attributes(text):
    return text.split(b"\n## Attributes\n", 1)[1]

namespace = attributes(generated["readme"].encode())
assert namespace == attributes((p / "stock-pages/myapp/README.md").read_bytes())
assert b"Name of the queue the job was taken from. Case-sensitive." in namespace
assert b"Either high | low." in namespace and b' id="note-3"' in namespace
PYTHON
printf '%s\n' "CUE span footnotes: exact locked stock page, span snippet, and namespace Attributes section ($pin)."
