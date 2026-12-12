#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Versioned official metric rename, checked against post-rollout records."""
from copy import deepcopy
from datetime import datetime, UTC
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import yaml

HERE=Path(__file__).resolve().parent
TOOLS,SEM=(Path(p).resolve() for p in sys.argv[1:])
STOCK,CUE=(TOOLS/p for p in ("weaver","cue"))
assert sha256(STOCK.read_bytes()).hexdigest()=="480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert sha256(CUE.read_bytes()).hexdigest()=="b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
PIN="7fe537301d17919af7d7eb65b32e9be35da2c497"
def blob(path):
    return subprocess.check_output(["git","-C",SEM,"show",f"{PIN}:{path}"],timeout=15)
raw=blob("schemas/1.40.0")
assert sha256(raw).hexdigest()=="3e5eee2b0b837b71ec5efa3f7ebdd46db22fd92fc2caa7bb2dcd1ddecd8ca04f"
official=yaml.safe_load(raw)
oldurl="https://opentelemetry.io/schemas/1.39.0"
newurl=official["schema_url"]
changes=official["versions"]["1.40.0"]["metrics"]["changes"]
rename,=[item["rename_metrics"] for item in changes]
(old,new),=rename.items()
assert (old,new,newurl)==("system.memory.shared","system.memory.linux.shared","https://opentelemetry.io/schemas/1.40.0")
def metric(path,name):
    row,=[x for x in yaml.safe_load(blob(path))["groups"] if x.get("metric_name")==name]
    return row
pinned_new=metric("model/system/metrics.yaml",new)
pinned_old=metric("model/system/deprecated/metrics-deprecated.yaml",old)
assert pinned_old["deprecated"]["renamed_to"]==new
assert pinned_old["unit"]==pinned_new["unit"]=="By"
assert pinned_old["instrument"]==pinned_new["instrument"]=="updowncounter"
assert pinned_new["annotations"]["code_generation"]["metric_value_type"]=="int"

forward={"version":"otlp-metric-name-map/v1","scopes":{
    oldurl:{"target_schema_url":newurl,"metric_names":rename}}}
policy={"version":"otlp-metric-name-inverse-policy/v1","source_units":{oldurl:{old:"By"}}}
resource="https://example.org/resource/1.0.0"
stamps=(1730000000100000001,1730000000100000002)
def batch(url,name,values):
    return {"otlpContextInput":{"resource_metrics":[{
        "resource":{"attributes":[]},"schema_url":resource,
        "scope_metrics":[{"schema_url":url,"metrics":[{"name":name,"unit":"By","point":{
          "end_time_unix_nano":stamp,"value":{"kind":"as_int","data":value}}}
          for stamp,value in zip(stamps,values,strict=True)]}]}]}}
pre=batch(oldurl,old,[0,1])
post=batch(newurl,new,[9007199254740993,2**63-1])

