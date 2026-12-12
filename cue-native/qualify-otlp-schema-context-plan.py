#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Offline pure context/evolution proof; never starts a listener or transport."""
from copy import deepcopy
from datetime import datetime, UTC
import hashlib
import json
import os
from pathlib import Path
import runpy
import struct
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
FIXTURE = HERE/"testdata/context-plan-oracle"
TOOLS = Path(sys.argv[1]).resolve()
CUE, STOCK = TOOLS/"cue", TOOLS/"weaver"
A = "https://example.test/telemetry/a/1.0.0"
B = "https://example.test/telemetry/b/1.0.0"
C = "https://example.test/telemetry/c/1.0.0"
ROUTES = {u: (u.replace("1.0.0","2.0.0"),f"demo.{key}.current") for key,u in (("a",A),("b",B))}
assert hashlib.sha256(CUE.read_bytes()).hexdigest() == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
assert hashlib.sha256(STOCK.read_bytes()).hexdigest() == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
field = runpy.run_path(str(HERE/"test-otlp-http-cli.py"))["field"]
data=json.loads((FIXTURE/"schema-context-input.json").read_bytes())

def encode_attribute(attr):
    if attr["type"]=="string":
        value=field(1,attr["value"].encode())
    else:
        assert attr["type"]=="int"
        value=field(3,attr["value"] & ((1<<64)-1))
    return field(1,attr["name"].encode()) + field(2,value)

def encode_metric(row):
    point=row["point"]
    assert point["value"]["kind"]=="as_int"
    fixed=b"\x19"+struct.pack("<Q",point["end_time_unix_nano"])
    fixed+=b"\x31"+struct.pack("<q",point["value"]["data"])
    return field(1,row["name"].encode())+field(3,row["unit"].encode())+field(5,field(1,fixed))

def encode_scope_metrics(group):
    payload=b""
    if "scope" in group:
        scope=group["scope"]
        meta=field(1,scope["name"].encode())+field(2,scope["version"].encode())
        meta+=b"".join(field(3,encode_attribute(item)) for item in scope["attributes"])
        assert scope["dropped_attributes_count"]==0
        payload=field(1,meta)
    payload+=b"".join(field(2,encode_metric(m)) for m in group["metrics"])
    if group.get("schema_url"):
        payload+=field(3,group["schema_url"].encode())
    return payload

def encode_request(req):
    def resource(group):
        attrs=b"".join(field(1,encode_attribute(v)) for v in group["resource"]["attributes"])
        return field(1,attrs)+b"".join(field(2,encode_scope_metrics(s)) for s in group["scope_metrics"])+field(3,group["schema_url"].encode())
    return b"".join(field(1,resource(group)) for group in req["resource_metrics"])

def tags(raw, specs):
    """Tiny oracle decoder, bounded to the listed fixture field numbers/types."""
    def varint(offset):
        value=0
        for shift in range(0,70,7):
            octet=raw[offset]
            offset+=1
            value|=(octet&127)<<shift
            if octet<128:
                return value,offset
        raise ValueError("fixture varint exceeds 64 bits")
    pos=0
    found={}
    while pos<len(raw):
        code,pos=varint(pos)
        key,wire=code>>3,code&7
        assert specs[key]==wire
        if wire==0:
            data,pos=varint(pos)
        else:
            if wire==2:
                size,pos=varint(pos)
            else:
                assert wire==1
                size=8
            data=raw[pos:pos+size]
            assert len(data)==size
            pos+=size
        found.setdefault(key,[]).append(data)
    return found

def unique(fields,tag):
    item,=fields[tag]
    return item

def decode_attribute(raw):
    attr=tags(raw,{1:2,2:2})
    name=unique(attr,1).decode()
    value=tags(unique(attr,2),{1:2,3:0})
    if 1 in value:
        assert set(value)=={1}
        return dict(name=name,type="string",value=unique(value,1).decode())
    assert set(value)=={3}
    return dict(name=name,type="int",value=struct.unpack("<q",struct.pack("<Q",unique(value,3)))[0])

def decode_metric(raw):
    metric=tags(raw,{1:2,3:2,5:2})
    point=tags(unique(tags(unique(metric,5),{1:2}),1),{3:1,6:1})
    return dict(name=unique(metric,1).decode(),unit=unique(metric,3).decode(),
                point=dict(end_time_unix_nano=struct.unpack("<Q",unique(point,3))[0],
                           value=dict(kind="as_int",data=struct.unpack("<q",unique(point,6))[0])))

