#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path.cwd()
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
native = Path(os.environ["WEAVER_CLI"]).resolve()
fixture = Path(os.environ["WEAVER_SEMCONV_V140"]).resolve()
cue = os.environ.get("CUE", "cue")
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"

with tempfile.TemporaryDirectory(prefix="weaver-v1-directory-package-") as scratch:
    work = Path(scratch)
    source = work / "authored"
    source.mkdir()
    config = work / "empty.toml"
    config.touch()
    owner = "https://signalr.example/schemas/1.0.0"
    definition_manifest = (
        f"file_format: definition_manifest/2.0\nschema_url: {owner}\n"
        "description: Pristine two-file SignalR authoring.\n"
    )

    def run(bin, location, output, *flags, cfg=config):
        result = subprocess.run(
            [bin, "--quiet", "--config", cfg, "registry", "package",
             *([] if location is None else ["-r", location]),
             "--v2", "--diagnostic-format", "json", "--resolved-registry-uri",
             "resolved.yaml", "-o", output, *flags], cwd=work, capture_output=True,
             timeout=60, env={**os.environ, "NO_COLOR": "1"})
        assert not result.stdout, result
        return result

    def snapshot(folder):
        return {f.name: (f.read_bytes(), f.stat().st_ino, f.stat().st_mtime_ns)
                for f in folder.iterdir()} if folder.exists() else None

    def refuse(location, output, reason, *flags, cfg=config):
        before = snapshot(output)
        result = run(native, location, output, *flags, cfg=cfg)
        assert result.returncode == 1, result
        assert any(reason in row["diagnostic"]["message"]
                   for row in json.loads(result.stderr)), result
        assert snapshot(output) == before

    def read(folder):
        assert {p.name for p in folder.iterdir()} == {"manifest.yaml", "resolved.yaml"}
        return {p.name: json.loads(subprocess.check_output([cue, "export", p], timeout=20))
                for p in folder.iterdir()}

    for name, hash_, basename in (
        ("registry", "842ee3d5dbf955af75692ff0d92eb2141d75dde3cb69d457fb05a894a9a321c9", "z attributes.yaml"),
        ("metrics", "ca7fc129df8699d7737117465d4289d8b764ce58c67b2ddff384b2b1f7fc3aa1", "a metrics.yml"),
    ):
        content = subprocess.check_output(["git", "-C", fixture, "show", f"{pin}:model/signalr/{name}.yaml"])
        assert hashlib.sha256(content).hexdigest() == hash_
        (source / basename).write_bytes(content)

    manifest = source / "manifest.yaml"
    manifest.write_text(definition_manifest)
    sources_before = snapshot(source)
    legacy, published = work / "stock", work / "cue"
    policy_skip = ("--cue-v1-directory", "--skip-policies")
    assert (expected := run(stock, source, legacy)).returncode == 0, expected
    assert (actual := run(native, source, published, *policy_skip)).returncode == 0, actual
    assert actual.stderr == expected.stderr == b""
    assert snapshot(source) == sources_before
    decoded = read(published)
    assert decoded == read(legacy)
    assert decoded["manifest.yaml"]["stability"] == "development"
    assert len(decoded["resolved.yaml"]["registry"]["metrics"]) == 2

    # A separate stock consumer reads the published dependency by exact owner.
    consumer = work / "consumer"
    consumer.mkdir()
    (consumer / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://consumer.example/schemas/1.0.0\n"
        f"dependencies:\n  - schema_url: {owner}\n    registry_path: '{published}'\n"
    )
    (consumer / "model.yaml").write_text(
        "file_format: definition/2\nmetrics:\n  - name: example.signalr.count\n"
        '    brief: SignalR count.\n    instrument: counter\n    unit: "{count}"\n'
        "    stability: stable\n    requirement_level: recommended\n    attributes:\n"
        "      - ref: signalr.transport\n        requirement_level: required\n"
    )
    downstream = work / "consumer-published"
    assert (consumed := run(stock, consumer, downstream)).returncode == 0, consumed
    registry = read(downstream)["resolved.yaml"]
    assert registry["dependencies"] == [owner]
    metric, = registry["registry"]["metrics"]
    binding, = metric["attributes"]
    attribute = registry["attribute_catalog"][binding["base"]]
    assert attribute["key"] == "signalr.transport" and len(attribute["type"]["members"]) == 3

    manifest.write_text(definition_manifest.split("\n", 1)[1])
    manifest_legacy = work / "manifest-legacy-stock"
    manifest_native = work / "manifest-legacy-cue"
    prior = run(stock, source, manifest_legacy)
    current = run(native, source, manifest_native, *policy_skip)
    assert prior.returncode == current.returncode == 0, (prior, current)
    prior_warning, = json.loads(prior.stderr)
    current_warning, = json.loads(current.stderr)
    assert current_warning == prior_warning
    assert current_warning["error"] == {"MissingManifestFileFormat": {
        "path": str(manifest), "expected_format": "definition_manifest/2.0"}}
    assert read(manifest_native) == read(manifest_legacy) == decoded
    manifest.write_text(definition_manifest)

    absent = work / "refused"
    refuse(source, absent, "requires policy skipping", "--cue-v1-directory")
    refuse(source, absent, "no other source", *policy_skip, "--include-unreferenced")
    for kind in ("metric", "span"):
        flag = f"--staged-{kind}-request"
        missing = work / f"missing-{kind}.json"
        for cli_flags in ((*policy_skip, flag, missing), (flag, missing, *policy_skip)):
            # Do not pass -r, which independently conflicts with staged requests.
            cli = run(native, None, absent, *cli_flags)
            assert cli.returncode == 2 and b"cannot be used with" in cli.stderr, cli
        conflict = work / f"conflict-{kind}.toml"
        conflict.write_text(f"[package]\nstaged_{kind}_request = {json.dumps(str(missing))}\n")
        refuse(source, absent, "no other source", *policy_skip, cfg=conflict)

    refuse(source, published, "Failed to write output file", *policy_skip)
    manifest.unlink()
    refuse(source, absent, "manifest", *policy_skip)
    manifest.write_text(definition_manifest + "dependencies: [{schema_url: https://other.example/1.0.0}]\n")
    refuse(source, absent, "dependencies", *policy_skip)
    manifest.write_text(definition_manifest)

    unsupported = work / "legacy-only"
    shutil.copytree(root / "crates/weaver_resolver/data/registry-test-10-prefix-refs/registry", unsupported)
    (unsupported / "manifest.yaml").write_text(definition_manifest)
    for bin in (stock, native):
        output = work / ("old-stock" if bin == stock else "old-weaver")
        assert (plain := run(bin, unsupported, output, "--skip-policies")).returncode == 0, plain
    refuse(unsupported, absent, "experimental", *policy_skip)
    refuse(unsupported, published, "experimental", *policy_skip)

    (source / "v2.yaml").write_text("file_format: definition/2\n")
    refuse(source, absent, "legacy_directory_format", *policy_skip)
    (source / "v2.yaml").unlink()
    (source / "registry-policy.cue").write_text("package registry\n")
    refuse(source, absent, "does not accept a policy sidecar", *policy_skip)
    print("Explicit V1 directory package: pristine stock equality, downstream consumption, and no-write guards.")
PY
