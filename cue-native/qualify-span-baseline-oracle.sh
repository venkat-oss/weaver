#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

# Compare exact findings against the external public span-refinement corpus.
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
case_name=span_refinement_exceptions
git -C "$1" archive "$pin" buildscripts diagnostic_templates "$policy" >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp"
cd "$tmp/$policy"
export WEAVER="$stock"
unset UPDATE_EXPECTED
bash ../../../buildscripts/test_weaver_policies.sh --test "$case_name" >"$tmp/stock.log" 2>&1 || {
    cat "$tmp/stock.log" >&2
    exit 1
}
grep -F "PASS: tests/$case_name - Diagnostic Output matches expected output." "$tmp/stock.log" >/dev/null
fixture=$PWD/tests/$case_name
for side in base current; do
    cue vet -c "$module/registry.cue" "$module/import-v2.cue" "$fixture/$side/model.yaml" -l source:
    cue export "$module/registry.cue" "$module/import-v2.cue" "$fixture/$side/model.yaml" \
        -l source: -e registry >"$tmp/$side.json"
    cue import -p registry -l registry: "$tmp/$side.json" -o "$tmp/$side.cue"
done
printf 'package registry\npackagePolicy: span_removals: true\n' >"$tmp/policy.cue"
if "$native" --quiet registry check --v2 --cue-file "$tmp/current.cue" \
    --cue-baseline-file "$tmp/base.cue" --cue-policy-file "$tmp/policy.cue" \
    --diagnostic-format json --diagnostic-stdout >"$tmp/observed"; then
    echo "Native check accepted unwaived removals" >&2
    exit 1
fi
python3 - "$fixture/expected-diagnostic-output.json" "$tmp/observed" <<'PYTHON'
import json, sys
def findings(path):
    with open(path) as stream:
        rows = json.load(stream)
    return sorted((row["error"]["violation"] for row in rows),
                  key=lambda finding: (finding["id"], finding["signal_name"]))
expected, actual = map(findings, sys.argv[1:])
assert len(expected) == 5, expected
assert actual == expected, (actual, expected)
PYTHON
printf '%s\n' "Span baseline check: all five exact public stock findings matched; both annotated replacements were waived."
