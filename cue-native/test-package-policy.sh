#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
weaver=${WEAVER_CLI:-target/debug/weaver}
reference=${WEAVER:-weaver}
fixtures=cue-native/testdata/package-policy
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$reference" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/registry"
cat >"$tmp/registry/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
cat >"$tmp/registry/policy.rego" <<'REGO'
package after_resolution

import rego.v1

deny contains finding if {
    some metric in input.registry.metrics
    some attr in metric.attributes
    attr.key == "demo.request.id"
    attr.requirement_level == "required"
    finding := {
        "id": "forbidden_required_metric_attribute",
        "level": "violation",
        "message": "Request identifier must not be required.",
        "signal_type": "metric",
        "signal_name": metric.name,
        "context": {"attr": attr.key},
    }
}
REGO
printf '# No overrides.\n' >"$tmp/default.toml"
cat >"$tmp/exclude.toml" <<'TOML'
[[policy.finding_filters]]
exclude = ["forbidden_required_metric_attribute"]
signal_type = "metric"
signal_names = ["demo.frontend.duration"]
TOML
model() {
    cat <<'YAML'
file_format: definition/2
attributes:
  - key: demo.request.id
    type: string
    stability: stable
    brief: Request identifier.
metrics:
YAML
    for scope in backend background frontend; do
        req=$1
        if [ "$scope" = background ]; then req=recommended; fi
        cat <<YAML
  - name: demo.$scope.duration
    instrument: histogram
    unit: s
    stability: stable
    brief: Duration of $scope requests.
    requirement_level: recommended
    attributes:
      - ref: demo.request.id
        requirement_level: $req
YAML
    done
}
package() {
    bin=$1
    cfg=$2
    dest=$3
    shift 3
    "$bin" --quiet --config "$cfg" registry package --v2 --resolved-registry-uri resolved.yaml \
        --diagnostic-format json --diagnostic-stdout -o "$dest" "$@"
}
native() {
    cfg=$1
    dest=$2
    shift 2
    package "$weaver" "$cfg" "$dest" \
        --cue-file "$fixtures/registry.cue" \
        --cue-file cue-native/testdata/package/publication.cue \
        --cue-policy-file "$fixtures/policy.cue" "$@"
}
denied() {
    dest=$1
    log=$2
    shift 2
    if "$@" >"$log"; then
        printf 'Policy unexpectedly allowed %s\n' "$dest" >&2
        exit 1
    fi
    test ! -e "$dest"
}
compare_denials() {
    names=$1
    cue import -f -p registry -l actual: "$tmp/native.json" -o "$tmp/native.cue"
    cue import -f -p registry -l expected: "$tmp/stock.json" -o "$tmp/stock.cue"
    printf 'package registry\nwant: %s\n' "$names" >"$tmp/want.cue"
    cue export "$fixtures/oracle.cue" "$tmp/native.cue" "$tmp/stock.cue" "$tmp/want.cue" -e parity >/dev/null
}

check() {
    bin=$1
    cfg=$2
    shift 2
    "$bin" --quiet --config "$cfg" registry check --v2 \
        --diagnostic-format json --diagnostic-stdout "$@"
}
check_native() {
    check "$weaver" "$tmp/default.toml" --cue-file "$fixtures/registry.cue" \
        --cue-policy-file "$fixtures/policy.cue" "$@"
}
model required >"$tmp/registry/model.yaml"
denied "$tmp/reference-denied" "$tmp/stock.json" package "$reference" "$tmp/default.toml" "$tmp/reference-denied" -r "$tmp/registry"
denied "$tmp/native-denied" "$tmp/native.json" native "$tmp/default.toml" "$tmp/native-denied" --cue-file "$fixtures/violations.cue"
compare_denials '["demo.backend.duration", "demo.frontend.duration"]'
denied "$tmp/reference-filtered" "$tmp/stock.json" package "$reference" "$tmp/exclude.toml" "$tmp/reference-filtered" -r "$tmp/registry"
denied "$tmp/native-filtered" "$tmp/native.json" native "$tmp/default.toml" "$tmp/native-filtered" \
    --cue-file "$fixtures/violations.cue" --cue-file "$fixtures/frontend-exception.cue"
