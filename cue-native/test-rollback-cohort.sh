#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu
cd "$(dirname "$0")/.."
cue=${CUE:-cue}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
model=cue-native/registry.cue
evolution=cue-native/evolution.cue
cohort=cue-native/evolution-cohort.cue
cat >"$tmp/before.cue" <<'CUE'
package registry

publication: schema_url: "https://example.test/schemas/1.0.0"
registry: metrics: "test.balance": {
    instrument: "gauge"
    unit: "By"
    stability: "stable"
    brief: "Signed balance for the width compatibility fixture."
}
CUE
sed 's/1\.0\.0/2.0.0/' "$tmp/before.cue" >"$tmp/after.cue"
"$cue" export "$model" "$tmp/before.cue" -e resolvedRegistry >"$tmp/before.json"
"$cue" import -p registry -l evolutionBaseline: "$tmp/before.json" -o "$tmp/baseline.cue"
cat >"$tmp/mapping.cue" <<'CUE'
package registry

evolutionMapping: {
    baseline: "https://example.test/schemas/1.0.0"
    head: "https://example.test/schemas/2.0.0"
    mode: "conditionally_reversible"
    rollout: {reason: "Widen a gauge payload.", checkpoint: "before-widening"}
    integer_gauge_widening: {metric: "test.balance", from_type: "int32", to_type: "int64"}
}
CUE

python3 - "$tmp" <<'PY'
from copy import deepcopy
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])

def save(name, label, value):
    (root / f"{name}.cue").write_text(f"package registry\n{label}: {json.dumps(value)}\n")

scope = dict(baseline="https://example.test/schemas/1.0.0", head="https://example.test/schemas/2.0.0",
             metric="test.balance", cutover_id="migration-12", fence_epoch="fence-9", inventory_snapshot="view-4")

def window(partition, generation, first, end):
    return dict(partition=partition, generation=generation, first_offset=first, after_last_offset=end)

def record(offset, value):
    return dict(offset=offset, value=dict(metric=scope["metric"], schema_url=scope["head"], payload=dict(
        value=value, time_unix_nano=100 + offset, attributes={"service": "billing"})))

def scan(partition, generation, *records):
    return dict(partition=partition, generation=generation, records=list(records))

inventory = dict(scope=scope, writer_fence="all_writers_fenced",
                 partitions=[window("west", "g2", 103, 105), window("east", "g7", 40, 41), window("spare", "g0", 6, 6)])
scans = dict(scope=scope, partitions=[
    scan("spare", "g0"), scan("east", "g7", record(40, -400)),
    scan("west", "g2", record(103, -2147483648), record(104, 2147483647))])
save("inventory", "rollbackInventory", inventory)
save("scans", "rollbackScans", scans)

def changed_scan(name, change):
    result = deepcopy(scans)
    change(result)
    save(name, "rollbackScans", result)

def changed_inventory(name, change):
    result = deepcopy(inventory)
    change(result)
    save(name, "rollbackInventory", result)

def last(obj):
    return obj["partitions"][-1]["records"][-1]

