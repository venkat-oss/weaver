#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
test "$("$stock" --version)" = "weaver 0.29.0"
if [ "${WEAVER_TEXT_ORACLE_ONLY:-0}" != 1 ]; then
    candidate=$(realpath "$(command -v "${WEAVER_CLI:-$root/target/debug/weaver}")")
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
registry=$root/crates/weaver_codegen_test/semconv_registry
model=$root/cue-native/testdata/local-attributes/registry.cue
contract=$root/cue-native/local-text-markdown.cue
fixture=$root/cue-native/testdata/local-text-markdown
package=$fixture
mkdir -p stock-project/templates/registry/tgt
# Combined unmodified acronym and map cases from tests/registry_generate.rs,
# plus punctuation / tabs and identity fallback from the same stock filters.
cat >stock-project/.weaver.toml <<'TOML'
[template]
acronyms = ["gRPC", "SDK", "IOS"]
[template.text_maps.namespace_mapping]
CICD = "CI/CD"
TOML
cat >stock-project/templates/registry/tgt/weaver.yaml <<'YAML'
acronyms: ["iOS", "API", "URL"]
text_maps:
  type_mapping:
    int: int64
  namespace_mapping:
    CICD: WRONG
    EXTRA: kept
templates:
  - template: "out.md"
    filter: "."
    application_mode: single
YAML
cat >stock-project/templates/registry/tgt/out.md <<'JINJA'
{{ "api url ios grpc sdk http" | acronym }}
{{ "CICD" | map_text("namespace_mapping") }}
{{ "EXTRA" | map_text("namespace_mapping", "dropped") }}
{{ "int" | map_text("type_mapping") }}
{{ "api-url,\tios  grpc! sdk_http" | acronym }}
{{ "preserve" | map_text("not_configured") }}
JINJA
(cd stock-project && "$stock" --quiet registry generate -r "$registry" -t templates --skip-policies tgt out) \
    2>"$tmp/stock.log" || { cat "$tmp/stock.log" >&2; exit 1; }
printf 'API URL IOS gRPC SDK http\nCI/CD\ndropped\nint64\nAPI-URL,\tIOS  gRPC! sdk_http\npreserve' |
    cmp - stock-project/out/out.md
# Also check the exact full-export invocation shape used by Rust; do not only
# select the body, which could skip validation of a malformed option.
cue export "$contract" "$fixture/generator.cue" --out json >direct.json
python3 - direct.json stock-project/out/out.md <<'PY'
import json
import sys
from pathlib import Path
assert json.loads(Path(sys.argv[1]).read_text())["generatorOutput"] == {
    "out_md": Path(sys.argv[2]).read_text()
}
PY
if [ "${WEAVER_TEXT_ORACLE_ONLY:-0}" = 1 ]; then
    printf 'Pinned stock and direct CUE text-generator oracle passed.\n'
    exit 0
fi

touch .weaver.toml
destination="$tmp/native"
native() {
    "$candidate" --quiet registry generate --v2 --skip-policies --diagnostic-format json \
        --cue-file "$model" -t "$package" "$@" cue-local-text-markdown "$destination"
}
native
diff -r stock-project/out native

mkdir from-registry
cat >from-registry/generator.cue <<'CUE'
package generator
textGenerator: {
    package_config: {}
    project_config: text_maps: docs: "public.alpha": "First public attribute"
    lines: [for name in generatorInput.attribute_names {kind: "map", map: "docs", value: name}]
}
CUE
destination="$tmp/from-registry-out" package="$tmp/from-registry" native
printf 'private.internal\nFirst public attribute\npublic.beta' | cmp - from-registry-out/out.md

bad() {
    status=0
    native "$@" >"$tmp/failure" 2>&1 || status=$?
    test "$status" -eq 1 || { cat "$tmp/failure" >&2; return 1; }
}
destination="$tmp/absent/tree"
bad -D typo=true
test ! -e "$tmp/absent"
bad --params does-not-exist.yaml
test ! -e "$tmp/absent"

mkdir collision unicode stray
cp "$fixture/generator.cue" collision/
cp "$fixture/generator.cue" unicode/
cp "$fixture/generator.cue" stray/
# Reject conflicting case variants even on names the renderer never reads.
sed -i 's/"iOS", "API", "URL"/"iOS", "API", "URL", "foo", "FOO"/' collision/generator.cue
sed -i 's/api url ios grpc sdk http/ápi url/' unicode/generator.cue
printf '%s\n' 'generatorOutput: "../escape.md": "unexpected output"' >>stray/generator.cue
package="$tmp/collision" bad
package="$tmp/unicode" bad
package="$tmp/stray" bad
test ! -e "$tmp/absent"
test ! -e "$tmp/escape.md"

destination="$tmp/native"
bad
diff -r stock-project/out native
printf 'CUE text Markdown: stock bytes, typed precedence, registry projection, and no-clobber verified.\n'