compare_denials '["demo.backend.duration"]'
denied "$tmp/native-config-filter" "$tmp/native.json" native "$tmp/exclude.toml" "$tmp/native-config-filter" \
    --cue-file "$fixtures/violations.cue"
compare_denials '["demo.backend.duration"]'
denied "$tmp/native-rego" "$tmp/unsupported.json" native "$tmp/default.toml" "$tmp/native-rego" -p "$tmp/registry/policy.rego"
grep -F 'Rego policy paths' "$tmp/unsupported.json" >/dev/null
denied "$tmp/native-skipped" "$tmp/skipped.json" native "$tmp/default.toml" "$tmp/native-skipped" --skip-policies=true
grep -F 'cannot combine a CUE policy with policy skipping' "$tmp/skipped.json" >/dev/null
denied "$tmp/native-missing-policy" "$tmp/missing.json" package "$weaver" "$tmp/default.toml" "$tmp/native-missing-policy" \
    --cue-file "$fixtures/registry.cue" --cue-file cue-native/testdata/package/publication.cue \
    --cue-policy-file "$fixtures/frontend-exception.cue"
# An exception alone does not enable a rule, even when the policy supports
# rules that do not use forbidden_required_metric_attributes.
grep -F '_policy_has_enabled_rules' "$tmp/missing.json" >/dev/null

# The same policy is usable through check, with the same scope and diagnostics.
denied "$tmp/no-package" "$tmp/stock.json" check "$reference" "$tmp/exclude.toml" -r "$tmp/registry"
denied "$tmp/no-package" "$tmp/native.json" check_native --cue-file "$fixtures/violations.cue" \
    --cue-file "$fixtures/frontend-exception.cue"
compare_denials '["demo.backend.duration"]'
denied "$tmp/no-package" "$tmp/unsupported.json" check_native --baseline-registry "$tmp/registry"
grep -F 'does not support baseline comparison' "$tmp/unsupported.json" >/dev/null
denied "$tmp/no-package" "$tmp/unsupported.json" check "$weaver" "$tmp/default.toml" --cue-file "$fixtures/registry.cue"
grep -F 'cannot enforce Weaver policies' "$tmp/unsupported.json" >/dev/null

model recommended >"$tmp/registry/model.yaml"
check_native
check "$reference" "$tmp/default.toml" -r "$tmp/registry" >"$tmp/check.log"
package "$reference" "$tmp/default.toml" "$tmp/reference" -r "$tmp/registry" >"$tmp/reference.log"
native "$tmp/default.toml" "$tmp/native"
for artifact in manifest resolved; do
    cue import -f -p registry -l actual: "$tmp/native/$artifact.yaml" -o "$tmp/actual.cue"
    cue import -f -p registry -l expected: "$tmp/reference/$artifact.yaml" -o "$tmp/expected.cue"
    cue export cue-native/testdata/package/cli-parity.cue "$tmp/actual.cue" "$tmp/expected.cue" -e parity >/dev/null
done
mkdir "$tmp/consumer"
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
  - name: app.duration
    brief: Application duration.
    instrument: histogram
    unit: s
    stability: stable
    attributes:
      - ref: demo.request.id
        requirement_level: required
YAML
package "$reference" "$tmp/default.toml" "$tmp/consumed" -r "$tmp/consumer" >"$tmp/consumed.log"
test "$(cue export "$tmp/consumed/resolved.yaml" -e 'attribute_catalog[registry.metrics[0].attributes[0].base].key' --out text)" = demo.request.id
printf '%s\n' 'CUE package policy: denied both required uses, retained the unexcluded finding, and matched stock success.'
