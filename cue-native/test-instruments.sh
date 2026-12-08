#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
ref=${WEAVER:-weaver}
fork=${WEAVER_CLI:-target/debug/weaver}
fixture=cue-native/testdata/instruments
publication=cue-native/testdata/package/publication.cue
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/registry"
cp "$fixture/model.yaml" "$tmp/registry/"
printf '# No overrides.\n' >"$tmp/config.toml"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
cue export cue-native/registry.cue "$fixture/registry.cue" -e output >"$tmp/authored.json"
cue-native/import-v2.sh "$fixture/model.yaml" >"$tmp/imported.json"
cmp "$tmp/authored.json" "$tmp/imported.json"

"$ref" --quiet --config "$tmp/config.toml" registry stats --v2 -r "$tmp/registry" --format text >"$tmp/stock.txt"
cue export cue-native/registry.cue cue-native/stats.cue "$fixture/registry.cue" -e statsText --out text >"$tmp/cue.txt"
diff -u "$tmp/stock.txt" "$tmp/cue.txt"
"$ref" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies -r "$tmp/registry" \
    --resolved-registry-uri resolved.yaml -o "$tmp/reference"
"$fork" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies --cue-file "$fixture/registry.cue" \
    --cue-file "$publication" --resolved-registry-uri resolved.yaml -o "$tmp/native"
for artifact in manifest resolved; do
    cue import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$tmp/reference/$artifact.yaml" -o "$tmp/expected.cue"
    cue export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
for invalid in instrument requirement_level; do
    case $invalid in
        instrument) sed 's/instrument: gauge/instrument: invalid/' "$fixture/model.yaml" ;;
        requirement_level) sed 's/requirement_level: opt_in/requirement_level: required/' "$fixture/model.yaml" ;;
    esac >"$tmp/registry/model.yaml"
    if cue-native/import-v2.sh "$tmp/registry/model.yaml" >"$tmp/out" 2>"$tmp/error"; then
        printf 'Invalid %s was accepted by CUE\n' "$invalid" >&2
        exit 1
    fi
    grep -F "$invalid" "$tmp/error" >/dev/null
    test ! -s "$tmp/out"
    if "$ref" --quiet --config "$tmp/config.toml" registry check --v2 --skip-policies -r "$tmp/registry" >"$tmp/stock-error" 2>&1; then
        printf 'Invalid %s was accepted by stock Weaver\n' "$invalid" >&2
        exit 1
    fi
done
printf '%s\n' 'All four v2 metric instruments match stock import, packaging, and text stats.'
