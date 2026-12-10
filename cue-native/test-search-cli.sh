#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
printf '# No overrides.\n' >"$tmp/config.toml"
mkdir "$tmp/registry"
cat >"$tmp/registry/legacy.yaml" <<'YAML'
groups:
  - id: registry.demo
    type: attribute_group
    brief: Search fixture.
    stability: stable
    attributes:
      - id: demo.client
        type: boolean
        stability: stable
        brief: A client attribute.
      - id: demo.server
        type: boolean
        stability: stable
        brief: A server attribute.
      - id: example.server
        type: boolean
        stability: stable
        brief: Another server attribute.
YAML
cat >"$tmp/attrs-a.cue" <<'CUE'
package registry
registry: attributes: {
    "example.server": {type: "boolean", stability: "stable", brief: "Another server attribute."}
    "demo.server": {type: "boolean", stability: "stable", brief: "A server attribute."}
}
CUE
cat >"$tmp/attrs-b.cue" <<'CUE'
package registry
registry: attributes: {
    "demo.client": {type: "boolean", stability: "stable", brief: "A client attribute."}
}
CUE

native() {
    "$fork" --quiet --config "$tmp/config.toml" registry search --diagnostic-format json --v2 "$@"
}

test "$("$stock" --version)" = 'weaver 0.29.0'
for query in '' 'demo.' 'server' 'SERVER' '\(resolvedRegistry)' '.*' 'missing' '
'; do
    "$stock" --quiet --config "$tmp/config.toml" registry search -r "$tmp/registry" -- "$query" >"$tmp/stock"
    native --cue-file "$tmp/attrs-a.cue" --cue-file "$tmp/attrs-b.cue" -- "$query" >"$tmp/native"
    cmp "$tmp/stock" "$tmp/native"
    native --cue-file "$tmp/attrs-b.cue" --cue-file "$tmp/attrs-a.cue" -- "$query" >"$tmp/native-reversed"
    cmp "$tmp/native" "$tmp/native-reversed"
done
printf '%s\n' demo.client demo.server example.server >"$tmp/expected"
native --cue-file "$tmp/attrs-a.cue" --cue-file "$tmp/attrs-b.cue" '' >"$tmp/native"
cmp "$tmp/expected" "$tmp/native"

# A genuinely packaged external attribute is visible to a metric but is not a
# local declaration. Native search must neither leak nor duplicate that key.
deps=cue-native/testdata/dependencies
mkdir "$tmp/provider"
cat >"$tmp/provider/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://provider.example/schemas/1.0.0
stability: stable
YAML
cp "$deps/provider.yaml" "$tmp/provider/model.yaml"
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    -r "$tmp/provider" --resolved-registry-uri resolved.yaml -o "$tmp/provider-package"
cue-native/read-provider.sh "$tmp/provider-package" demo.scope >"$tmp/provider.cue"
native --cue-file "$deps/registry.cue" --cue-file "$tmp/provider.cue" \
    --cue-file "$tmp/attrs-a.cue" demo >"$tmp/native"
printf '%s\n' demo.server >"$tmp/expected"
cmp "$tmp/expected" "$tmp/native"

refuse() {
    expected=$1
    shift
    if "$@" >"$tmp/out" 2>"$tmp/err"; then
        printf 'Expected search to refuse: %s\n' "$expected" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
    grep -F -- "$expected" "$tmp/err" >/dev/null
}
refuse 'interactive mode is unsupported' native --cue-file "$tmp/nonexistent.cue"
refuse 'include-unreferenced' native --include-unreferenced --cue-file "$tmp/nonexistent.cue" demo
refuse 'lineage' native --lineage --cue-file "$tmp/nonexistent.cue" demo
refuse 'follow-symlinks' native --follow-symlinks --cue-file "$tmp/nonexistent.cue" demo
refuse 'cannot be used with' native -r "$tmp/registry" --cue-file "$tmp/nonexistent.cue" demo
refuse 'CUE registries require --v2' "$fork" --quiet --config "$tmp/config.toml" registry search \
    --diagnostic-format json --cue-file "$tmp/nonexistent.cue" demo
refuse 'unknown.port' native --cue-file cue-native/testdata/invalid/dangling.cue \
    --cue-file cue-native/testdata/http/metric.cue \
    --cue-file cue-native/testdata/http/attributes.cue nope
refuse 'not compatible with V2 schema' native \
    -r crates/weaver_resolver/data/registry-test-v2-1-everything/registry http
printf '%s\n' 'CUE search CLI: literal local names, shard-order independence, and scoped stock v1 output parity.'
