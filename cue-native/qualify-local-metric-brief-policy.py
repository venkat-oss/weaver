#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Stock discovers a real active Regorus policy; native proof replaces only it."""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import yaml

HERE=Path(__file__).resolve().parent
TOOLS,PACKAGES=(Path(p).resolve() for p in sys.argv[1:])
STOCK,CUE=TOOLS/"weaver",TOOLS/"cue"
ROLE="--cue-local-metric-brief-policy"
ASSET="metric_brief_format.rego"
RULE="naming_convention_metric_brief_period"
assert hashlib.sha256(STOCK.read_bytes()).hexdigest()=="480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert hashlib.sha256(CUE.read_bytes()).hexdigest()=="b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
rego=subprocess.check_output(["git","-C",PACKAGES,"show",
    "40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/naming_conventions/"+ASSET])
assert hashlib.sha256(rego).hexdigest()=="c3fc2444912c2dca55e7e6ea9fa5866be9f9f461fc93b37b8d128b65f8b6c1c2"
roles={r:os.getenv("WEAVER_LOCAL_BRIEF_"+r.upper()) for r in ("default","alloff")}
assert bool(roles["default"])==bool(roles["alloff"])
roles={r:Path(v).resolve(strict=True) for r,v in roles.items()} if roles["default"] else {}
if roles:
    assert len({STOCK,*roles.values()})==3

def result(r):
    return (r.returncode,r.stdout,r.stderr)
def errors(r):
    return [row["error"] for row in json.loads(r.stderr or b"[]")]
def model(text):
    return yaml.safe_load(text)

