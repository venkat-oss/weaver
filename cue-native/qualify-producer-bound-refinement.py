#!/usr/bin/env python3
"""Execute the fixed producer-byte fixture, then demonstrate output-free refusal."""
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

REF="ed8c0e6cc0e1d6057aee4caa2150b979cd1ae2cb"
REPO,TOOLS=[Path(p).resolve() for p in sys.argv[1:3]]
HERE=Path(__file__).resolve().parent / "testdata" / "producer-bound-refinement"
CUE,STOCK=TOOLS/"cue",TOOLS/"weaver"
FIXTURE="crates/weaver_resolver/data/registry-test-v2-dep"
COMPONENTS=["registry.cue","staged-dependency-graph.cue","staged-dependency-payload.cue"]
ROOT_PART="deep_registry/registry"
CARRIER_PART="consumer_registry/registry"
PINS={
    ROOT_PART+"/manifest.yaml":"89a6713f9de1a802f0d1050a876c6936711fc90575a59505871eac8017cbf98f",
    ROOT_PART+"/registry.yaml":"96bc3220c26137a86e2ecfa10378fe788ab823cb2208d207bbe4668cd2849b00",
    CARRIER_PART+"/manifest.yaml":"55d3a8fd4521b1dd13f0abcb731c9e121e7e75d8370bb1bc9553e48488951fa6",
    CARRIER_PART+"/registry.yaml":"e01956fd64523366578ff1013a339dbf4ce8687d1462d5fd42e543bc03d1d417",
    "published/manifest.yaml":"01b8406d5b47440bb26cc346e7e13e7951fbab7a1df5cedaad3386f5020e40fc",
    "published/resolved.yaml":"3867a9ee25bd864f3d2846ea2536af5ec48d8a829d88ceb0c8cf071bef78ed4f",
}
ENV={**{k:v for k,v in os.environ.items() if not k.startswith("WEAVER_")},
     "CUE_REGISTRY":"none","GOMAXPROCS":"2","GOMEMLIMIT":"300MiB","NO_COLOR":"1"}
sha=lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
assert sha(CUE)=="b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
assert sha(STOCK)=="480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
def run(*cmd):
    return subprocess.run(cmd, cwd=work, env=ENV, capture_output=True, timeout=25)
def require(result):
    assert result.returncode==0,result
    return result.stdout
def package(folder,destination):
    got=run(STOCK,"--quiet","--config",config,"registry","package","--v2","--skip-policies",
            "--diagnostic-format","json","--resolved-registry-uri","resolved.yaml",
            "-r",folder,"-o",destination)
    assert got.returncode==0 and not got.stdout,got
    assert all(x["diagnostic"]["severity"]=="Warning" for x in json.loads(got.stderr))
    return destination
def docs(folder):
    return {name:(folder/(name if name=="manifest" else "resolved")).with_suffix(".yaml").read_text()
            for name in ("manifest","wire")}
def decode(folder):
    return tuple(json.loads(require(run(CUE,"export",folder/f"{f}.yaml"))) for f in ("manifest","resolved"))
def invoke_bound(doc,name):
    input_data=work/f"{name}.json"
    data=json.dumps(doc).encode()
    assert len(data)<100000
    input_data.write_bytes(data)
    return run(CUE,"export",*modules,HERE/"producer-bound-refinement.cue",
               input_data,"-l","producerFixtureRaw:","-e","producerBoundRefinementReport")
def emit_unbound(m,w,root_manifest,root_authored,leaf):
    direct=[row["schema_url"] for row in root_manifest["dependencies"]]
    pairs=[(m,w),leaf]
    graph={
        "root_schema_url":root_manifest["schema_url"],
        "direct":direct,
        "packages":{p["schema_url"]:{
            "manifest":{"schema_url":p["schema_url"],"dependencies":[d["schema_url"] for d in p.get("dependencies",[])]},
            "wire":{"schema_url":d["schema_url"],"dependencies":d.get("dependencies",[])},
        } for p,d in pairs},
    }
    inputs={"deepMetricRoot":root_manifest,"deepMetricAuthoring":root_authored,
            "stagedDependencyWire":{p["schema_url"]:d for p,d in pairs},"stagedDependencyGraphInput":graph}
    source=work/"unbound-input.cue"
    source.write_text("package registry\n"+"".join(f"{k}: {json.dumps(v)}\n" for k,v in inputs.items()))
    return json.loads(require(run(CUE,"export",*modules,source,"-e","deepMetricRefinementProof")))
def compare_reference(proof,stock_wire,carrier_url,leaf_url):
    assert stock_wire["registry"]["metrics"]==[]
    assert stock_wire["registry"]["attributes"]==[]
    assert proof["closure"]==stock_wire["dependencies"]
    want=[]
    for row,metric_owner in zip(stock_wire["refinements"]["metrics"],(carrier_url,leaf_url),strict=True):
        attrs={}
        for link in row["attributes"]:
            bound=stock_wire["attribute_catalog"][link["base"]]
            assert bound["key"] not in attrs
            attrs[bound["key"]]={**{k:v for k,v in bound.items() if k not in {"key","provenance"}},
                "requirement_level":link["requirement_level"],
                "provenance":{"source":stock_wire["dependencies"][bound["provenance"]["source"]]}}
        want.append({"id":row["id"],"base_metric_owner":metric_owner,"binding_order":list(attrs),
            "wire_requirement_explicit":"requirement_level" in row,
            "metric":{"requirement_level":"recommended",**{k:v for k,v in row.items() if k not in {"id","attributes"}},
                      "attributes":attrs}})
    assert [x["id"] for x in want]==["deep.consumer.count","deep.server.duration"]
    assert proof["metric_refinements"]==want
    assert not proof["publication_admitted"]

