#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Isolated selectors from the pinned stock package, not arbitrary JQ.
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
for name in entities footnotes snippets; do
    fixture="$fixtures/$name"
    case "$name" in
        entities) ids='myapp.service myapp.legacy.service myapp.worker' ;;
        footnotes) ids='myapp.job.run' ;;
        snippets) ids='myapp.service myapp.legacy.service' ;;
    esac
    mkdir -p "$tmp/$name/stock" "$tmp/$name/native"
    for id in $ids; do
        printf '%s\n\n' 'Prefix that must not change.' >"$tmp/$name/stock/$id.md"
        printf '%s\n' "<!-- weaver .registry.entities[] | select(.type == \"$id\") -->" 'old body' '<!-- endweaver -->' >>"$tmp/$name/stock/$id.md"
        printf '\n%s\n' 'Suffix that must not change.' >>"$tmp/$name/stock/$id.md"
    done
    cp "$tmp/$name/stock/"*.md "$tmp/$name/native/"
    (
        cd "$fixture"
        "$stock" --quiet registry update-markdown --v2 -r registry --params params.yaml \
            --templates "$tmp/templates" --target docs/markdown "$tmp/$name/stock"
    )
    input="$fixture/registry/model.yaml"
    if [ "$name" = entities ] || [ "$name" = snippets ]; then
        # Same strictly checked, stock-ignored identity requirement adapter as
        # qualify-otel-entity-pages.sh; this is not lossless import parity.
        cat >"$tmp/scope.cue" <<'CUE'
