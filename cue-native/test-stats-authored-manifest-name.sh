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

repo = Path.cwd()
cue = Path(shutil.which(os.getenv("CUE", "cue"))).resolve()
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve()
assert hashlib.sha256(stock.read_bytes()).hexdigest() == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
module = repo / "cue-native"
fixture = repo / "crates/weaver_resolver/data/correct-provenance/base"
with tempfile.TemporaryDirectory(prefix="weaver-stats-source-name-") as work:
    root = Path(work)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(root / "cache")}
    source = root / "source"
    shutil.copytree(fixture, source)
    manifest_yaml = source / "manifest.yaml"
    original = manifest_yaml.read_bytes()
    staged_model = root / "model.cue"
    staged_manifest = root / "manifest.cue"

    def run(binary, *args, check=True):
        result = subprocess.run([binary, *args], cwd=root, env=env, capture_output=True, timeout=20)
        if check:
            assert result.returncode == 0, (result.args, result.stderr)
        return result

    def bind_manifest():
        run(cue, "import", "-f", "-p", "registry", "--list", "-l", "_directoryManifests:",
            "yaml:", manifest_yaml, "-o", staged_manifest)

    def registry(binary, command, *args, check=True):
        return run(binary, "--quiet", "registry", command, "--v2", "-r", source, *args, check=check)

    def package(binary, dest, check=True):
        return registry(binary, "package", "--skip-policies", "-o", dest,
                        "--resolved-registry-uri", "resolved.yaml", check=check)

    def wire(path):
        assert set(p.name for p in path.iterdir()) == {"manifest.yaml", "resolved.yaml"}
        return {p.name: json.loads(run(cue, "export", p).stdout) for p in path.iterdir()}

    def normalized(raw):
        result = json.loads(raw)
        for signal, field in (("metrics", "metric_names"), ("events", "event_names"),
                              ("entities", "entity_types")):
            result["registry"][signal][field].sort()
        return result

    strict = [module / (name + ".cue") for name in
              ("registry", "import-v2", "directory-check", "directory-manifest")]
    strict += [staged_model, staged_manifest]
    stats = strict + [module / "stats.cue", module / "stats-manifest-source.cue"]
    run(cue, "import", "-p", "registry", "--list", "-l", "_directoryDefinitions:",
        "-l", '"semconv.yaml":', "yaml:", source / "semconv.yaml", "-o", staged_model)
    bind_manifest()
    rejected = run(cue, "vet", "-c", *strict, check=False)
    assert rejected.returncode != 0 and not rejected.stdout and b"name" in rejected.stderr
    run(cue, "vet", "-c", *stats)
    authored = json.loads(run(cue, "export", *stats, "-e", "_directoryManifests[0]").stdout)
    assert authored["name"] == "base"
    expected = root / "stock-named"
    package(stock, expected)
    expected_wire = wire(expected)
    assert "name" not in expected_wire["manifest.yaml"]
    context = json.loads(run(cue, "export", *stats, "-e", "resolvedRegistry.publication").stdout)
    assert set(context) == {"schema_url", "description"}, context
    assert expected_wire["manifest.yaml"]["stability"] == "development"
    assert context == {k: expected_wire["manifest.yaml"][k] for k in context}
    assert context["schema_url"] == authored["schema_url"] == "https://example.com/base/1.0.0"
    assert context["description"] == authored["description"]
    ordinary = registry(stock, "stats", "--format", "json")
    rendered = run(cue, "export", *stats, "-e", "statsStructured")
    assert normalized(rendered.stdout) == normalized(ordinary.stdout)

    candidate = None
    if exe := env.get("WEAVER_CLI") or env.get("WEAVER_ENGINE_FREE_CLI"):
        candidate = Path(shutil.which(exe)).resolve()
        result = registry(candidate, "stats", "--cue-local-directory", "--format", "json")
        assert normalized(result.stdout) == normalized(ordinary.stdout)
    if exe := env.get("WEAVER_ENGINE_FREE_CLI"):
        strict_binary = Path(shutil.which(exe)).resolve()
        denied = root / "native-package-denied"
        # Exercise the ordinary native directory route; --skip-policies selects
        # the retained resolver and is not evidence about CUE admission.
        result = registry(strict_binary, "package", "-o", denied,
                          "--resolved-registry-uri", "resolved.yaml",
                          "--diagnostic-format", "json", check=False)
        assert result.returncode == 1 and not result.stdout and not denied.exists(), result
        assert any("_directoryManifests.0.name: field not allowed" in msg for msg in
                   (row["diagnostic"]["message"] for row in json.loads(result.stderr))), result
        result = registry(strict_binary, "check", "--diagnostic-format", "json", check=False)
        assert result.returncode == 1 and not result.stdout, result
        assert any("_directoryManifests.0.name: field not allowed" in msg for msg in
                   (row["diagnostic"]["message"] for row in json.loads(result.stderr))), result

    assert manifest_yaml.read_bytes() == original
    without_name = b"".join(line for line in original.splitlines(keepends=True)
                             if not line.startswith(b"name:"))
    assert without_name != original
    manifest_yaml.write_bytes(without_name)
    unnamed = root / "stock-unnamed"
    package(stock, unnamed)
    assert wire(unnamed) == expected_wire
    bind_manifest()
    run(cue, "vet", "-c", *strict)

    for field, data in (
        (b"name", original.replace(b"name: base", b"name: [invalid]")),
        (b"foreign_label", original + b"foreign_label: unsupported\n"),
    ):
        assert data != original
        manifest_yaml.write_bytes(data)
        bind_manifest()
        fail = run(cue, "vet", "-c", *stats, check=False)
        assert fail.returncode != 0 and not fail.stdout and field in fail.stderr, fail
        if candidate:
            fail = registry(candidate, "stats", "--cue-local-directory", "--format", "json", check=False)
            assert fail.returncode == 1 and not fail.stdout and field in fail.stderr, fail
print("Stats retains the stock fixture's authored label; strict manifest paths and invalid metadata refuse.")
PY
