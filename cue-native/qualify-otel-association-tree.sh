#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
native=
if [ "${1:-}" = --native ]; then
    native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
    shift
fi
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 [--native] WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$1" archive "$pin" templates/docs/markdown >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/entity-associations"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 --skip-policies -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
    "$stock" --quiet registry package --v2 --skip-policies -r _upstream \
        --resolved-registry-uri resolved.yaml -o "$tmp/provider"
    "$stock" --quiet registry package --v2 --skip-policies -r registry \
        --resolved-registry-uri resolved.yaml -o "$tmp/stock-package"
) >"$tmp/stock.log" 2>&1
diff -ru "$fixture/expected" "$tmp/stock"

"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$fixture/registry/model.yaml" \
    -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
"$cue" import -p registry -l manifest: "$fixture/registry/manifest.yaml" -o "$tmp/manifest.cue"
cat >"$tmp/pin.cue" <<'CUE'
package registry

registry: association_provider: manifest.dependencies[0].schema_url
publication: {schema_url: manifest.schema_url, stability: manifest.stability}
CUE
{
    printf 'package registry\n\n'
    "$module/read-association-provider.sh" "$tmp/provider"
} >"$tmp/provider.cue"

# Provenance comes from two actual package artifacts, not from a convenient
# same-named entity in an unrelated package or definition-shaped input.
mkdir "$tmp/wrong-package"
cp "$tmp/provider/manifest.yaml" "$tmp/wrong-package/manifest.yaml"
for mismatch in owner format; do
    case $mismatch in
        owner) sed 's|^schema_url: .*|schema_url: https://example.com/unrelated/1.0.0|' ;;
        format) sed 's|^file_format: .*|file_format: definition/2|' ;;
    esac <"$tmp/provider/resolved.yaml" >"$tmp/wrong-package/resolved.yaml"
    if "$module/read-association-provider.sh" "$tmp/wrong-package" >"$tmp/refused.cue" 2>"$tmp/refused.log"; then
        echo "The provider reader accepted an invalid $mismatch" >&2
        exit 1
    fi
    test ! -s "$tmp/refused.cue"
done

project() {
    "$cue" export "$module/registry.cue" "$module/materialized.cue" \
        "$module/metric-markdown.cue" "$module/registry-markdown.cue" "$module/markdown-links.cue" \
        "$module/otel-span-markdown.cue" "$module/otel-metric-markdown.cue" \
        "$module/otel-event-markdown.cue" "$module/otel-entity-markdown.cue" \
        "$module/otel-attribute-pages.cue" "$module/otel-signals-markdown.cue" \
        "$tmp/model.cue" "$tmp/manifest.cue" "$tmp/pin.cue" "$@"
}
project "$tmp/provider.cue" -e otelMixedPages >"$tmp/pages.json"
project "$tmp/provider.cue" -e resolvedRegistry >"$tmp/resolved.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
read = lambda name: json.loads((root / (name + ".json")).read_bytes())
pages = read("pages")
assert set(pages["namespaces"]) == {"myapp"}
out = root / "direct"
out.mkdir()
(out / "README.md").write_bytes(pages["index"].encode())
for namespace, files in pages["namespaces"].items():
    directory = out / namespace
    directory.mkdir()
    assert len(files) == 5
    for name, body in files.items():
        (directory / name).write_bytes(body.encode())
resolved = read("resolved")
owner = "https://example.com/schemas/associations-upstream/1.0.0"
external = {"type": "k8s.pod", "provenance": {"source": owner}}
assert resolved["external_entities"][owner]["k8s.pod"]["identity"][0]["key"] == "k8s.pod.uid"
assert "k8s.pod" not in resolved["entities"]
assert resolved["dependencies"]["direct"] == [owner]
assert resolved["metrics"]["myapp.request.count"]["entity_associations"][0]["all_of"][1]["one_of"][1] == external
assert resolved["spans"]["myapp.request"]["entity_associations"][-1] == external
assert resolved["events"]["myapp.started"]["entity_associations"][0]["one_of"][-1] == external
PY
diff -ru "$fixture/expected" "$tmp/direct"

if [ -n "$native" ]; then
    "$native" --quiet registry package --v2 --skip-policies --cue-file "$tmp/model.cue" \
        --cue-file "$tmp/manifest.cue" --cue-file "$tmp/pin.cue" --cue-file "$tmp/provider.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/native-package"
else
    "$module/package.sh" "$tmp/native-package" "$tmp/model.cue" "$tmp/manifest.cue" "$tmp/pin.cue" "$tmp/provider.cue"
fi
for artifact in resolved manifest; do
    "$cue" import -p registry -l actual: "$tmp/native-package/$artifact.yaml" -o "$tmp/actual.cue" -f
    "$cue" import -p registry -l expected: "$tmp/stock-package/$artifact.yaml" -o "$tmp/expected.cue" -f
    "$cue" export "$module/testdata/package/cli-parity.cue" "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done

if [ -n "$native" ]; then
    generate() {
        output=$1
        shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
            --cue-file "$tmp/model.cue" --cue-file "$tmp/manifest.cue" --cue-file "$tmp/pin.cue" \
            "$@" cue-otel-signals-markdown "$output"
    }
    generate "$tmp/generated" --cue-file "$tmp/provider.cue"
    diff -ru "$fixture/expected" "$tmp/generated"
    if generate "$tmp/generated" --cue-file "$tmp/provider.cue" >"$tmp/clobber.log" 2>&1; then
        echo "Overwriting the completed association documentation was allowed" >&2
        exit 1
    fi
    diff -ru "$fixture/expected" "$tmp/generated"
    if generate "$tmp/absent/out" >"$tmp/refused.log" 2>&1; then
        echo "Missing provider unexpectedly produced documentation" >&2
        exit 1
    fi
    test ! -e "$tmp/absent"
fi
printf '%s\n' "Exact six-file OTel association tree (owner-qualified canonical bindings, native CLI checked: ${native:+yes})."
