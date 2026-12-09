#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Qualify the external Markdown corpus against the unmodified stock executable.
set -eu
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver $0 WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
case $("$stock" --version) in
    "weaver 0.29.0") ;;
    *) echo "This corpus oracle requires stock Weaver 0.29.0" >&2; exit 2 ;;
esac
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
native=
if [ -n "${WEAVER_CLI:-}" ]; then
    native=$(realpath "$(command -v "$WEAVER_CLI")")
fi
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$1" archive "$pin" buildscripts templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
cd "$tmp/templates/docs/markdown"
export WEAVER="$stock"
unset UPDATE_EXPECTED

# Lock the expected fixture inventory and require nonempty checked-in trees.
generation=0
snippets=0
for fixture in tests/*; do
    test -d "$fixture" || continue
    test -n "$(find "$fixture/expected" -type f -size +0c -print -quit)"
    generation=$((generation + 1))
    if [ -d "$fixture/markdown" ]; then
        test -n "$(find "$fixture/expected-markdown" -type f -size +0c -print -quit)"
        snippets=$((snippets + 1))
    fi
done
test "$generation" -eq 9
test "$snippets" -eq 4
find tests -type f -exec sha256sum {} + >"$tmp/fixture-digests"
if ! bash ../../../buildscripts/test_weaver_templates.sh >"$tmp/runner.log" 2>&1; then
    cat "$tmp/runner.log" >&2
    exit 1
fi
sha256sum -c "$tmp/fixture-digests" >/dev/null
test "$(grep -c 'PASS: .* - Template Output matches' "$tmp/runner.log")" -eq "$generation"
test "$(grep -c 'PASS: .* - Snippet Output matches' "$tmp/runner.log")" -eq "$snippets"
test "$(grep -c 'PASS: [1-9][0-9]* definition(s) render identically' "$tmp/runner.log")" -eq "$snippets"
if grep -q 'SKIPPED:' "$tmp/runner.log"; then
    cat "$tmp/runner.log" >&2
    exit 1
fi

# Re-run the actual cross-registry fixture and remove only the upstream
# mapping in a disposable copy to establish the unlinked negative control.
templates=$(realpath ../..)
(
    cd tests/cross-registry
    "$stock" --quiet registry update-markdown --dry-run --v2 -r registry \
        --params params.yaml --templates "$templates" --target docs/markdown \
        "$tmp/templates/docs/markdown/observed-output/tests/cross-registry-markdown"
)
cp -R tests/cross-registry "$tmp/unmapped"
(
    cd "$tmp/unmapped"
    sed -i '/^"https:\/\/example\.com\/schemas\/arbitrary-upstream\/1\.0\.0"/d' .weaver.toml
    "$stock" --quiet registry generate --v2 -r registry \
        --params params.yaml --templates "$templates" docs/markdown "$tmp/unmapped-output"
)

generated=observed-output/tests/cross-registry/myapp/spans.md
embedded=observed-output/tests/cross-registry-markdown/myapp-spans.md
local='[`myapp.session.id`](/myapp/README.md#myapp-session-id)'
upstream='[`server.address`](https://upstream.example/docs/attributes/server.md)'
for file in "$generated" "$embedded"; do
    grep -F "$local" "$file" >/dev/null
    grep -F "$upstream" "$file" >/dev/null
done
grep -F '<a id="myapp-session-id">`myapp.session.id`</a>' \
    observed-output/tests/cross-registry/myapp/README.md >/dev/null
negative=$tmp/unmapped-output/myapp/spans.md
grep -F "$local" "$negative" >/dev/null
grep -F '| `server.address` |' "$negative" >/dev/null
if grep -F '[`server.address`](' "$negative"; then
    echo "Unmapped attribute unexpectedly linked" >&2
    exit 1
fi
printf '%s\n' "Stock Markdown corpus $pin: $generation generation and $snippets snippet cases with full expected trees; cross-registry anchors, link fallback, and clean dry-run verified."

# Optional narrow native comparison on this same fixture. This compares link
# semantics, not the complete external templates or their filename layout.
if [ -n "$native" ]; then
    fixture=$PWD/tests/cross-registry
    (
        cd "$tmp"
        "$stock" --quiet registry package --v2 --skip-policies \
            -r "$fixture/_upstream" --resolved-registry-uri resolved.yaml -o package
        "$module/read-provider.sh" package server.address >provider.cue
        cat >links.cue <<'CUE'
package registry
registry: attribute_dependency: "https://example.com/schemas/arbitrary-upstream/1.0.0"
markdownLinks: upstream: "https://example.com/schemas/arbitrary-upstream/1.0.0": "https://upstream.example/docs/attributes/{namespace}.md"
CUE
        cue export "$module/registry.cue" "$module/import-v2.cue" \
            provider.cue links.cue "$fixture/registry/registry.yaml" -l source: \
            -e registry >authored.json
        cue import -p registry -l registry: authored.json -o authored.cue
        "$native" --quiet registry generate cue-registry-markdown native-output \
            --v2 --skip-policies --cue-file authored.cue --cue-file provider.cue --cue-file links.cue
        grep -F "$upstream" native-output/registry.md >/dev/null
        grep -F '[`myapp.session.id`](/attributes/myapp.md#myapp-session-id)' native-output/registry.md >/dev/null
        grep -F '<a id="myapp-session-id">`myapp.session.id`</a>' native-output/attributes/myapp.md >/dev/null
    )
    printf '%s\n' "Native cross-registry fixture: exact external URL and local anchor qualified; complete package-template parity remains open."
fi
