#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
weaver=${WEAVER:-weaver}
fixtures=cue-native/testdata/policy
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$weaver" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/registry"
cat >"$tmp/registry/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: my.attr
    type: string
    brief: A test attribute.
    stability: stable
metrics:
  - name: my.metric
    instrument: histogram
    unit: s
    stability: stable
    brief: Duration of a test operation.
    requirement_level: recommended
YAML
CUE="$cue" ./cue-native/check-policy.sh "$fixtures/registry.cue" "$fixtures/definition.cue" >"$tmp/pass.json"
test "$("$cue" export "$tmp/pass.json" -e passed)" = true
"$weaver" registry check --v2=true -r "$tmp/registry" -p tests/v2_check/after_resolution_error.rego >"$tmp/weaver-pass.log" 2>&1

cat >>"$tmp/registry/model.yaml" <<'YAML'
    attributes:
      - ref: my.attr
        requirement_level: required
YAML
if CUE="$cue" ./cue-native/check-policy.sh "$fixtures/registry.cue" "$fixtures/definition.cue" "$fixtures/used.cue" >"$tmp/native.json"; then
    printf '%s\n' 'CUE policy should reject a forbidden metric attribute' >&2
    exit 1
fi
if "$weaver" --quiet registry check --v2=true -r "$tmp/registry" -p tests/v2_check/after_resolution_error.rego \
    --diagnostic-format json --diagnostic-stdout >"$tmp/weaver.json" 2>"$tmp/weaver.log"; then
    printf '%s\n' 'Weaver policy should reject a forbidden metric attribute' >&2
    exit 1
fi
"$cue" import -p registry -l native: "$tmp/native.json" -o "$tmp/native.cue"
"$cue" import -p registry -l expected: "$tmp/weaver.json" -o "$tmp/weaver.cue"
"$cue" export "$fixtures/oracle.cue" "$tmp/native.cue" "$tmp/weaver.cue" -e parity >/dev/null
printf '%s\n' 'CUE policy: unused attribute is allowed and forbidden use matches Weaver 0.29.0.'
