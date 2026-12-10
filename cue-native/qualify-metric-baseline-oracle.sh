#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
if [ "$#" -ne 1 ]; then
    echo "Usage: WEAVER=/path/to/stock-weaver $0 WEAVER_PACKAGES_CHECKOUT" >&2
    exit 2
fi
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
native=$(realpath "${WEAVER_CLI:-target/debug/weaver}")
module=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
test "$("$stock" --version)" = "weaver 0.29.0"
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
policy=policies/check/backwards-compatibility
git -C "$1" archive "$pin" buildscripts diagnostic_templates "$policy" >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
cd "$tmp/$policy"
export WEAVER="$stock"
unset UPDATE_EXPECTED
bash ../../../buildscripts/test_weaver_policies.sh --test metrics >"$tmp/stock.log" 2>&1 || {
    cat "$tmp/stock.log" >&2
    exit 1
}
grep -F 'PASS: tests/metrics - Diagnostic Output matches expected output.' "$tmp/stock.log" >/dev/null
fixture=$PWD/tests/metrics
for side in base current; do
    # The public fixture's alpha metric changes only stability, not shape.
    # It is outside the two selected rules and the bounded native import vocabulary.
    sed 's/stability: alpha$/stability: development/' "$fixture/$side/model.yaml" >"$tmp/$side.yaml"
    cue export "$module/registry.cue" "$module/import-v2.cue" "$tmp/$side.yaml" \
        -l source: -e registry >"$tmp/$side.json"
    cue import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
printf 'package registry\npackagePolicy: metric_shape_changes: true\n' >"$tmp/policy.cue"
if "$native" --quiet registry check --v2 --cue-file "$tmp/current.cue" \
    --cue-baseline-file "$tmp/base.cue" --cue-policy-file "$tmp/policy.cue" \
    --diagnostic-format json --diagnostic-stdout >"$tmp/observed"; then
    echo "Native check accepted changed shape for a stable metric" >&2
    exit 1
fi
python3 - "$fixture/expected-diagnostic-output.json" "$tmp/observed" <<'PYTHON'
import json
import sys

def findings(path):
    with open(path) as stream:
        rows = json.load(stream)
    return sorted((row["error"]["violation"] for row in rows), key=lambda finding: finding["id"])

scope = {"compatibility_metric_changed_instrument", "compatibility_metric_changed_unit"}
expected = [f for f in findings(sys.argv[1]) if f["id"] in scope]
actual = findings(sys.argv[2])
assert {finding["id"] for finding in expected} == scope
assert actual == expected, (actual, expected)
PYTHON
printf '%s\n' "Metric baseline check: exact public stock unit and instrument findings matched."
