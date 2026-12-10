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
fixture="$tmp/templates/docs/markdown/tests/signals"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
)
diff -ru "$fixture/expected" "$tmp/stock"

# Extract the exact, typed presentation override from the source. The canonical
# import still contains the metric's note, examples, binding, and enum type.
# Preserve all four signal families and every attribute definition.
cat >"$tmp/adapter.cue" <<'CUE'
package input
authored: {
    metrics: [...{
        name: string
        attributes: [...{ref: string, annotations?: close({markdown: close({omit_enum_table: true})}), ...}]
        ...
    }]
    entities: [...{
        identity: [...close({ref: string, requirement_level?: "required"})]
        ...
    }]
    ...
}
normalized: {
    file_format: authored.file_format
    attributes: authored.attributes
    spans: authored.spans
    events: authored.events
    // The stock resolver warns that authored required on entity identities
    // has no effect. The canonical identity role itself enforces required.
    entities: [for entity in authored.entities {
        for field, value in entity if field != "identity" {(field): value}
        identity: [for item in entity.identity {{ref: item.ref}}]
    }]
    metrics: [for metric in authored.metrics {
        for field, value in metric if field != "attributes" {(field): value}
        attributes: [for attribute in metric.attributes {
            for field, value in attribute if field != "annotations" {(field): value}
        }]
    }]
}
options: {
    otelMetricMarkdown: omitEnumTable: {
        for metric in authored.metrics for attribute in metric.attributes if attribute.annotations != _|_ {
            (metric.name): (attribute.ref): attribute.annotations.markdown.omit_enum_table
        }
    }
}
CUE
"$cue" vet -c "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored:
"$cue" export "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored: -e normalized >"$tmp/normalized.json"
"$cue" export "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored: -e options >"$tmp/options.json"
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/normalized.json" -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
"$cue" import -p registry "$tmp/options.json" -o "$tmp/options.cue"


project() {
    "$cue" "$@" "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue"         "$module/registry-markdown.cue" "$module/markdown-links.cue" "$module/otel-span-markdown.cue"         "$module/otel-metric-markdown.cue" "$module/otel-event-markdown.cue" "$module/otel-entity-markdown.cue"         "$module/otel-attribute-pages.cue" "$module/otel-signals-markdown.cue" "$tmp/model.cue" "$tmp/options.cue"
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
assert pages["namespaces"]
for namespace, files in pages["namespaces"].items():
    directory = output / namespace
    directory.mkdir()
    for name, body in files.items():
        (directory / name).write_bytes(body.encode())
PYTHON
diff -ru "$fixture/expected" "$tmp/direct"

if [ -n "$native" ]; then
    generate() {
        output=$1
        shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json             --cue-file "$tmp/model.cue" --cue-file "$tmp/options.cue" "$@" cue-otel-signals-markdown "$output"
    }
    generate "$tmp/native"
    diff -ru "$fixture/expected" "$tmp/native"
    if generate "$tmp/native" >"$tmp/clobber.log" 2>&1; then
        echo "Unexpected success overwriting an existing directory" >&2
        exit 1
    fi
    diff -ru "$fixture/expected" "$tmp/native"
    cat >"$tmp/invalid.cue" <<'CUE'
package registry
otelMetricMarkdown: omitEnumTable: "auth.attempts": "auth.user.id": true
CUE
    if generate "$tmp/refused/out" --cue-file "$tmp/invalid.cue" >"$tmp/refused.log" 2>&1; then
        echo "Unexpected generation using unsupported presentation metadata" >&2
        exit 1
    fi
    test ! -e "$tmp/refused"
    cat >"$tmp/invalid-fallback.cue" <<'CUE'
package registry
otelAttributeMarkdown: enumFallback: "auth.user.id": "not_a_member"
CUE
    if generate "$tmp/refused-fallback/out" --cue-file "$tmp/invalid-fallback.cue" >"$tmp/fallback.log" 2>&1; then
        echo "Unexpected generation with fallback metadata on a scalar" >&2
        exit 1
    fi
    grep -F 'enum fallback requires an active enum: auth.user.id' "$tmp/fallback.log" >/dev/null
    test ! -e "$tmp/refused-fallback"
fi
printf '%s\n' "Exact whole-tree parity for official OTel 'signals' (native CLI checked: ${native:+yes})."
