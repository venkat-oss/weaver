#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Proof of the supported offline CUE metric schema planner."""
from copy import deepcopy
from datetime import datetime, UTC
from hashlib import file_digest
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

here = Path(__file__).resolve().parent
stock, cue = (Path(sys.argv[1]).resolve()/x for x in ("weaver", "cue"))
for path, expected in zip((stock, cue), (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
    "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296",
), strict=True):
    with path.open("rb") as src:
        assert file_digest(src, "sha256").hexdigest() == expected

A, B, R = (f"https://example.test/{x}/3.4.5" for x in ("scope/a", "scope/b", "unrelated"))
T, U = (f"https://example.test/{x}/9.1.0" for x in ("target/a", "target/b"))
old, dst_a, dst_b = "queue.wait", "queue.delay", "scheduler.wait"
low, high = -(2**63), 2**63-1
mapping = {"otlpMapping":{"version":"otlp-metric-name-map/v1","scopes":{
    A: {"target_schema_url":T,"metric_names":{old:dst_a}},
    B: {"target_schema_url":U,"metric_names":{old:dst_b}},
}}}
resource = {"attributes":[{"name":"service.name","type":"string","value":"svc.α"},
                          {"name":"budget","type":"int","value":low}]}
scope = {"name":"scheduler","version":"","attributes":[{"name":"ordinal","type":"int","value":high}],
         "dropped_attributes_count":0}
def child(url, n, include_scope=True):
    row = {"schema_url":url,"metrics":[{"name":old,"unit":"ms","point":{
        "end_time_unix_nano":1730000000100000001,"value":{"kind":"as_int","data":n},
    }}]}
    if include_scope:
        row["scope"] = deepcopy(scope)
    return row

request = {"otlpContextInput":{"resource_metrics":[
    {"resource":resource,"schema_url":B,"scope_metrics":[child(A,low),child(B,high),child(B,-9007199254740993,False)]},
    {"resource":resource,"schema_url":R,"scope_metrics":[child(A,9007199254740993)]},
]}}
def project(obj, maps):
    result = deepcopy(obj["otlpContextInput"])
    for ri, row in enumerate(result["resource_metrics"]):
        row["ordinal"] = ri
        for si, group in enumerate(row["scope_metrics"]):
            group["ordinal"] = si
            route = maps["otlpMapping"]["scopes"][group["schema_url"]]
            group["target_schema_url"] = route["target_schema_url"]
            for mi, metric in enumerate(group["metrics"]):
                metric["ordinal"] = mi
                metric["target_name"] = route["metric_names"][metric["name"]]
    return {"kind":"scoped-otlp-metric-evolution-plan/v1","transportAdmission":False,
            "mapping_version":"otlp-metric-name-map/v1",**result}

