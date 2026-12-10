#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?A local checkout of the pinned Weaver Packages oracle is required}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
git -C "$packages" show "$pin:policies/check/stability/stability.rego" >"$tmp/stability.rego"
git -C "$packages" show "$pin:policies/check/backwards-compatibility/compat.rego" >"$tmp/compat.rego"
printf '# No overrides.\n' >"$tmp/config.toml"
pub=cue-native/testdata/package/publication.cue
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: signal_binding_stability: true
CUE
cat >"$tmp/compat.cue" <<'CUE'
package registry
packagePolicy: metric_binding_additions: true
CUE
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
levels = {
    "bare": "opt_in",
    "explained": {"opt_in": 'exact "rationale" β'},
    "empty": {"opt_in": ""},
    "recommended": {"recommended": "Recommended for clarity."},
    "conditional": {"conditionally_required": "Required if debug is enabled."},
    "empty_conditional": {"conditionally_required": ""},
    "empty_recommended": {"recommended": ""},
}
(root / "expected.json").write_text(json.dumps(levels))

def metric(name, level):
    return {"name": f"demo.{name}", "instrument": "counter", "unit": "1",
            "stability": "stable", "brief": "Metric example.",
            "attributes": [] if level is None else [
                {"ref": "demo.dev", "requirement_level": level},
            ]}

def registry(m, stability):
    return {"file_format": "definition/2", "attributes": [
        {"key": "demo.dev", "type": "string", "stability": stability,
         "brief": "Example attribute."}], "metrics": m}

for side, stable, entries in [
    ("source", "development", levels.items()),
    ("baseline", "stable", [("bare", None), ("explained", None)]),
    ("additions", "stable", [("bare", levels["bare"]), ("explained", levels["explained"])]),
]:
    registry_dir = root / side
    registry_dir.mkdir()
    document = registry([metric(k, v) for k, v in entries], stable)
    if side == "source":
        members = []
        for name, level in levels.items():
            key = f"demo.readback.{name}"
            document["attributes"].append(
                {"key": key, "type": "string", "stability": "development", "brief": "Readback."})
            members.append({"ref": key, "requirement_level": level})
        document["attribute_groups"] = [{
            "id": "demo.readback", "visibility": "public", "stability": "development",
            "brief": "Requirement readback.", "attributes": members,
        }]
    (registry_dir / "model.yaml").write_text(json.dumps(document))
    (registry_dir / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://test.example/schemas/1.0.0\nstability: stable\n"
    )
for invalid, val in [
    ("ambiguous", {"opt_in": "A", "recommended": "B"}),
    ("extra", {"opt_in": "A", "extra": "B"}),
    ("unknown", {"unknown": "A"}),
    ("wrong-type", {"opt_in": True}),
]:
    (root / f"{invalid}.yaml").write_text(json.dumps(registry(
        [metric(invalid, val)], "development")))
PY
for side in source baseline additions; do
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$tmp/$side/model.yaml"         -l source: -e registry >"$tmp/$side.json"
    "$cue_bin" import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies     -r "$tmp/source" --resolved-registry-uri resolved.yaml -o "$tmp/stock" >"$tmp/stock-package.log" 2>&1
if [ "${WEAVER_REQUIREMENTS_PROJECTION_ONLY:-0}" = 1 ]; then
    cue-native/package.sh "$tmp/native" "$tmp/source.cue" "$pub"
else
    "$native" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies         --cue-file "$tmp/source.cue" --cue-file "$pub" --resolved-registry-uri resolved.yaml -o "$tmp/native"
fi
"$cue_bin" export "$tmp/stock/resolved.yaml" >"$tmp/stock-wire.json"
"$cue_bin" export "$tmp/native/resolved.yaml" >"$tmp/native-wire.json"
for lane in stock native; do
    cue-native/read-group-provider.sh "$tmp/$lane" demo.readback >"$tmp/$lane-readback.cue"
    "$cue_bin" export "$tmp/$lane-readback.cue" -e dependencyInputs.groupProvider >"$tmp/$lane-readback.json"
done
"$cue_bin" export cue-native/registry.cue "$tmp/source.cue" -e resolvedRegistry >"$tmp/model.json"

