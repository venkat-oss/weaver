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
fixture = Path(os.environ["WEAVER_SEMCONV_V140"]).resolve()
pin = "7fe537301d17919af7d7eb65b32e9be35da2c497"
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
assert subprocess.check_output([cue, "version"]).splitlines()[0] == b"cue version v0.17.1"

chain = ['common.rpc.attributes', 'attributes.metrics.rpc.client', 'attributes.metrics.rpc.server', 'metric.rpc.server.call.duration', 'metric.rpc.client.call.duration']
# SHA-256 of original bytes and derived slices. No authored row is rewritten.
pins = {
    'rpc/common.yaml': ('e94f6b48c2ffc3e7b0e8139056a2d97283a4d54534c3c277beca00a9fa13da72', 'e94f6b48c2ffc3e7b0e8139056a2d97283a4d54534c3c277beca00a9fa13da72'),
    'rpc/metrics.yaml': ('0df6fe63be2d968e53f6d5aec146181516ad11ed0128e9dd1f49561ec546a250', '0df6fe63be2d968e53f6d5aec146181516ad11ed0128e9dd1f49561ec546a250'),
    'rpc/registry.yaml': ('07aead4806af03740900bcfef1b972afc68b3713086b45d15f24a04cb1626894', '0c0f2e2a5f821c4c4fa25b5dc9e8e948db2fb08ecfdca8ccf3cb57fd9c400542'),
    'error/registry.yaml': ('2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68', '2821f855ea3bc28bb6851dd4e11e51956878d991e1c7c9c781cd0fb5a2eeaa68'),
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
    def run(*args, ok=True):
        p = subprocess.run(args, cwd=work, env=env, capture_output=True, timeout=100)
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
    required = {r["ref"] for g in decoded_chain for r in g.get("attributes", [])}
    assert len(required) == 6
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
    run(root/"cue-native/package.sh",work/"native",retained,pub)
    assert yaml(work/"stock/manifest.yaml") == yaml(work/"native/manifest.yaml")

    def semantic(wire):
        catalog = wire.pop("attribute_catalog")
        wire["catalog_values"] = sorted(json.dumps(row, sort_keys=True) for row in catalog)
        def at(idx):
            return catalog[idx]
        wire["registry"]["attributes"] = [at(i) for i in wire["registry"]["attributes"]]
        for lane in ("registry", "refinements"):
            for group in wire[lane].get("attribute_groups", []):
                for binding in group["attributes"]:
                    if "base" in binding:
                        binding["base"] = at(binding["base"])
            for metric in wire[lane]["metrics"]:
                for binding in metric["attributes"]:
                    binding["base"] = at(binding["base"])
        return wire

    observed = semantic(yaml(work/"native/resolved.yaml"))
    assert observed == semantic(yaml(work/"stock/resolved.yaml"))
    raw_groups = {row["id"]: row for file in expected.values() for row in file["groups"]}
    raw_client = {ref["ref"]: ref for ref in raw_groups[chain[1]]["attributes"]}
    raw_server = {ref["ref"]: ref for ref in raw_groups[chain[2]]["attributes"]}
    v1_metrics = {g["id"]: g for g in json.loads(v1.read_bytes())["groups"] if g["type"] == "metric"}
    keys = ("server.address", "server.port")
    for key in keys:
        assert "note" not in raw_client[key]
        assert raw_server[key]["note"] == ""
        definition = next(a for a in observed["registry"]["attributes"] if a["key"] == key)
        assert definition["note"]
    for lane in ("registry", "refinements"):
        client, server = observed[lane]["metrics"]
        for metric in (client, server):
            assert metric["stability"] == "release_candidate"
            assert metric["annotations"] == {"code_generation": {"metric_value_type": "double"}}
            assert [x["base"]["key"] for x in metric["attributes"]] == sorted(required)
            v1_metric = v1_metrics[f'metric.{metric["name"]}']
            assert v1_metric["stability"] == metric["stability"]
            assert {a["name"]: a.get("note") for a in v1_metric["attributes"]} == {
                a["base"]["key"]: a["base"].get("note") for a in metric["attributes"]
            }
        cleared = {row["base"]["key"]: row for row in server["attributes"] if row["base"]["key"] in keys}
        inherited = {row["base"]["key"]: row for row in client["attributes"] if row["base"]["key"] in keys}
        assert all(row["base"]["note"] for row in inherited.values())
        assert all("note" not in row["base"] and row["requirement_level"] == "opt_in" for row in cleared.values())

    richer = work / "richer.yaml"
    original = paths["rpc/metrics.yaml"].read_bytes()
    assert original.count(b'        note: ""\n') == 2
    richer.write_bytes(original.replace(
        b'      - ref: server.address\n        note: ""\n        requirement_level: opt_in\n',
        b'      - ref: server.address\n        note: ""\n        requirement_level: opt_in\n'
        b'      - ref: server.address\n        note: Conflicting sibling writer.\n',
        1,
    ))
    rejected = run(root/"cue-native/import-mixed.sh","--with-sources",richer,
                   *(paths[k] for k in sorted(paths) if k != "rpc/metrics.yaml"),ok=False)
    assert not rejected.stdout and b"requires exactly one authored ref" in rejected.stderr, rejected
    rejected = run(root/"cue-native/import-mixed.sh",*(paths[k] for k in sorted(paths)),ok=False)
    assert not rejected.stdout and b"V1 private helper note clears require retained authored sources" in rejected.stderr

    unaffected = work / "v2.yaml"
    unaffected.write_text("""file_format: definition/2
attributes:
  - key: lab.value
    type: string
    stability: stable
    brief: Value doc.
    note: Canonical note.
metrics:
  - name: lab.value.count
    instrument: counter
    unit: "{value}"
    stability: stable
    brief: Metric doc.
    attributes:
      - ref: lab.value
        requirement_level: required
        note: ""
""")
    v2_metric = json.loads(run(root/"cue-native/import-v2.sh", unaffected).stdout)["lab.value.count"]
    assert v2_metric["attributes"]["lab.value"]["note"] == ""

print("Authentic RPC histograms matched stock; V1 clears preserve authored source and leave base, sibling and V2 empty notes unchanged.")
PY
