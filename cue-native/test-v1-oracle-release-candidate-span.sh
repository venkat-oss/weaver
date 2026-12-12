#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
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
assert subprocess.check_output([cue, "version"]).splitlines()[0] == b"cue version v0.18.0"

chain = ['attributes.db.client.minimal', 'attributes.db.client.with_query', 'trace.db.common.query', 'span.db.sql.client', 'span.db.oracledb.client']
# SHA-256 of original bytes and of each derived slice. Authored rows are not rewritten.
pins = {
    'db/common.yaml': ('a4f894f4de043ae3e84300f8913fe5511568a8bcaf2e87635f179646de1668b1', 'bcbf945deec87b44bd4c06af6171f9b0eba8a4b6171aad0e3417b08ec5834067'),
    'db/registry.yaml': ('aea21c24780d0ad69854aadbf977bad6bc074f0f0c9276708ae790bc750462a7', '66b7e4c95044e0e03634831287c73947befab750906ee523892d8ddbc23776cc'),
    'db/spans.yaml': ('50f291f081db80f5eacb74b953e9751249030d635e5ee63ba67551502d1e7ed3', 'a2fb62866516380353d57bc6da5868469ba838c982b011bc9f4acbba93d907d2'),
    'error/registry.yaml': ('2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68', '2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68'),
    'oracledb/registry.yaml': ('feda9c02b28938acebdaeb78386c7d680d929c14834224e5d0e04dc5c0602d44', 'feda9c02b28938acebdaeb78386c7d680d929c14834224e5d0e04dc5c0602d44'),
    'server/registry.yaml': ('a31e5eae1cefaed4d94132d8530a819de88d3dc097e46a150695193e923be755', 'a31e5eae1cefaed4d94132d8530a819de88d3dc097e46a150695193e923be755'),
}

def digest(payload):
    return hashlib.sha256(payload).hexdigest()

def blocks(raw, indent):
    marker = rb"(?m)^" + b" "*indent + rb"- id: ([^ \r\n]+)\r?$"
    starts = list(re.finditer(marker, raw))
    return {m[1].decode(): raw[m.start(): starts[i+1].start() if i+1 < len(starts) else len(raw)]
            for i,m in enumerate(starts)}

