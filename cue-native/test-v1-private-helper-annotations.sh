#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import subprocess
import tempfile

stock = os.environ.get("WEAVER", "weaver")
cue = os.environ.get("CUE", "cue")
candidate = os.environ.get("WEAVER_CLI")
assert subprocess.check_output([stock, "--version"]) == b"weaver 0.29.0\n"
url = "https://example.test/helper-annotations/1.0.0"
definition = {"code_generation": {"exclude": True}}
inherited = {"value": {"unbounded_size": True}}
replacement = {"code_generation": {"exclude": False}}
labels = {"implicit": None, "omitted": {}, "empty": {"annotations": {}},
          "other": {"annotations": replacement}}

groups = [
    {"id": "registry.lab", "type": "attribute_group", "brief": "Definitions.", "stability": "stable",
     "attributes": [{"id": "lab.key", "type": "string", "brief": "A key.", "stability": "stable",
                     "examples": ["key"], "annotations": definition}]},
    {"id": "attributes.lab", "type": "attribute_group", "brief": "Private helper.", "stability": "stable",
     "attributes": [{"ref": "lab.key", "requirement_level": "required", "annotations": inherited}]},
    {"id": "attributes.unused", "type": "attribute_group", "brief": "No consumer.", "stability": "stable",
     "attributes": [{"ref": "lab.key", "requirement_level": "required",
                     "annotations": {"value": {"unbounded_size": False}}}]},
]
for label, use in labels.items():
    row = {"id": f"metric.lab.{label}", "type": "metric", "metric_name": f"lab.{label}",
           "instrument": "counter", "unit": "1", "stability": "stable", "brief": "Metric.",
           "extends": "attributes.lab"}
    if use is not None:
        row["attributes"] = [{"ref": "lab.key", **use}]
    groups.append(row)

def run(*args, check=True):
    result = subprocess.run(args, capture_output=True, timeout=30)
    if check:
        assert result.returncode == 0, result
    return result

def read(path):
    return json.loads(run(cue, "export", path).stdout)

def deref(wire):
    catalog = wire["attribute_catalog"]
    assert len({json.dumps(x, sort_keys=True) for x in catalog}) == len(catalog)
    value = copy.deepcopy(wire)
    value["attribute_catalog"] = sorted(catalog, key=lambda x: json.dumps(x, sort_keys=True))
    value["registry"]["attributes"] = [catalog[i] for i in wire["registry"]["attributes"]]
    for view in ("registry", "refinements"):
        for metric in value[view]["metrics"]:
            for use in metric["attributes"]:
                idx = use.pop("base")
                assert 0 <= idx < len(catalog)
                use["definition"] = catalog[idx]
    return value