changed_scan("missing-partition", lambda x: x["partitions"].pop(1))
changed_scan("missing-empty-partition", lambda x: x["partitions"].pop(0))
changed_scan("unexpected-partition", lambda x: x["partitions"].append(scan("foreign", "g9")))
changed_scan("duplicate-partition", lambda x: x["partitions"].append(x["partitions"][1]))
changed_scan("missing-row", lambda x: x["partitions"][-1]["records"].pop())
changed_scan("duplicate-offset", lambda x: last(x).update(offset=103))
changed_scan("shifted-offset", lambda x: last(x).update(offset=105))
changed_scan("missing-offset", lambda x: last(x).pop("offset"))
changed_scan("invalid-generation", lambda x: x["partitions"][-1].update(generation="g1"))
changed_scan("other-fence", lambda x: x["scope"].update(fence_epoch="fence-8"))
changed_scan("other-snapshot", lambda x: x["scope"].update(inventory_snapshot="view-3"))
changed_scan("other-release", lambda x: last(x)["value"].update(schema_url=scope["baseline"]))
changed_scan("other-metric", lambda x: last(x)["value"].update(metric="test.other"))
changed_scan("new-only", lambda x: last(x)["value"]["payload"].update(value=2147483648))
changed_scan("wrong-payload", lambda x: last(x)["value"]["payload"].update(attributes={"service": 7}))
changed_scan("unexpected-payload-field", lambda x: last(x)["value"]["payload"].update(exemplar="not supported"))
changed_inventory("not-fenced", lambda x: x.update(writer_fence="one_writer_unfenced"))
changed_inventory("not-asserted", lambda x: x.pop("writer_fence"))
changed_inventory("bad-window", lambda x: x["partitions"][0].update(after_last_offset=102))
changed_inventory("expanded-window", lambda x: x["partitions"][0].update(after_last_offset=106))
changed_inventory("oversize-window", lambda x: x["partitions"][0].update(after_last_offset=500))
changed_inventory("missing-authority-id", lambda x: x["scope"].pop("inventory_snapshot"))
changed_inventory("duplicate-authority", lambda x: x["partitions"].append(x["partitions"][0]))
changed_inventory("wrong-plan-inventory", lambda x: x["scope"].update(head="https://example.test/schemas/3.0.0"))
changed_scan("wrong-plan-scans", lambda x: x["scope"].update(head="https://example.test/schemas/3.0.0"))

# Same bad claim, shown separately on both inputs. A pure verifier has no
# independent way to discover the omitted partition. It must not say ready.
changed_inventory("fabricated-inventory", lambda x: x["partitions"].pop(1))
changed_scan("fabricated-scans", lambda x: x["partitions"].pop(1))
PY

run() {
    inventory=$1; scans=$2
    shift 2
    "$cue" export "$model" "$evolution" cue-native/evolution-from-registry.cue "$cohort" "$tmp/baseline.cue" "$tmp/after.cue" "$tmp/mapping.cue" \
        "$tmp/$inventory.cue" "$tmp/$scans.cue" "$@" -e rollbackCohortAssessment
}
run inventory scans >"$tmp/assessment.json"
run fabricated-inventory fabricated-scans >"$tmp/fabricated.json"
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
read = lambda name: json.loads((root / f"{name}.json").read_text())
result = read("assessment")
assert result["disposition"] == "inverse_domain_checked_for_declared_cohort"
assert result["contract_version"] == "weaver.cue/rollback-cohort/1"
assert result["checked_record_count"] == 3
assert result["scope"]["fence_epoch"] == "fence-9"
assert result["asserted_writer_fence"] == "all_writers_fenced"
assert result["scope"]["inventory_snapshot"] == "view-4"
assert [(p["partition"], p["count"]) for p in result["partitions"]] == [("east", 1), ("spare", 0), ("west", 2)]
fabricated = read("fabricated")
assert fabricated["checked_record_count"] == 2
for assessment in (result, fabricated):
    assert assessment["external_evidence_authenticated"] is False
    assert assessment["deployment_rollback_proven"] is False
PY

reject() {
    if run "$@" >"$tmp/unsafe" 2>"$tmp/error"; then
        printf 'Rollback cohort unexpectedly accepted: %s\n' "$*" >&2
        exit 1
    fi
    test ! -s "$tmp/unsafe"
}
for alternative in missing-partition missing-empty-partition unexpected-partition duplicate-partition missing-row \
    duplicate-offset shifted-offset missing-offset invalid-generation other-fence other-snapshot other-release other-metric \
    new-only wrong-payload unexpected-payload-field; do
    reject inventory "$alternative"
done
for alternative in not-fenced not-asserted bad-window expanded-window oversize-window missing-authority-id duplicate-authority; do
    reject "$alternative" scans
done
reject wrong-plan-inventory wrong-plan-scans
printf 'package registry\n_cohortOperation: kind: "span_attribute_rename"\n' >"$tmp/span-operation.cue"
reject inventory scans "$tmp/span-operation.cue"
printf '%s\n' 'CUE rollback cohort: exact declared offsets and old domain checked; independent completeness and release rollback unproven.'
