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
import stat
import subprocess
import sys
import tempfile

repo = Path.cwd()
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve(strict=True)
cue = Path(shutil.which(os.getenv("CUE", "cue"))).resolve(strict=True)
assert hashlib.sha256(stock.read_bytes()).hexdigest() == (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
)
model = (repo / "cue-native/testdata/instruments/model.yaml").read_text() + """
  - name: rpc.server.duration
    instrument: histogram
    stability: stable
    unit: s
    brief: Duration of RPC server requests.
  - name: app.hidden
    instrument: counter
    stability: stable
    unit: "{request}"
    brief: Hidden.
    annotations: {code_generation: {exclude: true}}
"""
with tempfile.TemporaryDirectory(prefix="weaver-authored-metric-tree-") as base:
    root = Path(base)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(root / "cache")}
    source = root / "model"
    source.mkdir()
    (source / "model.yaml").write_text(model)
    (source / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\n"
        "schema_url: https://example.test/metric-tree/1.0.0\nstability: stable\n"
    )
    templates = root / "stock-templates"
    shutil.copytree(repo / "tests/v2_forge/templates", templates)
    template_dir = templates / "markdown"
    cfg = template_dir / "weaver.yaml"
    cfg.write_text(cfg.read_text().replace(
        'semconv_grouped_metrics({"v2":true})',
        'semconv_grouped_metrics({"v2":true,"stable_only":$params.stable_only})',
    ))
    (template_dir / "metric_namespace.md.j2").write_text(
        "# {{ params.heading }}: {{ ctx.root_namespace }}\n"
        "{% for metric in ctx.metrics %}\n"
        "{{ metric.name }} [{{ metric.instrument }}; {{ metric.unit }}] {{ metric.brief }}\n"
        "{% endfor %}\n"
    )
    project = root / "weaver.toml"
    project.touch()
    def run(binary, *args, check=False):
        return subprocess.run([binary, *args], cwd=root, env=env, capture_output=True,
                              timeout=45, check=check)

    def tree(path):
        return {f.relative_to(path).as_posix(): f.read_bytes()
                for f in path.rglob("*") if f.is_file()}

    source_json = root / "registry.json"
    source_json.write_bytes(run(
        cue, "export", repo / "cue-native/registry.cue", repo / "cue-native/import-v2.cue",
        source / "model.yaml", "-l", "source:", "-e", "registry", check=True,
    ).stdout)
    registry = root / "registry.cue"
    run(cue, "import", "-p", "registry", "-l", "registry:", source_json, "-o", registry, check=True)
    author = root / "author"
    author.mkdir()
    generator = author / "generator.cue"
    # Use \x5c in the Python string to retain CUE interpolation backslashes.
    script = """package generator
import "strings"
generatorOutput: {
    version: "weaver.generator.metric-tree/v1"
    files: [for ns in generatorInput.namespaces {
        path: "metrics/\x5c(ns.root_namespace).md"
        contents: "# \x5c(generatorParameters.heading): \x5c(ns.root_namespace)\\n\\n" + strings.Join([
            for m in ns.metrics {"\x5c(m.name) [\x5c(m.instrument); \x5c(m.unit)] \x5c(m.brief)\\n"},
        ], "\\n")
    }]
}
"""
    generator.write_text(script)
    inputs = root / "inputs.cue"
    options = root / "options.cue"
    contract = repo / "cue-native/local-metric-tree.cue"
    targets = {}
    for flag in ("true", "false"):
        destination = root / f"stock-{flag}"
        run(stock, "--quiet", "registry", "generate", "markdown", destination,
            "-r", source, "--v2", "--skip-policies", "--templates", templates,
            "-D", f"stable_only={flag}", "-D", "heading=Inventory", check=True)
        expected = {k: v for k, v in tree(destination).items() if k.startswith("metrics/")}
        assert set(expected) == {"metrics/app.md", "metrics/rpc.md"}, expected
        assert b"app.hidden" not in expected["metrics/app.md"]
        assert (b"app.temperature" in expected["metrics/app.md"]) == (flag == "false")
        options.write_text(f"package registry\n_groupedMetricOptions: stable_only: {flag}\n")
        context = json.loads(run(
            cue, "export", repo / "cue-native/registry.cue", repo / "cue-native/grouped-metrics.cue",
            registry, options, "-e", "metricGeneratorInput", check=True,
        ).stdout)
        inputs.write_text(
            f"package generator\ngeneratorInput: close({json.dumps(context)})\n"
            f'generatorParameters: {{heading: "Inventory", stable_only: {flag}}}\n'
        )
        plan = json.loads(run(
            cue, "export", contract, inputs, generator, "-e", "generatorOutput", check=True,
        ).stdout)
        assert expected == {row["path"]: row["contents"].encode() for row in plan["files"]}
        targets[flag] = expected

    malformed = r'''package generator
generatorOutput: {
    version: "weaver.generator.metric-tree/v1"
    files: [{path: "metrics/fabricated.md", contents: "should never publish"}]
}
'''
    generator.write_text(malformed)
    rejected = run(cue, "export", contract, inputs, generator, "-e", "generatorOutput")
    assert rejected.returncode != 0 and not rejected.stdout and b"fabricated" in rejected.stderr

    broken_source = "package generator\\ngeneratorOutput: {"
    generator.write_text(broken_source)
    rejected = run(cue, "export", contract, inputs, generator, "-e", "generatorOutput")
    assert rejected.returncode != 0 and not rejected.stdout

    for profile in ("WEAVER_CLI", "WEAVER_ENGINE_FREE_CLI"):
        if not os.getenv(profile):
            continue
        native = Path(shutil.which(os.environ[profile])).resolve(strict=True)
        generator.write_text(script)
        def generate(out, *params):
            return run(native, "--quiet", "--config", project, "registry", "generate",
                       "--cue-file", registry, "--templates", author, "--v2", "--skip-policies",
                       "-D", "heading=Inventory", *params, "cue-local-metric-tree", out)
        dest = root / f"{profile}-true"
        first = generate(dest, "-D", "stable_only=true")
        if sys.platform != "linux":
            assert first.returncode != 0 and b"Linux atomic no-replace" in first.stderr
            assert not dest.exists()
            continue
        assert first.returncode == 0, first.stderr
        assert tree(dest) == targets["true"]
        assert stat.S_IMODE(dest.stat().st_mode) == stat.S_IMODE((dest / "metrics").stat().st_mode) == 0o700
        inode = (dest.stat().st_ino, (dest / "metrics").stat().st_ino)
        other = root / f"{profile}-default"
        default = generate(other)
        assert default.returncode == 0, default.stderr
        assert tree(other) == targets["false"]
        same = generate(dest)
        assert same.returncode != 0 and b"already exists" in same.stderr
        assert tree(dest) == targets["true"] and inode == (dest.stat().st_ino, (dest/"metrics").stat().st_ino)
        absent = root / f"{profile}-denied"
        invalid_param = generate(absent, "-D", "stable_only=bogus")
        assert invalid_param.returncode != 0 and not absent.exists() and b"boolean stable_only" in invalid_param.stderr
        generator.write_text(malformed)
        invalid_output = generate(absent)
        assert invalid_output.returncode != 0 and not absent.exists() and b"fabricated" in invalid_output.stderr
        generator.write_text(broken_source)
        invalid_cue = generate(absent)
        assert invalid_cue.returncode != 0 and not absent.exists()
        assert tree(dest) == targets["true"] and tree(other) == targets["false"]
        assert not list(root.glob(".weaver-flat-*"))
print("Authored CUE metric namespace files match pinned stock with both stable-only selections.")
PY
