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
fixture="$tmp/templates/docs/markdown/tests/footnotes"
cp -R "$fixture/markdown" "$tmp/stock-snippets"
(
    cd "$fixture"
    "$stock" --quiet registry update-markdown --v2 -r registry --params params.yaml \
        --templates "$tmp/templates" --target docs/markdown "$tmp/stock-snippets"
) >"$tmp/stock.log" 2>&1 || { cat "$tmp/stock.log" >&2; exit 1; }
test "$(grep -c '^<!-- weaver ' "$tmp/stock-snippets/jobs.md")" -eq 10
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
    "$module/otel-signal-snippets.cue" "$tmp/model.cue" -e otelSignalSnippetPlan >"$tmp/snips.json"
python3 - "$fixture" "$tmp" <<'PY'
import json
import re
import sys
from pathlib import Path

fixture, tmp = map(Path, sys.argv[1:])
plan = json.loads((tmp / "snips.json").read_bytes())
assert set(plan) == {"snippets", "deprecatedEvents"} and not plan["deprecatedEvents"]
snippets = plan["snippets"]
kinds = {"spans": "span", "events": "event", "entities": "entity",
         "metrics": "metric", "attribute_groups": "attribute_group"}
assert "attribute_group:myapp.job" in snippets
assert snippets["span:myapp.job.run"] != snippets["entity:myapp.job.run"]
anchors = [anchor for section in snippets.values()
           for anchor in re.findall(r'<a id="([^"]*-note-[0-9]+)"', section)]
assert len(anchors) == len(set(anchors)) == 15, anchors
for name in ("jobs-.run", "jobs-run", "jobs.-run", "jobs.run"):
    assert f"metric.myapp.{name}-note-1" in anchors
source = (fixture / "markdown/jobs.md").read_text()
pattern = r'\.registry\.(\w+)\[\] \| select\(\.\w+ == "([^"]+)"\) -->\n(?=<!-- endweaver -->)'
body, count = re.subn(pattern, lambda m: m[0] + snippets[f"{kinds[m[1]]}:{m[2]}"], source)
assert count == 10
(tmp / "direct-snippets").mkdir()
(tmp / "direct-snippets/jobs.md").write_text(body)
PY
diff -ru "$tmp/stock-snippets" "$tmp/direct-snippets"
if [ -n "${native:-}" ]; then
    cp -R "$fixture/markdown" "$tmp/native-snippets"
    update() {
        "$native" --quiet registry update-markdown --v2 --diagnostic-format json \
            --cue-file "$tmp/model.cue" --target cue-otel-signals-markdown "$tmp/native-snippets" "$@"
    }
    if update --dry-run >"$tmp/dry.log" 2>&1; then
        echo "Expected a stale result before the first rewrite" >&2
        exit 1
    fi
    grep -F "found differences in dry-run" "$tmp/dry.log" >/dev/null
    diff -ru "$fixture/markdown" "$tmp/native-snippets"
    update
    diff -ru "$tmp/stock-snippets" "$tmp/native-snippets"
    # A later unselectable metric must not leave the valid stale file rewritten.
    cp "$fixture/markdown/jobs.md" "$tmp/native-snippets/jobs.md"
    printf '%s\n' '<!-- weaver .registry.metrics[] | select(.name == "myapp.job.missing") -->' \
        '<!-- endweaver -->' >"$tmp/native-snippets/z-missing.md"
    cp -R "$tmp/native-snippets" "$tmp/unchanged"
    if update >"$tmp/missing.log" 2>&1; then
        echo "Unexpectedly accepted an unknown metric marker" >&2
        exit 1
    fi
    grep -F 'metric:myapp.job.missing' "$tmp/missing.log" >/dev/null
    diff -ru "$tmp/unchanged" "$tmp/native-snippets"
fi
printf '%s\n' "Exact ten-marker OTel footnotes fixture with family-qualified and full-name anchors (native CLI: ${native:+yes})."
