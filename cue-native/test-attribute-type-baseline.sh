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
printf '# no overrides\n' >"$tmp/default.toml"

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def enum(*members):
    return {"members": [{"id": m, "value": m, "stability": "stable"} for m in members]}

cases = [
    ("shape", "int", "int[]"),
    ("element", "string[]", "int[]"),
    ("template", "any", "template[string]"),
    ("to_enum", "string", enum("a")),
    ("from_enum", enum("a"), "string"),
    ("from_empty", enum(), "string"),
    ("to_empty", "string", enum()),
    ("empty_to_enum", enum(), enum("a")),
    ("enum_to_empty", enum("a"), enum()),
]
controls = [
    ("same_enum", enum("a"), enum("a", "b")),
    ("same", "string[]", "string[]"),
    ("development", "int", "int[]"),
]
for side, report_changes in (("base", False), ("head", True), ("negative", False)):
    directory = root / side
    directory.mkdir()
    attrs = [
        {
            "key": f"demo.{name}",
            "type": after if report_changes or (side == "negative" and (name, before, after) in controls) else before,
            "stability": "development" if name == "development" else "stable",
            "brief": f"Attribute {name}.",
        }
        for name, before, after in cases + controls
    ]
    (directory / "model.yaml").write_text(json.dumps({"file_format": "definition/2", "attributes": attrs}))
PY

# WEAVER_PACKAGES optionally selects the unmodified public comparison policy.
cat >"$tmp/comparison.rego" <<'REGO'
package comparison_after_resolution
import rego.v1

tag(attr) := "enum" if count(attr.type.members) > 0
else := attr.type

old_text("enum") := "enum"
old_text(t) := sprintf("'%s'", [t]) if t != "enum"

deny contains finding if {
    some prior in data.registry.attributes
    prior.stability == "stable"
    some current in input.registry.attributes
    prior.key == current.key
    before := tag(prior)
    after := tag(current)
    before != after
    finding := {
        "id": "compatibility_stable_attribute_changed_type",
        "context": {"attribute_key": prior.key, "previous_attribute_type": before, "attribute_type": after},
        "message": sprintf("Attribute '%s' was %s, but has new type '%s'", [prior.key, old_text(before), after]),
        "level": "violation",
    }
}
REGO
if [ -n "${WEAVER_PACKAGES:-}" ]; then
    git -C "$WEAVER_PACKAGES" show \
        40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/backwards-compatibility/compat.rego >"$tmp/comparison.rego"
fi

printf 'package registry\npackagePolicy: attribute_type_changes: true\n' >"$tmp/policy.cue"
for side in base head negative; do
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
    "$stock" --quiet --config "$tmp/default.toml" registry check --v2 -r "$tmp/$1" \
        --baseline-registry "$tmp/base" -p "$tmp/comparison.rego" --diagnostic-format json --diagnostic-stdout
}
native_check() {
    side=$1
    shift
    "$native" --quiet --config "$tmp/default.toml" registry check --v2 --cue-file "$tmp/$side.cue" \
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
for side in head negative; do
    project "$side" "$tmp/facts.cue" -e packageFindings >"$tmp/projection-$side.json"
done
if project head -e packageFindings >"$tmp/missing.out" 2>"$tmp/missing.err"; then
    echo "Attribute type rule accepted a missing baseline" >&2
    exit 1
fi
grep -F '_policy_requires_CUE_baseline' "$tmp/missing.err" >/dev/null
project head -e policyPreflight >"$tmp/preflight.json"
if [ "$mode" != --projection-only ]; then
    expect native-head 1 native_check head --cue-baseline-file "$tmp/base.cue"
    expect native-negative 0 native_check negative --cue-baseline-file "$tmp/base.cue"
    expect forged 1 native_check head --cue-file "$tmp/facts.cue"
    grep -F 'attribute_type_changes_requires_CUE_baseline' "$tmp/forged-result.json" >/dev/null
fi

python3 - "$tmp" "$mode" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def findings(which):
    raw = (root / f"{which}-result.json").read_text().strip()
    return [row["error"]["violation"] for row in json.loads(raw or "[]") if "violation" in row["error"]]

for side in ("head", "negative"):
    expected = findings(f"stock-{side}")
    if not sys.argv[2]:
        assert findings(f"native-{side}") == expected
    projected = json.loads((root / f"projection-{side}.json").read_text())
    assert projected == [
        {k:v for k,v in item.items() if k not in ("type", "signal_name", "signal_type")}
        for item in expected
    ], (side, projected, expected)
    if side == "negative":
        assert not expected
        continue
    assert len(expected) == 9 and all(f["id"] == "compatibility_stable_attribute_changed_type" for f in expected)
    indexed = {f["context"]["attribute_key"]: f for f in expected}
    assert indexed["demo.shape"]["context"]["attribute_type"] == "int[]"
    assert indexed["demo.from_empty"]["context"]["previous_attribute_type"] == {"members": []}
    assert indexed["demo.to_empty"]["context"]["attribute_type"] == {"members": []}
    assert indexed["demo.enum_to_empty"]["message"] == \
        "Attribute 'demo.enum_to_empty' was enum, but has new type '{\"members\": []}'"
assert json.loads((root / "preflight.json").read_text())["required_baseline_rules"] == ["attribute_type_changes"]
PY
printf '%s\n' 'CUE attribute type baseline: exact stock diagnostics for named, nonempty enum, and empty enum boundaries.'
