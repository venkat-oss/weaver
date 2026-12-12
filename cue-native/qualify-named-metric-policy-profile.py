#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock/CUE oracle and optional compiled named-profile CLI checks."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
NAMES = ("naming_convention_metric_brief_period", "naming_convention_metric_namespace_collision")
TOOL_PINS = ("480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
             "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297")
REGO = {
    "metric_brief_format.rego": "c3fc2444912c2dca55e7e6ea9fa5866be9f9f461fc93b37b8d128b65f8b6c1c2",
    "metrics_collisions.rego": "b99c017b164d0dff29efcd960934d548089517487cc47741cae6100c7484a9f8",
}


def main(stock, cue, packages, *compiled):
    for role, expected in zip((stock, cue), TOOL_PINS, strict=True):
        with role.open("rb") as f:
            assert hashlib.file_digest(f, "sha256").hexdigest() == expected
    assert len(compiled) in (0, 2)
    if compiled:
        assert not compiled[0].samefile(compiled[1]) and all(not b.samefile(stock) for b in compiled)
    source = (HERE / "testdata/fixed-metric-naming-profile/model.yaml").read_text()
    source_code = (HERE.parent / "src/registry/check/fixed_profile.rs").read_text()
    encoded, = re.findall(r'"(package registry\\nresolvedRegistry: dependencies: [^"]+)"', source_code)
    scope_text = json.loads('"' + encoded + '"')
    profile = HERE / "profiles/metric-naming.cue"

    def rows(p):
        return [r["error"] for r in json.loads(p.stderr or b"[]")]

    def full_findings(p, status, provenance=None):
        assert p.returncode == status and not p.stdout, p
        found = [row for row in rows(p) if "violation" in row]
        if provenance is not None:
            assert all(row["provenance"] == provenance for row in found), found
        return sorted(({k: v for k, v in row["violation"].items() if k != "type"} for row in found),
                      key=lambda row: row["id"])

    with tempfile.TemporaryDirectory(prefix="weaver-named-profile-") as tmp:
        root = Path(tmp)
        env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
        env.update(PATH=f"{cue.parent}:{env['PATH']}", HOME=tmp, NO_COLOR="1", CUE_REGISTRY="none",
                   GOMAXPROCS="2", GOMEMLIMIT="400MiB")
        cfg = root / "empty.toml"
        cfg.touch()
        rego = root / "rules"
        rego.mkdir()
        authored = root / "authored"
        authored.mkdir()
        scope = root / "local_scope.cue"
        scope.write_text(scope_text)
        bound = root / "source_bound.cue"
        bound.write_text("package registry\n_verifiedStagedPublicGroupImports: []\n")
        for name, pin in REGO.items():
            b = subprocess.check_output(["git", "-C", packages, "show",
                "40f160908195fe8042daeaddfdc6e7e2036aa986:policies/check/naming_conventions/" + name])
            assert hashlib.sha256(b).hexdigest() == pin
            (rego / name).write_bytes(b)

        def call(*args):
            return subprocess.run(args, cwd=root, env=env, timeout=25, capture_output=True)

        def registry(bin, *args, config=cfg, global_args=()):
            return call(bin, "--quiet", "--config", config, *global_args, "registry", "check",
                        "--diagnostic-format", "json", *args)

        def model(raw, name):
            path = authored / "model.yaml"
            path.write_text(raw)
            r = call(cue, "export", HERE/"registry.cue", HERE/"import-v2.cue", path, "-l", "source:", "-e", "registry")
            assert r.returncode == 0, r
            out = root / (name + ".cue")
            out.write_bytes(b"package registry\nregistry: " + r.stdout)
            return out

        result = {}
        models = {}
        core = [HERE/f"{f}.cue" for f in ("registry", "materialized", "package-policy")] + [profile, bound]
        for name, raw, wanted in [
            ("both", source, NAMES),
            ("brief_only", source.replace("demo.requests.current", "demo.requests_current"), NAMES[:1]),
            ("namespace_only", source.replace("brief: Requests observed\n", "brief: Requests observed.\n"), NAMES[1:]),
            ("allow", source.replace("demo.requests.current", "demo.requests_current").replace(
                "brief: Requests observed\n", "brief: Requests observed.\n"), ()),
        ]:
            m = models[name] = model(raw, name)
            before = m.read_bytes()
            legacy = registry(stock, "--v2", "-r", authored, "-p", rego)
            facts = full_findings(legacy, int(bool(wanted)))
            assert tuple(row["id"] for row in facts) == wanted
            assert full_findings(registry(stock, "--v2", "-r", authored), 0) == []
            frozen = root / "fixed_profile_model.cue"
            frozen.write_bytes(before)
            p = call(cue, "vet", "-c", *core, scope, frozen)
            assert p.returncode == 0 and not p.stdout, p
            f = call(cue, "export", *core, scope, frozen, "-e", "packageFindings")
            assert f.returncode == 0 and sorted(json.loads(f.stdout), key=lambda row: row["id"]) == facts, f
            for bin in compiled:
                p = registry(bin, "--v2", "--cue-file", m, "--cue-policy-profile", "metric-naming")
                assert full_findings(p, int(bool(wanted)), "builtin:metric-naming") == facts, p
                # No named profile is never equivalent to enabling it silently.
                p = registry(bin, "--v2", "--cue-file", m, "--skip-policies")
                assert full_findings(p, 0) == []
            assert m.read_bytes() == before
            result[name] = list(wanted)

        controls = [
            ("unexpected-policy", '\npackagePolicy: name_format: true\n'),
            ("disable-policy", '\npackagePolicy: metric_brief_period: false\n'),
            ("additional-rule", '\npackagePolicy: forbidden_required_metric_attributes: "demo.y": true\n'),
            ("dependency-mode", '''
registry: attribute_dependency: "https://example.test/profile-provider/1.0.0"
dependencyInputs: attributeProvider: {
    schema_url: "https://example.test/profile-provider/1.0.0"
    attributes: "demo.ext": {type: "string", brief: "External attribute.", stability: "stable"}
}
'''),
        ]
        for label, add in controls:
            invalid = root / (label + ".cue")
            invalid.write_bytes(models["both"].read_bytes() + add.encode())
            if label == "dependency-mode":
                old = call(cue, "vet", "-c", *core, invalid)
                assert old.returncode == 0, old  # Existing CUE policy route admits this resolved local provider.
            bad = call(cue, "vet", "-c", *core, scope, invalid)
            assert bad.returncode != 0 and not bad.stdout, bad
            for bin in compiled:
                bad = registry(bin, "--v2", "--cue-file", invalid, "--cue-policy-profile", "metric-naming")
                assert full_findings(bad, 1) == [], bad
            result[label] = "refused before findings"

        if compiled:
            link = root / "symbolic.cue"
            link.symlink_to(models["both"])
            fifo = root / "nonregular.cue"
            os.mkfifo(fifo)
        for bin in compiled:
            for source_path in (link, fifo):
                refused = registry(bin, "--v2", "--cue-file", source_path,
                                   "--cue-policy-profile", "metric-naming")
                assert full_findings(refused, 1) == [], refused
            m = models["both"]
            known = ("--v2","--cue-file",m,"--cue-policy-profile","metric-naming")
            for flags in (("-p",rego),("--skip-policies=false",),("--display-policy-coverage=false",),
                          ("--policy-timeout","1s"),("--follow-symlinks=false",),
                          ("--cue-policy-file",profile),("--cue-baseline-file",m)):
                p = registry(bin,*known,*flags)
                assert p.returncode != 0 and not p.stdout and not any(n.encode() in p.stderr for n in NAMES),p
            for content in ('[policy]\npaths=[]\n','[policy]\nskip=false\n',
                            '[policy]\nfinding_filters=[]\n',
                            f'[check]\ncue_policy_file={json.dumps(str(profile))}\n',
                            '[check]\nunknown_profile_option=true\n'):
                bad_cfg=root/"legacy.toml"
                bad_cfg.write_text(content)
                p=registry(bin,*known,config=bad_cfg)
                assert full_findings(p,1)==[],p
            p=registry(bin,*known,global_args=("--future",))
            assert full_findings(p,1)==[]
            p=registry(bin,"--cue-file",m,"--cue-policy-profile","metric-naming")
            assert full_findings(p,1)==[]
            p=registry(bin,*known,"--cue-file",models["allow"])
            assert full_findings(p,1)==[]
        print(json.dumps(dict(cases=result,compiledNamedProfileRan=bool(compiled)),sort_keys=True))


if __name__ == "__main__":
    main(*(Path(x).resolve() for x in sys.argv[1:]))
