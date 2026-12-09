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