with TemporaryDirectory(prefix="weaver-producer-bound-") as td:
    work=Path(td)
    ENV.update(HOME=td,XDG_CACHE_HOME=td)
    config=work/"empty.toml"
    config.touch()
    fixture=work/"data"/"registry-test-v2-dep"
    for path,expected in PINS.items():
        p=fixture/path
        p.parent.mkdir(parents=True,exist_ok=True)
        p.write_bytes(require(run("git","-C",REPO,"show",f"{REF}:{FIXTURE}/{path}")))
        assert sha(p)==expected,path
    modules=[]
    for name in COMPONENTS:
        dest=work/name
        dest.write_bytes((REPO / "cue-native" / name).read_bytes())
        modules.append(dest)
    modules.append(HERE/"deep-metric-refinement-proof.cue")
    carrier=package(fixture/CARRIER_PART,work/"stock-carrier")
    stock_consumer=package(fixture/ROOT_PART,work/"stock-root")
    carrier_m,carrier_w=decode(carrier)
    leaf_m,leaf_w=decode(fixture/"published")
    _,stock_wire=decode(stock_consumer)
    carrier_url,leaf_url=carrier_m["schema_url"],leaf_m["schema_url"]
    root=fixture/ROOT_PART
    root_manifest,root_model=(root/f"{f}.yaml" for f in ("manifest","registry"))
    raw={"root_manifest":root_manifest.read_text(),"root_definition":root_model.read_text(),
         "packages":{carrier_url:docs(carrier),leaf_url:docs(fixture/"published")}}
    report=json.loads(require(invoke_bound(raw,"valid")))
    assert report["scope"]=="pinned-local-fixture-report"
    assert report["producer_identity"]["providers"][carrier_url]["wire_sha256"]==sha(carrier/"resolved.yaml")
    compare_reference(report["proof"],stock_wire,carrier_url,leaf_url)

    before,marker,suffix=raw["packages"][carrier_url]["wire"].partition("  - name: consumer.request.count\n")
    assert marker and "    - base: 0\n" in suffix
    tampered=before+marker+suffix.replace("    - base: 0\n","    - base: 1\n",1)
    assert sum(x!=y for x,y in zip(tampered,raw["packages"][carrier_url]["wire"],strict=True))==1
    p=work/"stale-wire.yaml"
    p.write_text(tampered)
    stale_w=json.loads(require(run(CUE,"export",p)))
    stale=emit_unbound(carrier_m,stale_w,
        json.loads(require(run(CUE,"export",root_manifest))),
        json.loads(require(run(CUE,"export",root_model))),(leaf_m,leaf_w))
    orig_attr=report["proof"]["metric_refinements"][0]["metric"]["attributes"]["server.address"]
    stale_attr=stale["metric_refinements"][0]["metric"]["attributes"]["server.address"]
    assert orig_attr["brief"]=="Server address." and stale_attr["brief"]=="Yet another description."
    assert {k:v for k,v in orig_attr.items() if k!="brief"}=={k:v for k,v in stale_attr.items() if k!="brief"}

    zero=[]
    for name, change, err in (
        ("stale-same-key-slot",lambda x:x["packages"][carrier_url].update(wire=tampered),b"SHA-256 disagrees with trusted pin"),
        ("malformed-untrusted-wire",lambda x:x["packages"][carrier_url].update(wire="[broken"),b"SHA-256 disagrees with trusted pin"),
        ("copied-provider-pair",lambda x:x["packages"].update({carrier_url:x["packages"][leaf_url]}),b"SHA-256 disagrees with trusted pin"),
        ("modified-leaf-manifest",lambda x:x["packages"][leaf_url].update(manifest=x["packages"][leaf_url]["manifest"]+"\n"),b"SHA-256 disagrees with trusted pin"),
        ("tampered-root-definition",lambda x:x.update(root_definition=x["root_definition"]+"# not the frozen root\n"),b"SHA-256 disagrees with trusted pin"),
        ("caller-pin-injection",lambda x:x.update(expected_pin="0"*64),b"field not allowed"),
    ):
        body=copy.deepcopy(raw)
        change(body)
        got=invoke_bound(body,name)
        assert got.returncode==1 and not got.stdout and err in got.stderr,(name,got)
        if name=="malformed-untrusted-wire":
            assert b"yaml.Unmarshal" not in got.stderr,got
        zero.append({"case":name,"stdout_bytes":len(got.stdout),"first_diagnostic":got.stderr.decode().splitlines()[0]})
    print(json.dumps({
         "fixture_source_commit":REF,"compiled_product_route":False,"qualified_scope":"test-only stock V2 deep metric refinements",
         "producer_identity":report["producer_identity"],
         "stock_projected_refinements_equal":2,"held_publication":True,
         "same_key_slot":{"changed_bytes":1,"original":orig_attr,"unbound_mutation":stale_attr},
         "refusals":zero,
    },indent=2))
