#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
native=
if [ "${1:-}" = --native ]; then
    native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
    shift
fi
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver $0 [--native] WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
oracle=$(realpath "$1")
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = 'weaver 0.29.0'
cue=${CUE:-cue}
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$oracle" archive "$pin" templates/docs/markdown >"$tmp/fixtures.tar"
tar -xf "$tmp/fixtures.tar" -C "$tmp"
fixture="$tmp/templates/docs/markdown/tests/attributes"
(
    cd "$fixture"
    "$stock" --quiet registry generate --v2 -r registry --params params.yaml \
        --templates "$tmp/templates" docs/markdown "$tmp/stock"
)
diff -ru "$fixture/expected" "$tmp/stock"

# Import the untouched authoring file. enum_fallback is definition-owned
# metadata: no YAML rewriting or synthetic presentation overlay.
"$cue" export "$module/registry.cue" "$module/import-v2.cue" "$fixture/registry/model.yaml" \
    -l source: -e registry >"$tmp/authored.json"
"$cue" import -p registry -l registry: "$tmp/authored.json" -o "$tmp/authored.cue"

# stock packaging needs a publication identity, which the docs fixture lacks.
# Copy the exact authoring file, adding only the same publication identity to
# both sides. Decode before comparing so key order is not mistaken for drift.
cp -R "$fixture/registry" "$tmp/package-input"
cat >"$tmp/package-input/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/enum-fallback/1.0.0
stability: stable
YAML
cat >"$tmp/publication.cue" <<'CUE'
package registry
publication: {schema_url: "https://example.test/enum-fallback/1.0.0", stability: "stable"}
CUE
"$stock" --quiet registry package --v2 --skip-policies -r "$tmp/package-input" \
    --resolved-registry-uri resolved.yaml -o "$tmp/stock-package" >"$tmp/stock-package.log" 2>&1
"$cue" export "$tmp/stock-package/resolved.yaml" >"$tmp/stock-wire.json"
"$cue" export "$module/registry.cue" "$module/package.cue" "$tmp/authored.cue" "$tmp/publication.cue" \
    -e publicationArtifacts.resolved >"$tmp/direct-wire.json"
assert_wire() {
    python3 - "$tmp/stock-wire.json" "$1" <<'PYWIRE'
import json
from pathlib import Path
import sys
stock, candidate = [json.loads(Path(path).read_bytes()) for path in sys.argv[1:]]
assert candidate == stock
row, = [row for row in candidate["attribute_catalog"] if row["key"] == "myapp.task.error.type"]
assert row["annotations"] == {"enum_fallback": "other"}
member, = row["type"]["members"]
assert (member["id"], member["value"]) == ("other", "_OTHER")
assert any("annotations" not in attr for attr in candidate["attribute_catalog"])
PYWIRE
}
assert_wire "$tmp/direct-wire.json"

# Stock does not treat this annotation as a package validity predicate.
# Preserve an unknown member and a scalar placement on the wire; refuse
# projecting either in this bounded renderer rather than interpreting it.
for row in unknown scalar; do
    mkdir "$tmp/$row-input"
    cp "$tmp/package-input/manifest.yaml" "$tmp/$row-input/manifest.yaml"
    case "$row" in
        unknown) sed 's/enum_fallback: other/enum_fallback: absent/' "$fixture/registry/model.yaml" ;;
        scalar) sed '/    examples: false/i\
    annotations: {enum_fallback: other}
