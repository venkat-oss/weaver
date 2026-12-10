#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# End-to-end CUE generation and snippet replacement for a stock package.
set -eu
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver WEAVER_CLI=/path/to/native-weaver $0 WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(dirname "$module")
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
native=$(realpath "${WEAVER_CLI:-$root/target/debug/weaver}")
cue_bin=$(realpath "$(command -v "${CUE:-cue}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$1" archive "$pin" templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/cross-registry"
cp -R "$fixture/markdown" "$tmp/stock-snippets"
cp -R "$fixture/markdown" "$tmp/native-snippets"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry \
        --params params.yaml --templates "$tmp/templates" docs/markdown "$tmp/stock-pages"
    "$stock" --quiet registry update-markdown --v2 -r registry \
        --params params.yaml --templates "$tmp/templates" --target docs/markdown "$tmp/stock-snippets"
)
diff -ru "$fixture/expected" "$tmp/stock-pages"
diff -ru "$fixture/expected-markdown" "$tmp/stock-snippets"
cd "$tmp"
"$stock" --quiet registry package --v2 --skip-policies -r "$fixture/_upstream" \
    --resolved-registry-uri resolved.yaml -o upstream
"$module/read-provider.sh" upstream server.address >provider.cue
cat >links.cue <<'CUE'
package registry
registry: attribute_dependency: "https://example.com/schemas/arbitrary-upstream/1.0.0"
markdownLinks: upstream: "https://example.com/schemas/arbitrary-upstream/1.0.0": "https://upstream.example/docs/attributes/{namespace}.md"
CUE
"$cue_bin" export "$module/registry.cue" "$module/import-v2.cue" provider.cue links.cue \
    "$fixture/registry/registry.yaml" -l source: -e registry >authored.json
"$cue_bin" import -p registry -l registry: authored.json -o authored.cue

generate() {
    output=$1
    shift
    "$native" --quiet registry generate cue-otel-span-markdown "$output" --v2 --skip-policies \
        --cue-file authored.cue --cue-file provider.cue --cue-file links.cue "$@"
}
generate "$tmp/native-pages"
diff -ru "$tmp/stock-pages" "$tmp/native-pages"
if generate "$tmp/native-pages" >reuse.log 2>&1; then
    echo 'Unexpected replacement of an existing output tree' >&2
    exit 1
fi
diff -ru "$tmp/stock-pages" "$tmp/native-pages"
cat >unsupported.cue <<'CUE'
package registry
registry: attributes: "myapp.session.id": deprecated: {reason: "obsoleted", note: "No longer emitted."}
CUE
if generate "$tmp/refused-pages" --cue-file unsupported.cue >error.log 2>&1; then
    echo 'Unexpected omission of an unsupported deprecated attribute' >&2
    exit 1
fi
test ! -e "$tmp/refused-pages"

update() {
    "$native" --quiet registry update-markdown --v2 --target cue-otel-span-markdown \
        --cue-file authored.cue --cue-file provider.cue --cue-file links.cue "$@" "$tmp/native-snippets"
}
if update --dry-run >dry.log 2>&1; then
    echo 'Unexpected success from a stale snippet dry run' >&2
    exit 1
fi
grep -Fi 'differences in dry-run' dry.log >/dev/null
diff -ru "$fixture/markdown" "$tmp/native-snippets"
update
diff -ru "$tmp/stock-snippets" "$tmp/native-snippets"
update --dry-run
touch -t 200101010000 "$tmp/native-snippets/myapp-spans.md" mtime
update
test ! "$tmp/native-snippets/myapp-spans.md" -nt mtime

# Stage a valid stale page first and an invalid directive second. Every refusal
# must happen before replacing any file in this update.
cp "$fixture/markdown/myapp-spans.md" "$tmp/native-snippets/myapp-spans.md"
for invalid in query unknown nesting mismatch unclosed template; do
    case "$invalid" in
        query) printf '%s\n' '<!-- weaver .registry.spans[] -->' 'old' '<!-- endweaver -->' ;;
        unknown) printf '%s\n' '<!-- weaver .registry.spans[] | select(.type == "myapp.unknown") -->' 'old' '<!-- endweaver -->' ;;
        nesting) printf '%s\n' '<!-- weaver .registry.spans[] | select(.type == "myapp.request") -->' '<!-- weaver .registry.spans[] | select(.type == "myapp.request") -->' '<!-- endweaver -->' ;;
        mismatch) printf '%s\n' '<!-- weaver .registry.spans[] | select(.type == "myapp.request") -->' 'old' '<!-- endsemconv -->' ;;
        unclosed) printf '%s\n' '<!-- weaver .registry.spans[] | select(.type == "myapp.request") -->' 'old' ;;
        template) printf '%s\n' '<!-- weaver template:custom.md.j2 .registry.spans[] | select(.type == "myapp.request") -->' 'old' '<!-- endweaver -->' ;;
    esac >"$tmp/native-snippets/z-invalid.md"
    cp "$tmp/native-snippets/z-invalid.md" "$tmp/original-invalid.md"
    if update >error.log 2>&1; then
        echo "Unexpected success with an invalid $invalid directive" >&2
        exit 1
    fi
    grep -F 'z-invalid.md' error.log >/dev/null
    cmp "$fixture/markdown/myapp-spans.md" "$tmp/native-snippets/myapp-spans.md"
    cmp "$tmp/original-invalid.md" "$tmp/native-snippets/z-invalid.md"
done
printf '%s\n' "CUE package-compatible span pages and snippet: locked stock bytes ($pin), no-change rerun, and fail-before-edit guards."
