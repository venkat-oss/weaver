#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cli=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '\n' >"$tmp/config.toml"
cat >"$tmp/old.cue" <<'CUE'
package registry
publication: schema_url: "https://example.test/schemas/1.0.0"
registry: metrics: {
    "lab.old": {instrument: "gauge", unit: "1", stability: "stable", brief: "Balance."}
    "lab.other": {instrument: "gauge", unit: "1", stability: "stable", brief: "Other balance."}
}
CUE
sed 's/1\.0\.0/2.0.0/' "$tmp/old.cue" >"$tmp/middle.cue"
sed -e 's/1\.0\.0/3.0.0/' -e 's/lab.old/lab.new/' "$tmp/old.cue" >"$tmp/new.cue"
sed 's/lab.old/lab.new/' "$tmp/old.cue" >"$tmp/reused-pin.cue"
sed -e 's/1\.0\.0/3.0.0/' -e 's/lab.other/lab.unrelated/' "$tmp/old.cue" >"$tmp/unrelated.cue"
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys

root = Path(sys.argv[1])
def save(name, data):
    (root / (name + ".json")).write_text(json.dumps(data))
def url(version):
    return f"https://example.test/schemas/{version}.0.0"
width = dict(
    baseline=url(1), head=url(2), mode="conditionally_reversible",
    integer_gauge_widening={"metric": "lab.old", "from_type": "int32", "to_type": "int64"},
    rollout={"reason": "Wider signed values", "checkpoint": "before-width-change"},
)
rename = dict(
    baseline=url(2), head=url(3), mode="reversible",
    metric_renames=[{"from": "lab.old", "to": "lab.new"}],
)
save("width", width)
save("rename", rename)
save("unrelated", dict(rename, metric_renames=[{"from": "lab.other", "to": "lab.unrelated"}]))
save("reused-pin", dict(rename, head=url(1)))
save("wrong-pin", dict(rename, baseline="https://example.test/schemas/2.1.0"))
def row(id_, version, value):
    return {"id": id_, "value": {
        "schema_url": url(version), "metric": "lab.new" if version == 3 else "lab.old",
        "payload": {"time_unix_nano": 9007199254740993, "attributes": {"host": "lab"}, "value": value},
    }}
def batch(direction, *rows):
    return dict(contract_version="weaver.cue/evolution-batch/1", direction=direction, records=rows)
save("forward", batch("forward", row("first", 1, 2147483647), row("second", 1, -2147483648)))
save("forward-expected", batch("forward", row("first", 3, 2147483647), row("second", 3, -2147483648)))
safe = row("post-cutover-safe", 3, 2147483647)
unsafe = row("post-cutover-too-wide", 3, 2147483648)
save("safe", batch("reverse", safe))
save("safe-expected", batch("reverse", row("post-cutover-safe", 1, 2147483647)))
save("unsafe", batch("reverse", safe, unsafe))
save("reordered", batch("reverse", unsafe, safe))
PY
run() {
    rename=$1
    batch=$2
    shift 2
    "$cli" --quiet --config "$tmp/config.toml" registry diff --v2 --format json \
        --cue-baseline-file "$tmp/old.cue" --cue-file "${CUE_TEST_HEAD:-$tmp/new.cue}" \
        --cue-evolution-middle-file "$tmp/middle.cue" --cue-evolution-map "$tmp/width.json" \
        --cue-evolution-next-map "$tmp/$rename.json" \
        --cue-evolution-batch "$tmp/$batch.json" --diagnostic-format json "$@"
}
run rename forward >"$tmp/forward-actual.json"
run rename safe -o "$tmp/safe-out"
python3 - "$tmp" <<'PY'
from pathlib import Path
import json
import sys
root = Path(sys.argv[1])
read = lambda name: json.loads((root / name).read_text())
assert read("forward-actual.json") == read("forward-expected.json")
assert read("safe-out/evolved-metric-batch.json") == read("safe-expected.json")
PY

refuse() {
    diagnostic=$1
    shift
    if run "$@" >"$tmp/stdout" 2>"$tmp/stderr"; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
    test ! -s "$tmp/stdout"
    grep -F "$diagnostic" "$tmp/stderr" >/dev/null || { cat "$tmp/stderr" >&2; exit 1; }
}
refuse 'gauge-width batch edge failed' rename unsafe -o "$tmp/absent"
grep -F 'post-cutover-too-wide' "$tmp/stderr" >/dev/null
test ! -e "$tmp/absent"
mkdir "$tmp/existing"
printf 'preserve this\n' >"$tmp/sentinel"
cp "$tmp/sentinel" "$tmp/existing/evolved-metric-batch.json"
refuse 'gauge-width batch edge failed' rename reordered -o "$tmp/existing"
grep -F 'post-cutover-too-wide' "$tmp/stderr" >/dev/null
cmp "$tmp/sentinel" "$tmp/existing/evolved-metric-batch.json"
test "$(find "$tmp/existing" -type f | wc -l)" -eq 1
refuse "evolved-metric-batch.json" rename safe -o "$tmp/existing"
cmp "$tmp/sentinel" "$tmp/existing/evolved-metric-batch.json"
test "$(find "$tmp/existing" -type f | wc -l)" -eq 1
# A mismatched intermediate pin is diagnosed even before attempting to read
# an intentionally absent batch, proving that shape alone cannot join edges.
refuse 'second-edge preflight failed' wrong-pin missing -o "$tmp/absent"
# This adjacent edge is valid in isolation, but it renames an unrelated metric.
CUE_TEST_HEAD="$tmp/unrelated.cue" refuse 'edge join preflight failed' unrelated missing -o "$tmp/absent"
# Do not assign two differently shaped snapshots the same version identity.
# The second edge also independently rejects a backwards version number.
CUE_TEST_HEAD="$tmp/reused-pin.cue" refuse 'second-edge preflight failed' reused-pin missing -o "$tmp/absent"
test ! -e "$tmp/absent"
printf '%s\n' 'Composed evolution: exact payloads, intermediate pin checks, and all-or-nothing conditional rollback.'
