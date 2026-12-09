#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
registry=cue-native/testdata/instruments/registry.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/registry" "$tmp/stock" "$tmp/native" "$tmp/templates/markdown"
cp cue-native/testdata/instruments/model.yaml "$tmp/registry/"
cat >"$tmp/templates/markdown/snippet.md.j2" <<'JINJA'
- `{{group.name}}` - {{group.brief}}
JINJA
cat >"$tmp/stock/page.md" <<'MD'
# Metric notes

<!-- semconv registry.metrics.app.completed -->
old body
<!-- endsemconv -->

A sentence outside the markers.

<!-- semconv registry.metrics.app.duration -->
old body
<!-- endsemconv -->

## Keep this heading
MD
cp "$tmp/stock/page.md" "$tmp/native/"
cp "$tmp/stock/page.md" "$tmp/original.md"
cat >"$tmp/stock.toml" <<TOML
[update-markdown]
markdown_dir = "$tmp/stock"
TOML
cat >"$tmp/native.toml" <<TOML
[update-markdown]
markdown_dir = "$tmp/native"
TOML
update() {
    "$native" --quiet --config "$tmp/native.toml" registry update-markdown \
        --v2 --target cue-metric-markdown --cue-file "$registry" --diagnostic-format json --diagnostic-stdout "$@"
}
if update --dry-run >"$tmp/dry.log" 2>&1; then
    echo 'Stale Markdown passed dry run' >&2
    exit 1
fi
grep -Fi 'differences in dry-run' "$tmp/dry.log" >/dev/null
cmp "$tmp/native/page.md" "$tmp/original.md"
"$stock" --quiet --config "$tmp/stock.toml" registry update-markdown \
    --v2 -r "$tmp/registry" --templates "$tmp/templates" --target markdown
update
cmp "$tmp/stock/page.md" "$tmp/native/page.md"
update --dry-run
touch -t 200101010000 "$tmp/native/page.md"
touch -t 200101010000 "$tmp/mtime"
update
test ! "$tmp/native/page.md" -nt "$tmp/mtime"

"$native" --quiet registry generate cue-metric-markdown "$tmp/full" --v2 --skip-policies --cue-file "$registry"
grep -F -- '- `app.completed` - Completed requests.' "$tmp/native/page.md" >"$tmp/snippet"
grep -F -- '- `app.completed` - Completed requests.' "$tmp/full/metrics/app.md" >"$tmp/page"
cmp "$tmp/snippet" "$tmp/page"

# Refuse malformed/unsupported markers before overwriting any file.
for kind in unclosed nested unsupported unknown; do
    cp "$tmp/original.md" "$tmp/native/page.md"
    case $kind in
      # Delete only the last closer; the handwritten tail must survive.
      unclosed) sed '/<!-- endsemconv -->/{x;/seen/{x;d;};s/.*/seen/;x;}' "$tmp/original.md" ;;
      nested) printf '%s\n' '<!-- semconv registry.metrics.app.completed -->' '<!-- semconv registry.metrics.app.duration -->' '<!-- endsemconv -->' ;;
      unsupported) printf '%s\n' '<!-- weaver .registry.metrics -->' '<!-- endweaver -->' ;;
      unknown) printf '%s\n' '<!-- semconv registry.metrics.app.unknown -->' '<!-- endsemconv -->' ;;
    esac >"$tmp/native/z-bad.md"
    cp "$tmp/native/z-bad.md" "$tmp/bad-original"
    if update >"$tmp/error.log" 2>&1; then
        echo "Unexpectedly accepted $kind markers" >&2
        exit 1
    fi
    grep -F 'z-bad.md' "$tmp/error.log" >/dev/null
    if [ "$kind" = unclosed ]; then
        grep -F 'endsemconv --' "$tmp/error.log" >/dev/null
        if update --dry-run >"$tmp/error.log" 2>&1; then
            echo 'Dry run accepted an unclosed snippet' >&2
            exit 1
        fi
        grep -F 'endsemconv --' "$tmp/error.log" >/dev/null
    fi
    cmp "$tmp/native/page.md" "$tmp/original.md"
    cmp "$tmp/native/z-bad.md" "$tmp/bad-original"
done
rm "$tmp/native/z-bad.md"
printf 'before\r\n<!-- semconv registry.metrics.app.completed -->\r\nold\r\n<!-- endsemconv -->\r\nafter' >"$tmp/native/crlf.md"
printf 'before\r\n<!-- semconv registry.metrics.app.completed -->\r\n- `app.completed` - Completed requests.\r\n<!-- endsemconv -->\r\nafter' >"$tmp/crlf-expected.md"
update
cmp "$tmp/native/crlf.md" "$tmp/crlf-expected.md"
printf '%s\n' 'CUE exact metric snippets: stock output parity, shared generation, no-change rerun, and fail-before-edit validation.'
