#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
mode=${1:-}
if [ "$#" -gt 1 ] || { [ -n "$mode" ] && [ "$mode" != --projection-only ]; }; then
    printf 'Usage: %s [--projection-only]\n' "$0" >&2
    exit 2
fi
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
printf '# no overrides\n' >"$tmp/config.toml"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
def attr(key, stability="stable"):
    return dict(key=key, brief=f"Binding {key}.", type="string", stability=stability)
def ref(key, level=None):
    return dict(ref=key, **({"requirement_level": level} if level is not None else {}))
def event(name, stability, attrs):
    return dict(name=name, stability=stability, brief=f"Event {name}.",
                requirement_level="recommended", attributes=attrs)
attrs = [attr("demo.optional_dev", "development"), attr("demo.conditional"),
         attr("demo.default"), attr("demo.retained"), attr("demo.added")]
prior = [ref("demo.retained", "required"), ref("demo.default"),
         ref("demo.optional_dev", "opt_in"),
         ref("demo.conditional", {"conditionally_required": "if enabled"})]
changed = [ref("demo.retained", "recommended"), ref("demo.added", "opt_in")]
for side, attrs_stable, attrs_dev in (
    ("base", prior, [ref("demo.optional_dev", "required")]),
    ("head", changed, []),
    ("negative", changed + prior[1:], []),
    ("removed", None, []),
):
    d = root / side
    d.mkdir()
    (d / "model.yaml").write_text(json.dumps(dict(file_format="definition/2", attributes=attrs,
        events=([event("demo.change", "stable", attrs_stable)] if attrs_stable is not None else [])
               + [event("demo.experimental", "development", attrs_dev)])))
PY
cat >"$tmp/comparison.rego" <<'REGO'
package comparison_after_resolution
import rego.v1

deny contains finding if {
    some event in data.registry.events
    event.stability == "stable"
    some nevent in input.registry.events
    event.name == nevent.name
    baseline_attributes := { attr.key |
        some attr in event.attributes
    }
    new_attributes := { attr.key |
        some attr in nevent.attributes
    }
    missing_attributes := baseline_attributes - new_attributes
    count(missing_attributes) > 0
    finding := {
        "id": "compatibility_event_dropped_attributes",
        "context": {"missing_attributes": missing_attributes},
        "message": sprintf("Event '%s' cannot remove stable attributes (missing '%s')", [event.name, missing_attributes]),
        "level": "violation",
        "signal_type": "event",
        "signal_name": event.name,
    }
}
REGO
if [ -n "${WEAVER_PACKAGES:-}" ]; then
    git -C "$WEAVER_PACKAGES" show \
        40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/backwards-compatibility/compat.rego >"$tmp/comparison.rego"
fi
printf 'package registry\npackagePolicy: event_binding_removals: true\n' >"$tmp/policy.cue"
for side in base head negative removed; do
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml" -l source: \
        -e registry >"$tmp/$side.json"
    "$cue" import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
"$cue" export cue-native/registry.cue cue-native/policy-baseline.cue "$tmp/base.cue" \
    -e policyBaselineFacts >"$tmp/baseline-facts.json"
{
    printf 'package registry\n_policyBaselineFacts: close('
    tr -d '\n' <"$tmp/baseline-facts.json"
    printf ')\n'
} >"$tmp/facts.cue"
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
    "$stock" --quiet --config "$tmp/config.toml" registry check --v2 -r "$tmp/$1" \
        --baseline-registry "$tmp/base" -p "$tmp/comparison.rego" --diagnostic-format json --diagnostic-stdout
}
native_check() {
    side=$1
    shift
    "$native" --quiet --config "$tmp/config.toml" registry check --v2 --cue-file "$tmp/$side.cue" \
        --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout "$@"
}
project() {
    side=$1
    shift
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$tmp/$side.cue" "$tmp/policy.cue" "$@"
}
expect stock-head 1 stock_check head
expect stock-negative 0 stock_check negative
# Whole-event removal is a distinct public rule, not this scoped rule.
if [ -n "${WEAVER_PACKAGES:-}" ]; then
    expect stock-removed 1 stock_check removed
else
    expect stock-removed 0 stock_check removed
fi
for side in head negative removed; do
    project "$side" "$tmp/facts.cue" -e packageFindings >"$tmp/projection-$side.json"
done
if project head -e packageFindings >"$tmp/missing.out" 2>"$tmp/missing.err"; then
    echo "Event binding removal rule accepted a missing baseline" >&2
    exit 1
fi
grep -F '_policy_requires_CUE_baseline' "$tmp/missing.err" >/dev/null
project head -e policyPreflight >"$tmp/preflight.json"
if [ "$mode" != --projection-only ]; then
    expect native-head 1 native_check head --cue-baseline-file "$tmp/base.cue"
    expect native-negative 0 native_check negative --cue-baseline-file "$tmp/base.cue"
    expect native-removed 0 native_check removed --cue-baseline-file "$tmp/base.cue"
    expect forged 1 native_check head --cue-file "$tmp/facts.cue"
    grep -F 'event_binding_removals_requires_CUE_baseline' "$tmp/forged-result.json" >/dev/null
fi
python3 - "$tmp" "$mode" <<'PY'
import json
import os
from pathlib import Path
import sys

root = Path(sys.argv[1])
def findings(which):
    text = (root / f"{which}-result.json").read_text().strip()
    return [row["error"]["violation"] for row in json.loads(text or "[]") if "violation" in row["error"]]

keys = ["demo.conditional", "demo.default", "demo.optional_dev"]
expected = dict(id="compatibility_event_dropped_attributes", context=dict(missing_attributes=keys),
                message="Event 'demo.change' cannot remove stable attributes "
                        "(missing '{\"demo.conditional\", \"demo.default\", \"demo.optional_dev\"}')",
                level="violation", signal_type="event", signal_name="demo.change")
stock = [{"type": "PolicyFinding", **expected}]
assert findings("stock-head") == stock, findings("stock-head")
assert findings("stock-negative") == []
assert [f["id"] for f in findings("stock-removed")] == (
    ["compatibility_event_missing"] if os.getenv("WEAVER_PACKAGES") else [])
assert json.loads((root / "projection-head.json").read_text()) == [expected]
assert json.loads((root / "projection-negative.json").read_text()) == []
assert json.loads((root / "projection-removed.json").read_text()) == []
assert json.loads((root / "preflight.json").read_text())["required_baseline_rules"] == ["event_binding_removals"]
if not sys.argv[2]:
    assert findings("native-head") == stock
    assert findings("native-negative") == []
    assert findings("native-removed") == []
PY
printf '%s\n' 'CUE event binding removal: exact stock rule for stable events, all bound keys, and independent baseline.'
