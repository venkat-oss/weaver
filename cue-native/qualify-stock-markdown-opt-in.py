#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock and typed scoped Markdown diff comparison; actual host optional."""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE=Path(__file__).resolve().parent
TOOLS=Path(sys.argv[1]).resolve()
STOCK,CUE=TOOLS/"weaver",TOOLS/"cue"
assert hashlib.sha256(STOCK.read_bytes()).hexdigest()=="480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert hashlib.sha256(CUE.read_bytes()).hexdigest()=="602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296"
roles={role:os.getenv("WEAVER_STOCK_MARKDOWN_"+role.upper()) for role in ("default","alloff")}
assert bool(roles["default"])==bool(roles["alloff"])
roles={r:Path(p).resolve(strict=True) for r,p in roles.items()} if roles["default"] else {}
if roles:
    assert len({STOCK,*roles.values()})==3

with tempfile.TemporaryDirectory(prefix="weaver-typed-stock-markdown-") as work:
    root=Path(work)
    env={k:v for k,v in os.environ.items() if not k.startswith(("WEAVER_","CUE_"))}
    env.update(HOME=work,PATH=f"{TOOLS}:{env['PATH']}",TERM="dumb",NO_COLOR="1",CUE_REGISTRY="none",
               CUE_CACHE_DIR=str(root/"cue-cache"),GOMAXPROCS="2",GOMEMLIMIT="320MiB")
    config=root/"blank.toml";config.touch()
    fixture=HERE/"testdata/diff"
    base,head=fixture/"base",fixture/"head"
    opt="--cue-stock-markdown"
    files=(HERE/"diff-markdown.cue",HERE/"diff-stock-markdown-scope.cue")
    def run(binary,h,b,*tail,fmt="markdown",cwd=root,cfg=config,v2=True,environment=env):
        return subprocess.run([binary,"--quiet","--config",cfg,"registry","diff",
                               f"--v2={str(v2).lower()}","-r",h,"--baseline-registry",b,
                               "--diagnostic-format","json","--format",fmt,*tail],
                              cwd=cwd,env=environment,capture_output=True,timeout=25)
    def raw(r):
        return (r.returncode,r.stdout,r.stderr)
    def text(h,b):
        r=run(STOCK,h,b)
        assert r.returncode==0 and r.stdout and not r.stderr,r
        return r.stdout
    def ctx(h,b):
        r=run(STOCK,h,b,fmt="json")
        assert r.returncode==0 and not r.stderr,r
        return json.loads(r.stdout)
    def pure(value,mode):
        inp=root/"context.cue"
        inp.write_text("package registry\ndiffJSON: "+json.dumps(value,ensure_ascii=False)+"\n")
        args=("vet","-c",*files,inp) if mode=="vet" else (
            "export",*files,inp,"-e","diffMarkdownScopedStock","--out","text")
        return subprocess.run((CUE,*args),cwd=root,env=env,capture_output=True,timeout=20)

    unicode=root/"unicode";unicode.mkdir()
    (unicode/"manifest.yaml").write_bytes((head/"manifest.yaml").read_bytes())
    (unicode/"model.yaml").write_text("file_format: definition/2\nmetrics:\n"+"".join(
        "  - {name: "+json.dumps(key,ensure_ascii=False)+", brief: Example., instrument: counter,"
        " unit: '1', stability: stable}\n" for key in ("demo.İ","demo.ia","demo.i","demo.É","demo.é")))

    needle="      renamed_to: demo.new\n"
    sources={"empty":(base,base),"mixed":(head,base),"unicode":(unicode,base)}
    for name,note in (("explicit-empty",'""'),("authored",'"Authored note."')):
        dst=root/name
        shutil.copytree(head,dst)
        model=dst/"model.yaml"; source=model.read_text()
        assert source.count(needle)==1
        model.write_text(source.replace(needle,needle+f"      note: {note}\n"))
        sources[name]=(dst,base)
    compiled_cases=[]
    for label,(h,b) in sources.items():
        expected=text(h,b)
        value=ctx(h,b)
        assert pure(value,"vet").returncode==0
        assert raw(pure(value,"export"))==(0,expected,b""),label
        if label=="unicode":
            assert expected.decode().split("### Added\n")[-1].splitlines()[:5]==[
                "- demo.i","- demo.ia","- demo.É","- demo.é","- demo.İ"]
        if label=="explicit-empty":
            assert b" (Note: )" in expected
        if label=="authored":
            assert b" (Note: Authored note.)" in expected
        for role,binary in roles.items():
            assert raw(run(binary,h,b,opt))==(0,expected,b""),(role,label)
            compiled_cases.append(role+":"+label)

    rendered=text(head,base)
    value=ctx(head,base)
    for note_case in ("null","omitted"):
        x=deepcopy(value)
        rename,=(row for row in x["changes"]["metrics"] if row["type"]=="renamed")
        if note_case=="null":
            rename["note"]=None
        else:
            rename.pop("note")
        assert raw(pure(x,"export"))==(0,rendered,b""),note_case

    groups=root/"groups";shutil.copytree(base,groups)
    (groups/"manifest.yaml").write_bytes((head/"manifest.yaml").read_bytes())
    with (groups/"model.yaml").open("a") as model:
        model.write("attribute_groups:\n  - id: lab.added\n    visibility: public\n"
                    "    brief: Added group.\n    stability: stable\n    attributes:\n      - ref: demo.id\n")
    group_stock=text(groups,base)
    assert b"lab.added" not in group_stock
    group=ctx(groups,base)
    assert group["changes"]["attribute_groups"]
    negatives={"real-stock-hidden-group":group}
    for label,modify in (
        ("updated-row",lambda x:x["changes"]["metrics"].append({"type":"updated"})),
        ("unknown-category",lambda x:x["changes"].update(new_category=[])),
        ("extra-row-content",lambda x:x["changes"]["metrics"][0].update(extra="cannot hide")),
        ("missing-rendered-note",lambda x:x["changes"]["metrics"].append(dict(type="obsoleted",name="demo.old"))),
    ):
        bad=deepcopy(value)
        modify(bad)
        negatives[label]=bad
    scope_paths={
        "real-stock-hidden-group":b"changes.attribute_groups.0",
        "updated-row":b"changes.metrics.2",
        "unknown-category":b"changes.new_category",
        "extra-row-content":b"changes.metrics.0",
        "missing-rendered-note":b"changes.metrics.2.note",
    }
    for label,bad in negatives.items():
        for mode in ("vet","export"):
            result=pure(bad,mode)
            assert result.returncode==1 and not result.stdout and result.stderr,(label,mode,result)
            if mode=="export":
                assert scope_paths[label] in result.stderr.splitlines()[0],(label,result)
                assert b'not found' not in result.stderr,(label,result)

    # Stock custom legacy template with a real generator filter boundary.
    custom=root/"override"
    target=custom/"markdown";target.mkdir(parents=True)
    (target/"weaver.yaml").write_text("templates:\n  - template: override.md.j2\n    filter: .\n    application_mode: single\n")
    (target/"override.md.j2").write_text("custom={{ctx.head.semconv_version}}\n")
    stock_custom=run(STOCK,head,base,"--templates",custom)
    assert raw(stock_custom)==(0,b"custom=1.1.0\n",b"")

    if roles:
        for role,binary in roles.items():
            refused=run(binary,groups,base,opt)
            assert refused.returncode==1 and not refused.stdout,(role,refused)
            diagnostic,=json.loads(refused.stderr)
            message=diagnostic["diagnostic"]["message"]
            assert message.startswith("CUE registry: Scoped stock Markdown refused: "), (role,diagnostic)
            assert "changes.attribute_groups.0" in message and "\n" not in message,(role,diagnostic)
            assert len(message)<=len("CUE registry: Scoped stock Markdown refused: ")+512,(role,diagnostic)
            # These refusals are pre-dispatch: a missing input should not even
            # appear in the structured diagnostic.
            missing=root/"source-must-not-open"
            occupied=root/f"protected-{role}";occupied.mkdir()
            marker=occupied/"diff.md";marker.write_bytes(b"keep")
            mtime=marker.stat().st_mtime_ns
            for tail in (("--output",occupied),("--output",root/"new-destination"),("--templates",custom)):
                rejected=run(binary,missing,base,opt,*tail)
                assert rejected.returncode==1 and not rejected.stdout and b"source-must-not-open" not in rejected.stderr,rejected
            # CLI conflicts stop in Clap, before the scoped host is even
            # called. Separately exercise the host gate through TOML, where
            # there is no parser-level argument collision to hide its logic.
            mapping=root/f"mapping-do-not-open-{role}.json"
            os.mkfifo(mapping)
            rejected=run(binary,missing,base,opt,"--cue-evolution-map",mapping)
            assert rejected.returncode==2 and not rejected.stdout,rejected
            assert b"'--registry <REGISTRY>' cannot be used with '--cue-evolution-map <CUE_EVOLUTION_MAP>'" in rejected.stderr,rejected
            assert b"source-must-not-open" not in rejected.stderr and b"mapping-do-not-open" not in rejected.stderr,rejected
            alt_cfg=root/f"evolution-{role}.toml"
            alt_cfg.write_text(f'[diff]\ncue_evolution_map = {json.dumps(str(mapping))}\n')
            rejected=run(binary,missing,base,opt,cfg=alt_cfg)
            assert rejected.returncode==1 and not rejected.stdout,rejected
            assert b"no alternate resolution or output path" in rejected.stderr,rejected
            assert b"source-must-not-open" not in rejected.stderr and b"mapping-do-not-open" not in rejected.stderr,rejected
            assert marker.read_bytes()==b"keep" and marker.stat().st_mtime_ns==mtime and not (root/"new-destination").exists()
            cfg=root/"configured.toml"
            cfg.write_text(f'[diff]\ntemplates = {json.dumps(str(custom))}\n')
            rejected=run(binary,missing,base,opt,cfg=cfg)
            assert rejected.returncode==1 and not rejected.stdout and b"template overrides" in rejected.stderr,rejected
            ambient=root/f"ambient-{role}"
            (ambient/"diff_templates").mkdir(parents=True)
            (ambient/"diff_templates"/"markdown").symlink_to(root/"nonexistent-target")
            rejected=run(binary,missing,base,opt,cwd=ambient)
            assert rejected.returncode==1 and not rejected.stdout and b"ambient template overrides" in rejected.stderr,rejected
            no_cue=root/"no-cue";no_cue.mkdir(exist_ok=True)
            rejected=run(binary,head,base,opt,environment={**env,"PATH":str(no_cue)})
            assert rejected.returncode==1 and not rejected.stdout and b"could not run CUE Markdown renderer" in rejected.stderr,rejected
            # The unselected default stays independent of CUE availability.
            if role=="default":
                assert raw(run(binary,head,base,"--templates",custom))==raw(stock_custom)
                assert raw(run(binary,*sources["authored"],environment={**env,"PATH":str(no_cue)}))==(
                    0,text(*sources["authored"]),b"")
            else:
                rejected=run(binary,head,base,"--templates",custom)
                assert rejected.returncode==1 and not rejected.stdout and b"Jinja templates are unavailable" in rejected.stderr,rejected
    print(json.dumps(dict(stockMarkdownCases=list(sources),renameFallbackCases=["null","omitted"],
        refusedWithoutPayload=list(negatives),stockCustomRemainsSeparate=True,
        compiledProfiles=list(roles),compiledCases=compiled_cases,defaultRoutingChanged=False),indent=2))
