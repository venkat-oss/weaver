#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock bytes and the bounded standalone attribute enum tables."""
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile

if not __debug__:
    raise SystemExit("this qualifier requires Python assertions")
source = Path(__file__).resolve().parent
stock,cue,packages = (Path(os.environ[k]).resolve(strict=True) for k in ("WEAVER","CUE","WEAVER_PACKAGES"))
sha = lambda data: hashlib.sha256(data).hexdigest()
assert sha(stock.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert sha(cue.read_bytes()) == "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296"
extra = """  - key: myapp.task.urgency
    type:
      members:
        - id: low
          value: low
          stability: stable
          brief: Low urgency.
        - id: critical
          value: critical
          stability: stable
          brief: Critical urgency.
    stability: stable
    brief: Urgency of the task.
"""
with tempfile.TemporaryDirectory(prefix="weaver-multi-enum-") as tmp:
    work = Path(tmp)
    env = os.environ | dict(HOME=tmp,PATH=str(cue.parent)+os.pathsep+os.environ["PATH"],
                            CUE_REGISTRY="none",GOMAXPROCS="2",GOMEMLIMIT="320MiB",NO_COLOR="1")
    def run(*args, **kwargs):
        return subprocess.run(args,cwd=work,env=env,capture_output=True,timeout=45,**kwargs)
    def ok(*args, **kwargs):
        result=run(*args,**kwargs)
        assert result.returncode == 0,result
        return result.stdout
    pin="40f160908195fe8042daeaddfdc6e7e2036aa986"
    ok("tar","-xf","-",input=ok("git","-C",packages,"archive",pin,"templates/docs/markdown"))
    fixture=work/"templates/docs/markdown/tests/attributes"
    original=(fixture/"registry/model.yaml").read_text()
    heading,body=original.split("attributes:\n",1)
    canonical=[source/f for f in ("registry.cue","import-v2.cue","directory-check.cue","directory-manifest.cue")]
    native=[source/f for f in ("materialized.cue","metric-markdown.cue","registry-markdown.cue",
        "markdown-links.cue","otel-span-markdown.cue","otel-entity-markdown.cue","otel-attribute-pages.cue")]
    def inputs(label, text):
        directory=work/label
        directory.mkdir()
        raw=directory/"model.yaml"
        raw.write_text(text)
        model=work/(label+".cue")
        ok(cue,"import","-p","registry","-l","_directoryDefinitions:","-l",'"model.yaml":',
           "--list",raw,"-o",model)
        ok(cue,"vet","-c",*canonical,model)
        out=work/(label+"-stock")
        ok(stock,"--quiet","registry","generate","--v2","--skip-policies","-r",directory,
           "--params",fixture/"params.yaml","--templates",work/"templates","docs/markdown",out)
        return model,out
    def project(model,*overlay,expression="otelAttributePages"):
        return run(cue,"export",*canonical,*native,model,*overlay,"-e",expression)
    expected={}
    single=body.split("  - key: myapp.task.state\n",1)
    zero=heading+"attributes:\n"+single[0]+"  - key: myapp.task.retries\n"+single[1].split(
        "  - key: myapp.task.retries\n",1)[1]
    def more(count, *, reverse=False):
        items = [extra.replace("myapp.task.urgency",f"myapp.task.enum{i:02d}",1) for i in range(count)]
        return original+"".join(reversed(items) if reverse else items)

    for label,text, count, page_hash in (
        ("zero",zero,0,None),
        ("original",original,1,"7dacf973c79fe5e251c6550750a97618f5fb8c0129a382f3e531c3e83944e8c9"),
        ("two",original+extra,2,"b465e3bf79b6939135fa81748405b7ee0d6b2cc05a3fa1e2f4c38a4f501c67e4"),
        ("reordered",heading+"attributes:\n"+extra+body,2,"b465e3bf79b6939135fa81748405b7ee0d6b2cc05a3fa1e2f4c38a4f501c67e4"),
        ("many",more(11),12,None),
        ("many-reversed",more(11,reverse=True),12,None),
        ("bound",more(63),64,None),
    ):
        model,observed=inputs(label,text)
        result=project(model)
        assert result.returncode == 0 and not result.stderr,result
        value=json.loads(result.stdout)
        assert set(value)=={"index","namespaces"} and set(value["namespaces"])=={"myapp"}
        docs={"README.md":value["index"].encode(),"myapp/README.md":value["namespaces"]["myapp"]["readme"].encode()}
        assert docs=={p.relative_to(observed).as_posix():p.read_bytes() for p in observed.rglob("*.md")}
        page=docs["myapp/README.md"]
        assert not page_hash or sha(page)==page_hash
        anchors=re.findall(br'id="([a-z0-9-]+-values)"',page)
        assert len(anchors)==count and anchors==sorted(set(anchors)), (label,anchors)
        if count >= 2:
            assert page.index(b"| `critical` | Critical urgency.") < page.index(b"| `low` | Low urgency.")
        assert b'id="myapp-task-error-type-values"' not in page
        print(f"{label}: {count} tables, whole {len(page)}-byte README {sha(page)}, plus unchanged index")
        expected[label]=docs
    assert expected["many"]==expected["many-reversed"]

    for label,text,marker in (
        ("count-over",more(64),b"enum table count exceeds 64"),
        # Stock still emits; each accent takes two UTF-8 bytes, so a
        # character-count budget would incorrectly admit this document.
        ("bytes-over",original+extra.replace("Low urgency.", "é"*132000+".",1),b"enum tables exceed 256 KiB"),
        ("anchor-collision",original+extra+"""  - key: myapp.task.urgency.values
    type: string
    stability: stable
    brief: Possible values.
""",b"anchors collide"),
    ):
        model,observed=inputs(label,text)
        data=(observed/"myapp/README.md").read_bytes()
        if label=="anchor-collision":
            assert data.count(b'id="myapp-task-urgency-values"')==2
        if label=="bytes-over":
            assert len(data)>262144 and len(data.decode())<262144
        result=project(model)
        assert result.returncode!=0 and not result.stdout and marker in result.stderr,result
        print(f"{label}: stock emits a page, native refuses with zero payload")
    mixed=work/"mixed.cue"
    mixed.write_text('package registry\n_otelMixedMode: true\nprobe: (#OtelAttributeNamespacePage & {namespace: {id: "myapp"}}).readme\n')
    result=project(work/"two.cue",mixed,expression="probe")
    assert result.returncode != 0 and not result.stdout and b"multiple OTel attribute enum tables are unqualified" in result.stderr,result
    print("mixed projection: previous limit untouched")
    binary=os.environ.get("WEAVER_CLI")
    if binary:
        binary=Path(binary).resolve(strict=True)
        assert not stock.samefile(binary)
        dest=work/"native"
        def materialize(label):
            # The external CUE route receives only canonical authored data,
            # not copies of any installed CUE contracts.
            value = json.loads(ok(cue,"export",*canonical,work/(label+".cue"),"-e","registry"))
            match = work/(label+"-host.cue")
            match.write_text("package registry\nregistry: "+json.dumps(value)+"\n")
            return match
        def gen(model,output,*opts):
            return run(binary,"--quiet","registry","generate","--v2","--skip-policies",
                "--cue-file",model,"--diagnostic-format","json",*opts,"cue-otel-attribute-markdown",output)
        model=materialize("many")
        result=gen(model,dest)
        assert result.returncode==0 and not result.stdout,result
        def inventory():
            return {p.relative_to(dest).as_posix():(p.read_bytes(),p.stat().st_ino,p.stat().st_mtime_ns)
                    for p in dest.rglob("*.md")}
        before=inventory()
        assert {k:v[0] for k,v in before.items()}==expected["many"]
        result=gen(model,dest)
        assert result.returncode!=0 and not result.stdout and inventory()==before,result
        for label in ("count-over","bytes-over","anchor-collision"):
            out=work/("must-not-create-"+label)/"out"
            result=gen(materialize(label),out)
            assert result.returncode!=0 and not result.stdout and not out.parent.exists(),result
            assert inventory()==before
        protected=work/"must-not-create-option-config"
        result=gen(model,protected,"--templates",work/"templates")
        assert result.returncode!=0 and not result.stdout and not protected.exists() and inventory()==before,result
        print("candidate: 12-table tree exact, occupied tree unchanged, no effects on invalid inputs")
