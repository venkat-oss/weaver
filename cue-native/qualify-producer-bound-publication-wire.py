#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0

"""Pure wire CUE test. Only test harness materializes files in private temp space."""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

TREE = "f969646deabd2f8b03638f8957dc02bfc8c98792"
REF_FIXTURE = "crates/weaver_resolver/data/registry-test-v2-dep"
HERE = Path(__file__).resolve().parent / "testdata" / "producer-bound-refinement"
TREE_REPO, TOOLS = (Path(p).resolve() for p in sys.argv[1:])
CUE, STOCK = TOOLS / "cue", TOOLS / "weaver"
PINNED = {
    "published/manifest.yaml": "01b8406d5b47440bb26cc346e7e13e7951fbab7a1df5cedaad3386f5020e40fc",
    "published/resolved.yaml": "3867a9ee25bd864f3d2846ea2536af5ec48d8a829d88ceb0c8cf071bef78ed4f",
    "consumer_registry/registry/manifest.yaml": "55d3a8fd4521b1dd13f0abcb731c9e121e7e75d8370bb1bc9553e48488951fa6",
    "consumer_registry/registry/registry.yaml": "e01956fd64523366578ff1013a339dbf4ce8687d1462d5fd42e543bc03d1d417",
    "deep_registry/registry/manifest.yaml": "89a6713f9de1a802f0d1050a876c6936711fc90575a59505871eac8017cbf98f",
    "deep_registry/registry/registry.yaml": "96bc3220c26137a86e2ecfa10378fe788ab823cb2208d207bbe4668cd2849b00",
}
STOCK_ROOT = {
    "manifest": "192deb6bf02821bb7f8cb4812d180efabd5a4ad9e02b90e9fa0c6c54d6721f4c",
    "resolved": "498ffcaad2e39d513e4526f09eb0098efe99aa7d4fa266721eb18d38907fcde2",
}
CUE_FILES = [
    "registry.cue", "staged-dependency-graph.cue", "staged-dependency-payload.cue", "package.cue",
    "testdata/producer-bound-refinement/deep-metric-refinement-proof.cue",
    "testdata/producer-bound-refinement/producer-bound-refinement.cue",
]
ASSET_NAMES = ("manifest", "resolved")
ENV = {**{k:v for k,v in os.environ.items() if not k.startswith("WEAVER_")},
       "CUE_REGISTRY":"none","GOMAXPROCS":"2","GOMEMLIMIT":"300MiB","NO_COLOR":"1"}
sha = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()

assert sha(CUE) == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
assert sha(STOCK) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"

def run(*args):
    return subprocess.run(args, cwd=work, env=ENV, capture_output=True, timeout=30)

def successful(result):
    assert result.returncode == 0, result
    return result.stdout

def package(folder, dest, config):
    r=run(STOCK,"--quiet","--config",config,"registry","package","--v2","--skip-policies",
          "-r",folder,"--resolved-registry-uri","resolved.yaml","--diagnostic-format","json","-o",dest)
    assert r.returncode == 0 and not r.stdout, r
    if r.stderr:
        assert all(row["diagnostic"]["severity"]=="Warning" for row in json.loads(r.stderr))
    return dest

def decode(p):
    return json.loads(successful(run(CUE,"export",p)))

def pair_to_raw(folder):
    return {role:(folder/f"{name}.yaml").read_bytes().decode("utf-8")
            for role,name in zip(("manifest","wire"),ASSET_NAMES,strict=True)}

def render(raw, tag, expression):
    data=work/f"{tag}.json"
    data.write_text(json.dumps(raw))
    return run(CUE,"export",*contracts,data,"-l","producerFixtureRaw:","-e",expression)

def canonical(value):
    return json.dumps(value,sort_keys=True,separators=(",",":"))

