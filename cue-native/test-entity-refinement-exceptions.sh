#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
cue_bin=${CUE:-cue}
packages=${WEAVER_PACKAGES:?pinned packages checkout is required}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
test "$("$stock" --version)" = 'weaver 0.29.0'
git -C "$packages" archive "$pin" policies/check/backwards-compatibility diagnostic_templates >"$tmp/archive.tar"
tar -xf "$tmp/archive.tar" -C "$tmp"
policy="$tmp/policies/check/backwards-compatibility"
fixture="$policy/tests/entity_refinement_exceptions"
printf '# Isolated config.\n' >"$tmp/config.toml"
printf 'package registry\npackagePolicy: entity_compatibility: true\n' >"$tmp/policy.cue"
test_status() {
    expected=$1
    shift
    actual=0
    "$@" || actual=$?
    test "$expected" -eq "$actual"
}
import_side() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$1" -l source: -e registry >"$tmp/import.json"
    "$cue_bin" import -f -p registry -l registry: "$tmp/import.json" -o "$2"
}
import_side "$fixture/base/model.yaml" "$tmp/base.cue"
import_side "$fixture/current/model.yaml" "$tmp/current.cue"
test_status 1 "$stock" --quiet --config "$tmp/config.toml" registry check --v2 \
    -r "$fixture/current" --baseline-registry "$fixture/base" -p "$policy" \
    --diagnostic-template "$tmp/diagnostic_templates" --diagnostic-format json --diagnostic-stdout >"$tmp/stock.json"
if [ "${WEAVER_ENTITY_REFINEMENT_EXCEPTIONS_PROJECTION_ONLY:-0}" = 1 ]; then
    "$cue_bin" export cue-native/registry.cue cue-native/policy-baseline.cue "$tmp/base.cue" -e policyBaselineFacts >"$tmp/facts.json"
    { printf 'package registry\n_policyBaselineFacts: close('; cat "$tmp/facts.json"; printf ')\n'; } >"$tmp/facts.cue"
    "$cue_bin" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$tmp/current.cue" "$tmp/policy.cue" "$tmp/facts.cue"
    "$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$tmp/current.cue" "$tmp/policy.cue" "$tmp/facts.cue" -e packageFindings >"$tmp/native.json"
else
    test_status 1 "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
        --cue-file "$tmp/current.cue" --cue-baseline-file "$tmp/base.cue" --cue-policy-file "$tmp/policy.cue" \
        --diagnostic-format json --diagnostic-stdout >"$tmp/native.json"
fi
python3 - "$fixture/expected-diagnostic-output.json" "$tmp/stock.json" "$tmp/native.json" <<'PY'
import json, sys
from pathlib import Path
def normalized(path):
    data = json.loads(Path(path).read_text())
    findings = [row['error']['violation'] for row in data if 'violation' in row.get('error', {})] if any(
        'error' in row for row in data) else data
    for finding in findings:
        finding.pop('type', None)
        finding.setdefault('context', {})
    return sorted(json.dumps(row, sort_keys=True) for row in findings)
expected, stock, native = map(normalized, sys.argv[1:])
assert len(expected) == 6 and stock == expected and native == expected, (expected, stock, native)
PY

# Test actual published annotations independently of the locked finding output.
# Keep an inherited stability namespace and explicitly clear one child list.
mkdir "$tmp/source"
python3 - "$fixture/current/model.yaml" "$tmp/source/model.yaml" <<'PY'
import sys
from pathlib import Path
source, target = map(Path, sys.argv[1:])
data = source.read_text()
old = "  - type: base.entity\n    stability: development"
assert data.count(old) == 1
data = data.replace(old, old + "\n    annotations:\n      stability:\n        policy_exceptions: [inherited]")
old = "  - id: entity.missing.unannotated\n    ref: base.entity"
assert data.count(old) == 1
data = data.replace(old, old + "\n    annotations:\n      stability:\n        policy_exceptions: []")
target.write_text(data)
PY
printf 'file_format: definition_manifest/2.0\nschema_url: https://example.test/entities/1.0.0\nstability: stable\n' >"$tmp/source/manifest.yaml"
import_side "$tmp/source/model.yaml" "$tmp/publish.cue"
printf '\npublication: {schema_url: "https://example.test/entities/1.0.0", stability: "stable"}\n' >>"$tmp/publish.cue"
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    -r "$tmp/source" --resolved-registry-uri resolved.yaml -o "$tmp/stock-package" 2>"$tmp/package-warnings"
if [ "${WEAVER_ENTITY_REFINEMENT_EXCEPTIONS_PROJECTION_ONLY:-0}" = 1 ]; then
    "$cue_bin" export cue-native/registry.cue cue-native/package.cue "$tmp/publish.cue" \
        -e publicationArtifacts.resolved >"$tmp/native-wire.json"
else
    "$native" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
        --cue-file "$tmp/publish.cue" --resolved-registry-uri resolved.yaml -o "$tmp/native-package"
    "$cue_bin" export "$tmp/native-package/resolved.yaml" >"$tmp/native-wire.json"
fi
"$cue_bin" export "$tmp/stock-package/resolved.yaml" >"$tmp/stock-wire.json"
"$cue_bin" export cue-native/registry.cue "$tmp/publish.cue" -e resolvedRegistry >"$tmp/canonical.json"
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
load = lambda name: json.loads((root / f"{name}.json").read_bytes())
stock, native = [load(name) for name in ("stock-wire", "native-wire")]
def rows(package):
    catalog = package["attribute_catalog"]
    return {ref["id"]: (ref.get("annotations"), ref["type"], [catalog[i]["key"] for i in ref["identity"]])
            for ref in package["refinements"]["entities"]}
assert rows(stock) == rows(native), (rows(stock), rows(native))
assert rows(native)["migrated.direct"] == ({
    "stability": {"policy_exceptions": ["inherited"]},
    "compatibility": {"policy_exceptions": ["entity_missing"]},
}, "base.entity", ["entity.id"])
assert rows(native)["missing.unannotated"] == ({
    "stability": {"policy_exceptions": []},
}, "base.entity", ["entity.id"])
assert load("canonical")["refinements"]["entities"]["migrated.prefixed"]["sourceID"] == "entity.migrated.prefixed"
PY

printf '%s\n' 'Six locked entity-refinement compatibility findings and ordered annotation inheritance match pinned stock.'
