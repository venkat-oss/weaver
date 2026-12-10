#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?A local checkout of the pinned Weaver Packages oracle is required}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
git -C "$packages" archive "$pin" policies/check/naming_conventions diagnostic_templates | tar -xf - -C "$tmp"
source="$tmp/policies/check/naming_conventions"
case_dir="$source/tests/reference_attribute_violations"
printf '# Isolated configuration.\n' > "$tmp/weaver.toml"
printf 'package registry\npackagePolicy: reference_attributes: true\n' > "$tmp/policy.cue"
mkdir "$tmp/control" "$tmp/scope"
cp "$source/reference_attributes.rego" "$tmp/scope"
cat >"$tmp/control/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: check.payload
    type: string
    brief: Base payload with explicit false.
    stability: development
    annotations: {value: {unbounded_size: false}}
  - key: check.payload_ref
    type: string
    brief: Reference to the payload.
    stability: development
  - key: check.enum_ref
    type:
      members:
        - {id: first, value: 'quoted " text', stability: stable, brief: First.}
        - {id: large, value: 9007199254740993, stability: development, note: Exactly.}
    brief: Reference with invalid enum type.
    stability: development
  - key: check.no_base_ref
    type: string
    brief: Deprecated reference still needs a counterpart.
    stability: development
    deprecated: {reason: obsoleted, note: Old.}
spans:
  - type: check.base
    brief: Base span.
    note: Parent note.
    stability: development
    kind: client
    name: {note: Span name.}
    attributes:
      - {ref: check.payload, requirement_level: opt_in}
      - {ref: check.payload_ref, requirement_level: opt_in}
span_refinements:
  - id: check.change
    ref: check.base
    brief: Refines the text.
    note: ''
    stability: stable
    attributes: [{unref: check.payload}]
  - id: check.deprecated
    ref: check.base
    brief: Deprecates the span and removes the base.
    deprecated: {reason: obsoleted, note: Old span.}
    attributes: [{unref: check.payload}]
  - id: check.inherit
    ref: check.base
    brief: ''
YAML
check_exit() {
    target_status=$1
    shift
    status=0
    "$@" || status=$?
    test "$status" -eq "$target_status"
}
for name in locked control; do
    input="$case_dir/current"
    active="$source"
    if [ "$name" = control ]; then
        input="$tmp/control"
        active="$tmp/scope"
    fi
    result="$tmp/$name-results"
    mkdir "$result"
    check_exit 1 "$stock" --quiet --config "$tmp/weaver.toml" registry check --v2         -r "$input" -p "$active" --diagnostic-template "$tmp/diagnostic_templates"         --diagnostic-format json --diagnostic-stdout > "$result/stock.json"
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$input/model.yaml"         -l source: -e registry > "$result/imported.json"
    "$cue" import -p registry -l registry: "$result/imported.json" -o "$result/imported.cue"
    "$cue" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue         "$result/imported.cue" "$tmp/policy.cue"
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue         "$result/imported.cue" "$tmp/policy.cue" -e packageFindings > "$result/cue.json"
    "$cue" export cue-native/registry.cue "$result/imported.cue"         -e resolvedRegistry.refinements.spans > "$result/refinements.json"
    if [ "${WEAVER_REFERENCE_PROJECTION_ONLY:-0}" != 1 ]; then
        check_exit 1 "$native" --quiet --config "$tmp/weaver.toml" registry check --v2             --cue-file "$result/imported.cue" --cue-policy-file "$tmp/policy.cue"             --diagnostic-format json --diagnostic-stdout > "$result/native.json"
        check_exit 1 "$native" --quiet --config "$tmp/weaver.toml" registry package --v2             --cue-file "$result/imported.cue" --cue-file cue-native/testdata/package/publication.cue             --cue-policy-file "$tmp/policy.cue" --resolved-registry-uri resolved.yaml             --diagnostic-format json --diagnostic-stdout -o "$result/absent/path" > "$result/package-error.json"
        grep -F 'naming_convention_signal_ref_missing_base' "$result/package-error.json" >/dev/null
        test ! -e "$result/absent"
    fi
done
"$stock" --quiet --config "$tmp/weaver.toml" registry resolve --v2 -r "$tmp/control" --skip-policies     --format json > "$tmp/control-results/resolved-stock.json" 2>"$tmp/control-results/resolved-stock.log"
python3 - "$tmp" "$case_dir" <<'PY'
from pathlib import Path
import json, sys
root, case = map(Path, sys.argv[1:])
def read(path):
    return json.loads(path.read_text())
def findings(path):
    return [x["error"]["violation"] for x in read(path) if "violation" in x["error"]]
def canonical(rows):
    return sorted(json.dumps({k: v for k, v in row.items() if k != "type" and v is not None},
                             sort_keys=True) for row in rows)
for name, count in (("locked", 11), ("control", 5)):
    out = root / f"{name}-results"
    stock = findings(out / "stock.json")
    assert len(stock) == count, (name, stock)
    if name == "locked":
        assert canonical(stock) == canonical(findings(case / "expected-diagnostic-output.json"))
    else:
        assert {x["signal_name"] for x in stock if x["signal_name"]} == {"check.change"}
        assert [x["context"]["attribute_type"]["members"][1]["value"] for x in stock
                if x["id"] == "naming_convention_attribute_ref_type_violation"] == [9007199254740993]
        resolved = read(out / "refinements.json")
        stock_spans = {x["id"]: x for x in read(out / "resolved-stock.json")["refinements"]["spans"]}
        for span in ("check.change", "check.deprecated", "check.inherit"):
            for field in ("brief", "note", "stability", "deprecated"):
                native = resolved[span]["resolved"].get(field)
                stock_field = stock_spans[span].get(field)
                if span == "check.change" and field == "note":
                    # Forge omits a cleared note on output; the authored model still carries it.
                    assert native == "" and not stock_field, (native, stock_field)
                else:
                    assert native == stock_field, (span, field, native, stock_field)
        assert resolved["check.inherit"]["declaration"]["brief"] == ""
        assert "note" in resolved["check.change"]["declaration"]
        assert "note" not in resolved["check.inherit"]["declaration"]
    assert canonical(stock) == canonical(read(out / "cue.json")), name
    if (out / "native.json").exists():
        assert canonical(stock) == canonical(findings(out / "native.json")), name
PY
printf '%s\n' 'CUE reference attributes: locked findings, enum numerics, and effective refinement bindings match stock.'
