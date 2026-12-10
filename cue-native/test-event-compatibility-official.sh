#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Exact locked stock event-family policy findings, plus a separate successful control.
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != --projection-only ]; }; then
    echo "Usage: $0 [--projection-only]" >&2
    exit 2
fi
if [ -z "${WEAVER_PACKAGES:-}" ]; then
    echo "Set WEAVER_PACKAGES to the pinned weaver-packages worktree to run this qualification."
    exit 0
fi
mode=${1:-}
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
native=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null
path=policies/check/backwards-compatibility
git -C "$WEAVER_PACKAGES" archive 40f160908195fe8042daeaddfdc6e7e2036aa986 "$path" | tar -x -C "$tmp"
printf '# no overrides\n' >"$tmp/config.toml"
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: {
    event_binding_removals: true
    event_removals: true
    event_stability_changes: true
}
CUE
expect() {
    expected=$1
    output=$2
    shift 2
    rc=0
    "$@" >"$output" || rc=$?
    if [ "$rc" != "$expected" ]; then
        printf '%s: expected exit %s, got %s\n' "$output" "$expected" "$rc" >&2
        cat "$output" >&2
        exit 1
    fi
}
for case in events event_refinement_exceptions; do
    fixture=$tmp/$path/tests/$case
    for side in base current; do
        "$cue" export cue-native/registry.cue cue-native/import-v2.cue \
            "$fixture/$side/model.yaml" -l source: -e registry >"$tmp/$side.json"
        "$cue" import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue" --force
        "$cue" vet -c cue-native/registry.cue "$tmp/$side.cue"
    done
    "$cue" export cue-native/registry.cue cue-native/policy-baseline.cue "$tmp/base.cue" \
        -e policyBaselineFacts >"$tmp/facts.json"
    {
        printf 'package registry\n_policyBaselineFacts: close('
        tr -d '\n' <"$tmp/facts.json"
        printf ')\n'
    } >"$tmp/facts.cue"
    expect 1 "$tmp/stock.json" "$stock" --quiet --config "$tmp/config.toml" registry check --v2 \
        -r "$fixture/current" --baseline-registry "$fixture/base" -p "$tmp/$path" \
        --diagnostic-format json --diagnostic-stdout
    "$cue" export cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$tmp/current.cue" "$tmp/policy.cue" "$tmp/facts.cue" -e packageFindings >"$tmp/projection.json"
    if [ "$mode" != --projection-only ]; then
        expect 1 "$tmp/native.json" "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
            --cue-file "$tmp/current.cue" --cue-baseline-file "$tmp/base.cue" \
            --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout
        expect 0 "$tmp/native-control.json" "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
            --cue-file "$tmp/base.cue" --cue-baseline-file "$tmp/base.cue" \
            --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout
        expect 1 "$tmp/native-no-baseline.json" "$native" --quiet --config "$tmp/config.toml" registry check --v2 \
            --cue-file "$tmp/current.cue" --cue-policy-file "$tmp/policy.cue" \
            --diagnostic-format json --diagnostic-stdout
        grep -F 'event_binding_removals_requires_CUE_baseline' "$tmp/native-no-baseline.json" >/dev/null
    fi
    python3 - "$fixture" "$tmp" "$mode" <<'PY'
import json
from pathlib import Path
import sys

fixture, tmp = map(Path, sys.argv[1:3])
def read(path):
    return json.loads(path.read_bytes())
def normalized(rows):
    results = []
    for row in rows:
        item = dict(row)
        if item.get("type") == "PolicyFinding":
            item.pop("type")
        if item.get("context") in (None, {}):
            item.pop("context", None)
        results.append(item)
    return sorted(json.dumps(row, sort_keys=True) for row in results)
def findings(rows):
    return [r["error"]["violation"] for r in rows if
            r.get("error", {}).get("violation", {}).get("type") == "PolicyFinding"]
expected = normalized(findings(read(fixture / "expected-diagnostic-output.json")))
assert len(expected) == (3 if fixture.name == "events" else 6), expected
for name, items in [
    ("stock", findings(read(tmp / "stock.json"))),
    ("CUE projection", read(tmp / "projection.json")),
    *(([("native CLI", findings(read(tmp / "native.json")))] if not sys.argv[3] else [])),
]:
    assert normalized(items) == expected, (fixture.name, name, normalized(items), expected)
PY
done
echo 'Exact stock event compatibility findings match the pinned official events and event-refinement exception cases.'
