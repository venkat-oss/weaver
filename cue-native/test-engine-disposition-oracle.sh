#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stock=${WEAVER:-weaver}
qualification=cue-native/qualify-engine-disposition.py
receipt=$tmp/receipt.json
"$qualification" --stock "$stock" --stock-only "$receipt"
cp "$receipt" "$tmp/copy.json"
if "$qualification" --stock "$stock" --stock-only "$receipt" >"$tmp/stdout" 2>"$tmp/stderr"; then
    echo 'Overwriting existing disposition evidence was allowed' >&2
    exit 1
fi
grep -Fq 'receipt exists' "$tmp/stderr"
cmp "$receipt" "$tmp/copy.json"
if "$qualification" --stock "$stock" --stock-only --require-retirement "$tmp/misclaimed.json" >"$tmp/stdout" 2>"$tmp/stderr"; then
    echo 'Stock-only evidence was allowed at the release gate' >&2
    exit 1
fi
grep -Fq 'requires actual profiles' "$tmp/stderr"
test ! -e "$tmp/misclaimed.json"
python3 - "$receipt" <<'PY'
import json, sys
from pathlib import Path
receipt = json.loads(Path(sys.argv[1]).read_text())
assert receipt["status"] == "stock-controls-only"
assert set(receipt["remainingBlockers"]) == {"minijinja", "jaq", "regorus"}
assert set(receipt["profileBinariesSha256"]) == {"stock"}
rows = receipt["workflowResults"]
assert set(rows) == {"identity-template", "select-template", "custom-rego-package"}
for key in ("identity-template", "select-template"):
    assert rows[key]["stock"]["observed"] == "retained-legacy"
    assert rows[key]["stock"]["exit"] == 0 and set(rows[key]["stock"]["artifacts"]) == {"mode.txt"}
assert rows["identity-template"]["stock"]["artifacts"] == rows["select-template"]["stock"]["artifacts"]
assert rows["custom-rego-package"]["stock"]["exit"] == 1
assert rows["custom-rego-package"]["stock"]["observed"] == "retained-policy-denial"
assert set(rows["custom-rego-package"]["stock"]["artifacts"]) == {"resolved.yaml"}
PY
printf '%s\n' 'Pinned stock engine-disposition controls: Jinja identity, jaq filter, custom Rego denial.'
