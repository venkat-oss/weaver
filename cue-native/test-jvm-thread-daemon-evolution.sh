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
raw = (root / "fixtures/jvm-thread-daemon-evolution.json").read_bytes()
assert sha256(raw).hexdigest() == "4598437c7bb4bd6eff8392aedc03bfeb7cdd57272b8f7efc3fad150f9d14ad5c"
fixture = json.loads(raw)
assert fixture["license"] == "Apache-2.0"
assert set(fixture["sources"]) == {"mapping", "definition", "baseline", "head"}

def excerpt(name):
    source = fixture["sources"][name]
    row = source["row"]
    assert sha256(json.dumps(row, sort_keys=True, separators=(",", ":")).encode()).hexdigest() == source["row_sha256"]
    return row

old, new, state = "thread.daemon", "jvm.thread.daemon", "jvm.thread.state"
schema = excerpt("mapping")
mapping = {"mapping_version": "weaver.cue/evolution/1",
           "baseline": "https://opentelemetry.io/schemas/1.22.0", "head": schema["schema_url"],
           "mode": "conditionally_reversible", "jvm_thread_daemon_rename": schema["rename_attributes"],
           "rollout": {"reason": "state_dimension_added_in_head", "checkpoint": "immutable-v1.22"}}
name, = schema["rename_attributes"]["apply_to_metrics"]
assert schema["rename_attributes"]["attribute_map"] == {old: new}
definition = excerpt("definition")
assert definition["prefix"] + "." + definition["attribute"]["id"] == old
source_declarations = {old: definition["attribute"]}
raw_head_state = next(row for row in excerpt("head")["attributes"] if row["id"] == state)
assert raw_head_state["type"]["allow_custom_values"] is False

