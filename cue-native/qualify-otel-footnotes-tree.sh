#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
native=
if [ "${1:-}" = --native ]; then
    native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
    shift
fi
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 [--native] WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$1" archive "$pin" templates/docs/markdown >"$tmp/footnotes.tar"
tar -xf "$tmp/footnotes.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/footnotes"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
)
diff -ru "$fixture/expected" "$tmp/stock"

# Import all original signals, attributes and public groups unchanged.
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$fixture/registry/model.yaml" \
    -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
cat >"$tmp/options.cue" <<'CUE'
package registry
otelMetricMarkdown: allowDuplicateAnchors: true
CUE
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://example.test/schemas/footnotes/1.0.0", stability: "stable"}
CUE

project() {
    "$cue" "$@" "$module/registry.cue" "$module/materialized.cue" \
        "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-metric-markdown.cue" \
        "$module/otel-event-markdown.cue" "$module/otel-entity-markdown.cue" \
        "$module/otel-attribute-pages.cue" "$module/otel-signals-markdown.cue" \
        "$tmp/model.cue" "$tmp/options.cue"
}
project export -e otelMixedPages >"$tmp/pages.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
pages = json.loads((root / "pages.json").read_bytes())
assert len(pages["namespaces"]) == 1
out = root / "direct"
out.mkdir()
(out / "README.md").write_bytes(pages["index"].encode())
for namespace, files in pages["namespaces"].items():
    directory = out / namespace
    directory.mkdir()
    assert len(files) == 5
    for name, body in files.items():
        (directory / name).write_bytes(body.encode())
metric = (out / "myapp/metrics.md").read_text()
assert metric.count('<a id="metric.myapp.job.duration-note-') == 3
for name in ("jobs-.run", "jobs-run", "jobs.-run", "jobs.run"):
    assert metric.count(f'<a id="metric.myapp.{name}-note-1">') == 1
PY
diff -ru "$fixture/expected" "$tmp/direct"

# Check that the note exists before rendering, and as decoded package wire data
# from both programs. The stock resolver uses a local definition manifest.
mkdir "$tmp/source"
cp "$fixture/registry/model.yaml" "$tmp/source/model.yaml"
cat >"$tmp/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/schemas/footnotes/1.0.0
stability: stable
YAML
"$stock" --quiet registry package --v2 --skip-policies -r "$tmp/source" \
    --resolved-registry-uri resolved.yaml -o "$tmp/stock-package" >"$tmp/stock-package.log" 2>&1
if [ -n "$native" ]; then
    "$native" --quiet registry package --v2 --skip-policies \
        --cue-file "$tmp/model.cue" --cue-file "$tmp/publication.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/native-package"
else
    "$module/package.sh" "$tmp/native-package" "$tmp/model.cue" "$tmp/publication.cue"
fi
for lane in stock native; do
    "$cue" export "$tmp/$lane-package/resolved.yaml" -e registry.metrics >"$tmp/$lane-metrics.json"
done
"$cue" export "$module/registry.cue" "$tmp/model.cue" \
    -e 'resolvedRegistry.metrics["myapp.job.duration"].note' >"$tmp/canonical-note.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
read = lambda name: json.loads((root / f"{name}.json").read_bytes())
stock = next(item for item in read("stock-metrics") if item["name"] == "myapp.job.duration")
native = next(item for item in read("native-metrics") if item["name"] == stock["name"])
assert native["note"] and native["note"] == stock["note"] == read("canonical-note")
PY

if [ -n "$native" ]; then
    generate() {
        output=$1
        shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
            --cue-file "$tmp/model.cue" "$@" cue-otel-signals-markdown "$output"
    }
    generate "$tmp/generated" --cue-file "$tmp/options.cue"
    diff -ru "$fixture/expected" "$tmp/generated"
    if generate "$tmp/generated" --cue-file "$tmp/options.cue" >"$tmp/clobber.log" 2>&1; then
        echo "Unexpected overwrite of existing directory" >&2
        exit 1
    fi
    diff -ru "$fixture/expected" "$tmp/generated"
    if generate "$tmp/refused/out" >"$tmp/refusal.log" 2>&1; then
        echo "Duplicate metric anchors require explicit legacy compatibility" >&2
        exit 1
    fi
    grep -E 'anchors must be unique|must have unique anchors' "$tmp/refusal.log" >/dev/null
    test ! -e "$tmp/refused"
fi
printf '%s\n' "Exact full generated OTel footnotes tree and note wire parity (native CLI checked: ${native:+yes})."
