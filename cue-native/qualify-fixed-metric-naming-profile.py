#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Differential for exactly two pinned metric Rego rules and one fixed CUE profile."""
import argparse
from contextlib import ExitStack, contextmanager
import hashlib
import json
import os
import re
import stat
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
PROFILE = HERE / "profiles/metric-naming.cue"
WRAPPER = HERE / "profiles/check-metric-naming.sh"
PACKAGES = "40f160908195fe8042daeaddfdc6e7e2036aa986"
BRIEF = "naming_convention_metric_brief_period"
COLLISION = "naming_convention_metric_namespace_collision"
RULES = {
    "metric_brief_format.rego": "c3fc2444912c2dca55e7e6ea9fa5866be9f9f461fc93b37b8d128b65f8b6c1c2",
    "metrics_collisions.rego": "b99c017b164d0dff29efcd960934d548089517487cc47741cae6100c7484a9f8",
}
PINS = {
    "stock": "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
    "cue": "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297",
    "default": "e8dba8fa5c3b201b2721394da75935a507a9f257dc333998be21e6ca20a01699",
    "alloff": "3f8e0fc4423a777133a3af8980a0db42db3fae01ec67cef9004a610c4f69accd",
}


# The build gate supplies its own expected receipt digest and exact source
# independently from the receipt. This is a Linux test-only ELF reader.
RECEIPT_FORMAT = "weaver-fixed-metric-profile-build-receipt/1"
ROLES = ("default", "alloff")


def require(condition, label):
    if not condition:
        raise ValueError(label)


def sha256(stream):
    return hashlib.file_digest(stream, "sha256").hexdigest()


def unique_json(pairs):
    value = {}
    for key, item in pairs:
        require(key not in value, f"duplicate receipt field: {key}")
        value[key] = item
    return value


@contextmanager
def bind_fresh_roles(directory, receipt, expected_digest, expected_source):
    require(re.fullmatch(r"[a-f0-9]{64}", expected_digest) is not None, "expected SHA-256 is required")
    require(re.fullmatch(r"[a-f0-9]{40}", expected_source) is not None, "expected exact Git source is required")
    directory = directory.absolute()
    require(directory.resolve(strict=True) == directory, "evidence directory cannot use path aliases")
    with ExitStack() as stack:
        rfd = os.open(receipt, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        rf = stack.enter_context(os.fdopen(rfd, "rb"))
        require(stat.S_ISREG(os.fstat(rfd).st_mode), "receipt must be a regular file")
        raw = rf.read(16385)
        require(len(raw) <= 16384 and hashlib.sha256(raw).hexdigest() == expected_digest,
                "receipt SHA-256 mismatch")
        meta = json.loads(raw, object_pairs_hook=unique_json)
        require(isinstance(meta, dict) and set(meta) == {"format", "source", "roles"},
                "unexpected receipt fields")
        require(meta["format"] == RECEIPT_FORMAT and meta["source"] == expected_source,
                "receipt format or source mismatch")
        roles = meta["roles"]
        require(isinstance(roles, dict) and set(roles) == set(ROLES), "both exact build roles are required")
        dfd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        stack.callback(os.close, dfd)

        def open_immutable_file(name):
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
            f = stack.enter_context(os.fdopen(fd, "rb"))
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode), f"{name} must be a regular evidence file")
            return f, info

        marker, _ = open_immutable_file("source.txt")
        require(marker.read(42) == (expected_source + "\n").encode(),
                "evidence source.txt does not bind the requested source")
        open_roles = {}
        seen_inodes = set()
        seen_hashes = set()
        frozen = []
        for role in ROLES:
            leaf = roles[role]
            require(isinstance(leaf, dict) and set(leaf) == {"path", "sha256"} and
                    leaf["path"] == role and isinstance(leaf["sha256"], str) and
                    re.fullmatch(r"[a-f0-9]{64}", leaf["sha256"]) is not None,
                    f"{role} must bind its exact role-named ELF and SHA-256")
            f, info = open_immutable_file(role)
            inode = (info.st_dev, info.st_ino)
            actual = sha256(f)
            f.seek(0)
            require(stat.S_IMODE(info.st_mode) == 0o555 and f.read(4) == b"\x7fELF",
                    f"{role} is not a read-only executable ELF")
            require(actual == leaf["sha256"], f"{role} SHA-256 mismatch")
            require(inode not in seen_inodes and actual not in seen_hashes,
                    "build roles cannot alias each other")
            seen_inodes.add(inode)
            seen_hashes.add(actual)
            prog = Path(f"/proc/self/fd/{f.fileno()}")
            require(prog.samefile(directory / role), f"{role} changed during descriptor binding")
            open_roles[role] = (prog, f.fileno())
            frozen.append((role, f, actual, info.st_size, info.st_mtime_ns))
        yield open_roles
        for role, f, actual, size, modified in frozen:
            info = os.fstat(f.fileno())
            f.seek(0)
            require((info.st_size, info.st_mtime_ns) == (size, modified) and
                    stat.S_IMODE(info.st_mode) == 0o555 and sha256(f) == actual,
                    f"{role} changed while qualification was running")