with TemporaryDirectory(prefix="weaver-jvm-thread-evolution-") as scratch:
    temp = Path(scratch)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(temp / "cache")}

    def run(*args):
        return subprocess.run(args, capture_output=True, env=env, timeout=15)

    def config(fields):
        path = temp / "data.cue"
        path.write_text('package registry\nimport "encoding/json"\n' + "\n".join(
            f"{key}: json.Unmarshal({json.dumps(json.dumps(value))})" for key, value in fields.items()))
        return path

    def resolve(source, release):
        raw = excerpt(source)
        assert raw["metric_name"] == name
        attributes, refs = {}, {}
        for row in raw["attributes"]:
            key = row.get("ref", row.get("id"))
            refs[key] = {"requirement_level": row["requirement_level"]}
            decl = source_declarations[key] if "ref" in row else row
            # Historical V1 omitted stability; label the bounded projection
            # development as required by the current V2 authoring model.
            canonical = {k: deepcopy(v) for k, v in decl.items() if k not in {"id", "requirement_level"}}
            canonical["stability"] = "development"
            if isinstance(canonical["type"], dict):
                # The canonical enum models declared members; its value domain
                # does not preserve legacy V1 allow_custom_values. This lane
                # never accepts state-bearing records as migration input.
                canonical["type"] = {"members": [
                    {**member, "stability": "development"} for member in canonical["type"]["members"]
                ]}
            attributes[key] = canonical
        metric = {k: raw[k] for k in ("instrument", "unit", "brief")}
        metric.update(attributes=refs, stability="development")
        authored = config({"publication": {"schema_url": mapping[release]},
                           "registry": {"attributes": attributes, "metrics": {name: metric}}})
        result = run(cue, "export", root / "registry.cue", authored, "-e", "resolvedRegistry")
        assert result.returncode == 0, result.stderr.decode()
        return json.loads(result.stdout)

    baseline, head = resolve("baseline", "baseline"), resolve("head", "head")

    def invoke(expr="evolutionPlan", record=None, head=head, change=mapping, direct=False, extra=None):
        inputs = {"evolutionBaseline": baseline, "evolutionHead": head, "evolutionMapping": change}
        if record is not None:
            inputs["evolutionJVMThreadRecord"] = record
        inputs.update(extra or {})
        args = (root / "registry.cue", root / "evolution.cue", root / "evolution-projection-seed.cue", config(inputs))
        if not direct:
            checked = run(cue, "vet", "-c", *args)
            if checked.returncode:
                return checked
        return run(cue, "export", *args, "-e", expr)

    def accepted(**kwargs):
        result = invoke(**kwargs)
        assert result.returncode == 0, result.stderr.decode()
        return json.loads(result.stdout)

    def refused(**kwargs):
        result = invoke(**kwargs)
        assert result.returncode and not result.stdout, (kwargs, result)

    plan = accepted()
    assert plan["mode"] == "conditionally_reversible"
    assert plan["operation"]["scope"] == [name]
    assert plan["operation"]["forward"] == {old: new}
    assert plan["operation"]["reverse"] == {new: old}
    assert plan["operation"]["inverse_scope"] == "only_records_without_jvm_thread_state"
    assert plan["operation"]["deployment_rollback_proven"] is False

    def record(direction, attrs, count=9007199254740993):
        release = "baseline" if direction == "forward" else "head"
        return {"direction": direction, "value": {"schema_url": mapping[release], "metric": name,
                                                  "count": count, "attributes": attrs}}

    expr = "evolvedJVMThreadRecord"
    for value in (True, False):
        assert accepted(expr=expr, record=record("forward", {old: value})) == record("reverse", {new: value})["value"]
        # Independently authored at head, not first produced by forward conversion.
        assert accepted(expr=expr, record=record("reverse", {new: value}, 11)) == record("forward", {old: value}, 11)["value"]
    assert accepted(expr=expr, record=record("reverse", {})) == record("forward", {})["value"]
    for candidate in (
        record("reverse", {new: False, state: "running"}),  # Unknown state
        record("reverse", {state: "runnable"}),            # Real head value without daemon
        record("reverse", {new: False, state: "blocked"}), # Real head value, never dropped
        record("reverse", {new: False, old: True}),
        record("reverse", {new: 0}),
        record("forward", {old: "false"}),
        record("forward", {old: True}, -1),
    ):
        refused(expr=expr, record=candidate)
        refused(expr=expr, record=candidate, direct=True)
    for direction, key in (("forward", old), ("reverse", new)):
        wrong_era = record(direction, {key: True})
        wrong_era["value"]["schema_url"] = mapping["head" if direction == "forward" else "baseline"]
        refused(expr=expr, record=wrong_era)
        refused(expr=expr, record=wrong_era, direct=True)
    other = record("reverse", {new: True})
    other["value"]["metric"] = "jvm.class.count"
    refused(expr=expr, record=other, direct=True)

    bad_head = deepcopy(head)
    bad_head["metrics"][name]["attributes"][new]["requirement_level"] = "required"
    refused(head=bad_head)
    absent_domain = deepcopy(head)
    for catalog in ("local", "visible"):
        del absent_domain["attributes"][catalog][state]
    del absent_domain["metrics"][name]["attributes"][state]
    del absent_domain["explicit_enum_values"]
    refused(head=absent_domain)
    refused(change={**mapping, "mode": "reversible"})
    refused(change={**mapping, "metric_renames": [{"from": "lab.a", "to": "lab.b"}]})
    rpc_fan_in = {
        "rpc.connect_rpc.request.metadata": "rpc.request.metadata",
        "rpc.grpc.request.metadata": "rpc.request.metadata",
    }
    refused(change={**mapping, "rpc_request_metadata_fan_in": rpc_fan_in})
    refused(extra={"evolutionRPCRequestMetadataRecord": {
        "direction": "forward", "value": {"schema_url": mapping["baseline"], "attributes": [
            {"key": "rpc.grpc.request.metadata.x-check", "values": ["unrelated"]},
        ]},
    }})
    refused(extra={"evolutionRecordInput": record("reverse", {new: True})})
PY
