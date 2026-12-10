#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Locked qualification for an entity namespace page, not whole-registry docs.
set -eu
native=
if [ "${1:-}" = "--native" ]; then
    native=$(realpath "${WEAVER_CLI:-$(dirname "$0")/../target/debug/weaver}")
    shift
fi
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver $0 [--native] WEAVER_PACKAGES_CHECKOUT" >&2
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
fixtures="$tmp/templates/docs/markdown/tests"
fixture="$fixtures/entities"
stock_pages() (
    cd "$1"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry \
        --params params.yaml --templates "$tmp/templates" docs/markdown "$2"
)
stock_pages "$fixture" "$tmp/stock-pages"
diff -r "$fixture/expected" "$tmp/stock-pages"

# Weaver hardcodes Required for identity rows. The current CUE importer
# cannot preserve explicitly authored identity requirement metadata, so this
# fixture adapter permits ONLY literal required with no other identity fields.
# This is projection parity, not lossless import parity for this fixture.
cat >"$tmp/scope.cue" <<'CUE'
package scoped
authored: _
normalized: {
    for key, value in authored if key != "entities" {(key): value}
    entities: [for entity in authored.entities {
        for key, value in entity if key != "identity" {(key): value}
        identity: [for use in entity.identity {
            let checked = use & close({ref: string, requirement_level: "required"})
            ref: checked.ref
            if checked == _|_ {ref: error("expected explicit required on an identity with only ref")}
        }]
    }]
}
CUE
mkdir -p "$tmp/scoped/registry"
cp "$fixture/params.yaml" "$tmp/scoped/"
"$cue_bin" export "$tmp/scope.cue" "$fixture/registry/model.yaml" -l authored: -e normalized \
    >"$tmp/scoped/registry/model.json"
# Stock accepts JSON definitions via .yaml and must render the same page.
mv "$tmp/scoped/registry/model.json" "$tmp/scoped/registry/model.yaml"
stock_pages "$tmp/scoped" "$tmp/scoped-stock-pages"
cmp "$tmp/stock-pages/myapp/entities.md" "$tmp/scoped-stock-pages/myapp/entities.md"
"$cue_bin" export "$module/registry.cue" "$module/import-v2.cue" \
    "$tmp/scoped/registry/model.yaml" -l source: -e registry >"$tmp/registry.json"
"$cue_bin" import -p registry -l registry: "$tmp/registry.json" -o "$tmp/registry.cue"

render() {
    "$cue_bin" export "$module/registry.cue" "$module/materialized.cue" \
        "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-entity-markdown.cue" \
        "$tmp/registry.cue" "$@" -e otelEntityPages
}
render >"$tmp/entities.json"
python3 - "$tmp/entities.json" "$tmp/stock-pages/myapp/entities.md" <<'PY'
import json
import sys
from pathlib import Path

pages = json.loads(Path(sys.argv[1]).read_bytes())
assert set(pages) == {"myapp"}
assert pages["myapp"].encode() == Path(sys.argv[2]).read_bytes()
PY

# Separate the authored example order from the sorted member-table order.
python3 - "$tmp/scoped/registry/model.yaml" <<'PYCODE'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
fixture = json.loads(path.read_bytes())
enum, = [attr for attr in fixture["attributes"] if attr["key"] == "myapp.service.tier"]
enum["type"]["members"].reverse()
path.write_text(json.dumps(fixture))
PYCODE
stock_pages "$tmp/scoped" "$tmp/reversed-stock-pages"
"$cue_bin" export "$module/registry.cue" "$module/import-v2.cue" \
    "$tmp/scoped/registry/model.yaml" -l source: -e registry >"$tmp/reversed.json"
mv "$tmp/registry.cue" "$tmp/standard.cue"
"$cue_bin" import -p registry -l registry: "$tmp/reversed.json" -o "$tmp/registry.cue"
render >"$tmp/reversed-pages.json"
python3 - "$tmp/reversed-pages.json" "$tmp/reversed-stock-pages/myapp/entities.md" <<'PYCODE'
import json
import sys
from pathlib import Path

text = json.loads(Path(sys.argv[1]).read_bytes())["myapp"]
assert text.encode() == Path(sys.argv[2]).read_bytes()
assert "`pro`; `free` [(see more)]" in text
assert text.index("| `free` | Free tier.") < text.index("| `pro` | Pro tier.")
PYCODE
mv "$tmp/standard.cue" "$tmp/registry.cue"

# A second canonical authoring constraint introduces a still-unqualified
# string enum explicit example. It must not silently approximate the page.
cat >"$tmp/unsupported.cue" <<'CUE'
package registry
registry: attributes: "myapp.service.tier": examples: ["free"]
CUE
if render "$tmp/unsupported.cue" >"$tmp/refused.json" 2>"$tmp/refused.log"; then
    echo "Unexpectedly rendered an unqualified entity enum" >&2
    exit 1
fi
grep -F 'explicit examples and deprecation are unqualified' "$tmp/refused.log" >/dev/null
test ! -s "$tmp/refused.json"

if [ -n "$native" ]; then
    "$native" --quiet registry generate --v2 --skip-policies \
        --cue-file "$tmp/registry.cue" cue-otel-entity-markdown "$tmp/native-pages"
    test "$(find "$tmp/native-pages" -type f | wc -l)" -eq 1
    cmp "$tmp/stock-pages/myapp/entities.md" "$tmp/native-pages/myapp/entities.md"
    if "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
        --cue-file "$tmp/registry.cue" --cue-file "$tmp/unsupported.cue" \
        cue-otel-entity-markdown "$tmp/native-refused" >"$tmp/native-refused.log" 2>&1; then
        echo "Native CLI unexpectedly rendered an unqualified entity enum" >&2
        exit 1
    fi
    grep -Fq 'explicit examples and deprecation are unqualified' "$tmp/native-refused.log" ||
        { cat "$tmp/native-refused.log" >&2; exit 1; }
    test ! -e "$tmp/native-refused"
    printf '%s\n' 'Native entity pages CLI: stock byte parity and refusal before writing output.'
fi

printf '%s\n' "CUE entity namespace page: exact active/deprecated stock page, explicit normalization boundary, and refusal of unsupported enum shape ($pin)."
