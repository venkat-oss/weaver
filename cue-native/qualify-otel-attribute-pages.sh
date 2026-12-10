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
oracle=$(realpath "$1")
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$oracle" archive "$pin" templates/docs/markdown >"$tmp/fixtures.tar"
tar -xf "$tmp/fixtures.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/attributes"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
)
diff -ru "$fixture/expected" "$tmp/stock"

# Split one known, typed annotation into document presentation metadata.
# Preserve the entire authored registry minus that annotation in the importer,
# reject other annotations, and check the fallback against canonical member IDs.
cat >"$tmp/adapter.cue" <<'CUE'
package input

authored: {
    file_format: "definition/2"
    attributes: [...{key: string, annotations?: close({enum_fallback: string & !=""}), ...}]
    ...
}
normalized: {
    for field, value in authored if field != "attributes" {(field): value}
    attributes: [for attr in authored.attributes {
        for field, value in attr if field != "annotations" {(field): value}
    }]
}
options: {
    otelAttributeMarkdown: enumFallback: {
        for attr in authored.attributes if attr.annotations != _|_ {
            (attr.key): attr.annotations.enum_fallback
        }
    }
}
CUE
"$cue" vet -c "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored:
"$cue" export "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored: -e normalized >"$tmp/normalized.json"
"$cue" export "$tmp/adapter.cue" "$fixture/registry/model.yaml" -l authored: -e options >"$tmp/options.json"
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/normalized.json" -l source: -e registry >"$tmp/authored.json"
"$cue" import -p registry -l registry: "$tmp/authored.json" -o "$tmp/authored.cue"
"$cue" import -p registry "$tmp/options.json" -o "$tmp/options.cue"

project() {
    "$cue" export "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue" \
        "$module/registry-markdown.cue" "$module/markdown-links.cue" "$module/otel-span-markdown.cue" \
        "$module/otel-entity-markdown.cue" "$module/otel-attribute-pages.cue" "$tmp/authored.cue" \
        "$@" -e otelAttributePages
}
project "$tmp/options.cue" >"$tmp/projected.json"
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys
root = Path(sys.argv[1])
pages = json.loads((root / "projected.json").read_bytes())
assert set(pages) == {"index", "namespaces"} and set(pages["namespaces"]) == {"myapp"}
assert set(pages["namespaces"]["myapp"]) == {"readme"}
(root / "direct" / "myapp").mkdir(parents=True)
(root / "direct" / "README.md").write_bytes(pages["index"].encode())
(root / "direct" / "myapp" / "README.md").write_bytes(pages["namespaces"]["myapp"]["readme"].encode())
PY
diff -ru "$tmp/stock" "$tmp/direct"

cat >"$tmp/invalid.cue" <<'CUE'
package registry
otelAttributeMarkdown: enumFallback: "myapp.task.error.type": "not_a_member"
CUE
if project "$tmp/invalid.cue" >"$tmp/invalid.json" 2>"$tmp/invalid.log"; then
    echo 'Unexpected success with unknown enum fallback' >&2
    exit 1
fi
grep -F 'unknown enum fallback member' "$tmp/invalid.log" >/dev/null
test ! -s "$tmp/invalid.json"
printf '%s\n' "Direct CUE attribute Markdown: both files match locked stock fixture $pin byte for byte."

if [ -n "$native" ]; then
    generate() {
        out=$1
        shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
            --cue-file "$tmp/authored.cue" "$@" cue-otel-attribute-markdown "$out"
    }
    generate "$tmp/native" --cue-file "$tmp/options.cue"
    diff -ru "$tmp/stock" "$tmp/native"
    if generate "$tmp/native" --cue-file "$tmp/options.cue" >"$tmp/existing.log" 2>&1; then
        echo 'Unexpected success overwriting an existing tree' >&2
        exit 1
    fi
    diff -ru "$tmp/stock" "$tmp/native"
    if generate "$tmp/refused/out" --cue-file "$tmp/invalid.cue" >"$tmp/invalid.log" 2>&1; then
        echo 'Unexpected native success with unknown enum fallback' >&2
        exit 1
    fi
    grep -F 'unknown enum fallback member' "$tmp/invalid.log" >/dev/null
    test ! -e "$tmp/refused"
    if generate "$tmp/external-option/out" --cue-file "$tmp/options.cue" --params "$fixture/params.yaml" >"$tmp/params.log" 2>&1; then
        echo 'Unexpected native success with legacy parameters' >&2
        exit 1
    fi
    grep -F 'do not accept Jinja templates, parameters' "$tmp/params.log" >/dev/null
    test ! -e "$tmp/external-option"
    printf '%s\n' 'Native CLI attribute Markdown: full stock tree, no-clobber and fail-before-create verified.'
fi