def decode_request(raw):
    resources=[]
    for raw_res in tags(raw,{1:2})[1]:
        res=tags(raw_res,{1:2,2:2,3:2})
        group=dict(schema_url=unique(res,3).decode(),resource=dict(attributes=[
            decode_attribute(a) for a in tags(unique(res,1),{1:2})[1]]),scope_metrics=[])
        for raw_sc in res[2]:
            sc=tags(raw_sc,{1:2,2:2,3:2})
            item=dict(metrics=[decode_metric(v) for v in sc[2]],
                      schema_url=unique(sc,3).decode() if 3 in sc else "")
            if 1 in sc:
                meta=tags(unique(sc,1),{1:2,2:2,3:2})
                item["scope"]=dict(name=unique(meta,1).decode(),version=unique(meta,2).decode(),
                    dropped_attributes_count=0,attributes=[decode_attribute(a) for a in meta[3]])
            group["scope_metrics"].append(item)
        resources.append(group)
    return {"resource_metrics":resources}

def expected_view(req):
    result=deepcopy(req)
    for ri,res in enumerate(result["resource_metrics"]):
        res["ordinal"]=ri
        for si,sc in enumerate(res["scope_metrics"]):
            sc["ordinal"]=si
            sc["target_schema_url"], target=ROUTES[sc["schema_url"]]
            for mi,m in enumerate(sc["metrics"]):
                m.update(ordinal=mi,target_name=target)
    return {**result,"kind":"scoped-otlp-metric-evolution-plan/v1","transportAdmission":False}

def sample_view(req):
    """The deliberately flattened typed stock file-reader seam, not OTLP parity."""
    out=[]
    for res in req["resource_metrics"]:
        out.append({"resource":res["resource"]})
        for sc in res["scope_metrics"]:
            if "scope" in sc or sc["schema_url"]:
                out.append({"instrumentation_scope":{
                    **sc.get("scope",dict(name="",version=None,attributes=[],dropped_attributes_count=0)),
                    "schema_url":sc["schema_url"] or None,
                }})
            for m in sc["metrics"]:
                sec,nano=divmod(m["point"]["end_time_unix_nano"],10**9)
                stamp=datetime.fromtimestamp(sec,UTC).strftime("%Y-%m-%dT%H:%M:%S")+f".{nano:09}+00:00"
                out.append({"metric":dict(name=m["name"],unit=m["unit"],instrument="gauge",
                    data_points=[dict(attributes=[],value=m["point"]["value"]["data"],flags=0,
                                      exemplars=[],end_time=stamp)])})
    return out

def clean(value):
    if type(value) is dict:
        return {k:clean(v) for k,v in value.items() if k!="live_check_result"}
    if type(value) is list:
        return list(map(clean,value))
    return value

