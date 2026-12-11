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
oracle = runpy.run_path("staged-dependency-payload-oracle.py")
stock = oracle["executable"](os.environ.get("WEAVER", "weaver"))
cue = oracle["executable"](os.environ.get("CUE", "cue"))
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"]
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
policy_id = "naming_convention_metric_brief_period"

with TemporaryDirectory(prefix="weaver-explicit-cue-finding-filters-") as temp:
    work = Path(temp)
    directory = work / "source"
    directory.mkdir()
    publication = work / "publication.cue"
    definition = directory / "registry.yaml"
    definition.write_text(json.dumps({"file_format": "definition/2", "metrics": [
        {"name": f"demo.{name}", "brief": brief, "stability": "stable",
         "requirement_level": "recommended", "instrument": "gauge", "unit": "1"}
        for name, brief in (("frontend", "Frontend brief"), ("backend", "Backend brief"))
    ]}))
    schema = "https://example.test/metric-brief/1.0.0"
    (directory / "manifest.yaml").write_text(
        f"file_format: definition_manifest/2.0\nschema_url: {schema}\nstability: stable\n")
    publication.write_text(
        f'package registry\npublication: {{schema_url: "{schema}", stability: "stable"}}\n')
    (directory / "policy.rego").write_text(r"""package after_resolution
import rego.v1
deny contains finding if {
    some metric in input.registry.metrics
    brief := trim(metric.brief, " \n")
    brief != ""
    not endswith(brief, ".")
    finding := {
        "id": "naming_convention_metric_brief_period",
        "context": {"brief": brief},
        "message": sprintf("Non-empty metric brief '%s' must end with a period (.).", [brief]),
        "level": "violation",
        "signal_type": "metric",
        "signal_name": metric.name,
    }
}
""")
    policy = work / "policy.cue"
    policy.write_text("package registry\npackagePolicy: metric_brief_period: true\n")
    encoded = subprocess.check_output(
        [cue, "export", here / "registry.cue", here / "import-v2.cue", definition,
         "-l", "source:", "-e", "registry"], timeout=20)
    model = work / "registry.cue"
    model.write_bytes(b"package registry\nregistry: " + encoded)

    def filter_contents(*, id=policy_id, signal="metric", names=(), brief=None):
        return ("[[policy.finding_filters]]\n"
                f"exclude = {json.dumps([id])}\nsignal_type = {json.dumps(signal)}\n"
                f"signal_names = {json.dumps(list(names))}\n"
                + (f"context = {{brief = {json.dumps(brief)}}}\n" if brief is not None else ""))

    configs = {
        "all-findings": ("", ["demo.backend", "demo.frontend"]),
        "scope": (filter_contents(names=("demo.fr[oa]nt*",), brief="Frontend brief"), ["demo.backend"]),
        "wrong-id": (filter_contents(id="unrelated"), ["demo.backend", "demo.frontend"]),
        "wrong-type": (filter_contents(signal="span"), ["demo.backend", "demo.frontend"]),
        "wrong-context": (filter_contents(names=("demo.front*",), brief="Backend brief"),
                          ["demo.backend", "demo.frontend"]),
        "exclude-all": (filter_contents(names=("demo.*",)), []),
    }
    for key, (contents, _) in configs.items():
        (work / f"{key}.toml").write_text(contents)
    (work / "invalid.toml").write_text(filter_contents(names=("[",)))

    def run(bin, cmd, config, dest=None, flags=()):
        out = ["--resolved-registry-uri", "resolved.yaml", "-o", dest] if dest else []
        return subprocess.run(
            [bin, "--quiet", "--config", work / f"{config}.toml", "registry", cmd,
             "--v2", "--diagnostic-format", "json", "--diagnostic-stdout", *flags, *out],
            cwd=work, timeout=30, capture_output=True,
        )

    def typed(process, status):
        assert process.returncode == status, process
        rows = json.loads(process.stdout or b"[]")
        return sorted((x["error"]["violation"] for x in rows if "violation" in x["error"]),
                      key=lambda row: row["signal_name"])

    old = ("-r", directory)
    pinned = {}
    for config, (_, names) in configs.items():
        stock_output = work / f"stock-{config}" / "package"
        status = 1 if names else 0
        checked = typed(run(stock, "check", config, flags=old), status)
        packaged = typed(run(stock, "package", config, stock_output, old), status)
        assert checked == packaged
        assert [row["signal_name"] for row in packaged] == names
        assert stock_output.parent.exists() == (not names)
        pinned[config] = packaged
    direct = json.loads(subprocess.check_output(
        [cue, "export", here / "registry.cue", here / "materialized.cue",
         here / "package-policy.cue", model, policy, "-e", "packageFindings"], timeout=20))
    assert [{"type": "PolicyFinding", **row} for row in direct] == pinned["all-findings"]

    if cli := os.getenv("WEAVER_CLI"):
        candidate = oracle["executable"](cli)
        new = ("--cue-file", model, "--cue-policy-file", policy)
        for config, (_, names) in configs.items():
            status = 1 if names else 0
            native_output = work / f"native-{config}" / "package"
            assert typed(run(candidate, "check", config, flags=new), status) == pinned[config]
            actual = typed(run(candidate, "package", config, native_output,
                               (*new, "--cue-file", publication)), status)
            assert actual == pinned[config]
            if names:
                assert not native_output.parent.exists()
            else:
                for artifact in ("resolved.yaml", "manifest.yaml"):
                    stock_output = work / f"stock-{config}" / "package"
                    assert oracle["decode"](cue, native_output / artifact) == oracle["decode"](cue, stock_output / artifact)

        cfg_policy = work / "config-selected.toml"
        cfg_policy.write_text(
            f"[package]\ncue_policy_file = {json.dumps(str(policy))}\n"
            + configs["exclude-all"][0])
        invalid_model = work / "invalid-model.cue"
        invalid_model.write_text('package registry\nregistry: metrics: "demo.frontend": instrument: "invalid"\n')
        broken = work / "invalid-policy.cue"
        broken.write_text('package registry\npackagePolicy: metric_brief_period: true\n'
                          'packageFindings: error("explicit policy failure")\n')
        absent = work / "absent" / "package"
        occupied = work / "occupied"
        occupied.mkdir()
        (occupied / "resolved.yaml").write_bytes(b"retained\n")
        before = (occupied / "resolved.yaml").stat()
        cases = (
            ("invalid", new, (b"invalid_glob_pattern",)),
            ("exclude-all", (*new, "--cue-file", invalid_model),
             (b"CUE registry:", b"demo.frontend", b"instrument", b"conflicting values", b"invalid")),
            ("exclude-all", ("--cue-file", model, "--cue-policy-file", broken), (b"explicit policy failure",)),
            ("config-selected", ("--cue-file", model), (b"require an explicit --cue-policy-file",)),
        )
        for output in (absent, occupied):
            for setting, flags, markers in cases:
                result = run(candidate, "package", setting, output, (*flags, "--cue-file", publication))
                assert result.returncode == 1 and all(marker in result.stdout for marker in markers), result
            assert not absent.parent.exists()
            assert not (occupied / "manifest.yaml").exists()
            after = (occupied / "resolved.yaml").stat()
            assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns)
            assert (occupied / "resolved.yaml").read_bytes() == b"retained\n"
print("Pinned stock finding filters and unfiltered authoritative CUE findings match on explicit policy fixtures.")
PY
