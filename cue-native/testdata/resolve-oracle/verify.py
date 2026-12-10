#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare stock and CUE-backed v2 resolve output and refusal behavior."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

repo = Path(sys.argv[1]).resolve()
stock = os.environ.get("WEAVER", "weaver")
native = os.environ.get("WEAVER_CLI", "target/debug/weaver")
cue = os.environ.get("CUE", "cue")
url = "https://example.test/resolve/1.0.0"
fixture = repo / "cue-native/testdata/events"


def run(args, *, future=False):
    binary, *rest = args
    common = ["--quiet", "--future"] if future else ["--quiet"]
    return subprocess.run([binary, *common, *rest], cwd=repo, capture_output=True, timeout=15)


def invoke(args, *extras):
    result = run([*args, *extras])
    assert result.returncode == 0, result.stderr.decode()
    return result.stdout


def refused(args, diagnostic, *, future=False):
    result = run(args, future=future)
    assert result.returncode != 0 and not result.stdout and diagnostic in result.stderr.decode(), result


def semantic(value):
    if isinstance(value, list):
        return [semantic(item) for item in value]
    if not isinstance(value, dict):
        return value
    return {key: semantic(item) for key, item in value.items()
            if not (key == "provenance" and set(item) == {"path"})}


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    cfg = root / "config.toml"
    cfg.write_text("", encoding="utf-8")
    source = root / "source"
    source.mkdir()
    (source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n",
        encoding="utf-8")
    (source / "model.yaml").write_bytes((fixture / "model.yaml").read_bytes())
    publication = root / "publication.cue"
    publication.write_text(
        f'package registry\npublication: {{schema_url: "{url}", stability: "stable"}}\n',
        encoding="utf-8")
    reference = [stock, "--config", cfg, "registry", "resolve", "--v2", "-r", source]
    local = [native, "--config", cfg, "registry", "resolve", "--v2", "--cue-file",
             fixture / "registry.cue", "--cue-file", publication]
    native_skip = [*local, "--skip-policies"]
    expected = json.loads(invoke(reference, "--skip-policies", "--format", "json"))
    observed = json.loads(invoke(native_skip, "--format", "JSON"))
    assert semantic(expected) == semantic(observed)
    assert set(observed) == {"schema_url", "registry", "refinements", "dependency_graph"}
    assert observed["schema_url"] == url and observed["dependency_graph"] == {url: []}
    attribute, = observed["registry"]["attributes"]
    assert attribute["key"] == "app.status" and attribute["examples"] == ["succeeded", "failed"]
    events = {event["name"]: event for event in observed["registry"]["events"]}
    assert set(events) == {"app.completed", "app.started"}
    binding, = events["app.completed"]["attributes"]
    assert binding["examples"] == "succeeded" and binding["requirement_level"] == "required"
    assert "requirement_level" not in events["app.completed"]
    assert events["app.started"]["requirement_level"] == "opt_in"
    assert {row["id"]: row for row in observed["refinements"]["events"]} == {
        name: {"id": name, **row} for name, row in events.items()}

    for name, args in (("stock", [*reference, "--skip-policies"]), ("native", native_skip)):
        yaml = root / (name + ".yaml")
        assert not invoke(args, "--output", yaml)
        assert semantic(json.loads(subprocess.check_output([cue, "export", yaml], timeout=10))) == semantic(expected)
        jsonl = root / (name + ".jsonl")
        assert not invoke(args, "--output", jsonl, "--format", "jsonl")
        line, = jsonl.read_bytes().splitlines(keepends=True)
        assert line.endswith(b"\n") and semantic(json.loads(line)) == semantic(expected)
        muted = root / (name + "-muted")
        assert not invoke(args, "--output", muted, "--format", "mute")
        assert not muted.exists()

    output = root / "forbidden.json"
    refused([*native_skip, "--format", "json", "--output", output], "deprecated", future=True)
    refused([*native_skip, "--format", "custom", "--output", output], "only accepts yaml, json, jsonl, or mute")
    refused([*native_skip, "--lineage", "--output", output], "does not support --lineage")
    refused([*local, "--output", output], "cannot enforce Weaver policies")
    refused([*native_skip, "--include-unreferenced", "--output", output],
            "does not accept legacy resolution options")
    refused([*native_skip, "--policy", root / "legacy.rego", "--output", output],
            "does not accept legacy registry policy options")
    dep = root / "dependency.cue"
    dep.write_text("""package registry
let provider = "https://provider.example/schemas/1.0.0"
registry: attribute_dependency: provider
dependencyInputs: attributeProvider: {
    schema_url: provider
    attributes: "provider.mode": {
        type: "string"
        brief: "Provider mode."
        stability: "stable"
        examples: "example"
    }
}
""", encoding="utf-8")
    refused([*native_skip, "--cue-file", dep, "--output", output], "registries without dependencies")
    assert not output.exists()

    # The stock command reports a failed after-resolution policy but writes anyway.
    (source / "deny.rego").write_text("""package after_resolution
import rego.v1
deny contains finding if {
    some event in input.registry.events
    event.name == "app.completed"
    finding := {
        "id": "resolve_oracle_forbidden_event",
        "level": "violation",
        "message": "Fixture event must not be published.",
        "signal_type": "event",
        "signal_name": event.name,
    }
}
""", encoding="utf-8")
    legacy_denial = root / "stock-denied.json"
    refused([*reference, "--output", legacy_denial, "--format", "json"], "resolve_oracle_forbidden_event")
    assert json.loads(legacy_denial.read_bytes()) == expected

    # CUE mode must refuse before both creating and truncating any artifact.
    policy = repo / "cue-native/testdata/package-policy"
    denied = [*local, "--cue-file", policy / "registry.cue", "--cue-file", policy / "violations.cue",
              "--cue-policy-file", policy / "policy.cue", "--format", "json"]
    refused([*denied, "--output", output], "forbidden_required_metric_attribute")
    assert not output.exists()
    output.write_bytes(b"previous verified artifact\n")
    refused([*denied, "--output", output], "forbidden_required_metric_attribute")
    assert output.read_bytes() == b"previous verified artifact\n"

    print("Verified stock/CUE v2 resolve formats, materialized bindings, and pre-write policy refusal.")
