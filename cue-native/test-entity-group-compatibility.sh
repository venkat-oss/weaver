#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
cue_bin=${CUE:-cue}
native=${WEAVER_CLI:-target/debug/weaver}
packages=${WEAVER_PACKAGES:?pinned packages checkout is required}
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
test "$("$stock" --version)" = 'weaver 0.29.0'
git -C "$packages" archive "$pin" policies/check/backwards-compatibility diagnostic_templates >"$tmp/archive.tar"
tar -xf "$tmp/archive.tar" -C "$tmp"
policy="$tmp/policies/check/backwards-compatibility"
printf '# Isolated config.\n' >"$tmp/config.toml"
test_code() {
    expected=$1
    shift
    actual=0
    "$@" || actual=$?
    test "$expected" -eq "$actual"
}
import_side() {
    "$cue_bin" export cue-native/registry.cue cue-native/import-v2.cue "$1" -l source: -e registry >"$tmp/import.json"
    "$cue_bin" import -p registry -l registry: "$tmp/import.json" -o "$2"
}
for name in entities attribute_groups; do
    rule=entity_compatibility
    if [ "$name" = attribute_groups ]; then rule=attribute_group_compatibility; fi
    fixture="$policy/tests/$name"
    printf 'package registry\npackagePolicy: %s: true\n' "$rule" >"$tmp/policy.cue"
    import_side "$fixture/base/model.yaml" "$tmp/base.cue"
    import_side "$fixture/current/model.yaml" "$tmp/current.cue"
    test_code 1 "$stock" --quiet --config "$tmp/config.toml" registry check --v2 \
        -r "$fixture/current" --baseline-registry "$fixture/base" -p "$policy" \
        --diagnostic-template "$tmp/diagnostic_templates" --diagnostic-format json --diagnostic-stdout >"$tmp/stock.json"
    if [ "${WEAVER_ENTITY_GROUP_COMPAT_PROJECTION_ONLY:-0}" = 1 ]; then
        "$cue_bin" export cue-native/registry.cue cue-native/policy-baseline.cue "$tmp/base.cue" -e policyBaselineFacts >"$tmp/facts.json"
        { printf 'package registry\n_policyBaselineFacts: close('; cat "$tmp/facts.json"; printf ')\n'; } >"$tmp/facts.cue"
        "$cue_bin" vet -c cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
            "$tmp/current.cue" "$tmp/policy.cue" "$tmp/facts.cue"
        "$cue_bin" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
            "$tmp/current.cue" "$tmp/policy.cue" "$tmp/facts.cue" -e packageFindings >"$tmp/native.json"
    else
        test_code 1 "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
            --cue-file "$tmp/current.cue" --cue-baseline-file "$tmp/base.cue" --cue-policy-file "$tmp/policy.cue" \
            --diagnostic-template "$tmp/diagnostic_templates" --diagnostic-format json --diagnostic-stdout >"$tmp/native.json"
        test_code 1 "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
            --cue-file "$tmp/current.cue" --cue-policy-file "$tmp/policy.cue" \
            --diagnostic-format json --diagnostic-stdout >"$tmp/missing.json"
        grep -F "${rule}_requires_CUE_baseline" "$tmp/missing.json" >/dev/null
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
    return sorted(json.dumps(row,sort_keys=True) for row in findings)
expected, stock, native = map(normalized, sys.argv[1:])
assert len(expected) == 4 and stock == expected and native == expected, (expected, stock, native)
PY
    rm "$tmp/base.cue" "$tmp/current.cue"
done
printf '%s\n' 'Entity and public attribute-group compatibility match pinned stock findings.'
