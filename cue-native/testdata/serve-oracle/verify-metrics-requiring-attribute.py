#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock/CUE and optional same-role frozen HTTP metric required-attribute reverse lookup."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location(
    "http_fixture", Path(__file__).with_name("verify-attribute-inventory.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("stock", type=Path)
    p.add_argument("cue", type=Path)
    p.add_argument("--candidate", type=Path)
    p.add_argument("--same-role-predecessor", type=Path)
    p.add_argument("--same-role-predecessor-cue", type=Path)
    args = p.parse_args()
    stock, cue = args.stock.resolve(), args.cue.resolve()
    assert fixture.sha(stock) == fixture.STOCK_SHA and fixture.sha(cue) == fixture.CUE_SHA
    if bool(args.candidate) != bool(args.same_role_predecessor):
        p.error("candidate and same-role predecessor must be supplied together")
    predecessor_cue = fixture.predecessor_cue_path(p, args, cue)
    c = Path(__file__).resolve().parents[2]
    codec = fixture.encode
    attr = dict(type="string", stability="stable", brief="Fixture key.", examples="x")
    def metric(instrument, stability, unit, bindings, exclude=None):
        value = dict(instrument=instrument, stability=stability, brief="Fixture metric.", unit=unit,
                     requirement_level="recommended",
                     attributes={k: {"requirement_level": v} for k, v in bindings.items()})
        if exclude is not None:
            value["annotations"] = {"dependency_resolution": {"exclude": exclude}}
        return value
    bound = {"lab.code": "required"}
    metrics = {
        "app.latency": metric("histogram", "stable", "s", bound),
        "app.calls": metric("counter", "stable", "1", bound, False),
        "app.throughput": metric("gauge", "development", "1/s", bound),
        "app.conditional": metric("gauge", "stable", "1", {"lab.code": {"conditionally_required": "When applicable."}}),
        "app.recommended": metric("gauge", "stable", "1", {"lab.code": "recommended"}),
        "app.private": metric("updowncounter", "stable", "1", bound, True),
        "app.lookalike": metric("gauge", "stable", "1", {"lab.codes": "required"}),
    }
    cases = {
        "stable-code": ("lab.code", "stable", [
            dict(instrument="counter", name="app.calls", stability="stable", unit="1"),
            dict(instrument="histogram", name="app.latency", stability="stable", unit="s")]),
        "development-code": ("lab.code", "development", [
            dict(instrument="gauge", name="app.throughput", stability="development", unit="1/s")]),
        "empty-code": ("lab.absent", "stable", []),
    }
    configs = {name: dict(source="metrics-requiring-attribute", attribute_key=key, stability=stability)
               for name, (key, stability, _) in cases.items()}
    schema = "https://example.test/metrics-requiring-attribute/1.0.0"
    with tempfile.TemporaryDirectory(prefix="weaver-metric-required-lookup-http-") as scratch:
        root = Path(scratch)
        env = {"PATH": str(cue.parent) + ":/usr/bin:/bin", "HOME": str(root), "CUE_REGISTRY": "none",
               "CUE_CACHE_DIR": str(root/"cache"), "NO_COLOR": "1", "GOMAXPROCS": "2", "RAYON_NUM_THREADS": "2"}
        src = root/"source"
        src.mkdir()
        cfg = root/"weaver.toml"
        cfg.touch()
        (src/"manifest.yaml").write_text(f"file_format: definition_manifest/2.0\nschema_url: {schema}\nstability: stable\n")
        manifest, model, conf, lowered, overflow = (root / f"{x}.cue" for x in
                                                  ("manifest", "model", "views", "lowered", "overflow"))
        attrs = {k: attr for k in ("lab.code","lab.codes")}
        def yaml_metric(name, original):
            row = {"name": name, **original}
            row["attributes"] = [{"ref": k, **v} for k, v in row["attributes"].items()]
            return row
        (src/"metrics.yaml").write_bytes(codec({"file_format": "definition/2",
            "attributes": [dict(key=k, **a) for k, a in attrs.items()],
            "metrics": [yaml_metric(k, v) for k, v in metrics.items()]}))
        manifest.write_bytes(b"package registry\npublication: " + codec(dict(schema_url=schema, stability="stable")))
        model.write_bytes(b"package registry\nregistry: " + codec(dict(attributes=attrs, metrics=metrics)))
        def set_config(value):
            conf.write_bytes(b"package view\nviews: " + codec(value))
        def export(*args):
            return subprocess.run([cue, "export", "--out", "json", *args], cwd=root, env=env,
                                  capture_output=True, timeout=55)
        def browse(*args):
            return export("-e", "serveCallerViewResults", c/"registry.cue", c/"package.cue",
                          c/"serve-browse.cue", c/"serve-caller-views.cue", manifest, model, lowered, *args)
        def get_filter(key, stability):
            return (f'.registry.metrics[] | select(.stability == "{stability}" and '
                    '.annotations.dependency_resolution.exclude != true and '
                    f'([.attributes[]? | select(.requirement_level == "required" and .key == "{key}")] | length) > 0) | '
                    '{instrument, name, stability, unit}')
        def cli(exe, *flags):
            return [exe, "--config", cfg, "serve", *flags]
        bodies = {}
        with fixture.serving(root, cli(stock,"--skip-policies","-r",src), env, False) as http:
            for name, (key, stability, expected) in cases.items():
                jq = get_filter(key, stability)
                row = http(fixture.select(f"[{jq}] | sort_by(.name)"))
                assert row == (200, "application/json", None, None, codec(expected)), (name,row)
                bodies[name] = row[4]
                if len(expected) == 1:
                    assert http(fixture.select(jq))[4] == row[4][1:-1]
            assert "app.private" in json.loads(http(fixture.select("[.registry.metrics[] | .name]"))[4])
        set_config(configs)
        result = export(c/"serve-caller-view-config.cue", conf)
        assert result.returncode == 0 and json.loads(result.stdout) == {"views": configs}, result
        lowered.write_text("package registry\n_serveCallerViews: close({\n" + "\n".join(
            json.dumps(name)+": close("+codec(v).decode()+")" for name,v in configs.items())+"\n})\n")
        result = browse()
        assert result.returncode == 0 and {k: codec(v) for k,v in json.loads(result.stdout).items()} == bodies, result
        stable = configs["stable-code"]
        for bad in [{k:v for k,v in stable.items() if k!="attribute_key"},
                    {**stable,"attribute_key":"lab.*"}, {**stable,"attribute_key":"a"*257}, {**stable,"stability":"alpha"},
                    {**stable,"expression":".registry"}, {**stable,"include_private":True}]:
            set_config({"invalid":bad})
            result = export(c/"serve-caller-view-config.cue", conf)
            assert result.returncode and not result.stdout, result
        # Separate source counts existing two public stable rows.
        def widen(n):
            overflow.write_bytes(b"package registry\nregistry: " + codec(dict(
                metrics={f"app.extra{i:02d}":metric("counter","stable","1",bound) for i in range(n)})))
        widen(48)
        result = browse(overflow)
        assert result.returncode == 0 and len(json.loads(result.stdout)["stable-code"])==50, result
        widen(49)
        result = browse(overflow)
        assert result.returncode and not result.stdout and b"(51 > 50)" in result.stderr, result
        print("Stock/CUE metrics by required attribute match at 0/1/2; 50 rows pass, 51 fail, malformed selectors refuse.")
        if not args.candidate:
            return
        new, old = args.candidate.resolve(), args.same_role_predecessor.resolve()
        assert fixture.sha(new) != fixture.sha(old)
        def local(exe, *flags):
            return cli(exe,"--cue-file",model,"--cue-file",manifest,*flags)
        prior_env = fixture.predecessor_surface_env(root, env, predecessor_cue)
        for plain in (False, True):
            def surface(exe, surface_env):
                cmd = local(exe,"--skip-policies") if plain else cli(exe,"--skip-policies","-r",src)
                with fixture.serving(root,cmd,surface_env,plain) as http:
                    api, spa = http("/api/v1/openapi.json"), http(fixture.CATALOG)
                    assert api[0]==200 and fixture.CATALOG not in json.loads(api[4])["paths"]
                    assert spa[0] in (200,404) and spa[2:4]==(None,None) and not spa[1].startswith("application/json")
                    return api,spa
            assert surface(old,prior_env)==surface(new,env)
        set_config(configs)
        native = local(new,"--cue-view-file",conf)
        with fixture.serving(root,[*native,"--skip-policies"],env,True) as http:
            catalog = http(fixture.CATALOG)
            digest = catalog[3]
            assert re.fullmatch(r"[a-f0-9]{64}",digest)
            assert catalog==(200,"application/json",None,digest,codec(sorted(configs)))
            for name, body in bodies.items():
                path=fixture.CATALOG+"/"+name
                assert http(path)==(200,"application/json",name,digest,body)
                for query in ("?filter=.", "?filter=.&filter=%2E", "?%66ilter=%2E", "?unused=1", "?filter"):
                    assert http(path+query)[:4]==(400,"application/json",None,None)
                post=http(path,method="POST")
                assert post[0]==405 and post[2:]==(None,None,b"")
            assert http(fixture.select(f"[{get_filter('lab.code','stable')}]"))[:4]==(501,"application/json",None,None)
            set_config({"bad":{**stable,"expression":"."}})
            assert http(fixture.CATALOG)==catalog
            for name,body in bodies.items():
                assert http(fixture.CATALOG+"/"+name)==(200,"application/json",name,digest,body)
        fixture.refuse(root,[*native,"--skip-policies"],env,"could not evaluate CUE serve view")
        policy=c/"testdata/package-policy"
        fixture.refuse(root,[*native,"--cue-policy-file",policy/"policy.cue","--cue-file",policy/"registry.cue",
                            "--cue-file",policy/"violations.cue"],env,"forbidden_required_metric_attribute")
        set_config(configs)
        # The full compiled startup vet and export can exceed the ordinary 45s
        # refusal watchdog on this exact 51-match model. A timeout still fails.
        fixture.refuse(root,[*native,"--skip-policies","--cue-file",overflow],env,"(51 > 50)",timeout=90)
        print("Same-role surface, frozen metric matches, no receipt on rejected requests, and policy-first/no-bind verified.")


if __name__ == "__main__":
    main()
