#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock and standalone typed OTel Span snippets for two authored retirement reasons."""
from pathlib import Path
import hashlib
import os
import re
import json
import subprocess
import tempfile

M = Path(__file__).resolve().parent
stock, cue, packages = (Path(os.environ[k]).resolve(strict=True)
                        for k in ("WEAVER", "CUE", "WEAVER_PACKAGES"))
native = os.environ.get("WEAVER_SPAN_SNIPPET_CLI")
sha = lambda v: hashlib.sha256(v).hexdigest()
assert sha(stock.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert sha(cue.read_bytes()) == "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296"
artifact = "c0920047c575d91b8bf68d152d130f865d1ab280146ba602003caa301601d0ce"
active, legacy = "myapp.request", "myapp.legacy.request"
target = "cue-otel-span-markdown"
renderers = [M/(name+".cue") for name in (
    "registry","materialized","metric-markdown","registry-markdown",
    "markdown-links","otel-span-markdown","otel-span-snippets")]


def marker(id):
    return (f'<!-- weaver .registry.spans[] | select(.type == "{id}") -->\n'
            '<!-- endweaver -->\n').encode()


def snapshot(path):
    return {p.relative_to(path): (p.lstat().st_ino, p.lstat().st_mtime_ns, p.read_bytes())
            for p in path.iterdir()}


with tempfile.TemporaryDirectory(prefix="weaver-obsoleted-span-") as tmp:
    t = Path(tmp)
    env = os.environ | dict(HOME=tmp, GOMAXPROCS="2", GOMEMLIMIT="500MiB",
                            CUE_REGISTRY="none", LC_ALL="C",
                            PATH=str(cue.parent)+os.pathsep+os.environ["PATH"])
    pack = subprocess.check_output(["git","-C",packages,"archive",
        "40f160908195fe8042daeaddfdc6e7e2036aa986","templates/docs/markdown"], timeout=20)
    subprocess.run(["tar","-xf","-","-C",tmp],input=pack,check=True)
    fixture = t/"templates/docs/markdown/tests/snippets"

    def cmd(*args):
        return subprocess.run(args,cwd=t,env=env,capture_output=True,timeout=100)

    def ok(*args):
        out = cmd(*args)
        assert out.returncode == 0, out
        return out.stdout

    def source(label, text):
        folder = t/label
        folder.mkdir()
        (folder/"model.yaml").write_text(text)
        return folder

    def stock_render(stream, label, ids):
        out = t/label
        out.mkdir()
        for id in ids:
            (out/f"{id}.md").write_bytes(marker(id))
        ok(stock,"--quiet","registry","update-markdown","--v2","-r",stream,
           "--params",fixture/"params.yaml","--templates",t/"templates",
           "--target","docs/markdown",out)
        return {id:(out/f"{id}.md").read_bytes() for id in ids}

    def canonical(stream):
        data = stream.with_suffix(".json")
        data.write_bytes(ok(cue,"export",M/"registry.cue",M/"import-v2.cue",
                            stream/"model.yaml","-l","source:","-e","registry"))
        rule = stream.with_suffix(".cue")
        ok(cue,"import","-p","registry","-l","registry:",data,"-o",rule)
        ok(cue,"vet","-c",M/"registry.cue",rule)
        return rule

    def export(rule, field):
        return cmd(cue,"export",*renderers,rule,"-e",field)

    locked = (fixture/"registry/model.yaml").read_text()
    authored = stock_render(fixture/"registry","authentic",(legacy,))[legacy]
    assert sha(authored) == artifact and b"**Obsoleted:**" in authored and b"**Renamed:**" in authored
    # The unselected active span's enum is not supported by the standalone
    # CUE table. Scope the active span separately; do not modify legacy data.
    cut = re.search(r"(?m)^      - ref: myapp\.request\.method\n",locked[locked.index("\nspans:"):])
    assert cut is not None
    begin=locked.index("\nspans:")+cut.start()
    end=locked.index("  - type: myapp.legacy.request\n")
    bounded=locked[:begin]+locked[end:].split("\nmetrics:")[0]+"\n"
    src=source("bounded",bounded)
    stock_docs=stock_render(src,"stock",(active,legacy))
    assert stock_docs[legacy]==authored
    model=canonical(src)
    result=export(model,"otelSpanSnippets")
    assert result.returncode==0, result
    buf=json.loads(result.stdout)
    assert set(buf)=={active,legacy}
    for id, expected in stock_docs.items():
        assert marker(id).replace(b"<!-- endweaver -->",buf[id].encode()+b"<!-- endweaver -->")==expected
    print(f"Exact pinned authored obsolete span snippet: {len(authored)} bytes SHA256 {artifact}; active companion also byte-equal.")
    # The old page projection intentionally retains its previous typed refusal.
    refused=export(model,"otelSpanBodies")
    assert refused.returncode!=0 and not refused.stdout and b"unsupported OTel span Markdown field deprecated" in refused.stderr
    wider=source("whole",locked)
    wide_model=canonical(wider)
    unclassified=source("uncategorized",bounded.replace("reason: obsoleted","reason: uncategorized",1))
    unclassified_docs=stock_render(unclassified,"stock-uncategorized",(active,legacy))
    alternative=unclassified_docs[legacy]
    assert len(alternative)==1439 and sha(alternative)=="2acc194b4f8c77463348cc574a4fb54ac7e92518240b4b8e35db29a5789d0ab8"
    assert alternative==authored.replace(b"**Obsoleted:**",b"**Uncategorized:**")
    assert unclassified_docs[active]==stock_docs[active]
    unclassified_model=canonical(unclassified)
    result=export(unclassified_model,"otelSpanSnippets")
    assert result.returncode==0, result
    projected=json.loads(result.stdout)
    assert set(projected)==set(unclassified_docs)
    for id, expected in unclassified_docs.items():
        assert marker(id).replace(b"<!-- endweaver -->",projected[id].encode()+b"<!-- endweaver -->")==expected
    print(f"Exact pinned uncategorized span snippet: {len(alternative)} bytes SHA256 {sha(alternative)}; active companion unchanged.")
    weird=source("renamed",bounded.replace("reason: obsoleted","reason: renamed\n      renamed_to: myapp.request",1))
    assert b"**Renamed:** Use " in stock_render(weird,"stock-renamed",(legacy,))[legacy]
    weird_model=canonical(weird)
    attr = source("obsoleted-attribute", bounded.replace(
        "reason: renamed\n      renamed_to: myapp.session.id",
        "reason: obsoleted", 1))
    attr_bytes=stock_render(attr,"stock-obsoleted-attribute",(legacy,))[legacy]
    assert b"**Obsoleted:** Renamed to " in attr_bytes
    attr_model=canonical(attr)
    for rule in (wide_model,weird_model,attr_model):
        refused=export(rule,"otelSpanSnippets")
        assert refused.returncode!=0 and not refused.stdout, refused
    print("Stock-positive whole fixture enum and both adjacent deprecation reasons refuse before a CUE plan.")

    if native:
        n=Path(native).resolve(strict=True)
        docs=t/"native"
        docs.mkdir()
        def run(rule=model, *flags):
            return cmd(n,"--quiet","registry","update-markdown","--v2","--diagnostic-format","json",
                       "--target",target,"--cue-file",rule,*flags,docs)
        for id in (active,legacy):
            (docs/f"{id}.md").write_bytes(marker(id))
        before=snapshot(docs)
        stale=run(model,"--dry-run")
        assert stale.returncode!=0 and b"differences in dry-run" in stale.stderr and snapshot(docs)==before, stale
        wrote=run()
        assert wrote.returncode==0, wrote
        assert {p.name:p.read_bytes() for p in docs.iterdir()}=={f"{id}.md":v for id,v in stock_docs.items()}
        fresh=snapshot(docs)
        assert run(model,"--dry-run").returncode==0 and run().returncode==0 and snapshot(docs)==fresh
        stale=run(unclassified_model,"--dry-run")
        assert stale.returncode!=0 and b"differences in dry-run" in stale.stderr and snapshot(docs)==fresh, stale
        wrote=run(unclassified_model)
        assert wrote.returncode==0, wrote
        assert {p.name:p.read_bytes() for p in docs.iterdir()}=={f"{id}.md":v for id,v in unclassified_docs.items()}
        fresh=snapshot(docs)
        assert run(unclassified_model,"--dry-run").returncode==0 and snapshot(docs)==fresh
        (docs/f"{active}.md").write_bytes(marker(active))
        late=docs/"zz-unknown.md"
        late.write_bytes(marker("myapp.unknown"))
        saved=snapshot(docs)
        assert run(unclassified_model).returncode!=0 and snapshot(docs)==saved
        late.unlink()
        saved=snapshot(docs)
        for rule in (wide_model,weird_model,attr_model):
            assert run(rule).returncode!=0 and snapshot(docs)==saved
        outside=t/"outside.md"
        outside.write_bytes(marker(legacy))
        late.symlink_to(outside)
        saved=snapshot(docs)
        assert run(unclassified_model).returncode!=0 and snapshot(docs)==saved and outside.read_bytes()==marker(legacy)
        print("Compiled stock parity, stale/fresh, late refusal, and preexisting destination unchanged controls passed.")
