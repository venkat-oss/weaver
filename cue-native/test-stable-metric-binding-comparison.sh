#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
source = here.parent / "tests/v2_check_baseline"
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
cue = oracle["executable"](os.environ.get("CUE", "cue"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"], "not pinned stock"
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"

with TemporaryDirectory(prefix="weaver-stable-metric-comparison-") as tmp:
    work = Path(tmp)
    config = work / "weaver.toml"
    config.touch()
    policy = work / "policy.cue"
    policy.write_text("package registry\npackagePolicy: legacy_stable_metric_binding_comparison: true\n")
    rego = source / "next/comparison_after_resolution_error.rego"

    def model(label, attr_states, bindings, metric_stability="development"):
        folder = work / label
        folder.mkdir()
        (folder / "test.yaml").write_text(json.dumps({
            "file_format": "definition/2",
            "attributes": [dict(key=key, type="string", brief="Bound key.", stability=stability)
                           for key, stability in attr_states.items()],
            "metrics": [dict(name="demo.metric", instrument="gauge", unit="1", brief="A metric.",
                             stability=metric_stability, requirement_level="recommended",
                             attributes=[dict(ref=key, requirement_level=level)
                                         for key, level in bindings.items()])]
                       if bindings is not None else [],
        }))
        return folder

    stable = {"demo.z": "stable", "demo.a": "stable", "demo.weak": "development"}
    prior = model("before", stable, {"demo.z": "opt_in", "demo.a": "recommended", "demo.weak": "required"})
    # Retained but downgraded a; removed opt-in z. Ignore unstable weak
    # even though its original binding was required.
    changed = model("changed", {**stable, "demo.a": "development"}, {"demo.a": "required"})
    retained = model("retained", stable, {"demo.z": "recommended", "demo.a": "opt_in"}, "stable")
    gone = model("gone", stable, None)

    def imported_file(label, data):
        exported = subprocess.check_output([cue, "export", here / "registry.cue",
            here / "import-v2.cue", data, "-l", "source:", "-e", "registry"], timeout=20)
        file = work / f"{label}.cue"
        decoded = json.loads(exported)
        assert isinstance(decoded, dict)
        file.write_bytes(b"package registry\nregistry: " + exported)
        return file

    def findings(process, code):
        assert process.returncode == code, process
        raw = process.stdout.decode().strip()
        return [row["error"]["violation"] for row in json.loads(raw or "[]")
                if "violation" in row["error"]]

    def use_case(label, base, head, result, use_external=False):
        baseline = imported_file(f"{label}-base", base / "test.yaml")
        candidate = imported_file(f"{label}-head", head / "test.yaml")
        opt = ["-p", rego] if use_external else []
        legacy = subprocess.run([stock, "--quiet", "--config", config, "registry", "check", "--v2",
            "-r", head, "--baseline-registry", base, *opt, "--diagnostic-format", "json",
            "--diagnostic-stdout"], cwd=work, capture_output=True, timeout=25)
        stock_findings = findings(legacy, result)
        assert len(stock_findings) == result, stock_findings
        base_facts = subprocess.check_output([cue, "export", here / "registry.cue",
            here / "policy-baseline.cue", baseline, "-e", "policyBaselineFacts"], timeout=20)
        facts = work / f"{label}-facts.cue"
        facts.write_bytes(b"package registry\n_policyBaselineFacts: close(" + base_facts.strip() + b")\n")
        base_args = [here / (f + ".cue") for f in ("registry", "materialized", "package-policy")]
        base_args += [candidate, policy]
        gates = json.loads(subprocess.check_output([cue, "export", *base_args, "-e", "policyPreflight"], timeout=20))
        assert gates["required_baseline_rules"] == ["legacy_stable_metric_binding_comparison"]
        subprocess.run([cue, "vet", "-c", *base_args, facts], check=True, timeout=20)
        native_findings = json.loads(subprocess.check_output(
            [cue, "export", *base_args, facts, "-e", "packageFindings"], timeout=20))
        complete = [{"type": "PolicyFinding", "signal_type": None, "signal_name": None, **row}
                    for row in native_findings]
        assert complete == stock_findings, (complete, stock_findings)
        if candidate_host := os.getenv("WEAVER_CLI"):
            binary = oracle["executable"](candidate_host)
            call = [binary, "--quiet", "--config", config, "registry", "check", "--v2",
                    "--cue-file", candidate, "--cue-policy-file", policy,
                    "--diagnostic-format", "json", "--diagnostic-stdout"]
            native = subprocess.run([*call, "--cue-baseline-file", baseline], cwd=work,
                                    capture_output=True, timeout=30)
            assert findings(native, result) == stock_findings, native
            for flags in ([], ["--cue-file", facts]):
                refused = subprocess.run([*call, *flags], cwd=work, capture_output=True, timeout=30)
                assert refused.returncode == 1, refused
                assert b"legacy_stable_metric_binding_comparison_requires_CUE_baseline" in refused.stdout, refused

    use_case("pristine", source / "base", source / "next", 1)
    use_case("stable-removed-or-downgraded", prior, changed, 1, use_external=True)
    use_case("requirement-only", prior, retained, 0, use_external=True)
    use_case("whole-metric-removed", prior, gone, 0, use_external=True)
print("Stable metric binding comparison matches pinned Weaver's pristine custom Regorus workflow.")
PY
