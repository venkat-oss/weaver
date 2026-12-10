#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Qualify a scoped event page and exact snippet against stock package templates.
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
cat >"$tmp/unsupported.cue" <<'CUE'
package registry
registry: events: "myapp.unsupported": {
    stability: "development"
    brief: "An event with an unqualified deprecation shape."
    deprecated: {reason: "uncategorized", note: "A note with | remains outside this renderer's scope."}
}
CUE
projection export stock "$tmp/unsupported.cue" -e otelEventSnippets >"$tmp/unsupported-snippets.json"
projection export stock "$tmp/unsupported.cue" -e otelEventPages >"$tmp/unsupported-pages.json"
cmp "$tmp/unsupported-pages.json" "$tmp/stock-native-pages.json"
cmp "$tmp/unsupported-snippets.json" "$tmp/stock-native-snippets.json"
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
    assert set(snippets) == ({event, "myapp.session.ended"} if scenario == "stock" else {event})
    expected = (root / f"{scenario}-snippets" / source).read_bytes()
    marker = f'<!-- weaver .registry.events[] | select(.name == "{event}") -->\n'.encode()
    assert expected.count(marker) == 1
    body = expected.split(marker, 1)[1].split(b"<!-- endweaver -->", 1)[0]
    assert snippets[event].encode() == body

deprecated = (root / "deprecated/page.md").read_bytes()
marker = b'<!-- weaver .registry.events[] | select(.name == "myapp.session.ended") -->\n'
dep_body = deprecated.split(marker, 1)[1].split(b"<!-- endweaver -->", 1)[0]
assert json.loads((root / "stock-native-snippets.json").read_bytes())["myapp.session.ended"].encode() == dep_body

assert json.loads((root / "reason.json").read_bytes()) == "obsoleted"
PYTHON
printf '%s\n' "CUE active event docs: exact stock generated events.md and named snippets ($pin); empty-attribute and deprecation boundaries verified."


# Optional native CLI acceptance reuses the exact pinned stock fixture above.
if [ -n "$native" ]; then
    extract_marker() {
        awk -v marker="$2" '$0 == marker {emit=1}; emit {print};
            emit && /^<!-- endweaver -->$/ {exit}' "$1"
    }
    for scenario in stock bare; do
        case "$scenario" in
            stock) event=myapp.session.started; page=myapp.md ;;
            bare) event=myapp.bare; page=page.md ;;
        esac
        marker="<!-- weaver .registry.events[] | select(.name == \"$event\") -->"
        output="$tmp/$scenario-cli-pages"
        "$native" --quiet registry generate --v2 --skip-policies \
            --cue-file "$tmp/$scenario.cue" cue-otel-event-markdown "$output"
        test "$(find "$output" -type f | wc -l)" -eq 1
        cmp "$output/myapp/events.md" "$tmp/$scenario-pages/myapp/events.md"
        if "$native" --quiet registry generate --v2 --skip-policies \
            --cue-file "$tmp/$scenario.cue" cue-otel-event-markdown "$output" >"$tmp/error.log" 2>&1; then
            echo "Existing output directory was not refused" >&2
            exit 1
        fi

        update="$tmp/$scenario-cli-update"
        mkdir "$update"
        printf 'Leading bytes.\n%s\nstale snippet\n<!-- endweaver -->\nTrailing bytes.\n' "$marker" >"$update/page.md"
        cp "$update/page.md" "$tmp/stale.md"
        {
            printf 'Leading bytes.\n'
            extract_marker "$tmp/$scenario-snippets/$page" "$marker"
            printf 'Trailing bytes.\n'
        } >"$tmp/expected.md"
        if "$native" --quiet registry update-markdown --v2 --dry-run \
            --cue-file "$tmp/$scenario.cue" --target cue-otel-event-markdown "$update" >"$tmp/error.log" 2>&1; then
            echo "Stale event snippet dry-run was not refused" >&2
            exit 1
        fi
        cmp "$update/page.md" "$tmp/stale.md"
        "$native" --quiet registry update-markdown --v2 \
            --cue-file "$tmp/$scenario.cue" --target cue-otel-event-markdown "$update"
        cmp "$update/page.md" "$tmp/expected.md"
        "$native" --quiet registry update-markdown --v2 --dry-run \
            --cue-file "$tmp/$scenario.cue" --target cue-otel-event-markdown "$update"
    done

    dep_update="$tmp/dep-cli-update"
    mkdir "$dep_update"
    printf '%s\n' '<!-- weaver .registry.events[] | select(.name == "myapp.session.ended") -->' \
        'stale' '<!-- endweaver -->' >"$dep_update/page.md"
    "$native" --quiet registry update-markdown --v2 --cue-file "$tmp/stock.cue" \
        --target cue-otel-event-markdown "$dep_update"
    cmp "$dep_update/page.md" "$tmp/deprecated/page.md"

    # Valid preceding files must remain unchanged on any refusal.
    update="$tmp/negative-cli-update"
    mkdir "$update"
    printf '%s\nstale\n<!-- endweaver -->\n' \
        '<!-- weaver .registry.events[] | select(.name == "myapp.session.started") -->' >"$update/a.md"
    cp "$update/a.md" "$tmp/preceding.md"
    refuses() {
        printf '%s\nstale\n<!-- endweaver -->\n' "$1" >"$update/z.md"
        cp "$update/z.md" "$tmp/refused.md"
        if "$native" --quiet registry update-markdown --v2 --diagnostic-format json \
            --cue-file "$tmp/stock.cue" --cue-file "$tmp/unsupported.cue" \
            --target cue-otel-event-markdown "$update" >"$tmp/error.log" 2>&1; then
            echo "An unsupported event marker was not refused" >&2
            exit 1
        fi
        grep -F "$2" "$tmp/error.log" >/dev/null
        cmp "$update/a.md" "$tmp/preceding.md"
        cmp "$update/z.md" "$tmp/refused.md"
    }
    refuses '<!-- weaver .registry.events[] | select(.name == "myapp.unsupported") -->' 'Deprecated event snippet is not supported'
    refuses '<!-- weaver .registry.events[] | select(.name == "myapp.unknown") -->' 'Could not find'
    refuses '<!-- weaver .registry.events[] | select(.name == "myapp.session.started") | .attributes -->' 'Could not parse snippet header'
    refuses '<!-- weaver .registry.spans[] | select(.type == "myapp.session.started") -->' 'Could not parse snippet header'
    printf '%s\n' "Native event docs CLI: byte parity, exact marker refusals, and dry-run/no-edit boundaries verified."
fi
