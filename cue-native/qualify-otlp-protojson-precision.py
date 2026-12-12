#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Canonical ProtoJSON, exact normalized input, and bounded binary scalar differential."""
from copy import deepcopy
from hashlib import file_digest
import json
import os
from pathlib import Path
from struct import pack, unpack
import subprocess
import sys
import tempfile

here=Path(__file__).resolve().parent
tools=Path(sys.argv[1]).resolve()
cue=tools/"cue"
with cue.open("rb") as f:
    assert file_digest(f,"sha256").hexdigest()=="b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
schema="https://example.org/metrics/1.2.3"
target="https://example.org/metrics/2.0.0"
resource_schema="https://example.org/resource/3.0.0"
mapping={"otlpMapping":{"version":"otlp-metric-name-map/v1","scopes":{
    schema:{"target_schema_url":target,"metric_names":{"queue.wait":"queue.delay"}}}}}
i64=-(2**63)
u64=2**64-1
adjacent=[9007199254740992,9007199254740993]
rows=[(i64,u64),(-adjacent[1],1730000000100000001),(adjacent[1],adjacent[1]),(2**63-1,0)]
batch={"otlpProtoJSON":{"resourceMetrics":[{"schemaUrl":resource_schema,
    "resource":{"attributes":[{"key":"sample.count","value":{"intValue":str(-adjacent[1])}}]},
    "scopeMetrics":[{"schemaUrl":schema,
    "scope":{"name":"example","version":"","attributes":[],"droppedAttributesCount":0},
    "metrics":[{"name":"queue.wait","unit":"ms","gauge":{"dataPoints":[
        {"asInt":str(n),"timeUnixNano":str(t)}]}} for n,t in rows]}]}]}}
normalized={"otlpContextInput":{"resource_metrics":[{"schema_url":resource_schema,
    "resource":{"attributes":[{"name":"sample.count","type":"int","value":-adjacent[1]}]},
    "scope_metrics":[{"schema_url":schema,
    "scope":{"name":"example","version":"","attributes":[],"dropped_attributes_count":0},
    "metrics":[{"name":"queue.wait","unit":"ms",
    "point":{"end_time_unix_nano":t,"value":{"kind":"as_int","data":n}}} for n,t in rows]}]}]}}
with tempfile.TemporaryDirectory(prefix="weaver-protojson-precision-") as tmp:
    root=Path(tmp)
    env={k:v for k,v in os.environ.items() if not k.startswith(("CUE_", "OTEL_", "WEAVER_"))}
    env.update(HOME=tmp,CUE_REGISTRY="none",CUE_CACHE_DIR=str(root/"cache"),
               GOMAXPROCS="2",GOMEMLIMIT="320MiB")
    (root/"map.json").write_text(json.dumps(mapping))
    def run(data,proto=True):
        inp=root/"input.json"
        inp.write_text(json.dumps(data))
        contract=[here/"otlp-schema-plan.cue"]
        if proto: contract.append(here/"otlp-schema-plan-protojson.cue")
        return subprocess.run([cue,"export",*contract,inp,root/"map.json",
            "-e","otlpSchemaContextPlanJSON","--out","text"],cwd=root,env=env,
            capture_output=True,timeout=15)
    explicit, typed=run(batch), run(normalized,False)
    assert explicit.returncode==typed.returncode==0, (explicit,typed)
    assert json.loads(explicit.stdout)==json.loads(typed.stdout) and not explicit.stderr and not typed.stderr
    plan=json.loads(explicit.stdout)
    r=plan["resource_metrics"][0]
    assert r["schema_url"]==resource_schema and r["scope_metrics"][0]["target_schema_url"]==target
    points=[metric["point"] for metric in r["scope_metrics"][0]["metrics"]]
    assert [(p["value"]["data"],p["end_time_unix_nano"]) for p in points]==rows
    assert r["resource"]["attributes"][0]["value"]==-adjacent[1]
    # Actual vendored wire tags: time_unix_nano fixed64 field 3; as_int
    # sfixed64 field 6. This is a bounded local binary oracle, not a receiver.
    wire=[b"\x19"+pack("<Q",t)+b"\x31"+pack("<q",n) for n,t in rows]
    for raw,point in zip(wire,points,strict=True):
        assert (raw[0],raw[9])==((3<<3)|1,(6<<3)|1)
        assert unpack("<Q",raw[1:9])[0]==point["end_time_unix_nano"]
        assert unpack("<q",raw[10:])[0]==point["value"]["data"]
    assert float(adjacent[0])==float(adjacent[1])  # concrete ambiguity through a float intermediary
    denied=[]
    for label, patch in (
        ("bare-int-above-2^53", {"asInt":adjacent[1]}),
        ("bare-int-even-small", {"asInt":1}),
        ("bare-timestamp-above-2^53", {"timeUnixNano":adjacent[1]}),
        ("leading-zero", {"asInt":"01"}), ("negative-zero", {"asInt":"-0"}),
        ("explicit-plus", {"asInt":"+1"}), ("fraction", {"asInt":"1.0"}),
        ("exponent", {"timeUnixNano":"9e15"}), ("negative-nanos", {"timeUnixNano":"-1"}),
        ("asInt-overflow", {"asInt":str(2**63)}), ("asInt-underflow", {"asInt":str(i64-1)}),
        ("nanos-overflow", {"timeUnixNano":str(u64+1)}),
        ("mixed-numeric-oneof", {"asDouble":1.5}),
    ):
        bad=deepcopy(batch)
        point=bad["otlpProtoJSON"]["resourceMetrics"][0]["scopeMetrics"][0]["metrics"][-1]["gauge"]["dataPoints"][0]
        point.update(patch)
        result=run(bad)
        assert result.returncode==1 and not result.stdout and result.stderr,(label,result)
        denied.append(label)
    # The literal spelling 9007199254740993 is exact through CUE's typed
    # normalized parser; a prior binary64 conversion cannot be recovered.
    changed=deepcopy(normalized)
    point=changed["otlpContextInput"]["resource_metrics"][0]["scope_metrics"][0]["metrics"][2]["point"]
    point["value"]["data"]=adjacent[0]
    result=run(changed,False)
    assert result.returncode==0 and json.loads(result.stdout)!=json.loads(explicit.stdout)
    print(json.dumps({"same_plan_for_canonical_protojson_and_normalized_integers":True,
        "binary_scalar_wire_cases":len(wire),"denied_with_zero_stdout":denied,
        "transport_admission":False},indent=2))
