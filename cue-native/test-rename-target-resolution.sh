#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
export WEAVER_RENAME_SOURCE="$PWD"
python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile

source = Path(os.environ["WEAVER_RENAME_SOURCE"])
stock = os.environ.get("WEAVER", "weaver")
native = os.environ.get("WEAVER_CLI", str(source / "target/debug/weaver"))
cue = os.environ.get("CUE", "cue")
direct_only = os.environ.get("WEAVER_RENAME_PROJECTION_ONLY") == "1"
base = source / "cue-native"
provider_url = "https://test.example/provider/1.0.0"
consumer_url = "https://test.example/consumer/1.0.0"


def run(args, code=0, error_substring=None):
    command = subprocess.run(args, capture_output=True, text=True, timeout=45)
    assert command.returncode == code, (args, command.returncode, command.stdout, command.stderr)
    if error_substring:
        assert error_substring in command.stdout + command.stderr, (args, command.stdout, command.stderr)
    return command.stdout


def attr(name, *, target=None, excluded=False):
    item = {"key": name, "type": "string", "stability": "stable", "brief": "Sample."}
    if target:
        item["deprecated"] = rename(target)
    if excluded:
        item["annotations"] = {"dependency_resolution": {"exclude": True}}
    return item


def metric(name, *, target=None, excluded=False):
    item = {"name": name, "stability": "stable", "brief": "Sample.", "instrument": "counter", "unit": "1"}
    if target:
        item["deprecated"] = rename(target)
    if excluded:
        item["annotations"] = {"dependency_resolution": {"exclude": True}}
    return item


def rename(target):
    return {"reason": "renamed", "renamed_to": target}