with tempfile.TemporaryDirectory(prefix="weaver-offline-schema-planner-") as d:
    root = Path(d)
    env = {k:v for k,v in os.environ.items() if not k.startswith(("WEAVER_", "OTEL_", "CUE_"))}
    env.update(HOME=d, CUE_REGISTRY="none", CUE_CACHE_DIR=str(root/"cache"),
               GOMAXPROCS="2", GOMEMLIMIT="320MiB", NO_COLOR="1")
    def run(*args):
        return subprocess.run(args, cwd=root, env=env, capture_output=True, timeout=20)
    model = here/"otlp-schema-plan.cue"
    request_file, map_file = root/"input.json", root/"mapping.json"
    def planner(req, maps):
        request_file.write_text(json.dumps(req))
        map_file.write_text(json.dumps(maps))
        args=(model,request_file,map_file)
        return run(cue,"export",*args,"-e","otlpSchemaContextPlanJSON","--out","text")
    def usable(req, maps):
        r=planner(req,maps)
        assert r.returncode == 0 and not r.stderr, r
        assert json.loads(r.stdout) == project(req,maps)
        return json.loads(r.stdout)
    plan=usable(request,mapping)
    slices=plan["resource_metrics"][0]["scope_metrics"]
    assert [s["metrics"][0]["target_name"] for s in slices] == [dst_a,dst_b,dst_b]
    assert "scope" not in slices[-1] and plan["resource_metrics"][1]["schema_url"] == R
    change=deepcopy(mapping)
    change["otlpMapping"]["scopes"][B]["metric_names"][old]="scheduler.queue.wait"
    revised=usable(request,change)
    assert revised["resource_metrics"][1] == plan["resource_metrics"][1]
    assert revised["resource_metrics"][0]["scope_metrics"][0] == slices[0]

    extra_maps=deepcopy(mapping)
    extra_maps["otlpMapping"]["scopes"][A]["metric_names"]["queue.size"]="queue.depth"
    extra_req=deepcopy(request)
    extra_req["otlpContextInput"]["resource_metrics"][0]["resource"]["dropped_attributes_count"]=4
    ordered=extra_req["otlpContextInput"]["resource_metrics"][0]["scope_metrics"][0]["metrics"]
    ordered.append({**ordered[0],"name":"queue.size","unit":"1"})
    added=usable(extra_req,extra_maps)["resource_metrics"][0]
    assert [m["target_name"] for m in added["scope_metrics"][0]["metrics"]] == [dst_a,"queue.depth"]
    assert added["resource"]["dropped_attributes_count"] == 4

    negatives = {}
    def bad(label, edit, map_edit=None):
        req, maps = deepcopy(request), deepcopy(mapping)
        last=req["otlpContextInput"]["resource_metrics"][-1]["scope_metrics"][0]
        if edit: edit(last)
        if map_edit: map_edit(maps["otlpMapping"])
        r=planner(req,maps)
        assert r.returncode == 1 and not r.stdout and r.stderr, (label,r)
        negatives[label] = "whole plan refused, zero stdout"
    bad("scope-does-not-inherit-resource",lambda s:s.update(schema_url=R))
    bad("missing-scope-schema",lambda s:s.pop("schema_url"))
    bad("empty-scope-schema",lambda s:s.update(schema_url=""))
    bad("unknown-metric",lambda s:s["metrics"][0].update(name="unmapped.metric"))
    bad("unsupported-scope-batch-field",lambda s:s.update(extra=True))
    bad("unsupported-field",lambda s:s["metrics"][0]["point"].update(flags=1))
    bad("unsupported-value-field",lambda s:s["metrics"][0]["point"]["value"].update(extra=True))
    bad("unsupported-scope-field",lambda s:s["scope"].update(extra=True))
    bad("unsupported-attribute-field",lambda s:s["scope"]["attributes"][0].update(extra=True))
    bad("late-i64-overflow",lambda s:s["metrics"][0]["point"]["value"].update(data=2**63))
    bad("unknown-map-version",None,lambda m:m.update(version="otlp-metric-name-map/v2"))
    bad("colliding-target-even-unused",None,lambda m:m["scopes"][A]["metric_names"].update({"alt.wait":dst_a}))
    bad("malformed-unused-scope-key",None,lambda m:m["scopes"].update(not_a_url=deepcopy(m["scopes"][A])))
    bad("malformed-unused-metric-key",None,lambda m:m["scopes"][A]["metric_names"].update({"no spaces":"queue.space"}))
    bad("same-source-target-schema",None,lambda m:m["scopes"][A].update(target_schema_url=A))
    spoofed=deepcopy(request)
    spoofed["otlpContextInput"]["resource_metrics"][-1]["scope_metrics"][0]["schema_url"]=R
    spoofed["otlpSchemaContextPlanJSON"]=deepcopy(plan)
    rejected=planner(spoofed,mapping)
    assert rejected.returncode == 1 and not rejected.stdout and rejected.stderr
    negatives["injected-result-cannot-override-failed-plan"]="whole plan refused, zero stdout"

    # Read back the projected metric names, signed integers and scope URLs
    # through stock's local file reader (not OTLP transport or sample grouping).
    registry=root/"registry"
    registry.mkdir()
    (registry/"manifest.yaml").write_text("file_format: definition_manifest/2.0\nschema_url: https://example.test/check/1.0.0\nstability: stable\n")
    (registry/"model.yaml").write_text("file_format: definition/2\nmetrics:\n"+"".join(
        f"  - name: {n}\n    instrument: gauge\n    unit: ms\n    stability: stable\n    brief: Example.\n    requirement_level: recommended\n" for n in (dst_a,dst_b)))
    def timestamp(ns):
        sec, frac=divmod(ns,10**9)
        return datetime.fromtimestamp(sec,UTC).strftime("%Y-%m-%dT%H:%M:%S")+f".{frac:09}+00:00"
    samples=[]
    for row in plan["resource_metrics"]:
        samples.append({"resource":row["resource"]})
        for group in row["scope_metrics"]:
            samples.append({"instrumentation_scope":{
                **group.get("scope",{"name":"","version":None,"attributes":[],"dropped_attributes_count":0}),
                "schema_url":group["target_schema_url"]}})
            for m in group["metrics"]:
                samples.append({"metric":{"name":m["target_name"],"instrument":"gauge","unit":m["unit"],
                    "data_points":[{"attributes":[],"value":m["point"]["value"]["data"],"flags":0,
                                    "exemplars":[],"end_time":timestamp(m["point"]["end_time_unix_nano"])}]}})
    readme=root/"empty.toml"; readme.touch()
    data=root/"samples.json"; data.write_text(json.dumps(samples))
    result=run(stock,"--quiet","--config",readme,"registry","live-check","--v2","--skip-policies",
               "-r",registry,"--input-source",data,"--input-format","json","--format","json","--fail-on","none")
    assert result.returncode == 0 and b"File format `definition/2` is not yet stable" in result.stderr,result
    body=result.stdout.decode().strip(); rows=[]
    while body:
        row,end=json.JSONDecoder().raw_decode(body)
        rows.append(row)
        body=body[end:].lstrip()
    assert len(rows) == len(samples)+1
    def clean(value):
        if isinstance(value, dict):
            return {k:clean(v) for k,v in value.items() if k!="live_check_result"}
        if isinstance(value, list):
            return [clean(v) for v in value]
        return value
    assert clean(rows[:-1]) == samples
    print(json.dumps({"native_mapped_scopes":4,"stock_file_samples":len(samples),
                      "negative_controls":negatives,"transport_admission":False},indent=2))