package scoped
authored: _
restrict: bool
normalized: {
    file_format: authored.file_format
    attributes: [for attr in authored.attributes if !restrict || attr.key == "myapp.session.id" || attr.key == "myapp.session.identifier" {attr}]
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
        input="$tmp/$name/model.yaml"
        restrict=false
        if [ "$name" = snippets ]; then restrict=true; fi
        printf 'package scoped\nrestrict: %s\n' "$restrict" >"$tmp/options.cue"
        "$cue_bin" export "$tmp/scope.cue" "$tmp/options.cue" "$fixture/registry/model.yaml" -l authored: -e normalized >"$input"
    elif [ "$name" = footnotes ]; then
        # The locked mixed-signal fixture has unrelated metric requirements
        # outside the importer. Admit only the original entity declarations
        # and their original attributes; compare against the untouched stock.
        cat >"$tmp/entity-only.cue" <<'CUE'
package scoped
authored: _
normalized: {
    file_format: authored.file_format
    entities: authored.entities
    attributes: authored.attributes
}
CUE
        input="$tmp/$name/model.yaml"
        "$cue_bin" export "$tmp/entity-only.cue" "$fixture/registry/model.yaml" -l authored: -e normalized >"$input"
    fi
    "$cue_bin" export "$module/registry.cue" "$module/import-v2.cue" "$input" -l source: -e registry >"$tmp/$name/model.json"
    "$cue_bin" import -p registry -l registry: "$tmp/$name/model.json" -o "$tmp/$name/model.cue"
    render() {
        "$cue_bin" export "$module/registry.cue" "$module/materialized.cue" \
            "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
            "$module/otel-span-markdown.cue" "$module/otel-entity-markdown.cue" "$module/otel-entity-snippets.cue" \
            "$tmp/$name/model.cue" "$@" -e otelEntitySnippets
    }
    render >"$tmp/$name/snippets.json"
    python3 - "$tmp/$name" $ids <<'PY'
import difflib
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
snippets = json.loads((root / "snippets.json").read_bytes())
for key in sys.argv[2:]:
    original = (root / "native" / f"{key}.md").read_bytes()
    actual = original.replace(b"old body\n", snippets[key].encode())
    expected = (root / "stock" / f"{key}.md").read_bytes()
    if actual != expected:
        sys.stderr.buffer.writelines(difflib.diff_bytes(difflib.unified_diff, expected.splitlines(True), actual.splitlines(True), b"stock", b"CUE"))
        sys.exit(f"entity snippet differs: {key}")
PY
done
name=entities
cat >"$tmp/unsupported.cue" <<'CUE'
package registry
registry: attributes: "myapp.service.tier": examples: ["free"]
CUE
if render "$tmp/unsupported.cue" >"$tmp/refused.json" 2>"$tmp/refused.log"; then
    echo 'Unexpectedly rendered unqualified entity snippets' >&2
    exit 1
fi
grep -F 'explicit examples and deprecation are unqualified' "$tmp/refused.log" >/dev/null
test ! -s "$tmp/refused.json"
printf '%s\n' "CUE entity snippets: exact locked stock bodies with stable, renamed, obsoleted, enum, and footnote cases ($pin)."

if [ -n "$native" ]; then
    update() {
        "$native" --quiet registry update-markdown --v2 --target cue-otel-entity-markdown \
            --cue-file "$tmp/$name/model.cue" "$@" "$tmp/$name/native"
    }
    for name in entities footnotes snippets; do
        cp -R "$tmp/$name/native" "$tmp/$name/original"
        if update --dry-run >"$tmp/dry.log" 2>&1; then
            echo "Unexpected success from stale entity snippets: $name" >&2
            exit 1
        fi
        grep -Fi 'differences in dry-run' "$tmp/dry.log" >/dev/null
        diff -ru "$tmp/$name/original" "$tmp/$name/native"
        update
        diff -ru "$tmp/$name/stock" "$tmp/$name/native"
        update --dry-run
    done
    name=entities
    sample="$tmp/$name/native/myapp.service.md"
    touch -t 200101010000 "$sample" "$tmp/mtime"
    update
    test ! "$sample" -nt "$tmp/mtime"
    # An otherwise valid file sorts before malformed files. No refusal may
    # update that first file or alter the invalid input.
    cp "$tmp/$name/original/myapp.service.md" "$sample"
    for invalid in unknown query custom mismatched nested unclosed; do
        case "$invalid" in
            unknown) printf '%s\n' '<!-- weaver .registry.entities[] | select(.type == "myapp.unknown") -->' old '<!-- endweaver -->' ;;
            query) printf '%s\n' '<!-- weaver .registry.entities[] -->' old '<!-- endweaver -->' ;;
            custom) printf '%s\n' '<!-- weaver template:custom.md.j2 .registry.entities[] | select(.type == "myapp.service") -->' old '<!-- endweaver -->' ;;
            mismatched) printf '%s\n' '<!-- weaver .registry.entities[] | select(.type == "myapp.service") -->' old '<!-- endsemconv -->' ;;
            nested) printf '%s\n' '<!-- weaver .registry.entities[] | select(.type == "myapp.service") -->' '<!-- weaver .registry.entities[] | select(.type == "myapp.service") -->' '<!-- endweaver -->' ;;
            unclosed) printf '%s\n' '<!-- weaver .registry.entities[] | select(.type == "myapp.service") -->' old ;;
        esac >"$tmp/$name/native/z-invalid.md"
        cp "$tmp/$name/native/z-invalid.md" "$tmp/bad.md"
        if update --diagnostic-format json >"$tmp/invalid.log" 2>&1; then
            echo "Unexpected success with $invalid entity marker" >&2
            exit 1
        fi
        grep -F 'z-invalid.md' "$tmp/invalid.log" >/dev/null
        cmp "$tmp/$name/original/myapp.service.md" "$sample"
        cmp "$tmp/bad.md" "$tmp/$name/native/z-invalid.md"
    done
    rm "$tmp/$name/native/z-invalid.md"
    if update --diagnostic-format json --cue-file "$tmp/unsupported.cue" >"$tmp/invalid.log" 2>&1; then
        echo 'Unexpected success with unsupported entity enum' >&2
        exit 1
    fi
    grep -F 'explicit examples and deprecation are unqualified' "$tmp/invalid.log" >/dev/null
    cmp "$tmp/$name/original/myapp.service.md" "$sample"
    printf '%s\n' 'Native entity snippets CLI: exact stock bytes, stale and up-to-date dry-run, no-op, and fail-before-edit guards.'
fi
