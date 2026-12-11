#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile

stock = os.environ.get("WEAVER", "weaver")
cue = os.environ.get("CUE", "cue")
native = os.environ.get("WEAVER_CLI")
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
schema = "https://example.test/annotations/1.0.0"
definition = {"type": "string", "brief": "A reusable attribute.", "stability": "stable",
              "examples": ["example"], "annotations": {"code_generation": {"exclude": True}}}
sibling = {**definition, "brief": "An unrelated binding."}
uses = {"omitted": {}, "empty": {"annotations": {}},
        "other": {"annotations": {"value": {"unbounded_size": True}}},
        "toggle": {"annotations": {"code_generation": {"exclude": False}}}}
shape = {"instrument": "counter", "unit": "1", "stability": "stable", "brief": "An annotation probe."}
def metric_body(name, binding):
    # Omitted binding requirement exercises the ordered binder separately
    # from the explicit bindings in the omitted and empty annotation cases.
    requirement = {} if name == "other" else {"requirement_level": "required"}
    attrs = [{"ref": "lab.key", **requirement, **binding}]
    if name == "other":
        attrs.append({"ref": "lab.sibling", "requirement_level": "required"})
    return {**shape, "attributes": attrs}

with tempfile.TemporaryDirectory(prefix="weaver-legacy-direct-annotations-") as tmp:
    root = Path(tmp)
    config = root / "empty.toml"
    config.touch()
    manifest_yaml = ("file_format: definition_manifest/2.0\n"
                    f"schema_url: {schema}\nstability: stable\n")
    publication = root / "publication.cue"
    publication.write_text(f'package registry\npublication: {{schema_url: "{schema}", stability: "stable"}}\n')
    v1 = {"groups": [{"id": "registry.lab", "type": "attribute_group", "brief": "Definitions.",
                     "stability": "stable", "attributes": [{"id": "lab.key", **definition},
                                                             {"id": "lab.sibling", **sibling},
                                                             {"id": "lab.unused", **definition, "annotations": {}}]}] + [
          {"id": f"metric.lab.{name}", "type": "metric", "metric_name": f"lab.{name}", **metric_body(name, binding)}
          for name, binding in uses.items()]}
    v2 = {"file_format": "definition/2", "attributes": [{"key": "lab.key", **definition},
                                                       {"key": "lab.sibling", **sibling}], "metrics": [
          {"name": f"lab.{name}", **metric_body(name, binding)} for name, binding in uses.items()]}
    results = {}

    def run(*args, check=True):
        proc = subprocess.run(args, capture_output=True, timeout=60)
        if check:
            assert proc.returncode == 0, proc
        return proc

    def decode(path):
        return json.loads(run(cue, "export", path).stdout)

    def dereference(wire):
        catalog = wire["attribute_catalog"]
        assert len({json.dumps(row, sort_keys=True) for row in catalog}) == len(catalog)
        # Keep all rows including unused entries and preserve signal/binding order.
        normalized = json.loads(json.dumps(wire))
        normalized["attribute_catalog"] = sorted(catalog, key=lambda row: json.dumps(row, sort_keys=True))
        normalized["registry"]["attributes"] = [catalog[index] for index in wire["registry"]["attributes"]]
        for view in ("registry", "refinements"):
            for metric in normalized[view]["metrics"]:
                for ref in metric["attributes"]:
                    index = ref.pop("base")
                    assert 0 <= index < len(catalog)
                    ref["attribute"] = catalog[index]
        return normalized

    for version, source in (("v1", v1), ("v2", v2)):
        directory = root / version
        directory.mkdir()
        model = directory / "model.yaml"
        model.write_text(json.dumps(source, indent=2))
        (directory / "manifest.yaml").write_text(manifest_yaml)
        expected_path = root / (version + "-stock")
        actual_path = root / (version + "-native")
        run(stock, "--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
            "--diagnostic-format", "json", "-r", directory, "-o", expected_path,
            "--resolved-registry-uri", "resolved.yaml")

        if version == "v1":
            imported = run("./cue-native/import-mixed.sh", "--with-sources", model).stdout
        else:
            source_snapshot = root / "v2-authored.cue"
            run(cue, "import", "-p", "registry", "-l", "source:", "yaml:", model, "-o", source_snapshot)
            imported = b"package registry\nregistry: " + run(
                cue, "export", "cue-native/registry.cue", "cue-native/import-v2.cue", source_snapshot,
                "-e", "registry").stdout
        native_source = root / (version + ".cue")
        native_source.write_bytes(imported)
        if native:
            run(native, "--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
                "--diagnostic-format", "json", "--cue-file", native_source, "--cue-file", publication, "-o", actual_path,
                "--resolved-registry-uri", "resolved.yaml")
        else:
            run("./cue-native/package.sh", actual_path, native_source, publication)
        expected = decode(expected_path / "resolved.yaml")
        actual = decode(actual_path / "resolved.yaml")
        assert decode(expected_path / "manifest.yaml") == decode(actual_path / "manifest.yaml")
        assert dereference(expected) == dereference(actual), (version, expected, actual)
        results[version] = actual
        if version == "v1":
            sidecar = json.loads(run(cue, "export", native_source, "-e", "mixedInputSources").stdout)
            assert sidecar[0]["definition"] == v1

    absent = object()
    base = definition["annotations"]
    other = {"value": {"unbounded_size": True}}
    for version, wire in results.items():
        catalog = wire["attribute_catalog"]
        expected_definitions = {"lab.key": base, "lab.sibling": base}
        if version == "v1":
            expected_definitions["lab.unused"] = absent
        assert {catalog[i]["key"]: catalog[i].get("annotations", absent)
                for i in wire["registry"]["attributes"]} == expected_definitions
        expect = {"lab.omitted": base, "lab.empty": absent if version == "v1" else base,
                  "lab.other": other if version == "v1" else base | other,
                  "lab.toggle": {"code_generation": {"exclude": False}}}
        for view in ("registry", "refinements"):
            for metric in wire[view]["metrics"]:
                for reference in metric["attributes"]:
                    bound = catalog[reference["base"]]
                    if bound["key"] == "lab.key":
                        assert bound.get("annotations", absent) == expect[metric["name"]], (version, metric, bound)
                        assert reference["requirement_level"] == ("recommended" if metric["name"] == "lab.other" else "required")
                    else:
                        assert bound["key"] == "lab.sibling" and bound["annotations"] == base

    unsupported = root / "unsupported.yaml"
    # V2 authoring cannot select internal legacy semantics.
    v2["metrics"][0]["legacy_replace_attribute_annotations"] = {"lab.key": {}}
    unsupported.write_text(json.dumps(v2))
    fail = run("./cue-native/import-v2.sh", unsupported, check=False)
    assert fail.returncode == 1 and not fail.stdout, fail
    assert b"legacy_replace_attribute_annotations: field not allowed" in fail.stderr, fail

    # Only the direct lane is qualified. Don't erase an annotated inherited
    # overlay or admit dependency-resolution effects as use-site annotations.
    target = next(group for group in v1["groups"] if group.get("metric_name") == "lab.other")
    target["extends"] = "attributes.lab"
    unsupported.write_text(json.dumps(v1))
    fail = run("./cue-native/import-mixed.sh", unsupported, check=False)
    assert fail.returncode == 1 and not fail.stdout and b"annotation replacement with extends" in fail.stderr, fail
    del target["extends"]
    target["attributes"][0]["annotations"] = {"dependency_resolution": {"exclude": True}}
    unsupported.write_text(json.dumps(v1))
    fail = run("./cue-native/import-mixed.sh", unsupported, check=False)
    assert fail.returncode == 1 and not fail.stdout and b"dependency_resolution: field not allowed" in fail.stderr, fail
    print("Direct metric annotation replacement matches stock V1; V2 keeps the typed deep merge.")
PY
