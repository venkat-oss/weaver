#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
from copy import deepcopy
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

root = Path.cwd() / "cue-native"
cue = os.environ.get("CUE", "cue")
raw = (root / "fixtures/jvm-gc-cause-evolution.json").read_bytes()
assert sha256(raw).hexdigest() == "d4a703513dc9fc3d9744916a833004dc7538e1322ae0c4e42a6e690a823eb23f"
fixture = json.loads(raw)
assert fixture["fixture_version"] == "weaver.cue/jvm-gc-cause-excerpts/1"
assert fixture["license"] == "Apache-2.0"

def values(tag, file):
    rows = fixture["sources"][f"{tag}-{file}.yaml"]["rows"]
    for row in rows:
        canonical = json.dumps(row["value"], sort_keys=True, separators=(",", ":")).encode()
        assert sha256(canonical).hexdigest() == row["sha256"]
    return [row["value"] for row in rows]

tag1, tag2 = "v1.32.0", "v1.33.0"
before_url, after_url = [f"https://opentelemetry.io/schemas/{tag.removeprefix('v')}" for tag in (tag1, tag2)]
metric, sibling, cause = "jvm.gc.duration", "jvm.cpu.count", "jvm.gc.cause"
before_metrics, after_metrics = [values(tag, "metrics") for tag in (tag1, tag2)]
before_attrs, after_attrs = [values(tag, "registry") for tag in (tag1, tag2)]
stripped_metrics = deepcopy(after_metrics)
for row in stripped_metrics:
    if row.get("metric_name") == metric:
        row["attributes"].remove({"ref": cause, "requirement_level": "opt_in"})
assert stripped_metrics == before_metrics
assert [a for a in after_attrs if a["id"] != cause] == before_attrs
added, = [a for a in after_attrs if a["id"] == cause]
assert added["type"] == "string"
mapping = {
  "mapping_version": "weaver.cue/evolution/1", "baseline": before_url, "head": after_url,
  "mode": "conditionally_reversible",
  "metric_opt_in_binding_addition": {"metric": metric, "attribute": cause, "value_type": "string"},
  "rollout": {"reason": "new opt-in attribute", "checkpoint": "before-cause"},
}

