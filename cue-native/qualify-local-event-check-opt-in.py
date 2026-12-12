#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pinned stock + CUE admission proof. WEAVER_CLI opts into actual compiled CLI tests."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

import yaml

BASE = Path(__file__).resolve().parent
CUE_SHA = "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
STOCK_SHA = "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba"


def main():
    stock, cue = (Path(os.environ[key]).resolve() for key in ("WEAVER", "CUE"))
    for path, want in ((stock, STOCK_SHA), (cue, CUE_SHA)):
        with path.open("rb") as fd:
            assert hashlib.file_digest(fd, "sha256").hexdigest() == want
    candidate = os.getenv("WEAVER_CLI")
    if candidate:
        candidate = Path(candidate).resolve(strict=True)
        assert candidate != stock
    fixture = (BASE / "testdata/events/model.yaml").read_text()
    marker = "  - name: app.completed\n"
    explicit = fixture.replace(marker, marker + "    requirement_level: recommended\n", 1)
    assert fixture != explicit
    manifest = "schema_url: https://example.test/local-event/1.0.0\nstability: stable\n"
    stamped = "file_format: definition_manifest/2.0\n" + manifest
    with tempfile.TemporaryDirectory(prefix="weaver-local-event-check-opt-in-") as tmp:
        root = Path(tmp)
        conf = root / "empty.toml"
        conf.touch()
        bound = root / "bound.cue"
        bound.write_text("package registry\n_verifiedStagedPublicGroupImports: []\n")
        env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
        env.update(PATH=f"{cue.parent}:{env['PATH']}", HOME=tmp, NO_COLOR="1",
                   CUE_REGISTRY="none", GOMAXPROCS="2", GOMEMLIMIT="400MiB")
        contract = [BASE / (n + ".cue") for n in ("registry", "materialized", "import-v2",
                      "directory-check", "directory-manifest", "check-requirement-warning-pilot",
                      "local-event-check-admission")]
        def run(*args):
            return subprocess.run(args, env=env, cwd=root, capture_output=True, timeout=25)
        def make(name, source, manifest_body=stamped):
            p = root / name
            p.mkdir()
            (p / "model.yaml").write_text(source)
            (p / "manifest.yaml").write_text(manifest_body)
            return p
        def call(binary, src, *flags, cfg=conf):
            return run(binary, "--quiet", "--config", cfg, "registry", "check", "--v2",
                       "-r", src, "--diagnostic-format", "json", *flags)
        def vet(src):
            wire = root / "facts.cue"
            wire.write_text("package registry\n_directoryDefinitions: " +
                json.dumps({p.name: [yaml.safe_load(p.read_text())] for p in src.glob("model*.yaml")}) +
                "\n_directoryManifests: " + json.dumps([yaml.safe_load((src/"manifest.yaml").read_text())]))
            return (*contract, bound, wire)
        for key, raw, man, missing in (
            ("omission", fixture, stamped, ["event.app.completed"]),
            ("unstamped", fixture, manifest, ["event.app.completed"]),
            ("explicit", explicit, stamped, []),
        ):
            src = make(key, raw, man)
            expected = call(stock, src)
            assert expected.returncode == 0 and not expected.stdout, expected
            diagnostics = json.loads(expected.stderr)
            groups = [
                w["group_id"]
                for row in diagnostics
                if (w := row["error"].get("FailToResolveDefinition", {}).get("MissingRequirementLevelWarning"))
            ]
            assert groups == missing
            args = vet(src)
            result = run(cue, "vet", "-c", *args)
            assert result.returncode == 0, result
            fact = run(cue, "export", *args, "-e", "checkRequirementWarningPilot")
            assert fact.returncode == 0 and json.loads(fact.stdout) == {"file":"model.yaml", "missing":missing}, fact
            if candidate:
                got = call(candidate, src, "--cue-local-event-check")
                assert (got.returncode, got.stdout, got.stderr) == (
                    expected.returncode, expected.stdout, expected.stderr), (got, expected)
            assert (src/"model.yaml").read_text() == raw
        for key, raw, stock_exit in (
            ("dangling", fixture.replace("ref: app.status", "ref: app.absent"), 1),
            ("unsupported-null", fixture.replace(marker, marker+"    requirement_level: null\n",1), 0),
            ("narrow-binding", fixture.replace("        requirement_level: required\n","",1), 0),
            ("narrow-annotation", fixture.replace(marker, marker+"    annotations: {}\n",1), 0),
        ):
            src = make(key, raw)
            expect = call(stock, src)
            assert expect.returncode == stock_exit, expect
            assert (r := run(cue, "vet", "-c", *vet(src))).returncode != 0 and not r.stdout, r
            if candidate:
                got = call(candidate, src, "--cue-local-event-check")
                assert got.returncode == 1 and not got.stdout and b"MissingRequirementLevelWarning" not in got.stderr, got
        src = make("single-directory-policy", fixture)
        (src / "registry-policy.cue").write_text("package rules\npackagePolicy: metric_brief_period: true\n")
        assert call(stock, src).returncode == 0
        if candidate:
            assert (got := call(candidate, src, "--cue-local-event-check")).returncode == 1 and not got.stdout
            assert b"sidecar" in got.stderr and b"MissingRequirementLevelWarning" not in got.stderr
        rego = """package after_resolution
import rego.v1
deny contains {"id": "local_event_guard", "level": "violation", "message": "local policy"} if {
    some e in input.registry.events
    e.name == "app.completed"
}
"""
        src = make("root-rego", fixture)
        (src / "local.rego").write_text(rego)
        assert (expected := call(stock, src)).returncode == 1 and b"local_event_guard" in expected.stderr
        if candidate:
            got = call(candidate, src, "--cue-local-event-check")
            assert got.returncode == 1 and not got.stdout and b"local_event_guard" not in got.stderr, got
            # Effective policy config, even in the absence of a -p argument.
            clean = root / "omission"
            cfg = root / "custom.toml"
            cfg.write_text(f'[policy]\npaths = [{json.dumps(str(src / "local.rego"))}]\n')
            got = call(candidate, clean, "--cue-local-event-check", cfg=cfg)
            assert got.returncode == 1 and not got.stdout and b"policy overrides" in got.stderr, got
            got = call(candidate, clean, "--cue-local-event-check", "--skip-policies")
            assert got.returncode == 1 and b"policy overrides" in got.stderr, got
    print("Stock/CUE authored proof passed; compiled opt-in checks " + ("passed" if candidate else "not run"))


if __name__ == "__main__":
    main()
