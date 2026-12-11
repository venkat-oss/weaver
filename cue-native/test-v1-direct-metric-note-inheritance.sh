#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
: "${WEAVER_SEMCONV_V140:?set the pinned SemConv fixture checkout}"
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

here = Path.cwd() / "cue-native"
cue = os.environ.get("CUE", "cue")
stock = os.environ.get("WEAVER", "weaver")
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
repo = os.environ["WEAVER_SEMCONV_V140"]
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
assert subprocess.check_output([cue, "version"]).splitlines()[0] == b"cue version v0.17.1"

def sha(data):
    return hashlib.sha256(data).hexdigest()

def blocks(raw, indent):
    starts = list(re.finditer(rb"(?m)^" + b" " * indent + rb"- id: ([^ \r\n]+)\r?$", raw))
    return {m[1].decode(): raw[m.start():starts[i + 1].start() if i + 1 < len(starts) else len(raw)]
            for i, m in enumerate(starts)}

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    config = work / "empty.toml"
    config.touch()
    env = {**os.environ, "NO_COLOR": "1", "CUE": cue, "GOMAXPROCS": "2"}

    def run(*argv, ok=True):
        p = subprocess.run(argv, cwd=work, env=env, capture_output=True, timeout=45)
        assert (p.returncode == 0) == ok, p
        return p

    def read(path, *flags):
        return json.loads(run(cue, "export", path, *flags).stdout)

    def original(name):
        return run("git", "-C", repo, "show", f"{pin}:model/{name}").stdout

    files = {"dotnet/runtime-metrics.yaml": original("dotnet/runtime-metrics.yaml")}
    for name, wanted in [("cpu/registry.yaml", "cpu.mode"), ("dotnet/registry.yaml", "dotnet.gc.heap.generation"),
                         ("error/registry.yaml", "error.type")]:
        result = []
        for group in blocks(original(name), 2).values():
            attrs = blocks(group, 6)
            if wanted in attrs:
                result.append(group[:group.index(next(iter(attrs.values())))] + attrs[wanted])
        assert len(result) == 1
        files[name] = b"groups:\n" + result[0]
    assert {name: sha(raw) for name, raw in files.items()} == {
        "cpu/registry.yaml": "41fea8db5a6468fcaca8ace5e70114106b428e96dd8176d406e5c6955426b310",
        "dotnet/registry.yaml": "b32e8ab10deee0a5220bfc30be4cc0480208f7b134fab6fb284c041ad01b3ee5",
        "dotnet/runtime-metrics.yaml": "433a1f69127d5fd67b47cf2f18a8ee201ee38778bcbe66b981cef266d6f6dac2",
        "error/registry.yaml": "2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68",
    }
    manifest = ("file_format: definition_manifest/2.0\n"
                "schema_url: https://example.test/helper/1.0.0\n"
                "stability: development\n")
    pub = work/"publication.cue"
    pub.write_text('package registry\npublication: {schema_url: "https://example.test/helper/1.0.0", stability: "development"}\n')
    base = [stock, "--quiet", "--config", config, "registry"]

    def unwrap(w):
        catalog = w.pop("attribute_catalog")
        w["catalog_values"] = sorted(json.dumps(row, sort_keys=True) for row in catalog)
        w["registry"]["attributes"] = [catalog[i] for i in w["registry"]["attributes"]]
        for lane in ("registry", "refinements"):
            for metric in w[lane]["metrics"]:
                for binding in metric.get("attributes", []):
                    binding["base"] = catalog[binding["base"]]
        return w

    def prove(name, files):
        model = work/name
        paths = []
        for filename, bytes_ in sorted(files.items()):
            dest = model/filename
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(bytes_)
            paths.append(dest)
        (model/"manifest.yaml").write_text(manifest)
        expected_v1 = json.loads(run(*base, "resolve", "--v2=false", "--skip-policies", "-r", model, "-f", "json").stdout)
        wire = work/f"{name}-wire"
        run(*base, "package", "--v2", "--skip-policies", "-r", model,
            "--resolved-registry-uri", "resolved.yaml", "-o", wire)
        native = work/f"{name}.cue"
        native.write_bytes(run(here/"import-mixed.sh", "--with-sources", *paths).stdout)
        assert read(native, "-e", "mixedInputSources") == [{"path": str(p), "definition": read(p)} for p in paths]
        artifacts = json.loads(run(cue, "export", here/"registry.cue", here/"package.cue",
                                   native, pub, "-e", "publicationArtifacts").stdout)
        assert artifacts["manifest"] == read(wire/"manifest.yaml")
        result = unwrap(artifacts["resolved"])
        assert result == unwrap(read(wire/"resolved.yaml"))
        assert all((model/p).read_bytes() == data for p, data in files.items())
        return expected_v1, result, wire, paths

    v1, v2, witness, paths = prove("dotnet", files)
    assert sha((witness/"resolved.yaml").read_bytes()) == "456e71b9f6cd978153abe50f604258f9fdb18b90ce8b9f8569c9820ec0e31da0"
    exceptions = next(g for g in v1["groups"] if g["id"] == "metric.dotnet.exceptions")
    v1_row, = exceptions["attributes"]
    assert v1_row["name"] == "error.type" and "note" not in v1_row and v1_row["requirement_level"] == "required"
    assert v1_row["examples"] == ["System.OperationCanceledException", "Contoso.MyException"]
    assert next(a for a in v2["registry"]["attributes"] if a["key"] == "error.type")["note"]
    for lane in ("registry", "refinements"):
        assert len(v2[lane]["metrics"]) == 19
        exceptions = next(g for g in v2[lane]["metrics"] if g["name"] == "dotnet.exceptions")
        binding, = exceptions["attributes"]
        assert "note" not in binding["base"] and binding["base"]["examples"] == v1_row["examples"]
        assert binding["requirement_level"] == "required"
    # No-source runs must refuse before writing any materialized registry.
    r = run(here/"import-mixed.sh", *paths, ok=False)
    assert not r.stdout and b"direct metric note clears require retained authored sources" in r.stderr, r

    definition = {"id": "registry.demo", "type": "attribute_group", "brief": "Demo.",
                  "attributes": [{"id":"demo.key", "type":"string", "brief":"Key.",
                                  "note":"Canonical note.", "stability":"stable"}]}
    parent = {"id": "demo.parent", "type": "attribute_group", "brief": "Helper.",
              "attributes": [{"ref":"demo.key", "note":"Inherited note.", "requirement_level":"required"}]}
    groups = [definition, parent]
    for name, note, extends in [("base_clear", "", False), ("base_omit", None, False),
                                ("inherited_clear", "", True), ("inherited_omit", None, True),
                                ("inherited_set", "Later note.", True)]:
        groups.append({"id": f"metric.demo.{name}", "metric_name": f"demo.{name}", "type": "metric",
                       "brief":"Metric.", "stability":"development", "instrument":"counter", "unit":"1",
                       **({"extends":"demo.parent"} if extends else {}),
                       "attributes":[{"ref":"demo.key", **({"note":note} if note is not None else {})}]})
    _, controls, _, _ = prove("control", {"model.yaml": json.dumps({"groups":groups}).encode()})
    expected = {"demo.base_clear": None, "demo.base_omit": "Canonical note.",
                "demo.inherited_clear": None, "demo.inherited_omit": "Inherited note.",
                "demo.inherited_set": "Later note."}
    for lane in ("registry", "refinements"):
        observed = {}
        for metric in controls[lane]["metrics"]:
            binding, = metric["attributes"]
            observed[metric["name"]] = binding["base"].get("note")
            if metric["name"].startswith("demo.inherited"):
                assert binding["requirement_level"] == "required"
        assert observed == expected
    conflicting = work/"conflicting.yaml"
    authored = groups[2]["attributes"][0]
    authored["annotations"] = {"value": {"unbounded_size": True}}
    conflicting.write_text(json.dumps({"groups": groups}))
    refused = run(here/"import-mixed.sh", "--with-sources", conflicting, ok=False)
    assert not refused.stdout and b"direct metric note clears cannot combine annotation replacement" in refused.stderr
print("Intact .NET V1 direct metric notes and synthetic last-writer controls match stock without losing source presence.")
PY
