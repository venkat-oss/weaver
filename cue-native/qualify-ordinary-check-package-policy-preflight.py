#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Test-only policy admission. Does not run the Weaver CLI or publish artifacts."""
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile

MODEL = Path(__file__).with_name("ordinary-check-package-policy-preflight.cue")
CUE_SHA = "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"


def observe(root):
    """Inventory fixture entries without following links. Not a live snapshot API."""
    observed = {"entries": {}, "snapshot_inventory": "complete"}
    def walk(p):
        for item in sorted(p.iterdir()):
            mode = item.lstat().st_mode
            kind = ("file" if stat.S_ISREG(mode) else "directory" if stat.S_ISDIR(mode)
                    else "symlink" if stat.S_ISLNK(mode) else "other")
            observed["entries"][item.relative_to(root).as_posix()] = kind
            if kind == "directory":
                walk(item)
    try:
        if not stat.S_ISDIR(root.lstat().st_mode):
            observed["snapshot_inventory"] = "unknown"
        else:
            walk(root)
    except OSError:
        observed["snapshot_inventory"] = "unknown"
    return observed


def evaluate(cue, work, inputs):
    path = work / "observations.json"
    path.write_text(json.dumps({"input": inputs}))
    sources = [MODEL.resolve(), path]
    env = {**os.environ, "CUE_REGISTRY": "none", "GOMAXPROCS": "2"}
    vetted = subprocess.run([cue, "vet", "-c", *sources], capture_output=True,
                            cwd=work, env=env, timeout=15)
    if vetted.returncode:
        assert not vetted.stdout
        return None
    result = subprocess.run([cue, "export", *sources, "-e", "receipt"],
                            check=True, capture_output=True, cwd=work, env=env, timeout=15)
    return json.loads(result.stdout)


def main():
    cue = Path(os.environ["CUE"]).resolve()
    with cue.open("rb") as f:
        assert hashlib.file_digest(f, "sha256").hexdigest() == CUE_SHA
    known = dict(known=True, skip=False, path_count=0, coverage=False,
                 explicit_timeout=False, finding_filter_count=0,
                 explicit_cue_policy=False, baseline=False)
    cases = [
        ("ordinary", {}, {}, {}, []),
        ("empty", {}, {}, {"entries": {}}, ["NoAuthoredModel"]),
        ("manifest_only", {}, {}, {"entries": {"manifest.yml": "file"}}, ["NoAuthoredModel"]),
        ("explicit_skip", {}, {"skip": True}, {}, ["ExplicitSkipSemantics"]),
        ("effective_config_paths", {}, {"path_count": 1}, {}, ["EffectiveLegacyPolicyPaths"]),
        ("effective_policy_unconfirmed", {}, {"known": False}, {}, ["EffectivePolicyUnconfirmed"]),
        ("coverage", {}, {"coverage": True}, {}, ["LegacyPolicyControls"]),
        ("explicit_timeout", {}, {"explicit_timeout": True}, {}, ["LegacyPolicyControls"]),
        ("finding_filter", {}, {"finding_filter_count": 1}, {}, ["LegacyPolicyControls"]),
        ("semantic_baseline", {}, {"baseline": True}, {}, ["BaselineRoute"]),
        ("explicit_native_route", {}, {"explicit_cue_policy": True}, {}, ["ExplicitCUEPolicyRoute"]),
        ("implicit_flat", {"local.rego": "package after_resolution"}, {}, {},
         ["ImplicitLegacyPolicy", "OutsideFlatInventory"]),
        ("implicit_nested", {"policies/local.rego": "package after_resolution"}, {}, {},
         ["ImplicitLegacyPolicy", "OutsideFlatInventory"]),
        ("implicit_cue", {"registry-policy.cue": "package audit"}, {}, {},
         ["DirectoryCUEPolicy", "OutsideFlatInventory"]),
        ("linked_policy", {"local.rego": None}, {}, {}, ["OutsideFlatInventory"]),
        ("unconfirmed_inventory", {}, {}, {"snapshot_inventory": "unknown"}, ["InventoryUnconfirmed"]),
        ("unsupported_source", {}, {}, {"local_source": "other"}, ["UnsupportedSource"]),
    ]
    with tempfile.TemporaryDirectory(prefix="weaver-preflight-probe-") as scratch:
        work = Path(scratch)
        for name, files, config_overrides, overrides, expected in cases:
            src = work / name
            src.mkdir()
            (src / "model.yaml").write_text("file_format: definition/2\n")
            for file_name, body in files.items():
                file = src / file_name
                file.parent.mkdir(parents=True, exist_ok=True)
                if body is None:
                    file.symlink_to("model.yaml")
                else:
                    file.write_text(body)
            before = observe(src)
            def source_payloads():
                return {name: (os.readlink(src / name) if kind == "symlink" else
                               hashlib.sha256((src / name).read_bytes()).hexdigest())
                        for name, kind in observe(src)["entries"].items()
                        if kind in {"file", "symlink"}}
            payloads = source_payloads()
            for command in ("check", "package"):
                result = evaluate(cue, work, {**before, "command": command,
                    "local_source": "flat_v2", "effective": {**known, **config_overrides}, **overrides})
                assert result == dict(command=command, reasons=expected,
                      eligible_for_oracle=not expected, runtime_dispatch=False), (name,result)
                assert not (work/"package-output").exists() and observe(src) == before
                assert source_payloads() == payloads
        for altered in (
            {**known,"inferred_untrusted":True},
            {k:v for k,v in known.items() if k != "known"},
            {**known,"path_count":-1},
        ):
            assert evaluate(cue, work, {"command":"package","snapshot_inventory":"complete",
                "entries":{},"local_source":"flat_v2","effective":altered}) is None
    print("34 policy-admission cases and three malformed controls passed, no runtime dispatch")


if __name__ == "__main__":
    main()
