#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Compare the untouched package tree with CUE using three exact direct owners.
set -eu
native_mode=true
if [ "${1:-}" = --direct-only ]; then
    native_mode=false
    shift
fi
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 [--direct-only] WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
oracle=$(realpath "$1")
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
cue=$(realpath "$(command -v "${CUE:-cue}")")
if "$native_mode"; then
    native=$(realpath "${WEAVER_CLI:-$module/../target/debug/weaver}")
fi
test "$("$stock" --version)" = 'weaver 0.29.0'
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$oracle" archive "$pin" templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/multi-upstream"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
    for selection in a:server.address b:db.system.name c:cloud.region; do
        node=${selection%:*}
        key=${selection#*:}
        "$stock" --quiet registry package --v2 --skip-policies -r "_upstream-$node" \
            --resolved-registry-uri resolved.yaml -o "$tmp/pkg-$node"
        "$module/read-provider.sh" --multi "$tmp/pkg-$node" "$key" >"$tmp/$node.cue"
    done
) >"$tmp/stock.log" 2>&1 || { cat "$tmp/stock.log" >&2; exit 1; }
diff -ru "$fixture/expected" "$tmp/stock"

"$cue" import -p registry -l manifest: "$fixture/registry/manifest.yaml" -o "$tmp/manifest.cue"
cat >"$tmp/pins.cue" <<'CUE'
package registry

registry: attribute_dependencies: [for dep in manifest.dependencies {dep.schema_url}]
publication: {schema_url: manifest.schema_url, stability: manifest.stability}
markdownLinks: upstream: {
    "https://example.com/schemas/upstream-a/1.0.0": "https://a.example/docs/registry/attributes/{namespace}.md"
    "https://example.com/schemas/upstream-b/2.0.0": "https://b.example/reference/{namespace}/attributes/"
}
CUE
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/manifest.cue" "$tmp/pins.cue" \
    "$tmp/a.cue" "$tmp/b.cue" "$tmp/c.cue" "$fixture/registry/registry.yaml" \
    -l source: -e registry >"$tmp/registry.json"
"$cue" import -p registry -l registry: "$tmp/registry.json" -o "$tmp/registry.cue"
validate() {
    "$cue" vet -c "$module/registry.cue" "$tmp/registry.cue" "$tmp/manifest.cue" "$tmp/pins.cue" "$@"
}
validate "$tmp/c.cue" "$tmp/a.cue" "$tmp/b.cue"
"$cue" export "$module/registry.cue" "$tmp/registry.cue" "$tmp/manifest.cue" "$tmp/pins.cue" \
    "$tmp/c.cue" "$tmp/a.cue" "$tmp/b.cue" -e resolvedRegistry >"$tmp/resolved.json"
python3 - "$tmp/resolved.json" <<'PY'
import json
import sys
from pathlib import Path

doc = json.loads(Path(sys.argv[1]).read_bytes())
prefix = "https://example.com/schemas/upstream-"
owners = {
    "server.address": prefix + "a/1.0.0",
    "db.system.name": prefix + "b/2.0.0",
    "cloud.region": prefix + "c/1.0.0",
}
attrs = doc["spans"]["myapp.query"]["attributes"]
for key, owner in owners.items():
    assert attrs[key]["provenance"]["source"] == owner, (key, attrs[key])
assert "provenance" not in attrs["myapp.session.id"]
assert doc["dependencies"]["direct"] == sorted(owners.values())
assert doc["dependencies"]["closure"] == sorted(owners.values())
PY

render() {
    "$cue" export "$module/registry.cue" "$module/materialized.cue" \
        "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-span-pages.cue" \
        "$tmp/registry.cue" "$tmp/manifest.cue" "$tmp/pins.cue" "$@" -e otelSpanPages
}
render "$tmp/a.cue" "$tmp/b.cue" "$tmp/c.cue" >"$tmp/pages.json"
python3 - "$tmp" <<'PYTHON'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
pages = json.loads((root / "pages.json").read_bytes())
assert set(pages) == {"index", "namespaces"} and set(pages["namespaces"]) == {"myapp"}
assert set(pages["namespaces"]["myapp"]) == {"readme", "spans"}
out = root / "direct"
(out / "myapp").mkdir(parents=True)
(out / "README.md").write_bytes(pages["index"].encode())
(out / "myapp/README.md").write_bytes(pages["namespaces"]["myapp"]["readme"].encode())
(out / "myapp/spans.md").write_bytes(pages["namespaces"]["myapp"]["spans"].encode())
PYTHON
diff -ru "$tmp/stock" "$tmp/direct"

generate() {
    output=$1
    shift
    "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
        --cue-file "$tmp/registry.cue" --cue-file "$tmp/manifest.cue" --cue-file "$tmp/pins.cue" \
        "$@" cue-otel-span-markdown "$output"
}
if "$native_mode"; then
    generate "$tmp/native" --cue-file "$tmp/c.cue" --cue-file "$tmp/b.cue" --cue-file "$tmp/a.cue"
    diff -ru "$tmp/stock" "$tmp/native"
    if generate "$tmp/native" --cue-file "$tmp/a.cue" --cue-file "$tmp/b.cue" --cue-file "$tmp/c.cue" >"$tmp/existing.log" 2>&1; then
        echo 'Unexpected success replacing an existing tree' >&2
        exit 1
    fi
    diff -ru "$tmp/stock" "$tmp/native"

fi

# A byte-identical declaration with a wrong schema owner is still not the
# pinned provider. Using a different input order cannot hide the difference.
sed 's|upstream-a/1.0.0|upstream-wrong/1.0.0|g' "$tmp/a.cue" >"$tmp/wrong-owner.cue"
sed 's|upstream-a/1.0.0|upstream-b/2.0.0|g' "$tmp/a.cue" >"$tmp/duplicate-key.cue"
for invalid in missing wrong-owner duplicate-key; do
    case $invalid in
        missing) set -- ;;
        wrong-owner) set -- --cue-file "$tmp/wrong-owner.cue" ;;
        duplicate-key) set -- --cue-file "$tmp/a.cue" --cue-file "$tmp/duplicate-key.cue" ;;
    esac
    if "$native_mode"; then
        if generate "$tmp/refused/out" --cue-file "$tmp/b.cue" --cue-file "$tmp/c.cue" "$@" >"$tmp/$invalid.log" 2>&1; then
            echo "Unexpected success with $invalid provider data" >&2
            exit 1
        fi
        test ! -e "$tmp/refused"
    fi
    case $invalid in
        missing) set -- ;;
        wrong-owner) set -- "$tmp/wrong-owner.cue" ;;
        duplicate-key) set -- "$tmp/a.cue" "$tmp/duplicate-key.cue" ;;
    esac
    if validate "$tmp/b.cue" "$tmp/c.cue" "$@" >"$tmp/direct-$invalid.log" 2>&1; then
        echo "CUE validation admitted $invalid provider data" >&2
        exit 1
    fi
done
printf '%s\n' "Exact three-file upstream span documentation and per-binding owner provenance. Native effects tested: $native_mode."
