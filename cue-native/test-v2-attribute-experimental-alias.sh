#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PY'
import hashlib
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
assert oracle["file_sha"](stock) == oracle["LOCK"]["STOCK"], "not pinned stock"
assert subprocess.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
packages = Path(os.environ["WEAVER_PACKAGES"]).resolve(strict=True)
pin = "40f160908195fe8042daeaddfdc6e7e2036aa986"
policy_path = "policies/check/stability/stability.rego"
official = subprocess.check_output(["git", "-C", packages, "show", f"{pin}:{policy_path}"], timeout=20)
schema = "https://example.test/attr-stability/1.0.0"

with TemporaryDirectory(prefix="weaver-v2-attribute-experimental-") as tmp:
    work = Path(tmp)
    config = work / "weaver.toml"
    config.touch()
    official_policy = work / "stability.rego"
    official_policy.write_bytes(official)
    native_policy = work / "policy.cue"
    native_policy.write_text("package registry\npackagePolicy: signal_binding_stability: true\n")
    publication = work / "publication.cue"
    publication.write_text(
        f'package registry\npublication: {{schema_url: "{schema}", stability: "stable"}}\n'
        '_resolvedRegistryURI: "resolved.yaml"\n')
    cases = ("experimental", "development", "unknown")
    streams = {}
    for label in cases:
        directory = work / label
        directory.mkdir()
        (directory / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: {schema}\nstability: stable\n")
        model = directory / "registry.yaml"
        model.write_text(f"""file_format: definition/2
attributes:
  - key: demo.legacy
    type: string
    stability: {label}
    brief: Legacy.
metrics:
  - name: demo.check
    stability: release_candidate
    brief: RC metric.
    instrument: gauge
    unit: '1'
    requirement_level: recommended
    attributes:
      - ref: demo.legacy
        requirement_level: required
""")
        streams[label] = hashlib.sha256(model.read_bytes()).hexdigest()

    def stock_cmd(action, directory, *extra):
        return subprocess.run([
            stock, "--quiet", "--config", config, "registry", action, "--v2", "-r", directory,
            "--diagnostic-format", "json", "--diagnostic-stdout", *extra],
            cwd=work, capture_output=True, timeout=25)
    def findings(result):
        assert result.returncode == 1, result
        rows = json.loads(result.stdout or b"[]")
        return [x["error"]["violation"] for x in rows if "violation" in x["error"]]
    def cue_export(*argv):
        return subprocess.check_output([cue, "export", *argv], cwd=work, timeout=20)
    source_modules = (here / "registry.cue", here / "import-v2.cue")
    canonical_models = {}
    images = []
    for label in cases[:-1]:
        directory = work / label
        model = directory / "registry.yaml"
        actual = findings(stock_cmd("check", directory, "--policy", official_policy))
        assert len(actual) == 1
        assert actual[0]["context"]["attribute_stability"] == "development"
        assert actual[0]["context"]["signal_stability"] == "release_candidate"
        assert actual[0]["id"] == "stability_metric_lower_stability_attribute"
        raw = cue_export(*source_modules, model, "-l", "source:", "-e", "source.attributes[0].stability")
        assert json.loads(raw) == label
        encoded = cue_export(*source_modules, model, "-l", "source:", "-e", "registry")
        assert json.loads(encoded)["attributes"]["demo.legacy"]["stability"] == "development"
        imported = work / f"{label}.cue"
        imported.write_bytes(b"package registry\nregistry: " + encoded)
        canonical_models[label] = imported
        projected = json.loads(cue_export(here / "registry.cue", here / "materialized.cue",
            here / "package-policy.cue", imported, native_policy, "-e", "packageFindings"))
        assert [{"type": "PolicyFinding", **row} for row in projected] == actual, (projected, actual)
        # Compare publication shape under the explicit allow (policy skip).
        reference = work / f"stock-{label}"
        packed = stock_cmd("package", directory, "--skip-policies", "--resolved-registry-uri", "resolved.yaml",
                           "-o", reference)
        assert packed.returncode == 0, packed
        published = work / f"native-{label}"
        subprocess.run([here / "package.sh", published, imported, publication], cwd=work, check=True,
                       timeout=20, env=dict(os.environ, CUE=str(cue)))
        ordered = ("manifest.yaml", "resolved.yaml")
        decode = lambda path: tuple(oracle["decode"](cue, path / name) for name in ordered)
        assert decode(reference) == decode(published)
        images.append(tuple((published / name).read_bytes() for name in ordered))
    assert images[0] == images[1]

    # Unrelated authored values and the alias in canonical CUE stay outside
    # this compatibility lane. The native package gate must not write them.
    unresolved = work / "invalid-output"
    invalid = subprocess.run([cue, "export", *source_modules, work / "unknown/registry.yaml",
        "-l", "source:", "-e", "registry"], capture_output=True, timeout=20)
    assert invalid.returncode != 0 and b"stability" in invalid.stderr
    alias = work / "invalid-canonical.cue"
    alias.write_bytes(canonical_models["experimental"].read_bytes().replace(
        b'"development"', b'"experimental"'))
    failed = subprocess.run([here / "package.sh", unresolved, alias, publication], cwd=work,
                            capture_output=True, timeout=20, env=dict(os.environ, CUE=str(cue)))
    assert failed.returncode != 0 and b"stability" in failed.stderr
    assert not unresolved.exists() and not list(work.glob(".weaver-cue.*"))

    if value := os.getenv("WEAVER_NO_REGO_CLI"):
        binary = oracle["executable"](value)
        def invoke(action, directory, *flags):
            return subprocess.run([
                binary, "--quiet", "--config", config, "registry", action, "--v2", "-r", directory,
                "--diagnostic-format", "json", "--diagnostic-stdout", *flags],
                cwd=work, capture_output=True, timeout=25,
                env=dict(os.environ, PATH=str(cue.parent) + os.pathsep + os.environ["PATH"]))
        ok = work / "cli-allowed"
        actual = invoke("package", work / "experimental", "--resolved-registry-uri", "resolved.yaml", "-o", ok)
        assert actual.returncode == 0, actual
        assert decode(ok) == decode(work / "stock-experimental")
        before = {f.name: (f.read_bytes(), f.stat().st_ino, f.stat().st_mtime_ns) for f in ok.iterdir()}
        (work / "experimental/registry-policy.cue").write_bytes(native_policy.read_bytes())
        against = findings(stock_cmd("check", work / "experimental", "--policy", official_policy))
        assert findings(invoke("check", work / "experimental")) == against
        for source, wanted in ((work / "experimental", b"stability_metric_lower_stability_attribute"),
                               (work / "unknown", b"stability")):
            missing = work / "absent" / "package"
            for output in (missing, ok):
                refused = invoke("package", source, "--resolved-registry-uri", "resolved.yaml", "-o", output)
                assert refused.returncode == 1 and wanted in refused.stdout, refused
            assert not missing.parent.exists()
            assert {f.name: (f.read_bytes(), f.stat().st_ino, f.stat().st_mtime_ns) for f in ok.iterdir()} == before

    assert streams == {label: hashlib.sha256((work / f"{label}/registry.yaml").read_bytes()).hexdigest()
                       for label in cases}
print("Raw V2 attribute experimental aliases development with exact stock rank finding and wire parity.")
PY
