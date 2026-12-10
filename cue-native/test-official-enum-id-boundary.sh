#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cue_bin=$(realpath "$(command -v "${CUE:-cue}")")
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
native=$(realpath "$(command -v "${WEAVER_CLI:-target/debug/weaver}")")
test "$("$stock" --version)" = "weaver 0.29.0"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
package=policies/check/naming_conventions
case_id=naming_conventions/enum_member_id_collision
mkdir "$tmp/corpus"
git -C "${WEAVER_PACKAGES:?set WEAVER_PACKAGES to the pinned policy corpus checkout}" archive \
    40f160908195fe8042daeaddfdc6e7e2036aa986 "$package" diagnostic_templates >"$tmp/corpus.tar"
tar -xf "$tmp/corpus.tar" -C "$tmp/corpus"

python3 - "$tmp" "$cue_bin" "$stock" "$native" "$package" "$case_id" <<'PY'
import json
from pathlib import Path
from runpy import run_path
import sys

work, cue, stock, native = map(Path, sys.argv[1:5])
package, case_id = sys.argv[5:]
repo = Path.cwd()
corpus = work / "corpus"
fixture = corpus / package / "tests" / case_id.rsplit("/", 1)[1]
source = repo / "cue-native"
ledger = json.loads((source / "testdata/official-policy/ledger.json").read_text())
row, = [r for r in ledger["cases"] if r["id"] == case_id]
qualify_stock = run_path(str(source / "qualify-official-policy.py"))["qualify"]
stock_result = qualify_stock(row, stock, corpus, fixture, work / "stock-evidence")
qualify_boundary = run_path(str(source / "enum_id_boundary_evidence.py"))["qualify_enum_boundary"]
qualify_boundary(cue, native, source, fixture, work / "boundary", stock_result)
print("Enum member ID boundary: exact stock late findings; native structural refusal before publication, even with policies skipped.")
PY
