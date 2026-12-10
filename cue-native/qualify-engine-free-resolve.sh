#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
export TERM=dumb NO_COLOR=1
exec python3 - "$@" <<'PY'
"""Qualify structured resolve and early refusal through compiled CLI profiles."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

stock_only = sys.argv[1:] == ["--stock-only"]
assert stock_only or not sys.argv[1:], sys.argv[1:]
repo = Path.cwd()
fixture = repo / "cue-native/testdata/events/registry.cue"


def binary(name, fallback=""):
    path = shutil.which(os.environ.get(name, fallback))
    assert path, name
    return Path(path).resolve(strict=True)


stock = binary("WEAVER", "weaver")
assert subprocess.check_output([stock, "--version"]).strip() == b"weaver 0.29.0"
if not stock_only:
    default = binary("WEAVER_LEGACY_CLI")
    engine_free = binary("WEAVER_ENGINE_FREE_CLI")
    assert not default.samefile(engine_free)


with tempfile.TemporaryDirectory(prefix="weaver-engine-free-resolve-") as path:
    root = Path(path)
    config = root / "weaver.toml"
    config.write_text("")
    home = root / "home"
    home.mkdir()
    v1, v2 = root / "v1", root / "v2"
    for folder in (v1, v2):
        folder.mkdir()
    (v1 / "model.yaml").write_text("""groups:
  - id: registry.demo
    type: attribute_group
    brief: Demo attribute registry.
    stability: stable
    attributes:
      - id: demo.name
        type: string
        brief: Demo attribute.
        examples: "station"
        requirement_level: required
        stability: stable
""")
    url = "https://example.test/resolve/1.0.0"
    (v2 / "manifest.yaml").write_text(f"""file_format: definition_manifest/2.0
schema_url: {url}
stability: stable
""")
    (v2 / "model.yaml").write_text("""file_format: definition/2
attributes:
  - key: demo.name
    type: string
    brief: Demo name.
    examples: "station"
    stability: stable
events:
  - name: demo.completed
    brief: Demo completion.
    requirement_level: opt_in
    stability: stable
    attributes:
      - ref: demo.name
        requirement_level: required
""")
    publication = root / "publication.cue"
    publication.write_text(f'package registry\npublication: {{schema_url: "{url}", stability: "stable"}}\n')
    env = {**os.environ, "HOME": str(home), "XDG_CACHE_HOME": str(home / ".cache")}

    def run(binary, source, *args, future=False):
        return subprocess.run([binary, "--quiet", "--config", config,
                               *(["--future"] if future else []),
                               "registry", "resolve", "--diagnostic-format", "json",
                               "--skip-policies", *source, *args],
                              cwd=root, env=env, capture_output=True, timeout=25)

    def success(result, name):
        assert result.returncode == 0, result
        if name == "v2":
            warnings = json.loads(result.stderr)
            assert len(warnings) == 1, result
            assert "UnstableFileFormat" in warnings[0]["error"]["FailToResolveDefinition"], result
        else:
            assert not result.stderr, result
        return result.stdout

    def compare(binaries, source, name):
        for fmt in ("JsOn", "YAML", "jsonl", "MUTE"):
            output = root / f"{name}-{fmt}"
            stdout = None
            payload = None
            for binary in binaries:
                actual = success(run(binary, source, "--format", fmt), name)
                assert success(run(binary, source, "--format", fmt, "-o", output), name) == b""
                if fmt == "MUTE":
                    assert not output.exists() and not actual
                    continue
                data = output.read_bytes()
                assert actual and data, (name, fmt, binary)
                if fmt.lower() in ("json", "jsonl"):
                    parsed = json.loads(actual)
                    assert parsed and json.loads(data) == parsed, (fmt, binary)
                if fmt == "jsonl":
                    assert len(actual.splitlines()) == len(data.splitlines()) == 1
                if stdout is not None:
                    assert actual == stdout and data == payload, (name, fmt, binary)
                stdout, payload = actual, data
                output.unlink()

    old_modes = (stock,) if stock_only else (stock, default, engine_free)
    compare(old_modes, ("--v2=false", "-r", v1), "v1")
    compare(old_modes, ("--v2", "-r", v2), "v2")
    if not stock_only:
        compare((default, engine_free),
                ("--v2", "--cue-file", fixture, "--cue-file", publication), "cue")
        absent_registry = root / "absent-registry"
        sentinel = root / "sentinel"
        absent = root / "absent"
        sentinel.write_bytes(b"preserve this output\n")
        for output in (sentinel, absent):
            source = ("--v2", "-r", absent_registry)
            failure = run(engine_free, source, "--format", "missing-template", "-o", output)
            assert failure.returncode == 1 and not failure.stdout, failure
            assert b"Jinja templates are unavailable" in failure.stderr, failure
            default_failure = run(default, source, "--format", "missing-template", "-o", output)
            assert default_failure.returncode == 1 and not default_failure.stdout, default_failure
            assert b"absent-registry" in default_failure.stderr, default_failure
            assert b"Jinja templates are unavailable" not in default_failure.stderr, default_failure
            invalid_source = run(engine_free, source, "--format", "json", "-o", output)
            assert invalid_source.returncode == 1 and not invalid_source.stdout, invalid_source
            assert b"absent-registry" in invalid_source.stderr, invalid_source
            deprecated = run(engine_free, source, "--format", "missing-template", "-o", output, future=True)
            assert deprecated.returncode == 1 and not deprecated.stdout, deprecated
            assert b"command is deprecated" in deprecated.stderr, deprecated
            assert sentinel.read_bytes() == b"preserve this output\n" and not absent.exists()

print("Structured registry resolve qualification passed.")
PY
