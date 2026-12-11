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

with TemporaryDirectory(prefix="weaver-staged-paired-relay-") as tmp:
    work = Path(tmp)
    (work / "weaver.toml").touch()
    fixture = work / "data" / case
    shutil.copytree(oracle["SOURCE"] / case, fixture)
    # Unmodified root and leaf definitions. Insert one independently
    # packaged span re-export between B and its selected provider.
    b_manifest = fixture / "registry_b/registry_manifest.yaml"
    b_bytes = b_manifest.read_text()
    assert b_bytes.count(new) == b_bytes.count("registry_c_v1_2") == 1
    b_manifest.write_text(b_bytes.replace(new, relay).replace("registry_c_v1_2", "registry_relay"))
    bridge = fixture / "registry_relay"
    bridge.mkdir()
    (bridge / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {relay}\n"
        f"dependencies:\n  - schema_url: {new}\n    registry_path: data/{case}/registry_c_v1_2\n")
    shutil.copyfile(fixture / "registry_b/semconv.yaml", bridge / "semconv.yaml")
    authored = fixture / "main/registry"
    manifest, model = authored / "registry_manifest.yaml", authored / "semconv.yaml"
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
            [here / "package-staged-paired.sh", dst, manifest, model, *providers],
            env={**os.environ, "CUE": str(cue)}, capture_output=True, timeout=25)
        assert not result.stdout, result
        if failure:
            assert result.returncode != 0 and failure in result.stderr.decode(), result
        else:
            assert result.returncode == 0 and not result.stderr and set(p.name for p in dst.iterdir()) == set(files), result

    pristine = manifest.read_text()
    prefix, edges = pristine.split("dependencies:\n")
    lines = edges.splitlines(keepends=True)
    assert len(lines) == 4
    outcomes = {}
    for name, order in (("forward", [a, b]), ("reverse", [b, a])):
        manifest.write_text(pristine if name == "forward" else prefix + "dependencies:\n" + "".join(lines[2:] + lines[:2]))
        expected, native = (work / f"{label}-{name}" for label in ("stock", "native"))
        stock_manifest, stock_wire = pack(stock, cue, work, case, "main/registry", expected)
        publish(native, pairs if name == "forward" else pairs[::-1])
        assert [p["schema_url"] for p in stock_manifest["dependencies"]] == order
        assert stock_wire["dependencies"] == [a, b, new, relay]
        metric, = stock_wire["registry"]["metrics"]
        span, = stock_wire["registry"]["spans"]
        assert metric["name"] == "c.metric.1" and span["type"] == "c.span.2"
        assert oracle["owner"](stock_wire, metric) == oracle["owner"](stock_wire, span) == new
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
    once = outcomes["forward"][1]
    before = {f: ((once / f).read_bytes(), (once / f).stat().st_ino, (once / f).stat().st_mtime_ns) for f in files}
    forged = work / "fake-relay"
    shutil.copytree(bridge_pair, forged)
    fake_wire = forged / "resolved.yaml"
    payload = decode(fake_wire)
    payload["registry"]["spans"].clear()
    fake_wire.write_text(json.dumps(payload))
    changed_pairs = tuple(forged if pair == bridge_pair else pair for pair in pairs)
    publish(refused, changed_pairs, "paired relay has no unique witnessed span")
    publish(once, changed_pairs, "Output already exists")
    payload = decode(bridge_pair / "resolved.yaml")
    alias, = payload["refinements"]["spans"]
    span, = payload["registry"]["spans"]
    # Retain both matching rows at the relay but disagree with exact C.
    alias["brief"] = span["brief"] = "Forged intermediate."
    fake_wire.write_text(json.dumps(payload))
    publish(refused, changed_pairs, "paired relay span does not match selected owner")
    # A matching base row alone is not a publication proof. The relay's
    # actual same-ID alias must agree before the payload is accepted.
    payload = decode(bridge_pair / "resolved.yaml")
    alias, = payload["refinements"]["spans"]
    alias["brief"] = "Only the intermediate same-ID alias is forged."
    fake_wire.write_text(json.dumps(payload))
    publish(refused, changed_pairs, "staged same-ID span refinement differs from base")
    # The independently selected leaf's alias is a separate prerequisite too.
    selected_pair = provider_dirs["registry_c_v1_2"]
    bad_selected = work / "fake-selected"
    shutil.copytree(selected_pair, bad_selected)
    changed_winner = decode(bad_selected / "resolved.yaml")
    selected_alias, = changed_winner["refinements"]["spans"]
    selected_alias["brief"] = "Only the winning same-ID alias is forged."
    (bad_selected / "resolved.yaml").write_text(json.dumps(changed_winner))
    publish(refused, tuple(bad_selected if pair == selected_pair else pair for pair in pairs),
            "staged same-ID span refinement differs from base")
    # A real wire closure cannot create an authored relay-to-leaf edge.
    shutil.copyfile(bridge_pair / "resolved.yaml", fake_wire)
    fake_manifest = forged / "manifest.yaml"
    declaration = decode(fake_manifest)
    declaration.pop("dependencies")
    fake_manifest.write_text(json.dumps(declaration))
    publish(refused, changed_pairs, "staged wire closure differs from witnessed selection")
    assert not refused.exists() and not list(work.glob(".weaver-cue.*"))
    assert before == {f: ((once / f).read_bytes(), (once / f).stat().st_ino, (once / f).stat().st_mtime_ns) for f in files}
print("A bounded independently witnessed selected-route hop matches stock paired publication and downstream readback.")
PY