def main(stock, cue, packages, default, alloff, *, native_fds=()):
    # Even in fresh mode, stock and CUE pins never come from a local receipt.
    for role, path in {"stock": stock, "cue": cue}.items():
        with path.open("rb") as f:
            assert sha256(f) == PINS[role]
    if not native_fds:
        for role, path in {"default": default, "alloff": alloff}.items():
            with path.open("rb") as f:
                assert sha256(f) == PINS[role]
    assert not default.samefile(alloff)
    source = (HERE / "testdata/fixed-metric-naming-profile/model.yaml").read_text()
    brief = source.replace("brief: Requests observed\n", "brief: Requests observed.\n", 1)
    disjoint = source.replace("name: demo.requests.current\n", "name: demo.requests_current\n", 1)
    exempt = brief.replace("    instrument: counter\n",
        "    annotations: {naming_conventions: {policy_exceptions: [metric_namespace_collision]}}\n    instrument: counter\n", 1)

    with tempfile.TemporaryDirectory(prefix="weaver-fixed-metric-profile-") as tmp:
        t = Path(tmp)
        registry = t / "registry"
        registry.mkdir()
        cfg = t / "empty.toml"
        cfg.touch()
        policy = t / "legacy-oracle"
        policy.mkdir()
        for name, digest in RULES.items():
            b = subprocess.check_output(["git","-C",packages,"show",
                f"{PACKAGES}:policies/check/naming_conventions/{name}"], timeout=10)
            assert hashlib.sha256(b).hexdigest() == digest
            (policy / name).write_bytes(b)
        binder=t/"bound.cue"
        binder.write_text("package registry\n_verifiedStagedPublicGroupImports: []\n")
        env = {k:v for k,v in os.environ.items() if not k.startswith("WEAVER_")}
        env.update(PATH=f"{cue.parent}:{env['PATH']}", HOME=tmp, CUE_REGISTRY="none",
                   NO_COLOR="1", GOMAXPROCS="2", GOMEMLIMIT="400MiB")

        def run(*a, **overrides):
            return subprocess.run(a,cwd=t,env={**env,**overrides},capture_output=True,timeout=25,pass_fds=native_fds)

        def stock_case(*flags):
            return run(stock,"--quiet","--config",cfg,"registry","check","--v2","-r",
                       registry,"--diagnostic-format","json",*flags)

        def import_(authored, name):
            yaml = registry / "model.yaml"
            yaml.write_text(authored)
            r=run(cue,"export",HERE/"registry.cue",HERE/"import-v2.cue",yaml,
                  "-l","source:","-e","registry")
            assert r.returncode==0,r
            model=t/f"{name}.cue"
            model.write_bytes(b"package registry\nregistry: "+r.stdout)
            return model

        def findings(result, status):
            assert result.returncode==status and not result.stdout,result
            return sorted(({k:v for k,v in x["error"]["violation"].items() if k!="type"}
                           for x in json.loads(result.stderr or b"[]") if "violation" in x["error"]),
                          key=lambda o:o["id"])

        def native(binary,*flags,config=cfg):
            return run(binary,"--quiet","--config",config,"registry","check","--v2",
                    "--diagnostic-format","json",*flags)

        results=[]
        models={}
        for label,yaml,ids in [
          ("both",source,[BRIEF,COLLISION]),
          ("namespace",brief,[COLLISION]),
          ("brief",disjoint,[BRIEF]),
          ("allow",brief.replace("demo.requests.current","demo.requests_current"),[]),
          ("exception",exempt,[]),
        ]:
            model = models[label] = import_(yaml,label)
            old = findings(stock_case("-p",policy),int(bool(ids)))
            normal = findings(stock_case(),0)
            assert normal==[] and [f["id"] for f in old]==ids
            contracts=[HERE/"registry.cue",HERE/"materialized.cue",HERE/"package-policy.cue",
                       PROFILE,model,binder]
            checked=run(cue,"vet","-c",*contracts)
            assert checked.returncode==0 and not checked.stdout,checked
            facts=run(cue,"export",*contracts,"-e","packageFindings")
            assert facts.returncode==0 and sorted(json.loads(facts.stdout),key=lambda f:f["id"])==old,facts
            snapshot=model.read_bytes()
            for binary in (default,alloff):
                result=run(WRAPPER,model,WEAVER_CLI=str(binary))
                assert findings(result,int(bool(ids)))==old,(label,binary,result)
                assert model.read_bytes()==snapshot
            results.append(dict(case=label,legacyWithPolicy=bool(ids),legacyOrdinaryFindings=0,
                                exactFindings=ids,actualNativeProfiles=2))

        for name,body in (
          ("disable-fixed","packagePolicy: metric_brief_period: false"),
          ("extra-builtin","packagePolicy: name_format: true"),
          ("additional-rule",'''packagePolicy: rules: extra: {
             select: {kind: "metric_binding", attribute: "demo.id", requirement: "required"}
             diagnostic: {level: "violation", message: "Other rule."}
          }'''),
          ("extra-required-attribute",'packagePolicy: forbidden_required_metric_attributes: "other.key": true'),
          ("extra-exclusion",'''packagePolicy: exclude: [{
             id:"forbidden_required_metric_attribute", signal_type:"metric", signal_name:"demo.requests"
          }]'''),
        ):
            hostile = t/f"{name}.cue"
            hostile.write_bytes(models["both"].read_bytes()+b"\n"+body.encode()+b"\n")
            before=hostile.read_bytes()
            for binary in (default,alloff):
                result=run(WRAPPER,hostile,WEAVER_CLI=str(binary))
                assert result.returncode==1 and findings(result,1)==[] and not result.stdout,result
                assert hostile.read_bytes()==before
            results.append(dict(case=name,noFindingOrEffect=True,actualNativeProfiles=2))

        base=["--cue-file",models["both"],"--cue-policy-file",PROFILE]
        for binary in (default,alloff):
            for flags in (("-p",policy),("--skip-policies",)):
                result=native(binary,*base,*flags)
                assert findings(result,1)==[] and b"CUE" in result.stderr,result
            result=run(WRAPPER,models["both"],"--skip-policies",WEAVER_CLI=str(binary))
            assert result.returncode==2 and not result.stdout,result
            bad_cfg=t/"legacy.toml"
            bad_cfg.write_text(f'[policy]\npaths = [{json.dumps(str(policy))}]\n')
            assert findings(native(binary,*base,config=bad_cfg),1)==[]
    print(json.dumps(results,sort_keys=True))


