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
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
cue = oracle["executable"](os.environ.get("CUE", "cue"))
actual = os.environ.get("WEAVER_CLI")
candidate = Path(shutil.which(actual) or actual).resolve(strict=True) if actual else None
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
pack = oracle["independently_package"]
owner = oracle["owner"]
decode = lambda path: oracle["decode"](cue, path)
case = oracle["AUTHORED"]
source = Path("data") / case
base = "https://example.com/"
old, selected, alias = base + "c/1.1.0", base + "c/1.2.0", "http://example.com/c/1.2.0"
metric = {"kind": "metric", "namespace": "base", "id": "c.metric.1"}
span = {"kind": "span", "namespace": "base", "id": "c.span.2"}


def stock_result(work, name, output):
    got = subprocess.run(
        [stock, "--quiet", "--config", "weaver.toml", "registry", "package", "--v2",
         "--skip-policies", "--diagnostic-format", "json", "-r", str(source / name),
         "--resolved-registry-uri", "resolved.yaml", "-o", output],
        cwd=work, capture_output=True, timeout=20)
    assert not got.stdout, got
    return got


def read_stage(work, staged_root, providers, symbols, label, diagnostic=None, aliases=()):
    headers, wires, request_pairs = {}, {}, []
    for pair in providers:
        manifest, wire = (decode(pair / key) for key in ("manifest.yaml", "resolved.yaml"))
        exact = manifest["schema_url"]
        headers[exact] = oracle["headers"](manifest, wire)
        wires[exact] = wire
        request_pairs.append({kind: str((pair / f"{stem}.yaml").relative_to(work))
                              for kind, stem in (("manifest", "manifest"), ("wire", "resolved"))})
    stage = {
        "stagedDependencyGraphInput": {
            "root_schema_url": staged_root["schema_url"], "direct": [d["schema_url"] for d in staged_root["dependencies"]],
            "packages": headers,
        },
        "stagedDependencyWire": wires, "stagedDependencySymbols": symbols,
    }
    report = oracle["run_cue"](cue, work, label, stage, success=diagnostic is None, diagnostic=diagnostic)
    if diagnostic:
        failure = (work / f"{label}.stderr").read_text()
        assert all(exact in failure for exact in aliases), failure
    if candidate:
        manifest_path = work / f"{label}-manifest.yaml"
        manifest_path.write_text(json.dumps({
            "file_format": "manifest/2.0", "schema_url": staged_root["schema_url"],
            "dependencies": [{"schema_url": d["schema_url"]} for d in staged_root["dependencies"]],
        }))
        request = work / f"{label}-request.json"
        request.write_text(json.dumps({"root_manifest": manifest_path.name, "providers": request_pairs,
                                       "symbols": symbols}))
        before = {f: f.read_bytes() for pair in providers for f in pair.glob("*.yaml")}
        got = subprocess.run(
            [candidate, "--quiet", "--config", "weaver.toml", "registry", "verify-dependencies",
             "--request", request, "--diagnostic-format", "json"],
            env={**os.environ, "CUE_REGISTRY": "none"}, cwd=work, capture_output=True, timeout=25)
        if diagnostic:
            assert got.returncode == 1 and not got.stdout and diagnostic.encode() in got.stderr, got
            assert all(exact.encode() in got.stderr for exact in aliases), got
        else:
            assert got.returncode == 0 and not got.stderr and json.loads(got.stdout) == report, got
        assert before == {path: path.read_bytes() for path in before}
    return report


