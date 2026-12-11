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
stock = Path(shutil.which(os.getenv("WEAVER", "weaver"))).resolve(strict=True)
cue = Path(shutil.which(os.getenv("CUE", "cue"))).resolve(strict=True)
assert hashlib.sha256(stock.read_bytes()).hexdigest() == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
fixture = repo / "tests/v2_forge/model/test.yaml"
module = repo / "cue-native"
url = "https://example.test/v2-forge/1.0.0"
with tempfile.TemporaryDirectory(prefix="weaver-forge-event-brief-") as work:
    tmp = Path(work)
    env = {**os.environ, "CUE_REGISTRY": "none", "CUE_CACHE_DIR": str(tmp / "cue-cache")}
    source = tmp / "source"
    source.mkdir()
    model = source / "test.yaml"
    shutil.copyfile(fixture, model)
    original = model.read_bytes()
    (source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n"
    )
    publication = tmp / "publication.cue"
    publication.write_text(f'package registry\npublication: {{schema_url: "{url}", stability: "stable"}}\n')

    def run(binary, *args, check=True):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, capture_output=True, timeout=25)
        if check:
            assert result.returncode == 0, (result.args, result.stderr)
        return result

    def stock_package(folder, dest, check=True):
        return run(stock, "--quiet", "registry", "package", "--v2", "--skip-policies",
                   "--resolved-registry-uri", "resolved.yaml", "-r", folder, "-o", dest,
                   check=check)

    def native_package(folder, authored):
        run(module / "package.sh", folder, authored, publication)

    def read_package(folder):
        return json.loads(run(cue, "export", folder / "resolved.yaml").stdout)

    def resolved_event_brief(wire, group, filter_key, identifier):
        catalog = wire["attribute_catalog"]
        event = next(row for row in wire[group]["events"] if row[filter_key] == identifier)
        assert len(event["attributes"]) == 1
        binding = catalog[event["attributes"][0]["base"]]
        assert binding["key"] == "my.attr"
        return binding["brief"]

    wanted = "Attribute for the event"
    authored_json = tmp / "authored.json"
    authored_cue = tmp / "authored.cue"
    authored_json.write_bytes(run(cue, "export", module / "registry.cue", module / "import-v2.cue",
                                  model, "-l", "source:", "-e", "registry").stdout)
    assert json.loads(authored_json.read_bytes())["events"]["my.event"]["attributes"]["my.attr"]["brief"] == wanted
    run(cue, "import", "-p", "registry", "-l", "registry:", authored_json, "-o", authored_cue)
    direct = run(cue, "export", module / "registry.cue", module / "import-v2.cue", model,
                 "-l", "source:", publication, "-e", "resolvedRegistry")
    reimport = run(cue, "export", module / "registry.cue", publication, authored_cue,
                   "-e", "resolvedRegistry")
    assert json.loads(direct.stdout) == json.loads(reimport.stdout)

    stock_out = tmp / "stock"
    native_out = tmp / "native"
    stock_package(source, stock_out)
    native_package(native_out, authored_cue)
    for folder in (stock_out, native_out):
        wire = read_package(folder)
        assert resolved_event_brief(wire, "registry", "name", "my.event") == wanted
        assert resolved_event_brief(wire, "refinements", "id", "my.event") == wanted
        catalog = wire["attribute_catalog"]
        default = {catalog[index]["key"]: catalog[index]["brief"] for index in wire["registry"]["attributes"]}
        assert default["my.attr"] == "A test attribute"
        metric = next(m for m in wire["registry"]["metrics"] if m["name"] == "my.metric")
        assert catalog[metric["attributes"][0]["base"]]["brief"] == "A test attribute"

    # The source also remains consumable by the canonical JSON stats view.
    def stats_report(raw):
        out = json.loads(raw)
        for family, names in (("metrics", "metric_names"), ("events", "event_names"),
                              ("entities", "entity_types")):
            out["registry"][family][names].sort()
        return out
    legacy_stats = run(stock, "--quiet", "registry", "stats", "--v2",
                       "-r", source, "--format", "json")
    canonical_stats = run(cue, "export", module / "registry.cue", module / "stats.cue",
                          authored_cue, "-e", "statsStructured")
    assert stats_report(legacy_stats.stdout) == stats_report(canonical_stats.stdout)

    for upstream in (stock_out, native_out):
        dependent = tmp / ("reader-" + upstream.name)
        dependent.mkdir()
        (dependent / "manifest.yaml").write_text(
            "file_format: definition_manifest/2.0\nschema_url: https://reader.example/forge/1.0.0\n"
            f'dependencies:\n  - schema_url: {url}\n    registry_path: "{upstream}"\n'
        )
        (dependent / "reader.yaml").write_text("""
file_format: definition/2
event_refinements:
  - id: reader.event
    ref: my.event
    brief: A downstream event.
""")
        result = tmp / ("package-" + dependent.name)
        stock_package(dependent, result)
        assert resolved_event_brief(read_package(result), "refinements", "id", "reader.event") == wanted

    if executable := os.getenv("WEAVER_CLI"):
        binary = Path(shutil.which(executable)).resolve(strict=True)
        output = tmp / "actual-cli"
        run(binary, "--quiet", "registry", "package", "--v2", "--skip-policies",
            "--cue-file", authored_cue, "--cue-file", publication,
            "--resolved-registry-uri", "resolved.yaml", "-o", output)
        assert resolved_event_brief(read_package(output), "registry", "name", "my.event") == wanted

    assert model.read_bytes() == original
    bad = original.replace(b"brief: Attribute for the event", b"brief: [not, a, string]")
    assert bad != original
    model.write_bytes(bad)
    denied = tmp / "denied-stock"
    result = stock_package(source, denied, check=False)
    assert result.returncode != 0 and not denied.exists()
    result = run(cue, "export", module / "registry.cue", module / "import-v2.cue", model,
                 "-l", "source:", "-e", "registry", check=False)
    assert result.returncode != 0 and not result.stdout and b"brief" in result.stderr
print("Forge event binding brief survives native source, package/catalog, and pinned stock downstream readback.")
PY
