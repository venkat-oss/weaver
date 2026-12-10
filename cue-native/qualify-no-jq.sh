#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_NO_JQ_CLI:?provide an absolute no-jq CLI path}"
: "${WEAVER_LEGACY_CLI:?provide an absolute default CLI path}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
no_jq=$WEAVER_NO_JQ_CLI
legacy=$WEAVER_LEGACY_CLI
cargo tree --locked --offline -p weaver -e normal,build --prefix none --format '{p}' >"$tmp/default-tree"
cargo tree --locked --offline -p weaver -e normal,build --prefix none --format '{p}' \
  --no-default-features --features crypto-ring,legacy-jinja,legacy-rego >"$tmp/no-jq-tree"
for crate in jaq-core jaq-std jaq-json; do
    grep -q "^$crate " "$tmp/default-tree"
    if grep -q "^$crate " "$tmp/no-jq-tree"; then
        printf '%s\n' "Unexpected dependency in no-jq graph: $crate" >&2
        exit 1
    fi
done
mkdir -p "$tmp/registry" "$tmp/templates/registry/example" "$tmp/markdown"
cp cue-native/testdata/events/model.yaml "$tmp/registry/model.yaml"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://example.test/no-jq/1.0.0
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
generate "$no_jq" "$tmp/identity"
cmp "$tmp/legacy/out.txt" "$tmp/identity/out.txt"
grep -Fx 'identity=https://example.test/no-jq/1.0.0' "$tmp/identity/out.txt"
refuse() {
    if "$@" >"$tmp/stdout" 2>"$tmp/stderr"; then
        echo "Expected this command to refuse unavailable jq: $*" >&2
        return 1
    fi
    grep -Fq 'without legacy-jq support' "$tmp/stderr"
    test ! -s "$tmp/stdout"
}
cp "$template/weaver.yaml" "$tmp/identity.yaml"
for form in filter when module; do
    case "$form" in
        filter) sed 's/filter: \./filter: .schema_url/' "$tmp/identity.yaml" >"$template/weaver.yaml" ;;
        when) cat "$tmp/identity.yaml" >"$template/weaver.yaml"; printf '    when: "true"\n' >>"$template/weaver.yaml" ;;
        module) { printf 'jq_modules: [missing.jq]\n'; cat "$tmp/identity.yaml"; } >"$template/weaver.yaml" ;;
    esac
    refuse generate "$no_jq" "$tmp/refused"
    test ! -e "$tmp/refused/out.txt"
done
printf '%s\n' 'leave this untouched' >"$tmp/markdown/page.md"
refuse "$no_jq" --quiet --config "$tmp/config.toml" registry update-markdown \
    --target example "$tmp/markdown"
grep -Fx 'leave this untouched' "$tmp/markdown/page.md"
refuse "$no_jq" --quiet --config "$tmp/config.toml" registry live-check \
    --advice-preprocessor "$tmp/missing.jq"
refuse "$no_jq" --quiet --config "$tmp/config.toml" registry mcp \
    --advice-preprocessor "$tmp/missing.jq"
WEAVER_CLI="$no_jq" WEAVER_NO_JQ=1 cue-native/test-serve-cli.sh
printf '%s\n' 'Optional no-jq profile: no jaq dependencies, exact identity output, and pre-effect refusal of jq consumers.'
