#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "${1:-}" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

mode = sys.argv[1]
assert mode in ("", "--engine-free", "--direct")
root = Path.cwd()
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
candidate = Path(os.environ["WEAVER_CLI"]).resolve()
cue = os.environ.get("CUE", "cue")
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
env = {**os.environ, "NO_COLOR": "1"}
owner = "https://example.test/maturity/1.0.0"

with tempfile.TemporaryDirectory(prefix="weaver-directory-maturity-") as work:
    tmp = Path(work)
    config = tmp / "empty.toml"
    config.touch()
    source = tmp / "model"
    source.mkdir()
    manifest = source / "manifest.yaml"
    head = "file_format: definition/2\n"
    # Intentionally create the provider file second. Its lexical position,
    # rather than filesystem iteration, determines native warning order.
    (source / "z-first-created.yaml").write_text(head +
        '''metrics:
  - name: demo.z
    instrument: counter
    unit: "{count}"
    stability: stable
    brief: Z count.
    requirement_level: recommended
    attributes:
      - ref: demo.label
        requirement_level: required
''')
    (source / "a second.yml").write_text(head +
        '''attributes:
  - key: demo.label
    type: string
    stability: stable
    brief: Metric label.
metrics:
  - name: demo.a
    instrument: counter
    unit: "{count}"
    stability: stable
    brief: A count.
    requirement_level: recommended
    attributes:
      - ref: demo.label
        requirement_level: required
''')

    def call(binary, model, output):
        result = subprocess.run([binary, "--quiet", "--config", config, "registry", "package",
                                 "--v2", "-r", model, "-o", output, "--diagnostic-format", "json",
                                 "--resolved-registry-uri", "resolved.yaml"],
                                cwd=tmp, env=env, capture_output=True, timeout=30)
        assert not result.stdout, result
        return result

    def decode(folder):
        return {name: json.loads(subprocess.check_output([cue, "export", folder / name], timeout=15))
                for name in ("manifest.yaml", "resolved.yaml")}

    def write_stage(dest):
        stage = tmp / f"stage-{dest.name}"
        stage.mkdir()
        snapshots = []
        for index, item in enumerate(sorted(source.iterdir())):
            name = stage / f"part{index}.cue"
            labels = ["-l", "_directoryManifests:"] if item == manifest else [
                "-l", "_directoryDefinitions:", "-l", json.dumps(item.name) + ":"]
            subprocess.run([cue, "import", "-p", "registry", "--list", *labels, "yaml:", item, "-o", name],
                           env=env, check=True, timeout=15)
            snapshots.append(name)
        projection = [root / "cue-native" / name for name in (
            "registry.cue", "materialized.cue", "import-v2.cue", "directory-check.cue",
            "directory-manifest.cue", "directory-publication.cue", "package.cue")]
        cmd = [cue, "export", *projection, *snapshots, "-e", "publicationWire"]
        payload = json.loads(subprocess.check_output(cmd, env=env, timeout=15))
        dest.mkdir()
        for kind, data in payload.items():
            (dest / f"{kind}.yaml").write_text(data)
        if "stability: experimental" in manifest.read_text():
            raw = json.loads(subprocess.check_output(
                [*cmd[:-2], "-e", "_directoryManifests[0].stability"], env=env, timeout=15))
            assert raw == "experimental"

    def provenance(row):
        return row["error"]["FailToResolveDefinition"]["UnstableFileFormat"]["provenance"]

    for authored, expected, description in (
        ("alpha", "alpha", None),
        ("beta", "beta", ""),
        ("release_candidate", "release_candidate", "Ready soon."),
        ("experimental", "development", ""),
        (None, "development", None),
    ):
        label = authored or "omitted"
        manifest.write_text(f"file_format: definition_manifest/2.0\nschema_url: {owner}\n"
                            + (f"stability: {authored}\n" if authored else "")
                            + (f"description: {json.dumps(description)}\n" if description is not None else ""))
        expected_path, actual_path = tmp / f"{label}-stock", tmp / f"{label}-cue"
        result = call(stock, source, expected_path)
        assert result.returncode == 0, result
        if mode == "--direct":
            write_stage(actual_path)
        else:
            actual = call(candidate, source, actual_path)
            assert actual.returncode == 0, actual
            warnings = json.loads(actual.stderr)
            assert sorted(warnings, key=provenance) == sorted(json.loads(result.stderr), key=provenance)
            if mode == "--engine-free":
                assert warnings == sorted(warnings, key=provenance), warnings
        decoded = decode(actual_path)
        assert decoded == decode(expected_path), decoded
        wire_manifest = decoded["manifest.yaml"]
        assert wire_manifest["stability"] == expected
        assert ("description" in wire_manifest) == (description is not None)
        assert wire_manifest.get("description") == description
        wire = decoded["resolved.yaml"]
        assert [row["name"] for row in wire["registry"]["metrics"]] == ["demo.a", "demo.z"]
        assert len(wire["attribute_catalog"]) == 1
        assert all(row["attributes"][0]["base"] == 0 for row in wire["registry"]["metrics"])

    # Stock consumes the native release candidate publication in a separate registry.
    consumer = tmp / "consumer"
    consumer.mkdir()
    (consumer / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://consumer.example/maturity/1.0.0\n"
        f"dependencies:\n  - schema_url: {owner}\n    registry_path: '{tmp / 'release_candidate-cue'}'\n")
    (consumer / "model.yaml").write_bytes((source / "z-first-created.yaml").read_bytes())
    downstream = tmp / "downstream"
    result = call(stock, consumer, downstream)
    assert result.returncode == 0, result
    wire = decode(downstream)["resolved.yaml"]
    assert wire["dependencies"] == [owner]
    row, = wire["registry"]["metrics"]
    assert wire["attribute_catalog"][row["attributes"][0]["base"]]["key"] == "demo.label"

    if mode == "--engine-free":
        existing = tmp / "beta-cue"
        before = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in existing.iterdir()}
        manifest.write_text(f"file_format: definition_manifest/2.0\nschema_url: {owner}\nstability: deprecated\n")
        for path in (tmp / "invalid", existing):
            refused = call(candidate, source, path)
            assert refused.returncode == 1 and b"stability" in refused.stderr, refused
        assert not (tmp / "invalid").exists()
        assert before == {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in existing.iterdir()}
    print("Directory maturity: exact stock publication, manifest presence, stable wire order and downstream readback.")
PY