require_deny() {
    status=0
    "$@" || status=$?
    test "$status" -eq 1
}
require_deny "$stock" --quiet --config "$tmp/config.toml" registry check --v2     -r "$tmp/source" -p "$tmp/stability.rego" --diagnostic-format json --diagnostic-stdout >"$tmp/stock-check.json"
require_deny "$stock" --quiet --config "$tmp/config.toml" registry check --v2     -r "$tmp/additions" --baseline-registry "$tmp/baseline" -p "$tmp/compat.rego"     --diagnostic-format json --diagnostic-stdout >"$tmp/stock-compat.json"
if [ "${WEAVER_REQUIREMENTS_PROJECTION_ONLY:-0}" = 1 ]; then
    for side in source additions; do
        if [ "$side" = source ]; then
            "$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue                 "$tmp/source.cue" "$tmp/policy.cue" -e packageFindings >"$tmp/native-check.json"
        else
            "$cue_bin" export cue-native/registry.cue cue-native/policy-baseline.cue "$tmp/baseline.cue"                 -e policyBaselineFacts >"$tmp/facts.json"
            printf 'package registry\n_policyBaselineFacts: close(' >"$tmp/facts.cue"
            cat "$tmp/facts.json" >>"$tmp/facts.cue"
            printf ')\n' >>"$tmp/facts.cue"
            "$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue                 "$tmp/additions.cue" "$tmp/compat.cue" "$tmp/facts.cue" -e packageFindings >"$tmp/native-compat.json"
        fi
    done
else
    require_deny "$native" --quiet --config "$tmp/config.toml" registry check --v2         --cue-file "$tmp/source.cue" --cue-policy-file "$tmp/policy.cue"         --diagnostic-format json --diagnostic-stdout >"$tmp/native-check.json"
    require_deny "$native" --quiet --config "$tmp/config.toml" registry check --v2         --cue-file "$tmp/additions.cue" --cue-baseline-file "$tmp/baseline.cue" --cue-policy-file "$tmp/compat.cue"         --diagnostic-format json --diagnostic-stdout >"$tmp/native-compat.json"
fi
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
def read(name):
    return json.loads((root / f"{name}.json").read_text())

expected = {f"demo.{k}": v for k, v in read("expected").items()}
assert read("native-wire") == read("stock-wire")
assert read("native-readback") == read("stock-readback")
assert {k: v["requirement_level"] for k, v in read("native-readback")["attributes"].items()} == {
    "demo.readback." + key: value for key, value in read("expected").items()
}
assert {m["name"]: m["attributes"][0]["requirement_level"]
        for m in read("native-wire")["registry"]["metrics"]} == expected
assert {k: v["attributes"]["demo.dev"]["requirement_level"]
        for k, v in read("model")["metrics"].items()} == expected

def findings(name):
    values = []
    for row in read(name):
        value = row.get("error", {}).get("violation", row if "id" in row else None)
        if value:
            values.append(json.dumps({k: v for k, v in value.items() if k != "type"}, sort_keys=True))
    return sorted(values)
for category, ident, names in [
    ("check", "stability_metric_lower_stability_attribute",
     {"demo.recommended", "demo.conditional", "demo.empty_recommended", "demo.empty_conditional"}),
    ("compat", "compatibility_metric_added_attributes", {"demo.explained"}),
]:
    stock = findings(f"stock-{category}")
    native = findings(f"native-{category}")
    assert stock == native, (stock, native)
    rows = [json.loads(row) for row in native]
    assert len(rows) == len(names) and {row["signal_name"] for row in rows} == names, rows
    assert all(row["id"] == ident for row in rows), rows
PY
for invalid in ambiguous extra unknown wrong-type; do
    if cue-native/import-v2.sh "$tmp/$invalid.yaml" >"$tmp/out" 2>"$tmp/error"; then
        printf 'Expected exclusive requirement rejection: %s\n' "$invalid" >&2
        exit 1
    fi
    test ! -s "$tmp/out"
    grep -F 'requirement_level' "$tmp/error" >/dev/null
done
printf '%s\n' 'Structured requirement payloads preserve stock wire shape, and stability/compatibility each match their own opt-in semantics.'
