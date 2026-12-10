#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
stock=${WEAVER:-weaver}
fixture=cue-native/testdata/live-check-oracle
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$stock" --version | grep -Fx 'weaver 0.29.0' >/dev/null

cp "$fixture/matcher.toml" "$tmp/raw.toml"
cat "$fixture/matcher.toml" "$fixture/scoped.toml" >"$tmp/scoped.toml"
# This glob matches the finding's signal name, but not the attribute sample.
sed 's/demo.checkout\.\*/checkout-*/g' "$tmp/scoped.toml" >"$tmp/wrong-sample.toml"
cp "$tmp/scoped.toml" "$tmp/waived.toml"
cat >>"$tmp/waived.toml" <<'TOML'

[[live-check.finding_filters]]
signal_type = "span"
sample_names = ["checkout-miss*"]
exclude = ["required_attribute_not_present"]
TOML

run() {
    config=$1
    want=$2
    shift 2
    rc=0
    "$stock" --quiet --config "$tmp/$config.toml" registry live-check --v2 --skip-policies \
        -r "$fixture/registry" --input-source "$fixture/samples.json" --input-format json \
        --format json "$@" >"$tmp/$config.json" 2>"$tmp/$config.stderr" || rc=$?
    if [ "$rc" -ne "$want" ]; then
        printf '%s: expected exit %s, got %s\n' "$config" "$want" "$rc" >&2
        cat "$tmp/$config.stderr" >&2
        exit 1
    fi
}
run raw 1
run scoped 1
run wrong-sample 1
run waived 0

python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])

def report(case):
    # JSON output streams one document per sample, followed by the stats.
    remaining = (root / f"{case}.json").read_text().lstrip()
    decoder = json.JSONDecoder()
    docs = []
    while remaining:
        doc, end = decoder.raw_decode(remaining)
        docs.append(doc)
        remaining = remaining[end:].lstrip()
    assert len(docs) == 4, (case, docs)
    spans = [doc["span"] for doc in docs[:3]]
    assert [s["name"] for s in spans] == [
        "checkout-good", "checkout-missing", "checkout-invalid",
    ]
    for span in spans:
        match = span["live_check_result"]["match_info"]
        assert (match["signal"], match["signal_matcher"], match["unmatched"]) == (
            "demo.checkout", "demo.named_checkout", False,
        ), match
    assert docs[3]["matchers"] == [
        {"id": "demo.named_checkout", "matched": 3, "errors": 0, "first_error": None},
    ], docs[3]["matchers"]
    return spans, docs[3]

def findings(entity):
    return entity["live_check_result"]["all_advice"]

for case in ("raw", "scoped", "wrong-sample", "waived"):
    (good, missing, invalid), stats = report(case)
    assert not findings(good) and not findings(good["attributes"][0]), (case, good)
    assert not findings(invalid), (case, invalid)
    missing_findings = findings(missing)
    if case == "waived":
        assert not missing_findings, missing_findings
    else:
        item, = missing_findings
        assert (item["id"], item["signal_type"], item["signal_name"], item["level"]) == (
            "required_attribute_not_present", "span", "checkout-missing", "violation",
        ), item
        assert item["context"] == {"attribute_key": "demo.checkout.id"}, item
    invalid_findings = findings(invalid["attributes"][0])
    if case in ("scoped", "waived"):
        assert not invalid_findings, (case, invalid_findings)
    else:
        item, = invalid_findings
        assert (item["id"], item["signal_type"], item["signal_name"], item["level"]) == (
            "type_mismatch", "span", "checkout-invalid", "violation",
        ), item
        assert item["context"] == {
            "attribute_key": "demo.checkout.id", "attribute_type": "int", "expected": "string",
        }, item
    assert stats["total_advisories"] == {
        "raw": 2, "scoped": 1, "wrong-sample": 2, "waived": 0,
    }[case], (case, stats)
PY
printf '%s\n' 'Stock offline live-check: matched spans, checked required attribute/type, and applied level override before scoped filtering.'
