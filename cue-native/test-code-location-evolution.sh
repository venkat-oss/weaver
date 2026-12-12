#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_SEMCONV_V140:?set pinned SemConv checkout}"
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
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
fixture = Path(os.environ["WEAVER_SEMCONV_V140"])

with TemporaryDirectory(prefix="weaver-code-location-evolution-") as scratch:
    temp = Path(scratch)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(temp / "cache")}

    def run(*args, **kwargs):
        return subprocess.run(args, capture_output=True, env=env, timeout=15, **kwargs)

    def pinned_yaml(relative, digest):
        yaml = subprocess.check_output(["git", "-C", fixture, "show", f"{pin}:{relative}"])
        assert sha256(yaml).hexdigest() == digest
        local = temp / "locked.yaml"
        local.write_bytes(yaml)
        return json.loads(run(cue, "export", local, check=True).stdout)

    schema = pinned_yaml("schemas/1.30.0", "7f0cae675c46425c962359e1aa0783633dc72ed246a46e5fc48a8aaadb4dce98")
    primary = schema["versions"]["1.30.0"]["all"]["changes"]
    declared, = [row["rename_attributes"]["attribute_map"] for row in primary
                 if "code.function" in row.get("rename_attributes", {}).get("attribute_map", {})]
    current = pinned_yaml("model/code/registry.yaml", "0634bdc443129b756efab2f936ad711f320c19f55551cef3625493ab2e8eb9c8")
    current_defs = {a["id"]: a["type"] for group in current["groups"] for a in group["attributes"]}
    assert {new: current_defs[new] for new in declared.values()} == {
        "code.function.name": "string", "code.file.path": "string",
        "code.line.number": "int", "code.column.number": "int",
    }
    assert current_defs["code.stacktrace"] == "string"
    assert all("code.stacktrace" not in row.get("rename_attributes", {}).get("attribute_map", {}) for row in primary)
    mapping = {"mapping_version": "weaver.cue/evolution/1",
               "baseline": "https://opentelemetry.io/schemas/1.29.0",
               "head": schema["schema_url"], "mode": "reversible", "span_attribute_rename": declared}

    def attr(key, kind, value):
        return {"key": key, "value": {"kind": kind, "value": value}}

    point = {
        "schema_url": mapping["baseline"],
        "trace_id": "0123456789abcdef0123456789abcdef",
        "span_id": "0123456789abcdef",
        "time_unix_nano": 18446744073709551615,
        "attributes": [
            attr("code.column", "int64", 9007199254740993),
            attr("code.stacktrace", "string", "example stack"),
            attr("code.function", "string", "Example.go"),
            attr("code.lineno", "int64", 51),
            attr("code.filepath", "string", "/abc/main.go"),
        ],
    }

    def catalog(version, aliases):
        keys = {**{aliases.get(old, old): current_defs[new] for old, new in declared.items()},
                "code.stacktrace": "string"}
        file = temp / ("head.cue" if aliases else "baseline.cue")
        registry = {"publication": {"schema_url": version}, "registry": {
            "attributes": {name: {"type": kind, "stability": "stable", "brief": "Scoped code location."}
                           for name, kind in keys.items()},
            "metrics": {"lab.anchor": {"instrument": "gauge", "unit": "1",
                                        "stability": "stable", "brief": "Unchanged test anchor."}},
        }}
        file.write_text("package registry\n" + "\n".join(f"{key}: {json.dumps(val)}" for key,val in registry.items()))
        args = (root / "registry.cue", file)
        run(cue, "vet", "-c", *args, check=True)
        return json.loads(run(cue, "export", *args, "-e", "resolvedRegistry", check=True).stdout)

    baseline = catalog(mapping["baseline"], {})
    head = catalog(mapping["head"], declared)
    seed = root / "evolution-projection-seed.cue"

    def migrate(direction, data, change=mapping, target=head, expression="evolvedSpan", extra=None, model=None):
        source = temp / "input.cue"
        inputs = {"evolutionBaseline": baseline, "evolutionHead": target, "evolutionMapping": change}
        if direction is not None:
            inputs["evolutionRecordInput"] = {"kind": "span_attribute_rename", "direction": direction, "value": data}
        inputs.update(extra or {})
        source.write_text('package registry\nimport "encoding/json"\n' + "\n".join(
            f"{key}: json.Unmarshal({json.dumps(json.dumps(value))})" for key, value in inputs.items()))
        args = [root / "registry.cue", root / "evolution.cue", seed, source]
        if model:
            args.append(root / model)
        validated = run(cue, "vet", "-c", *args)
        if validated.returncode != 0:
            return validated
        return run(cue, "export", *args, "-e", expression)

    plan = migrate(None, None, expression="evolutionPlan")
    assert plan.returncode == 0 and not plan.stderr, plan
    body = json.loads(plan.stdout)
    assert body == {"mapping_version": mapping["mapping_version"], "mode": "reversible",
                    "from": mapping["baseline"], "to": mapping["head"],
                    "operation": {"kind": "span_attribute_rename",
                                  "scope": "bounded_code_location_span_envelope",
                                  "forward": declared, "reverse": {v: k for k, v in declared.items()},
                                  "inverse_scope": "total_on_declared_record_domain",
                                  "deployment_rollback_proven": False}}
    for expression, source, extra in [
        ("evolvedMetricBatch", "evolution-batch.cue",
         {"evolutionBatch": {"contract_version": "weaver.cue/evolution-batch/1", "direction": "forward",
                             "records": [{"id": "one", "value": {"schema_url": mapping["baseline"],
                                         "metric": "lab.anchor", "payload": 1}}]}}),
        ("rollbackCohortAssessment", "evolution-cohort.cue",
         {"rollbackInventory": {"scope": {"baseline": mapping["baseline"], "head": mapping["head"],
                                          "metric": "lab.anchor", "cutover_id": "a", "fence_epoch": "b",
                                          "inventory_snapshot": "c"},
                                "writer_fence": "all_writers_fenced",
                                "partitions": [{"partition": "p", "generation": "g", "first_offset": 0,
                                                "after_last_offset": 0}]},
          "rollbackScans": {"scope": {"baseline": mapping["baseline"], "head": mapping["head"],
                                       "metric": "lab.anchor", "cutover_id": "a", "fence_epoch": "b",
                                       "inventory_snapshot": "c"},
                            "partitions": [{"partition": "p", "generation": "g", "records": []}]}}),
    ]:
        refusal = migrate(None, None, expression=expression, extra=extra, model=source)
        assert refusal.returncode == 1 and not refusal.stdout, refusal
    broken = deepcopy(head)
    broken["attributes"]["local"]["code.function.name"]["brief"] = "Unrelated catalog drift."
    result = migrate(None, None, target=broken, expression="evolutionPlan")
    assert result.returncode == 1 and not result.stdout, result

    # Closed comparison must still count every key and distinguish the
    # presence of optional metadata, not just compare the four rename keys.
    for label in ("extra-definition", "missing-definition", "extra-empty-note"):
        changed = deepcopy(head)
        local = changed["attributes"]["local"]
        if label == "extra-definition":
            local["lab.unrelated"] = deepcopy(local["code.stacktrace"])
        elif label == "missing-definition":
            del local["code.stacktrace"]
        else:
            assert "note" not in local["code.function.name"]
            local["code.function.name"]["note"] = ""
        refusal = migrate(None, None, target=changed, expression="evolutionPlan")
        assert refusal.returncode == 1 and not refusal.stdout, (label, refusal)
        assert b"_evolutionReady: conflicting values" in refusal.stderr, (label, refusal)

    def success(direction, case):
        result = migrate(direction, case)
        assert result.returncode == 0 and not result.stderr, result
        return json.loads(result.stdout)

    expected = {**point, "schema_url": mapping["head"],
                "attributes": [{**item, "key": declared.get(item["key"], item["key"])}
                               for item in point["attributes"]]}
    newer = success("forward", point)
    assert newer == expected and newer["attributes"][0]["value"]["value"] == 9007199254740993
    assert newer["time_unix_nano"] == 18446744073709551615
    assert success("reverse", newer) == point

    # An independently authored post-rollout record in the admitted inverse
    # domain is reversible, not just the batch generated by this transform.
    post = {**newer, "trace_id": "123456789abcdef0123456789abcdef0",
            "span_id": "ff23456789abcdef", "attributes": [
        attr("code.stacktrace", "string", "new"),
        attr("code.line.number", "int64", -9223372036854775808),
    ]}
    before = success("reverse", post)
    assert [a["key"] for a in before["attributes"]] == ["code.stacktrace", "code.lineno"]
    assert success("forward", before) == post

    def refused(direction, case, expected_error, change=mapping):
        result = migrate(direction, case, change)
        assert result.returncode == 1 and not result.stdout, result
        assert expected_error in result.stderr, result

    refused("forward", {**point, "attributes": [*point["attributes"], newer["attributes"][0]]},
            b"opposite schema")
    refused("reverse", {**newer, "attributes": point["attributes"]}, b"opposite schema")
    refused("forward", {**point, "attributes": [point["attributes"][0]] * 2}, b"duplicate span attribute key")
    refused("reverse", {**newer, "attributes": [attr("code.line.number", "string", "51")]}, b"requires int64")
    refused("reverse", point, b"schema_url")
    refused("forward", {**point, "attributes": [attr("gen_ai.openai.request.seed", "int64", 2)]},
            b"unqualified attribute gen_ai.openai.request.seed")
    refused("forward", {**point, "attributes": [attr("code.stacktrace", "int64", 2)]},
            b"code.stacktrace must remain a string")
    refused("forward", {**point, "attributes": [attr("code.column", "int64", 9223372036854775808)]}, b"9223372036854775807")
    reduced = {**mapping, "span_attribute_rename": {k: v for k, v in declared.items() if k != "code.lineno"}}
    refused("forward", point, b"code.lineno", reduced)

    direct = {"kind": "span_attribute_rename", "direction": "reverse", "value": post}
    route = migrate(None, None, expression="evolutionRecordRoute", extra={"evolutionRecordInput": direct})
    assert route.returncode == 0 and json.loads(route.stdout) == "span_attribute_rename", route
    for route_input in ({**direct, "kind": "metric"}, {**direct, "kind": None},
                        {**direct, "wire_codec": "otlp"}, {"direction": "reverse", "value": post}):
        bad = migrate(None, None, extra={"evolutionRecordInput": route_input})
        assert bad.returncode == 1 and not bad.stdout, bad

    # Opt in to the compiled CLI path with the candidate binary. The pinned
    # direct CUE gate above does not rely on an existing build.
    if os.environ.get("WEAVER_CODE_LOCATION_EVOLUTION_CLI", "0") == "1":
        cli = os.environ.get("WEAVER_CLI", "target/debug/weaver")
        config = temp / "config.toml"
        config.write_text("\n")
        mapping_file = temp / "mapping.json"
        mapping_file.write_text(json.dumps(mapping))
        record = temp / "record.json"

        def invoke(value, *extra_args):
            record.write_text(json.dumps(value))
            return run(cli, "--quiet", "--config", config, "registry", "diff", "--v2",
                       "--format", "json", "--cue-baseline-file", temp / "baseline.cue",
                       "--cue-file", temp / "head.cue", "--cue-evolution-map", mapping_file,
                       "--cue-evolution-record", record, *extra_args)

        reverse = invoke(direct)
        assert reverse.returncode == 0 and json.loads(reverse.stdout) == before, reverse
        forward = invoke({"kind": "span_attribute_rename", "direction": "forward", "value": point})
        assert forward.returncode == 0 and json.loads(forward.stdout) == expected, forward
        missing = temp / "missing"
        bad = {"direction": "reverse", "value": post}
        refusal = invoke(bad, "-o", missing)
        assert refusal.returncode != 0 and not refusal.stdout and not missing.exists(), refusal
        unknown = {**direct, "value": {**post, "attributes": [attr("rpc.request.metadata", "string", "x")]}}
        refusal = invoke(unknown, "-o", missing)
        assert refusal.returncode != 0 and not refusal.stdout and not missing.exists(), refusal
        output = temp / "published"
        published = invoke(direct, "-o", output)
        assert published.returncode == 0 and not published.stdout, published
        artifact = output / "evolved-span.json"
        assert json.loads(artifact.read_bytes()) == before
        artifact.write_text("existing sentinel")
        refusal = invoke(direct, "-o", output)
        assert refusal.returncode != 0 and not refusal.stdout, refusal
        assert list(output.iterdir()) == [artifact] and artifact.read_text() == "existing sentinel"
        print("Verified explicitly typed span CLI forward, reverse, and atomic refusal.")

    # Authentic adjacent source block: do not invert two old transport
    # attributes into an arbitrary one when there is one common new key.
    newer_schema = pinned_yaml("schemas/1.39.0", "b6f76bce2155c888736aeb5065f798ed12047671cbc99551eeafb43231500481")
    blocks = newer_schema["versions"]["1.39.0"]["all"]["changes"]
    rpc, = [row["rename_attributes"]["attribute_map"] for row in blocks
            if "rpc.grpc.request.metadata" in row.get("rename_attributes", {}).get("attribute_map", {})]
    pair = [{ "from": k, "to": rpc[k]} for k in ("rpc.grpc.request.metadata", "rpc.connect_rpc.request.metadata")]
    assert [entry["to"] for entry in pair] == ["rpc.request.metadata"] * 2
    guard = temp / "fan-in.cue"
    guard.write_text("package registry\nrenameCheck: #DisjointAttributeRenames & "
                     + json.dumps({"edges": pair}))
    result = run(cue, "export", root / "registry.cue", root / "evolution.cue", seed,
                 guard, "-e", "renameCheck")
    assert result.returncode == 1 and not result.stdout and b"fan-in is not reversible" in result.stderr, result

print("Pinned compound code-location evolution preserves exact values and order on both admitted domains; real RPC fan-in refuses inversion.")
PY