with tempfile.TemporaryDirectory(prefix="weaver-otlp-schema-context-") as directory:
    root=Path(directory)
    env={k:v for k,v in os.environ.items() if not k.startswith(("WEAVER_","OTEL_","CUE_"))}
    env.update(HOME=directory,CUE_CACHE_DIR=str(root/"cue-cache"),CUE_REGISTRY="none",
               NO_COLOR="1",GOMAXPROCS="2",GOMEMLIMIT="320MiB")
    model=FIXTURE/"schema-context-plan.cue"
    config=root/"empty.toml"; config.touch()
    authored=root/"registry"; authored.mkdir()
    (authored/"manifest.yaml").write_text("file_format: definition_manifest/2.0\nschema_url: https://example.test/offline/1.0.0\nstability: stable\n")
    (authored/"model.yaml").write_text(
        "file_format: definition/2\nmetrics:\n  - name: demo.current\n    instrument: gauge\n    unit: '1'\n"
        "    stability: stable\n    brief: Example.\n    requirement_level: recommended\n")
    source=root/"view.json"

    def run(*args):
        return subprocess.run(args,cwd=root,env=env,capture_output=True,timeout=25)

    def check(what,mode):
        source.write_text(json.dumps(what,ensure_ascii=False))
        cmd=(("vet","-c",model,source) if mode=="vet" else
             ("export",model,source,"-e","otlpSchemaContextPlan"))
        return run(CUE,*cmd)

    def offline_stock(req):
        samples=sample_view(req)
        capture=root/"samples.json"
        capture.write_text(json.dumps(samples,ensure_ascii=False))
        result=run(STOCK,"--quiet","--config",config,"registry","live-check","--v2",
                   "--skip-policies","-r",authored,"--input-source",capture,
                   "--input-format","json","--format","json","--fail-on","none")
        assert result.returncode==0,result
        rest=result.stdout.decode().strip(); rows=[]
        while rest:
            row,end=json.JSONDecoder().raw_decode(rest)
            rows.append(row)
            rest=rest[end:].lstrip()
        assert len(rows)==len(samples)+1,rows[-1]
        assert clean(rows[:-1])==samples,(clean(rows[:-1]),samples)
        return [row["instrumentation_scope"]["schema_url"] for row in samples if "instrumentation_scope" in row]

    batch=data["otlpContextInput"]
    packet=encode_request(batch)
    assert decode_request(packet)==batch
    assert check(data,"vet").returncode==0
    actual=check(data,"export")
    expected=expected_view(batch)
    assert actual.returncode==0 and json.loads(actual.stdout)==expected,actual
    assert [r["resource"]["attributes"][0]["value"] for r in expected["resource_metrics"]]==["svc.α","svc.β"]
    assert "scope" not in expected["resource_metrics"][0]["scope_metrics"][2]
    assert offline_stock(batch)==[A,B,B,A]
    switched=deepcopy(data)
    switched_batch=switched["otlpContextInput"]
    switched_batch["resource_metrics"][0]["scope_metrics"][1]["schema_url"]=A
    switched_result=check(switched,"export")
    assert switched_result.returncode==0
    switched_plan=json.loads(switched_result.stdout)
    expected_switch=deepcopy(expected)
    only=expected_switch["resource_metrics"][0]["scope_metrics"][1]
    only["schema_url"],only["target_schema_url"]=A,ROUTES[A][0]
    for metric in only["metrics"]:
        metric["target_name"]=ROUTES[A][1]
    assert switched_plan==expected_switch
    rejected={}
    for label,updated in (
        ("empty-scope-url",{"schema_url":""}),("unknown-scope-url",{"schema_url":C}),
        ("absent-scope-message-and-url",{"schema_url":"","scope":None}),
    ):
        changed=deepcopy(data)
        scope=changed["otlpContextInput"]["resource_metrics"][-1]["scope_metrics"][0]
        scope.update(updated)
        if scope.get("scope") is None:
            del scope["scope"]
        parsed=decode_request(encode_request(changed["otlpContextInput"]))
        assert parsed==changed["otlpContextInput"]
        seen=offline_stock(parsed)
        assert seen==[A,B,B]+({"empty-scope-url":[None],"unknown-scope-url":[C]}.get(label,[])),seen
        rejected[label]=changed
    for label,apply in (
        ("missing-scope-url",lambda r,sc: sc.pop("schema_url")),
        ("old-name-outside-map",lambda r,sc:sc["metrics"][0].update(name="demo.unmapped")),
        ("out-of-range-signed",lambda r,sc:sc["metrics"][0]["point"]["value"].update(data=2**63)),
        ("resource-schema-not-in-proof",lambda r,sc:r.update(schema_url=B)),
        ("unsupported-resource-entity",lambda r,sc:r["resource"].update(entity_refs=[])),
        ("unsupported-scope-group-field",lambda r,sc:sc.update(extra="cannot erase")),
        ("unsupported-point-field",lambda r,sc:sc["metrics"][0]["point"].update(flags=1)),
    ):
        changed=deepcopy(data)
        r=changed["otlpContextInput"]["resource_metrics"][-1]
        apply(r,r["scope_metrics"][0])
        rejected[label]=changed
    for label,changed in rejected.items():
        for mode in ("vet","export"):
            denied=check(changed,mode)
            assert denied.returncode==1 and not denied.stdout and denied.stderr,(label,mode,denied)
    print(json.dumps(dict(transportAdmission=False,stockOTLPInvoked=False,
        stockFileReaderScopeURLs=[A,B,B,A],resourceURLs=[r["schema_url"] for r in batch["resource_metrics"]],
        provedResourceGroups=2,provedScopeGroups=4,provedMappedRecords=5,
        schemaOnlyScopePreserved=True,changingOneScopeChangesOnlyItsMapping=True,negativeWholeBatchZeroOutput=list(rejected),
        testedProtobufFixtureSha256=hashlib.sha256(packet).hexdigest()),indent=2))
