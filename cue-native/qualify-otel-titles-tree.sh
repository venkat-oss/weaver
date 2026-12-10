#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
native=
if [ "${1:-}" = --native ]; then
    native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
    shift
fi
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver $0 [--native] WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$1" archive "$pin" templates/docs/markdown | tar -x -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/titles"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
)
diff -ru "$fixture/expected" "$tmp/stock"

# Preserve every authored row. Only the deprecated literal required on an
# identity is normalized: the identity role already fixes requirement required.
cat >"$tmp/adapter.cue" <<'CUE'
package input
authored: {
    entities: [...{identity: [...close({ref: string, requirement_level?: "required"})], ...}]
    ...
}
normalized: {
    for field, value in authored if field != "entities" {(field): value}
    entities: [for entity in authored.entities {
        for field, value in entity if field != "identity" {(field): value}
        identity: [for item in entity.identity {{ref: item.ref}}]
    }]
}
CUE
"$cue" vet -c "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored:
"$cue" export "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored: -e normalized >"$tmp/source.json"
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/source.json" -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"

# Read the locked fixture’s text map and acronym list, not rendered headings.
"$cue" export "$fixture/params.yaml" -e params >"$tmp/title-params.json"
python3 - "$fixture" "$tmp" <<'PYTHON'
import json
import sys
import tomllib
from pathlib import Path
fixture, out = map(Path, sys.argv[1:])
settings = tomllib.loads((fixture / ".weaver.toml").read_text())["template"]
params = json.loads((out / "title-params.json").read_text())
assert params == {"humanize_headings": True, "registry_base_url": ""}, params
(out / "options.json").write_text(json.dumps({"otelSpanMarkdown": {
    "humanizeHeadings": params["humanize_headings"],
    "namespaceTitles": settings["text_maps"]["namespace_mapping"],
    "acronyms": settings["acronyms"],
}}))
PYTHON
"$cue" import -p registry "$tmp/options.json" -o "$tmp/options.cue"

project() {
    "$cue" "$@" "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue" \
        "$module/registry-markdown.cue" "$module/markdown-links.cue" "$module/otel-span-markdown.cue" \
        "$module/otel-metric-markdown.cue" "$module/otel-event-markdown.cue" "$module/otel-entity-markdown.cue" \
        "$module/otel-attribute-pages.cue" "$module/otel-signals-markdown.cue" "$tmp/model.cue" "$tmp/options.cue"
}
project vet -c
project export -e otelMixedPages >"$tmp/pages.json"
python3 - "$tmp" <<'PYTHON'
from pathlib import Path
import json
import sys
root = Path(sys.argv[1])
output = root / "direct"
output.mkdir()
pages = json.loads((root / "pages.json").read_bytes())
(output / "README.md").write_bytes(pages["index"].encode())
assert set(pages["namespaces"]) == {"cicd", "http", "myapp"}
for namespace, files in pages["namespaces"].items():
    directory = output / namespace
    directory.mkdir()
    for name, body in files.items():
        (directory / name).write_bytes(body.encode())
assert len(list(output.rglob("*.md"))) == 8
spans = (output / "cicd/spans.md").read_text()
assert "## CI/CD Pipeline Run\n" in spans
assert "](#cicd-pipeline-run)" in spans
assert "## HTTP Client Request Duration\n" in (output / "http/metrics.md").read_text()
assert "## Myapp Task Started\n" in (output / "myapp/events.md").read_text()
PYTHON
diff -ru "$fixture/expected" "$tmp/direct"

if [ -n "$native" ]; then
    generate() {
        output=$1
        shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
            --cue-file "$tmp/model.cue" --cue-file "$tmp/options.cue" "$@" cue-otel-signals-markdown "$output"
    }
    generate "$tmp/native"
    diff -ru "$fixture/expected" "$tmp/native"
    if generate "$tmp/native" >"$tmp/clobber.log" 2>&1; then
        echo "Unexpected success overwriting an existing directory" >&2
        exit 1
    fi
    diff -ru "$fixture/expected" "$tmp/native"
    cat >"$tmp/collision.cue" <<'CUE'
package registry
otelSpanMarkdown: namespaceTitles: another: "Run"
registry: spans: "cicd.pipeline.another": {
    kind: "internal"
    stability: "development"
    brief: "Collides with the published span heading."
    name: {}
}
CUE
    if generate "$tmp/refused/out" --cue-file "$tmp/collision.cue" >"$tmp/refused.log" 2>&1; then
        echo "Unexpected success with a colliding humanized title" >&2
        exit 1
    fi
    grep -F 'OTel signal index anchors must be unique' "$tmp/refused.log" >/dev/null
    test ! -e "$tmp/refused"
fi
printf '%s\n' "Exact whole-tree parity for official OTel 'titles' (native CLI checked: ${native:+yes})."