with TemporaryDirectory(prefix="weaver-staged-owner-choice-") as temp:
    for mode in ("alias", "missing", "excluded"):
        work = Path(temp) / mode
        fixture = work / source
        shutil.copytree(oracle["SOURCE"] / case, fixture)
        (work / "weaver.toml").touch()
        old_source = fixture / "registry_c_v1_1/semconv.yaml"
        new_source = fixture / "registry_c_v1_2/semconv.yaml"
        if mode == "alias":
            for label in ("registry_c_v1_1", "registry_a"):
                manifest = fixture / label / "registry_manifest.yaml"
                assert old in manifest.read_text()
                manifest.write_text(manifest.read_text().replace(old, alias))
            old_source.write_text(new_source.read_text().replace("(updated)", "(HTTP ALIAS)")
                                  .replace("(new)", "(HTTP ALIAS)"))
        if mode == "missing":
            text = new_source.read_text()
            a, b = text.index("\nmetrics:"), text.index("\nspans:")
            new_source.write_text(text[:a] + text[b:])
        if mode == "excluded":
            text = new_source.read_text()
            assert text.count('    unit: "1"') == 1
            new_source.write_text(text.replace('    unit: "1"',
                                  '    annotations:\n      dependency_resolution: {exclude: true}\n    unit: "1"'))
        pairs = {n: work / f"package-{n}" for n in oracle["PROVIDERS"][case]}
        for name, pair in pairs.items():
            pack(stock, cue, work, case, name, pair)
        root = fixture / "main/registry/registry_manifest.yaml"
        raw = root.read_text()
        prefix, edges = raw.split("dependencies:\n")
        lines = edges.splitlines(keepends=True)
        assert len(lines) == 4
        for order in ("ab", "ba"):
            root.write_text(raw if order == "ab" else prefix + "dependencies:\n" + "".join(lines[2:] + lines[:2]))
            authored = decode(root)
            output = work / f"stock-{order}"
            got = stock_result(work, "main/registry", output)
            if mode == "alias":
                assert got.returncode == 0, got
                manifest = decode(output / "manifest.yaml")
                wire = decode(output / "resolved.yaml")
                winner = selected if order == "ab" else alias
                assert manifest["dependencies"] == [{"schema_url": d["schema_url"]} for d in authored["dependencies"]]
                assert winner in wire["dependencies"] and (alias if order == "ab" else selected) not in wire["dependencies"]
                for kind, symbol in (("metrics", metric), ("spans", span)):
                    row, = wire["registry"][kind]
                    assert row["name" if kind == "metrics" else "type"] == symbol["id"]
                    assert owner(wire, row) == winner
                    assert ("HTTP ALIAS" in row["brief"]) == (order == "ba")
                message, exact = "unsupported dependency URL scheme aliases", (alias, selected)
            else:
                assert got.returncode == 1 and not output.exists(), got
                errors = [r["error"]["Resolver"] for r in json.loads(got.stderr) if "Resolver" in r["error"]]
                assert errors == [{"GroupNotFoundInUpgradedSchema": {
                    "group_id": metric["id"], "original_url": old, "upgraded_url": selected}}], errors
                selected_wire = decode(pairs["registry_c_v1_2"] / "resolved.yaml")
                if mode == "missing":
                    assert not selected_wire["registry"]["metrics"]
                    message = "selected staged owner has no unique symbol"
                else:
                    row, = selected_wire["registry"]["metrics"]
                    assert row["annotations"]["dependency_resolution"]["exclude"] is True
                    message = "selected staged symbol is excluded"
                exact = ()
            read_stage(work, authored, list(pairs.values()), [metric, span], f"{mode}-{order}", message, exact)
        if mode != "alias":
            # The old metric really is available in the previous exact graph.
            # Prune B from the authored root, not from a resolved closure.
            root.write_text(prefix + "dependencies:\n" + "".join(lines[:2]))
            root.with_name("semconv.yaml").write_text("file_format: definition/2\nimports:\n  metrics: [c.metric.1]\n")
            control = work / "old-only"
            assert stock_result(work, "main/registry", control).returncode == 0
            old_wire = decode(control / "resolved.yaml")
            report = read_stage(work, decode(root), [pairs["registry_a"], pairs["registry_c_v1_1"]],
                                [metric], f"{mode}-old-only")
            row, = report["symbols"]
            assert row["binding"]["selected_owner"] == old
            assert row["payload"] == oracle["expected_payload"](old_wire, "metric", metric["id"])[0]
print("Exact aliases remain separate and missing or excluded selected symbols never fall back.")
PY
