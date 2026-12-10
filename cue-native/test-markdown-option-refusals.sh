#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# The CUE targets never silently ignore requests to use a legacy template.
set -eu
cd "$(dirname "$0")/.."
native=${WEAVER_CLI:-target/debug/weaver}
registry=cue-native/testdata/instruments/registry.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/updates"
printf '%s\n' '<!-- semconv registry.metrics.app.completed -->' 'stale content' \
    '<!-- endsemconv -->' >"$tmp/updates/page.md"
cp "$tmp/updates/page.md" "$tmp/original.md"
printf '%s\n' 'custom: example' >"$tmp/params.yaml"
printf '%s\n' '[template]' 'acronyms = ["SDK"]' >"$tmp/legacy.toml"

refuse() {
    diagnostic=$1
    shift
    if "$native" --quiet "$@" --diagnostic-format json --diagnostic-stdout >"$tmp/diag" 2>&1; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
    grep -F "$diagnostic" "$tmp/diag" >/dev/null || { cat "$tmp/diag" >&2; exit 1; }
    test ! -e "$tmp/uncreated"
    cmp "$tmp/updates/page.md" "$tmp/original.md"
    test "$(find "$tmp/updates" -mindepth 1 | wc -l)" -eq 1
}
refuse_generate() {
    refuse 'CUE Markdown targets do not accept Jinja templates' registry generate \
        cue-metric-markdown "$tmp/uncreated/pages" --v2 --skip-policies --cue-file "$registry" "$@"
}
refuse_update() {
    refuse 'CUE snippets do not support legacy templates' registry update-markdown \
        --target cue-metric-markdown --cue-file "$registry" --v2 "$tmp/updates" "$@"
}

# Even the literal legacy default is an explicit template-directory request.
refuse_generate --templates templates
refuse_generate --templates "$tmp/custom"
refuse_generate --template-config "$tmp/params.yaml"
refuse_generate --params "$tmp/params.yaml"
refuse_generate -D custom=example
refuse_generate --future
refuse_update --templates templates
refuse_update --templates "$tmp/custom"
refuse_update --params "$tmp/params.yaml"
refuse_update -D custom=example
refuse_update --attribute-registry-base-url https://example.invalid/attributes
refuse 'CUE Markdown targets do not accept Jinja templates' --config "$tmp/legacy.toml" \
    registry generate cue-metric-markdown "$tmp/uncreated/pages" --v2 --skip-policies --cue-file "$registry"
refuse 'CUE snippets do not support legacy templates' --config "$tmp/legacy.toml" \
    registry update-markdown --target cue-metric-markdown --cue-file "$registry" --v2 "$tmp/updates"

# Without a legacy knob, the same registry/paths are accepted and used.
"$native" --quiet registry generate cue-metric-markdown "$tmp/uncreated/pages" \
    --v2 --skip-policies --cue-file "$registry"
test -s "$tmp/uncreated/pages/metrics/app.md"
"$native" --quiet registry update-markdown --target cue-metric-markdown \
    --cue-file "$registry" --v2 "$tmp/updates"
grep -F -- '- `app.completed` - Completed requests.' "$tmp/updates/page.md" >/dev/null
"$native" --quiet registry update-markdown --target cue-metric-markdown \
    --cue-file "$registry" --v2 --dry-run "$tmp/updates"

printf '%s\n' 'Native Markdown: explicit legacy template options and configuration are refused before side effects.'
