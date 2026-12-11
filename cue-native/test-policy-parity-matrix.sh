#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
mkdir "$tmp/source"
cat >"$tmp/source/manifest.yaml" <<'YAML'
file_format: definition_manifest/2.0
schema_url: https://test.example/schemas/1.0.0
stability: stable
description: Required attributes policy filter fixture.
YAML
cat >"$tmp/source/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: demo.request.id
    type: string
    stability: stable
    brief: Request identifier.
  - key: demo.customer.id
    type: string
    stability: stable
    brief: Customer identifier.
metrics:
  - name: demo.frontend.duration
    instrument: histogram
    unit: s
    stability: stable
    brief: Frontend request duration.
    attributes:
      - ref: demo.request.id
        requirement_level: required
      - ref: demo.customer.id
        requirement_level: required
  - name: demo.backend.duration
    instrument: histogram
    unit: s
    stability: stable
    brief: Backend request duration.
    attributes:
      - ref: demo.request.id
        requirement_level: required
YAML
cat >"$tmp/source/policy.rego" <<'REGO'
package after_resolution

import rego.v1

deny contains finding if {
    some metric in input.registry.metrics
    some attr in metric.attributes
    attr.requirement_level == "required"
    attr.key in ["demo.customer.id", "demo.request.id"]
    finding := {
        "id": "forbidden_required_metric_attribute",
        "level": "violation",
        "message": "This attribute must not be required.",
        "signal_type": "metric",
        "signal_name": metric.name,
        "context": {"attr": attr.key},
    }
}
REGO
cat >"$tmp/policy.cue" <<'CUE'
package registry

packagePolicy: forbidden_required_metric_attributes: {
	"demo.customer.id": true
	"demo.request.id":  true
}
CUE
printf '# no overrides\n' >"$tmp/default.toml"
cat >"$tmp/filter.toml" <<'TOML'
[[policy.finding_filters]]
exclude = ["forbidden_required_metric_attribute"]
signal_type = "metric"
signal_names = ["demo.front*.duration"]
context = { attr = "demo.request.id" }
TOML
sed 's/signal_type = "metric"/signal_type = "span"/' "$tmp/filter.toml" >"$tmp/wrong-type.toml"
sed 's/attr = "demo.request.id"/attr = "demo.request.*"/' "$tmp/filter.toml" >"$tmp/wrong-context.toml"
cat >"$tmp/whole-signal.cue" <<'CUE'
package registry

packagePolicy: exclude: [{
	id:          "forbidden_required_metric_attribute"
	signal_type: "metric"
	signal_name: "demo.frontend.duration"
}]
CUE
# Match the same concrete finding as stock's glob plus context, without treating
# this exact-name CUE exception as a general translation of stock filters.
sed '/signal_name:/a\
	context: attr: "demo.request.id"' "$tmp/whole-signal.cue" >"$tmp/finding.cue"
sed 's/demo.request.id/demo.request.*/' "$tmp/finding.cue" >"$tmp/wrong-finding.cue"
sed 's/context: attr:/context: other:/' "$tmp/finding.cue" >"$tmp/invalid-context.cue"
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/source/model.yaml" -l source: \
    -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
check_stock() {
    "$stock" --quiet --config "$tmp/$1.toml" registry check --v2 \
        --diagnostic-format json --diagnostic-stdout -r "$tmp/source"
}
check_native() {
    cfg=$1
    shift
    "$native" --quiet --config "$tmp/$cfg.toml" registry check --v2 \
        --diagnostic-format json --diagnostic-stdout --cue-file "$tmp/model.cue" \
        --cue-policy-file "$tmp/policy.cue" "$@"
}
deny() {
    out=$1
    shift
    if "$@" >"$tmp/$out.json"; then
        printf 'Unexpected success in %s\n' "$out" >&2
        exit 1
    fi
}
deny stock-all check_stock default
deny stock-filtered check_stock filter
deny stock-wrong-type check_stock wrong-type
deny stock-wrong-context check_stock wrong-context
deny native-all check_native default
deny native-whole check_native default --cue-file "$tmp/whole-signal.cue"
deny native-filtered check_native default --cue-file "$tmp/finding.cue"
deny native-wrong-context check_native default --cue-file "$tmp/wrong-finding.cue"
deny native-invalid-context check_native default --cue-file "$tmp/invalid-context.cue"
grep -F 'context.other' "$tmp/native-invalid-context.json" >/dev/null
deny native-config-filtered check_native filter
deny native-config-wrong-type check_native wrong-type
deny native-config-wrong-context check_native wrong-context

