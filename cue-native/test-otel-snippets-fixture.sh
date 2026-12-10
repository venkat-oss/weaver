#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
module=$PWD/cue-native
packages=${WEAVER_PACKAGES:?pinned packages checkout required}
if [ "${1:-}" != --direct-only ]; then
    native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$packages" archive 40f160908195fe8042daeaddfdc6e7e2036aa986 templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/snippets"
cp -R "$fixture/markdown" "$tmp/stock-snippets"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
    "$stock" --quiet registry update-markdown --v2 -r registry --params params.yaml \
        --templates "$tmp/templates" --target docs/markdown "$tmp/stock-snippets"
) >"$tmp/stock.log" 2>&1 || { cat "$tmp/stock.log" >&2; exit 1; }
test "$(find "$tmp/stock" -type f | wc -l)" -eq 8
test "$(grep -c '^<!-- weaver ' "$tmp/stock-snippets/myapp.md")" -eq 5
diff -ru "$fixture/expected" "$tmp/stock"
diff -ru "$fixture/expected-markdown" "$tmp/stock-snippets"
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$fixture/registry/model.yaml" \
    -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
set --
for name in registry materialized metric-markdown registry-markdown markdown-links otel-span-markdown \
    otel-metric-markdown otel-event-markdown otel-entity-markdown; do
    set -- "$@" "$module/$name.cue"
done
"$cue" export "$@" "$module/otel-span-snippets.cue" "$module/otel-entity-snippets.cue" \
    "$module/otel-signal-snippets.cue" "$tmp/model.cue" -e otelSignalSnippets >"$tmp/snips.json"
"$cue" export "$@" "$module/otel-attribute-pages.cue" "$module/otel-signals-markdown.cue" \
    "$tmp/model.cue" -e otelMixedPages >"$tmp/pages.json"
python3 - "$fixture" "$tmp" <<'PY'
import json
import re
import sys
from pathlib import Path

fixture, tmp = map(Path, sys.argv[1:])
snippets = json.loads((tmp / "snips.json").read_bytes())
kinds = {"spans": "span", "events": "event", "entities": "entity",
         "metrics": "metric", "attribute_groups": "attribute_group"}
assert "attribute_group:myapp.error" in snippets
assert "attribute_group:myapp.internal.common" not in snippets
source = (fixture / "markdown/myapp.md").read_text()
pattern = r'\.registry\.(\w+)\[\] \| select\(\.\w+ == "([^"]+)"\) -->\n(?=<!-- endweaver -->)'
body, count = re.subn(pattern, lambda m: m[0] + snippets[f"{kinds[m[1]]}:{m[2]}"], source)
assert count == 5
(tmp / "direct-snippets").mkdir()
(tmp / "direct-snippets/myapp.md").write_text(body)
pages = json.loads((tmp / "pages.json").read_bytes())
root = tmp / "direct"
root.mkdir()
(root / "README.md").write_text(pages["index"])
for namespace, files in pages["namespaces"].items():
    destination = root / namespace
    destination.mkdir()
    for name, content in files.items():
        (destination / name).write_text(content)
PY
diff -ru "$tmp/stock" "$tmp/direct"
diff -ru "$tmp/stock-snippets" "$tmp/direct-snippets"
if [ -n "${native:-}" ]; then
    "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
        --cue-file "$tmp/model.cue" cue-otel-signals-markdown "$tmp/native"
    diff -ru "$tmp/stock" "$tmp/native"
    cp -R "$fixture/markdown" "$tmp/native-snippets"
    update() {
        "$native" --quiet registry update-markdown --v2 --diagnostic-format json \
            --cue-file "$tmp/model.cue" --target cue-otel-signals-markdown "$tmp/native-snippets" "$@"
    }
    if update --dry-run >"$tmp/dry.log" 2>&1; then
        echo "Expected a stale result before the first rewrite" >&2
        exit 1
    fi
    diff -ru "$fixture/markdown" "$tmp/native-snippets"
    update
    diff -ru "$tmp/stock-snippets" "$tmp/native-snippets"
    update --dry-run
    python3 - "$tmp/native-snippets/myapp.md" <<'PY'
import os
import sys

os.utime(sys.argv[1], ns=(1234567890123456789, 1234567890123456789))
PY
    update
    python3 - "$tmp/native-snippets/myapp.md" <<'PY'
import sys
from pathlib import Path

assert Path(sys.argv[1]).stat().st_mtime_ns == 1234567890123456789
PY
    # Scan a valid stale file before an unselectable group; nothing may be written.
    cp "$fixture/markdown/myapp.md" "$tmp/native-snippets/myapp.md"
    printf '%s\n' '<!-- weaver .registry.attribute_groups[] | select(.id == "myapp.internal.common") -->' \
        '<!-- endweaver -->' >"$tmp/native-snippets/z-private.md"
    cp -R "$tmp/native-snippets" "$tmp/unchanged"
    if update >"$tmp/private.log" 2>&1; then
        echo "Unexpectedly accepted a private group marker" >&2
        exit 1
    fi
    grep -F 'attribute_group:myapp.internal.common' "$tmp/private.log" >/dev/null
    diff -ru "$tmp/unchanged" "$tmp/native-snippets"
fi
printf '%s\n' "Exact eight-page and five-marker OTel fixture, including a public attribute-group snippet (native CLI: ${native:+yes})."