with tempfile.TemporaryDirectory(prefix="weaver-v1-helper-annotations-") as temp:
    root = Path(temp)
    model = root / "model"
    model.mkdir()
    source = model / "source.yaml"
    source.write_text(json.dumps({"groups": groups}, indent=2))
    (model / "manifest.yaml").write_text(f"file_format: definition_manifest/2.0\nschema_url: {url}\nstability: stable\n")
    publication = root / "publication.cue"
    publication.write_text(f'package registry\npublication: {{schema_url: "{url}", stability: "stable"}}\n')
    config = root / "empty.toml"
    config.touch()
    legacy = root / "legacy"
    run(stock, "--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
        "--diagnostic-format", "json", "-r", model, "-o", legacy, "--resolved-registry-uri", "resolved.yaml")
    imported = root / "imported.cue"
    imported.write_bytes(run("./cue-native/import-mixed.sh", "--with-sources", source).stdout)
    sidecar, = json.loads(run(cue, "export", imported, "-e", "mixedInputSources").stdout)
    assert sidecar["definition"] == {"groups": groups}
    native = root / "native"

    def package(output, check=True):
        if candidate:
            argv = [candidate, "--quiet", "--config", config, "registry", "package", "--v2", "--skip-policies",
                    "--diagnostic-format", "json", "--cue-file", imported, "--cue-file", publication, "-o", output,
                    "--resolved-registry-uri", "resolved.yaml"]
        else:
            argv = ["./cue-native/package.sh", output, imported, publication]
        return run(*argv, check=check)

    package(native)
    assert read(native / "manifest.yaml") == read(legacy / "manifest.yaml")
    got, want = [deref(read(p / "resolved.yaml")) for p in (native, legacy)]
    assert got == want, (got, want)
    assert got["registry"]["attributes"][0]["annotations"] == definition
    assert got["registry"]["attribute_groups"] == []
    assert any(row.get("annotations") == {"value": {"unbounded_size": False}}
               for row in got["attribute_catalog"]), got["attribute_catalog"]
    for view in ("registry", "refinements"):
        expected = {"lab.implicit": inherited, "lab.omitted": inherited, "lab.empty": None, "lab.other": replacement}
        for metric in got[view]["metrics"]:
            use, = metric["attributes"]
            assert use["requirement_level"] == "required"
            assert use["definition"].get("annotations") == expected[metric["name"]]
            if metric["name"] == "lab.empty":
                assert "annotations" not in use["definition"]

    sentinel = root / "occupied"
    sentinel.mkdir()
    (sentinel / "resolved.yaml").write_bytes(b"preserve")
    before = [(p.name, p.read_bytes(), p.stat().st_ino) for p in sentinel.iterdir()]
    assert package(sentinel, check=False).returncode != 0
    assert before == [(p.name, p.read_bytes(), p.stat().st_ino) for p in sentinel.iterdir()]

    # The YAML dispatcher is not the only inlet: callers can compose a
    # canonical CUE file with the imported registry. Prove unsupported
    # direct canonical edges cannot silently discard the helper replacement.
    alternate = root / "alternate.cue"
    raw_metric = (
        'registry: metrics: "lab.raw": {'
        ' brief: "Raw metric.", instrument: "counter", unit: "1", stability: "stable"'
        '\n attribute_entries: [{ref_group: "attributes.lab"}]'
    )
    for new_source, reason in [
        (raw_metric + "\n}", b"requires a V1 metric annotation overlay"),
        (raw_metric + "\n legacy_replace_attribute_annotations: {}\n}",
         b"missing helper binding lab.key"),
        ('registry: attribute_groups: "attributes.raw": {visibility: "internal",'
         ' attributes: [{ref_group: "attributes.lab"}]}',
         b"nested V1 private helper annotation replacement"),
        ('registry: metric_refinements: "lab.raw": {ref: "lab.implicit",'
         ' attributes: [{ref_group: "attributes.lab"}]}',
         b"annotations are not supported by metric refinement"),
    ]:
        alternate.write_text("package registry\n" + new_source + "\n")
        failure = run(cue, "export", "./cue-native/registry.cue", imported, publication, alternate,
                      "-e", "resolvedRegistry", check=False)
        assert failure.returncode == 1 and not failure.stdout and reason in failure.stderr, failure

    unsupported = root / "unsupported.yaml"
    for addition, reason in [
        ({"id": "span.lab", "type": "span", "span_kind": "internal", "brief": "Out of scope.",
          "stability": "stable", "extends": "attributes.lab"}, b"only by a direct metric child"),
        ({"id": "attributes.nested", "type": "attribute_group", "brief": "Out of scope.",
          "stability": "stable", "extends": "attributes.lab", "attributes": []}, b"only by a direct metric child"),
    ]:
        unsupported.write_text(json.dumps({"groups": [*groups, addition]}))
        failure = run("./cue-native/import-mixed.sh", "--with-sources", unsupported, check=False)
        assert failure.returncode == 1 and not failure.stdout and reason in failure.stderr, failure

print("Verified direct V1 private-helper annotation inheritance, replacement, and clear against pinned stock.")
PY
