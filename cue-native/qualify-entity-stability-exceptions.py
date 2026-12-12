#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Stock differential for local entity stability-exception policy."""
from hashlib import file_digest, sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
BEFORE = "26666149a3214fe89b97522e5d038a16d574e10d"
PACKAGES = "40f160908195fe8042daeaddfdc6e7e2036aa986"
POLICY_FILE = "policies/check/stability/stability.rego"
POLICY_SHA = "3034b633fb42e0cad372a9a380e181a36c09fc690ede8120df7c19e4341b7ee7"
PINS = (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
    "602b58e9e6573f5b0523dd7584027341ce70c6d397b75cb8b50913f4c008e296",
)
EXCEPTION = "entity_lower_stability_attribute"
ID = "stability_" + EXCEPTION
URI = "https://example.test/entity-stability/1.0.0"


def main(stock, cue, packages, *native):
    for tool, pin in zip((stock, cue), PINS, strict=True):
        with tool.open("rb") as f:
            assert file_digest(f, "sha256").hexdigest() == pin
    rego = subprocess.check_output(["git", "-C", packages, "show", f"{PACKAGES}:{POLICY_FILE}"])
    assert sha256(rego).hexdigest() == POLICY_SHA
    with tempfile.TemporaryDirectory(prefix="weaver-entity-exception-") as d:
        root = Path(d)
        env = {k:v for k,v in os.environ.items() if not k.startswith("WEAVER_")}
        env.update(HOME=d, CUE_REGISTRY="none", CUE_CACHE_DIR=f"{d}/cache",
                   PATH=f"{cue.parent}:{env['PATH']}", CUE=str(cue), NO_COLOR="1",
                   GOMAXPROCS="2", GOMEMLIMIT="350MiB")
        source = root/"source"
        rules = root/"rules"
        source.mkdir()
        rules.mkdir()
        (rules/"stability.rego").write_bytes(rego)
        cfg = root/"empty.toml"
        cfg.touch()
        source_file = source/"model.yaml"
        (source/"manifest.yaml").write_text(json.dumps(dict(
            file_format="definition_manifest/2.0", schema_url=URI, stability="stable")))
        model = root/"model.cue"
        policy = root/"policy.cue"
        policy.write_text("package registry\npackagePolicy: signal_binding_stability: true\n")
        publication = root/"publication.cue"
        publication.write_text(f'package registry\npublication: {{schema_url: "{URI}", stability: "stable"}}\n')
        finish = root/"require-policy-clear.cue"
        finish.write_text("package registry\npackageFindings: []\n")
        old = root/"before-policy.cue"
        old.write_bytes(subprocess.check_output(["git","-C",HERE,"show",
                                                f"{BEFORE}:cue-native/package-policy.cue"]))
        core = HERE/"registry.cue"
        inputs = (core, HERE/"materialized.cue", model, policy, publication)
        contract = HERE/"package-policy.cue"
        test_results = {}

        def run(*args, status=0):
            proc = subprocess.run(args, cwd=root, env=env, capture_output=True, timeout=30)
            assert proc.returncode == status, (args,proc)
            return proc

        def cmd(binary,name,*args,status=0):
            return run(binary,"--quiet","--config",cfg,"registry",name,"--v2",
                       "--diagnostic-format","json",*args,status=status)

        def records(payload):
            return sorted(payload,key=lambda row:(row["signal_name"],row["context"]["attribute_key"]))

        def findings(proc):
            assert not proc.stdout
            return records([{k:v for k,v in row["error"]["violation"].items()
                             if k!="type" and v is not None}
                            for row in json.loads(proc.stderr or b"[]") if "violation" in row["error"]])

        def fixture(*, annotation=None, opt_in=False, peer=False, development=False,
                    overlap=False, wrong_subject=False):
            e = dict(type="demo.host", stability="development" if development else "stable",
                     brief="A host.", identity=[{"ref":"demo.id"}],
                     description=[{"ref":"demo.detail",
                                   "requirement_level":"opt_in" if opt_in else "recommended"}])
            if overlap:
                e["description"].append({"ref":"demo.id","requirement_level":"recommended"})
            if annotation is not None:
                e["annotations"] = annotation
            entities = [e]
            if peer:
                entities.append(dict(type="demo.host.peer", stability="stable", brief="Neighbor.",
                                     identity=[{"ref":"demo.id"}],
                                     description=[{"ref":"demo.detail", "requirement_level":"recommended"}]))
            data = dict(file_format="definition/2", entities=entities,
                        attributes=[dict(key=k, type="string", stability="development", brief=k+".")
                                    for k in ("demo.id","demo.detail")])
            if wrong_subject:
                data["metrics"] = [dict(name="demo.z.measure", brief="Measurement.", instrument="gauge",
                                       stability="stable", unit="1", requirement_level="recommended",
                                       annotations={"stability":{"policy_exceptions":[EXCEPTION]}},
                                       attributes=[{"ref":"demo.detail","requirement_level":"recommended"}])]
            return data

        def import_model(data, status=0):
            source_file.write_text(json.dumps(data))
            result = run(cue,"export",core,HERE/"import-v2.cue",source_file,
                         "-l","source:","-e","registry",status=status)
            if status == 0:
                model.write_bytes(b"package registry\nregistry: " + result.stdout)
            else:
                assert not result.stdout and not model.exists()

        def projected(path=contract):
            run(cue,"vet","-c",*inputs,path)
            return records(json.loads(run(cue,"export",*inputs,path,"-e","packageFindings").stdout))

        proper = {"stability":{"policy_exceptions":[EXCEPTION]}}
        duplicates = {"stability":{"policy_exceptions":["unrelated",EXCEPTION,EXCEPTION]}}
        expected_plain = [("demo.host","demo.detail"),("demo.host","demo.id")]
        cases = (
            ("ordinary", {}, expected_plain),
            ("authored-exception", {"annotation":proper}, []),
            ("repeated-exceptions", {"annotation":duplicates}, []),
            ("wrong-subject", {"annotation":{"stability":{
                "policy_exceptions":["metric_lower_stability_attribute"]}},"wrong_subject":True},
             [*expected_plain,("demo.z.measure","demo.detail")]),
            ("empty", {"annotation":{"stability":{"policy_exceptions":[]}}}, expected_plain),
            ("wrong-key", {"annotation":{"stability":{"policy_exceptions":[EXCEPTION+"s"]}}}, expected_plain),
            ("wrong-namespace", {"annotation":{"compatibility":{"policy_exceptions":[EXCEPTION]}}}, expected_plain),
            ("opt-in", {"opt_in":True}, [("demo.host","demo.id")]),
            ("peer-still-denied", {"annotation":proper,"peer":True},
             [("demo.host.peer","demo.detail"),("demo.host.peer","demo.id")]),
            ("same-stability", {"development":True}, []),
        )
        for label, options, want in cases:
            import_model(fixture(**options))
            expected = findings(cmd(stock,"check","-r",source,"-p",rules,status=int(bool(want))))
            assert all(row["id"] == (ID if row["signal_type"]=="entity"
                       else "stability_metric_lower_stability_attribute") for row in expected)
            assert [(r["signal_name"],r["context"]["attribute_key"]) for r in expected] == want, expected
            assert findings(cmd(stock,"check","-r",source)) == []
            assert projected() == expected
            if label=="authored-exception":
                assert [(r["signal_name"],r["context"]["attribute_key"]) for r in projected(old)] == expected_plain
            for executable in native:
                assert findings(cmd(executable,"check","--cue-file",model,"--cue-file",publication,
                                    "--cue-policy-file",policy,status=int(bool(want)))) == expected
            test_results[label] = expected

        def package(label, binary, allowed):
            denied = root/(label+"-denied")
            import_model(fixture())
            if binary==stock:
                common = ("-r", source,"-p",rules,"--resolved-registry-uri","resolved.yaml")
            else:
                common = ("--cue-file",model,"--cue-file",publication,
                          "--cue-policy-file",policy,"--resolved-registry-uri","resolved.yaml")
            if binary is None:
                argv=(HERE/"package.sh",denied,model,publication,policy,HERE/"materialized.cue",contract,finish)
                refused=run(*argv,status=1)
                assert not refused.stdout and b"packageFindings" in refused.stderr
            else:
                assert findings(cmd(binary,"package",*common,"-o",denied,status=1))==test_results["ordinary"]
            assert not denied.exists() and not list(root.glob(".weaver-cue.*"))
            import_model(fixture(annotation=duplicates))
            if binary is None:
                assert not run(HERE/"package.sh",allowed,*argv[2:]).stdout
            else:
                assert not cmd(binary,"package",*common,"-o",allowed).stdout
            return [json.loads(run(cue,"export",allowed/leaf).stdout)
                    for leaf in ("manifest.yaml","resolved.yaml")]

        model_snapshot = fixture(annotation=duplicates)
        expected_package = package("stock", stock, root/"stock-allowed")
        assert package("pure-cue", None, root/"cue-allowed") == expected_package
        for i, binary in enumerate(native):
            assert package(f"native-{i}", binary, root/f"native-allowed-{i}") == expected_package
        entity = expected_package[1]["registry"]["entities"][0]
        assert entity["annotations"] == duplicates and len(entity["identity"]) == len(entity["description"]) == 1
        overlap_checks = {}
        for label, annotations in (("plain-overlap",None),("excepted-overlap",proper)):
            if model.exists():
                model.unlink()
            overlap = fixture(annotation=annotations, overlap=True)
            import_model(overlap,status=1)
            for command in ("check","package"):
                target=root/f"stock-{label}-{command}"
                output=("--resolved-registry-uri","resolved.yaml","-o",target) if command=="package" else ()
                failed=cmd(stock,command,"-r",source,"-p",rules,*output,status=1)
                assert findings(failed)==[] and not target.exists()
                payload=json.loads(failed.stderr)
                diagnoses=[entry["error"]["Resolver"]["FailToResolveDefinition"]["CompoundError"]
                           for entry in payload if "Resolver" in entry["error"]]
                [shape]=[e["AttributeInIdentityAndDescription"] for group in diagnoses for e in group]
                assert shape["group_id"]=="demo.host" and shape["attribute_id"]=="demo.id"
                assert shape["path_or_url"]==str(source_file)
            # A caller cannot evade authoring preflight by providing a direct
            # CUE model; the same canonical local-entity constraint rejects it.
            import_model(fixture(annotation=annotations))
            with model.open("a") as f:
                f.write('\nregistry: entities: "demo.host": description: "demo.id": requirement_level: "recommended"\n')
            failed=run(cue,"vet","-c",*inputs,contract,status=1)
            assert not failed.stdout and b"both identity and description" in failed.stderr
            target=root/f"cue-{label}"
            failed=run(HERE/"package.sh",target,model,publication,policy,HERE/"materialized.cue",
                       contract,finish,status=1)
            assert not failed.stdout and b"both identity and description" in failed.stderr and not target.exists()
            for i,binary in enumerate(native):
                target=root/f"native-{label}-{i}"
                failed=cmd(binary,"package","--cue-file",model,"--cue-file",publication,
                           "--cue-policy-file",policy,"--resolved-registry-uri","resolved.yaml",
                           "-o",target,status=1)
                assert findings(failed)==[] and b"both identity and description" in failed.stderr
                assert not target.exists()
            overlap_checks[label]="refused by stock source resolution and CUE before report or package"
        model.unlink()
        import_model(fixture(annotation={"stability":{"policy_exceptions":EXCEPTION}}),status=1)
        import_model(fixture())
        with model.open("a") as f:
            f.write(f'\nregistry: entities: "demo.host": annotations: stability: policy_exceptions: "{EXCEPTION}"\n')
        malformed = root/"malformed-artifact"
        rejected = run(HERE/"package.sh",malformed,model,publication,policy,
                       HERE/"materialized.cue",contract,finish,status=1)
        assert not rejected.stdout and b"policy_exceptions" in rejected.stderr and not malformed.exists()
        assert not list(root.glob(".weaver-cue.*"))
        for i, binary in enumerate(native):
            target=root/f"malformed-native-{i}"
            rejected=cmd(binary,"package","--cue-file",model,"--cue-file",publication,
                         "--cue-policy-file",policy,"--resolved-registry-uri","resolved.yaml",
                         "-o",target,status=1)
            assert findings(rejected)==[] and not target.exists()
            assert b"policy_exceptions" in rejected.stderr
        print(json.dumps(dict(cases=test_results, native_binaries=len(native),
                              exact_package=True, malformed_typed_refused=True, invalid_overlap_checks=overlap_checks,
                              fixture=model_snapshot, policy_source_sha256=POLICY_SHA),
                         sort_keys=True))


if __name__=="__main__":
    main(*(Path(v).resolve() for v in sys.argv[1:]))
