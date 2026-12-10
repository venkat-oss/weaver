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
printf '# no overrides\n' >"$tmp/default.toml"

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
stable, dev = "stable", "development"

def attr(name, stability=stable):
    return {"key": f"demo.{name}", "type": "string", "stability": stability,
            "brief": f"Attribute {name}."}

def bind(name, req):
    return {"ref": f"demo.{name}", "requirement_level": req}

def metric(name, stability, bindings):
    return {"name": f"demo.{name}.duration", "instrument": "histogram", "unit": "s",
            "stability": stability, "brief": f"Metric {name}.",
            "requirement_level": "recommended", "attributes": bindings}

attributes = [attr("promo"), attr("z_condition"), attr("a_development", dev),
              attr("optional"), attr("kept"), attr("defaulted")]
# The conditional binding is reached through a local group, not an inline ref.
group = {"id": "demo.conditions", "visibility": "internal",
         "attributes": [bind("z_condition", {"conditionally_required": "if enabled"})]}
base = [
    metric("positive", stable, [bind("kept", "required"), bind("promo", "opt_in")]),
    metric("negative", stable, [bind("kept", "required")]),
    metric("experimental", dev, []),
]
head = [
    metric("positive", stable, [
        {"ref_group": "demo.conditions"}, bind("promo", "recommended"),
        bind("a_development", "required"), bind("kept", "recommended"),
        bind("optional", "opt_in"), {"ref": "demo.defaulted"},
    ]),
    metric("negative", stable, [bind("kept", "recommended"), bind("optional", "opt_in")]),
    metric("experimental", dev, [bind("a_development", "required")]),
]
for mode, metrics in (
    ("base", base), ("head", head), ("negative", [base[0], *head[1:]]),
    ("removed", [base[0], metric("negative", stable, []), base[2]]),
):
    directory = root / mode
    directory.mkdir()
    (directory / "model.yaml").write_text(json.dumps({
        "file_format": "definition/2", "attributes": attributes,
        "attribute_groups": [group], "metrics": metrics,
    }))
PY

# The focused stock control runs without a checkout of external policies.
# WEAVER_PACKAGES also verifies the public rule directly from its pinned source.
cat >"$tmp/comparison.rego" <<'REGO'
package comparison_after_resolution
import rego.v1

keys(metric) := {attr.key |
    some attr in metric.attributes
    attr.requirement_level != "opt_in"
}

deny contains finding if {
    some prior in data.registry.metrics
    prior.stability == "stable"
    some current in input.registry.metrics
    current.name == prior.name
    added := keys(current) - keys(prior)
    count(added) > 0
    finding := {
        "id": "compatibility_metric_added_attributes",
        "context": {"added_attributes": added},
        "message": sprintf("Metric '%s' cannot change required/recommended attributes (added '%s')", [prior.name, added]),
        "level": "violation",
        "signal_type": "metric",
        "signal_name": prior.name,
    }
}
REGO
if [ -n "${WEAVER_PACKAGES:-}" ]; then
    git -C "$WEAVER_PACKAGES" show \
        40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/backwards-compatibility/compat.rego >"$tmp/comparison.rego"
fi
cat >"$tmp/after.rego" <<'REGO'
package after_resolution
import rego.v1

deny contains finding if {
    some metric in input.registry.metrics
    metric.name == "demo.positive.duration"
    some attr in metric.attributes
    attr.key == "demo.a_development"
    attr.requirement_level == "required"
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
cat >"$tmp/composed.cue" <<'CUE'
package registry

packagePolicy: {
	forbidden_required_metric_attributes: "demo.a_development": true
	exclude: [{
		id:          "forbidden_required_metric_attribute"
		signal_type: "metric"
		signal_name: "demo.experimental.duration"
		context: attr: "demo.a_development"
	}]
}
CUE
printf 'package registry\npackagePolicy: metric_binding_additions: true\n' >"$tmp/policy.cue"
for side in base head negative removed; do
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source: \
        -e registry >"$tmp/$side.json"
    "$cue" import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
expect() {
    label=$1
    want=$2
    shift 2
    rc=0
    "$@" >"$tmp/$label-result.json" || rc=$?
    if [ "$rc" -ne "$want" ]; then
        printf '%s: expected exit %s, got %s\n' "$label" "$want" "$rc" >&2
        cat "$tmp/$label-result.json" >&2
        exit 1
    fi
}
stock_check() {
    side=$1
    shift
    "$stock" --quiet --config "$tmp/default.toml" registry check --v2 -r "$tmp/$side" \
        --baseline-registry "$tmp/base" -p "$tmp/comparison.rego" --diagnostic-format json --diagnostic-stdout "$@"
}
cue_check() {
    side=$1
    shift
    "$native" --quiet --config "$tmp/default.toml" registry check --v2 --cue-file "$tmp/$side.cue" \
        --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout "$@"
}
expect stock-positive 1 stock_check head -p "$tmp/after.rego"
expect cue-positive 1 cue_check head --cue-file "$tmp/composed.cue" --cue-baseline-file "$tmp/base.cue"
expect stock-negative 0 stock_check negative
expect cue-negative 0 cue_check negative --cue-baseline-file "$tmp/base.cue"
# This switch checks no removal rules; never imply that a removed binding is safe.
expect cue-removed 0 cue_check removed --cue-baseline-file "$tmp/base.cue"
expect cue-missing 1 cue_check head
grep -F 'metric_binding_additions_requires_CUE_baseline' "$tmp/cue-missing-result.json" >/dev/null

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])

def findings(case):
    text = (root / f"{case}-result.json").read_text().strip()
    if not text:
        return []
    return [row["error"]["violation"] for row in json.loads(text) if "violation" in row["error"]]

actual = findings("cue-positive")
assert actual == findings("stock-positive"), actual
after, baseline = actual
assert after["id"] == "forbidden_required_metric_attribute", after
assert baseline == {
    "id": "compatibility_metric_added_attributes",
    "signal_name": "demo.positive.duration",
    "signal_type": "metric",
    "level": "violation",
    "type": "PolicyFinding",
    "context": {"added_attributes": ["demo.a_development", "demo.defaulted", "demo.promo", "demo.z_condition"]},
    "message": "Metric 'demo.positive.duration' cannot change required/recommended attributes "
               "(added '{\"demo.a_development\", \"demo.defaulted\", \"demo.promo\", \"demo.z_condition\"}')",
}, baseline
for case in ("stock-negative", "cue-negative", "cue-removed", "cue-missing"):
    assert not findings(case), case
PY
printf '%s\n' 'CUE metric binding additions: matched ordered stock policy findings and scoped negative controls.'