' "$fixture/registry/model.yaml" ;;
    esac >"$tmp/$row-input/model.yaml"
    "$stock" --quiet registry package --v2 --skip-policies -r "$tmp/$row-input" \
        --resolved-registry-uri resolved.yaml -o "$tmp/$row-stock" >"$tmp/$row-package.log" 2>&1
    "$cue" export "$tmp/$row-stock/resolved.yaml" >"$tmp/$row-stock.json"
    "$cue" export "$module/registry.cue" "$module/import-v2.cue" "$tmp/$row-input/model.yaml" \
        -l source: -e registry >"$tmp/$row-import.json"
    "$cue" import -p registry -l registry: "$tmp/$row-import.json" -o "$tmp/$row.cue"
    "$cue" export "$module/registry.cue" "$module/package.cue" "$tmp/$row.cue" "$tmp/publication.cue" \
        -e publicationArtifacts.resolved >"$tmp/$row-direct.json"
    python3 - "$tmp/$row-stock.json" "$tmp/$row-direct.json" "$row" <<'PYDECORATION'
import json
from pathlib import Path
import sys
stock, candidate = [json.loads(Path(path).read_bytes()) for path in sys.argv[1:3]]
assert candidate == stock
key, member = {
    "unknown": ("myapp.task.error.type", "absent"),
    "scalar": ("myapp.task.cancelled", "other"),
}[sys.argv[3]]
row, = [row for row in candidate["attribute_catalog"] if row["key"] == key]
assert row["annotations"] == {"enum_fallback": member}
PYDECORATION
done

# A scalar definition annotation must survive a binding's typed namespace
# overlay without being iterated as a struct or changing at the use site.
cat >"$tmp/binding.cue" <<'CUE'
package registry
registry: metrics: "myapp.task.count": {
    instrument: "counter"
    unit: "{task}"
    stability: "stable"
    brief: "Count tasks."
    attributes: "myapp.task.error.type": {
        requirement_level: "required"
        annotations: code_generation: exclude: false
    }
}
CUE
"$cue" export "$module/registry.cue" "$tmp/authored.cue" "$tmp/binding.cue" \
    -e 'resolvedRegistry.metrics["myapp.task.count"].attributes["myapp.task.error.type"].annotations' >"$tmp/binding.json"
python3 - "$tmp/binding.json" <<'PYBIND'
import json
from pathlib import Path
import sys
assert json.loads(Path(sys.argv[1]).read_bytes()) == {
    "enum_fallback": "other",
    "code_generation": {"exclude": False},
}
PYBIND

docs_model="$tmp/authored.cue"
project() {
    "$cue" export "$module/registry.cue" "$module/materialized.cue" "$module/metric-markdown.cue" \
        "$module/registry-markdown.cue" "$module/markdown-links.cue" "$module/otel-span-markdown.cue" \
        "$module/otel-entity-markdown.cue" "$module/otel-attribute-pages.cue" "$docs_model" \
        "$@" -e otelAttributePages
}
project >"$tmp/projected.json"
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys
root = Path(sys.argv[1])
pages = json.loads((root / "projected.json").read_bytes())
assert set(pages) == {"index", "namespaces"} and set(pages["namespaces"]) == {"myapp"}
assert set(pages["namespaces"]["myapp"]) == {"readme"}
(root / "direct" / "myapp").mkdir(parents=True)
(root / "direct" / "README.md").write_bytes(pages["index"].encode())
(root / "direct" / "myapp" / "README.md").write_bytes(pages["namespaces"]["myapp"]["readme"].encode())
PY
diff -ru "$tmp/stock" "$tmp/direct"

cat >"$tmp/invalid.cue" <<'CUE'
package registry
otelAttributeMarkdown: enumFallback: "myapp.task.state": "not_a_member"
CUE
if project "$tmp/invalid.cue" >"$tmp/invalid.json" 2>"$tmp/invalid.log"; then
    echo 'Unexpected success with unknown enum fallback' >&2
    exit 1
fi
grep -F 'unknown enum fallback member' "$tmp/invalid.log" >/dev/null
test ! -s "$tmp/invalid.json"
cat >"$tmp/conflict.cue" <<'CUE'
package registry
otelAttributeMarkdown: enumFallback: "myapp.task.error.type": "not_a_member"
CUE
if project "$tmp/conflict.cue" >"$tmp/conflict.json" 2>"$tmp/conflict.log"; then
    echo 'Unexpected success overriding canonical enum fallback' >&2
    exit 1
