#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
stock=$(realpath "$(command -v "${WEAVER:-weaver}")")
cue=$(realpath "$(command -v "${CUE:-cue}")")
packages=$(realpath "${WEAVER_PACKAGES:?the pinned packages checkout is required}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git clone -q --local --no-hardlinks "$packages" "$tmp/packages-source"
pin=40f160908195fe8042daeaddfdc6e7e2036aa986
git -C "$tmp/packages-source" checkout -q --detach "$pin"
printf 'not pinned\n' >"$tmp/packages-source/README.md"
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
git -C "$WEAVER_PACKAGES" show HEAD:README.md | cmp - "$WEAVER_PACKAGES/README.md"
printf 'later test executed\n'
END
chmod +x "$repo/cue-native/"*.sh
git -C "$repo" add cue-native
git -C "$repo" -c user.name=Tests -c user.email=tests@example.invalid     commit -qm fixture
receipt="$tmp/evidence"
verify() {
    WEAVER_ADVICE_ORACLE_ONLY=1 WEAVER_DIAMOND_NATIVE_TEST=0 \
        python3 "$repo/cue-native/qualify-shell-scenarios.py" \
        --stock "$stock" --candidate "$stock" --cue "$cue" --packages "$tmp/packages-source" \
        --jobs 1 "$@" "$receipt"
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
python3 - "$receipt" "$(git -C "$tmp/packages-source" rev-parse "$pin^{tree}")" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

p = Path(sys.argv[1])
result = json.loads((p / "result.json").read_text())
assert result["dirty"] is False and result["nativeDiamond"] is True
assert result["packagesTree"] == sys.argv[2] and result["inputDrift"] == []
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
test "$(cat "$tmp/packages-source/README.md")" = 'not pinned'
cat >>"$repo/cue-native/test-z-still-runs.sh" <<'END'
printf 'untracked drift\n' >"$WEAVER_PACKAGES/qualifier-drift"
END
receipt="$tmp/drift"
status=0
verify >"$tmp/stdout" 2>"$tmp/stderr" || status=$?
test "$status" -eq 2
grep -F 'Evidence invalidated by input drift: packages snapshot' "$tmp/stderr" >/dev/null
python3 - "$receipt/result.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as stream:
    result = json.load(stream)
assert result["inputDrift"] == ["packages snapshot"]
assert result["verifiedScenarioCount"] == 0
PY
test ! -e "$tmp/packages-source/qualifier-drift"
git -C "$repo" restore cue-native/test-z-still-runs.sh
cat >"$repo/cue-native/test-b-stalls.sh" <<'END'
#!/bin/sh
printf 'before timeout\n'
(sleep 2; printf 'orphan wrote after timeout\n') &
wait
END
chmod +x "$repo/cue-native/test-b-stalls.sh"
receipt="$tmp/timeout"
status=0
verify --timeout-seconds 1 >"$tmp/stdout" 2>"$tmp/stderr" || status=$?
test "$status" -eq 1
grep -F 'test-b-stalls.sh.log; exceeded 1s' "$tmp/stderr" >/dev/null
sleep 2
python3 - "$receipt" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

p = Path(sys.argv[1])
result = json.loads((p / "result.json").read_text())
assert result["scenarioTimeoutSeconds"] == 1 and result["inputDrift"] == []
assert result["verifiedScenarioCount"] == 1
assert [(row["status"], row["timedOut"]) for row in result["cases"]] == [
    (17, False), (124, True), (0, False),
]
log = (p / "test-b-stalls.sh.log").read_bytes()
assert log == b"before timeout\n"
assert hashlib.sha256(log).hexdigest() == result["cases"][1]["logSha256"]
PY
rm "$repo/cue-native/test-b-stalls.sh"
printf 'original tracked content\n' >"$repo/input.txt"
cat >"$repo/cue-native/test-z-still-runs.sh" <<'END'
#!/bin/sh
set -eu
# Both mutations keep the same porcelain letters, paths and scenario hashes.
printf 'updated tracked content\n' > input.txt
printf 'updated untracked content\n' > local.txt
END
git -C "$repo" add input.txt cue-native/test-z-still-runs.sh
git -C "$repo" -c user.name=Tests -c user.email=tests@example.invalid commit -qm drift-fixture
for input in tracked untracked; do
    git -C "$repo" restore input.txt
    rm -f "$repo/local.txt"
    case "$input" in
        tracked)
            printf 'different initial content\n' >"$repo/input.txt"
            printf 'updated untracked content\n' >"$repo/local.txt"
            ;;
        untracked)
            printf 'updated tracked content\n' >"$repo/input.txt"
            printf 'different initial content\n' >"$repo/local.txt"
            ;;
    esac
    git -C "$repo" status --porcelain >"$tmp/before-status"
    receipt="$tmp/source-$input"
    status=0
    verify >"$tmp/stdout" 2>"$tmp/stderr" || status=$?
    test "$status" -eq 2
    git -C "$repo" status --porcelain | cmp - "$tmp/before-status"
    python3 - "$receipt/result.json" <<'PYJSON'
import json
import sys

with open(sys.argv[1]) as stream:
    result = json.load(stream)
assert result["dirty"] is True
assert len(result["sourceStateSha256"]) == 64
assert result["inputDrift"] == ["source revision, status, or contents"]
assert result["verifiedScenarioCount"] == 0
PYJSON
done
printf '%s\n' 'Qualification runner: pinned inputs, drift/timeout refusal, failed-run evidence and no overwrite.'