with tempfile.TemporaryDirectory(prefix="weaver-otlp-inverse-") as tmp:
    root=Path(tmp)
    env={k:v for k,v in os.environ.items() if not k.startswith(("WEAVER_","OTEL_","CUE_"))}
    env.update(HOME=tmp,CUE_REGISTRY="none",CUE_CACHE_DIR=str(root/"cache"),NO_COLOR="1",GOMAXPROCS="2",GOMEMLIMIT="320MiB")
    def run(*argv):
        return subprocess.run(argv,cwd=root,env=env,capture_output=True,timeout=25)
    def put(name,data):
        path=root/name; path.write_text(json.dumps(data)); return path
    def assess(batch,map,reverse,review=policy):
        model=[HERE/"otlp-schema-plan.cue"]
        field="otlpMapping"; label="otlpSchemaContextPlanJSON"
        if reverse:
            model.append(HERE/"otlp-schema-plan-reverse.cue")
            field="otlpForwardMapping"; label="otlpSchemaReversePlanJSON"
        inp=put("batch.json",batch)
        mp=put("map.json",{field:map,**({"otlpInversePolicy":review} if reverse else {})})
        return run(CUE,"export",*model,inp,mp,"-e",label,"--out","text")
    def result(batch,map,reverse,review=policy):
        r=assess(batch,map,reverse,review)
        assert r.returncode==0 and not r.stderr,r
        return json.loads(r.stdout)
    fwd=result(pre,forward,False)
    checked=result(post,forward,True)
    assert checked["kind"]=="scoped-otlp-metric-name-inverse-candidate/v1"
    assert checked["transportAdmission"] is False
    def scope(plan):
        r,=plan["resource_metrics"]
        assert r["schema_url"]==resource and r["resource"]=={"attributes":[]}
        row,=r["scope_metrics"]
        assert "scope" not in row and row["ordinal"]==0
        return row
    assert (scope(fwd)["schema_url"],scope(fwd)["target_schema_url"])==(oldurl,newurl)
    back=scope(checked["plan"])
    assert (back["schema_url"],back["target_schema_url"])==(newurl,oldurl)
    assert [(m["ordinal"],m["name"],m["target_name"],m["unit"]) for m in back["metrics"]]==[
        (0,new,old,"By"),(1,new,old,"By")]
    assert [m["point"]["value"]["data"] for m in back["metrics"]]==[9007199254740993,2**63-1]
    assert [m["point"]["end_time_unix_nano"] for m in back["metrics"]]==list(stamps)
    multi=deepcopy(post)
    groups=multi["otlpContextInput"]["resource_metrics"][0]["scope_metrics"]
    groups.append(deepcopy(groups[0]))
    groups[1]["metrics"].pop()
    groups[1]["scope"]={"name":"producer","version":"","attributes":[], "dropped_attributes_count":0}
    multi_out=result(multi,forward,True)["plan"]["resource_metrics"][0]["scope_metrics"]
    assert [(g["ordinal"],len(g["metrics"])) for g in multi_out]==[(0,2),(1,1)]
    controls={}
    def deny(label,observed=post,mapping=forward,review=policy):
        r=assess(observed,mapping,True,review)
        assert r.returncode==1 and not r.stdout and r.stderr,(label,r)
        controls[label]=True
    def change_point(work):
        return work["otlpContextInput"]["resource_metrics"][0]["scope_metrics"][0]["metrics"][-1]
    later=deepcopy(post); change_point(later)["name"]="system.memory.linux.fresh"
    deny("post-rollout-target-not-in-image",later)
    later=deepcopy(post); change_point(later)["point"]["value"]["data"]=2**63
    deny("post-rollout-late-signed-overflow",later)
    later=deepcopy(post); later["otlpContextInput"]["resource_metrics"][0]["scope_metrics"][0].pop("schema_url")
    deny("no-scope-url-inheritance",later)
    later=deepcopy(post); change_point(later)["unit"]="KiBy"
    deny("changed-unit-outside-name-only-domain",later)
    later=deepcopy(post); later["otlpContextInput"]["resource_metrics"][0]["scope_metrics"][0]["scope"]={
        "name":"producer","version":"", "attributes":[{"name":"new.key","type":"string","value":"new"}],
        "dropped_attributes_count":0}
    deny("scope-metadata-not-covered-by-rename",later)
    deny("missing-reviewed-source-unit",review={"version":policy["version"],"source_units":{
        oldurl:{"not.the.source":"By"}}})
    deny("unmapped-post-rollout-schema",batch("https://opentelemetry.io/schemas/1.41.0",new,[0,1]))
    converged=deepcopy(forward)
    converged["scopes"]["https://example.org/metric/1.0.0"]=deepcopy(converged["scopes"][oldurl])
    assert scope(result(pre,converged,False))["target_schema_url"]==newurl
    extra=deepcopy(policy); extra["source_units"]["https://example.org/metric/1.0.0"]={old:"By"}
    deny("converged-scope-map-forward-only",mapping=converged,review=extra)
    ambiguous=deepcopy(forward); ambiguous["scopes"][oldurl]["metric_names"]["other.source"]=new
    extra=deepcopy(policy); extra["source_units"][oldurl]["other.source"]="By"
    deny("converged-name-map-is-not-invertible",mapping=ambiguous,review=extra)

    # The JSON ingress must reject ambiguity before CUE, because CUE itself
    # intentionally unifies duplicate labels with disjoint values.
    ingress=HERE/"plan-otlp-schema-reverse.py"
    def strict(batchfile,mapfile,*args,cue=CUE):
        return run(sys.executable,ingress,batchfile,mapfile,"--cue",cue,*args)
    observed=put("observed.json",post)
    review={"otlpForwardMapping":forward,"otlpInversePolicy":policy}
    reviewfile=put("review.json",review)
    assert json.loads(strict(observed,reviewfile).stdout)==checked
    # Same name only in the *explicit* target coordinate, with declared unit.
    late_old=deepcopy(post); change_point(late_old)["name"]=old
    deny("old-name-at-new-schema-was-not-declared",late_old)
    identity=deepcopy(forward)
    identity["scopes"][oldurl]["metric_names"]={old:old}
    identity_post=batch(newurl,old,[9007199254740993,2**63-1])
    ident=result(identity_post,identity,True)
    assert all(m["name"]==m["target_name"]==old for m in scope(ident["plan"])["metrics"])
    wrong_schema=deepcopy(identity_post)
    wrong_schema["otlpContextInput"]["resource_metrics"][0]["scope_metrics"][0]["schema_url"]=oldurl
    deny("same-name-at-undeclared-target-schema",wrong_schema,mapping=identity)

    # Independent narrow canonical ProtoJSON gauge input (not the official
    # updowncounter case), checked against the same typed inverse.
    stable={"version":forward["version"],"scopes":{oldurl:{
        "target_schema_url":newurl,"metric_names":{"queue.wait":"queue.delay"}}}}
    gauge_policy={"version":policy["version"],"source_units":{oldurl:{"queue.wait":"By"}}}
    gauge_map=put("gauge-map.json",{"otlpForwardMapping":stable,"otlpInversePolicy":gauge_policy})
    gauge_sources=put("gauge-wire.json",{"otlpProtoJSON":{"resourceMetrics":[{
        "resource":{"attributes":[]},"schemaUrl":resource,"scopeMetrics":[{"schemaUrl":newurl,
        "metrics":[{"unit":"By","name":"queue.delay","gauge":{"dataPoints":[
            {"asInt":str(n),"timeUnixNano":str(t)}]}} for n,t in zip((9007199254740993,2**63-1),stamps,strict=True)]}]}]}})
    gauge=strict(gauge_sources,gauge_map,"--protojson")
    assert gauge.returncode==0 and not gauge.stderr,gauge
    assert json.loads(gauge.stdout)==result(batch(newurl,"queue.delay",[9007199254740993,2**63-1]),
                                             stable,True,gauge_policy)

    trap=root/"must-not-start-cue"
    trap.write_text("#!/bin/sh\ntouch '"+str(root/"cue-was-started")+"'\nexit 90\n")
    trap.chmod(0o755)
    selector=json.dumps(oldurl)+": "+json.dumps(forward["scopes"][oldurl])
    split=json.dumps(oldurl)+": "+json.dumps({"target_schema_url":newurl})+", "+json.dumps(oldurl)+": "+json.dumps({"metric_names":rename})
    split_raw=json.dumps(review).replace(selector,split,1)
    assert split_raw!=json.dumps(review)
    map_duplicate=root/"split.json"; map_duplicate.write_text(split_raw)
    # Actual original raw CUE behavior is a positive control for the bug.
    direct=run(CUE,"export",HERE/"otlp-schema-plan.cue",HERE/"otlp-schema-plan-reverse.cue",observed,map_duplicate,
               "-e","otlpSchemaReversePlanJSON","--out","text")
    assert direct.returncode==0 and json.loads(direct.stdout)==checked,direct
    injection=put("injection.json",{**post,"otlpSchemaReversePlanJSON":"untrusted"})
    policy_injection=put("extra-wrapper.json",{**review,"otlpMapping":forward})
    duplicate_key=root/"map-identical.json"
    duplicate_key.write_text(json.dumps(review).replace(selector,selector+", "+selector,1))
    duplicate_scope=root/"duplicate-scope-key.json"
    duplicate_scope.write_text(json.dumps(post).replace('"schema_url": '+json.dumps(newurl),
        '"schema_url": '+json.dumps(newurl)+', "schema_\\u0075rl": '+json.dumps(newurl),1))
    ingress_denials={}
    for case,src,mapping,needle in (
        ("split-duplicate-selector",observed,map_duplicate,b"duplicate JSON field"),
        ("identical-duplicate-selector",observed,duplicate_key,b"duplicate JSON field"),
        ("escaped-duplicate-field",duplicate_scope,reviewfile,b"duplicate JSON field"),
        ("injected-result-field",injection,reviewfile,b"unexpected top-level JSON fields"),
        ("injected-alternate-map",observed,policy_injection,b"unexpected top-level JSON fields"),
    ):
        r=strict(src,mapping,cue=trap)
        assert r.returncode==1 and not r.stdout and needle in r.stderr,r
        assert not (root/"cue-was-started").exists()
        ingress_denials[case]=True

    # Stock reads back actual name, unit, i64 and nanos at each version's
    # separately authored declaration. It does not implement this inverse.
    def stock(plan):
        group=scope(plan)
        url=group["target_schema_url"]
        rows=group["metrics"]; name=rows[0]["target_name"]
        reg=root/url.rsplit("/",1)[-1]; reg.mkdir()
        (reg/"manifest.yaml").write_text(f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n")
        (reg/"model.yaml").write_text(f"file_format: definition/2\nmetrics:\n  - name: {name}\n    instrument: updowncounter\n    unit: By\n    stability: development\n    brief: Shared memory used.\n    requirement_level: recommended\n")
        def timestamp(ns):
            sec,nsec=divmod(ns,10**9)
            return datetime.fromtimestamp(sec,UTC).strftime("%Y-%m-%dT%H:%M:%S")+f".{nsec:09}+00:00"
        samples=[{"instrumentation_scope":{"name":"","version":None,"schema_url":url,
                                        "attributes":[],"dropped_attributes_count":0}}]
        samples += [{"metric":{"name":m["target_name"],"unit":"By","instrument":"updowncounter",
          "data_points":[{"attributes":[],"value":m["point"]["value"]["data"],"flags":0,
                         "exemplars":[],"end_time":timestamp(m["point"]["end_time_unix_nano"])}]}} for m in rows]
        cfg=root/"empty.toml"; cfg.touch()
        data=put("samples.json",samples)
        r=run(STOCK,"--quiet","--config",cfg,"registry","live-check","--v2","-r",reg,
              "--skip-policies","--input-source",data,"--input-format","json","--format","json","--fail-on","none")
        assert r.returncode==0 and b"File format `definition/2` is not yet stable" in r.stderr,r
        body=r.stdout.decode().strip(); actual=[]
        while body:
            row,end=json.JSONDecoder().raw_decode(body)
            actual.append(row); body=body[end:].lstrip()
        def strip(x):
            if isinstance(x,dict): return {k:strip(v) for k,v in x.items() if k!="live_check_result"}
            if isinstance(x,list): return [strip(v) for v in x]
            return x
        assert len(actual)==len(samples)+1 and strip(actual[:-1])==samples
        assert actual[-1]["seen_registry_metrics"]=={name:2}
        return url
    print(json.dumps({"SemConv_source":PIN,"stock_readback_versions":[stock(fwd),stock(checked["plan"])],
          "record_values_written_after_rollout":[9007199254740993,2**63-1],
          "whole_batch_refusals":controls,"strict_ingress_refusals":ingress_denials,"converged_scope_still_usable_forward":True,
          "transportAdmission":False},indent=2))