with tempfile.TemporaryDirectory(prefix="weaver-rename-resolution-") as temp:
    tmp = Path(temp)
    config = tmp / "weaver.toml"
    config.write_text("# No overrides.\n")
    pub = tmp / "publication.cue"
    pub.write_text(f'package registry\npublication: {{schema_url: "{consumer_url}", stability: "stable"}}\n')
    cli = ["--quiet", "--config", str(config), "registry"]
    check = ["check", "--v2", "--skip-policies", "--diagnostic-format", "json", "--diagnostic-stdout"]
    pack = ["package", "--v2", "--skip-policies", "--resolved-registry-uri", "resolved.yaml",
            "--diagnostic-format", "json", "--diagnostic-stdout"]
    assert run([stock, "--version"]).strip() == "weaver 0.29.0"

    def definition(folder, model, url=consumer_url, dependencies=""):
        folder.mkdir()
        (folder / "model.yaml").write_text(json.dumps({"file_format": "definition/2", **model}))
        (folder / "manifest.yaml").write_text(
            f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n{dependencies}"
        )

    provider = tmp / "provider"
    provider_wire = tmp / "provider-wire"
    definition(provider, {"attributes": [attr("demo.new")]}, provider_url)
    run([stock, *cli, *pack, "-r", provider, "-o", provider_wire])
    provider_cue = tmp / "provider.cue"
    provider_cue.write_text(run([base / "read-provider.sh", provider_wire, "demo.new"]))
    pin = tmp / "attribute-pin.cue"
    pin.write_text(f'package registry\nregistry: attribute_dependency: "{provider_url}"\n')

    cases = [
        ("local", {"attributes": [attr("demo.old", target="demo.new"), attr("demo.new")],
                   "metrics": [metric("demo.old", target="demo.new"), metric("demo.new")]}, None),
        ("self", {"attributes": [attr("demo.old", target="demo.old")]},
         ("RenamedToItself", "Attribute demo.old is renamed to itself")),
        ("cross-kind", {"attributes": [attr("demo.old", target="demo.new")], "metrics": [metric("demo.new")]},
         ("RenamedToTargetNotFound", "Attribute demo.old is renamed to demo.new, but no attribute demo.new is defined")),
        ("excluded-target", {"metrics": [metric("demo.old", target="demo.new"), metric("demo.new", excluded=True)]},
         ("ExcludedFromDependencyResolution", "Metric demo.new is excluded from dependency resolution but is used in demo.old")),
        ("both-excluded", {"metrics": [metric("demo.old", target="demo.new", excluded=True),
                                        metric("demo.new", excluded=True)]}, None),
        ("excluded-attribute-target", {"attributes": [
            attr("demo.old", target="demo.new"), attr("demo.new", excluded=True)]},
         ("ExcludedFromDependencyResolution", "Attribute demo.new is excluded from dependency resolution but is used in demo.old")),
        ("both-attributes-excluded", {"attributes": [
            attr("demo.old", target="demo.new", excluded=True), attr("demo.new", excluded=True)]}, None),
        ("base-to-refinement", {"metrics": [metric("demo.old", target="demo.new")],
                               "metric_refinements": [{"id": "demo.new", "ref": "demo.old"}]},
         ("RenamedToTargetNotFound", "Metric demo.old is renamed to demo.new, but no metric demo.new is defined")),
        ("refinement-to-refinement", {"metrics": [metric("demo.base")], "metric_refinements": [
            {"id": "demo.old", "ref": "demo.base", "deprecated": rename("demo.new")},
            {"id": "demo.new", "ref": "demo.base"}]}, None),
        ("qualified-dependency", {"attributes": [attr("demo.old", target="demo.new")]}, None),
    ]
    for name, model, refusal in cases:
        folder = tmp / name
        deps = name == "qualified-dependency"
        definition(folder, model, dependencies=(
            f"dependencies:\n  - schema_url: {provider_url}\n    registry_path: '{provider_wire}'\n" if deps else ""
        ))
        status = int(refusal is not None)
        stock_rows = json.loads(run([stock, *cli, *check, "-r", folder], status) or "[]")
        if refusal:
            assert [r["error"]["Resolver"][refusal[0]] for r in stock_rows
                    if refusal[0] in r["error"].get("Resolver", {})], stock_rows

        data = folder / "imported.json"
        data.write_text(run([cue, "export", base / "registry.cue", base / "import-v2.cue",
                             folder / "model.yaml", "-l", "source:", "-e", "registry"]))
        imported = folder / "imported.cue"
        run([cue, "import", "-p", "registry", "-l", "registry:", data, "-o", imported])
        inputs = [imported, pub, *([provider_cue, pin] if deps else [])]
        run([cue, "vet", "-c", base / "registry.cue", *inputs], status,
            refusal[1] if refusal else None)
        if name == "both-attributes-excluded":
            wire = tmp / "excluded-stock"
            run([stock, *cli, *pack, "-r", folder, "-o", wire])
            expected = json.loads(run([cue, "export", wire / "resolved.yaml"]))
            projection = json.loads(run([cue, "export", base / "registry.cue",
                                         base / "package.cue", *inputs,
                                         "-e", "publicationArtifacts.resolved"]))
            for candidate in (expected, projection):
                rows = candidate["attribute_catalog"]
                assert [r["key"] for r in rows] == ["demo.new", "demo.old"], rows
                assert all(r["annotations"]["dependency_resolution"]["exclude"] is True for r in rows)
                assert rows[1]["deprecated"]["renamed_to"] == "demo.new"
        if direct_only:
            continue
        files = [part for path in inputs for part in ("--cue-file", path)]
        candidate_rows = json.loads(run([native, *cli, *check, *files], status) or "[]")
        if refusal:
            assert len(candidate_rows) == 1 and refusal[1] in candidate_rows[0]["error"]["Config"]["error"], candidate_rows
            absent = folder / "no-package"
            run([native, *cli, *pack, *files, "-o", absent], 1, refusal[1])
            assert not absent.exists()
        else:
            assert not candidate_rows, candidate_rows

print("CUE rename resolution: local precedence, kind, self, exclusion, refinement, and owner-qualified dependency controls.")
PY
