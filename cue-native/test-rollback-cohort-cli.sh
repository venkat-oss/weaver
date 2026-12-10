#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
cli=${WEAVER_CLI:-target/debug/weaver}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '\n' >"$tmp/config.toml"
cat >"$tmp/before.cue" <<'CUE'
package registry
publication: schema_url: "https://example.test/schemas/1.0.0"
registry: metrics: "demo.cohort": {
    instrument: "gauge"
    unit: "1"
    stability: "stable"
    brief: "Demo gauge."
}
CUE
sed 's/1\.0\.0/2.0.0/' "$tmp/before.cue" >"$tmp/head.cue"
python3 - "$tmp" <<'PY'
from copy import deepcopy
import json, sys
from pathlib import Path
cwd = Path(sys.argv[1])
def save(name, data):
    (cwd / f"{name}.json").write_text(json.dumps(data))
scope = dict(baseline="https://example.test/schemas/1.0.0",
             head="https://example.test/schemas/2.0.0", metric="demo.cohort",
             cutover_id="change", fence_epoch="fence", inventory_snapshot="readpoint")
save("mapping", {**{key: scope[key] for key in ("baseline", "head")},
                 "mode": "conditionally_reversible",
                 "rollout": {"reason": "Widen gauge", "checkpoint": "snapshot"},
                 "integer_gauge_widening": {"metric": scope["metric"], "from_type": "int32", "to_type": "int64"}})
offset = 9007199254740993
point = dict(offset=offset, value=dict(schema_url=scope["head"], metric=scope["metric"],
                                      payload=dict(time_unix_nano=offset, attributes={"id": "a"}, value=-2147483648)))
empty = dict(partition="a-empty", generation="g1")
full = dict(partition="z-full", generation="g2")
window = dict(full, first_offset=offset, after_last_offset=offset + 1)
empty_window = dict(empty, first_offset=0, after_last_offset=0)
cohort = dict(inventory=dict(scope=scope, writer_fence="all_writers_fenced", partitions=[window, empty_window]),
              scans=dict(scope=scope, partitions=[dict(empty, records=[]), dict(full, records=[point])]))
save("good", cohort)
permuted = deepcopy(cohort)
for value in permuted.values():
    value["partitions"].reverse()
save("permuted", permuted)
save("expected", dict(contract_version="weaver.cue/rollback-cohort/1",
                      external_evidence_authenticated=False, deployment_rollback_proven=False,
                      disposition="inverse_domain_checked_for_declared_cohort",
                      scope=scope, asserted_writer_fence="all_writers_fenced",
                      checked_record_count=1,
                      partitions=[dict(empty_window, count=0), dict(window, count=1)]))

def changed(name, modify):
    change = deepcopy(cohort)
    modify(change)
    save(name, change)

get_row = lambda x: x["scans"]["partitions"][1]["records"][0]
changed("absent-empty-partition", lambda x: x["scans"]["partitions"].pop(0))
changed("duplicate-window", lambda x: x["inventory"]["partitions"].append(window))
changed("offset-alias", lambda x: get_row(x).update(offset=offset - 1))
changed("different-fence", lambda x: x["scans"].update(scope=dict(scope, fence_epoch="stale")))
changed("wrong-generation", lambda x: x["scans"]["partitions"][1].update(generation="stale"))
changed("wrong-pin", lambda x: get_row(x)["value"].update(schema_url=scope["baseline"]))
changed("unfenced", lambda x: x["inventory"].update(writer_fence="unknown"))
changed("out-of-domain", lambda x: get_row(x)["value"]["payload"].update(value=2147483648))
changed("extra-field", lambda x: x.update(authorize=True))
(cwd / "not-data.json").write_text((cwd / "good.json").read_text() + "\nrollbackCohortAssessment: {}")
PY
invoke() {
    "$cli" --quiet --config "$tmp/config.toml" registry diff --v2 \
        --cue-baseline-file "$tmp/before.cue" --cue-file "$tmp/head.cue" --format json "$@"
}
run() {
    sample=$1
    shift
    invoke --cue-evolution-map "$tmp/mapping.json" --cue-evolution-cohort "$tmp/$sample.json" "$@"
}
run good >"$tmp/actual.json"
run permuted >"$tmp/permuted-result.json"
cmp "$tmp/actual.json" "$tmp/permuted-result.json"
python3 - "$tmp" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
assert json.loads((root / "actual.json").read_text()) == json.loads((root / "expected.json").read_text())
PY
reject() {
    sample=$1
    shift
    if run "$sample" "$@" >"$tmp/refused" 2>"$tmp/error"; then
        printf 'Cohort unexpectedly succeeded: %s\n' "$sample" >&2
        exit 1
    fi
    test ! -s "$tmp/refused"
    test -s "$tmp/error"
}
for sample in absent-empty-partition duplicate-window offset-alias different-fence wrong-generation \
    wrong-pin unfenced out-of-domain extra-field not-data; do
    reject "$sample" -o "$tmp/missing-directory"
    test ! -e "$tmp/missing-directory"
done
if invoke --cue-evolution-cohort "$tmp/good.json" >"$tmp/refused" 2>"$tmp/error"; then
    exit 1
fi
test ! -s "$tmp/refused"
grep -F -- '--cue-evolution-cohort requires --cue-evolution-map' "$tmp/error" >/dev/null
reject good --cue-evolution-record "$tmp/good.json"
run good -o "$tmp/output"
result="$tmp/output/rollback-cohort-assessment.json"
cmp "$tmp/actual.json" "$result"
reject good -o "$tmp/output"
reject out-of-domain -o "$tmp/output"
cmp "$tmp/actual.json" "$result"
printf '%s\n' 'CUE evolution assesses only the declared cohort; exact offsets, sorted evidence, and no write on refusal.'
