#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Exercise a pristine stock custom decision with an independent owner-bound package.
set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
stock=${WEAVER:-weaver}
test "$("$stock" --version)" = 'weaver 0.29.0'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fixture=tests/v2_check_entities
touch "$tmp/config.toml"
"$stock" --quiet --config "$tmp/config.toml" registry package --v2 --skip-policies \
    -r "$fixture/dep" --resolved-registry-uri resolved.yaml -o "$tmp/provider" 2>"$tmp/dep.log"
if "$stock" --quiet --config "$tmp/config.toml" registry check --v2 \
    -r "$fixture/main" --diagnostic-format json --diagnostic-stdout >"$tmp/stock.json"; then
    echo 'Stock policy unexpectedly allowed the pristine fixture' >&2
    exit 1
fi

{
    printf 'package registry\n'
    CUE="$cue" cue-native/read-association-provider.sh "$tmp/provider"
} >"$tmp/provider.cue"
"$cue" export cue-native/registry.cue cue-native/import-v2.cue "$fixture/main/registry.yaml" \
    -l source: -e registry >"$tmp/model.json"
"$cue" import -p registry -l registry: "$tmp/model.json" -o "$tmp/model.cue"
cat >"$tmp/pin.cue" <<'CUE'
package registry
registry: association_provider: "https://example.com/entities-dep/1.0.0"
publication: {schema_url: "https://example.com/entities-main/1.0.0", stability: "development"}
CUE
cat >"$tmp/policy.cue" <<'CUE'
package registry
packagePolicy: rules: unstable_entity_association: {
    select: {kind: "stable_metric_external_entity", owner: "https://example.com/entities-dep/1.0.0"}
    diagnostic: {level: "violation", message: "Stable signal"}
}
CUE
snapshot() {
    action=$1
    shift
    "$cue" "$action" cue-native/registry.cue cue-native/materialized.cue cue-native/package-policy.cue \
        "$tmp/model.cue" "$tmp/pin.cue" "$@"
}
snapshot vet -c "$tmp/provider.cue" "$tmp/policy.cue"
snapshot export "$tmp/provider.cue" "$tmp/policy.cue" -e packageFindings >"$tmp/native.json"
snapshot export "$tmp/provider.cue" "$tmp/policy.cue" -e resolvedRegistry.external_entities >"$tmp/observed.json"

sed 's|provenance: source: .*|provenance: source: "https://example.com/wrong/1.0.0"|' \
    "$tmp/provider.cue" >"$tmp/wrong-provenance.cue"
sed '/stability_evidence: {/,+3d' "$tmp/provider.cue" >"$tmp/without-stability.cue"
sed 's|entities-dep/1.0.0|other/1.0.0|' "$tmp/policy.cue" >"$tmp/wrong-owner.cue"
if snapshot vet -c "$tmp/wrong-provenance.cue" "$tmp/policy.cue" 2>"$tmp/provenance.err"; then
    echo 'Accepted stability from a contradictory package owner' >&2
    exit 1
fi
if snapshot vet -c "$tmp/without-stability.cue" "$tmp/policy.cue" 2>"$tmp/missing.err"; then
    echo 'Treating missing evidence as allowed is not supported' >&2
    exit 1
fi
grep -q 'missing observed stability' "$tmp/missing.err"
if snapshot vet -c "$tmp/provider.cue" "$tmp/wrong-owner.cue" 2>"$tmp/owner.err"; then
    echo 'Accepted a stability policy pinned to an unobserved owner' >&2
    exit 1
fi
grep -q 'requires an exact direct provider owner' "$tmp/owner.err"
# Stable evidence controls the decision, not the identity attribute's stability.
sed 's/value: "development"/value: "stable"/' "$tmp/provider.cue" >"$tmp/stable-provider.cue"
snapshot export "$tmp/stable-provider.cue" "$tmp/policy.cue" -e packageFindings >"$tmp/stable.json"

if [ -n "${WEAVER_CLI:-}" ]; then
    status=0
    "$WEAVER_CLI" --quiet --config "$tmp/config.toml" registry package --v2 \
        --cue-file "$tmp/model.cue" --cue-file "$tmp/pin.cue" --cue-file "$tmp/provider.cue" \
        --cue-policy-file "$tmp/policy.cue" --diagnostic-format json --diagnostic-stdout \
        --resolved-registry-uri resolved.yaml -o "$tmp/absent/out" >"$tmp/cli.json" || status=$?
    test "$status" = 1
    test ! -e "$tmp/absent"
fi
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def read(label):
    return json.loads((root / (label + ".json")).read_text())
def finding(row):
    return {k: row.get(k) for k in ("id", "level", "message", "signal_name", "signal_type", "context")}
def diagnostics(label):
    return [finding(r["error"]["violation"]) for r in read(label) if "violation" in r["error"]]
stock = diagnostics("stock")
assert stock == list(map(finding, read("native"))) and len(stock) == 1
assert stock[0]["context"] == {"entity_type": "host", "entity_stability": "development"}
assert read("stable") == []
owner = "https://example.com/entities-dep/1.0.0"
observed = read("observed")[owner]
assert observed["host"]["stability_evidence"] == {"value": "development", "provenance": {"source": owner}}
assert observed["service"]["stability_evidence"] == {"value": "stable", "provenance": {"source": owner}}
if (root / "cli.json").exists():
    assert diagnostics("cli") == stock
PY
