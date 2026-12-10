#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
cue=$(realpath "$(command -v "${CUE:-cue}")")
packages=$(realpath "${WEAVER_PACKAGES:?the pinned packages checkout is required}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo/cue-native"
git -C "$repo" init -q
cp "$root/cue-native/qualify-shell-scenarios.py" "$repo/cue-native/"
cat >"$repo/cue-native/test-a-fails.sh" <<'END'
#!/bin/sh
printf 'one test failed\n' >&2
exit 17
END
cat >"$repo/cue-native/test-z-still-runs.sh" <<'END'
#!/bin/sh
set -eu
test -z "${WEAVER_ADVICE_ORACLE_ONLY+x}"
test "$WEAVER_DIAMOND_NATIVE_TEST" = 1
test "$("$WEAVER_CLI" --version)" = 'weaver 0.29.0'
printf 'later test executed\n'
END
chmod +x "$repo/cue-native/"*.sh
git -C "$repo" add cue-native
git -C "$repo" -c user.name=Tests -c user.email=tests@example.invalid     commit -qm fixture
receipt="$tmp/evidence"
verify() {
    WEAVER_ADVICE_ORACLE_ONLY=1 WEAVER_DIAMOND_NATIVE_TEST=0         python3 "$repo/cue-native/qualify-shell-scenarios.py"         --stock "$stock" --candidate "$stock" --cue "$cue" --packages "$packages"         --jobs 1 "$receipt"
}
status=0
verify >"$tmp/stdout" 2>"$tmp/stderr" || status=$?
test "$status" -eq 1
grep -F 'Shell scenarios: 1 of 2 passed.' "$tmp/stdout" >/dev/null
grep -F 'Failed: test-a-fails.sh' "$tmp/stderr" >/dev/null
cp "$receipt/result.json" "$tmp/original.json"
if verify >"$tmp/stdout" 2>"$tmp/stderr"; then
    echo 'Unexpectedly reused a prior qualification evidence directory.' >&2
    exit 1
fi
cmp "$receipt/result.json" "$tmp/original.json"
python3 - "$receipt" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

p = Path(sys.argv[1])
result = json.loads((p / "result.json").read_text())
assert result["dirty"] is False and result["nativeDiamond"] is True
assert result["verifiedScenarioCount"] == 1
assert result["stockSha256"] == result["candidateSha256"]
rows = result["cases"]
assert [(row["scenario"], row["status"]) for row in rows] == [
    ("test-a-fails.sh", 17), ("test-z-still-runs.sh", 0),
]
for row in rows:
    assert hashlib.sha256((p / (row["scenario"] + ".log")).read_bytes()).hexdigest() == row["logSha256"]
assert (p / "test-z-still-runs.sh.log").read_text() == "later test executed\n"
PY
printf '%s\n' 'Qualification runner: isolated inputs, complete failed-run evidence, and no overwrite.'
