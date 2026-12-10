#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualification of the intentional enum member ID model boundary."""
import hashlib
import json
import os
import subprocess

CASE_ID = "naming_conventions/enum_member_id_collision"


def require(condition, message):
    if not condition:
        raise ValueError(f"enum ID boundary: {message}")


def qualify_enum_boundary(cue, native, source, fixture, work, stock, current_legacy=None):
    """Record model probes separately from late policy diagnostics."""
    work.mkdir(parents=True)
    model = fixture / "current/model.yaml"
    env = {**os.environ, "NO_COLOR": "1"}
    env.pop("UPDATE_EXPECTED", None)
    processes = []

    def run(*args, status=0):
        argv = list(map(str, args))
        result = subprocess.run(argv, cwd=work, env=env, capture_output=True, timeout=60)
        process = {"argv": argv, "exit": result.returncode}
        for channel in ("stdout", "stderr"):
            data = getattr(result, channel)
            file_name = f"process-{len(processes) + 1:02}.{channel}"
            (work / file_name).write_bytes(data)
            process[channel] = {"file": file_name, "sha256": hashlib.sha256(data).hexdigest()}
        processes.append(process)
        if result.returncode != status:
            raise ValueError(
                f"{argv}: wanted exit {status}, got {result.returncode}: "
                f"{result.stdout[-2000:]!r} {result.stderr[-2000:]!r}"
            )
        return result

    imp = run(cue, "export", source / "registry.cue",
              source / "import-v2.cue", model, "-l", "source:",
              "-e", "registry", status=1)
    require(not imp.stdout and b"_memberIDs" in imp.stderr and b"list.UniqueItems" in imp.stderr,
            "the importer must reject duplicate IDs before emitting a registry")

    # Exercise the CLI's CUE authoring path without first running the rejecting
    # importer; adapt only the enclosing key shape, not the fixture content.
    definition = json.loads(run(cue, "export", model).stdout)
    attribute, = definition["attributes"]
    key = attribute.pop("key")
    members = attribute["type"]["members"]
    require(key == "test.enum", "unexpected fixture attribute")
    require([m["id"] for m in members] == ["member", "member"],
            "fixture must contain duplicate IDs")
    require([m["value"] for m in members] == ["value1", "value2"],
            "fixture must contain distinct values")

    def write_input(name):
        data = work / f"{name}.json"
        data.write_text(json.dumps({"registry": {"attributes": {key: attribute}},
                                   "publication": {
                                       "schema_url": "https://test.example/schemas/1.0.0",
                                       "stability": "stable",
                                   }}))
        target = work / f"{name}.cue"
        run(cue, "import", "-p", "registry", data, "-o", target)
        return target

    bad = write_input("duplicate")
    members[1]["id"] = "other"
    good = write_input("unique")
    tools = work / "bin"
    tools.mkdir()
    (tools / "cue").symlink_to(cue.resolve())
    env["PATH"] = str(tools) + os.pathsep + env.get("PATH", os.defpath)
    (work / "weaver.toml").write_text("# Intentionally empty configuration.\n")
    cli = [native, "--quiet", "--config", "weaver.toml", "registry"]
    opts = ["--v2", "--skip-policies", "--diagnostic-format", "json", "--diagnostic-stdout"]
    pack = ["package", *opts, "--resolved-registry-uri", "resolved.yaml"]

    def assert_refuses(command, *args):
        result = run(*cli, command, *args, status=1)
        require(not result.stderr, "the CLI must report structured diagnostics on stdout")
        records = json.loads(result.stdout)
        error, = [r["error"] for r in records]
        message = error["Config"]["error"]
        for text in ("cue vet failed", key, "_memberIDs", "list.UniqueItems", '["member","member"]'):
            require(text in message, f"missing structural diagnostic context: {text}")
        require("violation" not in error, "structural rejections aren't policy findings")

    assert_refuses("check", *opts, "--cue-file", bad)
    refused = work / "refused"
    assert_refuses(*pack, "--cue-file", bad, "-o", refused)
    require(not refused.exists(), "rejected package created a destination")
    refused.mkdir()
    sentinels = {"manifest.yaml": b"keep manifest\n", "resolved.yaml": b"keep payload\n"}
    for name, data in sentinels.items():
        (refused / name).write_bytes(data)
    assert_refuses(*pack, "--cue-file", bad, "-o", refused)
    require({p.name: p.read_bytes() for p in refused.iterdir()} == sentinels,
            "rejected package changed the existing destination")

    run(*cli, "check", *opts, "--cue-file", good)
    run(*cli, *pack, "--cue-file", good, "-o", work / "unique")
    wire = json.loads(run(cue, "export", work / "unique/resolved.yaml").stdout)
    entry, = wire["attribute_catalog"]
    require(entry["type"]["members"] == members,
            "publication changed the valid enum member types, values or order")

    proof = {
        "id": CASE_ID,
        "disposition": "verified_structural_refusal_not_policy_parity",
        "locked_input_sha256": hashlib.sha256(model.read_bytes()).hexdigest(),
        "stock": stock,
        "current_legacy": current_legacy,
        "checks": {
            "import_refused": True,
            "check_refused_with_policies_skipped": True,
            "package_refused_without_creating_destination": True,
            "package_refused_without_clobbering_existing_bytes": True,
            "unique_ids_round_trip_in_order": True,
        },
        "processes": processes,
    }
    (work / "result.json").write_text(json.dumps(proof, indent=2) + "\n")
    return proof
