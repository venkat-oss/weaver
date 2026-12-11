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

root = Path("cue-native")
cue = os.environ.get("CUE", "cue")
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
fixture = Path(os.environ["WEAVER_SEMCONV_V140"])
model = root / "registry.cue"
native = root / "evolution.cue"
seed = root / "evolution-projection-seed.cue"
composition = root / "evolution-composition.cue"
batch_model = root / "evolution-batch.cue"

with TemporaryDirectory(prefix="weaver-jvm-rename-") as scratch:
    temp = Path(scratch)

    def run(*args, **kwargs):
        return subprocess.run(args, capture_output=True, timeout=30, **kwargs)

    def pinned(path, digest):
        raw = subprocess.check_output(["git", "-C", fixture, "show", f"{pin}:{path}"])
        assert sha256(raw).hexdigest() == digest
        local = temp / "source.yaml"
        local.write_bytes(raw)
        return json.loads(run(cue, "export", local, check=True).stdout)

    one = pinned("schemas/1.21.0", "760446fd82516329d82a79922670740373e8252428599dca4e56294a315604f3")
    two = pinned("schemas/1.22.0", "ab5b413a6ed261ef638692e6bb1917d0dd77ef4e5182a26d2aa87e21a79c02ee")
    current = pinned("model/jvm/metrics.yaml", "06e804f93b7b2e072b47a1a36afb461eda160316d33cbfd41aab86dcbf686fa0")
    def endpoint(file, version, source):
        result, = [row["rename_metrics"][source] for row in file["versions"][version]["metrics"]["changes"]
                   if source in row.get("rename_metrics", {})]
        return result

    old_name = "process.runtime.jvm.cpu.utilization"
    middle_name = endpoint(one, "1.21.0", old_name)
    head_name = endpoint(two, "1.22.0", middle_name)
    assert (middle_name, head_name) == ("process.runtime.jvm.cpu.recent_utilization", "jvm.cpu.recent_utilization")
    urls = ("https://opentelemetry.io/schemas/1.20.0", one["schema_url"], two["schema_url"])
    names = (old_name, middle_name, head_name)
    source, = [group for group in current["groups"] if group.get("metric_name") == head_name]
    definition = {key: source[key] for key in ("instrument", "unit", "stability", "brief", "note", "annotations")}
    assert definition["annotations"]["code_generation"]["metric_value_type"] == "double"
    definition["requirement_level"] = "recommended"  # Exercise authored presence equivalence.

    def write_cue(path, data):
        path.write_text("package registry\nimport \"encoding/json\"\n" + "\n".join(
            f"{key}: json.Unmarshal({json.dumps(json.dumps(value))})" for key, value in data.items()))
        return path

    def authored(index, contents=definition, tag=None):
        path = temp / f"{tag or index}.cue"
        return write_cue(path, {"publication": {"schema_url": urls[index]},
                                "registry": {"metrics": {names[index]: contents}}})

    def snapshot(path):
        run(cue, "vet", "-c", model, path, check=True)
        return json.loads(run(cue, "export", model, path, "-e", "resolvedRegistry", check=True).stdout)

    authored_files = [authored(index) for index in range(3)]
    snapshots = [snapshot(path) for path in authored_files]
    assert all(s["explicit_requirements"]["metrics"][name] == {"requirement_level": "recommended"}
               for s, name in zip(snapshots, names))
    assert all({k: v for k, v in s["metrics"][name].items() if k != "name"}
               == {k: v for k, v in snapshots[0]["metrics"][old_name].items() if k != "name"}
               for s, name in zip(snapshots, names))
    def mapping(edge):
        return {"mapping_version": "weaver.cue/evolution/1", "mode": "reversible",
                "baseline": urls[edge], "head": urls[edge + 1],
                "metric_renames": [{"from": names[edge], "to": names[edge + 1]}]}

    def dispatch(expression, sources, fields):
        overlay = write_cue(temp / "overlay.cue", fields)
        args = (*sources, overlay)
        valid = run(cue, "vet", "-c", *args)
        if valid.returncode != 0:
            return valid
        return run(cue, "export", *args, "-e", expression)

    def edge(index, batch=None, pair=None):
        before, after = pair or snapshots[index:index+2]
        fields = {"evolutionBaseline": before, "evolutionHead": after, "evolutionMapping": mapping(index)}
        if batch is None:
            return dispatch("evolutionPlan", (model, native, seed), fields)
        return dispatch("evolvedMetricBatch", (model, native, seed, batch_model),
                        {**fields, "evolutionBatch": batch})

    def plan_pair(first, second):
        return dispatch("compositionMode", (model, seed, composition), {"_first": first, "_next": second})

    def decoded(res):
        assert res.returncode == 0 and not res.stderr, res
        return json.loads(res.stdout)

    def refusal(res):
        assert res.returncode != 0 and not res.stdout and res.stderr, res

    left, right = (decoded(edge(index)) for index in range(2))
    assert decoded(plan_pair(left, right)) == "reversible"
    refusal(plan_pair(left, {**right, "from": "https://opentelemetry.io/schemas/1.21.1"}))
    refusal(plan_pair(left, {**right, "forward": {"lab.unaligned": head_name},
                             "reverse": {head_name: "lab.unaligned"}}))
    refusal(plan_pair(left, {**right, "forward": {middle_name: old_name}, "reverse": {old_name: middle_name}}))
    refusal(plan_pair(left, {**right, "reverse": {head_name: "lab.wrong"}}))
    refusal(plan_pair(left, {**right, "to": right["from"]}))
    refusal(plan_pair(left, {**right, "forward": {middle_name: head_name, "lab.a": "lab.b"},
                             "reverse": {head_name: middle_name, "lab.b": "lab.a"}}))
    refusal(plan_pair(left, {**right, "operation": {"kind": "span_attribute_rename"}}))
    drift = authored(1, {**definition, "note": "Same URL, changed semantics."}, "drift")
    drift_snapshot = snapshot(drift)
    assert drift_snapshot["publication"]["schema_url"] == snapshots[1]["publication"]["schema_url"]
    refusal(edge(0, pair=[snapshots[0], drift_snapshot]))
    refusal(edge(1, pair=[drift_snapshot, snapshots[2]]))
    omitted = snapshot(authored(1, {k: v for k, v in definition.items() if k != "requirement_level"}, "omitted"))
    refusal(edge(0, pair=[snapshots[0], omitted]))

    # Independently authored at the HEAD; no preceding forward operation.
    post = {"contract_version": "weaver.cue/evolution-batch/1", "direction": "reverse",
            "records": [{"id": row_id, "value": {"schema_url": urls[2], "metric": head_name,
                         "payload": {"time_unix_nano": 9007199254740993, "value": 0.25, "tags": ["new", "head"]}}}
                        for row_id in ("z-new", "a-new")]}
    def at(batch, index):
        expected = deepcopy(batch)
        for row in expected["records"]:
            row["value"].update(schema_url=urls[index], metric=names[index])
        return expected

    middle = decoded(edge(1, post))
    assert middle == at(post, 1)
    older = decoded(edge(0, middle))
    assert older == at(post, 0)
    assert decoded(edge(1, decoded(edge(0, {**older, "direction": "forward"})))) == {**post, "direction": "forward"}
    wrong_record = deepcopy(post)
    wrong_record["records"][1]["value"]["metric"] = middle_name
    refusal(edge(1, wrong_record))

    if os.environ.get("WEAVER_COMPOSED_JVM_CLI", "0") == "1":
        cli = os.environ.get("WEAVER_CLI", "target/debug/weaver")
        for index in range(2):
            (temp / f"map{index}.json").write_text(json.dumps(mapping(index)))
        (temp / "head-records.json").write_text(json.dumps(post))
        config = temp / "config.toml"
        config.write_text("\n")

        def command(direction=(), middle_file=authored_files[1], output=()):
            return run(cli, "--quiet", "--config", config, "registry", "diff", "--v2", "--format", "json",
                       "--cue-baseline-file", authored_files[0], "--cue-file", authored_files[2],
                       "--cue-evolution-middle-file", middle_file, "--cue-evolution-map", temp / "map0.json",
                       "--cue-evolution-next-map", temp / "map1.json", "--cue-evolution-batch", temp / "head-records.json",
                       *direction, *output)

        direction = ("--cue-evolution-direction", "reverse")
        assert decoded(command(direction)) == older
        missing = temp / "missing"
        refusal(command(output=("-o", missing)))
        assert not missing.exists()
        refusal(command(direction, drift, ("-o", missing)))
        assert not missing.exists()
        target = temp / "saved"
        target.mkdir()
        sentinel = target / "evolved-metric-batch.json"
        sentinel.write_text("keep existing")
        refusal(command(direction, output=("-o", target)))
        assert list(target.iterdir()) == [sentinel] and sentinel.read_text() == "keep existing"

print("Pinned JVM rename chain: same validated middle, exact ordered independent rollback, unsafe joins refused.")
PY