with tempfile.TemporaryDirectory() as d:
    work = Path(d)
    env = {**os.environ, "CUE":str(cue), "GOMAXPROCS":"2", "NO_COLOR":"1"}
    def run(*args, ok=True, timeout=100):
        p = subprocess.run(args, cwd=work, env=env, capture_output=True, timeout=timeout)
        assert (p.returncode == 0) == ok, p
        return p
    def yaml(path, expression=None):
        flags = [] if expression is None else ["-e", expression]
        return json.loads(run(cue,"export",path,*flags).stdout)
    expected, originals, paths = {}, {}, {}
    decoded_chain = []
    staged = work/"fixture"
    for name,(before,_) in pins.items():
        path = work/"original"/name
        path.parent.mkdir(parents=True, exist_ok=True)
        raw = run("git","-C",fixture,"show",f"{pin}:model/{name}").stdout
        assert digest(raw) == before
        path.write_bytes(raw)
        originals[name] = raw
        if not name.endswith("/registry.yaml"):
            decoded_chain.extend(g for g in yaml(path)["groups"] if g["id"] in chain)
    assert [g["id"] for g in decoded_chain] == chain
    required = {r["ref"] for g in decoded_chain for r in g["attributes"]}
    assert len(required) == 18
    found = set()
    for name,(_,after) in pins.items():
        original = originals[name]
        declarations = {g["id"]:g for g in yaml(work/"original"/name)["groups"]}
        selected = []
        for group_id,group in blocks(original, 2).items():
            if name.endswith("/registry.yaml"):
                entries = blocks(group, 6)
                rows = [a for a in entries if a in required]
                if rows:
                    assert not found.intersection(rows)
                    found.update(rows)
                    header = group[:group.index(entries[next(iter(entries))])]
                    selected.append(header + b"".join(entries[a] for a in rows))
            elif group_id in chain:
                selected.append(group)
        raw = b"groups:\n" + b"".join(selected)
        assert digest(raw) == after, name
        path = staged/name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(raw)
        parsed = yaml(path)
        for group in parsed["groups"]:
            oracle = declarations[group["id"]]
            if group["id"] in chain:
                assert group == oracle
            else:
                assert group == {**oracle, "attributes":[a for a in oracle["attributes"] if a["id"] in required]}
        expected[name], paths[name] = parsed, path
    assert found == required

    config = work/"empty.toml"
    config.touch()
    manifest = staged/"manifest.yaml"
    manifest.write_text("file_format: definition_manifest/2.0\nschema_url: https://example.test/db/1.0.0\nstability: development\n")
    pub = work/"publication.cue"
    pub.write_text('package registry\npublication: {schema_url: "https://example.test/db/1.0.0", stability: "development"}\n')
    run(stock,"--quiet","--config",config,"registry","package","-r",staged,"--v2",
        "--skip-policies","--resolved-registry-uri","resolved.yaml","-o",work/"stock")
    v1 = work/"stock-v1.json"
    run(stock,"--quiet","--config",config,"registry","resolve","-r",staged,"--skip-policies",
        "-f","json","-o",v1)
    retained = work/"retained.cue"
    retained.write_bytes(run(root/"cue-native/import-mixed.sh","--with-sources",*(paths[k] for k in sorted(paths))).stdout)
    raw = yaml(retained,"mixedInputSources")
    assert {str(Path(r["path"]).relative_to(staged)):r["definition"] for r in raw} == expected
    # Allow the measured whole-model stock-positive package work to finish.
    run(root/"cue-native/package.sh",work/"native",retained,pub, timeout=200)
    assert yaml(work/"stock/manifest.yaml") == yaml(work/"native/manifest.yaml")

    def semantic(wire):
        catalog = wire.pop("attribute_catalog")
        wire["catalog_values"] = sorted(json.dumps(row, sort_keys=True) for row in catalog)
        used = set()
        def at(idx):
            used.add(idx)
            return catalog[idx]
        wire["registry"]["attributes"] = [at(i) for i in wire["registry"]["attributes"]]
        for lane in ("registry", "refinements"):
            for group in wire[lane].get("attribute_groups", []):
                for binding in group["attributes"]:
                    if "base" in binding:
                        binding["base"] = at(binding["base"])
            for span in wire[lane]["spans"]:
                for binding in span["attributes"]:
                    binding["base"] = at(binding["base"])
        assert used == set(range(len(catalog)))
        return wire

    observed = semantic(yaml(work/"native/resolved.yaml"))
    assert observed == semantic(yaml(work/"stock/resolved.yaml"))
    spans = observed["registry"]["spans"]
    assert [(span["type"], span["stability"], len(span["attributes"])) for span in spans] == [
        ("db.sql.client", "stable", 13),
    ]
    oracle, sql = observed["refinements"]["spans"]
    assert (oracle["id"], oracle["type"], oracle["stability"]) == (
        "db.oracledb.client", "db.sql.client", "release_candidate",
    )
    assert (sql["id"], sql["type"], sql["stability"], len(sql["attributes"])) == (
        "db.sql.client", "db.sql.client", "stable", 13,
    )
    bindings = oracle["attributes"]
    assert len(bindings) == 18
    assert [x["base"]["key"] for x in bindings] == sorted(required)
    stability = {x["base"]["key"]:x["base"]["stability"] for x in bindings}
    assert stability["db.query.parameter"] == "development"
    v1_span = next(g for g in json.loads(v1.read_bytes())["groups"] if g["id"] == chain[-1])
    assert v1_span["stability"] == oracle["stability"]
    assert {x["name"]:x["stability"] for x in v1_span["attributes"]} == stability
    assert [x["base"]["key"] for x in bindings if x.get("sampling_relevant")] == [
        "db.namespace", "db.query.summary", "db.query.text", "oracle.db.domain",
        "oracle.db.instance.name", "oracle.db.name", "oracle.db.pdb",
        "oracle.db.service", "server.address", "server.port",
    ]

    if native:
        manifest.unlink()
        base = [native,"--quiet","--config",config,"registry","check","-r",staged,
                "--cue-v1-directory","--cue-v1-recursive"]
        p = run(*base, "--cue-v1-source-archive", "json", ok=False)
        assert not p.stdout and b"requires policy skipping" in p.stderr, p
        assert not run(*base,"--skip-policies").stdout
        receipt = json.loads(run(*base,"--skip-policies","--cue-v1-source-archive","json", timeout=200).stdout)
        assert receipt["inventory"] == sorted(paths)
        for row in receipt["sources"]:
            content = paths[row["path"]].read_bytes()
            assert row["sha256"] == digest(content)
            assert row["raw_utf8"].encode() == content
    unknown = work / "unknown-span-field.yaml"
    unknown.write_text(
        "groups:\n  - id: span.lab.ignored\n    type: span\n    span_kind: client\n"
        "    stability: release_candidate\n    brief: A bounded span.\n"
        "    unsupported_bridge_field: will-not-be-serialized\n"
    )
    refused = run(root/"cue-native/import-mixed.sh", "--with-sources", unknown, ok=False)
    assert not refused.stdout and b"unsupported_bridge_field: field not allowed" in refused.stderr, refused
print("Authentic Oracle client release candidate: all 18 ordered bindings, stock V1/V2 and retained authored records matched.")
PY
