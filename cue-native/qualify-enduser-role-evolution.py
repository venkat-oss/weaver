#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exact SemConv scalar-to-array witness; reads pinned Git blobs, writes scratch only."""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

REPO, SEMCONV, TOOLS = (Path(x).resolve() for x in sys.argv[1:])
CUE, STOCK = TOOLS/"cue", TOOLS/"weaver"
candidate = os.getenv("WEAVER_CLI")
if candidate:
    candidate = Path(candidate).resolve(strict=True)
    assert candidate != STOCK
VERSION = "weaver.cue/enduser-role-evolution/1"
REF = "7fe537301d17919af7d7eb65b32e9be35da2c497"
BASE = "https://opentelemetry.io/schemas/1.36.0"
HEAD = "https://opentelemetry.io/schemas/1.37.0"
OLD, NEW = "enduser.role", "user.roles"
INPUTS = {
    "prior_schema": ("schemas/1.36.0", "0cf56a66e83fc05b32ea2762308ccf798d987a20a870f614ba7ea700f8f0619f"),
    "rollout_schema": ("schemas/1.37.0", "1528c35b006b260b3f315dd1809f9adcf09f5114fa206580368f69ac2ce65613"),
    "deprecated_model": ("model/enduser/deprecated/registry-deprecated.yaml", "695a23b8f4e36160b29d24a93507bc673e2681e3a41c4cd2627abfc7d98955de"),
    "head_model": ("model/user/registry.yaml", "45f126a0916f7cefdf885eb3d3315683ebe38fc8c6a8ac34a2a27ae61d6016c5"),
}
sha = lambda data: hashlib.sha256(data).hexdigest()
assert sha(CUE.read_bytes()) == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
assert sha(STOCK.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
def original(path):
    return subprocess.check_output(["git", "-C", SEMCONV, "show", f"{REF}:{path}"], timeout=15)
inputs = {}
for key, (path, digest) in INPUTS.items():
    raw = original(path)
    assert sha(raw) == digest
    inputs[key] = raw.decode()
assert b"Apache License" in original("LICENSE")
with TemporaryDirectory(prefix="endorse-enduser-role-") as td:
    tmp = Path(td)
    con = REPO/"cue-native"
    env = {**{k:v for k,v in os.environ.items() if not k.startswith(("CUE_","WEAVER_"))},
           "HOME":td,"PATH":f"{TOOLS}:{os.environ['PATH']}","CUE_REGISTRY":"none","CUE_CACHE_DIR":str(tmp/"cue-cache"),
           "GOMAXPROCS":"2","GOMEMLIMIT":"320MiB","NO_COLOR":"1"}
    config = tmp/"empty.toml"; config.touch()

    def run(*argv):
        return subprocess.run(argv, cwd=tmp, env=env, capture_output=True, timeout=30)

    def expect(result):
        assert result.returncode == 0, result.stderr.decode()
        return json.loads(result.stdout)

    def stock_endpoint(name, source, url, key):
        directory = tmp/name; directory.mkdir()
        (directory/"manifest.yaml").write_text(f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n")
        (directory/"model.yaml").write_text(inputs[source])
        out = tmp/(name+"-result")
        cmd = run(STOCK,"--quiet","--config",config,"registry","package","--v2","--skip-policies",
                  "--diagnostic-format","json","--resolved-registry-uri","resolved.yaml","-r",directory,"-o",out)
        assert cmd.returncode == 0 and not cmd.stdout, cmd.stderr
        assert expect(run(CUE,"export",out/"manifest.yaml"))["schema_url"] == url
        wire = expect(run(CUE,"export",out/"resolved.yaml"))
        row, = (item for item in wire["attribute_catalog"] if item["key"]==key)
        return row

    baseline = stock_endpoint("scalar", "deprecated_model", BASE, OLD)
    head = stock_endpoint("array", "head_model", HEAD, NEW)
    assert (baseline["type"], baseline["examples"]) == ("string","admin")
    assert (head["type"], head["examples"]) == ("string[]",[["admin","reporting_user"]])
    verified = []
    refused = []

    def evaluate(*, record=None, source=inputs, version=VERSION, extra=None, mode="export",
                 result="roleEvolutionResult"):
        stage=tmp/"input.cue"
        facts={"roleEvolutionMapping":{"mapping_version":version,"sources":source,**(extra or {})}}
        if record is not None:
            facts["roleEvolutionRecord"]=record
        stage.write_text('package registry\nimport "encoding/json"\n'+"\n".join(
            f"{key}: json.Unmarshal({json.dumps(json.dumps(value))})" for key,value in facts.items())+"\n")
        args=(con/"registry.cue",con/"evolution-projection-seed.cue",con/"enduser-role-evolution.cue",stage)
        if mode == "vet":
            return run(CUE,"vet","-c",*args)
        return run(CUE,"export",*args,"-e",result)

    def envelope(schema, *rows):
        return {"schema_url":schema,"record_id":"fixture-record","attributes":list(rows)}

    def value(k,kind,body):
        return {"key":k,"value":{"kind":kind,"value":body}}

    def present(direction, record):
        return {"direction":direction,"value":record}

    plan=expect(evaluate(result="roleEvolutionPlan"))
    assert plan=={
       "mapping_version":VERSION,"source_ref":REF,
       "mode":"conditionally_reversible","compatibility":"transform_required",
       "from":BASE,"to":HEAD,"operation":{
           "from":{"key":OLD,"type":"string"},"to":{"key":NEW,"type":"string[]"},
           "forward":"wrap_scalar_in_singleton","reverse":"unwrap_singleton",
           "inverse_scope":"absent_or_exactly_one_string"},
       "deployment_rollback_proven":False,"source_hashes":{k:p[1] for k,p in INPUTS.items()}}
    for label, scalar in (
        ("stock-admin",baseline["examples"]), ("postrollout-singleton","reporting_user"),
        ("empty-string",""), ("unicode-control","förvaltar\x00line\n组"), ("comma-not-a-split","admin,reporting_user")
    ):
        old=envelope(BASE,value(OLD,"string",scalar))
        new=envelope(HEAD,value(NEW,"string_array",[scalar]))
        for direction,src,expected in (("forward",old,new),("reverse",new,old)):
            record=present(direction,src)
            assert evaluate(record=record,mode="vet").returncode == 0
            assert expect(evaluate(record=record)) == expected
            verified.append(f"{label}-{direction}")
    for direction,source,target in (("forward",BASE,HEAD),("reverse",HEAD,BASE)):
        r=present(direction,envelope(source))
        assert evaluate(record=r,mode="vet").returncode == 0
        assert expect(evaluate(record=r))==envelope(target)
        verified.append(f"absent-{direction}")

    fresh_multi=head["examples"][0]
    bad=[
        ("real-head-multiple",present("reverse",envelope(HEAD,value(NEW,"string_array",fresh_multi)))),
        ("repeated-roles",present("reverse",envelope(HEAD,value(NEW,"string_array",["admin","admin"])))),
        ("empty-array-is-not-absence",present("reverse",envelope(HEAD,value(NEW,"string_array",[])))),
        ("reverse-old-schema",present("reverse",envelope(BASE,value(NEW,"string_array",["admin"])))),
        ("forward-wrong-era",present("forward",envelope("https://opentelemetry.io/schemas/1.35.0",value(OLD,"string","admin")))),
        ("wrong-scalar-type",present("forward",envelope(BASE,value(OLD,"string",1)))),
        ("wrong-array-kind",present("reverse",envelope(HEAD,value(NEW,"string","admin")))),
        ("wrong-endpoint-key",present("forward",envelope(BASE,value(NEW,"string","admin")))),
        ("collision",present("forward",envelope(BASE,value(OLD,"string","admin"),value(NEW,"string_array",["reporting_user"])))),
        ("duplicate",present("forward",envelope(BASE,value(OLD,"string","admin"),value(OLD,"string","user")))),
        ("out-of-scope-field",present("forward",{**envelope(BASE),"unexpected":{} } )),
    ]
    for label,record in bad:
        for mode in ("vet","export"):
            x=evaluate(record=record,mode=mode)
            assert x.returncode != 0 and not x.stdout,(label,mode,x)
        refused.append(label)
    for key,data in inputs.items():
        fake=deepcopy(inputs); fake[key]=data+"\n"
        for mode in ("vet","export"):
            x=evaluate(source=fake,mode=mode,result="roleEvolutionPlan")
            assert x.returncode != 0 and not x.stdout,(key,mode,x)
        refused.append(f"{key}-pin-change")
    for name, kwargs in (
        ("legacy-mapping-version", {"version":"weaver.cue/evolution/1"}),
        ("unknown-map-field", {"extra":{"checkpoint":"not part of this projection"}}),
        ("unknown-source-field", {"source":{**inputs,"unexpected":"injected"}}),
    ):
        for mode in ("vet","export"):
            x=evaluate(**kwargs,mode=mode,result="roleEvolutionPlan")
            assert x.returncode != 0 and not x.stdout,(name,mode,x)
        refused.append(name)

    def diagnostic_contains(result, needle):
        # Refusal is a semantic assertion. JSON diagnostics retain the
        # unwrapped message separately from terminal-width ANSI presentation.
        decoder = json.JSONDecoder()
        text = result.stderr.decode()
        for offset, line in enumerate(text.splitlines(keepends=True)):
            if not line.startswith("["):
                continue
            prefix = sum(map(len, text.splitlines(keepends=True)[:offset]))
            try:
                report, _ = decoder.raw_decode(text, prefix)
            except json.JSONDecodeError:
                continue
            if isinstance(report, list):
                for entry in report:
                    if isinstance(entry, dict) and isinstance(entry.get("diagnostic"), dict):
                        message = entry["diagnostic"].get("message")
                        if isinstance(message, str) and needle in message:
                            return True
        return False

    if candidate:
        mapping, record_path = (tmp / filename for filename in ("mapping.json","record.json"))
        good_map={"mapping_version":VERSION,"sources":inputs}
        mapping.write_text(json.dumps(good_map))
        cli=(candidate,"--quiet","--config",config,"registry","diff","--diagnostic-format","json","--v2","--format","json",
             "--cue-pinned-role-evolution","--cue-evolution-map",mapping)
        assert expect(run(*cli)) == plan
        for direction,source,target in (("forward",BASE,HEAD),("reverse",HEAD,BASE)):
            role="förvaltar\x00line\n组"
            src=envelope(source,value(OLD,"string",role) if direction=="forward"
                         else value(NEW,"string_array",[role]))
            expected=envelope(target,value(NEW,"string_array",[role]) if direction=="forward"
                              else value(OLD,"string",role))
            record_path.write_text(json.dumps(present(direction,src)))
            assert expect(run(*cli,"--cue-evolution-record",record_path)) == expected
        # Existing metric branch still owns calls lacking the explicit selector.
        existing=tuple(arg for arg in cli if arg != "--cue-pinned-role-evolution")
        x=run(*existing)
        assert x.returncode == 1 and not x.stdout and diagnostic_contains(x, "requires --cue-file and --cue-baseline-file")
        for name, record in bad:
            record_path.write_text(json.dumps(record))
            x=run(*cli,"--cue-evolution-record",record_path)
            assert x.returncode == 1 and not x.stdout,(name,x)
        record_path.write_text('{"direction":"forward","directi\\u006fn":"reverse","value":{}}')
        x=run(*cli,"--cue-evolution-record",record_path)
        assert x.returncode==1 and not x.stdout and diagnostic_contains(x, "duplicate field"),x
        valid_record = present("forward",envelope(BASE))
        record_path.write_text(json.dumps(valid_record))
        x=run(*cli,"--output",tmp/"unused","--cue-evolution-record",record_path)
        assert x.returncode == 1 and not x.stdout and not (tmp/"unused").exists(),x
        x=run(*cli,"--cue-file",tmp/"missing-source.cue")
        assert x.returncode == 1 and not x.stdout and diagnostic_contains(x, "cannot use registry snapshots"),x
        symlink=tmp/"linked.json"
        symlink.symlink_to(record_path)
        fifo=tmp/"fifo.json"
        os.mkfifo(fifo)
        for path in (symlink, fifo):
            x=run(*cli,"--cue-evolution-record",path)
            assert x.returncode == 1 and not x.stdout,x
        for opts in (("--follow-symlinks",), ("--include-unreferenced",),
                     ("--cue-evolution-batch",tmp/"never-open.json"),
                     ("--cue-evolution-cohort",tmp/"never-open.json")):
            x=run(*cli,*opts)
            assert x.returncode == 1 and not x.stdout and diagnostic_contains(x, "cannot use registry snapshots"),x
        future=(cli[0],"--future",*cli[1:])
        x=run(*future)
        assert x.returncode == 1 and not x.stdout and diagnostic_contains(x, "future mode"),x
        for key,raw in inputs.items():
            mapping.write_text(json.dumps({**good_map,"sources":{**inputs,key:raw+"\n"}}))
            x=run(*cli,"--cue-evolution-record",tmp/"file-must-not-open.json")
            assert x.returncode == 1 and not x.stdout and diagnostic_contains(x, "sha256"),x
            assert b"file-must-not-open.json" not in x.stderr,x
        mapping.write_text(json.dumps(good_map).replace('"mapping_version":', '"mapping_version":"duplicate","mapping_version":', 1))
        x=run(*cli)
        assert x.returncode == 1 and not x.stdout and diagnostic_contains(x, "duplicate field"),x
    print(json.dumps({"source":REF,"verifiedProjections":verified,"zeroOutputRefusals":refused,
                      "stockFixtureRoles":fresh_multi,"stockMigratorClaimed":False,
                      "compiledDiffHostTested":bool(candidate),"plan":plan},indent=2))