with TemporaryDirectory(prefix="weaver-pinned-deep-preview-") as t:
    work=Path(t)
    ENV.update(HOME=t,XDG_CACHE_HOME=t)
    def blob(path):
        return (TREE_REPO / path).read_bytes()
    fixture=work/"data"/"registry-test-v2-dep"
    for file,pin in PINNED.items():
        p=fixture/file
        p.parent.mkdir(parents=True,exist_ok=True)
        p.write_bytes(blob(f"{REF_FIXTURE}/{file}"))
        assert sha(p)==pin,file
    contracts=[]
    for file in CUE_FILES:
        p=work/"exact-cue"/file
        p.parent.mkdir(parents=True,exist_ok=True)
        p.write_bytes(blob(f"cue-native/{file}"))
        contracts.append(p)
    contracts.append(HERE/"producer-bound-publication-wire.cue")
    cfg=work/"blank.toml"
    cfg.touch()
    source=fixture/"deep_registry/registry"
    leaf=fixture/"published"
    carrier=package(fixture/"consumer_registry/registry",work/"carrier",cfg)
    stock=package(source,work/"stock",cfg)
    assert {name:sha(stock/f"{name}.yaml") for name in ASSET_NAMES}==STOCK_ROOT
    root_url=decode(source/"manifest.yaml")["schema_url"]
    carrier_url=decode(carrier/"manifest.yaml")["schema_url"]
    leaf_url=decode(leaf/"manifest.yaml")["schema_url"]
    raw={
        "root_manifest":(source/"manifest.yaml").read_bytes().decode("utf-8"),
        "root_definition":(source/"registry.yaml").read_bytes().decode("utf-8"),
        "packages":{carrier_url:pair_to_raw(carrier),leaf_url:pair_to_raw(leaf)},
    }
    verified=json.loads(successful(render(raw,"verified","producerBoundPublicationWire")))
    assert verified["scope"]=="pinned-local-fixture-wire-preview"
    assert verified["publication_admitted"] is False
    assert set(verified)=={"scope","publication_admitted","producer_identity","manifest","resolved"}
    assert verified["producer_identity"]["providers"][carrier_url]["wire_sha256"]==sha(carrier/"resolved.yaml")
    native=work/"test-preview"
    native.mkdir()
    equality={}
    for name in ASSET_NAMES:
        path=native/f"{name}.yaml"
        path.write_bytes(verified[name].encode())
        reference=stock/path.name
        assert canonical(decode(path))==canonical(decode(reference)),name
        equality[name]=dict(full_decoded_equality=True, raw_bytes_equal=reference.read_bytes()==path.read_bytes(),
                            stock_sha256=sha(reference),preview_sha256=sha(path))
    full=decode(native/"resolved.yaml")
    assert [r["key"] for r in full["attribute_catalog"]]==["server.address","server.address","server.port","server.port"]
    assert all(full["dependencies"][r["provenance"]["source"]]==leaf_url for r in full["attribute_catalog"])
    assert [[p["base"] for p in m["attributes"]] for m in full["refinements"]["metrics"]]==[[1,2],[0,3]]
    assert ["requirement_level" in m for m in full["refinements"]["metrics"]]==[True,False]

    downstream=work/"downstream"
    downstream.mkdir()
    (downstream/"manifest.yaml").write_text(f"""file_format: definition_manifest/2.0
schema_url: https://reader.example.com/schemas/1.0.0
dependencies:
  - schema_url: {root_url}
description: Downstream of exact deep metric refinements.
""")
    (downstream/"model.yaml").write_text("""file_format: definition/2
metric_refinements:
  - id: read.count
    ref: deep.consumer.count
    brief: Downstream consumer count.
  - id: read.duration
    ref: deep.server.duration
    brief: Downstream server duration.
""")
    stock_readback=[]
    read_pairs=[]
    for folder in (stock,native):
        config=work/f"{folder.name}.toml"
        config.write_text("[resolve.schema_url_overrides]\n"+"".join(
            f"{json.dumps(url)}={json.dumps(str(p))}\n"
            for url,p in ((carrier_url,carrier),(leaf_url,leaf),(root_url,folder))))
        r=run(STOCK,"--quiet","--config",config,"registry","resolve","--v2","--skip-policies",
              "-r",folder,"--format","json","--diagnostic-format","json")
        assert r.returncode==0 and r.stdout,r
        stock_readback.append(r.stdout)
        read_pairs.append(package(downstream,work/f"downstream-{folder.name}",config))
    assert stock_readback[0]==stock_readback[1]
    assert all((read_pairs[0]/f"{n}.yaml").read_bytes()==(read_pairs[1]/f"{n}.yaml").read_bytes()
               for n in ASSET_NAMES)
    readwire=decode(read_pairs[1]/"resolved.yaml")
    assert [m["id"] for m in readwire["refinements"]["metrics"]]==["read.count","read.duration"]
    assert readwire["dependencies"]==sorted([carrier_url,root_url,leaf_url])
    assert all(r["provenance"]=={"source":2} for r in readwire["attribute_catalog"])

    original=raw["packages"][carrier_url]["wire"]
    prefix,sep,suffix=original.partition("  - name: consumer.request.count\n")
    assert sep and "    - base: 0\n" in suffix
    stale=prefix+sep+suffix.replace("    - base: 0\n","    - base: 1\n",1)
    assert sum(l!=r for l,r in zip(stale,original,strict=True))==1

    def swap_producers(value):
        pairs=value["packages"]
        pairs[carrier_url],pairs[leaf_url]=pairs[leaf_url],pairs[carrier_url]

    def cross_wires(value):
        a,b=[value["packages"][url] for url in (carrier_url,leaf_url)]
        a["wire"],b["wire"]=b["wire"],a["wire"]

    def inject_reissue(value):
        swap_producers(value)
        value["reviewed_pins"]={
            url:{role:hashlib.sha256(data.encode()).hexdigest() for role,data in pair.items()}
            for url,pair in value["packages"].items()
        }

    neg = [
        ("stale-slot",lambda r:r["packages"][carrier_url].update(wire=stale),b"trusted pin"),
        ("reassigned-producer-pairs",swap_producers,b"trusted pin"),
        ("cross-role-manifest-wire",cross_wires,b"trusted pin"),
        ("caller-co-reissued-pins",inject_reissue,b"field not allowed"),
        ("malformed-package",lambda r:r["packages"][carrier_url].update(wire="[unclosed"),b"trusted pin"),
        ("source-metadata-tamper",lambda r:r.update(root_definition=r["root_definition"]+"\n#tampered\n"),b"trusted pin"),
        ("non-fixture-provider",lambda r:r["packages"].update({"https://other.example/schemas/1.0.0":r["packages"][leaf_url]}),b"field not allowed"),
    ]
    refused=[]
    no_clobber={p:sha(p) for p in native.iterdir()}
    for tag,mutate,error in neg:
        other=deepcopy(raw)
        mutate(other)
        outcome=[]
        for expr in ("producerBoundPublicationWire","producerBoundPublicationWire.manifest",
                     "producerBoundPublicationArtifacts"):
            result=render(other,tag,expr)
            assert result.returncode==1 and not result.stdout and error in result.stderr,(tag,expr,result)
            if tag=="malformed-package":
                assert b"yaml.Unmarshal" not in result.stderr
            outcome.append({"expression":expr,"exit":result.returncode,"stdout_bytes":len(result.stdout)})
        assert {p:sha(p) for p in native.iterdir()}==no_clobber
        refused.append({"case":tag,"evaluations":outcome})
    print(json.dumps({
        "reference_fixture_tree":TREE, "tested_current_cue_contract_bytes":True,
        "base_cue_sha256":{name:sha(p) for name,p in zip(CUE_FILES,contracts,strict=False)},
        "pure_projection_sha256":sha(contracts[-1]),
        "stock_artifacts":equality,
        "stock_reader":dict(stdout_byte_equality=True,stdout_bytes=len(stock_readback[1])),
        "authored_stock_downstream":dict(published_files_byte_identical=True,retained_refinements=2,
                                       remapped_attribute_provenance_source_index=2),
        "refusals":refused,"publication_admitted":False,
    },indent=2))
