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
pack = oracle["independently_package"]
files = ("manifest.yaml", "resolved.yaml")
provider_names = ("leaf", "bridge", "long", "short")
url = {name: f"https://example.test/{name}/1.0.0" for name in (*provider_names, "root", "next")}
topology = {"leaf": [], "bridge": ["leaf"], "long": ["bridge"], "short": ["leaf"],
            "forward": ["long", "short"], "reverse": ["short", "long"]}
import_source = "file_format: definition/2\nimports:\n  spans: [c.shared.span]\n"
leaf_source = """file_format: definition/2
attributes:
  - key: c.shared.attr
    type: int
    brief: Shared counter sample.
    stability: stable
    examples: [9007199254740993]
spans:
  - type: c.shared.span
    kind: client
    name: {note: "Shared."}
    stability: stable
    brief: Shared span.
    requirement_level: opt_in
    attributes:
      - ref: c.shared.attr
        requirement_level: required
        sampling_relevant: true
"""


with TemporaryDirectory(prefix="weaver-staged-shared-span-") as tmp:
    work = Path(tmp)
    (work / "weaver.toml").touch()
    sources = work / "data" / "routes"
    for name, children in topology.items():
        root = sources / name
        root.mkdir(parents=True)
        schema = url[name] if name in url else url["root"]
        manifest = f"file_format: definition_manifest/2.0\nschema_url: {schema}\n"
        if children:
            manifest += "dependencies:\n" + "".join(
                f"  - schema_url: {url[child]}\n    registry_path: data/routes/{child}\n" for child in children)
        (root / "manifest.yaml").write_text(manifest)
        (root / "semconv.yaml").write_text(leaf_source if name == "leaf" else import_source)
    pairs = {name: work / f"package-{name}" for name in provider_names}
    wires = {}
    for name, pair in pairs.items():
        _, wires[name] = pack(stock, cue, work, "routes", name, pair)
    assert wires["long"]["dependencies"] == [url["bridge"], url["leaf"]]
    assert wires["short"]["dependencies"] == [url["leaf"]]
    assert wires["long"]["registry"]["spans"][0]["provenance"] == {"source": 1}
    assert wires["short"]["registry"]["spans"][0]["provenance"] == {"source": 0}

    def publish(target, name="forward", providers=tuple(pairs.values()), refusal=None):
        src = sources / name
        result = subprocess.run(
            [here / "package-staged-shared-span.sh", target, src / "manifest.yaml",
             src / "semconv.yaml", *providers],
            capture_output=True, timeout=25, env={**os.environ, "CUE": str(cue)},
        )
        assert not result.stdout, result
        if refusal:
            assert result.returncode != 0 and refusal.encode() in result.stderr, result
        else:
            assert result.returncode == 0 and not result.stderr and set(p.name for p in target.iterdir()) == set(files), result

    outputs = {}
    for name in ("forward", "reverse"):
        expected = work / f"stock-{name}"
        native = work / f"native-{name}"
        repeated = work / f"fixed-{name}"
        manifest, wire = pack(stock, cue, work, "routes", name, expected)
        assert [row["schema_url"] for row in manifest["dependencies"]] == [url[d] for d in topology[name]]
        assert wire["dependencies"] == sorted(url[k] for k in provider_names)
        span, = wire["registry"]["spans"]
        alias, = wire["refinements"]["spans"]
        attr, = wire["attribute_catalog"]
        assert alias == {**span, "id": "c.shared.span"} and not wire["registry"]["attributes"]
        assert span["requirement_level"] == "opt_in" and span["attributes"] == [
            {"base": 0, "requirement_level": "required", "sampling_relevant": True}]
        assert attr["examples"] == [9007199254740993]
        for row in (span, alias, attr):
            assert wire["dependencies"][row["provenance"]["source"]] == url["leaf"]
        publish(native, name)
        publish(repeated, name, tuple(reversed(pairs.values())))
        for file in files:
            assert decode(native / file) == decode(expected / file)
            assert (native / file).read_bytes() == (repeated / file).read_bytes()
        outputs[name] = (expected, native)
    assert (outputs["forward"][1] / "resolved.yaml").read_bytes() == (outputs["reverse"][1] / "resolved.yaml").read_bytes()

    # Each independently emitted root is loaded by pinned stock with explicit
    # local location overrides, never following arbitrary remote references.
    next_source = sources / "next"
    next_source.mkdir()
    (next_source / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {url['next']}\n"
        f"dependencies:\n  - schema_url: {url['root']}\n")
    (next_source / "semconv.yaml").write_text(import_source)
    consumed = []
    for i, source in enumerate(outputs["forward"]):
        cfg = work / f"read-{i}.toml"
        overrides = {url["root"]: source, **{url[k]: p for k, p in pairs.items()}}
        cfg.write_text("[resolve.schema_url_overrides]\n" +
                       "".join(f'"{schema}" = {json.dumps(str(path))}\n' for schema, path in overrides.items()))
        target = work / f"read-{i}"
        result = subprocess.run(
            [stock, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
             "-r", next_source, "-o", target, "--resolved-registry-uri", "resolved.yaml"],
            capture_output=True, timeout=25, cwd=work,
        )
        assert result.returncode == 0, result
        consumed.append(tuple(decode(target / file) for file in files))
    assert consumed[0] == consumed[1]

    forbidden = work / "should-not-exist"
    existing = outputs["forward"][1]
    state = [(p.name, p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in sorted(existing.iterdir())]
    forged = work / "forged"
    shutil.copytree(pairs["long"], forged)
    modified = decode(forged / "resolved.yaml")
    modified["refinements"]["spans"][0]["attributes"][0]["sampling_relevant"] = False
    (forged / "resolved.yaml").write_text(json.dumps(modified))
    replacement = (pairs["leaf"], pairs["bridge"], forged, pairs["short"])
    publish(forbidden, providers=replacement, refusal="staged same-ID span refinement differs")
    publish(existing, providers=replacement, refusal="Output already exists")
    forged_payload = decode(pairs["long"] / "resolved.yaml")
    forged_payload["attribute_catalog"][0]["examples"] = [9007199254740992]
    (forged / "resolved.yaml").write_text(json.dumps(forged_payload))
    publish(forbidden, providers=replacement, refusal="staged offer payload differs from defining owner")
    publish(forbidden, providers=(pairs["leaf"], work / "missing", pairs["long"], pairs["short"]),
            refusal="Expected real package directory")

    # Stock still resolves via a single exposing branch when the other
    # publishes an unrelated span. The narrow two-witness adapter declines.
    (sources / "short" / "semconv.yaml").write_text(leaf_source.replace("c.shared.", "c.other."))
    changed = work / "short-unrelated"
    pack(stock, cue, work, "routes", "short", changed)
    _, control = pack(stock, cue, work, "routes", "forward", work / "stock-single-exposure")
    assert len(control["registry"]["spans"]) == 1 and control["registry"]["spans"][0]["type"] == "c.shared.span"
    publish(forbidden, providers=(pairs["leaf"], pairs["bridge"], pairs["long"], changed),
            refusal="shared span publication requires two exact span re-exports")
    assert not forbidden.exists() and not list(work.glob(".weaver-cue.*"))
    assert state == [(p.name, p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in sorted(existing.iterdir())]
print("Unequal staged routes coalesce to one exact span, alias, owner and catalog row in both authored orders.")
PY