# Match the exact stock matcher, including ranges, negation, and alternation.
for pair in 'range:[f-h]*' 'both:[bf]*' 'negated:[!f-h]*' 'alternation:{frontend,backend}' 'invalid:['; do
    label=${pair%%:*}
    selector=${pair#*:}
    sed "s/front\*/$selector/" "$tmp/filter.toml" >"$tmp/$label.toml"
    sed "s/signal_name: \"demo.frontend.duration\"/signal_names: [\"demo.$selector.duration\"]/" \
        "$tmp/finding.cue" >"$tmp/$label.cue"
    deny "stock-$label" check_stock "$label"
    deny "native-$label" check_native default --cue-file "$tmp/$label.cue"
    deny "native-config-$label" check_native "$label"
done
# The compiled rule index is its position in the mixed exact/glob exclusion list.
cat >"$tmp/mixed.cue" <<'CUE'
package registry
packagePolicy: exclude: [{
    id: "forbidden_required_metric_attribute"
    signal_type: "metric"
    signal_name: "demo.absent.duration"
}, {
    id: "forbidden_required_metric_attribute"
    signal_type: "metric"
    signal_names: ["demo.no-match*", "demo.[f-h]*.duration", "demo.back*.duration"]
    context: attr: "demo.request.id"
}]
CUE
sed 's/"demo.front\*.duration"/"demo.no-match*", "demo.[f-h]*.duration", "demo.back*.duration"/' \
    "$tmp/filter.toml" >"$tmp/mixed.toml"
deny stock-mixed check_stock mixed
deny native-mixed check_native default --cue-file "$tmp/mixed.cue"
deny native-invalid-without-findings "$native" --quiet --config "$tmp/default.toml" registry check --v2 \
    --diagnostic-format json --diagnostic-stdout --cue-file "$tmp/invalid.cue" \
    --cue-policy-file "$tmp/policy.cue"

# A proof supplied by the input cannot suppress an extra matching-context finding.
cat >"$tmp/forged.cue" <<'CUE'
package registry
_policyNameGlobProof: "0": {
    patterns: ["demo.[f-h]*.duration"]
    names: ["demo.backend.duration", "demo.frontend.duration"]
}
CUE
deny native-forged check_native default --cue-file "$tmp/range.cue" --cue-file "$tmp/forged.cue"
grep -F '_policyNameGlobProof' "$tmp/native-forged.json" >/dev/null
# A standalone CUE evaluation with no host proof must not report a policy result.
if "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
    "$tmp/model.cue" "$tmp/policy.cue" "$tmp/range.cue" -e packageFindings >"$tmp/direct.json" 2>"$tmp/direct.err"; then
    echo 'CUE glob policy reported findings without matching evidence' >&2
    exit 1
fi
grep -F '_policyNameGlobReady' "$tmp/direct.err" >/dev/null

package_native() {
    out=$1
    file=$2
    "$native" --quiet --config "$tmp/default.toml" registry package --v2 --resolved-registry-uri resolved.yaml \
        --diagnostic-format json --diagnostic-stdout --cue-file "$tmp/model.cue" \
        --cue-file cue-native/testdata/package/publication.cue --cue-file "$file" \
        --cue-policy-file "$tmp/policy.cue" -o "$out"
}
deny native-invalid-package package_native "$tmp/invalid-package" "$tmp/invalid.cue"
test ! -e "$tmp/invalid-package"
deny native-context-package package_native "$tmp/context-package" "$tmp/both.cue"
test ! -e "$tmp/context-package"
sed '/context:/d' "$tmp/both.cue" >"$tmp/whole-glob.cue"
package_native "$tmp/glob-package" "$tmp/whole-glob.cue"
test -s "$tmp/glob-package/resolved.yaml"

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
policy_id = "forbidden_required_metric_attribute"

def findings(case):
    rows = json.loads((root / f"{case}.json").read_text())
    result = []
    for row in rows:
        item = row["error"].get("violation", {})
        if item.get("id") == policy_id:
            assert item["signal_type"] == "metric" and item["level"] == "violation", item
            result.append((item["signal_name"], item["context"]["attr"]))
    return sorted(result)

backend = ("demo.backend.duration", "demo.request.id")
frontend_request = ("demo.frontend.duration", "demo.request.id")
frontend_customer = ("demo.frontend.duration", "demo.customer.id")
all_findings = [backend, frontend_customer, frontend_request]
for case in ("stock-all", "stock-wrong-type", "stock-wrong-context", "native-all", "native-wrong-context", "native-config-wrong-type", "native-config-wrong-context"):
    assert findings(case) == all_findings, (case, findings(case))
for case in ("stock-filtered", "native-filtered", "native-config-filtered"):
    assert findings(case) == [backend, frontend_customer], (case, findings(case))
assert findings("native-whole") == [backend], findings("native-whole")
for case, remain in {
    "range": [backend, frontend_customer],
    "both": [frontend_customer],
    "negated": [frontend_customer, frontend_request],
    "alternation": [frontend_customer],
    "mixed": [frontend_customer],
}.items():
    for prefix in (("stock", "native") if case == "mixed" else ("stock", "native", "native-config")):
        label = f"{prefix}-{case}"
        assert findings(label) == remain, (label, findings(label))
for label in ("stock-invalid", "native-invalid", "native-config-invalid", "native-invalid-package", "native-invalid-without-findings"):
    rows = json.loads((root / f"{label}.json").read_text())
    error, = [row["error"]["Checker"] for row in rows if "Checker" in row.get("error", {})]
    assert error["type"] == "invalid_glob_pattern", error
    assert error["pattern"] == "demo.[.duration", error
    assert "unclosed character class" in error["error"], error
    assert not findings(label), label
assert not findings("native-forged")
assert findings("native-context-package") == [frontend_customer]
PY
printf '%s\n' 'CUE policy parity: unfiltered and attribute-scoped exceptions match stock; stock name globs and exact context preserve the same findings.'
