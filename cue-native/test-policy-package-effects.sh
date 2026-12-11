#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

here = Path.cwd()
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
cue = oracle["executable"](os.environ.get("CUE", "cue"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
packages = Path(os.environ["WEAVER_PACKAGES"]).resolve(strict=True)
pin = "40f160908195fe8042daeaddfdc6e7e2036aa986"
fixture = "policies/check/naming_conventions"
finding_id = "naming_convention_metric_brief_period"

def pinned(path):
    return subprocess.check_output(["git", "-C", packages, "show", f"{pin}:{fixture}/{path}"], timeout=20)


with TemporaryDirectory(prefix="weaver-policy-package-effects-") as tmp:
    work = Path(tmp)
    reg = work / "registry"
    reg.mkdir()
    (reg / "model.yaml").write_bytes(pinned("tests/metric_brief_period/current/model.yaml"))
    (reg / "manifest.yaml").write_text(
        "file_format: definition_manifest/2.0\nschema_url: https://example.test/metric-check/1.0.0\n"
    )
    policy = work / "metric_brief_format.rego"
    policy.write_bytes(pinned(policy.name))
    config = work / "weaver.toml"
    config.touch()
    configured = work / "configured.toml"
    configured.write_text("[policy]\npaths = [" + json.dumps(str(policy)) + "]\n")
    filters = ("[[policy.finding_filters]]\n"
        f'exclude = ["{finding_id}"]\nsignal_type = "metric"\nsignal_names = ["test.metric"]\n')
    filtered = work / "filtered.toml"
    filtered.write_text(configured.read_text() + filters)
    filters_only = work / "filters-only.toml"
    filters_only.write_text(filters)
    sentinel = b"do not replace\n"

    def invoke(binary, source, output, *flags, cfg=config):
        return subprocess.run([binary, "--quiet", "--config", cfg, "registry", "package", "--v2",
            "--resolved-registry-uri", "resolved.yaml", "--diagnostic-format", "json",
            "--diagnostic-stdout", "-r", source, "-o", output, *flags],
            cwd=work, capture_output=True, timeout=30)

    def policy_findings(result, status):
        assert result.returncode == status, result
        return [row["error"]["violation"] for row in json.loads(result.stdout or b"[]")
                if "violation" in row["error"]]

    clean = work / "stock-default"
    assert policy_findings(invoke(stock, reg, clean), 0) == []
    resolved = (clean / "resolved.yaml").read_bytes()
    assert resolved != sentinel
    assert (clean / "manifest.yaml").is_file()

    # Explicit, configured, and discovered policies all deny before any write.
    auto = work / "with-policy"
    shutil.copytree(reg, auto)
    (auto / "policies").mkdir()
    (auto / "policies" / policy.name).write_bytes(policy.read_bytes())
    missing = work / "missing-parent" / "pkg"
    occupied = work / "occupied"
    occupied.mkdir()
    snapshots = {}
    for name in ("manifest.yaml", "resolved.yaml"):
        path = occupied / name
        path.write_bytes(sentinel)
        snapshots[name] = (path.stat().st_ino, path.stat().st_mtime_ns)

    def preserved():
        for name, identity in snapshots.items():
            path = occupied / name
            assert (path.stat().st_ino, path.stat().st_mtime_ns) == identity
            assert path.read_bytes() == sentinel

    def denied(binary, source, *flags, cfg=config):
        findings = [policy_findings(invoke(binary, source, dest, *flags, cfg=cfg), 1)
                    for dest in (missing, occupied)]
        assert findings[0] == findings[1] and len(findings[0]) == 1, findings
        assert findings[0][0]["id"] == finding_id, findings
        assert not missing.parent.exists()
        preserved()
        return findings[0]

    pinned_result = denied(stock, reg, "--policy", policy)
    assert denied(stock, reg, cfg=configured) == pinned_result
    assert denied(stock, auto) == pinned_result

    # Explicit policy skip and a scoped finding filter have distinct meanings:
    # both allow this pinned case, but native should not silently drop filters.
    for label, args, cfg in (("skip", ("--skip-policies",), configured), ("filter", (), filtered)):
        out = work / label
        assert policy_findings(invoke(stock, reg, out, *args, cfg=cfg), 0) == []
        assert (out / "resolved.yaml").read_bytes() == resolved

    # V2 warns and publishes for before_resolution-only Rego. A custom
    # after_resolution deny with "information" is still a policy failure;
    # the finding label does not change the diagnostic-level exit.
    stage_policy = work / "before.rego"
    stage_policy.write_text("package before_resolution\nimport rego.v1\n"
                            'deny contains {"id": "before_fixture", "level": "violation", "message": "Ignored by V2."}\n')
    warning_out = work / "before-warning"
    warning = invoke(stock, reg, warning_out, "--policy", stage_policy)
    assert policy_findings(warning, 0) == []
    assert b"BeforeResolutionUnsupported" in warning.stdout, warning
    assert {file.name for file in warning_out.iterdir()} == {"manifest.yaml", "resolved.yaml"}
    informational = work / "informational.rego"
    informational.write_text(policy.read_text().replace('"level": "violation"', '"level": "information"'))
    info = policy_findings(invoke(stock, reg, missing, "--policy", informational), 1)
    assert len(info) == 1 and info[0]["level"] == "information", info
    assert not missing.parent.exists()

    # Output failure is not a policy denial. Stock may write the resolved
    # artifact before discovering that the manifest destination is blocked.
    partial = work / "stock-partial-output"
    partial.mkdir()
    (partial / "manifest.yaml").mkdir()
    (partial / "resolved.yaml").write_bytes(sentinel)
    failed = invoke(stock, reg, partial)
    assert failed.returncode == 1, failed
    assert (partial / "resolved.yaml").read_bytes() == resolved
    assert (partial / "manifest.yaml").is_dir()

    model = subprocess.check_output(
        [cue, "export", here / "registry.cue", here / "import-v2.cue", reg / "model.yaml",
         "-l", "source:", "-e", "registry"], timeout=20)
    imported = work / "model.cue"
    imported.write_bytes(b"package registry\nregistry: " + model)
    native_policy = work / "native-policy.cue"
    native_policy.write_text("package registry\npackagePolicy: metric_brief_period: true\n")
    findings = json.loads(subprocess.check_output(
        [cue, "export", here / "registry.cue", here / "materialized.cue",
         here / "package-policy.cue", imported, native_policy, "-e", "packageFindings"], timeout=20))
    assert [{"type": "PolicyFinding", **row} for row in findings] == pinned_result

    if candidate := os.getenv("WEAVER_NO_REGO_CLI"):
        native = oracle["executable"](candidate)
        native_default = work / "native-default"
        assert policy_findings(invoke(native, reg, native_default), 0) == []
        assert oracle["decode"](cue, native_default / "resolved.yaml") == oracle["decode"](cue, clean / "resolved.yaml")
        sidecar = reg / "registry-policy.cue"
        sidecar.write_text("package registry\npackagePolicy: metric_brief_period: true\n")
        assert denied(native, reg) == pinned_result
        failed = invoke(native, reg, missing, cfg=filters_only)
        assert failed.returncode == 1 and not missing.parent.exists(), failed
        assert b"does not accept these registry, resolution, or policy options" in failed.stdout, failed
        sidecar.unlink()
        # No clobber remains a deliberate narrower native contract even
        # with no policy finding and an ordinary output collision.
        failed = invoke(native, reg, occupied)
        assert failed.returncode == 1, failed
        preserved()

print("Pinned default and explicit policy selection, no-write denial, and stock partial output failure verified.")
PY
