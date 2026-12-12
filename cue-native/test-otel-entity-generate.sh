#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Entry point checks supplement the separately locked stock corpus qualifier.
set -eu
cd "$(dirname "$0")/.."
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/registry.cue" <<'CUE'
package registry
registry: {
    attributes: "app.entity.id": {type: "string", brief: "Stable ID.", stability: "stable"}
    entities: "app.job": {brief: "Background job.", stability: "stable", identity: ["app.entity.id"]}
}
CUE
generate() {
    "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
        --diagnostic-stdout=true cue-otel-entity-markdown "$@"
}
generate "$tmp/pages" --cue-file "$tmp/registry.cue"
test "$(find "$tmp/pages" -type f | wc -l)" -eq 1
page="$tmp/pages/app/entities.md"
grep -Fx '# App entities' "$page" >/dev/null
grep -Fx '**Type:** `app.job`' "$page" >/dev/null
grep -F '| Identity | [`app.entity.id`](/app/README.md#app-entity-id)' "$page" >/dev/null
cp "$page" "$tmp/original.md"
printf '%s\n' unowned >"$tmp/pages/sentinel"

refuse() {
    diagnostic=$1
    shift
    if generate "$@" >"$tmp/error.log" 2>&1; then
        echo "Unexpected native entity generation success: $*" >&2
        exit 1
    fi
    grep -F "$diagnostic" "$tmp/error.log" >/dev/null || { cat "$tmp/error.log" >&2; exit 1; }
}
refuse 'requires --cue-file' "$tmp/missing-parent/pages"
refuse 'do not accept Jinja templates' "$tmp/missing-parent/pages" \
    --cue-file "$tmp/registry.cue" --templates templates
refuse 'expected non-empty OTel entity Markdown' "$tmp/missing-parent/pages" \
    --cue-file cue-native/testdata/instruments/registry.cue
cat >"$tmp/deprecated.cue" <<'CUE'
package registry
registry: entities: "app.job": deprecated: {reason: "obsoleted", note: "No longer used."}
CUE
test ! -e "$tmp/missing-parent"
generate "$tmp/deprecated-pages" --cue-file "$tmp/registry.cue" --cue-file "$tmp/deprecated.cue"
deprecated_page="$tmp/deprecated-pages/app/entities.md"
test "$(find "$tmp/deprecated-pages" -type f | wc -l)" -eq 1
grep -Fx '| Type | Stability | Description |' "$deprecated_page" >/dev/null
grep -Fx '## Deprecated' "$deprecated_page" >/dev/null
grep -Fx '**Type:** `app.job`' "$deprecated_page" >/dev/null
grep -F 'No longer used.' "$deprecated_page" >/dev/null

if generate "$tmp/pages" --cue-file "$tmp/registry.cue" >"$tmp/error.log" 2>&1; then
    echo 'Unexpected overwrite of existing entity output' >&2
    exit 1
fi
cmp "$tmp/original.md" "$page"
test "$(cat "$tmp/pages/sentinel")" = unowned
test "$(find "$tmp/pages" -type f | wc -l)" -eq 2

printf '%s\n' 'Native entity docs: fixed output paths, unsupported inputs rejected before writes, existing output untouched.'
