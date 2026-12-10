#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Qualify a scoped event page and exact snippet against stock package templates.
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
fixture="$tmp/templates/docs/markdown/tests/snippets"
stock_pages() (
    cd "$1"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry \
        --params params.yaml --templates "$tmp/templates" docs/markdown "$2"
)
stock_snippets() (
    cd "$1"
    "$stock" --quiet registry update-markdown --v2 -r registry \
        --params params.yaml --templates "$tmp/templates" --target docs/markdown "$2"
)
cp -R "$fixture/markdown" "$tmp/stock-snippets"
stock_pages "$fixture" "$tmp/stock-pages"
stock_snippets "$fixture" "$tmp/stock-snippets"
diff -r "$fixture/expected" "$tmp/stock-pages"
diff -r "$fixture/expected-markdown" "$tmp/stock-snippets"

# Deprecation is a page filter, not an absence from stock or the CUE registry.
mkdir "$tmp/deprecated"
cat >"$tmp/deprecated/page.md" <<'MD'
<!-- weaver .registry.events[] | select(.name == "myapp.session.ended") -->
<!-- endweaver -->
MD
stock_snippets "$fixture" "$tmp/deprecated"
grep -F '**Event name:** MUST be `myapp.session.ended`.' "$tmp/deprecated/page.md" >/dev/null
grep -F '**Renamed:** Renamed to `myapp.session.id`.' "$tmp/deprecated/page.md" >/dev/null

# Preserve both stock events and exactly their referenced attribute definitions.
# Other signal types and unreferenced attrs do not participate in this slice.
cat >"$tmp/extract.cue" <<'CUE'
package scoped
import "list"
original: _
needed: [for event in original.events for binding in event.attributes {binding.ref}]
scoped: {
    file_format: original.file_format
    events: original.events
    attributes: [for attr in original.attributes if list.Contains(needed, attr.key) {attr}]
}
CUE
"$cue_bin" export "$tmp/extract.cue" "$fixture/registry/model.yaml" -l original: -e scoped >"$tmp/scope.json"

# Control outside the locked corpus: an event without attributes still gets a
# generated page header, but stock snippets contain framing only.
mkdir -p "$tmp/bare/registry" "$tmp/bare-snippets"
cp "$fixture/params.yaml" "$tmp/bare/"
cat >"$tmp/bare/registry/model.yaml" <<'YAML'
file_format: definition/2
events:
  - name: myapp.bare
    stability: development
    requirement_level: opt_in
    brief: Empty event.
YAML
cat >"$tmp/bare-snippets/page.md" <<'MD'
<!-- weaver .registry.events[] | select(.name == "myapp.bare") -->
<!-- endweaver -->
MD
stock_pages "$tmp/bare" "$tmp/bare-pages"
stock_snippets "$tmp/bare" "$tmp/bare-snippets"

projection() {
    action=$1
    scenario=$2
    shift 2
    "$cue_bin" "$action" "$module/registry.cue" "$module/materialized.cue" \
        "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-event-markdown.cue" "$tmp/$scenario.cue" "$@"
}
for scenario in stock bare; do
    input="$tmp/scope.json"
    if [ "$scenario" = bare ]; then input="$tmp/bare/registry/model.yaml"; fi
    "$cue_bin" export "$module/registry.cue" "$module/import-v2.cue" "$input" \
        -l source: -e registry >"$tmp/$scenario.json"
    "$cue_bin" import -p registry -l registry: "$tmp/$scenario.json" -o "$tmp/$scenario.cue"
    projection vet "$scenario" -c
    projection export "$scenario" -e otelEventPages >"$tmp/$scenario-native-pages.json"
    projection export "$scenario" -e otelEventSnippets >"$tmp/$scenario-native-snippets.json"
done
projection export stock -e 'resolvedRegistry.events."myapp.session.ended".deprecated.reason' >"$tmp/reason.json"
python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
for scenario, event, source in (
    ("stock", "myapp.session.started", "myapp.md"),
    ("bare", "myapp.bare", "page.md"),
):
    def read_json(kind):
        return json.loads((root / f"{scenario}-native-{kind}.json").read_bytes())

    pages = read_json("pages")
    assert list(pages) == ["myapp"]
    assert pages["myapp"].encode() == (root / f"{scenario}-pages/myapp/events.md").read_bytes()

    snippets = read_json("snippets")
    assert list(snippets) == [event]
    expected = (root / f"{scenario}-snippets" / source).read_bytes()
    marker = f'<!-- weaver .registry.events[] | select(.name == "{event}") -->\n'.encode()
    assert expected.count(marker) == 1
    body = expected.split(marker, 1)[1].split(b"<!-- endweaver -->", 1)[0]
    assert snippets[event].encode() == body

assert json.loads((root / "reason.json").read_bytes()) == "obsoleted"
PYTHON
printf '%s\n' "CUE active event docs: exact stock generated events.md and named snippets ($pin); empty-attribute and deprecation boundaries verified."