with tempfile.TemporaryDirectory(prefix="weaver-verified-local-brief-") as directory:
    root=Path(directory)
    conf=root/"empty.toml"; conf.touch()
    env={k:v for k,v in os.environ.items() if not k.startswith(("WEAVER_","CUE_"))}
    env.update(HOME=directory,NO_COLOR="1",PATH=f"{TOOLS}:{env['PATH']}",CUE_REGISTRY="none",
               CUE_CACHE_DIR=str(root/"cue-cache"),GOMAXPROCS="2",GOMEMLIMIT="320MiB")
    source=root/"source"; source.mkdir()
    manifest="file_format: definition_manifest/2.0\nschema_url: https://example.test/local-brief/1.0.0\nstability: stable\n"
    (source/"manifest.yaml").write_text(manifest)
    (source/ASSET).write_bytes(rego)
    raw=(HERE/"testdata/fixed-metric-naming-profile/model.yaml").read_text()
    assert "brief: Requests observed\n" in raw
    # Reproduce the Rust snapshot shape, not a combined seed at the end
    # of the CLI arguments: whole-vet publication presence depends on it.
    layout = (
        ("registry.cue", "registry.cue"),
        ("materialized.cue", "materialized.cue"),
        ("unavailable_group_proof.cue", None),
        ("model_input.cue", None),
        ("import_v2.cue", "import-v2.cue"),
        ("directory_check.cue", "directory-check.cue"),
        ("directory_manifest.cue", "directory-manifest.cue"),
        ("package_policy.cue", "package-policy.cue"),
        ("brief_scope.cue", "profiles/local-metric-brief.cue"),
    )
    contract = tuple(root / name for name, _ in layout)
    for name, original in layout:
        if original:
            (root / name).write_bytes((HERE / original).read_bytes())
    (root / "unavailable_group_proof.cue").write_text("package registry\n_verifiedStagedPublicGroupImports: []\n")
    helper = root / "model_input.cue"
    def run(*argv,override=None):
        return subprocess.run(argv,cwd=root,env=env if override is None else override,
                              capture_output=True,timeout=30)
    def check(bin,*options,**kw):
        return run(bin,"--quiet","--config",conf,"registry","check","--v2","-r",source,
                   "--diagnostic-format","json",*options,**kw)
    def pure(doc,man,mode):
        helper.write_text('package registry\n_directoryDefinitions: {"model.yaml": ['+
             json.dumps(doc)+']}\n_directoryManifests: ['+json.dumps(man)+']\n')
        flags=("vet","-c",*contract) if mode=="vet" else ("export",*contract,"-e","localMetricBriefFindings")
        return run(CUE,*flags)

    cases={}
    for title,text,denial in (
        ("official-deny",raw,True),
        ("allow",raw.replace("brief: Requests observed\n","brief: Requests observed.\n"),False),
        ("trailing-formatting",raw.replace("brief: Requests observed\n",'brief: " Requests observed. "\n'),False),
        ("unchanged-source-via-skip",raw,True),
    ):
        (source/"model.yaml").write_text(text)
        stock=check(STOCK)
        skipped=check(STOCK,"--skip-policies")
        assert stock.returncode==int(denial) and not stock.stdout and not skipped.stdout and skipped.returncode==0,(stock,skipped)
        se=errors(stock)
        assert se[0]=={"FailToResolveDefinition":{"UnstableFileFormat":{
                "file_format":"definition/2","provenance":str(source/"model.yaml")}}},se
        assert errors(skipped)==se[:1]
        assert len(se)==1+int(denial)
        if denial:
            assert se[1]["provenance"]==str(source)
            assert se[1]["violation"]["id"]==RULE
        r=pure(model(text),model(manifest),"vet")
        assert r.returncode==0,r
        emitted=pure(model(text),model(manifest),"export")
        assert emitted.returncode==0 and not emitted.stderr,emitted
        assert json.loads(emitted.stdout)==([{
            key:value for key,value in se[1]["violation"].items() if key!="type"
        }] if denial else [])
        for role,cli in roles.items():
            assert result(check(cli,ROLE))==result(stock),role
            if role=="default":
                assert result(check(cli))==result(stock),role
        cases[title]={"exit":stock.returncode,"warningPrecedesFinding":denial,
                      "soleRuleFired":denial,"stockSkipFindings":0}
    # Detect ambiguous order/unsupported authored shapes before any outcome.
    failures=[]
    for label,bad in (
        ("multiple findings",raw.replace("brief: Requests in progress.","brief: Requests in progress")),
        ("missing requirement level",raw.replace("    requirement_level: recommended\n","",1)),
        ("unmodeled authored declaration",raw+"events: []\n"),
        ("ignored authored field",raw.replace("    brief: Requests observed","    note: Must preserve.\n    brief: Requests observed",1)),
    ):
        for mode in ("vet","export"):
            r=pure(model(bad),model(manifest),mode)
            assert r.returncode==1 and not r.stdout and r.stderr,(label,mode,r)
        failures.append(label)
    if roles:
        (source/"model.yaml").write_text(raw)
        spy=root/"spy";spy.mkdir()
        marker=spy/"ran"
        stub=spy/"cue";stub.write_text(f"#!/bin/sh\ntouch '{marker}'\nexit 75\n");stub.chmod(0o755)
        spy_env={**env,"PATH":f"{spy}:{env['PATH']}"}
        for role,cli in roles.items():
            for opts in (("--skip-policies",),("-p",source),(("--baseline-registry"),source)):
                r=check(cli,ROLE,*opts,override=spy_env)
                assert r.returncode==1 and not r.stdout and b"refuses alternate" in r.stderr and not marker.exists(),(role,r)
            extra=source/"nested";extra.mkdir()
            r=check(cli,ROLE,override=spy_env)
            assert r.returncode==1 and not r.stdout and b"three fixed directory entries" in r.stderr and not marker.exists(),r
            extra.rmdir()
            (source/ASSET).write_bytes(rego+b"\n")
            r=check(cli,ROLE,override=spy_env)
            assert r.returncode==1 and not r.stdout and b"reviewed Rego bytes" in r.stderr and not marker.exists(),r
            (source/ASSET).write_bytes(rego)
    print(json.dumps(dict(stockOrdinaryAutoDiscovery=cases,wholeShapeRefusals=failures,
                          compiledProfiles=list(roles),defaultRoutingChanged=False),indent=2))
