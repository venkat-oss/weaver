#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "$@" <<'PY'
from copy import deepcopy
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

root = Path.cwd() / "cue-native"
cue = os.environ.get("CUE", "cue")
if len(sys.argv) > 2:
    raise SystemExit("usage: test-rpc-metadata-evolution.sh [directory-of-original-upstream-files]")
originals = Path(sys.argv[1]) if len(sys.argv) == 2 else None

with TemporaryDirectory(prefix="weaver-rpc-evolution-") as scratch:
    temp = Path(scratch)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(temp / "cache")}

    def run(*args, **kwargs):
        return subprocess.run(args, capture_output=True, env=env, timeout=15, **kwargs)

    def canonical(row):
        return json.dumps(row, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()

    raw_fixture = (root / "fixtures/rpc-metadata-evolution.json").read_bytes()
    assert sha256(raw_fixture).hexdigest() == "0ee18257a62208f3f35f16fbabf9178b56fa5dca4331f4e85545773f8bc28a8f"
    fixture = json.loads(raw_fixture)
    assert fixture["fixture_version"] == "weaver.cue/rpc-metadata-source-excerpts/1"
    assert fixture["license"] == "Apache-2.0"

    old = ("rpc.connect_rpc.request.metadata", "rpc.grpc.request.metadata")
    new = "rpc.request.metadata"

    def source_rows(source_id, names):
        source = fixture["sources"][source_id]
        values = []
        for entry in source["rows"]:
            value = entry["value"]
            assert sha256(canonical(value)).hexdigest() == entry["sha256"]
            values.append(value)
        key = "from" if source_id == "schema" else "id"
        assert [v[key] for v in values] == list(names)

        # Optional audit: repeat the exact extraction against original
        # files already held locally. The normal gate is entirely offline.
        if originals is not None:
            path = source["original_url"].split("/blob/", 1)[1].replace("/", "_")
            original = (originals / path).read_bytes()
            assert sha256(original).hexdigest() == source["original_sha256"], path
            local = temp / "upstream.yaml"
            local.write_bytes(original)
            doc = json.loads(run(cue, "export", local, check=True).stdout)
            if source_id == "schema":
                declared, = [row["rename_attributes"]["attribute_map"]
                             for row in doc["versions"]["1.39.0"]["all"]["changes"]
                             if old[0] in row.get("rename_attributes", {}).get("attribute_map", {})]
                assert values == [{"from": k, "to": declared[k]} for k in old]
                assert doc["schema_url"] == source["schema_url"]
            else:
                original_rows = [row for group in doc["groups"] for row in group["attributes"]
                                 if row.get("id") in names]
                assert len(original_rows) == len(values)
                assert {row["id"]: row for row in original_rows} == {row["id"]: row for row in values}
        return values

    renames = {row["from"]: row["to"] for row in source_rows("schema", old)}
    assert renames == dict.fromkeys(old, new)
    mapping = {"mapping_version": "weaver.cue/evolution/1",
               "baseline": "https://opentelemetry.io/schemas/1.38.0",
               "head": fixture["sources"]["schema"]["schema_url"],
               "mode": "rollout_only", "rpc_request_metadata_fan_in": renames,
               "rollout": {"reason": "noninjective_key_mapping", "checkpoint": "immutable-before"}}

    def declarations(source_id, names):
        rows = source_rows(source_id, names)
        assert all(a["type"] == "template[string[]]" for a in rows)
        return {a["id"]: {k: v for k, v in a.items() if k != "id"} for a in rows}

    def write(values):
        file = temp / "data.cue"
        file.write_text('package registry\nimport "encoding/json"\n' + "\n".join(
            f"{key}: json.Unmarshal({json.dumps(json.dumps(value))})" for key, value in values.items()))
        return file

    def catalog(url, rows):
        file = write({"publication": {"schema_url": url}, "registry": {"attributes": rows}})
        args = (root / "registry.cue", file)
        result = run(cue, "export", *args, "-e", "resolvedRegistry")
        assert result.returncode == 0, result.stderr.decode()
        return json.loads(result.stdout)

    baseline = catalog(mapping["baseline"], declarations("baseline", old))
    head = catalog(mapping["head"], {**declarations("head", [new]), **declarations("retired", old)})

    def invoke(*, record=None, changes=mapping, earlier=baseline, later=head, expr="evolutionPlan", extra=None, vet=True):
        data = {"evolutionBaseline": earlier, "evolutionHead": later, "evolutionMapping": changes}
        if record is not None:
            data["evolutionRPCRequestMetadataRecord"] = record
        data.update(extra or {})
        args = (root / "registry.cue", root / "evolution.cue",
                root / "evolution-projection-seed.cue", write(data))
        if vet:
            checked = run(cue, "vet", "-c", *args)
            if checked.returncode:
                return checked
        return run(cue, "export", *args, "-e", expr)

    def valid(**kwargs):
        result = invoke(**kwargs)
        assert result.returncode == 0, result.stderr.decode()
        return json.loads(result.stdout)

    def invalid(**kwargs):
        result = invoke(**kwargs)
        assert result.returncode and not result.stdout, (kwargs, result)

    operation = valid()["operation"]
    assert operation["inverse_scope"] == "none" and "reverse" not in operation
    assert operation["deployment_rollback_proven"] is False
    assert operation["forward"] == renames

    def row(prefix, suffix="test-header", values=("a", "a", "")):
        return {"key": prefix + "." + suffix, "values": list(values)}

    def migration(*rows, direction="forward", version="baseline"):
        return {"direction": direction, "value": {"schema_url": mapping[version], "attributes": rows}}

    expr = "evolvedRPCRequestMetadata"
    one = valid(expr=expr, record=migration(row(old[0])))
    two = valid(expr=expr, record=migration(row(old[1])))
    assert one == two == {"schema_url": mapping["head"], "attributes": [row(new)]}
    mixed = valid(expr=expr, record=migration(row(old[1], "z"), row(old[0], "a", ())))
    assert mixed["attributes"] == [row(new, "z"), row(new, "a", ())]
    exact_values = ("", "café", "拼", "nul\x00line\n", "a", "a")
    assert valid(expr=expr, record=migration(row(old[0], "x_0", exact_values)))["attributes"] == [
        row(new, "x_0", exact_values),
    ]
    bounded = migration(row(old[0]))
    for wrong in (
        migration(row(old[0]), version="head"),
        {**bounded, "trace_id": "out of projection"},
        {**bounded, "value": {**bounded["value"], "trace_id": "out of projection"}},
        migration({**row(old[0]), "provenance": "out of projection"}),
        migration(row(old[0]), row(old[1])),
        migration(row(old[0]), row(old[0])),
        migration(row(new)), migration(row(old[0], "UPPER")),
        migration(row(old[0], values=(16,))),
        migration(row(new, "new-only", ("independently-authored",)), direction="reverse", version="head"),
    ):
        invalid(expr=expr, record=wrong)
        invalid(expr=expr, record=wrong, vet=False)
    invalid(changes={**mapping, "mode": "reversible"})
    invalid(changes={**mapping, "rollout": {"reason": "why", "checkpoint": ""}})
    invalid(changes={**mapping, "metric_renames": [{"from": "a", "to": "b"}]})
    invalid(extra={"evolutionRecordInput": {
        "direction": "forward", "value": {"schema_url": mapping["baseline"], "metric": "example", "payload": 1}
    }})
    bad_head = deepcopy(head)
    bad_head["attributes"]["local"][new]["type"] = "string"
    bad_head["attributes"]["visible"][new]["type"] = "string"
    invalid(later=bad_head)
    print("Verified authored RPC metadata rollout and refusal of lossy reversal.")
PY
