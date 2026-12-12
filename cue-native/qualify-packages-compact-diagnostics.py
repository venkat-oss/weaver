#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exact stock Weaver Packages diagnostic template vs closed CUE projection."""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

REPO, PACKAGES, TOOLS = (Path(path).resolve() for path in sys.argv[1:])
CUE, STOCK = TOOLS/"cue", TOOLS/"weaver"
PIN = "40f160908195fe8042daeaddfdc6e7e2036aa986"
POLICY = Path("policies/check/naming_conventions")
CONTRACT = REPO/"cue-native/packages-compact-diagnostics.cue"
FORMAT = "cue-packages-compact-json"
binaries = {role: os.getenv("WEAVER_COMPACT_" + role.upper()) for role in ("default","alloff")}
assert bool(binaries["default"]) == bool(binaries["alloff"])
if binaries["default"]:
    binaries = {role:Path(path).resolve(strict=True) for role,path in binaries.items()}
    assert len({STOCK,*binaries.values()}) == 3
else:
    binaries = {}

def digest(body):
    return hashlib.sha256(body).hexdigest()

assert digest(CUE.read_bytes()) == "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
assert digest(STOCK.read_bytes()) == "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"
assert subprocess.check_output(["git","-C",PACKAGES,"rev-parse",PIN],text=True).strip() == PIN

