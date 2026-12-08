#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
weaver=${WEAVER_CLI:-target/debug/weaver}
reference=${WEAVER:-weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$reference" --version | grep -Fx "weaver 0.29.0" >/dev/null
mkdir "$tmp/registry"
cp crates/weaver_resolver/data/registry-test-v2-1-everything/registry/http.yaml "$tmp/registry/model.yaml"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
cat >"$tmp/registry/canary.rego" <<'REGO'
package after_resolution

import rego.v1

deny contains {
    "id": "package_policy_canary",
    "type": "semconv_attribute",
    "category": "attribute",
    "group": "http.server.request.duration",
    "attr": "server.port",
}
REGO
printf '[policy]\nskip = true\n' >"$tmp/skip.toml"
printf '# No overrides.\n' >"$tmp/default.toml"

uri='https://test.example/artifacts/resolved.yaml?rev=1&channel=test'
package() {
    bin=$1
    config=$2
    destination=$3
    shift 3
    "$bin" --quiet --config "$config" registry package --v2=true \
        --resolved-registry-uri "$uri" --diagnostic-format json --diagnostic-stdout \
        -o "$destination" "$@"
}
reject() {
    reason=$1
    shift
    if package "$@" >"$tmp/error" 2>&1; then
        printf '%s\n' "Expected packaging to reject: $reason" >&2
        exit 1
    fi
    if ! grep -F "$reason" "$tmp/error" >/dev/null; then
        cat "$tmp/error" >&2
        exit 1
    fi
    test ! -e "$3"
}

# The YAML path must still enforce registry-local policies without -p.
reject package_policy_canary "$reference" "$tmp/default.toml" "$tmp/stock-denied" -r "$tmp/registry"
reject package_policy_canary "$weaver" "$tmp/default.toml" "$tmp/legacy-denied" -r "$tmp/registry"
reject package_policy_canary "$weaver" "$tmp/skip.toml" "$tmp/legacy-override" \
    -r "$tmp/registry" --skip-policies=false
package "$reference" "$tmp/default.toml" "$tmp/reference" -r "$tmp/registry" --skip-policies=true >"$tmp/reference.log"

attributes=cue-native/testdata/http/attributes.cue
metric=cue-native/testdata/http/metric.cue
publication=cue-native/testdata/package/publication.cue
native() {
    config=$1
    destination=$2
    shift 2
    package "$weaver" "$config" "$destination" \
        --cue-file "$attributes" --cue-file "$metric" --cue-file "$publication" "$@"
}

# CUE inputs cannot silently omit an enabled policy engine.
reject 'cannot enforce Weaver policies' "$weaver" "$tmp/default.toml" "$tmp/cue-denied" --cue-file "$attributes"
reject 'cannot enforce Weaver policies' "$weaver" "$tmp/skip.toml" "$tmp/cue-override" \
    --skip-policies=false --cue-file "$attributes"
reject "cannot be used with" "$weaver" "$tmp/skip.toml" "$tmp/mixed" \
    --cue-file "$attributes" -r "$tmp/registry"
reject 'unknown.port' "$weaver" "$tmp/default.toml" "$tmp/invalid" --skip-policies=true \
    --cue-file "$attributes" --cue-file "$metric" --cue-file "$publication" \
    --cue-file cue-native/testdata/invalid/dangling.cue

native "$tmp/default.toml" "$tmp/cue" --skip-policies=true
cat >>"$tmp/skip.toml" <<TOML
[package]
cue_file = ["$attributes", "$metric", "$publication"]
TOML
package "$weaver" "$tmp/skip.toml" "$tmp/cue-from-config"
for artifact in manifest resolved; do
    cmp "$tmp/cue/$artifact.yaml" "$tmp/cue-from-config/$artifact.yaml"
    cue import -f -p registry -l actual: "$tmp/cue/$artifact.yaml" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$tmp/reference/$artifact.yaml" -o "$tmp/expected.cue"
    cue export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" \
        -e parity >/dev/null
done

if native "$tmp/skip.toml" "$tmp/cue" >"$tmp/error" 2>&1; then
    printf '%s\n' 'Expected an existing package to be preserved' >&2
    exit 1
fi
cmp "$tmp/cue/resolved.yaml" "$tmp/cue-from-config/resolved.yaml"
cmp "$tmp/cue/manifest.yaml" "$tmp/cue-from-config/manifest.yaml"
printf '%s\n' 'Weaver package CLI: CUE artifact parity, preserved policy enforcement and fail-closed dispatch.'