def cli():
    require(__debug__, "qualification requires Python assertions enabled")
    if sys.argv[1:2] != ["fresh"]:
        main(*(Path(x).resolve() for x in sys.argv[1:]))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["fresh"])
    parser.add_argument("--evidence-dir", type=Path, required=True)
    parser.add_argument("--receipt", type=Path, required=True)
    parser.add_argument("--receipt-sha256", required=True)
    parser.add_argument("--expected-source", required=True)
    parser.add_argument("stock", type=Path)
    parser.add_argument("cue", type=Path)
    parser.add_argument("packages", type=Path)
    args = parser.parse_args()
    try:
        # The compiled Weaver invokes CUE by name; do not permit an alias
        # that verifies different bytes from the subsequent PATH lookup.
        cue = args.cue.resolve(strict=True)
        require(cue.name == "cue", "fresh mode needs the exact executable named cue")
        with bind_fresh_roles(args.evidence_dir, args.receipt, args.receipt_sha256,
                              args.expected_source) as roles:
            a, b = (roles[r] for r in ROLES)
            print(json.dumps(dict(mode="fresh", source=args.expected_source,
                                  receiptSha256=args.receipt_sha256,
                                  roles=list(ROLES)), sort_keys=True), file=sys.stderr)
            main(args.stock.resolve(strict=True), cue, args.packages.resolve(strict=True),
                 a[0], b[0], native_fds=(a[1], b[1]))
    except (OSError, ValueError, RecursionError, TypeError) as exc:
        parser.exit(2, f"fresh profile receipt refused: {exc}\n")


if __name__ == "__main__":
    cli()