fi
grep -F 'conflicting values' "$tmp/conflict.log" >/dev/null
test ! -s "$tmp/conflict.json"
for row in unknown scalar; do
    case "$row" in
        unknown) message='unknown enum fallback member absent' ;;
        scalar) message='enum fallback requires an enum' ;;
    esac
    if docs_model="$tmp/$row.cue" project >"$tmp/$row-docs.json" 2>"$tmp/$row-docs.log"; then
        echo "Unexpected CUE Markdown success with unsupported fallback: $row" >&2
        exit 1
    fi
    grep -F "$message" "$tmp/$row-docs.log" >/dev/null
    test ! -s "$tmp/$row-docs.json"
done
printf '%s\n' "Direct CUE attribute Markdown: both files match locked stock fixture $pin byte for byte."

if [ -n "$native" ]; then
    generate() {
        out=$1
        shift
        "$native" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
            --cue-file "$docs_model" "$@" cue-otel-attribute-markdown "$out"
    }
    generate "$tmp/native"
    diff -ru "$tmp/stock" "$tmp/native"
    if generate "$tmp/native" >"$tmp/existing.log" 2>&1; then
        echo 'Unexpected success overwriting an existing tree' >&2
        exit 1
    fi
    diff -ru "$tmp/stock" "$tmp/native"
    if generate "$tmp/refused/out" --cue-file "$tmp/invalid.cue" >"$tmp/invalid.log" 2>&1; then
        echo 'Unexpected native success with unknown enum fallback' >&2
        exit 1
    fi
    grep -F 'unknown enum fallback member' "$tmp/invalid.log" >/dev/null
    test ! -e "$tmp/refused"
    if generate "$tmp/external-option/out" --params "$fixture/params.yaml" >"$tmp/params.log" 2>&1; then
        echo 'Unexpected native success with legacy parameters' >&2
        exit 1
    fi
    grep -F 'do not accept Jinja templates, parameters' "$tmp/params.log" >/dev/null
    test ! -e "$tmp/external-option"
    if generate "$tmp/conflicted/out" --cue-file "$tmp/conflict.cue" >"$tmp/conflicted.log" 2>&1; then
        echo 'Unexpected native success overriding canonical enum fallback' >&2
        exit 1
    fi
    grep -F 'conflicting values' "$tmp/conflicted.log" >/dev/null
    test ! -e "$tmp/conflicted"
    "$native" --quiet registry package --v2 --skip-policies --diagnostic-format json \
        --cue-file "$tmp/authored.cue" --cue-file "$tmp/publication.cue" \
        --resolved-registry-uri resolved.yaml -o "$tmp/native-package"
    "$cue" export "$tmp/native-package/resolved.yaml" >"$tmp/native-wire.json"
    assert_wire "$tmp/native-wire.json"
    for row in unknown scalar; do
        "$native" --quiet registry package --v2 --skip-policies --diagnostic-format json \
            --cue-file "$tmp/$row.cue" --cue-file "$tmp/publication.cue" \
            --resolved-registry-uri resolved.yaml -o "$tmp/$row-native"
        "$cue" export "$tmp/$row-native/resolved.yaml" >"$tmp/$row-native.json"
        python3 - "$tmp/$row-stock.json" "$tmp/$row-native.json" <<'PYNATIVE'
import json
from pathlib import Path
import sys
assert json.loads(Path(sys.argv[1]).read_bytes()) == json.loads(Path(sys.argv[2]).read_bytes())
PYNATIVE
        if docs_model="$tmp/$row.cue" generate "$tmp/$row-generated/out" >"$tmp/$row-native-docs.log" 2>&1; then
            echo "Unexpected native Markdown success with unsupported fallback: $row" >&2
            exit 1
        fi
        test ! -e "$tmp/$row-generated"
    done
    printf '%s\n' 'Native CLI attribute Markdown: full stock tree, decoded package, no-clobber and fail-before-create verified.'
fi
