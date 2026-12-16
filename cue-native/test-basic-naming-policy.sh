#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
if [ -n "${WEAVER_PACKAGES_ARCHIVE:-}" ]; then
    printf '%s  %s\n' "7aa164e63a8386ce6b3d8a2a0b27f8cdf55a44f1913eb7604c82b0fec1b08344" \
        "$WEAVER_PACKAGES_ARCHIVE" | sha256sum -c --status
    top="opentelemetry-weaver-packages-$pin"
    tar --strip-components=1 -xzf "$WEAVER_PACKAGES_ARCHIVE" -C "$tmp" \
        "$top/policies/check/naming_conventions" "$top/diagnostic_templates"
else
    packages=${WEAVER_PACKAGES:?A local checkout of the pinned Weaver Packages oracle is required}
    git -C "$packages" archive "$pin" policies/check/naming_conventions diagnostic_templates | tar -xf - -C "$tmp"
fi
source="$tmp/policies/check/naming_conventions"
printf '# Isolated configuration.\n' >"$tmp/weaver.toml"
mkdir "$tmp/control" "$tmp/rules"
cp "$source/names.rego" "$source/attribute_types.rego" "$source/metric_brief_format.rego" "$tmp/rules"
cat >"$tmp/control/model.yaml" <<'YAML'
file_format: definition/2
attributes:
  - key: unqualified
    stability: stable
    deprecated: {reason: obsoleted, note: Legacy identity.}
    type: string
    brief: Legacy identity.
  - key: demo.payload
    type: any
    stability: stable
    brief: An arbitrary payload.
spans:
  - type: demo.span
    kind: client
    name: {note: A span.}
    stability: stable
    brief: A span.
    attributes: [{ref: demo.payload}]
events:
  - name: demo.event
    stability: stable
    brief: An event.
    attributes: [{ref: demo.payload}]
entities:
  - type: demo.entity
    stability: stable
    brief: An entity.
    identity: [{ref: unqualified}]
    description: [{ref: demo.payload}]
YAML
check_exit() {
    target_status=$1
    shift
    status=0
    "$@" || status=$?
    test "$status" -eq "$target_status"
}
for name in names_violations attribute_complex_type_violation all_valid control; do
    input="$source/tests/$name/current"
    active="$source"
    expected=1
    case "$name" in
      names_violations) flags='name_format: true, metric_brief_period: true' ;;
      attribute_complex_type_violation) flags='complex_attribute_usage: true' ;;
      all_valid) expected=0; flags='name_format: true, metric_brief_period: true, complex_attribute_usage: true' ;;
      control)
        input="$tmp/control"
        active="$tmp/rules"
        flags='name_format: true, metric_brief_period: true, complex_attribute_usage: true'
        ;;
    esac
    result="$tmp/$name-results"
    mkdir "$result"
    printf 'package registry\npackagePolicy: {%s}\n' "$flags" >"$result/policy.cue"
    "$cue" export cue-native/registry.cue cue-native/import-v2.cue "$input/model.yaml" \
        -l source: -e registry >"$result/imported.json"
    "$cue" import -p registry -l registry: "$result/imported.json" -o "$result/imported.cue"
    "$cue" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$result/imported.cue" "$result/policy.cue"
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$result/imported.cue" "$result/policy.cue" -e packageFindings >"$result/projected.json"
    check_exit "$expected" "$stock" --quiet --config "$tmp/weaver.toml" registry check --v2 \
        -r "$input" -p "$active" --diagnostic-template "$tmp/diagnostic_templates" \
        --diagnostic-format json --diagnostic-stdout >"$result/stock.json"
    if [ "${WEAVER_BASIC_NAMING_PROJECTION_ONLY:-0}" != 1 ]; then
        check_exit "$expected" "$native" --quiet --config "$tmp/weaver.toml" registry check --v2 \
            --cue-file "$result/imported.cue" --cue-policy-file "$result/policy.cue" \
            --diagnostic-format json --diagnostic-stdout >"$result/native.json"
        if [ "$name" = control ]; then
            check_exit 1 "$native" --quiet --config "$tmp/weaver.toml" registry package --v2 \
                --cue-file "$result/imported.cue" --cue-file cue-native/testdata/package/publication.cue \
                --cue-policy-file "$result/policy.cue" --resolved-registry-uri resolved.yaml \
                --diagnostic-format json --diagnostic-stdout -o "$result/absent/path" >"$result/package-error.json"
            grep -F 'naming_convention_attribute_complex_type_violation' "$result/package-error.json" >/dev/null
            test ! -e "$result/absent"
        fi
    fi
done
python3 - "$tmp" "$source" <<'PY'
from pathlib import Path
import json, sys
root, source = map(Path, sys.argv[1:])
def read(path):
    return json.loads(path.read_text() or "[]")
def findings(path):
    return [x["error"]["violation"] for x in read(path) if "violation" in x["error"]]
def normalize(rows):
    return sorted(json.dumps({k: v for k, v in row.items() if k != "type" and v is not None},
                             sort_keys=True) for row in rows)
for case, expected_count in (("names_violations", 7), ("attribute_complex_type_violation", 3),
                             ("all_valid", 0), ("control", 1)):
    path = root / f"{case}-results"
    stock = findings(path / "stock.json")
    assert len(stock) == expected_count, (case, stock)
    if case == "control":
        assert stock[0]["id"] == "naming_convention_attribute_complex_type_violation", stock
        assert stock[0]["signal_name"] == "demo.entity" and "used in description" in stock[0]["message"], stock
    else:
        assert normalize(stock) == normalize(findings(source / "tests" / case / "expected-diagnostic-output.json")), case
    assert normalize(stock) == normalize(read(path / "projected.json")), case
    if (path / "native.json").exists():
        assert normalize(stock) == normalize(findings(path / "native.json")), case
PY
printf '%s\n' 'CUE scoped naming: two locked denial cases plus valid and typed-use controls match stock.'
