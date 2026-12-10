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
# The metric projection deliberately selects only metrics and attribute
# definitions; the full mixed source still drives the stock oracle above.
cat >"$tmp/adapter.cue" <<'CUE'
package input
authored: {
    metrics: [...{
        name: string
        attributes: [...{ref: string, annotations?: close({markdown: close({omit_enum_table: true})}), ...}]
        ...
    }]
    ...
}
normalized: {
    file_format: authored.file_format
    attributes: authored.attributes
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
    expression=$1
    shift
    "$cue" export "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue" \
        "$module/registry-markdown.cue" "$module/markdown-links.cue" "$module/otel-span-markdown.cue" \
        "$module/otel-metric-markdown.cue" "$tmp/model.cue" "$@" -e "$expression"
}
"$cue" vet -c "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue" \
    "$module/registry-markdown.cue" "$module/markdown-links.cue" "$module/otel-span-markdown.cue" \
    "$module/otel-metric-markdown.cue" "$tmp/model.cue" "$tmp/options.cue"
project otelMetricPages "$tmp/options.cue" >"$tmp/projected.json"
project 'resolvedRegistry.metrics."myapp.request.duration".attributes."myapp.request.method"' "$tmp/options.cue" >"$tmp/binding.json"
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys
root = Path(sys.argv[1])
pages = json.loads((root / "projected.json").read_bytes())
assert set(pages) == {"auth", "myapp"}
binding = json.loads((root / "binding.json").read_bytes())
assert binding["examples"] == ["GET"] and binding["note"] == "MUST be set to `GET`."
assert [member["value"] for member in binding["type"]["members"]] == ["GET", "POST"]
for namespace, content in pages.items():
    output = root / "direct" / namespace
    output.mkdir(parents=True)
    (output / "metrics.md").write_bytes(content.encode())
    stock = root / "expected" / namespace
    stock.mkdir(parents=True)
    (stock / "metrics.md").write_bytes((root / "stock" / namespace / "metrics.md").read_bytes())
PY
diff -ru "$tmp/expected" "$tmp/direct"

cat >"$tmp/invalid.cue" <<'CUE'
package registry
otelMetricMarkdown: omitEnumTable: "auth.attempts": "auth.user.id": true
CUE
if project otelMetricPages "$tmp/options.cue" "$tmp/invalid.cue" >"$tmp/invalid.log" 2>&1; then
    echo "Unexpected success suppressing a scalar attribute enum table" >&2
    exit 1
fi
grep -F 'omitEnumTable requires documented enum bindings' "$tmp/invalid.log" >/dev/null
if project otelMetricPages >"$tmp/missing.log" 2>&1; then
    echo "Unexpected success dropping an enum table without an opt-in" >&2
    exit 1
fi
grep -F 'OTel metric enum tables are not supported' "$tmp/missing.log" >/dev/null

if [ -n "$native" ]; then
    generate() {
        out=$1
        shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
            --cue-file "$tmp/model.cue" --cue-file "$tmp/options.cue" "$@" cue-otel-metric-markdown "$out"
    }
    generate "$tmp/native"
    diff -ru "$tmp/expected" "$tmp/native"
    if generate "$tmp/native" >"$tmp/existing.log" 2>&1; then
        echo "Unexpected success overwriting an existing directory" >&2
        exit 1
    fi
    diff -ru "$tmp/expected" "$tmp/native"
    if generate "$tmp/refused/out" --cue-file "$tmp/invalid.cue" >"$tmp/refused.log" 2>&1; then
        echo "Unexpected generation using unsupported presentation metadata" >&2
        exit 1
    fi
    test ! -e "$tmp/refused"
fi
printf '%s\n' "Exact stock parity for both locked OTel 'signals' metric namespace pages (native CLI checked: ${native:+yes})."
