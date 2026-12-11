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

root = Path.cwd()
cue = Path(shutil.which(os.environ.get("CUE", "cue"))).resolve()
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve()
native = os.environ.get("WEAVER_CLI")
if native:
    native = Path(native).resolve()
fixture = Path(os.environ["WEAVER_SEMCONV_V140"]).resolve()
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"

with tempfile.TemporaryDirectory() as d:
    work = Path(d)
    config = work/"empty.toml"
    config.touch()
    env = {**os.environ, "CUE": str(cue), "NO_COLOR": "1"}
    def run(*args, ok=True):
        p = subprocess.run(args, cwd=work, env=env, capture_output=True, timeout=30)
        assert (p.returncode == 0) == ok, p
        return p
    def load(path, expr=None):
        return json.loads(run(cue, "export", path, *([] if expr is None else ["-e", expr])).stdout)
    signed = {
        "registry": "aea21c24780d0ad69854aadbf977bad6bc074f0f0c9276708ae790bc750462a7",
        "spans": "50f291f081db80f5eacb74b953e9751249030d635e5ee63ba67551502d1e7ed3",
    }
    source = {}
    for k, digest in signed.items():
        raw = run("git", "-C", fixture, "show", f"{pin}:model/db/{k}.yaml").stdout
        assert hashlib.sha256(raw).hexdigest() == digest
        archive = work/f"original-{k}.yaml"
        archive.write_bytes(raw)
        source[k] = load(archive)
    attr = next(a for g in source["registry"]["groups"] for a in g["attributes"]
                if a["id"] == "db.operation.parameter")
    span = next(g for g in source["spans"]["groups"] if g["id"] == "span.db.elasticsearch.client")
    binding = next(a for a in span["attributes"] if a["ref"] == attr["id"])
    assert binding["stability"] == attr["stability"] == "development"
    second_binding = next(a for a in span["attributes"] if a["ref"] == "db.response.status_code")
    second_attr = next(a for g in source["registry"]["groups"] for a in g["attributes"]
                       if a["id"] == second_binding["ref"])
    assert "stability" not in second_binding


    # Ignore catalog index numbering when comparing equivalent graphs. Validate
    # each catalog row is referenced and retain all ordered binding occurrences.
    def graph(out):
        model = load(out/"resolved.yaml")
        catalog = model.pop("attribute_catalog")
        used = set()
        def row(index):
            used.add(index)
            return catalog[index]
        model["registry"]["attributes"] = [row(i) for i in model["registry"]["attributes"]]
        for k in ("registry", "refinements"):
            for s in model[k]["spans"]:
                for ref in s["attributes"]:
                    ref["base"] = row(ref["base"])
        assert used == set(range(len(catalog)))
        return model

    package_metadata = work/"publication.cue"
    package_metadata.write_text('package registry\npublication: {schema_url: "https://example.test/db/1.0.0", stability: "development"}\n')
    for case in ("pristine-use", "omitted", "null", "stable-override"):
        directory = work/case
        directory.mkdir()
        current = dict(binding)
        if case == "omitted":
            del current["stability"]
        elif case == "null":
            current["stability"] = None
        elif case == "stable-override":
            current["stability"] = "stable"
        declaration = next(g for g in source["registry"]["groups"] if attr in g["attributes"])
        definition = {"groups": [{**declaration, "attributes": [attr, second_attr]}]}
        use_site = {"groups": [{k:v for k,v in span.items() if k not in ("extends","attributes")}
                               | {"attributes": [current, second_binding]}]}
        registry, spans = directory/"registry.yaml", directory/"spans.yaml"
        registry.write_text(json.dumps(definition))
        spans.write_text(json.dumps(use_site))
        manifest = directory/"manifest.yaml"
        manifest.write_text("file_format: definition_manifest/2.0\nschema_url: https://example.test/db/1.0.0\nstability: development\n")
        s, c = work/f"stock-{case}", work/f"cue-{case}"
        run(stock,"--quiet","--config",config,"registry","package","-r",directory,"--v2",
            "--skip-policies","--resolved-registry-uri","resolved.yaml","-o",s)
        v1 = work/f"stock-{case}-v1.json"
        run(stock,"--quiet","--config",config,"registry","resolve","-r",directory,"--skip-policies",
            "-f","json","-o",v1)
        v1_attrs = [a for g in json.loads(v1.read_bytes())["groups"] for a in g.get("attributes", [])
                    if a["name"] == attr["id"]]
        lane = work/f"{case}.cue"
        lane.write_bytes(run(root/"cue-native/import-mixed.sh","--with-sources",registry,spans).stdout)
        assert {Path(x["path"]).name:x["definition"] for x in load(lane,"mixedInputSources")} == {
            "registry.yaml": definition, "spans.yaml": use_site}
        run(root/"cue-native/package.sh",c,lane,package_metadata)
        assert load(s/"manifest.yaml") == load(c/"manifest.yaml")
        expected = graph(s)
        assert expected == graph(c)
        want = "stable" if case == "stable-override" else "development"
        assert {a["brief"]:a["stability"] for a in v1_attrs} == {
            attr["brief"]:"development",current["brief"]:want}
        assert [(r["base"]["key"],r["base"]["stability"]) for r in expected["registry"]["spans"][0]["attributes"]] == [
            (attr["id"],want), (second_attr["id"],second_attr["stability"])]
        assert {a["key"]:a["stability"] for a in expected["registry"]["attributes"]} == {
            attr["id"]:"development",second_attr["id"]:second_attr["stability"]}
        if case == "omitted":
            continue
        p = run(root/"cue-native/import-mixed.sh",registry,spans,ok=False)
        assert not p.stdout and b"requires retained authored sources" in p.stderr, p
        if native:
            destination = work/"no-package"
            p = run(native,"--quiet","--config",config,"registry","package","-r",directory,"--v2",
                    "--cue-v1-directory","--skip-policies","--diagnostic-format","json",
                    "--resolved-registry-uri","resolved.yaml","-o",destination,ok=False)
            assert not p.stdout and not destination.exists(), p
            assert b"requires retained authored sources" in p.stderr, p
            manifest.unlink()
            archive = run(native,"--quiet","--config",config,"registry","check","-r",directory,
                          "--cue-v1-directory","--skip-policies","--cue-v1-source-archive","json")
            assert json.loads(archive.stdout)["sources"][1]["raw_utf8"] == spans.read_text()
print("V1 span use-site stability: stock V1/V2 meaning, ordered wire, and retained authored presence matched.")
PY
