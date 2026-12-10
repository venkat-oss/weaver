#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_NO_JINJA_CLI:?provide an absolute no-Jinja CLI path}"
: "${WEAVER_LEGACY_CLI:?provide an absolute default CLI path}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
native=$WEAVER_NO_JINJA_CLI
legacy=$WEAVER_LEGACY_CLI
cargo tree --locked --offline -p weaver -e normal,build --prefix none --format '{p}' >"$tmp/default-tree"
cargo tree --locked --offline -p weaver -e normal,build --prefix none --format '{p}' \
  --no-default-features --features crypto-ring,legacy-rego >"$tmp/no-jinja-tree"
for crate in minijinja minijinja-contrib jaq-core jaq-std jaq-json; do
    grep -q "^$crate " "$tmp/default-tree"
    if grep -q "^$crate " "$tmp/no-jinja-tree"; then
        printf '%s\n' "Unexpected dependency in no-Jinja/no-jq graph: $crate" >&2
        exit 1
    fi
done
mkdir -p "$tmp/registry" "$tmp/templates/registry/example"
cp cue-native/testdata/events/model.yaml "$tmp/registry/model.yaml"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/no-jinja/1.0.0
stability: stable
YAML
: >"$tmp/config.toml"
template="$tmp/templates/registry/example"
printf 'identity={{ctx.schema_url}}\n' >"$template/out.txt"
cat >"$template/weaver.yaml" <<'YAML'
templates:
  - template: out.txt
    filter: .
    application_mode: single
YAML
generate() {
    "$1" --quiet --config "$tmp/config.toml" registry generate --v2 --skip-policies \
      -r "$tmp/registry" -t "$tmp/templates" example "$2"
}
generate "$legacy" "$tmp/legacy"
grep -Fx 'identity=https://example.test/no-jinja/1.0.0' "$tmp/legacy/out.txt"
if generate "$native" "$tmp/refused" >"$tmp/stdout" 2>"$tmp/stderr"; then
    echo "Expected the template generation to refuse unavailable Jinja" >&2
    exit 1
fi
grep -Fq 'Jinja templates are unavailable in this build' "$tmp/stderr"
test ! -s "$tmp/stdout"
test ! -e "$tmp/refused"

stats() {
    "$1" --quiet --config "$tmp/config.toml" registry stats --v2 --format json \
      --cue-file cue-native/testdata/instruments/registry.cue
}
stats "$legacy" >"$tmp/legacy-json"
stats "$native" >"$tmp/native-json"
test -s "$tmp/native-json"
cmp "$tmp/legacy-json" "$tmp/native-json"
printf '%s\n' 'Optional no-Jinja/no-jq profile: clean dependency graph, matched direct CUE registry output, and pre-write template refusal.'