with tempfile.TemporaryDirectory(prefix="weaver-package-diagnostic-projection-") as directory:
    root = Path(directory)
    env = {k:v for k,v in os.environ.items() if not k.startswith(("WEAVER_","CUE_"))}
    env.update(HOME=str(root),NO_COLOR="1",TERM="dumb",CUE_REGISTRY="none",
               GOMAXPROCS="2",GOMEMLIMIT="320MiB",CUE_CACHE_DIR=str(root/"cache"),
               PATH=f"{TOOLS}:{env['PATH']}")
    git_tar = root/"oracle.tar"
    with git_tar.open("wb") as output:
        subprocess.run(["git","-C",PACKAGES,"archive",PIN,POLICY,"diagnostic_templates"],
                       stdout=output,check=True,timeout=20)
    with tarfile.open(git_tar) as snapshot:
        snapshot.extractall(root,filter="data")
    conf=root/"empty.toml"; conf.touch()
    inp=root/"captured.json"

    def run(*command, override_env=None):
        return subprocess.run(command,cwd=root,env=env if override_env is None else override_env,
                              capture_output=True,timeout=30)

    def evaluate(data, mode):
        inp.write_bytes(data)
        args=(CONTRACT,inp,"-l","diagnostics:")
        if mode=="vet":
            return run(CUE,"vet","-c",*args)
        return run(CUE,"export",*args,"-e","packagesCompactDiagnosticText","--out","text")

    def check(source,template,policy,*,stdout=True,binary=STOCK,fmt="json",flags=()):
        policy_args = ("-p",policy) if policy is not None else ()
        template_args = ("--diagnostic-template",template) if template is not None else ()
        return run(binary,"--quiet","--config",conf,"registry","check","--v2","-r",source,
                   *policy_args,"--diagnostic-format",fmt,*template_args,
                   f"--diagnostic-stdout={str(stdout).lower()}",*flags)

    def triple(result):
        return result.returncode,result.stdout,result.stderr

    policy=root/POLICY
    custom=root/"diagnostic_templates"
    sources={
        name:policydir/"current" for name,policydir in
        ((name,policy/"tests"/name) for name in
         ("all_valid","metric_brief_period","metric_namespace_collision","names_violations"))
    }
    unicode=root/"unicode-control"
    shutil.copytree(sources["metric_brief_period"],unicode)
    model=unicode/"model.yaml"
    original=model.read_text()
    changed=original.replace("A test metric without period",'"µ test <&> with apostrophe \' slash \\\\ and tab \\t"')
    assert original != changed
    model.write_text(changed)
    sources["unicode-control"]=unicode
    stats={}
    sample=None
    for name,source in sources.items():
        bundled=check(source,root/"absent-template",policy)
        package=check(source,custom,policy)
        stderr=check(source,custom,policy,stdout=False)
        assert package.returncode==bundled.returncode==stderr.returncode==(0 if name=="all_valid" else 1)
        assert package.stdout==stderr.stderr and not package.stderr and not stderr.stdout
        assert not bundled.stderr
        assert evaluate(bundled.stdout,"vet").returncode==0
        actual=evaluate(bundled.stdout,"export")
        assert actual.returncode==0 and not actual.stderr and actual.stdout==package.stdout,(name,actual)
        rows=json.loads(bundled.stdout)
        assert rows
        expected=deepcopy(rows)
        for row in expected:
            assert "ansi_message" in row["diagnostic"]
            del row["diagnostic"]["ansi_message"]
        assert json.loads(actual.stdout)==expected
        if binaries:
            default=binaries["default"]
            assert triple(check(source,None,policy,binary=default,fmt=FORMAT)) == triple(package)
            assert triple(check(source,None,policy,binary=default,fmt=FORMAT,stdout=False)) == triple(stderr)
            # Existing arbitrary template selection still renders its own target.
            assert triple(check(source,custom,policy,binary=default)) == triple(package)
        if name=="unicode-control":
            assert "µ".encode() in actual.stdout
            assert all(token in actual.stdout for token in (b"\\u003c",b"\\u003e",b"\\u0026",b"\\u0027",b"\\t"))
        # Deliberately reverse all captured key order, then ensure the output
        # is still stock exact; array order is not canonicalized.
        def reverse_object(value):
            if isinstance(value,dict):
                return {key:reverse_object(value[key]) for key in reversed(value)}
            if isinstance(value,list):
                return list(map(reverse_object,value))
            return value
        reordered=evaluate(json.dumps(reverse_object(rows)).encode(),"export")
        assert reordered.returncode==0 and reordered.stdout==package.stdout,(name,reordered)
        stats[name]=dict(exit=package.returncode,rows=len(rows),retained_error_order=[
            row["error"].get("violation",{}).get("id") or
            next(iter(row["error"]["FailToResolveDefinition"])) for row in rows])
        if name=="metric_brief_period":
            sample=rows
    assert sample and len(sample)==3

    def perturb(fn):
        data=deepcopy(sample)
        fn(data)
        return data
    denied={
        "empty-not-a-captured-stream":[],
        "object-not-a-stream":{"diagnostics":sample},
        "unexpected-top-level-field":perturb(lambda d:d[2].update(extra="not silently dropped")),
        "unsupported-warning":perturb(lambda d:d[0]["error"].update(UnexpectedWarning={})),
        "missing-ansi-capture":perturb(lambda d:d[0]["diagnostic"].pop("ansi_message")),
        "unexpected-retained-diagnostic-field":perturb(lambda d:d[0]["diagnostic"].update(code="opaque")),
        "numeric-context-unsupported":perturb(lambda d:d[2]["error"]["violation"]["context"].update(brief=1)),
        "nested-context-unsupported":perturb(lambda d:d[2]["error"]["violation"]["context"].update(brief={"nested":True})),
        "unknown-severity":perturb(lambda d:d[0]["diagnostic"].update(severity="Error")),
        "unqualified-line-separator":perturb(lambda d:d[0]["diagnostic"].update(message="not scoped\u2028for output")),
        "cap":sample*22,
    }
    # Real stock-positive but unsupported: arbitrary Jinja template would
    # handle the missing source failure; this pure projection must not guess.
    missing=check(root/"does-not-exist",root/"absent-template",policy)
    stock_missing=check(root/"does-not-exist",custom,policy)
    assert missing.returncode==stock_missing.returncode==1 and stock_missing.stdout
    denied["stock-ordinary-resolver-error"]=json.loads(missing.stdout)
    for name,data in denied.items():
        for mode in ("vet","export"):
            result=evaluate(json.dumps(data).encode(),mode)
            assert result.returncode==1 and not result.stdout,(name,mode,result)
    if binaries:
        event=root/"event"
        event.mkdir()
        shutil.copyfile(REPO/"cue-native/testdata/events/model.yaml",event/"model.yaml")
        (event/"manifest.yaml").write_text(
            "file_format: definition_manifest/2.0\nschema_url: https://example.test/compact/1.0.0\nstability: stable\n"
        )
        spy = root/"spy"
        spy.mkdir()
        sentinel = spy/"cue"
        sentinel.write_text(f"#!/bin/sh\ntouch '{spy}/launched'\nexit 97\n")
        sentinel.chmod(0o755)
        forbidden_env={**env,"PATH":f"{spy}:{env['PATH']}"}
        for role,binary in binaries.items():
            for stream in (True,False):
                expected=check(event,custom,None,stdout=stream)
                got=check(event,None,None,binary=binary,fmt=FORMAT,
                          flags=("--cue-local-event-check",),stdout=stream)
                assert triple(got)==triple(expected),(role,got,expected)
            # Missing registry returns an unsupported diagnostic shape; report
            # failure even quiet, never a fallback or a partially rendered row.
            got=check(root/"absent-source",None,None,binary=binary,fmt=FORMAT,
                      flags=("--skip-policies",))
            assert got.returncode==1 and not got.stdout and b"does not admit this report" in got.stderr,got
            # A write-capable command must refuse before opening effects.
            dest=root/f"must-not-exist-{role}"
            got=run(binary,"--quiet","--config",conf,"registry","package","--v2","--skip-policies",
                    "-r",event,"-o",dest,"--diagnostic-format",FORMAT,"--diagnostic-stdout",
                    override_env=forbidden_env)
            assert got.returncode==1 and not got.stdout and b"require read-only registry check" in got.stderr,got
            assert not dest.exists() and not (spy/"launched").exists()
            got=check(event,None,None,binary=binary,fmt=FORMAT,
                      flags=("--display-policy-coverage",))
            assert got.returncode==1 and not got.stdout and b"coverage output" in got.stderr,got
            got=check(event,custom,None,binary=binary,fmt=FORMAT)
            assert got.returncode==1 and not got.stdout and b"do not accept a template override" in got.stderr,got
            matching=root/"diagnostic_templates"/FORMAT
            matching.symlink_to(root/"no-such-target")
            got=check(event,None,None,binary=binary,fmt=FORMAT)
            assert got.returncode==1 and not got.stdout and b"template override at" in got.stderr,got
            matching.unlink()
            got=run(binary,"--quiet","--config",conf,"registry","check","--v2","--skip-policies",
                    "--cue-file",root/"missing-snapshot.cue","--diagnostic-format",FORMAT,
                    "--diagnostic-stdout",override_env=forbidden_env)
            assert got.returncode==1 and not got.stdout and b"alternate inputs" in got.stderr,got
            assert b"missing-snapshot.cue" not in got.stderr and not (spy/"launched").exists()
            # Explicit named-profile opt-in never inherits this diagnostic
            # renderer or reaches the fixed-profile input reader.
            conflicting=root/"unreadable-named-profile.cue"
            os.mkfifo(conflicting)
            got=run(binary,"--quiet","--config",conf,"registry","check","--v2",
                    "--cue-file",conflicting,"--cue-policy-profile","metric-naming",
                    "--diagnostic-format",FORMAT,"--diagnostic-stdout",override_env=forbidden_env)
            assert got.returncode==1 and not got.stdout and b"alternate inputs" in got.stderr,got
            assert b"unreadable-named-profile.cue" not in got.stderr and not (spy/"launched").exists()
            conflicting.unlink()
    print(json.dumps({"scope":"captured diagnostics only","stockPackages":PIN,
                      "exactCases":stats,"deniedWithNoPayload":list(denied),
                      "defaultDispatchChanged":False,"genericJinjaOrJqSupported":False,
                      "compiledProfiles":list(binaries)},indent=2))