with TemporaryDirectory(prefix="weaver-gc-cause-evolution-") as scratch:
    temp = Path(scratch)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(temp / "cache")}

    def run(*args):
        return subprocess.run(args, capture_output=True, env=env, timeout=15)

    def overlay(fields):
        path = temp / "input.cue"
        path.write_text('package registry\nimport "encoding/json"\n' + "\n".join(
            f"{key}: json.Unmarshal({json.dumps(json.dumps(value))})" for key, value in fields.items()))
        return path

    def model_rows(metrics, attrs):
        definitions = {row["id"]: {k: v for k, v in row.items() if k != "id"} for row in attrs}
        signals = {}
        for row in metrics:
            assert not set(row).difference({"id", "type", "metric_name", "attributes",
                                            "brief", "instrument", "unit", "stability"})
            signals[row["metric_name"]] = {
                **{k: row[k] for k in ("instrument", "unit", "brief", "stability")},
                "attributes": {a["ref"]: {"requirement_level": a["requirement_level"]}
                               for a in row.get("attributes", [])},
            }
        return {"attributes": definitions, "metrics": signals}

    def catalog(version, registry):
        args = root / "registry.cue", overlay({"publication": {"schema_url": version}, "registry": registry})
        valid = run(cue, "vet", "-c", *args)
        assert not valid.returncode, valid.stderr.decode()
        raw = run(cue, "export", *args, "-e", "resolvedRegistry")
        assert not raw.returncode, raw.stderr.decode()
        return json.loads(raw.stdout)

    old_registry, new_registry = model_rows(before_metrics, before_attrs), model_rows(after_metrics, after_attrs)
    baseline, head = catalog(before_url, old_registry), catalog(after_url, new_registry)

    def invoke(*, expr="evolutionPlan", change=mapping, before=baseline, after=head, record=None, vet=True, extra=None):
        fields = {"evolutionMapping": change, "evolutionBaseline": before, "evolutionHead": after}
        if record is not None:
            fields["evolutionOptInBindingRecord"] = record
        fields.update(extra or {})
        args = root / "registry.cue", root / "evolution.cue", root / "evolution-projection-seed.cue", overlay(fields)
        if vet:
            validated = run(cue, "vet", "-c", *args)
            if validated.returncode:
                return validated
        return run(cue, "export", *args, "-e", expr)

    def yes(**kwargs):
        result = invoke(**kwargs)
        assert not result.returncode, result.stderr.decode()
        return json.loads(result.stdout)

    def no(**kwargs):
        result = invoke(**kwargs)
        assert result.returncode and not result.stdout, (kwargs, result)

    plan = yes()
    assert plan["mode"] == "conditionally_reversible", plan
    assert plan["operation"] == {
        "kind": "metric_opt_in_binding_addition", "scope": "bounded_delta_histogram_point",
        "binding": mapping["metric_opt_in_binding_addition"],
        "inverse_scope": "only_records_without_added_binding", "deployment_rollback_proven": False,
    }
    assert "reverse" not in plan and "reverse" not in plan["operation"]

    def record(direction, attrs, independent=0):
        return {
            "direction": direction,
            "value": {"metric": metric, "schema_url": before_url if direction == "forward" else after_url,
                      "payload": {"temporality": "delta", "start_unix_nano": 9007199254740993,
                                  "time_unix_nano": 9007199254741027 + independent, "attributes": attrs,
                                  "bounds": [0.01, 0.3], "bucket_counts": [0, 2, 1], "count": 3,
                                  "sum": 1.125, "min": 0.125, "max": 0.875}},
        }

    expr = "evolvedOptInBindingRecord"
    attrs = {"jvm.gc.name": "G1 Young Generation", "jvm.gc.action": "end of minor GC"}
    old = record("forward", attrs)
    forward = yes(expr=expr, record=old)
    assert forward == record("reverse", attrs)["value"]
    assert yes(expr=expr, record={"direction": "reverse", "value": forward}) == old["value"]

    authored_head = record("reverse", attrs, independent=9)
    reversed_head = yes(expr=expr, record=authored_head)
    assert reversed_head == record("forward", attrs, independent=9)["value"]
    assert yes(expr=expr, record={"direction": "forward", "value": reversed_head}) == authored_head["value"]

    # Different test-case IDs, not data-plane or batch identities. These are
    # independently authored head points with the same metric, retained
    # stream labels, and interval. Only the new cause differs in the payload.
    independent_head_writers = [
        ("cause-system-gc", record("reverse", {**attrs, cause: "System.gc()"}, independent=9)),
        ("cause-allocation-failure", record("reverse", {**attrs, cause: "Allocation Failure"}, independent=9)),
    ]
    assert len({test_id for test_id, _ in independent_head_writers}) == 2
    seen_causes = set()
    for test_id, candidate in independent_head_writers:
        payload = candidate["value"]["payload"]
        assert payload["attributes"][cause] in added["examples"], test_id
        without_cause = deepcopy(candidate)
        seen_causes.add(without_cause["value"]["payload"]["attributes"].pop(cause))
        assert without_cause == authored_head, test_id

        # Validate the actual head point's typed shape without asking for
        # inverse conversion. This is an isolated CUE projection, not OTLP.
        assert yes(expr="#HistogramPoint & evolutionOptInBindingRecord.value.payload",
                   record=candidate, vet=False) == payload, test_id
        for checked in (True, False):
            blocked = invoke(expr=expr, record=candidate, vet=checked)
            assert blocked.returncode and not blocked.stdout, (test_id, checked, blocked)
            assert b"added binding is present" in blocked.stderr, (test_id, checked, blocked)
    assert len(seen_causes) == 2
    assert yes(expr=expr, record=authored_head) == reversed_head

    # Independently authored head payloads with present values have no inverse,
    # including empty string. Both checked and direct paths emit zero bytes.
    for invalid in ("System.gc()", "", None, False):
        wrong = record("reverse", {**attrs, cause: invalid}, independent=9)
        no(expr=expr, record=wrong)
        no(expr=expr, record=wrong, vet=False)
    for invalid in (
        record("forward", {**attrs, cause: ""}),
        record("reverse", {**attrs, "foreign.label": "unknown"}),
        {**authored_head, "extra": True},
        {**authored_head, "value": {**authored_head["value"], "metric": sibling}},
        {**authored_head, "value": {**authored_head["value"], "schema_url": before_url}},
        {**authored_head, "value": {**authored_head["value"], "labels": ["not in projection"]}},
    ):
        no(expr=expr, record=invalid, vet=False)
    no(change={**mapping, "mode": "reversible"})
    no(expr=expr, record=authored_head, change={**mapping, "mode": "reversible"}, vet=False)
    no(change={**mapping, "metric_renames": [{"from": "lab.a", "to": "lab.b"}]})
    no(extra={"evolutionRecordInput": authored_head})
    no(change={**mapping, "metric_opt_in_binding_addition": {**mapping["metric_opt_in_binding_addition"], "metric": sibling}})
    no(change={**mapping, "rollout": {"reason": "why", "checkpoint": ""}})

    # Canonically valid individual snapshots with drift still cannot join.
    for edit in ("mixed_unit", "mixed_binding", "mixed_catalog", "unrelated_metric", "required",
                 "reused_existing_attribute", "required_old_signal"):
        changed = deepcopy(new_registry)
        if edit == "mixed_unit":
            changed["metrics"][metric]["unit"] = "ms"
        if edit == "mixed_binding":
            changed["metrics"][metric]["attributes"]["jvm.gc.action"]["brief"] = "Unspecified override."
        if edit == "mixed_catalog":
            changed["attributes"]["jvm.gc.action"]["brief"] = "Unspecified definition."
        if edit == "unrelated_metric":
            changed["metrics"][sibling]["brief"] = "Unspecified sibling drift."
        if edit == "required":
            changed["metrics"][metric]["attributes"][cause]["requirement_level"] = "required"
        if edit == "reused_existing_attribute":
            before = deepcopy(old_registry)
            before["attributes"][cause] = deepcopy(new_registry["attributes"][cause])
            no(before=catalog(before_url, before))
            continue
        if edit == "required_old_signal":
            changed["metrics"][metric]["requirement_level"] = "recommended"
        no(after=catalog(after_url, changed), vet=False)

    print("Verified additive opt-in GC cause: absent-only inverse, exact payloads, and no output for unscoped deltas.")
PY
