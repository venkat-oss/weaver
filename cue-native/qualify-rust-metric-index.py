#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock, typed projection, and optional exact compiled-role checks."""
from pathlib import Path
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile

source = Path(sys.argv[1]).resolve(strict=True)
contracts = Path(__file__).resolve().parent
semconv, stock, cue = (Path(os.environ[k]).resolve(strict=True)
                       for k in ("WEAVER_SEMCONV_V140", "WEAVER", "CUE"))
sha = lambda b: hashlib.sha256(b).hexdigest()
assert sha(stock.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert sha(cue.read_bytes()) == "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296"
fixture = "7fe537301d17919af7d7eb65b32e9be35da2c497"
upstream = "6a5ce735150a86a37f10a0bcb8d96eff82cfed7b"
template = "crates/weaver_codegen_test/templates/registry"
location = "metrics/mod.rs"
target = "cue-local-rust-metric-index"
receipt_spec = os.environ.get("WEAVER_METRIC_INDEX_BUILD_RECEIPT")
roles = {}
receipt = None
def file_digest(p):
    with p.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()

def git(*args):
    return subprocess.check_output(["git","-C",source,*args], timeout=20).decode().strip()

def bind_role(path, digest):
    assert path.is_absolute() and path.resolve(strict=True) == path
    st = path.lstat()
    assert stat.S_ISREG(st.st_mode) and os.access(path, os.X_OK)
    with path.open("rb") as f:
        assert f.read(4) == b"\x7fELF"
    assert file_digest(path) == digest
    return st.st_dev, st.st_ino

if receipt_spec:
    assert sys.platform == "linux"
    receipt_path = Path(receipt_spec)
    assert receipt_path.is_absolute() and receipt_path.resolve(strict=True) == receipt_path
    receipt = json.loads(receipt_path.read_bytes())
    assert receipt["source"] == git("rev-parse","HEAD")
    assert receipt["tree"] == git("rev-parse","HEAD^{tree}") and not git("status","--porcelain")
    assert contracts == source/"cue-native"
    assert set(receipt["artifactSha256"]) == {"default","alloff"}
    assert len(set(receipt["artifactSha256"].values())) == 2
    roles = {role: receipt_path.parent/role for role in ("default","alloff")}
    assert len({bind_role(path,receipt["artifactSha256"][role]) for role,path in roles.items()}) == 2


with tempfile.TemporaryDirectory(prefix="weaver-fixed-metric-index-") as tmp:
    work = Path(tmp)
    env = os.environ | dict(HOME=tmp, CUE=str(cue), CUE_REGISTRY="none",
                            GOMAXPROCS="2", GOMEMLIMIT="320MiB", LC_ALL="C", NO_COLOR="1",
                            PATH=str(cue.parent)+os.pathsep+os.environ["PATH"])
    tar = subprocess.check_output(["git", "-C", source, "archive", upstream, template], timeout=20)
    subprocess.run(["tar","-xf","-","-C",work],input=tar,check=True)
    rows = {}
    for name in ("process","system"):
        raw = subprocess.check_output(["git","-C",semconv,"show",f"{fixture}:model/{name}/metrics.yaml"], timeout=15).decode()
        row, = re.findall(rf"(?ms)^  - id: metric[.]{name}[.]uptime\n.*?(?=^  - id: |\Z)",raw)
        # The stock index consumes none of these external entity references.
        row, marker, _ = row.partition("    entity_associations:\n")
        assert marker
        rows[name] = "groups:\n"+row.rstrip()+"\n"

    def run(*argv):
        return subprocess.run(argv,cwd=work,env=env,capture_output=True,timeout=30)

    def ok(*argv):
        got=run(*argv)
        assert got.returncode == 0, got
        return got.stdout

    def inputs(label,data):
        root = work/label
        root.mkdir()
        for name,value in data.items():
            (root/f"{name}.yaml").write_text(value)
        return root

    def generate(root,label,metrics=True):
        out=work/(label+"-stock")
        ok(stock,"--quiet","registry","generate","--skip-policies","-r",root,"--templates",
           work/template,"-D","attributes=false","-D",f"metrics={str(metrics).lower()}","rust",out)
        return out/location

    def snapshot(root, label, witness=True):
        model=work/(label+".cue")
        flags=["--with-sources"] if witness else []
        model.write_bytes(ok("sh",source/"cue-native/import-mixed.sh",*flags,*sorted(root.glob("*.yaml"))))
        return model

    def invoke(action,model):
        args=(cue,action,source/"cue-native/registry.cue",contracts/"rust-metric-index.cue",model)
        return run(*args,*(("-c",) if action=="vet" else ("-e","rustMetricIndexPlan")))

    def check(model):
        guarded=invoke("vet",model)
        assert guarded.returncode==0, guarded
        typed=invoke("export",model)
        assert typed.returncode==0 and not typed.stderr, typed
        p=json.loads(typed.stdout)
        assert set(p)=={"version","files"} and p["version"]=="weaver.generator.rust-metric-index/v1"
        item,=p["files"]
        assert set(item)=={"path","contents"} and item["path"]==location
        return item["contents"].encode()

    def write_once(save, payload):
        # The experiment has no host route. This fixed-path consumer is a
        # proof adapter, not a claim about the product writer.
        with save.open("xb") as handle:
            handle.write(payload)

    def deny(model):
        got=invoke("export",model)
        assert got.returncode!=0 and not got.stdout and got.stderr, got

    def native_run(binary, model, out, *tail, prefix=(), include_flags=True, cwd=work):
        flags=("--v2","--skip-policies") if include_flags else ()
        return subprocess.run((binary,"--quiet",*prefix,"registry","generate",*flags,
            "--diagnostic-format","json","--cue-file",model,*tail,target,out),
            cwd=cwd,env=env,capture_output=True,timeout=30)

    def inventory(root):
        return {f.relative_to(root):(f.lstat().st_ino,f.lstat().st_mtime_ns,
                    f.lstat().st_mode,f.read_bytes() if f.is_file() else None)
                for f in [root,*root.rglob("*")]}

    for label,data in (("one",{"system":rows["system"]}),("two",rows)):
        root=inputs(label,data)
        stock_path=generate(root,label)
        observed=stock_path.read_bytes()
        model=snapshot(root,label)
        native=check(model)
        assert native==observed
        if label=="two":
            assert sha(native)=="d932850547099c4ab95b510b983b9f94bfccd64a451149da784b2d285f706144"
            assert native.index(b"pub mod process") < native.index(b"pub mod system")
        print(f"{label}: stock/native {location} exact {len(native)} bytes {sha(native)}")
        for role,binary in roles.items():
            out=work/f"{label}-native-{role}"
            got=native_run(binary,model,out)
            assert got.returncode == 0 and not got.stdout and not got.stderr, got
            assert {f.relative_to(out).as_posix() for f in out.rglob("*")} == {"metrics",location}
            assert (out/location).read_bytes()==observed
            assert stat.S_IMODE(out.stat().st_mode)==stat.S_IMODE((out/"metrics").stat().st_mode)==0o700
            before=inventory(out)
            refused=native_run(binary,model,out)
            assert refused.returncode==1 and not refused.stdout and b"already exists" in refused.stderr, refused
            assert inventory(out)==before
            print(f"{role} {label}: actual stock-equal bytes and occupied tree unchanged")

    assert not generate(root,"off",metrics=False).exists()
    alternate=dict(rows,process=rows["process"].replace("id: metric.process.uptime","id: metric.alternate.uptime"))
    alt=inputs("different-group-id",alternate)
    assert b"pub mod alternate" in generate(alt,"different-group-id").read_bytes()
    alt_model=snapshot(alt,"different-group-id")
    deny(alt_model)
    filtered=dict(rows,process=rows["process"].replace("metric_value_type: double","metric_value_type: double\n        exclude: true"))
    excluded=inputs("excluded",filtered)
    excluded_content=generate(excluded,"excluded").read_bytes()
    assert b"pub mod process" not in excluded_content and b"pub mod system" in excluded_content
    excluded_model=snapshot(excluded,"excluded")
    deny(excluded_model)
    missing_witness=snapshot(root,"missing-witness",False)
    deny(missing_witness)
    forged=work/"forged.cue"
    head,tail=model.read_text().split("mixedInputSources:",1)
    assert '"metric.process.uptime"' not in head and 'metric.process.uptime' in tail
    forged.write_text(head+"mixedInputSources:"+tail.replace("metric.process.uptime","metric.another.uptime",1))
    deny(forged)
    print("Different group ID, excluded metric, missing and forged source witnesses refuse before plan.")
    dest=work/"native"; dest.mkdir()
    save=dest/"mod.rs"
    assert not save.exists()
    write_once(save,native)
    before=(save.stat().st_ino,save.stat().st_mtime_ns,save.read_bytes())
    try:
        write_once(save,b"not authorized")
    except FileExistsError:
        pass
    else:
        raise AssertionError("proof adapter overwrote occupied path")
    assert (save.stat().st_ino,save.stat().st_mtime_ns,save.read_bytes())==before
    print("Fixed proof write matches stock and refuses to replace occupied output.")

    wrong_path=work/"wrong-path.cue"
    wrong_path.write_text("package registry\nrustMetricIndexPlan: files: [{path: \"metrics/extra.rs\"}]\n")
    config=work/"configured.toml"
    config.write_text('[template]\njq_modules = ["not-run.jq"]\n')
    ambient=work/"ambient"
    ambient.mkdir()
    (ambient/".weaver.toml").write_bytes(config.read_bytes())
    absent=work/"source-must-not-be-read.cue"
    for role,binary in roles.items():
        refused=work/f"{role}-must-not-create"
        for mutation in (alt_model,excluded_model,missing_witness,forged):
            result=native_run(binary,mutation,refused)
            assert result.returncode==1 and not result.stdout and not refused.exists(), result
        result=native_run(binary,model,refused,"--cue-file",wrong_path)
        assert result.returncode==1 and not result.stdout and not refused.exists(), result
        options = [
            native_run(binary,absent,refused,include_flags=False),
            native_run(binary,absent,refused,"--param","metrics=false"),
            native_run(binary,absent,refused,"--templates",work/template),
            native_run(binary,absent,refused,prefix=("--config",config)),
            native_run(binary,absent,refused,cwd=ambient),
        ]
        for refusal in options:
            assert refusal.returncode==1 and not refusal.stdout and not refused.exists(), refusal
            assert b"does not accept project config, templates, legacy parameters" in refusal.stderr, refusal
            assert absent.name.encode() not in refusal.stderr, refusal
        file_target=work/f"protected-file-{role}"
        file_target.write_bytes(b"caller owned")
        protected=(file_target.lstat().st_ino,file_target.lstat().st_mtime_ns,file_target.read_bytes())
        refused_file=native_run(binary,model,file_target)
        assert refused_file.returncode==1 and not refused_file.stdout, refused_file
        assert (file_target.lstat().st_ino,file_target.lstat().st_mtime_ns,file_target.read_bytes())==protected
        outside=work/f"outside-{role}"
        outside.mkdir()
        (outside/"sentinel").write_bytes(b"do not overwrite")
        old_outside=inventory(outside)
        link=work/f"symlink-{role}"
        link.symlink_to(outside,target_is_directory=True)
        old_link=link.lstat().st_ino
        refused_link=native_run(binary,model,link)
        assert refused_link.returncode==1 and not refused_link.stdout, refused_link
        assert link.is_symlink() and link.lstat().st_ino==old_link and inventory(outside)==old_outside
        plain=work/f"ordinary-{role}"
        ordinary=run(binary,"--quiet","registry","generate","--skip-policies","-r",root,
                     "--templates",work/template,"-D","attributes=false","rust",plain)
        if role=="default":
            assert ordinary.returncode==0 and (plain/location).read_bytes()==native, ordinary
        else:
            assert ordinary.returncode==1 and not ordinary.stdout and not plain.exists(), ordinary
            assert b"Jinja templates are unavailable" in ordinary.stderr, ordinary
        assert not list(work.glob(".weaver-flat-*"))
        print(f"{role}: malformed/config/path requests refused before writes; ordinary routing unchanged")
if receipt:
    assert receipt["source"] == git("rev-parse","HEAD") and not git("status","--porcelain")
    for role,path in roles.items():
        bind_role(path,receipt["artifactSha256"][role])
