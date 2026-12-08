#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
weaver=${WEAVER:-weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

"$weaver" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/input" "$tmp/consumer"
cp crates/weaver_resolver/data/registry-test-v2-1-everything/registry/http.yaml "$tmp/input/model.yaml"
cat >"$tmp/input/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML

run_weaver() {
    if ! "$weaver" registry package --v2=true --skip-policies -r "$1" -o "$2" \
        --resolved-registry-uri resolved.yaml >"$tmp/weaver.log" 2>&1; then
        cat "$tmp/weaver.log" >&2
        exit 1
    fi
}
run_weaver "$tmp/input" "$tmp/reference"
CUE="$cue" ./cue-native/package.sh "$tmp/native" cue-native/testdata/http/*.cue cue-native/testdata/package/publication.cue
CUE="$cue" ./cue-native/package.sh "$tmp/repeat" cue-native/testdata/http/metric.cue \
    cue-native/testdata/package/publication.cue cue-native/testdata/http/attributes.cue
cmp "$tmp/native/manifest.yaml" "$tmp/repeat/manifest.yaml"
cmp "$tmp/native/resolved.yaml" "$tmp/repeat/resolved.yaml"
if CUE="$cue" ./cue-native/package.sh "$tmp/rejected" cue-native/testdata/http/*.cue \
    cue-native/testdata/package/publication.cue cue-native/testdata/invalid/dangling.cue >"$tmp/reject.log" 2>&1; then
    printf '%s\n' 'Expected packaging to reject a dangling reference' >&2
    exit 1
fi
grep -F 'unknown.port' "$tmp/reject.log" >/dev/null
test ! -e "$tmp/rejected"
if CUE="$cue" ./cue-native/package.sh "$tmp/native" cue-native/testdata/http/*.cue \
    cue-native/testdata/package/publication.cue >"$tmp/reject.log" 2>&1; then
    printf '%s\n' 'Expected packaging to refuse an existing output' >&2
    exit 1
fi
cmp "$tmp/native/resolved.yaml" "$tmp/repeat/resolved.yaml"

cat >"$tmp/consumer/manifest.yaml" <<YAML
file_format: definition_manifest/2.0
schema_url: https://consumer.example/schemas/1.0.0
dependencies:
  - schema_url: https://test.example/schemas/1.0.0
    registry_path: '$tmp/native'
YAML
cat >"$tmp/consumer/model.yaml" <<'YAML'
file_format: definition/2
metrics:
  - name: app.request.count
    brief: Count of app requests.
    instrument: counter
    unit: "{request}"
    stability: stable
    requirement_level: recommended
    attributes:
      - ref: server.port
        requirement_level: required
YAML
run_weaver "$tmp/consumer" "$tmp/imported"

load() {
    "$cue" import -p registry -l "$1:" "$2" -o "$tmp/$1.cue"
}
load actualResolved "$tmp/native/resolved.yaml"
load expectedResolved "$tmp/reference/resolved.yaml"
load actualManifest "$tmp/native/manifest.yaml"
load expectedManifest "$tmp/reference/manifest.yaml"
load downstream "$tmp/imported/resolved.yaml"
"$cue" export cue-native/testdata/package/oracle.cue "$tmp"/*.cue -e packageParity -e consumed >/dev/null
CUE="$cue" ./cue-native/package.sh "$tmp/unadorned" cue-native/testdata/http/*.cue \
    cue-native/testdata/package/publication.cue cue-native/testdata/package/unadorned-attribute.cue
test "$("$cue" export "$tmp/unadorned/resolved.yaml" -e 'len(registry.metrics)')" = 2
test "$("$cue" export "$tmp/unadorned/resolved.yaml" \
    -e 'attribute_catalog[registry.metrics[0].attributes[0].base].key' --out text)" = example.retry_count
printf '%s\n' 'CUE package: Weaver 0.29.0 parity, downstream import, deterministic bytes, and safe failure passed.'
