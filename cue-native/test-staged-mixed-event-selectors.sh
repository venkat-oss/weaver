#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
lock = runpy.run_path(str(here / "locked-stock-graph.py"))
stock = lock["executable"](os.environ.get("WEAVER", "weaver"))
cue = lock["executable"](os.environ.get("CUE", "cue"))
assert lock["file_sha"](stock) == lock["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
base = "https://example.test/"
uris = {name: base + path for name, path in [
    ("a", "a/1.0.0"), ("b", "b/1.0.0"), ("relay", "relay/1.0.0"),
    ("old", "c/1.1.0"), ("new", "c/1.2.0"), ("root", "root/1.0.0"), ("child", "child/1.0.0"),
]}
file_names = ("manifest.yaml", "resolved.yaml")
number = 9007199254740993


def event(name, brief):
    return {"name": name, "brief": brief, "stability": "stable", "requirement_level": "opt_in",
            "attributes": [{"ref": "lab.id", "requirement_level": "required"}]}


def metric(name, brief):
    return {"name": name, "brief": brief, "stability": "stable", "unit": "1", "instrument": "counter",
            "attributes": [{"ref": "lab.id", "requirement_level": "recommended"}]}


def attribute(example):
    return {"key": "lab.id", "type": "int", "brief": "Owned identifier.", "stability": "stable",
            "examples": [example]}


def offer(name):
    return {"imports": {"metrics": [name], "events": [name]}}


with TemporaryDirectory(prefix="weaver-staged-mixed-event-selectors-") as tmp:
    work = Path(tmp)
    config = work / "weaver.toml"
    config.touch()

    def emit(label, model, edges=(), published=False):
        source = work / label
        source.mkdir(exist_ok=True)
        manifest = {"file_format": "definition_manifest/2.0", "schema_url": uris[label]}
        if edges:
            manifest["dependencies"] = [
                {"schema_url": uris[edge], **({} if published else {"registry_path": str(work / edge)})}
                for edge in edges
            ]
        (source / "manifest.yaml").write_text(json.dumps(manifest))
        (source / "model.yaml").write_text(json.dumps({"file_format": "definition/2", **model}))
        return source

    def unpack(directory):
        assert set(p.name for p in directory.iterdir()) == set(file_names)
        return tuple(lock["decode"](cue, directory / file) for file in file_names)

    def package(source, target, cfg=config, executable=stock, request=None):
        command = [executable, "--quiet", "--config", cfg, "registry", "package", "--v2", "--skip-policies",
                   "--diagnostic-format", "json", "-o", target, "--resolved-registry-uri", "resolved.yaml"]
        command += ["-r", source] if request is None else ["--staged-base-selectors-request", request]
        result = subprocess.run(command, cwd=work, env=lock["ENV"], capture_output=True, timeout=25)
        assert result.returncode == 0 and not result.stdout, result
        return unpack(target), json.loads(result.stderr or b"[]")

    emit("old", {"attributes": [attribute(4)], "metrics": [metric("lab.request", "Old metric.")],
                 "events": [event("lab.request", "Old event.")]})
    emit("new", {"attributes": [attribute(number)],
                 "metrics": [metric(name, "Current metric.") for name in ("lab.request", "lab.new", "lab.hidden")],
                 "events": [event(name, "Current event.") for name in ("lab.request", "lab.new", "lab.hidden")],
                 "event_refinements": [{"id": "lab.named", "ref": "lab.new", "note": "Named only."}]})
    emit("a", offer("lab.request"), ("old",))
    emit("relay", offer("lab.new"), ("new",))
    emit("b", offer("lab.new"), ("relay",))
    providers = {label: work / f"package-{label}" for label in ("a", "b", "old", "new", "relay")}
    for label, path in providers.items():
        package(work / label, path)

    model = {"imports": {"metrics": ["lab.*", "lab.request", "lab.hidden"],
                         "events": ["lab.*", "lab.request", "lab.named", "lab.hidden"]}}
    expected_warnings = [
        {"UnmatchedImport": {"pattern": "lab.hidden", "signal": "metrics"}},
        {"UnmatchedImport": {"pattern": "lab.named", "signal": "events"}},
        {"UnmatchedImport": {"pattern": "lab.hidden", "signal": "events"}},
    ]

    def native(target, supplied, *, failure=None):
        response = subprocess.run(
            [here / "package-staged-base-selectors.sh", target, work / "root/manifest.yaml",
             work / "root/model.yaml", *supplied], capture_output=True, timeout=25,
            env={**lock["ENV"], "CUE": str(cue)})
        assert not response.stdout, response
        if failure is not None:
            assert response.returncode != 0 and failure in response.stderr.decode(), response
            return
        assert response.returncode == 0, response
        assert json.loads(response.stderr) == expected_warnings
        return unpack(target)

    outcomes = {}
    for label, order in (("forward", ("a", "b")), ("reverse", ("b", "a"))):
        root = emit("root", model, order)
        stock_target, native_target = work / f"stock-{label}", work / f"native-{label}"
        expected, diag = package(root, stock_target)
        assert [row["error"] for row in diag if "UnmatchedImport" in row["error"]] == expected_warnings
        supplied = tuple(providers.values()) if label == "forward" else tuple(reversed(providers.values()))
        assert native(native_target, supplied) == expected
        if cli := os.getenv("WEAVER_CLI"):
            request = work / "request.json"
            request.write_text(json.dumps({
                "root_manifest": "root/manifest.yaml", "root_definition": "root/model.yaml",
                "providers": [{"manifest": str((p / "manifest.yaml").relative_to(work)),
                               "wire": str((p / "resolved.yaml").relative_to(work))} for p in supplied],
            }))
            got, cli_diag = package(root, work / f"cli-{label}", executable=Path(cli).resolve(), request=request)
            assert got == expected and cli_diag == [r for r in diag if "UnmatchedImport" in r["error"]]
        manifest, wire = expected
        assert [dep["schema_url"] for dep in manifest["dependencies"]] == [uris[p] for p in order]
        assert wire["dependencies"] == [uris[p] for p in ("a", "b", "new", "relay")]
        for kind in ("metrics", "events"):
            rows = wire["registry"][kind]
            assert [r["name"] for r in rows] == ["lab.new", "lab.request"]
            assert wire["refinements"][kind] == [{**r, "id": r["name"]} for r in rows]
            for row in rows:
                assert wire["dependencies"][row["provenance"]["source"]] == uris["new"]
                ref, = row["attributes"]
                assert ref["requirement_level"] == ("required" if kind == "events" else "recommended")
                assert wire["attribute_catalog"][ref["base"]]["examples"] == [number]
        outcomes[label] = expected
        child = emit("child", {"imports": {"metrics": ["lab.*"], "events": ["lab.*"]}},
                     ("root",), published=True)
        readbacks = []
        for label2, target in (("stock", stock_target), ("native", native_target)):
            overrides = {uris[name]: path for name, path in providers.items()} | {uris["root"]: target}
            override = work / "override.toml"
            override.write_text("[resolve.schema_url_overrides]\n" + "".join(
                f"{json.dumps(uri)}={json.dumps(str(path))}\n" for uri, path in overrides.items()
            ))
            data, _ = package(child, work / f"read-{label}-{label2}", override)
            readbacks.append(data)
        assert readbacks[0] == readbacks[1]
    assert outcomes["forward"][1] == outcomes["reverse"][1]

    # The existing read-only CLI must not release the baseline report until
    # the internal event carrier proof succeeds on the same frozen inputs.
    def dependency_report(executable, cells, failure=None):
        request = work / "dependency-request.json"
        request.write_text(json.dumps({
            "root_manifest": "stock-forward/manifest.yaml",
            "providers": [{"manifest": str((p / "manifest.yaml").relative_to(work)),
                           "wire": str((p / "resolved.yaml").relative_to(work))} for p in cells],
            "symbols": [{"kind": kind, "namespace": "base", "id": name}
                        for kind, name in (("metric", "lab.request"), ("event", "lab.request"),
                                           ("event", "lab.new"))],
        }))
        sent = {p / f: ((p / f).read_bytes(), (p / f).stat().st_ino) for p in cells for f in file_names}
        result = subprocess.run(
            [Path(executable).resolve(), "--quiet", "--config", config, "registry", "verify-dependencies",
             "--diagnostic-format", "json", "--request", request], cwd=work, env=lock["ENV"],
            capture_output=True, timeout=25)
        assert sent == {p: (p.read_bytes(), p.stat().st_ino) for p in sent}
        if failure:
            assert result.returncode != 0 and not result.stdout and failure in result.stderr.decode(), result
            return
        assert result.returncode == 0 and not result.stderr, result
        report = json.loads(result.stdout)
        assert [row["binding"]["symbol"]["kind"] for row in report["symbols"]] == ["metric", "event", "event"]
        for row in report["symbols"]:
            assert row["binding"]["selected_owner"] == uris["new"]
            assert row["payload"]["attributes"]["lab.id"]["examples"] == [number]
        assert report["graph"]["direct"] == [uris["a"], uris["b"]]

    if cli := os.getenv("WEAVER_CLI"):
        dependency_report(cli, tuple(providers.values()))

    refused = work / "refused"
    forged = work / "forged"
    existing = work / "native-forward"
    before = {f: ((existing / f).read_bytes(), (existing / f).stat().st_ino) for f in file_names}
    shutil.copytree(providers["relay"], forged)
    clean_manifest, clean_wire = unpack(forged)
    changed = tuple(forged if p == providers["relay"] else p for p in providers.values())

    def put(file, data):
        (forged / file).write_text(json.dumps(data))

    wire = copy.deepcopy(clean_wire)
    wire["refinements"]["events"][0]["brief"] = "Forged same-ID event alias."
    put("resolved.yaml", wire)
    native(refused, changed, failure="staged same-ID event refinement differs from base")
    if cli := os.getenv("WEAVER_CLI"):
        dependency_report(cli, changed, failure="staged same-ID event refinement differs from base")
        silent = copy.deepcopy(clean_wire)
        silent["registry"]["events"] = []
        silent["refinements"]["events"] = []
        put("resolved.yaml", silent)
        dependency_report(cli, changed, failure="no complete authored carrier route")
    wire = copy.deepcopy(clean_wire)
    wire["registry"]["events"].append(copy.deepcopy(wire["registry"]["events"][0]))
    put("resolved.yaml", wire)
    native(refused, changed, failure="incompatible list lengths")
    put("resolved.yaml", clean_wire)
    manifest = copy.deepcopy(clean_manifest)
    manifest["dependencies"] = []
    put("manifest.yaml", manifest)
    native(refused, changed, failure="staged wire closure differs from witnessed selection")
    native(existing, changed, failure="Output already exists")
    assert not refused.exists() and before == {
        f: ((existing / f).read_bytes(), (existing / f).stat().st_ino) for f in file_names
    }

print("Bounded staged mixed event/metric selectors match pinned stock through the compatible relay.")
PY
