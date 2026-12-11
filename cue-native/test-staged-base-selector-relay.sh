#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
cue = oracle["executable"](os.environ.get("CUE", "cue"))
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
decode = lambda path: oracle["decode"](cue, path)
case = oracle["AUTHORED"]
pack = oracle["independently_package"]
files = ("manifest.yaml", "resolved.yaml")
base = "https://example.com/"
a, b, old, new, relay = [base + name for name in ("a/0.1.0", "b/0.1.0", "c/1.1.0", "c/1.2.0", "relay/0.1.0")]

with TemporaryDirectory(prefix="weaver-staged-base-selector-relay-") as tmp:
    work = Path(tmp)
    (work / "weaver.toml").touch()
    fixture = work / "data" / case
    shutil.copytree(oracle["SOURCE"] / case, fixture)
    # One independently authored relay offers a current metric and span.
    # The old branch alone offers the metric whose owner must be upgraded.
    b_manifest = fixture / "registry_b/registry_manifest.yaml"
    b_bytes = b_manifest.read_text()
    assert b_bytes.count(new) == b_bytes.count("registry_c_v1_2") == 1
    b_manifest.write_text(b_bytes.replace(new, relay).replace("registry_c_v1_2", "registry_relay"))
    bridge = fixture / "registry_relay"
    bridge.mkdir()
    (bridge / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {relay}\n"
        f"dependencies:\n  - schema_url: {new}\n    registry_path: data/{case}/registry_c_v1_2\n")
    for file in (fixture / "registry_b/semconv.yaml", bridge / "semconv.yaml"):
        file.write_text("file_format: definition/2\nimports: {metrics: [c.metric.new], spans: [c.span.2]}\n")
    winner = fixture / "registry_c_v1_2/semconv.yaml"
    winning_source = winner.read_text()
    extension = """  - name: c.metric.new
    brief: A distinct metric on the relayed route.
    unit: "1"
    instrument: counter
    stability: stable
    attributes:
      - ref: c.attr2
  - name: c.metric.leaf_only
    brief: Not exposed by the direct dependency.
    unit: "1"
    instrument: counter
    stability: stable

"""
    winner.write_text(winning_source.replace("spans:\n", extension + "spans:\n"))
    authored = fixture / "main/registry"
    manifest, model = authored / "registry_manifest.yaml", authored / "semconv.yaml"
    model.write_text('file_format: definition/2\nimports: {metrics: ["c.metric.*", "none.*"], spans: ["c.span.*"]}\n')
    provider_dirs = dict.fromkeys([*oracle["PROVIDERS"][case], "registry_relay"])
    for relative in provider_dirs:
        target = work / f"package-{relative}"
        provider_dirs[relative] = target
        pack(stock, cue, work, case, relative, target)
    bridge_pair = provider_dirs["registry_relay"]
    b_pair = provider_dirs["registry_b"]
    assert decode(bridge_pair / "resolved.yaml")["dependencies"] == [new]
    assert decode(b_pair / "resolved.yaml")["dependencies"] == [new, relay]
    pairs = tuple(provider_dirs.values())

    def publish(dst, providers=pairs, failure=None):
        result = subprocess.run(
            [here / "package-staged-base-selectors.sh", dst, manifest, model, *providers],
            env={**os.environ, "CUE": str(cue)}, capture_output=True, timeout=25)
        assert not result.stdout, result
        if failure:
            assert result.returncode != 0 and failure in result.stderr.decode(), result
        else:
            assert result.returncode == 0 and set(p.name for p in dst.iterdir()) == set(files), result
            return json.loads(result.stderr)

    pristine = manifest.read_text()
    prefix, edges = pristine.split("dependencies:\n")
    lines = edges.splitlines(keepends=True)
    assert len(lines) == 4
    outcomes = {}
    for name, order in (("forward", [a, b]), ("reverse", [b, a])):
        manifest.write_text(pristine if name == "forward" else prefix + "dependencies:\n" + "".join(lines[2:] + lines[:2]))
        expected, native = (work / f"{label}-{name}" for label in ("stock", "native"))
        result = subprocess.run(
            [stock, "--quiet", "--config", "weaver.toml", "registry", "package", "--v2", "--skip-policies",
             "--diagnostic-format", "json", "-r", authored, "-o", expected, "--resolved-registry-uri", "resolved.yaml"],
            capture_output=True, timeout=25, cwd=work)
        assert result.returncode == 0, result
        stock_manifest, stock_wire = (decode(expected / file) for file in files)
        stock_warnings = [row for row in json.loads(result.stderr) if "UnmatchedImport" in row["error"]]
        supplied = pairs if name == "forward" else pairs[::-1]
        assert publish(native, supplied) == [row["error"] for row in stock_warnings] == [
            {"UnmatchedImport": {"pattern": "none.*", "signal": "metrics"}}
        ]
        if cli := os.getenv("WEAVER_CLI"):
            request = work / "selector.json"
            request.write_text(json.dumps({
                "root_manifest": str(manifest.relative_to(work)),
                "root_definition": str(model.relative_to(work)),
                "providers": [{key: str((pair / file).relative_to(work))
                               for key, file in zip(("manifest", "wire"), files, strict=True)} for pair in supplied],
            }))
            cli_out = work / f"cli-{name}"
            got = subprocess.run(
                [cli, "--quiet", "--config", "weaver.toml", "registry", "package", "--v2", "--skip-policies",
                 "--diagnostic-format", "json", "--staged-base-selectors-request", request, "-o", cli_out,
                 "--resolved-registry-uri", "resolved.yaml"], cwd=work, capture_output=True, timeout=25)
            assert got.returncode == 0 and not got.stdout and json.loads(got.stderr) == stock_warnings, got
            assert [decode(cli_out / file) for file in files] == [decode(native / file) for file in files]
        assert [p["schema_url"] for p in stock_manifest["dependencies"]] == order
        assert stock_wire["dependencies"] == [a, b, new, relay]
        metrics = stock_wire["registry"]["metrics"]
        span, = stock_wire["registry"]["spans"]
        assert {metric["name"] for metric in metrics} == {"c.metric.1", "c.metric.new"} and span["type"] == "c.span.2"
        assert all(oracle["owner"](stock_wire, row) == new for row in [*metrics, span])
        assert all(oracle["owner"](stock_wire, attr) == new for attr in stock_wire["attribute_catalog"])
        for file in files:
            assert decode(native / file) == decode(expected / file)
        outcomes[name] = expected, native
    assert decode(outcomes["forward"][1] / "resolved.yaml") == decode(outcomes["reverse"][1] / "resolved.yaml")

    # A real downstream stock consumer uses only explicitly mapped pairs.
    next_source = work / "next"
    next_source.mkdir()
    (next_source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {base}next/1.0.0\n"
        f"dependencies:\n  - schema_url: {base}main/0.1.0\n")
    shutil.copyfile(model, next_source / "imports.yaml")
    readbacks = []
    for i, supplied in enumerate(outcomes["forward"]):
        cfg = work / f"read-{i}.toml"
        overrides = {base + "main/0.1.0": supplied,
                     **{decode(pair / "manifest.yaml")["schema_url"]: pair for pair in pairs}}
        cfg.write_text("[resolve.schema_url_overrides]\n" +
                       "".join(f'"{url}" = {json.dumps(str(path))}\n' for url, path in overrides.items()))
        output = work / f"read-{i}"
        got = subprocess.run(
            [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "-r", next_source, "-o", output, "--resolved-registry-uri", "resolved.yaml"],
            capture_output=True, timeout=25, cwd=work)
        assert got.returncode == 0, got
        readbacks.append(tuple(decode(output / f) for f in files))
    assert readbacks[0] == readbacks[1]

    refused = work / "refused"
    existing = outcomes["forward"][1]
    before = {f: ((existing / f).read_bytes(), (existing / f).stat().st_ino) for f in files}
    forged = work / "forged-relay"
    shutil.copytree(bridge_pair, forged)
    wire = decode(forged / "resolved.yaml")
    wire["refinements"]["metrics"][0]["brief"] = "Forged intermediate same-ID alias."
    (forged / "resolved.yaml").write_text(json.dumps(wire))
    changed = tuple(forged if item == bridge_pair else item for item in pairs)
    publish(refused, changed, failure="staged same-ID metric refinement differs from base")
    shutil.copyfile(bridge_pair / "resolved.yaml", forged / "resolved.yaml")
    authored_manifest = decode(forged / "manifest.yaml")
    authored_manifest["dependencies"] = []
    (forged / "manifest.yaml").write_text(json.dumps(authored_manifest))
    publish(refused, changed, failure="staged wire closure differs from witnessed selection")
    publish(existing, changed, failure="Output already exists")
    assert not refused.exists() and before == {f: ((existing / f).read_bytes(), (existing / f).stat().st_ino) for f in files}

print("Bounded mixed selectors preserve a stock-exact selected-version relay and authored unmatched wildcard.")
PY
