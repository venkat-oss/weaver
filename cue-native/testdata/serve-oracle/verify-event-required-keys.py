#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock/CUE and optional same-role frozen HTTP event contract check."""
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
    required = {"lab.zeta": "required", "lab.alpha": "required",
                "lab.if": {"conditionally_required": "When applicable."}, "lab.optional": "opt_in"}
    def event(stability, bindings, exclude=None):
        value = dict(stability=stability, brief="Fixture event.", requirement_level="opt_in",
                     attributes={k: {"requirement_level": v} for k, v in bindings.items()})
        if exclude is not None:
            value["annotations"] = {"dependency_resolution": {"exclude": exclude}}
        return value
    events = {
        "app.completed": event("stable", required, False),
        "app.empty": event("stable", {}),
        "app.started": event("development", {"lab.alpha": "required"}),
        "app.private": event("stable", {"lab.zeta": "required"}, True),
        "application.lookalike": event("stable", {}),
    }
    cases = {
        "stable-app": ("app", "stable", [
            dict(name="app.completed", required_attributes=["lab.alpha", "lab.zeta"], stability="stable"),
            dict(name="app.empty", required_attributes=[], stability="stable")]),
        "development-app": ("app", "development", [
            dict(name="app.started", required_attributes=["lab.alpha"], stability="development")]),
        "empty-app": ("missing", "stable", []),
    }
    configs = {name: dict(source="event-required-keys", namespace=namespace, stability=stability)
               for name, (namespace, stability, _) in cases.items()}
    schema = "https://example.test/event-required-keys/1.0.0"
    with tempfile.TemporaryDirectory(prefix="weaver-event-required-http-") as scratch:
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
        attrs = {k: attr for k in required}
        def yaml_event(name, original):
            row = {"name": name, **original}
            row["attributes"] = [{"ref": k, **v} for k, v in row["attributes"].items()]
            return row
        (src/"events.yaml").write_bytes(codec({"file_format": "definition/2",
            "attributes": [dict(key=k, **a) for k, a in attrs.items()],
            "events": [yaml_event(k, v) for k, v in events.items()]}))
        manifest.write_bytes(b"package registry\npublication: " + codec(dict(schema_url=schema, stability="stable")))
        model.write_bytes(b"package registry\nregistry: " + codec(dict(attributes=attrs, events=events)))
        def set_config(value):
            conf.write_bytes(b"package view\nviews: " + codec(value))
        def export(*args):
            return subprocess.run([cue, "export", "--out", "json", *args], cwd=root, env=env,
                                  capture_output=True, timeout=55)
        def browse(*args):
            return export("-e", "serveCallerViewResults", c/"registry.cue", c/"package.cue",
                          c/"serve-browse.cue", c/"serve-caller-views.cue", manifest, model, lowered, *args)
        def get_filter(namespace, stability):
            return (f'.registry.events[] | select(.stability == "{stability}" and '
                    f'(.name | startswith("{namespace}.")) and .annotations.dependency_resolution.exclude != true) | '
                    '{name, required_attributes: ((.attributes // []) | '
                    'map(select(.requirement_level == "required") | .key) | sort), stability}')
        def cli(exe, *flags):
            return [exe, "--config", cfg, "serve", *flags]
        bodies = {}
        with fixture.serving(root, cli(stock,"--skip-policies","-r",src), env, False) as http:
            for name, (namespace, stability, expected) in cases.items():
                jq = get_filter(namespace, stability)
                row = http(fixture.select(f"[{jq}] | sort_by(.name)"))
                assert row == (200, "application/json", None, None, codec(expected)), (name,row)
                bodies[name] = row[4]
                if len(expected) == 1:
                    assert http(fixture.select(jq))[4] == row[4][1:-1]
            assert "app.private" in json.loads(http(fixture.select("[.registry.events[] | .name]"))[4])
        set_config(configs)
        result = export(c/"serve-caller-view-config.cue", conf)
        assert result.returncode == 0 and json.loads(result.stdout) == {"views": configs}, result
        lowered.write_text("package registry\n_serveCallerViews: close({\n" + "\n".join(
            json.dumps(name)+": close("+codec(v).decode()+")" for name,v in configs.items())+"\n})\n")
        result = browse()
        assert result.returncode == 0 and {k: codec(v) for k,v in json.loads(result.stdout).items()} == bodies, result
        stable = configs["stable-app"]
        for bad in [{k:v for k,v in stable.items() if k!="namespace"},
                    {**stable,"namespace":"app.*"}, {**stable,"namespace":"app.nested"},
                    {**stable,"expression":".registry"}, {**stable,"include_private":True}]:
            set_config({"invalid":bad})
            result = export(c/"serve-caller-view-config.cue", conf)
            assert result.returncode and not result.stdout, result
        def widen(n):
            kv={f"lab.key{i:02d}":"required" for i in range(n)}
            overflow.write_bytes(b"package registry\nregistry: " + codec(dict(
                attributes={key:attr for key in kv}, events={"app.wide":event("stable",kv)})))
        widen(32)
        result = browse(overflow)
        assert result.returncode == 0 and len(json.loads(result.stdout)["stable-app"][-1]["required_attributes"])==32, result
        widen(33)
        result = browse(overflow)
        assert result.returncode and not result.stdout and b"(33 > 32)" in result.stderr, result
        print("Stock/CUE event required keys match at 0/1/2; 32 keys pass, 33 fail, malformed selectors refuse.")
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
            assert http(fixture.select(f"[{get_filter('app','stable')}]"))[:4]==(501,"application/json",None,None)
            set_config({"bad":{**stable,"expression":"."}})
            assert http(fixture.CATALOG)==catalog
            for name,body in bodies.items():
                assert http(fixture.CATALOG+"/"+name)==(200,"application/json",name,digest,body)
        fixture.refuse(root,[*native,"--skip-policies"],env,"could not evaluate CUE serve view")
        policy=c/"testdata/package-policy"
        fixture.refuse(root,[*native,"--cue-policy-file",policy/"policy.cue","--cue-file",policy/"registry.cue",
                            "--cue-file",policy/"violations.cue"],env,"forbidden_required_metric_attribute")
        set_config(configs)
        fixture.refuse(root,[*native,"--skip-policies","--cue-file",overflow],env,"(33 > 32)")
        print("Same-role surface, frozen event keys, no receipt on rejected requests, and policy-first/no-bind verified.")


if __name__ == "__main__":
    main()
