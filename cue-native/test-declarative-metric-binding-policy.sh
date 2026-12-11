#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fixture=cue-native/testdata/package-policy
publication=cue-native/testdata/package/publication.cue
mkdir "$tmp/model"
touch "$tmp/config.toml"
cat >"$tmp/model/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: HTTP histogram registry for the CUE package test.
YAML
cat >"$tmp/model/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: demo.request.id
    type: string
    stability: stable
    brief: Request identifier.
metrics:
YAML
for scope in backend background frontend; do
    requirement=required
    [ "$scope" != background ] || requirement=recommended
    cat >>"$tmp/model/model.yaml" <<YAML
  - name: demo.$scope.duration
    instrument: histogram
    unit: s
    stability: stable
    brief: Duration of $scope requests.
    requirement_level: recommended
    attributes:
      - ref: demo.request.id
        requirement_level: $requirement
YAML
done
# This is the authored nonconstant rule already exercised by the separate
# package policy fixture, not a projection of arbitrary Rego source.
cat >"$tmp/model/custom.rego" <<'REGO'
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
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: rules: forbidden_required_metric_attribute: {
    select: {
        kind: "metric_binding"
        attribute: "demo.request.id"
        requirement: "required"
    }
    diagnostic: {
        level: "violation"
        message: "Request identifier must not be required."
    }
}
CUE
cat >"$tmp/instrument.cue" <<'CUE'
package registry
packagePolicy: rules: forbidden_required_metric_attribute: select: instrument: "histogram"
CUE
sed 's/"histogram"/"counter"/' "$tmp/instrument.cue" >"$tmp/nonmatch.cue"
cat >"$tmp/conflicting.cue" <<'CUE'
package registry
packagePolicy: rules: forbidden_required_metric_attribute: select: requirement: "recommended"
CUE
snapshot() {
    action=$1
    shift
    "$cue" "$action" cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$fixture/registry.cue" "$publication" "$tmp/policy.cue" "$@"
}
cat >"$tmp/schema.cue" <<'CUE'
package registry
packagePolicy: rules: schema_review_hold: {
    select: {kind: "schema_publication", schema_url: "https://test.example/schemas/1.0.0"}
    diagnostic: {level: "violation", message: "Wait for schema review."}
}
CUE
sed 's/schema_review_hold/forbidden_required_metric_attribute/' "$tmp/schema.cue" >"$tmp/kind-conflict.cue"
cat >"$tmp/unknown-selector.cue" <<'CUE'
package registry
packagePolicy: rules: unknown_selector: {
    select: {kind: "metric_value", attribute: "demo.request.id", requirement: "required"}
    diagnostic: {level: "violation", message: "Unknown selector."}
}
CUE
cat >"$tmp/unknown-severity.cue" <<'CUE'
package registry
packagePolicy: rules: unknown_severity: {
    select: {kind: "metric_binding", attribute: "demo.request.id", requirement: "required"}
    diagnostic: {level: "informational", message: "Unknown severity."}
}
CUE
snapshot vet -c "$tmp/instrument.cue" "$fixture/violations.cue"
snapshot export "$tmp/instrument.cue" "$fixture/violations.cue" -e packageFindings >"$tmp/native.json"
snapshot export "$tmp/nonmatch.cue" "$fixture/violations.cue" -e packageFindings >"$tmp/nonmatch.json"
snapshot export "$tmp/instrument.cue" -e packageFindings >"$tmp/recommended.json"
snapshot vet -c "$tmp/schema.cue" "$tmp/instrument.cue" "$fixture/violations.cue"
snapshot export "$tmp/schema.cue" "$tmp/instrument.cue" "$fixture/violations.cue" -e packageFindings >"$tmp/combined.json"
snapshot export "$tmp/instrument.cue" "$fixture/violations.cue" "$tmp/schema.cue" -e packageFindings >"$tmp/reordered.json"
cmp "$tmp/combined.json" "$tmp/reordered.json"
for malformed in kind-conflict unknown-selector unknown-severity; do
    if snapshot vet -c "$tmp/$malformed.cue" >"$tmp/bad.out" 2>"$tmp/bad.err"; then
        printf 'Accepted malformed rule: %s\n' "$malformed" >&2
        exit 1
    fi
done
if snapshot vet -c "$tmp/conflicting.cue" >"$tmp/conflict.out" 2>"$tmp/conflict.err"; then
    echo 'Accepted contradictory fragments for the same stable rule ID.' >&2
    exit 1
fi
grep -q 'conflicting values' "$tmp/conflict.err"

mkdir "$tmp/occupied"
printf 'do not replace resolved\n' >"$tmp/occupied/resolved.yaml"
printf 'do not replace manifest\n' >"$tmp/occupied/manifest.yaml"
stat -c '%i %y' "$tmp/occupied/"*.yaml >"$tmp/before"
denied() {
    log=$1
    shift
    status=0
    "$@" >"$tmp/$log.stdout" 2>"$tmp/$log.json" || status=$?
    test "$status" = 1
    test ! -s "$tmp/$log.stdout"
}
untouched() {
    test "$(cat "$tmp/occupied/resolved.yaml")" = 'do not replace resolved'
    test "$(cat "$tmp/occupied/manifest.yaml")" = 'do not replace manifest'
    stat -c '%i %y' "$tmp/occupied/"*.yaml >"$tmp/after"
    cmp "$tmp/before" "$tmp/after"
}
denied stock "$stock" --quiet --config "$tmp/config.toml" registry package --v2 -r "$tmp/model" \
    --diagnostic-format json --resolved-registry-uri resolved.yaml -o "$tmp/occupied"
untouched
if [ -n "${WEAVER_CLI:-}" ]; then
    denied cli "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 \
        --diagnostic-format json --resolved-registry-uri resolved.yaml -o "$tmp/occupied" \
        --cue-policy-file "$tmp/policy.cue" --cue-file "$tmp/instrument.cue" \
        --cue-file "$fixture/registry.cue" --cue-file "$fixture/violations.cue" --cue-file "$publication"
    untouched
fi

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def read(label):
    return json.loads((root / (label + ".json")).read_text())
def meaning(row):
    return {k: row.get(k) for k in ("id", "level", "message", "signal_type", "signal_name", "context")}
def diagnostics(label):
    rows = (r["error"]["violation"] for r in read(label) if "violation" in r["error"])
    return sorted(map(meaning, rows), key=lambda r: r["signal_name"])
stock = diagnostics("stock")
native = list(map(meaning, read("native")))
assert native == stock
assert [r["signal_name"] for r in native] == ["demo.backend.duration", "demo.frontend.duration"]
assert read("nonmatch") == read("recommended") == []
combined = list(map(meaning, read("combined")))
assert combined == stock + [{
    "id": "schema_review_hold", "level": "violation", "message": "Wait for schema review.",
    "signal_type": None, "signal_name": None, "context": None,
}]

if (root / "cli.json").exists():
    assert diagnostics("cli") == stock
PY
